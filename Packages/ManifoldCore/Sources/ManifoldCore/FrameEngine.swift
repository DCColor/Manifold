@preconcurrency import AVFoundation
import Combine
// UTType, for the kind question in `loadAsset` — the engine has to answer "can I play this"
// for every entry point, so the type question is asked here rather than in a view.
import UniformTypeIdentifiers
import StillImageInfo
// The ASRC stage at the live-audio seam — `LiveAudioSink` is its only caller.
import LiveAudioResample
import CardClock
import SyncCalibration
import FileAudioLookahead
import ColorimetryModel   // SourceChroma — the chain readout's Chroma line (Stage 3b S2)
import FileChroma
import CodecSupport    // UnsupportedCodec, OpenFailure — a failed open's error (J2K audit Stage 0)
import FrameGrid
import FileScan        // InterlacedChroma — per-field 4:2:0 (I3)
import PictureGeometry // the file's orientation (docs/BUGS.md, iPhone clips, 2026-10-29)
import SPSColor        // SPSFormat — naming a format this Mac cannot decode (docs/XAVC_MXF_PLAN.md)
import RendererWatchdog // the picture-freeze watchdog's decision (PacingRendererWatchdog.swift)
import Markers         // StartTimecodePrecedence — the start timecode and its override (CHAPTER_MARKERS_PLAN §13)
// The file audio reader's output layout, and the size check a source's own layout must pass first.
import AudioOutputLayout
import CoreAudio

/// Frame-level playback engine (Step 4c-3c, concurrency-hardened): video + audio
/// via AVSampleBufferRenderSynchronizer. The frame pumps run on background queues
/// and capture LOCAL reader/output/renderer references (never reach through self),
/// with a per-session token so a seek can retire a stale pump cleanly. Only
/// published UI state is mutated on the main actor.
/// User assertion of a clip's color range, overriding the file's tag. Transient
/// per-file (resets to `.auto` on each load) — never globally persisted, since
/// one file's correct override would be wrong for the next.
public enum RangeOverride: String, CaseIterable, Sendable {
    case auto    // trust the file's tag (full if tagged-full; else video/legal)
    case full    // force full-range decode regardless of tag
    case legal   // force video/legal-range decode regardless of tag

    public var label: String {
        switch self {
        case .auto:  return "Auto"
        case .full:  return "Full"
        case .legal: return "Legal"
        }
    }

    /// "Full (set)" / "Legal (set)", nil at Auto: the override's words wherever it is marked (the Inspector's Range row).
    public var setLabel: String? { self == .auto ? nil : label + " (set)" }

    /// "Range: Full (set)", nil at Auto: the standing marker, in the window title and the file name overlay
    /// (`WindowDeck.titleMarkers`). Built from `setLabel`, so the two can't drift apart.
    public var marker: String? { setLabel.map { "Range: " + $0 } }
}

/// How to interpret FULL-range chroma — a decode property, not a UI concept.
/// Two conventions exist in the wild (verified against real files):
///  - `.fullSwing`: chroma scale 255 (H.273 / full-swing spec). Renders a
///    spec-conformant full file (75% red Cr≈224) correctly.
///  - `.resolve`: chroma scaled by 219/224 (net ~260.8). Resolve expands
///    full-range chroma by the LUMA factor (255/219), storing Cr≈226 for 75%
///    red; this inverse renders Resolve full files correctly (~191).
/// Only affects the full-range path; legal is unchanged either way. The numeric
/// rawValue is passed to the shader.
public enum FullRangeChromaConvention: Int32, CaseIterable, Sendable {
    case fullSwing = 0
    case resolve   = 1

    /// The single shipping default — Resolve, the common case for this audience.
    public static let defaultConvention: FullRangeChromaConvention = .resolve

    public var label: String {
        switch self {
        case .fullSwing: return "Full range (as the spec says)"
        case .resolve:   return "Resolve"
        }
    }
}

@MainActor
public final class FrameEngine: ObservableObject, PlaybackEngine {

    @Published public private(set) var isPlaying = false
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0

    /// THE SHAPE THE PICTURE IS DRAWN AT. Feeds `ContentView.videoAspect` (the video rect) and
    /// `WindowSizer.setGeometry` (the window), and nothing else. NEVER the offscreen texture — see
    /// the rule on `MediaInspector.displaySize(for:)`.
    ///
    /// ── ⚠️ THE THREE PATHS DO NOT ALL MEAN THE SAME THING BY THIS, AND THAT IS RECORDED RATHER
    ///    THAN FIXED ─────────────────────────────────────────────────────────────────────────
    ///
    /// As of 2026-09-07 they diverge, deliberately and in one direction only — each path applies
    /// what it can actually read, and says so:
    ///
    ///   * AVFOUNDATION FILES — clean aperture AND pixel aspect ratio applied
    ///     (`MediaInspector.displaySize`). The full answer.
    ///   * LIBAV / MXF FILES — the ENCODED dimensions, verbatim (`applyLibavMetadata`). Neither
    ///     transform is applied. libav DOES carry `sample_aspect_ratio` on `AVStream`/`codecpar`,
    ///     so this path could do better; `LibavFrameSource.StreamInfo` does not carry it yet, so
    ///     there is nothing to apply. Not changed in the same commit as the AVFoundation fix on
    ///     purpose — a geometry change to the MXF path deserves its own fixtures.
    ///   * LIVE (NDI / WHEP / SRT) — the decoded buffer's dimensions, a stated square-pixel
    ///     assumption. See `setLiveDisplaySize`, and the matching note in `SRTFrameRouter`, which
    ///     names the same `sample_aspect_ratio` opportunity for that transport.
    ///
    /// So an anamorphic MXF still draws squeezed today. That is a KNOWN GAP with a named cause, not
    /// an inconsistency nobody noticed, and the honest reading of this property right now is "the
    /// best shape the path that loaded this source was able to establish".
    @Published public private(set) var displaySize: CGSize?
    /// ⚠️ AN INPUT TO THE SDI AUDIO GATE SINCE THE FILE/LIVE SPLIT — hence the `didSet`.
    ///
    /// `applyAudioMute` reads this to decide whether `shuttleRate != 1` may silence the card, so a
    /// change here changes the answer and the callback-thread mirror has to be recomputed. Without
    /// this the mirror goes stale in a way that is ORDER-DEPENDENT and would have half-fixed the bug:
    /// `stop()` calls `applyAudioMute()` while `hasMedia` is still true and only clears it afterwards,
    /// so a live takeover would leave the gate latched at `true`. Enabling DeckLink AFTER connecting
    /// happens to recompute it (`setDeckLinkOwnsAudio` → `applyAudioMute`); enabling it BEFORE does
    /// not, and nothing else would ever recompute it for the life of the stream.
    @Published public private(set) var hasMedia = false {
        didSet { applyAudioMute() }
    }
    /// Which kind of file is loaded (`MediaKind`). Written with `currentURL` at the commit, so anything observing the
    /// URL edge already sees the new kind, and cleared with `hasMedia` by `stop()`.
    @Published public private(set) var mediaKind: MediaKind = .none {
        didSet {
            guard mediaKind != oldValue else { return }
            applyAudioMute()
            onMediaKindChanged?()
        }
    }
    /// The kind changed, told after the new value is stored (a `@Published` sink would see the old one). The deck uses it
    /// to hold or release the output's picture.
    public var onMediaKindChanged: (() -> Void)?
    /// The open still and what is said about it, or nil. Written with `mediaKind` at the commit, so a view that sees
    /// `.still` finds its picture. The renderer never sees this: `StillImageSurface` hands it to macOS.
    @Published public private(set) var stillPicture: CGImage?
    @Published public private(set) var stillInfo: StillImageInfo?
    /// The still's stored values for the scopes, or nil. A separate path from `stillPicture`: the window shows macOS's
    /// picture and the scopes show the file (docs/STILLS_AND_AUDIO_ONLY_PLAN.md, B0 result).
    public var onStillScopeFrame: ((StillScopeFrame?) -> Void)?
    @Published public private(set) var metadata: VideoMetadata? {
        // An override on a file without timecode needs the rate, which can land after it (`refreshTimecode`).
        didSet { if timecodeOverride != nil { refreshTimecode() } }
    }
    @Published public private(set) var currentURL: URL?
    // Audio output gain/mute (passthrough to the persistent audioRenderer).
    @Published public private(set) var volume: Float = 1.0
    @Published public private(set) var isMuted: Bool = false

    /// Non-fatal playback notice for the UI's banner: playback is running, but in a degraded mode
    /// the user needs to be told about. Currently one producer — the audio track could not be
    /// added to the reader, so the file is playing VIDEO ONLY. A file that silently plays without
    /// sound and without explanation is its own confusing bug, which is why this is published to
    /// the UI and not merely logged. Cleared by the UI when dismissed, and on the next load.
    @Published public var playbackNotice: String?

    /// Why THIS file could not be opened at all, or nil — an ERROR, so it STANDS until the user closes it or another file
    /// is opened (naming decision D7), unlike `playbackNotice`, which hides after 9 s. Also a file whose video reader failed
    /// partway (`videoReadFailed`), which stays open: its sound and its good parts still play. The first producer: a video codec
    /// with no decoder in this build, JPEG 2000 above all (docs/J2K_IMF_DCP_AUDIT.md Stage 0). Until 0.9.6 that file
    /// opened to nothing, with only a log line. Cleared by the UI when closed, and on the next load.
    @Published public var playbackError: String?

    /// This file's libav open failed, for any reason. A seek then returns without retrying it: every retry set
    /// `playbackError` again, so a closed banner came back on each scrub (2026-12-03), and a file that failed to open is
    /// not opened by a seek. Cleared at the commit of the next load, so reopening the file tries again and says so again.
    private var libavOpenFailed = false

    /// What an MXF holding H.264 or HEVC was found to be, read once at the load (`MXFEssenceProbe`); nil for every other file.
    /// It decides the decoder for a file that plays, and the banner for one that doesn't (docs/XAVC_MXF_PLAN.md).
    private var mxfEssence: MXFVideoEssence?
    /// The H.264 MXF that plays, handed alike to playback, scrub and the marker thumbnails; nil for every other file.
    private var mxfH264: MXFH264? {
        if case .decodable(let h)? = mxfEssence { return h }
        return nil
    }
    /// Asked at the load: this Mac has no decoder for `mxfH264`.
    private var mxfCannotDecode = false

    /// This file is Dolby Vision with no base layer a standard decoder can show, and no picture was read from it. Its Dolby
    /// Vision banner then says it can't be played, and `playbackError` stays clear (`ReadFailure.bannerMessage`).
    @Published public private(set) var dolbyVisionPictureUnread = false

    /// `videoReadFailed` has raised its banner for this load. Once per file: every loop, and every seek back to the damage,
    /// fails again, and a closed banner must stay closed. Cleared with `playbackError` at the next load, and in `stop()`.
    private var readFailureAnnounced = false
    /// The same, for the sound (`audioReadFailed`).
    private var audioReadFailureAnnounced = false
    /// Where the picture and the sound of this load stopped being readable, for the one banner they share (`ReadFailure.banner`).
    private var pictureReadStop: Double?
    private var soundReadStop: Double?

    /// Why THIS file's picture cannot be trusted, or nil when it can — a STANDING condition, true
    /// for as long as the file is open, shown as a row in the inspector.
    ///
    /// ⚠️ **THIS IS NOT A SECOND BANNER AND THE DIFFERENCE IS THE WHOLE REASON IT EXISTS.**
    /// `playbackNotice` auto-dismisses after 9 s, which is right for "your audio track dropped"
    /// and wrong for "every frame you are looking at has the wrong colour" — that stays true until
    /// the file is closed, so a message that quietly vanishes leaves someone staring at a green
    /// picture with no explanation, which is the exact failure this set out to prevent. The banner
    /// gets attention at load; this is the record that persists.
    ///
    /// Today's one producer is DNxHR 4:4:4 on a machine without Pro Video Formats. Cleared on
    /// every load, like the notice.
    @Published public private(set) var pictureCaveat: String?

    /// Why THIS file's audio is not being heard, or nil when it is (or when the file has no audio track) — the
    /// audio counterpart of `pictureCaveat`, and a standing condition for the same reason: the banner says it once
    /// and auto-dismisses after 9 s, and a file opened into an empty window does not autoplay, so a user who presses
    /// Play later heard silence with nothing on screen to say why (TCMOP, 2026-10-21). Shown as an inspector row;
    /// the meters read `audioPresence == .unreadable`. Cleared on every load and on `stop()`, and by a track switch
    /// that reads.
    @Published public private(set) var audioCaveat: String?

    /// True once this file has fallen back to video-only, so the notice is raised ONCE per file
    /// rather than re-firing on every seek (beginReading runs per seek, and the fallback with it).
    private var audioFallbackAnnounced = false

    /// Monotonic load generation. `loadAsset` spawns detached inspection Tasks (metadata, display
    /// size) that outlive the function, so a load which BAILS — or which a newer load supersedes —
    /// must not have their results land on the engine afterwards. Each Task captures the generation
    /// it was started for and publishes only if it is still current.
    private var loadGeneration = 0
    /// Bumped by `stop()` only. What `loadAsset`'s vetting phase checks after each `await` — see `loadStopped`.
    private var stopCount = 0

    /// The newest position a frame step has asked for, or nil when none is outstanding, plus
    /// whether the drain loop that services it is running. See `stepFrame` for why holding an arrow
    /// key needs these at all.
    private var pendingStepTarget: Double?
    private var stepDrainRunning = false
    /// The frame the last accepted step went to, while nothing else has moved the playhead: what the next press
    /// steps FROM. nil until a step, and cleared by everything else that moves the playhead (play, shuttle, seek,
    /// scrub, typed timecode, load, stop: `releaseStepPosition()`).
    ///
    /// ⚠️ WHY NOT `currentTime`. The clock observer writes `currentTime` from the synchronizer, deferred through a
    /// `Task`, and while paused it can land a value from before the latest rebuild re-anchored the clock. MEASURED
    /// 2026-10-17 (59.94 DNx MXF, held →): presses at f19 and f20, then the observer wrote f18 and the next press
    /// stepped from it: two frames lost. On the AVFoundation path the clock is also anchored in 600ths, which at NTSC
    /// rates floors to the frame BEFORE the one shown. An index the steps own cannot drift (docs/BUGS.md, "repeated
    /// frame-step presses get lost").
    private var stepFrameIndex: Int?

    /// The video track's exact frame times: on the AVFoundation path from a constant-rate track, on the libav path
    /// from libav's exact rational rate (`makeLibavFrameGrid`, since 2026-10-17); nil for a variable-rate track and
    /// with no media. Frame-stepping and `totalFrames` use it instead of `Double(n) / fps`, which landed every
    /// NTSC-rate step one frame early (docs/BUGS.md, "frame-stepping on the AVFoundation file path lands one frame
    /// early"; the arithmetic is `FrameGrid`'s note), and every libav seek starts at one of its frames (docs/BUGS.md,
    /// "a typed timecode lands one frame late on MXF and every libav-decoded file"). Without it, a variable-rate
    /// track, which has no single frame duration, keeps the old arithmetic.
    ///
    /// On a file whose rate decision 3 halved (I2, `VideoMetadata.frameRateHalvedFrom`) it is the track's samples
    /// taken in pairs (`FrameGrid.pairingSamples`), so a step is one frame of the halved rate, as the Frame Rate
    /// row, timecode and Follow source count it. Every other file steps on its own samples, as before.
    public var frameGrid: FrameGrid? {
        guard let grid = sampleGrid else { return nil }
        return metadata?.frameRateHalvedFrom == nil ? grid : grid.pairingSamples()
    }
    /// The track's own frame times, from the track (AVFoundation) or libav's rate. See `frameGrid`.
    private var sampleGrid: FrameGrid?
    // JKL shuttle transport rate (transient session state — not persisted).
    // Signed: > 0 forward, 0 paused, < 0 reverse. Forward rates drive the
    // synchronizer directly; reverse is a best-effort jog (see setShuttleRate).
    @Published public private(set) var shuttleRate: Float = 0
    /// Loop NORMAL FORWARD PLAYBACK back to the top at end-of-media. Deliberately narrow: it fires
    /// only from 1x play (shuttleRate == 1), never while JKL-shuttling (2/4/8x), and there is no
    /// loop-at-head for reverse. Transient session state — not persisted. See the end-of-media observer.
    @Published public private(set) var isLooping: Bool = false
    /// THE START TIMECODE EVERY READER USES (docs/CHAPTER_MARKERS_PLAN.md §13, D-C17): the transport readout
    /// (`currentSourceTimecode`), timecode entry (`TimecodeContext`), Export Frame names, and, through the same
    /// `StartTimecodePrecedence.effective`, the markers' `TimecodeBasis`. It is `fileTimecode`, or the per-file override
    /// where that applies (no `tmcd`, no container timecode), with its source. Set only by `refreshTimecode`.
    @Published public private(set) var tcInfo: TimecodeReader.Result?
    /// The file's own start timecode, override aside (`MediaInspector.timecode(for:)`'s precedence). Set only through
    /// `setFileTimecode`, from every load path.
    public private(set) var fileTimecode: TimecodeReader.Result?
    /// The Markers slot's override, for the file it was set on (`MarkerModel`). Keyed by URL so one set for a file is
    /// never applied to the next file, whichever of the two arrives first.
    private var timecodeOverride: (url: URL, label: String)?

    /// The per-file start override (D-C17) for `url`, or nil to clear it. `MarkerModel` calls this whenever its override
    /// changes; it applies only while `url` is the current file and the file has no `tmcd` or container timecode.
    public func setStartTimecodeOverride(_ label: String?, for url: URL?) {
        if let label, let url, !label.isEmpty { timecodeOverride = (url, label) } else { timecodeOverride = nil }
        refreshTimecode()
    }

    /// The file, container string and rate `applyLibavMetadata` last resolved the timecode for (cleared by every other
    /// site), so a re-read of the same file does not walk it again.
    private var libavTimecodeKey: String?

    private func setFileTimecode(_ tc: TimecodeReader.Result?, fromLibav: Bool = false) {
        if !fromLibav { libavTimecodeKey = nil }
        fileTimecode = tc
        refreshTimecode()
    }

    /// `tcInfo` from `fileTimecode` and the override. The rate for an override on a file without timecode is the
    /// metadata rate, with the timecode's own as the fallback: `currentSourceTimecode`'s and `MarkerModel.basis`'s rule.
    private func refreshTimecode() {
        let label = timecodeOverride.flatMap { $0.url == currentURL ? $0.label : nil }
        let declared = metadata?.frameRate ?? 0
        let rate = declared > 0 ? declared : (fileTimecode?.fps ?? 0)
        let new = StartTimecodePrecedence.effective(file: fileTimecode?.startTimecode, overrideLabel: label, rate: rate)
            .map(TimecodeReader.Result.init)
        if new != tcInfo { tcInfo = new }
    }

    /// Maximum shuttle multiplier in either direction (1 → 2 → 4 → 8).
    private let maxShuttleRate: Float = 8
    /// Reverse jog: the forward-only AVAssetReader pump cannot decode backward,
    /// so reverse "playback" is a timer that re-seeks toward the head. Best-effort.
    private var reverseTimer: Timer?
    private let reverseTickInterval: Double = 0.1

    /// Optional tap: called on the video pump queue with each decoded frame,
    /// in ADDITION to the normal display enqueue. Used by a parallel Metal
    /// renderer. Called on a background queue — consumers must hop threads as needed.
    public var onVideoFrame: ((CMSampleBuffer) -> Void)?

    /// Optional: called when the engine flushes for a seek/reload, so a parallel
    /// renderer can clear its frame queue. Called on the main actor.
    public var onFlush: (() -> Void)?
    /// Wipe this window's picture to black: a commit that leaves the renderer nothing to draw (an audio-only file). Wired
    /// beside `onFlush`.
    public var onClearPicture: (() -> Void)?
    /// A committed file failed to open (`showFailedOpen`), and ONLY then: the window's renderer drops its staged output
    /// frames (`MetalVideoRenderer.dropDeckLinkFrames`), so a running SDI/HDMI output sends black instead of the previous
    /// file under this file's error. An emptied window and a live disconnect do not call it; they keep holding.
    public var onDropOutputFrames: (() -> Void)?

    /// THE SOURCE'S CICP COLOUR CODES, PUBLISHED BEFORE THE FIRST FRAME CAN BE ENQUEUED.
    ///
    /// ── WHY THIS IS A CALLBACK AND NOT A `@Published` PROPERTY ─────────────────────────────
    ///
    /// The layer colorspace used to be derived from `metadata`, through SwiftUI's
    /// `.onChange(of: engine.metadata)`. That is late twice over: `metadata` is produced by a
    /// detached inspection Task that the load path never awaits (it re-opens the file through
    /// libav for HDR10, and reads audio tracks, text tracks, timecode and common
    /// metadata), and even once it lands, `.onChange` runs a SwiftUI update pass later. Frames
    /// meanwhile flow from `beginReading`. MEASURED: on a 24-track master the first frame was
    /// presented with NO colorspace on the layer, 5 launches out of 5 — and because a
    /// CAMetalLayer applies its colorspace at PRESENT time, the wrong picture then persisted
    /// until the next present. Not a flash: a stuck frame that survived a 15 s wait and a window
    /// move, and corrected only on play.
    ///
    /// A `@Published` property would have kept the SwiftUI hop and therefore kept the race. This
    /// is a direct call, on the main actor, in the same turn as the load — the same shape as
    /// `onVideoFrame` and `onFlush`, and wired in the same place (`DeckRegistry.configure`).
    ///
    /// nil codes mean "no source, or nothing declared" — the renderer resolves that to its 709
    /// default. Publishing nils on unload is what stops a failed open, or an emptied deck, from
    /// leaving the PREVIOUS file's colour space on the layer.
    ///
    /// The fourth value (colour S7 follow-up 2): the file's HDR10 static metadata, read at load before the edge
    /// (`loadedHDR10`), or nil when the file declares none and at unload. So the first colour state the renderer
    /// installs, and therefore SDI frame #0, carries the file's values, not the defaults.
    public var onSourceColorTags: ((Int?, Int?, Int?, HDR10StaticMetadata?) -> Void)?

    /// Colour S7 follow-up 2. The loaded file's HDR10 static metadata (nil = none declared), read off the main actor
    /// in `loadAsset` before any route publishes `onSourceColorTags`. Cleared at unload.
    private var loadedHDR10: HDR10StaticMetadata?

    /// A NEW FILE HAS BEEN COMMITTED — called on the main actor at the start of `loadAsset`'s commit
    /// phase, after `currentURL` is set and BEFORE the new file's `onSourceColorTags`. Colour S5: the
    /// window's file override resets to Auto here (decided 2026-10-13, per window, not remembered per
    /// file), so the new file's own tags are the first thing the renderer is told. A refused load never
    /// reaches the commit, so the file still on screen keeps its override.
    public var onSourceCommitted: ((URL) -> Void)?

    /// THE FILE'S CHROMA, for the chain readout's Chroma line (Stage 3b S2, D10): what the file is,
    /// and why the carried chroma is lower when it is. Published on the same edges as
    /// `onSourceColorTags` (at load, before the first frame; `.notStated` at unload) and for the same
    /// reason. The renderer holds it; the carried format it reads off the buffers itself.
    public var onSourceChroma: ((SourceChroma, String?) -> Void)?

    /// A CONTAINER / BITSTREAM COLOUR DISAGREEMENT, for the chain readout (colour S3): the readout's
    /// line when the file's container tags and its own SPS (in `avcC` / `hvcC`) state different values,
    /// else nil. Published on the same edges as `onSourceColorTags`, nil at unload. It changes nothing
    /// about the picture: the container's tags still drive it (§6.11, *Decided for S3*).
    public var onSourceColorNote: ((String?) -> Void)?

    /// THE SOURCE'S ENCODED RASTER AND ITS TWO GEOMETRY ATOMS — `clap` and `pasp` — published on
    /// exactly the same edges and for exactly the same reason as `onSourceColorTags` above; see
    /// that comment for the argument, this one adds only what is specific to geometry.
    ///
    /// The renderer applies the clean aperture to the PIXELS (it used to reach only the window's
    /// shape), so the offscreen ring — and therefore the four scopes, the DeckLink v210 convert
    /// and the frame export — measures the active picture instead of the codec's alignment
    /// padding. The pixel aspect is NOT applied: it rides along so the frame export can write the
    /// ratio into the PNG rather than into the samples.
    ///
    /// The renderer has no format description of its own to read either from: `presentImmediate`
    /// and the frame queue both carry a bare `CVPixelBuffer`, which has neither atom. So this
    /// hand-off is the only route, and it is fired BEFORE the reader that produces the first
    /// frame exists.
    ///
    /// `(0, 0, .undeclared, .undeclared, .identity)` on unload, for the same reason nil colour codes are
    /// published there: a deck emptied by an unload must not crop the next source by the departed
    /// file's aperture, nor tag its export with the departed file's squeeze, nor turn it by the departed file's matrix.
    ///
    /// The fifth value is the file's ORIENTATION (its track matrix or libav display matrix, reduced to one of eight;
    /// `PictureOrientation`), which the renderer APPLIES in the offscreen pass (docs/BUGS.md, iPhone clips, 2026-10-29).
    public var onSourceGeometry: ((Int, Int, DeclaredCleanAperture, DeclaredPixelAspect, PictureOrientation) -> Void)?

    /// Interlaced I3 (docs/INTERLACED_FINDINGS.md §8): the file's scan, so the renderer reconstructs a woven interlaced
    /// file's 4:2:0 chroma per field (`InterlacedChroma.perField`) and, since I4 (§14), the window offers its field views.
    /// Published on the same edges as `onSourceGeometry` (the scan is read from the same format description and the
    /// file's first video packet, before the first frame) and `.notRead` at unload. Not part of the geometry: the libav
    /// path clears that, and the field structure still holds there.
    public var onSourceScan: ((SourceScan) -> Void)?

    nonisolated(unsafe) private let synchronizer = AVSampleBufferRenderSynchronizer()
    /// The window renderer's backpressure on this engine's file decode pumps (`VideoSinkGate`). The owner wires its
    /// renderer's queue to it; every file source this engine creates parks on it.
    public let videoSinkGate = VideoSinkGate()

    /// The picture-freeze watchdog's record of the pacing renderer's arms, callbacks and enqueues (`PacingRendererWatchdog.swift`).
    /// Both decode pumps and both emit closures write it; `rendererWatchdogTick` reads it.
    let rendererActivity = RendererActivity()
    /// 20 Hz on main; reads only while a file plays. Created here so `deinit` can cancel it.
    private let rendererWatchdogTimer = DispatchSource.makeTimerSource(queue: .main)
    #if MANIFOLD_CARDCLOCK
    /// The freeze watch (`PumpWatch`, pre-ship removal): both video pumps report into it, `pumpWatchTick` reads it.
    public let pumpWatch = PumpWatch()
    #endif
    private var videoRenderer: AVSampleBufferVideoRenderer?
    // `nonisolated(unsafe)` for the same reason as `synchronizer`: the reference never changes, and
    // the one off-main reader is `liveAudioRendererState()` on the NDI audio pump (diagnostics only).
    nonisolated(unsafe) private let audioRenderer = AVSampleBufferAudioRenderer()

    /// D4b-1: PCM audio tap. Tees decoded audio at BOTH enqueue sites into a PTS-keyed, card-ready
    /// (int32 interleaved) ring buffer, WITHOUT altering what the renderer receives. Read by D4b-2's
    /// DeckLink audio callback; nothing is sent to the card yet. Captured as a local in the enqueue
    /// closures (like the renderers) so it never crosses the main-actor boundary.
    public let audioTap = AudioTapBuffer()

    /// What the DECODER — not AVFoundation's inspector — knows about this source's audio.
    ///
    /// ── WHY THIS EXISTS. ⚠️ THE CONDITION NAMED HERE IS NO LONGER TRUE — SEE BELOW ────────────
    ///
    /// This was added because `metadata.audioTracks` WAS blind on the libav path, and silently so.
    /// `MediaInspector` reads an AVURLAsset, and `loadMXF` never calls it at all (AVFoundation
    /// cannot open MXF), so `metadata.audioTracks` was EMPTY for every MXF — including the ones
    /// playing audio perfectly. Anything that read emptiness as "this file has no audio" was
    /// therefore wrong on a headline format for this app.
    ///
    /// ── WHAT CHANGED, AND WHEN ────────────────────────────────────────────────────────────────
    ///
    /// **2026-08-31, `8492039`** — `applyLibavMetadata` gained a companion, `applyLibavAudioTrack`,
    /// which fills ONE row on the libav path from `LibavAudioSource.AudioInfo`. An MXF stopped
    /// showing an empty Audio section.
    ///
    /// **2026-08-31, the multi-stream enumeration** — that companion now fills one row PER audio
    /// stream, so a four-track MXF has four. `metadata.audioTracks` is no longer blind on this
    /// path at all: it is complete, for description.
    ///
    /// **2026-08-31, the stream switch** — and now for SELECTION too: `audioTrackCount` is sourced
    /// per path (libav's stream count here, `AVAssetTrack`s there) and `selectAudioTrack` binds a
    /// new decoder. `audioTracks` is still empty on this path — it is an `AVAssetTrack` list and
    /// AVFoundation is still blind to MXF — which is exactly why the COUNT could not keep coming
    /// from it. See `audioTrackCount`.
    ///
    /// ── ⚠️ AND THE REASON SURVIVES ITS ORIGIN STORY, SO DO NOT DELETE THIS ────────────────────
    ///
    /// EMPTINESS STILL CANNOT ANSWER THE QUESTION. A file with no audio stream and a file whose
    /// metadata has not landed yet both present an empty `audioTracks`, and the rows arrive AFTER
    /// the decoder has sized the meters' bars, so the window is real rather than theoretical. A
    /// LIVE source never produces rows of its own — `MediaInspector` needs an `AVURLAsset` and a
    /// push source is not one — and worse, the rows sitting there may describe the last FILE this
    /// deck opened, since `metadata` is not cleared when a stream takes the picture over. So on a
    /// live source the row count is not merely uninformative, it is someone else's answer. That is
    /// why `audioTrackFaceLabel` reads this and why the meters' role closure asks
    /// `LiveSource.connected` before it looks at `audioTracks` at all.
    ///
    /// The distinction that matters to a reader is between "no audio" and "don't know yet", and
    /// only the decode path can tell them apart, because it is the thing that opened the stream.
    /// Both paths set this: libav from `LibavAudioSource.open()`, AVFoundation from whether an
    /// audio track output could be added. Meters key their empty state off it — showing silent
    /// bars for a file that has audio, or "NO AUDIO" for one whose audio simply has not started,
    /// are both lies a colourist would act on.
    @Published public private(set) var audioPresence: AudioPresence = .unknown {
        didSet { updateCardAudioRoute() }
    }

    private var asset: AVURLAsset?
    private var videoTrack: AVAssetTrack?
    /// The source's signaled range (from the format description), captured once
    /// per load. Combined with `rangeOverride` to derive the effective range.
    private var sourceRange: MediaInspector.SourceColorRange = .untagged
    /// User range assertion. Transient per-file: reset to `.auto` on each load.
    @Published public private(set) var rangeOverride: RangeOverride = .auto
    /// Effective full-range flag fed to the shader (override resolves source
    /// range). The decode delivers the file's stored codes (`fileChroma`); this flag —
    /// not the buffer format — decides whether the shader expands (legal/video) or
    /// passes through (full). Published for the UI.
    @Published public private(set) var effectiveIsFullRange: Bool = false
    /// Thread-safe mirror of `effectiveIsFullRange` for the render thread
    /// (CVDisplayLink), which cannot touch main-actor state.
    private nonisolated let rangeLock = NSLock()
    private nonisolated(unsafe) var effectiveRangeMirror = false
    /// Active full-range chroma convention (decode property). Default Resolve —
    /// the common case for this audience; full-swing/spec path retained. No
    /// runtime control yet — this is just the default + an inspector readout.
    @Published public private(set) var fullRangeChromaConvention: FullRangeChromaConvention = .defaultConvention
    /// Render-thread mirror of `fullRangeChromaConvention` (guarded by `rangeLock`).
    private nonisolated(unsafe) var chromaConventionMirror: Int32 = FullRangeChromaConvention.defaultConvention.rawValue
    /// Convention rawValue, readable from the render thread (CVDisplayLink).
    public nonisolated func currentChromaConventionRaw() -> Int32 {
        rangeLock.lock(); defer { rangeLock.unlock() }
        return chromaConventionMirror
    }
    /// EVERY audio track the asset carries, in the order AVFoundation returns them (file order).
    ///
    /// ⚠️ THIS USED TO BE A SINGLE `audioTrack` SET FROM `loadTracks(…).first`, AND THAT WAS A
    /// PLAYBACK GAP, NOT A DISPLAY ONE. A file with mono + stereo + 5.1 had two of its three tracks
    /// unreachable: not decoded, not rendered, not tapped, not sent to SDI. The inspector listed all
    /// three (it enumerates the asset directly — see `MediaInspector.audioTracks`), so the two were
    /// describing different things and only the inspector was complete.
    ///
    /// ⚠️ EMPTY ON THE libav PATH, AND NO LONGER A STATEMENT ABOUT SELECTABILITY. AVFoundation
    /// cannot open MXF, so `loadMXF` leaves this empty — but the libav path now offers a choice of
    /// its own, backed by `libavAudioInfo` rather than by this. Read this ONLY for the AVFoundation
    /// audio reader; for "how many can the user pick between" read `audioTrackCount`, which is
    /// sourced per path.
    private var audioTracks: [AVAssetTrack] = []

    /// Which audio track is monitored — the one that feeds the audio renderer AND the tap, and
    /// therefore the meters and DeckLink too. Reset to 0 on every load: a track index carried
    /// across files is a claim about material no longer open.
    ///
    /// ── ⚠️ AN ARRAY POSITION, SHARED BY BOTH PATHS, AND DELIBERATELY NOT BRANCHED ─────────────
    ///
    /// It indexes `audioTracks` on the AVFoundation path and `libavAudioInfo.streams` on the libav
    /// one, and everything that reads it reads it the same way regardless: the meters' role lookup
    /// (`metadata.audioTracks[selected].roles`), the inspector's monitored mark, the toolbar face
    /// label, and `meterModel.sourceIdentity`. Splitting it in two would mean four call sites each
    /// asking which path they are on.
    ///
    /// ⚠️ WHICH MAKES ONE INVARIANT LOAD-BEARING: ROW N IS DECODED STREAM N. On the libav path the
    /// inspector rows are built from `libavAudioInfo.streams` in `AVStream` order
    /// (`applyLibavAudioTrack`), and `selectLibavAudioStream` translates position N through
    /// `streams[N].streamIndex` — the same array — so the row the panel marks as monitored is the
    /// stream the decoder is bound to. The `AVStream` index is NOT this number and must never be
    /// stored here; see `AudioTrackInfo.sourceStreamIndex`.
    @Published public private(set) var selectedAudioTrackIndex: Int = 0

    /// How many audio tracks the user can choose between — 0 where no choice can be OFFERED, which
    /// is not the same as "no audio" (a live source decodes audio and offers nothing). The UI shows
    /// a disabled control at 0 or 1 rather than hiding it — that a file has one audio track is
    /// worth knowing, and a control that appears and disappears is not.
    ///
    /// ── ⚠️ SOURCED PER PATH, AND NOT FROM `metadata.audioTracks` ──────────────────────────────
    ///
    /// It branches on `useLibav` for the same reason `beginReading` and `selectAudioTrack` do: the
    /// thing being counted is the thing the engine can BIND A DECODER TO, and on the libav path
    /// that is a libav stream, not an `AVAssetTrack`. Counting `audioTracks` here reported 0 while
    /// four MXF streams were selectable.
    ///
    /// ⚠️ AND NOT FROM `metadata.audioTracks`, WHICH LOOKS LIKE THE SAME NUMBER AND IS NOT.
    /// Two reasons, both load-bearing:
    ///
    /// 1. The inspector's list is COMPLETE even where the engine cannot honour a switch, and
    ///    `InspectorPanel` gates row selectability on THIS count precisely to preserve that
    ///    distinction — its comment says so. Sourcing one from the other collapses it: every row
    ///    the inspector can describe would look clickable, including on paths that can bind nothing.
    /// 2. On the AVFoundation path `metadata` is assigned from a DETACHED `Task` in `loadAsset`,
    ///    so it is nil for a window after load. The count would read 0 there and the toolbar
    ///    control would appear inert and then come alive — a flicker on every file open.
    public var audioTrackCount: Int {
        useLibav ? (libavAudioInfo?.streams.count ?? 0) : audioTracks.count
    }

    /// The monitored track. Nil for video-only files and on the libav path.
    private var audioTrack: AVAssetTrack? {
        audioTracks.indices.contains(selectedAudioTrackIndex) ? audioTracks[selectedAudioTrackIndex] : nil
    }
    /// The VIDEO reader. Since audio was decoupled this carries exactly one output — the video
    /// track — so a `startReading` failure here is unambiguously the video's fault.
    private var reader: AVAssetReader?

    /// The AUDIO reader — a SECOND `AVAssetReader` over the same asset, carrying only the selected
    /// audio track's output.
    ///
    /// ── WHY AUDIO HAS ITS OWN READER ──────────────────────────────────────────────────────────
    ///
    /// `AVAssetReader` outputs are frozen at `startReading()` — MEASURED: `canAdd` returns true
    /// before the start and false after — so with both tracks on one reader, changing which audio
    /// track is read meant rebuilding the whole thing, which meant re-seeking the VIDEO for a
    /// purely audio-side decision. That is what made a track switch stutter the picture.
    ///
    /// Two readers make the switch free for video: the audio reader is rebuilt and the video reader
    /// is not touched at all. It also removes a hazard that predates the selector — the two outputs
    /// used to share one reader, and `startReading()` is all-or-nothing, so an audio track the
    /// reader refused took the PICTURE down with it (MEASURED in the wild: an ARRI ALEXA Mini
    /// ProRes 4444 XQ whose 5-channel LPCM track advertises channel layout tag 0xFFFF0000 —
    /// `kAudioChannelLayoutTag_Unknown` ORed with a channel count of ZERO while its own ASBD says
    /// 5 — failing -11800 / paramErr -50 seven times in one session, with the tester looking at a
    /// black screen). The retry-without-audio dance that worked around that is GONE: a malformed
    /// audio track can no longer reach the video reader to break it.
    ///
    /// ⚠️ THIS DOES NOT INTRODUCE DRIFT, AND THE REASON IS STRUCTURAL. Neither reader is a clock.
    /// Both renderers hang off the ONE `AVSampleBufferRenderSynchronizer`, and every buffer carries
    /// its SOURCE pts, which comes from the file and not from how far a reader happens to have got.
    /// The synchronizer presents each buffer when its pts is due against a single timebase, so a
    /// reader running ahead or behind changes only its own QUEUE DEPTH, never presentation time.
    /// The failure mode two readers can produce is starvation (a dropout, which self-heals on the
    /// next buffer), not accumulating skew. Contrast the DeckLink audio callback, where host and
    /// card clocks genuinely do diverge and an anchor loop is required — there are two clocks there;
    /// here there is one.
    ///
    /// This also mirrors what the libav path has always done: `LibavFrameSource` and
    /// `LibavAudioSource` are independent demuxers armed separately against the same synchronizer.
    /// The AVFoundation path now has the same shape.
    private var audioReader: AVAssetReader?
    /// The current file's video `FrameSource`. The file decode now flows through
    /// this (Stage 1 seam): it owns the video pump and emits frames via
    /// `onVideoFrame`, which we route to the display renderer + Metal tap below.
    /// Recreated per reading session (a seek retires the old one via `stop()`).
    private var currentSource: FileFrameSource?
    /// The libav-backed video source, used for formats VideoToolbox can't decode
    /// (DNxHR). Stage 2b first light: a single static frame. When set, the
    /// AVFoundation decode path is bypassed for this file.
    private var libavSource: LibavFrameSource?
    /// The libav audio sibling — decodes the DNx file's audio to PCM on the shared
    /// `audioRenderer` (same synchronizer → A/V sync). Nil if the file has no audio.
    private var libavAudioSource: LibavAudioSource?

    /// What `LibavAudioSource.open()` reported for the current file. Nil on the AVFoundation path,
    /// for video-only files, and before the audio is opened.
    ///
    /// ⚠️ THIS USED TO BE RETURNED TO `beginLibavReading` AND DISCARDED, AND THAT WAS THE GAP.
    /// A switch needs two things the engine had no record of: how many streams there are
    /// (`audioTrackCount`) and, for array position N, which `AVStream` index to bind
    /// (`streams[N].streamIndex`). Both are read off the enumeration `open()` already performed —
    /// nothing re-demuxes and nothing opens a second context to answer them.
    ///
    /// ⚠️ ITS `decoded` MEMBER GOES STALE ON A SWITCH, BY DESIGN — it is a snapshot of what was
    /// bound at open. The monitored stream is `streams[selectedAudioTrackIndex]`. See the note on
    /// `LibavAudioSource.AudioInfo`.
    private var libavAudioInfo: LibavAudioSource.AudioInfo?
    /// Set in `loadAsset` when the file's codec needs the libav path (DNxHR).
    private var useLibav = false
    /// Whether the open file is read through libav (an MXF, a DNx `.mov`, the container route), for the Inspector's audio
    /// stats, which pick their own reader by the same route rather than a second rule (docs/AUDIO_STATS_PLAN.md §4). Read
    /// only; the stats never touch this engine's readers.
    public var readsThroughLibav: Bool { useLibav }
    /// This file is read through libav because AVFoundation exposes no video track for it and its video
    /// `stsd` is longer than its entries (`ContainerSlackRoute`). Decided in phase 1, set at the commit;
    /// with an MXF, the only thing that turns on the ProRes VideoToolbox route in the libav sources
    /// (`proResVideoToolbox(for:)`). False for every file AVFoundation can play.
    private var containerSlackRoute = false
    /// Whether the libav sources decode this file's ProRes through VideoToolbox (`ProResVideoToolboxDecoder`):
    /// an MXF, or a `.mov` the container route sent to libav — every ProRes Manifold reads through libav.
    /// The sources act on it only for a ProRes stream, so a DNx MXF decodes exactly as before. libav's
    /// software ProRes decoder stays open behind it as the fallback. Decided 2026-10-16 (docs/BUGS.md,
    /// *ProRes MXF decodes in software*). False for every file AVFoundation plays.
    private func proResVideoToolbox(for url: URL) -> Bool {
        containerSlackRoute || url.pathExtension.lowercased() == "mxf"
    }
    /// Whether that route also does what libav's decoder did for the file before it: tag each buffer per axis from the
    /// container, else the ProRes frame header, and run the once-per-file `[LIBAV-COLOR]` check against the header.
    /// True for an MXF, which libav decoded until 2026-10-17, so its tags, log line and readout are unchanged. False for
    /// the container route, which has decoded through VideoToolbox since it began and keeps exactly what it had.
    private func proResHeaderColor(for url: URL) -> Bool {
        !containerSlackRoute && url.pathExtension.lowercased() == "mxf"
    }
    /// The routed file's AVFoundation asset — no video track — kept ONLY to read its metadata
    /// (`mergeContainerRouteMetadata`). Never decoded from; `asset` stays nil, as for MXF.
    private var containerRouteMetadataAsset: AVURLAsset?
    /// The routed file's video sample-entry fourCC (libav's `codec_tag`), for the inspector's codec name.
    private var containerRouteSampleEntry: FourCharCode = 0
    /// THE FILE'S RESOLVED CHROMA (Stage 3b S2; CLAUDE.md, the native-chroma rule): `x420`, `x422`
    /// or `x444`, 10-bit biplanar, video range, or for a full-range H.264 / HEVC stream `xf20` / `xf22` (`420f` at 8-bit
    /// 4:2:0), from `FileChromaProbe` once per load and BEFORE either decoder is built. Every consumer below reads
    /// `videoPixelFormat`, so the scrub producer and the playback source decode the same format by construction, never by
    /// two constants agreeing.
    /// Range expansion stays in the shader. ⚠️ THE RANGE IN THE FORMAT IS NOT JUST A LABEL for H.264 / HEVC: VideoToolbox
    /// converts the picture to it, so a full-range stream must be asked for at full range to be handed over as stored
    /// (`FileChromaResolver.decodesFullRange`). ProRes comes as stored either way it is flagged. An 8-bit
    /// source is NOT carried exactly: VideoToolbox widens it full-scale (≈ v·1023/255, not ×4), so its
    /// AVFoundation frames are flagged (`eightBitSource`, `SourceBitDepth`) and the shader takes them
    /// back to ×4 (§6.10, *8-bit sources mapped exactly ×4*). libav files are not flagged: sws is ×4.
    /// An 8-bit 4:2:0 file is decoded to `420v` instead, because VideoToolbox's `x420` filters its chroma vertically;
    /// the shader takes those samples ×4 the same way (`FileChromaResolver.carrier(for:eightBitSource:)`).
    private var fileChroma: ResolvedChroma = .undetermined
    private var videoPixelFormat: OSType { fileChroma.pixelFormat }
    /// The first frame of a playback session is checked against the request once per file
    /// (`checkDeliveredFormat`). Main only.
    private var deliveredFormatChecked = false
    /// The video format description AVFoundation read for a libav-routed `.mov` (DNx), handed to both
    /// libav decoders for the DNxHR 4:4:4 plug-in route: the file's own `ADHR`, range and colour
    /// instead of the MXF-derived synthesis (docs/BUGS.md, the DNxHR 444 `.mov` range entry). nil for
    /// MXF and for every AVFoundation-decoded file. Set at load, cleared at unload.
    private var libavFileFormatDescription: CMVideoFormatDescription?
    private var timeObserver: Any?
    private let videoPumpQueue = DispatchQueue(label: "com.graviton.manifold.pump.video")
    private let audioPumpQueue = DispatchQueue(label: "com.graviton.manifold.pump.audio")

    /// Increments each new reading session; a pump checks its captured token
    /// against this and stops if it's been superseded (e.g. by a seek).
    private let sessionToken = SessionToken()

    /// Retirement authority for the AUDIO pump, SEPARATE from `sessionToken`.
    ///
    /// ⚠️ THE SEPARATION IS THE WHOLE POINT AND MUST NOT BE COLLAPSED. A track switch has to retire
    /// the audio pump WITHOUT retiring the video pump — bumping the shared token would stop the
    /// FrameSource mid-playback, which is precisely the stutter this change exists to remove.
    /// `beginReading` bumps BOTH (a seek moves both readers); `selectAudioTrack` bumps only this one.
    ///
    /// ⚠️ AND IT GOVERNS THE libav AUDIO PUMP TOO, WHICH IT DID NOT ALWAYS. `beginLibavReading`
    /// armed `LibavAudioSource` on `sessionToken`, so on the MXF/DNxHR path this token had no audio
    /// pump to retire and the VIDEO token had two — the exact collapse the paragraph above forbids,
    /// on the one path that never got the split. Both paths now establish audio currency here, and
    /// nothing arms an audio pump on `sessionToken`.
    ///
    /// Nonisolated so the automatic-flush observer can note, on the thread that posts it, which arm the flush hit.
    nonisolated private let audioSessionToken = SessionToken()

    /// ── THE THIRD TOKEN: retirement authority for the SCRUB PRODUCER ──────────────────────────
    ///
    /// Sits beside the two above because it is the same idiom for the same reason, and putting it
    /// here rather than inventing view-side counters is the actual simplification: deleting the
    /// scrub handoff removes three ad-hoc generation checks from `ContentView`, and this is the one
    /// thing that replaces them. ⚠️ **That is a RELOCATION, not a removal.** The asynchrony those
    /// checks existed for is a property of having an out-of-band frame producer, and the producer
    /// is not going away — it moved from a `CGImage` behind a `Task` to a `CVPixelBuffer` behind a
    /// seek completion.
    ///
    /// Bumped on producer teardown and on every load commit.
    private let scrubToken = SessionToken()

    /// The scrub seam. Nil when no producer exists for this source — which in Stage 1 is every
    /// file (the flag is off) and, once the flag is on, still every MXF: AVFoundation cannot open
    /// MXF at all, so that half waits for the libav producer in Stage 3 and keeps the overlay.
    private var scrubCoalescer: ScrubCoalescer?

    /// Called on MAIN with each scrub frame that survives the delivery-side token check. Wired to
    /// `MetalVideoRenderer.presentImmediate` in `DeckRegistry.configure`, alongside `onVideoFrame`
    /// and `onFlush` — the same shape, for the same reason: the renderer lives in the app target.
    public var onScrubFrame: ((CVPixelBuffer, Double) -> Void)?

    public init() {
        #if MANIFOLD_CARDCLOCK
        // Card-clock measurement (pre-ship removal, docs/BUGS.md; docs/CARD_CLOCK_FINDINGS.md): a named output device for this
        // run, so the built-in output can be measured without changing the system default. Neither DEBUG (never reaches this
        // package in Profile) nor MANIFOLD_TELEMETRY (defined in Release too): the condition is set only on the measurement
        // build's xcodebuild command line, so every other build compiles this out.
        if let uid = ProcessInfo.processInfo.environment["MANIFOLD_CARDCLOCK_AUDIO_DEVICE_UID"] {
            audioRenderer.audioOutputDeviceUniqueID = uid
            print("[CARDCLOCK] audio renderer device read-back: \(audioRenderer.audioOutputDeviceUniqueID ?? "nil")")
        }
        if ProcessInfo.processInfo.environment["MANIFOLD_CARDCLOCK_LOG"] == "1" { startPumpWatch(); observeAudioRenderer() }
        #endif
        synchronizer.addRenderer(audioRenderer)
        startRendererWatchdog()
        // A change of output device flushes the audio renderer on AVFoundation's own initiative, and after that flush the renderer
        // never calls the file pump again: the sound, SDI's included, stops until a seek (docs/CARD_CLOCK_FINDINGS.md §10.17). The arm
        // the flush hit is noted here, on the posting thread; the handler runs on main. Weak, as the rate observer below.
        audioFlushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: audioRenderer, queue: nil
        ) { [weak self] note in
            guard let self else { return }
            let flushTime = (note.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue
            let arm = self.audioSessionToken.peek()
            DispatchQueue.main.async { MainActor.assumeIsolated { self.audioRendererFlushedAutomatically(flushTime: flushTime, arm: arm) } }
        }
        // Every rate change, from whichever of the many `rate` / `setRate` sites made it: the app's display
        // renderer stops its link while paused, and Play must restart it even when no new frame is enqueued
        // (the queue may already hold the frames Play needs). Weak: the observer must not keep the engine.
        rateObserver = NotificationCenter.default.addObserver(
            forName: AVSampleBufferRenderSynchronizer.rateDidChangeNotification, object: synchronizer, queue: nil
        ) { [weak self] _ in self?.onClockRateChange?() }
    }

    deinit {
        rendererWatchdogTimer.cancel()
        if let rateObserver { NotificationCenter.default.removeObserver(rateObserver) }
        if let audioFlushObserver { NotificationCenter.default.removeObserver(audioFlushObserver) }
    }

    nonisolated(unsafe) private var audioFlushObserver: NSObjectProtocol?

    /// Called on the synchronizer's notification thread whenever its rate changes. Set once, at window setup.
    public nonisolated(unsafe) var onClockRateChange: (() -> Void)?
    nonisolated(unsafe) private var rateObserver: NSObjectProtocol?

    /// Adopt a display renderer as this engine's video output.
    ///
    /// THE REMOVE IS LOAD-BEARING, not tidiness. `addRenderer` accumulates: the synchronizer keeps
    /// every renderer ever added and drives them all, while `videoRenderer` — which the decode
    /// pumps enqueue into — only ever points at the LAST one. So a second attach left the previous
    /// renderer permanently on the synchronizer's clock, being timed but never fed, and nothing
    /// released it.
    ///
    /// This was invisible before per-window engines because one engine saw exactly one attach.
    /// It stops being invisible the moment a `SampleBufferNSView` is rebuilt (a re-hosted view, a
    /// surface recreated by SwiftUI) — each rebuild would add another orphan. Removing first makes
    /// attach IDEMPOTENT and the renderer set exactly one element, which is what every other line
    /// in this class already assumes.
    ///
    /// Re-attaching the SAME renderer is a no-op remove followed by a re-add, which is harmless.
    public func attach(renderer: AVSampleBufferVideoRenderer) {
        if let previous = videoRenderer {
            synchronizer.removeRenderer(previous, at: synchronizer.currentTime())
        }
        self.videoRenderer = renderer
        synchronizer.addRenderer(renderer)
        #if MANIFOLD_CARDCLOCK
        observePacingRenderer(renderer)
        #endif
    }

    /// The synchronizer's current playback time, readable from any thread
    /// (e.g. a CVDisplayLink render loop). The synchronizer handles its own
    /// thread-safety for this call, so it is nonisolated despite @MainActor.
    public nonisolated func currentSyncTime() -> CMTime {
        synchronizer.currentTime()
    }

    // MARK: - The card as master clock (docs/CARD_CLOCK_FINDINGS.md §10)

    // A file with no audio track (Stage 1a), or a file with sound at either destination (Stage 1b and Stage 2; on by default since
    // 0.9.3, `CardClockAudio.stage1b`, `MANIFOLD_CARDLOCK_1B=0` turns it off and sound is then exactly as at Stage 1a). While output runs,
    // once a second, the synchronizer is written onto the card's line, so the pull (`deckLinkPullSlotLocked`) sees a clock that advances
    // one card frame per slot and a frame can no longer slip. Every reader of the clock is unchanged. With output off none of this acts:
    // no timer exists, and no second synchronizer.
    //
    // ── WITH SOUND THE AUDIO RENDERER LEAVES THIS SYNCHRONIZER (§10.2) ─────────────────────────
    // Attached, it times the clock from the Mac's device, and every rate write mutes it for 50–60 ms. So it moves to `audioSynchronizer`,
    // which runs at 1× on the device and takes every transport move (`setTransportRate`, `parkTransport`), and the picture's
    // synchronizer is left on the host clock for the card to steer. The renderer keeps pacing the pump and the tap exactly as before.
    // It cannot be on no synchronizer: it would stop taking buffers, the pump would stall and the tap would run dry.
    //
    // MAIN ACTOR, AND THAT IS WHAT MAKES A WRITE SAFE. Every transport write is on main too, so a tick cannot land between a pause
    // and its rate 0 and start the clock again.
    nonisolated private let cardSamples = CardClockSampleRing()
    private var cardSteering: CardClockSteering?
    private var cardTimer: DispatchSourceTimer?
    /// The rate on the synchronizer is the card's, not the transport's: leaving card lock must put 1.0 back.
    private var cardSteered = false
    private var cardWait: CardClockSteering.Wait?
    private var cardStats = (ticks: 0, worst: 0.0, audioWorst: 0.0)
    /// The sound's own clock while the renderer is off the picture's. Nil with output off, always.
    private var audioSynchronizer: AVSampleBufferRenderSynchronizer?
    /// A renderer move is in flight. `removeRenderer` finishes later, and adding to a second synchronizer before it has is an exception.
    private var cardAudioMoving = false

    // ── STAGE 2 (docs/CARD_CLOCK_FINDINGS.md §10.27) ─────────────────────────────────────────────
    // Output on, a file with sound (AVFoundation arm), either destination: the renderer is on `audioSynchronizer` as at 1b, its sound goes
    // through `cardResample` (after the tap), and `stage2Tick` steers ρ so the content heard is the content on the SDI wire, `w`, from the
    // bridge's picture line and the card's stamps. A Play starts the sound when the wire's first moving frame does (`stage2Pending`); a
    // destination flip is a mute flip and nothing else. With `CardClockStage2.enabled` false, or output off, none of this acts.
    nonisolated private let pictureLine = CardPictureLineBox()
    /// The current AVFoundation arm's resampler. Nil with Stage 2 off and on the libav path.
    private var cardResample: CardAudioResample?
    /// The renderer is on (or moving to) its own clock, so a new arm's resampler starts active.
    private var cardResampleWanted = false
    private var cardAudioSteering = CardAudioSteering()
    private var stage2Timer: DispatchSourceTimer?
    private var stage2FrameSeconds = 0.0
    /// A Play waiting for the SDI picture to move: the newest completed slot at the Play (a line must start after it) and its host time.
    private var stage2Pending: (slot: Int64, host: Double)?
    /// Host time the sound's clock was told to start at; no steering until it has run a little.
    private var stage2StartsAt = 0.0
    private var stage2LastStep: Double?
    private var stage2DeviceUID: String?
    private var stage2Counts = (starts: 0, lateStarts: 0, timeouts: 0, coarse: 0, integratorResets: 0, slips: 0, refused: 0, rereads: 0)
    /// The last picture line a start or a correction refused (`CardClockStage2Guard`), so the refusal is logged once per line, not at 10 Hz.
    private var stage2RefusedSerial: UInt64?
    /// The picture line the steering last acted on. A different one while steering is a slip (`CardClockStage2.slipBound`). Set by a
    /// start, nil after a start without a line.
    private var stage2SteerSerial: UInt64?
    /// A Pause's delayed stop of the sound's clock. Cancelled by every transport write and renderer move (`cancelStage2Stop`), so it
    /// fires only if nothing came since. Off main: main is busy for ~30 ms after a Pause, and a main-queue timer, strict or not, fired
    /// 28–33 ms late at every Pause of chain 22 (§10.29).
    private var stage2StopTimer: DispatchSourceTimer?
    private var stage2StopTicket: Stage2StopTicket?
    private static let stage2StopQueue = DispatchQueue(label: "manifold.stage2.stop", qos: .userInteractive)

    private func cancelStage2Stop() {
        stage2StopTicket?.cancel(); stage2StopTicket = nil
        stage2StopTimer?.cancel(); stage2StopTimer = nil
    }
    /// K (§10.27, set in §10.29): `e = m − (w + K)`. **From reported latencies, not measured** (Robbie, 2026-11-14): the output device's
    /// presentation latency as Core Audio reports it (device + stream + safety offset), on the assumption that the synchronizer's time is
    /// the sample handed to the device, not the one at its connector; the card's completion stamp is taken as the moment its frame is on
    /// the SDI connector (0). Both are UNKNOWN; the absolute offset is on the post-release list for an independent check. Per device,
    /// read again whenever the output device changes (`updateStage2K`).
    private var stage2K = 0.0
    /// The output device changed while steering: the first steering tick takes the new K by one position write, as a slip.
    private var stage2KChanged = false
    #if MANIFOLD_CARDCLOCK
    /// Measurement build only: a fixed K in place of the reported one.
    private static let stage2KOverride: Double? = Double(ProcessInfo.processInfo.environment["MANIFOLD_STAGE2_K_MS"] ?? "").map { $0 / 1000 }
    #else
    private static let stage2KOverride: Double? = nil
    #endif

    private func updateStage2K() {
        let old = stage2K
        if let k = Self.stage2KOverride {
            stage2K = k
            print(String(format: "[CARDLOCK] Stage 2: K %.3f ms (MANIFOLD_STAGE2_K_MS)", k * 1e3))
        } else if let uid = stage2DeviceUID, let lat = Self.outputLatency(uid: uid) {
            stage2K = lat.seconds
            print(String(format: "[CARDLOCK] Stage 2: K %.3f ms for %@ (device %u + stream %u + safety %u frames at %.0f Hz, as reported; card stamp to wire taken as 0)",
                         lat.seconds * 1e3, uid, lat.device, lat.stream, lat.safety, lat.rate))
        } else {
            stage2K = 0
            print("[CARDLOCK] Stage 2: K 0 (the output device's latency could not be read)")
        }
        if stage2K != old { stage2KChanged = true }
    }

    /// The output presentation latency Core Audio reports for the device with this UID.
    private nonisolated static func outputLatency(uid: String) -> (seconds: Double, device: UInt32, stream: UInt32, safety: UInt32, rate: Double)? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var cf = uid as CFString
        var id = AudioObjectID(0); var n = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafePointer(to: &cf) { q in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), q, &n, &id)
        }
        guard st == noErr, id != 0 else { return nil }
        func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
            var p = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0; var sz = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(obj, &p, 0, nil, &sz, &v) == noErr ? v : 0
        }
        let device = u32(id, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput)
        let safety = u32(id, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput)
        var p = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                                           mElement: kAudioObjectPropertyElementMain)
        var sz: UInt32 = 0; AudioObjectGetPropertyDataSize(id, &p, 0, nil, &sz)
        var streams = [AudioObjectID](repeating: 0, count: Int(sz) / MemoryLayout<AudioObjectID>.size)
        if !streams.isEmpty { AudioObjectGetPropertyData(id, &p, 0, nil, &sz, &streams) }
        let stream = streams.first.map { u32($0, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) } ?? 0
        var rate = 0.0; p = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
        sz = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(id, &p, 0, nil, &sz, &rate) == noErr, rate > 0 else { return nil }
        return (Double(device + stream + safety) / rate, device, stream, safety, rate)
    }

    /// The same for the renderer's device, nil meaning the system's default output. 0 if it cannot be read.
    fileprivate nonisolated static func outputLatencySeconds(ofDevice uid: String?) -> Double {
        if let uid { return outputLatency(uid: uid)?.seconds ?? 0 }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(0); var n = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &n, &id) == noErr, id != 0 else { return 0 }
        a.mSelector = kAudioDevicePropertyDeviceUID
        var name: Unmanaged<CFString>?; n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &name) == noErr, let name else { return 0 }
        return outputLatency(uid: name.takeRetainedValue() as String)?.seconds ?? 0
    }

    /// Stage 2 is steering this arm's sound.
    private var stage2Active: Bool { CardClockStage2.enabled && audioSynchronizer != nil && cardResample?.isActive == true }

    /// How often the steering writes the clock. 1 Hz everywhere but the measurement build, where `MANIFOLD_CARDLOCK_STEER_HZ` (1–60) can
    /// raise it to stress the write for the freeze (docs/CARD_CLOCK_FINDINGS.md §10.14; pre-ship removal of the variable).
    #if MANIFOLD_CARDCLOCK
    private static let cardSteerHz: Double = {
        let v = Double(ProcessInfo.processInfo.environment["MANIFOLD_CARDLOCK_STEER_HZ"] ?? "") ?? 1
        return v >= 1 && v <= 60 ? v.rounded() : 1
    }()
    private var cardWrites = 0
    private var cardLastWriteHost = 0.0
    #else
    private static let cardSteerHz = 1.0
    #endif

    /// SDK callback thread, once per frame.
    public nonisolated func noteCardFrame(slot: Int64, host: Double) { cardSamples.append(slot: slot, host: host) }

    /// SDK audio thread, on each moved timed slot (Stage 2, §10.27). A new line wakes a waiting Play at once.
    public nonisolated func notePictureLine(serial: UInt64, phi: Double, firstSlot: Int64, lastSlot: Int64, matched: Bool) {
        let fresh = pictureLine.store(CardPictureLine(serial: serial, phi: phi, firstSlot: firstSlot, lastSlot: lastSlot, matched: matched))
        guard fresh else { return }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.stage2ResolvePending() } }
    }

    /// Each output start, a mode change's included: its slots start again from 0.
    public func cardOutputBegan(frameSeconds: Double) {
        releaseCardClock(reason: "output restarted")
        cardSamples.reset()
        pictureLine.reset()
        stage2Pending = nil
        stage2SteerSerial = nil
        stage2FrameSeconds = frameSeconds
        cardSteering = CardClockSteering(frameSeconds: frameSeconds)
        startStage2Timer()
        updateCardAudioRoute()
        guard cardTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let hz = Self.cardSteerHz
        #if MANIFOLD_CARDCLOCK
        print(String(format: "[CARDLOCK] steering writes at %.0f Hz (MANIFOLD_CARDLOCK_STEER_HZ)", hz))
        #endif
        timer.schedule(deadline: .now() + 1, repeating: 1 / hz, leeway: .microseconds(Int(20_000 / hz)))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.cardClockTick() } }
        timer.resume()
        cardTimer = timer
    }

    public func cardOutputEnded() {
        cardTimer?.cancel(); cardTimer = nil
        stage2Timer?.cancel(); stage2Timer = nil
        stage2Pending = nil
        pictureLine.reset()
        releaseCardClock(reason: "output stopped")
        cardSteering = nil
        cardSamples.reset()
        updateCardAudioRoute()
    }

    /// There is sound to feed, whether or not it can be decoded. `.unknown` is neither: a load has not said yet.
    private var hasAudioToRoute: Bool {
        switch audioPresence {
        case .present, .unreadable: return true
        default: return false
        }
    }

    /// The card may steer this source: a file with nothing to hear, or, with Stage 1b switched on, one whose sound the card owns. A file
    /// sounding on the Mac stays on the Mac's device until Stage 2, and a live source (`hasMedia` false) has its own clock.
    /// THE ONE PLACE THE SWITCH IS READ FOR THE SOUND: off, this is never true with sound, so `updateCardAudioRoute` never moves the
    /// renderer, `audioSynchronizer` stays nil, and everything hung off them (the re-read, the anchor, the second rate write) cannot run.
    /// Stage 1c (docs/CARD_CLOCK_FINDINGS.md §10.22): with Stage 1b on, the card is a file's clock while it owns the sound, so the SDI
    /// bridge maps a file's sound to the card's timeline once per run and never steers it. Off, the bridge keeps the same runs and edges
    /// and steers inside a run, because the picture can slip. The same switch as `cardLockApplies`, read for the bridge at output start.
    public nonisolated static var sdiSoundOnCardTimeline: Bool { CardClockAudio.stage1b }

    /// Stage 2 (§10.27) drops "while the card owns the sound": a file with sound is on the card's clock at either destination. Only on
    /// the AVFoundation arm, whose 32-bit integer PCM the resampler takes; the libav arm (float) keeps 1c's rule.
    /// B5 (0.9.3): an audio-only file too. Its picture on the card is a held card or black (`DeckLinkService.setHeldPicture`) with a
    /// virtual frame timeline (`MetalVideoRenderer.noteDeckLinkVirtualPull`), so the clock, the sound's runs and Stage 2 are a video
    /// file's. Only with the gate on: with `MANIFOLD_CARDLOCK_1B=0` the card has no clock for it and 0.9.2's rule holds (the Mac plays it).
    private var cardLockApplies: Bool {
        guard hasMedia else { return false }
        if mediaKind == .audioOnly {
            return CardClockAudio.stage1b && (deckLinkOwnsAudio || (CardClockStage2.enabled && !useLibav)) && hasAudioToRoute
        }
        return mediaKind == .video && (audioPresence == .absent || (CardClockAudio.stage1b
            && (deckLinkOwnsAudio || (CardClockStage2.enabled && !useLibav)) && hasAudioToRoute))
    }

    /// Bring the renderer to where the state says it belongs. Safe from anywhere on main, as often as liked: it only acts on a difference.
    private func updateCardAudioRoute() {
        guard !cardAudioMoving else { return }   // the move's end calls this again
        let wanted = cardSteering != nil && cardLockApplies && hasAudioToRoute
        if wanted, audioSynchronizer == nil { moveAudioToOwnClock() } else if !wanted, audioSynchronizer != nil { moveAudioToPictureClock() }
    }

    private func moveAudioToOwnClock() {
        cardAudioMoving = true
        // Stage 2: the move flushes the renderer, so its sound is resampled from here on with nothing heard across the switch.
        cardResampleWanted = true
        if let box = cardResample { box.activate(); cardAudioSteering.carry(onto: box) }
        #if MANIFOLD_CARDCLOCK
        print(String(format: "[PUMPWATCH] 1b move to own clock begins at host %.6f, picture clock %.6f rate %.0f", CACurrentMediaTime(), CMTimeGetSeconds(synchronizer.currentTime()), synchronizer.rate))
        #endif
        let own = AVSampleBufferRenderSynchronizer()
        own.delaysRateChangeUntilHasSufficientMediaData = false   // a delayed start would part it from the picture before it began
        let began = CACurrentMediaTime()
        synchronizer.removeRenderer(audioRenderer, at: .invalid) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    own.addRenderer(self.audioRenderer)
                    // Moves made during the removal reached only the picture's clock, so this reads them from it.
                    // Stage 2, playing: parked at the picture's time and started with the SDI picture (`stage2ResolvePending`).
                    let playing = self.synchronizer.rate == 1 && self.cardResample?.isActive == true && CardClockStage2.enabled
                    own.setRate(playing ? 0 : self.synchronizer.rate, time: self.synchronizer.currentTime())
                    self.audioSynchronizer = own
                    // Not moving before the pending start is resolved: `stage2ResolvePending` drops a start asked for mid-move, and
                    // that left the sound parked after every output start made while playing (W6, §10.29).
                    self.cardAudioMoving = false
                    if playing { self.stage2Pending = (slot: -1, host: CACurrentMediaTime()); self.stage2ResolvePending() }
                    print(String(format: "[CARDLOCK] audio renderer on its own clock after %.1f ms, picture clock %.6f at rate %.0f",
                                 (CACurrentMediaTime() - began) * 1e3, CMTimeGetSeconds(self.synchronizer.currentTime()), self.synchronizer.rate))
                    self.updateCardAudioRoute()
                    self.rereadSoundAfterMove()
                }
            }
        }
    }

    private func moveAudioToPictureClock() {
        guard let own = audioSynchronizer else { return }
        cardAudioMoving = true
        cardResampleWanted = false
        stage2Pending = nil
        stage2SteerSerial = nil
        cancelStage2Stop()
        cardResample?.deactivate()
        #if MANIFOLD_CARDCLOCK
        print(String(format: "[PUMPWATCH] 1b move to picture clock begins at host %.6f, picture clock %.6f rate %.0f", CACurrentMediaTime(), CMTimeGetSeconds(synchronizer.currentTime()), synchronizer.rate))
        #endif
        let began = CACurrentMediaTime()
        own.removeRenderer(audioRenderer, at: .invalid) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.audioSynchronizer = nil
                    self.synchronizer.addRenderer(self.audioRenderer)
                    self.cardAudioMoving = false
                    print(String(format: "[CARDLOCK] audio renderer back on the picture clock after %.1f ms", (CACurrentMediaTime() - began) * 1e3))
                    self.updateCardAudioRoute()
                    self.rereadSoundAfterMove()
                }
            }
        }
    }

    /// A renderer taken off a synchronizer gives up what it held, and the pump refills it from where it had got to, so each move
    /// puts the tap about a second further on. The tap kept 4 s: parked, two moves pushed the frames at the clock out of it, and
    /// SDI was silent for up to 0.9 s after Play (§10.12). So a move with the clock stopped reads the sound again from the clock,
    /// as a track switch does. Running moves are left alone: re-reading there would drop the tap under SDI's cursor. A running
    /// move at output start still put the tap up to 4.87 s ahead, past the 4 s window, and the first run's sound was lost; the
    /// window is 8 s since 2026-11-12 (§10.26).
    private func rereadSoundAfterMove() {
        #if MANIFOLD_CARDCLOCK
        let acts = !cardAudioMoving && synchronizer.rate == 0 && hasMedia && hasAudioToRoute
        print(String(format: "[PUMPWATCH] 1b re-read after move %@ at host %.6f, picture clock %.6f rate %.0f, moving %@",
                     acts ? "READS AGAIN" : "skipped", CACurrentMediaTime(), CMTimeGetSeconds(synchronizer.currentTime()), synchronizer.rate, cardAudioMoving ? "yes" : "no"))
        #endif
        guard !cardAudioMoving, synchronizer.rate == 0, hasMedia, hasAudioToRoute else { return }
        // From the frame on screen, not the clock: parked, the frame shown is the one whose interval holds the clock, and SDI's
        // run at the next Play starts with that frame's last showing. Read from the clock, the samples between that frame's time
        // and the clock were never in the tap: Play after an output restart made while paused lost them (686 samples at clock
        // 10.041 on frame 10.027, s17-5994; CARD_CLOCK_FINDINGS.md §10.26). The seek's rule (`beginReading`, §10.23 item 1).
        let clock = synchronizer.currentTime()
        readSoundAgain(from: frameGrid.map { CMTimeMinimum(clock, $0.time(ofFrame: $0.frame(atSeconds: clock.seconds))) } ?? clock)
    }

    /// A new audio arm for the file at `time`, on either path, with the clock left as it is: the previous arm retired, the renderer
    /// flushed and the tap emptied (`teardownAudioReading`), then a reader and a pump from `time`. A track switch's route, at a time.
    private func readSoundAgain(from time: CMTime) {
        if useLibav {
            guard let source = libavAudioSource else { return }
            teardownAudioReading()
            let audioSession = audioSessionToken
            let audioToken = audioSession.next()
            source.arm(fromSeconds: time.seconds, isCurrent: { audioSession.isCurrent(audioToken) })
        } else {
            let offset = stage2ArmOffset(from: time.seconds)
            Task { await beginAudioReading(from: time, axisOffset: offset) }
        }
    }

    /// Stage 2: a re-read that keeps the clock lands its sound where the current arm's output axis has that content (`CardAudioResample`,
    /// "an axis offset"). 0 when Stage 2 is not steering.
    private func stage2ArmOffset(from content: Double) -> Double {
        guard stage2Active, let box = cardResample else { return 0 }
        let offset = box.outputTime(atContentTime: content) - content
        return offset.isFinite ? offset : 0
    }

    /// AVFoundation flushed the audio renderer by itself (`AVSampleBufferAudioRendererWasFlushedAutomatically`): the output device or
    /// route changed, or a rate change asked for it. The renderer then never calls the pump's request block again, while reading ready,
    /// so without this the file's sound, on the Mac and on SDI, stayed silent until a seek (docs/CARD_CLOCK_FINDINGS.md §10.17).
    ///
    /// Apple's documented response: resume enqueueing, after a flush serialized with the enqueueing (`AVSampleBufferAudioRenderer.h`).
    /// The feed resumes from the flush time the renderer reports, the first sample it threw away. The clock is NOT stopped: Apple's
    /// other variant (stop, set the clock to the flush time, restart) would hold the picture, and the picture is the reference. With
    /// the clock running, the renderer drops what is already past, so it sounds like a short mute, the variant Apple describes for a
    /// running timebase. The re-read flushes again, behind a token bump, which is the serialization the header asks for.
    ///
    /// Skipped, and said so, when the arm the flush hit is no longer current (a seek, a track switch or a re-read has already built a
    /// new one from its own time), when no file arm exists (a live source pushes and resumes by itself), and while a Stage 1b renderer
    /// move is in flight (the move re-reads at its end when it should). One line per occurrence, ungated.
    private func audioRendererFlushedAutomatically(flushTime: CMTime?, arm: Int) {
        let clock = synchronizer.currentTime()
        var from = flushTime.flatMap { $0.isNumeric ? $0 : nil } ?? clock
        // Stage 2: the flush time is on the renderer's timeline, the resampler's output axis; the reader wants content. A new default
        // output has its own rate against the card, so the integrator starts again.
        if stage2Active, let box = cardResample, let own = audioSynchronizer {
            let out = flushTime.flatMap { $0.isNumeric ? $0.seconds : nil } ?? own.currentTime().seconds
            from = CMTime(seconds: box.contentTime(atOutputTime: out), preferredTimescale: 1_000_000_000)
            let uid = Self.outputDeviceUID(audioRenderer)
            if uid != stage2DeviceUID {
                print("[CARDLOCK] Stage 2: output device \(stage2DeviceUID ?? "nil") → \(uid ?? "nil"): integrator reset")
                stage2DeviceUID = uid
                updateStage2K()
                cardAudioSteering.resetIntegrator(resample: box)
                stage2Counts.integratorResets += 1
            }
        }
        let fileArm = hasMedia && (useLibav ? libavAudioSource != nil : audioReader != nil)
        let skip: String? = !fileArm ? "no file audio arm" : !audioSessionToken.isCurrent(arm) ? "already re-armed since"
            : cardAudioMoving ? "a renderer move is in flight" : nil
        print(String(format: "[AUDIO-FLUSH] the audio renderer was flushed automatically at host %.6f: flush time %@, clock %.6f at rate %.2f; %@",
                     CACurrentMediaTime(), flushTime.map { String(format: "%.6f", CMTimeGetSeconds($0)) } ?? "not reported",
                     CMTimeGetSeconds(clock), synchronizer.rate,
                     skip.map { "not re-read (\($0))" } ?? String(format: "reading the sound again from %.6f", CMTimeGetSeconds(from))))
        guard skip == nil else { return }
        readSoundAgain(from: from)
    }

    /// Every file transport rate, so the sound's own clock takes the same move. Live sources write `synchronizer` directly: the renderer is never moved for them.
    private func setTransportRate(_ rate: Float) {
        let pictureAt = synchronizer.currentTime().seconds
        synchronizer.rate = rate
        cancelStage2Stop()
        guard let own = audioSynchronizer else { return }
        // Stage 2: Play from a stop waits for the SDI picture to move, and starts the sound with it (§10.27 item 4).
        if rate == 1, own.rate == 0, stage2Active, !cardAudioMoving {
            stage2Pending = (slot: cardSamples.snapshot().last?.slot ?? -1, host: CACurrentMediaTime())
            stage2ResolvePending()
            return
        }
        stage2Pending = nil
        // Stage 2: a Pause stops the window's picture at once, but the frames already handed to the card keep the SDI picture moving
        // for the wire's lag (about 100 ms). The sound follows the SDI picture, so it stops when the wire reaches the paused frame. Stopped
        // at once, it would stop that much content short of the SDI picture, and the next Play would have to skip it to rejoin the wire.
        if rate == 0, own.rate == 1, stage2Active, !cardAudioMoving, let stop = stage2WireHost(content: pictureAt) {
            let now = CACurrentMediaTime()
            if stop > now + 0.002 {
                // A strict timer: `asyncAfter` on main fired 39.5 ms late at the smoke (sm22-5994, due 85.3 ms).
                let ticket = Stage2StopTicket(own)
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: Self.stage2StopQueue)
                timer.schedule(deadline: .now() + (stop - now), leeway: .microseconds(500))
                timer.setEventHandler { @Sendable in   // not main's: it runs on the stop queue
                    timer.cancel()
                    guard ticket.fire() else { return }
                    let at = CACurrentMediaTime()
                    print(String(format: "[CARDLOCK] Stage 2: Mac sound stopped with the SDI picture, %.1f ms after the Pause (due %.1f ms)",
                                 (at - now) * 1e3, (stop - now) * 1e3))
                }
                cancelStage2Stop()
                stage2StopTicket = ticket
                stage2StopTimer = timer
                timer.resume()
                return
            }
        }
        own.rate = rate
    }

    /// Stage 2: the host time the SDI wire carries `content` (plus K), from the current picture line and the card's line. Nil without a
    /// current matched line.
    private func stage2WireHost(content: Double) -> Double? {
        guard let line = pictureLine.read(), line.matched,
              let fit = CardClockLine.fit(cardSamples.snapshot(), frameSeconds: stage2FrameSeconds), line.lastSlot > fit.newestSlot else { return nil }
        return fit.host(atCardTime: content - stage2K - line.phi)
    }

    /// Stop the transport at `time`, as `setTransportRate` does for a rate.
    private func parkTransport(at time: CMTime) {
        stage2Pending = nil
        cancelStage2Stop()
        synchronizer.setRate(0, time: time)
        audioSynchronizer?.setRate(0, time: time)
    }

    // MARK: Stage 2: the Mac's sound on the SDI picture (docs/CARD_CLOCK_FINDINGS.md §10.27)

    private func startStage2Timer() {
        #if !MANIFOLD_CARDCLOCK
        guard CardClockStage2.enabled else { return }   // the measurement build ticks with Stage 2 off too, for W1's [W2] lines
        #endif
        guard stage2Timer == nil else { return }
        stage2DeviceUID = Self.outputDeviceUID(audioRenderer)
        updateStage2K()
        stage2KChanged = false
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.1, repeating: 1 / CardClockStage2.tickHz, leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.stage2Tick() } }
        t.resume()
        stage2Timer = t
        print(String(format: "[CARDLOCK] Stage 2 %@, K %.3f ms, device %@", CardClockStage2.enabled ? "on" : "OFF (1c)", stage2K * 1e3, stage2DeviceUID ?? "nil"))
    }

    /// The renderer's device: its own UID when set, else the system default output's.
    private static func outputDeviceUID(_ renderer: AVSampleBufferAudioRenderer) -> String? {
        if let uid = renderer.audioOutputDeviceUniqueID { return uid }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(0); var n = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &n, &id) == noErr else { return nil }
        a.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?; n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &uid) == noErr, let s = uid?.takeRetainedValue() else { return nil }
        return s as String
    }

    /// A Play (or a move made while playing) waits here for the SDI picture's new line: the sound's clock, parked, is started at the host
    /// time its content reaches the wire. Called when a line arrives, from the tick, and at once.
    private func stage2ResolvePending() {
        guard let p = stage2Pending else { return }
        guard let own = audioSynchronizer, let box = cardResample, box.isActive, !cardAudioMoving else { stage2Pending = nil; return }
        let now = CACurrentMediaTime()
        // The sound's clock started where the picture clock is: a rate mismatch (C6) has no line to start on, and a start with no line
        // must not start from where the clock was parked, which can be a second behind (the pump then trails the picture, and SDI's
        // tap look-ahead with it: 2.6 M samples missing on the wire in c27-tr-25, §10.31).
        func startWithPicture(_ why: String) {
            stage2Pending = nil
            let pic = synchronizer.currentTime().seconds
            let parked = box.contentTime(atOutputTime: own.currentTime().seconds)
            own.setRate(1, time: CMTime(seconds: box.outputTime(atContentTime: pic), preferredTimescale: 1_000_000_000),
                        atHostTime: CMTime(seconds: now, preferredTimescale: 1_000_000_000))
            stage2StartsAt = now
            stage2SteerSerial = nil
            stage2LastStep = nil
            cardAudioSteering.coarseEvent()
            print(String(format: "[CARDLOCK] Stage 2: %@ %.0f ms after Play; the Mac's sound started with the picture clock, at %.3f", why, (now - p.host) * 1e3, pic))
            soundClockMoved(from: parked, to: pic, why: "Stage 2 start with the picture clock")
        }
        if let line = pictureLine.read(), !line.matched, line.firstSlot > p.slot {
            startWithPicture("rate mismatch (the SDI picture has no line)")
            return
        }
        guard let line = pictureLine.read(), line.matched, line.firstSlot > p.slot,
              stage2WireHost(content: 0) != nil else {
            if now - p.host > CardClockStage2.startTimeout {
                stage2Counts.timeouts += 1
                startWithPicture("no SDI picture line")
            }
            return
        }
        let out0 = own.currentTime().seconds
        let m0 = box.contentTime(atOutputTime: out0)
        guard let start = stage2WireHost(content: m0) else { stage2Pending = nil; return }   // the same line and fit as the guard above
        let verdict = CardClockStage2Guard.startVerdict(wireHost: start, now: now)
        // A line that puts the parked content more than a second from now is not this content's: night 7's seek while playing left two
        // pre-seek frames moving, the bridge confirmed a line on them, and a start on it moved the sound 186.6 s forward and lost 65 s
        // of SDI sound (docs/SDI_AUDIO_NIGHT7.md, fault (b)). Still pending: the next line, or the start timeout, starts it.
        if case .refuse(let offset) = verdict {
            if stage2RefusedSerial != line.serial {
                stage2RefusedSerial = line.serial
                stage2Counts.refused += 1
                print(String(format: "[CARDLOCK] refused: Stage 2 start on line #%llu (φ %.6f): content %.6f is on the wire %.1f ms %@, over the %.0f ms bound; waiting for the next line (%d refused so far)",
                             line.serial, line.phi, m0, abs(offset) * 1e3, offset < 0 ? "ago" : "from now",
                             CardClockStage2Guard.maxLineDisagreement * 1e3, stage2Counts.refused))
            }
            if now - p.host > CardClockStage2.startTimeout {
                stage2Counts.timeouts += 1
                startWithPicture("no SDI picture line for this content (refused)")
            }
            return
        }
        stage2Pending = nil
        cardAudioSteering.coarseEvent()
        stage2LastStep = nil
        stage2SteerSerial = line.serial
        stage2Counts.starts += 1
        switch verdict {
        case .startAt(let start):
            own.setRate(1, time: CMTime(seconds: out0, preferredTimescale: 1_000_000_000),
                        atHostTime: CMTime(seconds: start, preferredTimescale: 1_000_000_000))
            stage2StartsAt = start
            print(String(format: "[CARDLOCK] Stage 2: Mac sound starts with the SDI picture: content %.6f at host %.6f, %.1f ms after Play, %.1f ms from now (line #%llu)",
                         m0, start, (start - p.host) * 1e3, (start - now) * 1e3, line.serial))
        case .startLate(let late):
            let at = now + 0.002
            own.setRate(1, time: CMTime(seconds: out0 + late, preferredTimescale: 1_000_000_000),
                        atHostTime: CMTime(seconds: at, preferredTimescale: 1_000_000_000))
            stage2StartsAt = at
            stage2Counts.lateStarts += 1
            print(String(format: "[CARDLOCK] Stage 2: Mac sound starts %.1f ms into the SDI picture's run (its content was on the wire already; line #%llu)",
                         late * 1e3, line.serial))
            soundClockMoved(from: m0, to: box.contentTime(atOutputTime: out0 + late), why: "Stage 2 late start")
        case .refuse:
            break   // returned above
        }
    }

    /// Fault (b)'s second guard (docs/SDI_AUDIO_NIGHT7.md): a write that moved the Mac sound's clock by more than
    /// `CardClockStage2Guard.rereadJump` reads the sound again from the new time, as an automatic flush does (`daa09cb`,
    /// `audioRendererFlushedAutomatically`). Without it the renderer can be left holding sound far ahead of its moved clock: it then never
    /// asks for more, the pump stops, the tap with it, and SDI reads nothing until a seek (night 7: 65 s). Contents in seconds. Skipped,
    /// and said so, with no file arm (a live source pushes) or during a renderer move (the move re-reads at its end when it should).
    /// A seek re-reads by itself and does not come here.
    private func soundClockMoved(from: Double, to: Double, why: String) {
        guard CardClockStage2Guard.needsReread(from: from, to: to) else { return }
        let fileArm = hasMedia && (useLibav ? libavAudioSource != nil : audioReader != nil)
        let skip: String? = !fileArm ? "no file audio arm" : cardAudioMoving ? "a renderer move is in flight" : nil
        if skip == nil { stage2Counts.rereads += 1 }
        print(String(format: "[CARDLOCK] sound clock moved %+.3f s (%@): content %.6f → %.6f; %@", to - from, why, from, to,
                     skip.map { "not re-read (\($0))" } ?? String(format: "reading the sound again from %.6f (%d so far)", to, stage2Counts.rereads)))
        guard skip == nil else { return }
        readSoundAgain(from: CMTime(seconds: to, preferredTimescale: 1_000_000_000))
    }

    /// 10 Hz on main: one paired read, the error against the SDI picture, one controller step. In the measurement build, one [W2] line
    /// per tick, with Stage 2 off too (W1's baseline, `m` then the renderer's clock as it is).
    private func stage2Tick() {
        stage2ResolvePending()
        let sync = audioSynchronizer ?? synchronizer
        let active = stage2Active && !cardAudioMoving
        let t0 = CACurrentMediaTime()
        let out = sync.currentTime().seconds
        let pic = synchronizer.currentTime().seconds
        let t1 = CACurrentMediaTime()
        guard t1 - t0 < CardClockAudio.pairedReadLimit else { return }
        let h = (t0 + t1) / 2
        let m = active ? (cardResample?.contentTime(atOutputTime: out) ?? out) : out
        let line = pictureLine.read()
        let fit = CardClockLine.fit(cardSamples.snapshot(), frameSeconds: stage2FrameSeconds)
        var w = Double.nan
        if let line, line.matched, let fit, line.lastSlot > fit.newestSlot { w = line.phi + fit.cardTime(atHost: h) }
        let e = m - (w + stage2K)
        let running = isPlaying && shuttleRate == 1 && sync.rate == 1 && stage2Pending == nil && h > stage2StartsAt + 0.2
        let slip = (stage2SteerSerial != nil && line != nil && line?.serial != stage2SteerSerial) || stage2KChanged
        let state: String
        if !active {
            state = CardClockStage2.enabled ? (audioSynchronizer == nil ? "off: renderer on the picture clock" : "off: not resampled") : "1c"
            stage2LastStep = nil
        } else if stage2Pending != nil {
            state = "held: waiting for the picture"; stage2LastStep = nil
        } else if !running {
            state = "held: transport"; stage2LastStep = nil
        } else if !w.isFinite, line?.matched == false, let own = audioSynchronizer, let box = cardResample {
            // A rate mismatch (C6): the SDI picture is a staircase, not a line, so the sound follows the picture clock instead, as at 1c
            // (about the wire's lag ahead of the SDI picture). Held instead, it would drift at the device's rate against the card, and
            // the pump with it.
            let ep = m - pic
            if abs(ep) > CardClockStage2.coarseBound {
                let past = 0.005
                own.setRate(1, time: CMTime(seconds: box.outputTime(atContentTime: pic) - past, preferredTimescale: 1_000_000_000),
                            atHostTime: CMTime(seconds: h - past, preferredTimescale: 1_000_000_000))
                cardAudioSteering.coarseEvent(); stage2LastStep = nil; stage2StartsAt = h
                state = "mismatch: re-anchored to the picture clock"
                print(String(format: "[CARDLOCK] Stage 2: rate mismatch: the Mac's sound re-anchored to the picture clock, %+.2f ms off at %.3f", ep * 1e3, pic))
                soundClockMoved(from: m, to: pic, why: "Stage 2 rate-mismatch re-anchor")
            } else {
                let dt = stage2LastStep.map { h - $0 } ?? 1 / CardClockStage2.tickHz
                cardAudioSteering.step(error: ep, dt: dt, resample: box)
                stage2LastStep = h
                state = "mismatch: on the picture clock"
            }
        } else if !w.isFinite {
            state = "held: no line"; stage2LastStep = nil
        } else if !CardClockStage2Guard.lineAgreesWithPicture(lineContent: w + stage2K, pictureContent: pic) {
            // Fault (b) (docs/SDI_AUDIO_NIGHT7.md): the SDI picture trails the picture clock by the wire's lag, never by seconds, so a line
            // this far off is another content's. Neither written nor steered on; the next line is judged afresh.
            state = "refused: line disagrees with the picture clock"; stage2LastStep = nil
            if let line, stage2RefusedSerial != line.serial {
                stage2RefusedSerial = line.serial
                stage2Counts.refused += 1
                print(String(format: "[CARDLOCK] refused: Stage 2 correction on line #%llu (φ %.6f): it puts content %.6f on the wire with the picture clock at %.6f, %+.1f ms apart, over the %.0f ms bound; sound at content %.6f left as it is (%d refused so far)",
                             line.serial, line.phi, w + stage2K, pic, (w + stage2K - pic) * 1e3, CardClockStage2Guard.maxLineDisagreement * 1e3,
                             m, stage2Counts.refused))
            }
        } else if abs(e) > (slip ? CardClockStage2.slipBound : CardClockStage2.coarseBound), let own = audioSynchronizer, let box = cardResample {
            let target = box.outputTime(atContentTime: w + stage2K)
            let past = 0.005
            own.setRate(1, time: CMTime(seconds: target - past, preferredTimescale: 1_000_000_000),
                        atHostTime: CMTime(seconds: h - past, preferredTimescale: 1_000_000_000))
            cardAudioSteering.coarseEvent()
            stage2LastStep = nil
            stage2StartsAt = h
            if slip && stage2KChanged {
                state = "new K"
                print(String(format: "[CARDLOCK] Mac sound re-anchored to the SDI picture for the output device's latency (K %.3f ms): it was %+.2f ms off at content %.3f",
                             stage2K * 1e3, e * 1e3, w))
            } else if slip {
                stage2Counts.slips += 1
                state = "slip"
                print(String(format: "[CARDLOCK] Mac sound re-anchored to the SDI picture at its new line #%llu (a slip): it was %+.2f ms off at content %.3f (%d so far)",
                             line?.serial ?? 0, e * 1e3, w, stage2Counts.slips))
            } else {
                stage2Counts.coarse += 1
                state = "coarse"
                print(String(format: "[CARDLOCK] Mac sound re-anchored to the SDI picture: it was %+.2f ms off at content %.3f (%d so far)", e * 1e3, w, stage2Counts.coarse))
            }
            stage2SteerSerial = line?.serial
            stage2KChanged = false
            soundClockMoved(from: m, to: w + stage2K, why: "Stage 2 \(state) re-anchor")
        } else if let box = cardResample {
            let dt = stage2LastStep.map { h - $0 } ?? 1 / CardClockStage2.tickHz
            cardAudioSteering.step(error: e, dt: dt, resample: box)
            stage2LastStep = h
            stage2SteerSerial = line?.serial
            stage2KChanged = false
            state = "steer"
        } else {
            state = "held"
        }
        #if MANIFOLD_CARDCLOCK
        let st = cardAudioSteering.state
        print(String(format: "[W2] h %.6f m %.6f w %.6f e %+.4f ms rho %.9f i %+.3e ef %+.4f ms pic %.6f out %.6f line %llu %@",
                     h, m, w, e * 1e3, cardResample?.rho ?? 1, st.integral, st.filteredError * 1e3, pic, out, line?.serial ?? 0, state))
        #endif
    }

    /// Stage 1b: nobody hears this clock, it only paces the pump and with it the tap. Put back on the picture when it has parted too far.
    /// Returns how far apart it was. Picture untouched: this writes only the sound's clock, and only while muted (§10.7).
    private func holdCardAudioNearPicture() -> Double? {
        guard let own = audioSynchronizer, audioRenderer.isMuted, !stage2Active else { return nil }   // Stage 2 steers it (§10.27 item 5)
        let t0 = CACurrentMediaTime()
        let audio = CMTimeGetSeconds(own.currentTime())
        let picture = CMTimeGetSeconds(synchronizer.currentTime())
        let t1 = CACurrentMediaTime()
        guard t1 - t0 < CardClockAudio.pairedReadLimit else { return nil }   // a read that long says nothing about the pair
        let part = audio - picture
        if CardClockAudio.needsAnchor(part: part) {
            let past = 0.005   // a host time in the past is the write that lands on the line (§10.1)
            own.setRate(1, time: CMTime(seconds: picture - past * Double(synchronizer.rate), preferredTimescale: 1_000_000_000),
                        atHostTime: CMTime(seconds: t0 - past, preferredTimescale: 1_000_000_000))
            print(String(format: "[CARDLOCK] audio clock re-anchored: it was %+.2f ms from the picture at clock %.3f", part * 1e3, picture))
            soundClockMoved(from: audio, to: picture, why: "Stage 1b re-anchor")
        }
        return part
    }

    private func cardClockTick() {
        guard var steering = cardSteering else { return }
        updateCardAudioRoute()
        guard cardLockApplies else {
            releaseCardClock(reason: CardClockAudio.stage1b ? "not a source the card steers" : "not a file without sound")
            if CardClockAudio.stage1b {
                _ = steering.tick(samples: [], clock: 0, clockHost: 0, running: false)   // whatever comes next latches afresh
                cardSteering = steering
            }
            return
        }
        // Writes wait for the renderer to be off this clock: with it attached each one would mute it, and the clock would be its device's.
        guard !hasAudioToRoute || (audioSynchronizer != nil && !cardAudioMoving) else { return }
        let running = isPlaying && shuttleRate == 1 && abs(synchronizer.rate - 1) < 0.01
        let t0 = CACurrentMediaTime()
        let clock = CMTimeGetSeconds(synchronizer.currentTime())
        let t1 = CACurrentMediaTime()
        let decision = steering.tick(samples: cardSamples.snapshot(), clock: clock, clockHost: (t0 + t1) / 2, running: running)
        cardSteering = steering
        switch decision {
        case .idle:
            cardWait = nil
        case .wait(let why):
            // `settling` is the tick before every latch: not worth a line.
            if why != cardWait, why != .settling { print("[CARDLOCK] holding: \(why.rawValue)") }
            cardWait = why
        case .write(let w):
            cardWait = nil
            synchronizer.setRate(Float(w.rate), time: CMTime(seconds: w.time, preferredTimescale: 1_000_000_000),
                                 atHostTime: CMTime(seconds: w.host, preferredTimescale: 1_000_000_000))
            cardSteered = true
            #if MANIFOLD_CARDCLOCK
            cardWrites += 1; cardLastWriteHost = CACurrentMediaTime()
            #endif
            if let latched = w.latched {
                print(String(format: "[CARDLOCK] latched (%@) at clock %.6f · card %+.2f ppm against the host", latched.rawValue, w.time, (w.rate - 1) * 1e6))
            }
            let audioPart = holdCardAudioNearPicture()
            #if DEBUG || MANIFOLD_TELEMETRY
            cardStats.ticks += 1
            cardStats.worst = max(cardStats.worst, abs(w.error))
            cardStats.audioWorst = max(cardStats.audioWorst, abs(audioPart ?? 0))
            if cardStats.ticks == Int(10 * Self.cardSteerHz) {
                let audio = audioPart.map { String(format: " · audio %+.2f ms now, %.2f ms worst", $0 * 1e3, cardStats.audioWorst * 1e3) } ?? ""
                print(String(format: "[CARDLOCK] card %+.2f ppm · error %+.1f µs now, %.1f µs worst in 10 s", (w.rate - 1) * 1e6, w.error * 1e6, cardStats.worst * 1e6) + audio)
                cardStats = (0, 0, 0)
            }
            #endif
        }
    }

    /// Leave the card's line. The clock keeps its place: 1.0 from a host time in the past is the write that does not stop it.
    private func releaseCardClock(reason: String) {
        guard cardSteered else { return }
        cardSteered = false
        if synchronizer.rate != 0, abs(synchronizer.rate - 1) < 0.01 {
            let rate = Double(synchronizer.rate)
            let host = CACurrentMediaTime()
            let clock = CMTimeGetSeconds(synchronizer.currentTime())
            let past = host - 0.005
            synchronizer.setRate(1, time: CMTime(seconds: clock - 0.005 * rate, preferredTimescale: 1_000_000_000),
                                 atHostTime: CMTime(seconds: past, preferredTimescale: 1_000_000_000))
        }
        print("[CARDLOCK] released: \(reason)")
    }

    // MARK: - The freeze watch (measurement build only; pre-ship removal)

    #if MANIFOLD_CARDCLOCK
    // docs/CARD_CLOCK_FINDINGS.md §10.13–§10.14. Every 0.25 s on main: once a playing file's picture has been stuck 2 s (no frame out of the
    // pump, or the newest frame 2 s behind the clock), log the pacing renderer's state, the pump's last exit and the time since the last
    // steering write, and name the branch. Again at 10 s. Reads only; changes nothing.
    private var pumpWatchTimer: DispatchSourceTimer?
    private var pumpWatchRunningSince: Double?
    private var pumpStuckSince: Double?
    private var pumpStuckReports = 0
    private var pumpWatchObservers: [NSObjectProtocol] = []
    private var pumpWatchSelfTested = false

    private func startPumpWatch() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 0.25, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.pumpWatchTick() } }
        timer.resume()
        pumpWatchTimer = timer
    }

    private func observePacingRenderer(_ renderer: AVSampleBufferVideoRenderer) {
        for o in pumpWatchObservers { NotificationCenter.default.removeObserver(o) }
        pumpWatchObservers = [
            NotificationCenter.default.addObserver(forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer, queue: nil) { n in
                let e = n.userInfo?[AVSampleBufferVideoRenderer.didFailToDecodeNotificationErrorKey]
                print("[PUMPWATCH] pacing renderer failed to decode: \(e.map { String(describing: $0) } ?? "no error given")")
            },
            NotificationCenter.default.addObserver(forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification, object: renderer, queue: nil) { [weak renderer] _ in
                print("[PUMPWATCH] pacing renderer requiresFlushToResumeDecoding changed to \(renderer?.requiresFlushToResumeDecoding ?? false)")
            },
        ]
    }

    private func pumpWatchTick() {
        let now = CACurrentMediaTime()
        audioWatchTick(now)
        let running = isPlaying && synchronizer.rate != 0 && hasMedia && mediaKind == .video
        guard running else { pumpWatchRunningSince = nil; pumpStuckSince = nil; pumpStuckReports = 0; return }
        let since = pumpWatchRunningSince ?? now
        pumpWatchRunningSince = since
        // MANIFOLD_PUMPWATCH_SELFTEST=<s>: once per launch, <s> s into a run, stop the pacing renderer's request, so the report can be
        // checked against a branch whose answer is known (1, stopped calling back).
        if !pumpWatchSelfTested, let t = Double(ProcessInfo.processInfo.environment["MANIFOLD_PUMPWATCH_SELFTEST"] ?? ""), now - since >= t {
            pumpWatchSelfTested = true
            videoRenderer?.stopRequestingMediaData()
            print(String(format: "[PUMPWATCH] SELFTEST: stopped the pacing renderer's request %.2f s into the run", now - since))
        }
        let w = pumpWatch.snapshot()
        let clock = CMTimeGetSeconds(synchronizer.currentTime())
        let quiet = now - max(w.lastEmitHost, since)
        let behind = now - since >= 2 && w.lastEmitPTS.isFinite ? clock - w.lastEmitPTS : 0
        guard quiet >= 2 || behind >= 2 else {
            if let stuck = pumpStuckSince, pumpStuckReports > 0 {
                print(String(format: "[PUMPWATCH] picture moving again after %.2f s: emitted pts %.6f, clock %.6f", now - stuck, w.lastEmitPTS, clock))
            }
            pumpStuckSince = nil; pumpStuckReports = 0; return
        }
        let stuck = pumpStuckSince ?? (now - max(quiet, behind))
        pumpStuckSince = stuck
        let due: Double = pumpStuckReports == 0 ? 2 : 10
        guard pumpStuckReports < 2, now - stuck >= due else { return }
        pumpStuckReports += 1
        print(pumpWatchReport(now: now, stuckFor: now - stuck, quiet: quiet, clock: clock, w: w))
    }

    private func pumpWatchReport(now: Double, stuckFor: Double, quiet: Double, clock: Double, w: PumpWatch.Snapshot) -> String {
        func ago(_ h: Double) -> String { h > 0 ? String(format: "%.3f s ago", now - h) : "never" }
        let r = videoRenderer
        let ready = r?.isReadyForMoreMediaData ?? false
        let failed = r?.status == .failed || r?.error != nil
        let branch: String
        if w.lastExit == .endOfStream {
            branch = "3, END-OF-STREAM EXIT mid-file"
        } else if let parked = w.parkedSince {
            branch = String(format: "2, VIDEOSINKGATE: PARKED waiting for frame-queue space %.3f s and not woken (gate has room now: %@)", now - parked, videoSinkGate.hasRoom ? "yes" : "no")
        } else if failed {
            branch = "1, PACING RENDERER FAILED"
        } else if ready, now - w.lastCallbackHost > 0.5 {
            branch = String(format: "1, PACING RENDERER STOPPED CALLING BACK (ready, no callback for %.3f s)", now - w.lastCallbackHost)
        } else if !ready, now - w.lastCallbackHost > 0.5 {
            branch = "1, PACING RENDERER NOT READY and not draining (no callback, not ready)"
        } else if let e = w.lastExit, e == .superseded || e == .released {
            branch = "none of the three: last exit was the quiet \(e.rawValue)"
        } else {
            branch = "none of the three: the pump is still being called"
        }
        var parts: [String] = []
        parts.append(String(format: "[PUMPWATCH] PICTURE STUCK %.2f s: no frame out of the pump for %.3f s, last emitted pts %.6f, clock %.6f", stuckFor, quiet, w.lastEmitPTS, clock))
        parts.append("branch \(branch)")
        if let r {
            let tb = r.timebase
            parts.append(String(format: "pacing renderer: status %d, error %@, isReadyForMoreMediaData %@, requiresFlushToResumeDecoding %@, timebase rate %.6f time %.6f",
                                r.status.rawValue, r.error.map { String(describing: $0) } ?? "none", ready ? "true" : "false",
                                r.requiresFlushToResumeDecoding ? "true" : "false", CMTimebaseGetRate(tb), CMTimebaseGetTime(tb).seconds))
        } else {
            parts.append("pacing renderer: none attached")
        }
        parts.append(String(format: "synchronizer rate %.6f", synchronizer.rate))
        if let own = audioSynchronizer { parts.append(String(format: "audio clock rate %.6f time %.6f", own.rate, CMTimeGetSeconds(own.currentTime()))) }
        parts.append(String(format: "pump: arms %d, callbacks %d (last %@), emitted %d, last exit %@ %@, parks %d, resumes %d, ends of stream %d, quiet exits %d",
                            w.arms, w.callbacks, ago(w.lastCallbackHost), w.emitted, w.lastExit?.rawValue ?? "none", ago(w.lastExitHost),
                            w.parks, w.resumes, w.endsOfStream, w.superseded))
        let g = videoSinkGate.watchState()
        let depth = videoSinkGate.depthProvider?().map { "\($0.count)/\($0.max)" } ?? "unknown"
        parts.append(String(format: "gate (VideoSinkGate): waiters %d%@, queue depth %@, has room %@, parks %d (last %@, %d re-check resumes), signals %d (last %@), resumes by signal %d (last %@)",
                            g.waiting ? 1 : 0, g.waiting ? String(format: " (waiting %.3f s)", now - g.waitingSince) : "", depth, videoSinkGate.hasRoom ? "yes" : "no",
                            g.parks, ago(g.lastParkHost), g.recheckResumes, g.signals, ago(g.lastSignalHost), g.signalResumes, ago(g.lastResumeHost)))
        if useLibav { parts.append("reader: libav") } else if let rd = reader {
            parts.append("reader: AVF status \(rd.status.rawValue), error \(rd.error.map { String(describing: $0) } ?? "none")")
        }
        parts.append(String(format: "steering: %.0f Hz, last write %@ (%d writes), steered %@", Self.cardSteerHz, ago(cardLastWriteHost), cardWrites, cardSteered ? "yes" : "no"))
        return parts.joined(separator: " · ")
    }

    // The audio watch (docs/CARD_CLOCK_FINDINGS.md §10.17; pre-ship removal). The AVFoundation audio pump's callbacks and enqueues, the
    // audio renderer's own notifications, and, once a playing file's audio pump has had no callback for 2 s (and again at 10 s), the
    // renderer's state: what the pump is waiting on when a default-output change stops it. Every 30 s of play, the callback count and the
    // longest gap, so a stall can be told from the renderer's normal bursts. Reads only; changes nothing.
    final class AudioWatch: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var arms = 0, callbacks = 0, enqueues = 0
        private(set) var lastCallbackHost = 0.0, lastEnqueuePTS = Double.nan, lastOutcome = "none", maxGap = 0.0, windowCallbacks = 0
        func armed() { lock.lock(); arms += 1; lastCallbackHost = CACurrentMediaTime(); lock.unlock() }
        func callback(outcome: String) {
            let now = CACurrentMediaTime(); lock.lock()
            if lastCallbackHost > 0 { maxGap = max(maxGap, now - lastCallbackHost) }
            callbacks += 1; windowCallbacks += 1; lastCallbackHost = now; lastOutcome = outcome; lock.unlock()
        }
        func enqueued(_ pts: Double) { lock.lock(); enqueues += 1; lastEnqueuePTS = pts; lock.unlock() }
        func snapshot(resetWindow: Bool = false) -> (arms: Int, callbacks: Int, enqueues: Int, last: Double, pts: Double, outcome: String, maxGap: Double, window: Int) {
            lock.lock(); defer { lock.unlock() }
            let r = (arms, callbacks, enqueues, lastCallbackHost, lastEnqueuePTS, lastOutcome, maxGap, windowCallbacks)
            if resetWindow { maxGap = 0; windowCallbacks = 0 }
            return r
        }
    }
    nonisolated let audioWatch = AudioWatch()
    private var audioWatchObservers: [NSObjectProtocol] = []
    private var audioStallSince: Double?
    private var audioStallReports = 0
    private var audioWatchWindowStart: Double?

    private func observeAudioRenderer() {
        let r = audioRenderer
        audioWatchObservers = [
            NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: r, queue: nil) { [weak self] n in
                let t = (n.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue.seconds ?? .nan
                print(String(format: "[AUDIOWATCH] audio renderer WAS FLUSHED AUTOMATICALLY at host %.6f, flush time %.6f · %@", CACurrentMediaTime(), t, self?.audioWatchState() ?? ""))
            },
            NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererOutputConfigurationDidChange, object: r, queue: nil) { [weak self] _ in
                print(String(format: "[AUDIOWATCH] audio renderer OUTPUT CONFIGURATION CHANGED at host %.6f · %@", CACurrentMediaTime(), self?.audioWatchState() ?? ""))
            },
        ]
    }

    nonisolated private func audioWatchState() -> String {
        let r = audioRenderer
        let w = audioWatch.snapshot()
        return String(format: "ready %@, status %d, error %@, hasSufficientMediaDataForReliablePlaybackStart %@, device %@, callbacks %d (last %.3f s ago, outcome %@), enqueues %d, last enqueued pts %.6f",
                      r.isReadyForMoreMediaData ? "true" : "false", r.status.rawValue, r.error.map { String(describing: $0) } ?? "none",
                      r.hasSufficientMediaDataForReliablePlaybackStart ? "true" : "false", r.audioOutputDeviceUniqueID ?? "system default",
                      w.callbacks, CACurrentMediaTime() - w.last, w.outcome, w.enqueues, w.pts)
    }

    private func audioWatchTick(_ now: Double) {
        let running = isPlaying && synchronizer.rate != 0 && hasMedia && audioReader != nil
        guard running else { audioStallSince = nil; audioStallReports = 0; audioWatchWindowStart = nil; return }
        let w = audioWatch.snapshot()
        let clock = CMTimeGetSeconds(synchronizer.currentTime())
        if let s = audioWatchWindowStart, now - s >= 30 {
            let x = audioWatch.snapshot(resetWindow: true)
            print(String(format: "[AUDIOWATCH] ok · %d callbacks in %.1f s, longest gap %.3f s, last enqueued pts %.6f, clock %.6f", x.window, now - s, x.maxGap, x.pts, clock))
            audioWatchWindowStart = now
        } else if audioWatchWindowStart == nil { audioWatchWindowStart = now; _ = audioWatch.snapshot(resetWindow: true) }
        let quiet = now - w.last
        guard quiet >= 2 else {
            if let st = audioStallSince, audioStallReports > 0 {
                print(String(format: "[AUDIOWATCH] audio pump called again after %.2f s · clock %.6f · %@", now - st, clock, audioWatchState()))
            }
            audioStallSince = nil; audioStallReports = 0; return
        }
        let st = audioStallSince ?? w.last
        audioStallSince = st
        let due: Double = audioStallReports == 0 ? 2 : 10
        guard audioStallReports < 2, now - st >= due else { return }
        audioStallReports += 1
        var extra = ""
        if let rd = audioReader { extra = " · audio reader status \(rd.status.rawValue), error \(rd.error.map { String(describing: $0) } ?? "none")" }
        print(String(format: "[AUDIOWATCH] AUDIO PUMP QUIET %.2f s at host %.6f: clock %.6f, synchronizer rate %.6f, last enqueued pts %.6f (%.3f s ahead of the clock) · %@",
                     now - st, now, clock, synchronizer.rate, w.pts, w.pts - clock, audioWatchState()) + extra)
    }
    #endif

    // MARK: - The picture-freeze watchdog (docs/BUGS.md, top 1.0 entry; PacingRendererWatchdog.swift)

    /// The decision (`RendererWatchdog`, its own leaf target with tests); this tick reads the renderer and carries out the answer.
    private var rendererWatchdog = RendererWatchdog()
    #if MANIFOLD_CARDCLOCK
    // MANIFOLD_RENDERER_SELFTEST=recover:<s> | nearmiss:<s> (measurement build): once per launch, <s> s into a run, stop the
    // renderer's request and read it as not ready until a re-arm, so the watchdog can be checked against a known answer.
    // `nearmiss` re-arms by itself 0.3 s later. The renderer itself is not stalled: only the watchdog's reading of it is forced.
    private var watchdogPlayingSince: Double?
    private var watchdogSelftestDone = false
    private var watchdogForceNotReady = false
    #endif

    /// Measurement build only: `MANIFOLD_RENDERER_RECOVER=0` detects and logs but never recovers, for the before-rate.
    private static let recoveryEnabled: Bool = {
        #if MANIFOLD_CARDCLOCK
        return ProcessInfo.processInfo.environment["MANIFOLD_RENDERER_RECOVER"] != "0"
        #else
        return true
        #endif
    }()

    private func startRendererWatchdog() {
        rendererWatchdogTimer.schedule(deadline: .now() + 1, repeating: 0.05, leeway: .milliseconds(10))
        rendererWatchdogTimer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.rendererWatchdogTick() } }
        rendererWatchdogTimer.resume()
    }

    private func rendererWatchdogTick() {
        let now = CACurrentMediaTime()
        guard isPlaying, synchronizer.rate > 0, hasMedia, mediaKind == .video, let r = videoRenderer,
              currentSource != nil || libavSource != nil else {
            rendererWatchdog.notJudged()   // paused or gone: not this fault's to judge
            #if MANIFOLD_CARDCLOCK
            watchdogPlayingSince = nil
            #endif
            return
        }
        var ready = r.isReadyForMoreMediaData
        #if MANIFOLD_CARDCLOCK
        let playingSince = watchdogPlayingSince ?? now
        watchdogPlayingSince = playingSince
        if !watchdogSelftestDone, let spec = ProcessInfo.processInfo.environment["MANIFOLD_RENDERER_SELFTEST"] {
            let parts = spec.split(separator: ":")
            if parts.count == 2, let at = Double(parts[1]), now - playingSince >= at {
                watchdogSelftestDone = true
                watchdogForceNotReady = true
                r.stopRequestingMediaData()
                print(String(format: "[RENDERER-SELFTEST] %@: stopped the request and forced not-ready %.2f s into the run", String(parts[0]), now - playingSince))
                if parts[0] == "nearmiss" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.watchdogForceNotReady else { return }
                            self.watchdogForceNotReady = false
                            if self.useLibav { self.libavSource?.rearm() } else { try? self.currentSource?.start() }
                            print("[RENDERER-SELFTEST] nearmiss: re-armed by itself after 0.3 s")
                        }
                    }
                }
            }
        }
        if watchdogForceNotReady { ready = false }
        #endif
        let a = rendererActivity.snapshot()
        let tb = CMTimebaseGetTime(r.timebase).seconds
        let reading = RendererWatchdog.Reading(now: now, ready: ready, ended: a.ended, armedHost: a.armedHost,
                                               lastCallbackHost: a.lastCallbackHost, lastEnqueueHost: a.lastEnqueueHost,
                                               lastEnqueuedPTS: a.lastEnqueuedPTS, frameDuration: a.frameDuration,
                                               enqueuedSinceArm: a.enqueuedSinceArm, rendererClock: tb)
        let action = rendererWatchdog.step(reading, recoveryEnabled: Self.recoveryEnabled)
        switch action {
        case .none:
            return
        case let .nearMiss(lasted, pastRecoveryPoint):
            let line = String(format: "[RENDERER-NEARMISS] pacing renderer not ready with nothing pending for %.0f ms, cleared by itself%@: ready %@, last callback %.0f ms ago, last frame in pts %.6f, renderer clock %.6f, %@",
                              lasted * 1e3, pastRecoveryPoint ? " (past the recovery point; recovery off)" : "",
                              r.isReadyForMoreMediaData ? "true" : "false", (now - a.lastCallbackHost) * 1e3, a.lastEnqueuedPTS, tb, useLibav ? "libav" : "AVFoundation")
            RendererRecoveryStats.note(action, line: line)
            print(line)
        case let .wouldRecover(since):
            let line = "[RENDERER-RECOVER] DISABLED (measurement, MANIFOLD_RENDERER_RECOVER=0): would recover now · " + rendererStallState(r, a, tb: tb, now: now, since: since)
            RendererRecoveryStats.note(action, line: line)
            print(line)
        case let .rearm(attempt, began):
            let line = String(format: "[RENDERER-RECOVER] attempt %d: flushing and re-arming the pacing renderer · ", attempt)
                + rendererStallState(r, a, tb: tb, now: now, since: began)
            RendererRecoveryStats.note(action, line: line)
            print(line)
            recoverPacingRenderer(r)
        case let .recovered(firstFrameAfterArm, sinceStallBegan, afterRebuild):
            let line = String(format: "[RENDERER-RECOVER] picture moving again: first frame in %.0f ms after the %@, %.3f s after the stall began; now newest frame in pts %.6f, renderer clock %.6f",
                              firstFrameAfterArm * 1e3, afterRebuild ? "rebuild" : "re-arm", sinceStallBegan, a.lastEnqueuedPTS, tb)
            RendererRecoveryStats.note(action, line: line)
            print(line)
        case let .gaveUp(attempts, began):
            let line = "[RENDERER-RECOVER] GAVE UP: no frame after \(attempts) re-arms and a rebuild · " + rendererStallState(r, a, tb: tb, now: now, since: began)
            RendererRecoveryStats.note(action, line: line)
            print(line)
        case let .rebuild(attempts, began):
            let clock = CMTimeGetSeconds(synchronizer.currentTime())
            let line = String(format: "[RENDERER-RECOVER] REBUILD: %d re-arms brought no frame; reading again from the clock %.6f · ", attempts, clock)
                + rendererStallState(r, a, tb: tb, now: now, since: began)
            RendererRecoveryStats.note(action, line: line)
            print(line)
            Task { await beginReading(from: clock, resumePlaying: true) }
        }
    }

    /// Flush the stalled renderer and re-arm its request on the SAME session: no seek, the reader carries on where it was,
    /// and the sound is not touched. Its frames are then a little late, and the renderer and the window drop them to catch up.
    private func recoverPacingRenderer(_ r: AVSampleBufferVideoRenderer) {
        #if MANIFOLD_CARDCLOCK
        watchdogForceNotReady = false
        #endif
        if useLibav, let src = libavSource {
            r.stopRequestingMediaData()
            r.flush()
            src.rearm()
        } else if let src = currentSource {
            src.stop()
            r.flush()
            try? src.start()
        }
    }

    private func rendererStallState(_ r: AVSampleBufferVideoRenderer, _ a: RendererActivity.Snapshot, tb: Double, now: Double, since: Double) -> String {
        String(format: "in the state %.3f s, no pump callback for %.3f s, last frame in %.3f s ago at pts %.6f (%d since the arm), renderer status %d, error %@, ready %@, requiresFlushToResumeDecoding %@, timebase rate %.6f time %.6f, synchronizer rate %.3f, %@",
               now - since, now - a.lastCallbackHost, a.lastEnqueueHost > 0 ? now - a.lastEnqueueHost : -1, a.lastEnqueuedPTS, a.enqueuedSinceArm,
               r.status.rawValue, r.error.map { String(describing: $0) } ?? "none", r.isReadyForMoreMediaData ? "true" : "false",
               r.requiresFlushToResumeDecoding ? "true" : "false", CMTimebaseGetRate(r.timebase), tb, synchronizer.rate, useLibav ? "libav" : "AVFoundation")
    }

    /// True when transport is paused (synchronizer rate 0). Readable from any thread
    /// (the CVDisplayLink render loop), same thread-safety rationale as currentSyncTime().
    public nonisolated func isPausedNow() -> Bool {
        synchronizer.rate == 0
    }

    /// PlaybackEngine conformance: bare load defaults to autoplay.
    public func load(url: URL) {
        load(url: url, autoplay: true)
    }

    public func load(url: URL, autoplay: Bool) {
        // ⚠️ `currentURL` IS NO LONGER SET HERE. It used to be assigned the moment `load` was
        // called, which meant a file that was then REFUSED had already overwritten the URL of the
        // file still on screen — the inspector's "Edit in Flip", the arbiter's window name and the
        // caption sidecar's `onChange(of: currentURL)` all followed a file that never loaded. It is
        // assigned in `loadAsset`'s commit phase now, with everything else the new source owns.
        //
        // The stop count is read HERE, synchronously, and not at the top of `loadAsset`: the Task may not start
        // until after a `stop()` that came later than this request, and that stop must still cancel it.
        let stops = stopCount
        Task { await loadAsset(url: url, autoplay: autoplay, requestedAtStops: stops) }
    }

    /// Re-read the current file's metadata from disk (e.g. after editing it in
    /// Flip). Uses a FRESH asset to avoid AVFoundation serving cached metadata for
    /// a rewritten file. The inspector readout always refreshes (cheap, display-
    /// only). If the COLOR-relevant tags actually changed, the render path is
    /// re-derived to match exactly what a fresh open produces — otherwise playback
    /// is left completely undisturbed.
    ///
    /// Why the render path needs more than a metadata refresh: the shader reads the
    /// YCbCr→RGB matrix and transfer from the DECODED pixel buffer's attachments,
    /// and the range from `sourceRange` — both seeded from the DECODE asset, not the
    /// inspector. Re-reading metadata fixes the inspector (and, via the UI's
    /// metadata observer, the layer colorspace) but the decode keeps running on the
    /// stale asset, so the conversion matrix / transfer / range stay old until the
    /// file is reopened. Adopting the fresh asset for decode and rebuilding at the
    /// current position re-stamps buffers with the new attachments and re-reads the
    /// range — the same derivation a fresh open performs.
    public func reinspect() async {
        guard let url = currentURL else { return }
        // A routed file's video facts come from libav and its other rows from the kept asset; a fresh
        // AVFoundation read would replace both with an inspection that has no video track. Refresh the
        // AVFoundation rows only. A file rewritten in place (remuxed, which repairs it) needs reopening.
        if containerSlackRoute { mergeContainerRouteMetadata(url: url); return }
        if mediaKind == .still { await reinspectStill(url: url); return }
        let freshAsset = AVURLAsset(url: url)
        let newTc = MediaInspector.timecode(for: url)
        let newMeta = await MediaInspector.metadata(for: freshAsset, url: url)

        // Inspector always refreshes.
        let old = self.metadata
        setFileTimecode(newTc)
        self.metadata = newMeta

        // An audio-only file has no colour tags to compare. Its reader is rebuilt when the audio itself changed, for the
        // same reason as below: the old asset may serve cached descriptions of the rewritten file.
        if mediaKind == .audioOnly {
            let newDuration = (try? await freshAsset.load(.duration)).map(CMTimeGetSeconds) ?? duration
            guard old?.audioTracks != newMeta.audioTracks || newDuration != duration else { return }
            self.asset = freshAsset
            self.audioTracks = (try? await freshAsset.loadTracks(withMediaType: .audio)) ?? []
            if !self.audioTracks.indices.contains(self.selectedAudioTrackIndex) { self.selectedAudioTrackIndex = 0 }
            self.duration = newDuration.isFinite ? newDuration : 0
            await beginReading(from: min(currentTime, self.duration), resumePlaying: isPlaying)
            return
        }

        // Re-derive the render path ONLY when a color-relevant tag changed, so a
        // no-op refresh (or a non-color metadata edit) never disturbs playback.
        let colorChanged =
            old?.colorPrimariesCode   != newMeta.colorPrimariesCode ||
            old?.transferFunctionCode != newMeta.transferFunctionCode ||
            old?.colorMatrixCode      != newMeta.colorMatrixCode ||
            old?.colorRange           != newMeta.colorRange
        guard colorChanged else { return }

        // Adopt the fresh asset for DECODE too (the stale one may serve cached
        // format descriptions for the rewritten file).
        self.asset = freshAsset

        // Rebuild the scrub-preview generator on the fresh asset.
        // THE SCRUB PRODUCER, rebuilt on the fresh asset for the reason stated one line up and
        // not for a new one: a re-inspect follows a REWRITE OF THE SAME FILE, and a producer built
        // on the pre-rewrite asset holds that asset's cached format descriptions exactly as
        // `self.asset` did. (The `AVAssetImageGenerator` that used to be rebuilt here is deleted —
        // this is what replaced it.)
        //
        // ⚠️ ONLY REACHED WHEN A COLOUR TAG CHANGED — the `guard colorChanged` above returns
        // first on a no-op refresh, so this does not pay the 11.9–47.1 ms install on every press
        // of the reload button. `useLibav` is unchanged by a tag rewrite, so it is carried
        // forward rather than re-derived.
        //
        // Installed below, after the file's decode format has been read again: a rewrite can change the stream's range,
        // and with it the format (`FileChromaResolver.decodesFullRange`). Range and format must move together.
        guard let vTrack = try? await freshAsset.loadTracks(withMediaType: .video).first else {
            installScrubProducer(for: url, useLibav: useLibav)
            return
        }
        self.videoTrack = vTrack
        if !useLibav { sampleGrid = await Self.makeFrameGrid(for: vTrack, url: url) }
        // A re-inspect follows a rewrite of the SAME file, so the track set is usually identical —
        // keep the monitored track if the new asset still has one at that index, rather than
        // yanking a colourist back to track 1 because the file was re-wrapped underneath them.
        self.audioTracks = (try? await freshAsset.loadTracks(withMediaType: .audio)) ?? []
        if !self.audioTracks.indices.contains(self.selectedAudioTrackIndex) {
            self.selectedAudioTrackIndex = 0
        }

        // Re-read the source range from the fresh format description and reset the
        // per-file override to Auto — a fresh open does the same; the new tags are
        // authoritative. updateEffectiveRange() pushes the thread-safe mirror the
        // render thread reads, so this can't race the CVDisplayLink.
        rangeOverride = .auto
        if let formats = try? await vTrack.load(.formatDescriptions), let fmt = formats.first {
            sourceRange = MediaInspector.sourceColorRange(for: fmt)
            if !useLibav { adoptFileChroma(FileChromaProbe.resolve(formatDescription: fmt)) }
        } else {
            sourceRange = .untagged
        }
        updateEffectiveRange()
        installScrubProducer(for: url, useLibav: useLibav)

        // Rebuild the decode at the current position, preserving play state, so the
        // shader reads buffers stamped with the NEW color attachments. The layer
        // colorspace re-applies separately via the UI's metadata observer
        // (setSourceColorSpace, CATransaction-guarded).
        await beginReading(from: currentTime, resumePlaying: isPlaying)
    }

    /// Set output gain (0–1). Writes through to the persistent audio renderer.
    /// Adjusting volume unmutes (standard behavior). Does not touch audio decode.
    public func setVolume(_ v: Float) {
        let clamped = min(1, max(0, v))
        // ⚠️ THE GUARD IS ON THE PUBLISH ONLY, AND IT IS DELIBERATELY NOT AN EARLY RETURN.
        //
        // `@Published` sends on every assignment, equal or not, so seeding a fresh engine with the
        // persisted volume published a NO-OP CHANGE — and because the seed runs from
        // `DeckRegistry.configure` inside `viewDidMoveToWindow`, it invalidated a SwiftUI view
        // mid-update ("Publishing changes from within view updates is not allowed"). On a default
        // install both sides are 1.0, so the warning was paid for a write that changed nothing.
        //
        // Wrapping the whole body in `guard clamped != volume else { return }` would be a BUG, not
        // a tidier version of this: the three statements below are not conditional on the volume
        // having changed. Setting the same volume while muted must still UNMUTE (that is the
        // standard behaviour this method documents), and `audioRenderer` and the SDI gate must
        // still be brought into line — a renderer that drifted out of sync would never be
        // recovered by a later equal-valued call. So only the line that publishes is skipped, and
        // every audible effect still happens on every call.
        if clamped != volume { volume = clamped }
        audioRenderer.volume = clamped
        if isMuted { isMuted = false }
        applyAudioMute()
    }

    public func toggleMute() {
        isMuted.toggle()
        applyAudioMute()
    }

    /// D4b-3: TRUE while DeckLink output is enabled AND the audio destination is SDI — i.e. the card
    /// owns the program audio, so the system (computer) renderer must be silent. The two paths are
    /// mutually exclusive: the same program never plays twice.
    ///
    /// This is the ONLY authority the destination has over the system renderer, and it is gated on
    /// DeckLink being enabled, not on the destination alone. When DeckLink output is disabled the App
    /// sets this false and the term simply drops out of the mute rule below — desktop playback returns
    /// to being governed by `isMuted` alone, no matter what the destination enum still says.
    private var deckLinkOwnsAudio = false

    /// Called by the App whenever the DeckLink enable state OR the audio destination changes. Routing
    /// only: it re-evaluates the existing mute, and adds no second mechanism.
    public func setDeckLinkOwnsAudio(_ owns: Bool) {
        guard deckLinkOwnsAudio != owns else { return }
        deckLinkOwnsAudio = owns
        applyAudioMute()
    }

    /// ── A SECOND OUTPUT THAT IS NOT `audioRenderer`, GOVERNED BY THE SAME DECISION ───────────
    ///
    /// A live transport may own a complete output path of its own and never enqueue into
    /// `audioRenderer` at all — HLS is that case: `AVPlayer` plays its own audio to the default
    /// device. Such a transport is invisible to every line in `applyAudioMute` below, so without
    /// this seam the toolbar mute does nothing to it, the fader does nothing to it, and selecting
    /// SDI as the destination leaves it audible on the desktop beside the card.
    ///
    /// ⚠️ THIS CARRIES THE DECISION, NOT THE INPUTS. The callee receives the ALREADY-COMBINED mute
    /// (`isMuted || offSpeed || deckLinkOwnsAudio`) and the fader value — it does not get the three
    /// terms and re-derive them. That is the whole point: one rule, computed once, applied to two
    /// outputs. A callee that recombined them would be a second control, which is what this exists
    /// to avoid.
    ///
    /// Assigning it FIRES IT IMMEDIATELY (`didSet`), so a transport wired up after the user has
    /// already muted or moved the fader inherits the current state instead of starting at full
    /// volume. That seeding is the reason this is a `didSet` and not a plain stored closure.
    ///
    /// MAIN ACTOR, like everything else here.
    public var externalAudioOutput: ((_ muted: Bool, _ volume: Float) -> Void)? {
        didSet { applyAudioMute() }
    }

    /// Effective renderer mute = the user's mute OR an active non-1× shuttle OR the SDI destination
    /// owning the program (D4b-3).
    /// Fast-forward replays audio at >1× (pitch/garble), so we mute off-speed and
    /// restore the user's choice when returning to 1× — standard NLE behavior.
    private func applyAudioMute() {
        let offSpeed = shuttleRate != 0 && shuttleRate != 1
        // An audio-only file reaches the card since 0.9.3 (B5) on the card's clock, so the destination rules for it as for a video
        // file. With the gate off (`MANIFOLD_CARDLOCK_1B=0`) the card has no clock for it, and 0.9.2's exception stands: the Mac plays
        // it, or it would be heard nowhere.
        let audioOnlyOffCard = mediaKind == .audioOnly && !CardClockAudio.stage1b
        let effectiveMute = isMuted || offSpeed || (deckLinkOwnsAudio && !audioOnlyOffCard)
        audioRenderer.isMuted = effectiveMute
        // The SAME decision, handed to any transport that plays through its own output rather than
        // through `audioRenderer`. All three terms reach it because all three are already combined
        // above; `deckLinkOwnsAudio` is the one that matters most here, because it is what stops
        // the program being heard from the card AND the Mac at the same time.
        externalAudioOutput?(effectiveMute, volume)
        // D4b-2: mirror the same decision for the SDI audio stream, which pulls from a callback thread
        // and cannot touch main-actor state. One addition the PULL model forces: PAUSE is silence too.
        // The system renderer gets that for free (a stopped synchronizer clock simply stops pulling);
        // the card asks for samples at ~50 Hz regardless, and the source time it asks at is frozen while
        // paused — so serving PCM would re-send the same window forever (a drone). Silence is the honest
        // answer.
        //
        // ⚠️ `hasMedia &&` IS WHAT MAKES THAT RULE APPLY TO FILES ONLY, AND IT IS A FIX, NOT A TIDY.
        //
        // `shuttleRate != 1` is a PROXY for "the source's time is frozen". That proxy is sound for a
        // file and FALSE FOR EVERY LIVE SOURCE: nothing in the NDI, WHEP, SRT or HLS paths ever calls
        // `setShuttleRate`, and the live takeover's `stop()` zeroes it — so `shuttleRate` is 0 for all
        // four, the gate read `true` forever, and `RenderAudioSamples` took its `if (silent)` branch on
        // every callback. MEASURED: a live HLS run scheduled 2025545 audio frames of which real=0f,
        // every sampled callback on "silent=true → SILENCE · transport gate". No live transport had
        // ever embedded audio on SDI. A live feed's source time is NOT frozen — the ring is being
        // filled by the transport in real time — so the reasoning above simply does not transfer to it.
        //
        // `hasMedia` is the engine's existing term for "a FILE is the source": no live path sets it,
        // and `liveStreamWillActivate` → `stop()` clears it on the deck a stream takes over. So a
        // paused FILE still serves silence (unchanged, deliberate, see above) while a live source is
        // gated on `isMuted` alone.
        //
        // ⚠️ DO NOT "UNIFY" THIS WITH `offSpeed` ABOVE. That term's `!= 0` conjunct is load-bearing in
        // the opposite direction — it is why HLS desktop audio survives at `shuttleRate == 0`. Making
        // the two expressions match would silence HLS on the Mac.
        //
        // Net: real PCM at exactly 1× forward for a file, whenever unmuted for a live source.
        //
        // An audio-only file: on the card's clock since B5 (0.9.3), as a video file; silence only with the gate off.
        setCardAudioSilent(isMuted || audioOnlyOffCard || (hasMedia && shuttleRate != 1))
        updateCardAudioRoute()   // every input to who owns the sound comes through here
    }

    /// D4b-2: thread-safe mirror of the SDI audio gate, readable from the DeckLink audio-callback
    /// thread (same rationale as `effectiveRangeMirror` for the render thread). TRUE → the SDI stream
    /// must carry silence. Starts true: nothing is playing at init.
    private nonisolated let cardAudioLock = NSLock()
    private nonisolated(unsafe) var cardAudioSilentMirror = true

    private nonisolated func setCardAudioSilent(_ silent: Bool) {
        cardAudioLock.lock(); cardAudioSilentMirror = silent; cardAudioLock.unlock()
    }

    /// True when the SDI audio stream must carry SILENCE — the user muted, or the transport is not at
    /// exactly 1× forward (paused, or an off-speed JKL shuttle whose audio the 1×-only decode pump
    /// cannot supply). The card is still fed zeros, never starved. Real scrub audio is a separate DSP
    /// feature, deliberately deferred.
    public nonisolated func isCardAudioSilent() -> Bool {
        cardAudioLock.lock(); defer { cardAudioLock.unlock() }
        return cardAudioSilentMirror
    }

    public func play() { setShuttleRate(1) }

    public func pause() { setShuttleRate(0) }

    public func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    /// Arm/disarm looping. Takes effect at the next end-of-media during normal forward play.
    public func toggleLoop() { isLooping.toggle() }

    // MARK: - JKL shuttle transport

    /// Core rate control. Positive rates are REAL forward playback driven by the
    /// synchronizer (the pump feeds frames as fast as the renderer requests).
    /// Zero pauses. Negative rates start a best-effort reverse jog (the
    /// forward-only reader can't decode backward — see startReverseJog).
    public func setShuttleRate(_ rate: Float) {
        // Reverse is a video pump (`startReverseJog`), so an audio-only file has none: J pauses it, as K does.
        let floor = mediaKind == .audioOnly ? 0 : -maxShuttleRate
        let clamped = max(floor, min(maxShuttleRate, rate))
        if clamped != 0 { releaseStepPosition() }   // the playhead is about to move by itself
        if clamped >= 0 { stopReverseJog() }
        shuttleRate = clamped
        applyAudioMute()
        if clamped > 0 {
            setTransportRate(clamped)
            isPlaying = true
        } else if clamped == 0 {
            setTransportRate(0)
            isPlaying = false
        } else {
            setTransportRate(0)      // synchronizer can't drive the backward pump
            isPlaying = true
            startReverseJog()
        }
    }

    /// L — step forward (1 → 2 → 4 → 8). Tapping forward while reversed or paused
    /// snaps to 1× (direction switch interrupts).
    public func shuttleForward() {
        setShuttleRate(shuttleRate < 1 ? 1 : min(shuttleRate * 2, maxShuttleRate))
    }

    /// J — step reverse (-1 → -2 → -4 → -8). Tapping reverse while forward or
    /// paused snaps to -1× (direction switch interrupts).
    public func shuttleBackward() {
        setShuttleRate(shuttleRate > -1 ? -1 : max(shuttleRate * 2, -maxShuttleRate))
    }

    /// K — pause from any shuttle speed.
    public func shuttlePause() { setShuttleRate(0) }

    /// Step exactly one frame and pause (arrow-key jog). Re-seeks to the target
    /// frame via the reader and holds it at rate 0.
    /// Step by whole frames. Bound to ← / → (one frame) and ⇧← / ⇧→ (one second).
    ///
    /// ── THE SEEKS COALESCE. ⚠️ AND THE BACKLOG THIS GUARDS AGAINST WAS NOT OBSERVED ─────────
    ///
    /// This was `Task { await beginReading(...) }` — one unbounded Task per call, each doing a full
    /// reader teardown and rebuild (cancel the AVAssetReader, flush both renderers, construct a new
    /// reader and FrameSource). The worry was that key repeat (~30/s) would outrun the rebuild and
    /// leave a queue draining after the key came up, with the picture still travelling.
    ///
    /// ⚠️ MEASURED, AND IT DID NOT. Instrumented build, 60 programmatic steps at 200 Hz — six times
    /// real key repeat — on 1080p ProRes 422 HQ from local disk:
    ///
    ///     per-press Task : 60 steps → 60 rebuilds, 1 rebuild after the last step, 9 ms tail
    ///     coalesced      : 60 steps → 46 rebuilds, 1 rebuild after the last step, 8 ms tail
    ///
    /// A rebuild finishes in well under 5 ms on that file, so nothing accumulated either way. Do not
    /// read the coalescer as a fix for a bug anyone has seen.
    ///
    /// IT IS KEPT AS A BOUND, NOT A REPAIR. The measurement holds for ONE file on ONE machine, and
    /// the quantity it depends on — how long a reader rebuild takes — is exactly what grows with
    /// raster, codec and storage: 8K ProRes off a network volume is the case where a 33 ms budget
    /// stops being comfortable, and it is not a case that can be tested here. `pendingStepTarget`
    /// holds the newest destination; the first call starts a drain loop and every call while that
    /// loop runs merely overwrites the target. So the outstanding work is one rebuild in flight plus
    /// at most one queued behind it, WHATEVER the repeat rate and however slow the media, and the
    /// last rebuild always lands on the final position. Intermediate frames are skipped rather than
    /// decoded, which is the right reading of a held key: the user is asking to travel, not to see
    /// every frame on the way. On fast media it is a 23% reduction in rebuilds and nothing else.
    ///
    /// ⚠️ THE ACCUMULATOR READS `pendingStepTarget` FIRST, NOT `currentTime`. The pump writes
    /// `currentTime` from decoded PTS, so during a drain it lags behind the steps already accepted;
    /// accumulating from it would make a held key fight its own decoder and advance erratically.
    public func stepFrame(by frames: Int) {
        let fps = (metadata?.frameRate ?? 0) > 0 ? metadata!.frameRate : 24
        setShuttleRate(0)
        let base = pendingStepTarget ?? currentTime
        // ── THE AVFoundation PATH STEPS ON THE TRACK'S OWN FRAME TIMES ───────────────────────────
        // From the frame on screen at `base` to the one `frames` away, clamped to the last frame that exists, and
        // `currentTime` set to that frame's exact time; the drain hands the reader the same frame as a `CMTime`.
        // The arithmetic below this branch landed every NTSC-rate step one frame early (see `frameGrid`). The libav
        // path steps on its own grid too since 2026-10-17; `beginLibavReading` starts at the same exact frame.
        if let grid = frameGrid {
            // From the frame the previous press went to, when there was one and nothing else has moved the playhead
            // since (`stepFrameIndex`); else from the frame on screen. Every press moves exactly `frames`, clamped.
            let index = grid.frame(steppingFromIndex: stepFrameIndex ?? grid.frame(atSeconds: base), by: frames)
            stepFrameIndex = index
            let target = grid.seconds(ofFrame: index)
            currentTime = target
            pendingStepTarget = target
            guard !stepDrainRunning else { return }
            stepDrainRunning = true
            Task { await drainPendingSteps() }
            return
        }
        // ⚠️ THE CEILING IS THE LAST FRAME, NOT `duration`, and the two are not the same instant.
        // `duration` is the end of the last frame's interval — one frame TIME past the last frame's
        // presentation time — so clamping there parked the playhead on a frame index that does not
        // exist: stepping to the end of a 96-frame file read `01:00:04:00`, i.e. frame 96 of 0…95.
        // Harmless-looking until timecode entry arrived and clamped to `totalFrames` (95,
        // `01:00:03:23`), at which point ← / → and a typed timecode disagreed about where the end is
        // and one of them was quoting a frame you cannot see.
        let lastFrameTime = Double(totalFrames) / fps
        let target = max(0, min(base + Double(frames) / fps, lastFrameTime))
        currentTime = target
        pendingStepTarget = target
        guard !stepDrainRunning else { return }   // the running drain will pick this target up
        stepDrainRunning = true
        Task { await drainPendingSteps() }
    }

    /// The track's frame grid, or nil — with a `[STEP]` line either way, so a file that steps the old way says why.
    private static func makeFrameGrid(for track: AVAssetTrack, url: URL) async -> FrameGrid? {
        guard let (range, minDuration, nominal) = try? await track.load(.timeRange, .minFrameDuration, .nominalFrameRate)
        else {
            print("[STEP] \(url.lastPathComponent): track timing unreadable — stepping on the nominal rate")
            return nil
        }
        guard let grid = FrameGrid(origin: range.start, frameDuration: minDuration,
                                   trackDuration: range.duration, nominalFrameRate: nominal) else {
            print("[STEP] \(url.lastPathComponent): no constant frame duration (min \(minDuration.value)/\(minDuration.timescale), "
                  + "nominal \(nominal) fps) — variable rate or unreadable; stepping on the nominal rate")
            return nil
        }
        print("[STEP] \(url.lastPathComponent): frame \(minDuration.value)/\(minDuration.timescale) s, "
              + "\(grid.frameCount) frames, origin \(range.start.value)/\(range.start.timescale)")
        return grid
    }

    /// The libav path's grid: one frame is the inverse of libav's guessed rate as a rational, frame 0 is the engine
    /// timeline's 0 (the sources subtract the stream's start time), and the count is the VIDEO stream's
    /// (`StreamInfo.videoFrameCount`), falling back to the container's duration. libav states one rate, so there is
    /// no average to test it against: the grid is treated as constant-rate, which every file on this path (MXF, DNx
    /// and ProRes) is. A `[STEP]` line says what it was built from.
    private static func makeLibavFrameGrid(_ info: LibavFrameSource.StreamInfo, url: URL) -> FrameGrid? {
        guard let fd = info.frameDuration else {
            print("[STEP] \(url.lastPathComponent): libav states no frame rate — stepping on the nominal rate")
            return nil
        }
        let count = info.videoFrameCount ?? Int((info.durationSeconds / fd.seconds).rounded())
        let rate = Float(Double(fd.timescale) / Double(fd.value))
        guard count >= 1,
              let grid = FrameGrid(origin: .zero, frameDuration: fd,
                                   trackDuration: CMTimeMultiply(fd, multiplier: Int32(clamping: count)),
                                   nominalFrameRate: rate) else {
            print("[STEP] \(url.lastPathComponent): libav timing unusable (frame \(fd.value)/\(fd.timescale), "
                  + "\(count) frames) — stepping on the nominal rate")
            return nil
        }
        print("[STEP] \(url.lastPathComponent): libav frame \(fd.value)/\(fd.timescale) s, \(grid.frameCount) frames "
              + "(\(info.videoFrameCount == nil ? "container duration" : info.videoFrameCountBasis)), origin 0")
        return grid
    }

    /// Something other than a step moved the playhead: the next press steps from the frame on screen, and the clock
    /// observer publishes `currentTime` again. See `stepFrameIndex`.
    private func releaseStepPosition() {
        stepFrameIndex = nil
    }

    /// Rebuild to the newest requested position until no newer one has arrived. See `stepFrame`.
    private func drainPendingSteps() async {
        defer { stepDrainRunning = false }
        let generation = loadGeneration
        while let target = pendingStepTarget {
            pendingStepTarget = nil
            // A load (or a stop) during the drain retires it: the targets belong to the file that
            // was open when they were typed, and seeking the NEW file to them would be nonsense.
            // Same generation authority the inspection Tasks use.
            guard loadGeneration == generation, hasMedia else { return }
            // On the grid the target is a frame's exact time; the reader starts at that frame as a `CMTime`, not at
            // `target` rounded to 600ths (which put 23.976 frame 1 at 25/600 s, inside frame 0).
            let exactStart = useLibav ? nil : frameGrid.map { $0.time(ofFrame: $0.frame(atSeconds: target)) }
            await beginReading(from: target, resumePlaying: false, exactStart: exactStart)
        }
    }

    private func startReverseJog() {
        reverseTimer?.invalidate()
        let speed = -shuttleRate                 // positive magnitude
        let tick = reverseTickInterval
        let timer = Timer(timeInterval: tick, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reverseStep(speed: speed, tick: tick) }
        }
        RunLoop.main.add(timer, forMode: .common)
        reverseTimer = timer
    }

    private func reverseStep(speed: Float, tick: Double) {
        let newTime = currentTime - Double(speed) * tick
        if newTime <= 0 {
            currentTime = 0
            setShuttleRate(0)                    // hit the head — stop at 0
            return
        }
        currentTime = newTime
        Task { await beginReading(from: newTime, resumePlaying: false) }
    }

    private func stopReverseJog() {
        reverseTimer?.invalidate()
        reverseTimer = nil
    }

    /// SOFT RETIREMENT — yield the transport, KEEP the media. The counterpart to `stop()` below,
    /// and the verb arbitration wants almost everywhere `stop()` used to be called.
    ///
    /// ── WHY THIS EXISTS ────────────────────────────────────────────────────────────────────
    ///
    /// `stop()` is a full UNLOAD: it zeroes `hasMedia`, `currentURL`, `duration` and `tcInfo` and
    /// cancels the reader. That is the right verb for the ONE deck a live stream is taking the
    /// display away from — its renderer is about to show something else, so its file has genuinely
    /// gone. It is the wrong verb for every OTHER deck, which under the multi-window model must
    /// keep its paused frame, scopes, inspector and frame export while merely giving up the right
    /// to play. Every "retire the other source" path in the app used to be built on `stop()`, so
    /// every one of them destroyed all four.
    ///
    /// ── WHY THIS IS RATE 0 AND NOT A MUTE ──────────────────────────────────────────────────
    ///
    /// A paused synchronizer is ALREADY silent — `synchronizer.rate = 0` stops the audio renderer
    /// pulling, and `applyAudioMute` (via `setShuttleRate`) also silences the SDI stream. Muting
    /// instead would leave the clock running and the decoder pumping, and would add a SECOND
    /// silence mechanism to keep in step with the first. There is exactly one mechanism, and this
    /// is it.
    ///
    /// Idempotent, and cheap when already parked: the guard keeps a repeated arbitration pass from
    /// republishing `shuttleRate` / `isPlaying` and re-rendering a window for no reason.
    public func yieldTransport() {
        guard isPlaying || shuttleRate != 0 else { return }
        setShuttleRate(0)
    }

    /// Fully stop playback and tear down the current reading session.
    ///
    /// ⚠️ THIS UNLOADS THE FILE. For "stop playing but keep the media", use `yieldTransport()`.
    public func stop() {
        _ = sessionToken.next()
        // ⚠️ A LOAD STILL IN FLIGHT MUST SEE THIS. `loadAsset` suspends at every `await`; without this bump it
        // resumed after a window close, built both readers and called `play()` on a stopped engine with no window,
        // and the audio ran to the end of the file (docs/BUGS.md, "closing a window while its file is still
        // loading"; measured on Space Tech, 2026-10-21). `loadAsset` checks after every await and gives up when either
        // has moved. The generation bump also retires the inspection Tasks, which belong to the departed file.
        loadGeneration &+= 1
        stopCount &+= 1
        // This file's read failure leaves with it: a stream taking the window must not play under its banner.
        if readFailureAnnounced || audioReadFailureAnnounced { playbackError = nil }
        resetReadFailures()
        stopReverseJog()
        shuttleRate = 0
        applyAudioMute()
        setTransportRate(0)
        currentSource?.stop()           // retire the video pump (FrameSource seam)
        currentSource = nil
        libavSource?.stop()             // retire the libav sources (DNxHR path)
        libavSource = nil
        libavAudioSource?.stop()
        libavAudioSource = nil
        // A video pump parked on the window's full queue (`VideoSinkGate`) is released HERE, explicitly: this path flushes
        // only the pacing renderer, never the window's queue, so nothing else would. Resumed, the pump finds its session
        // retired (the token bumped above) and returns, and the gate lets go of it. Left parked, the gate and the pump's
        // closure hold each other, with its reader, until the next load in this window, and for good after a window close.
        videoSinkGate.roomAvailable()
        // Cleared WITH the source, always: it is that source's stream list, and a count left
        // standing would keep the toolbar offering a choice against an unloaded file.
        libavAudioInfo = nil
        installScrubProducer(for: nil, useLibav: false)   // retire the scrub producer

        // Audio is its OWN reader + pump now, so it retires through its own teardown — which bumps
        // `audioSessionToken`, stops the pump, cancels that reader, flushes the renderer and drops
        // the tap's ring. Missing this would leave an audio pump running against an unloaded file.
        teardownAudioReading()

        let readerToCancel = reader
        reader = nil
        // Serialize cancellation behind both pump queues so it can't overlap an
        // in-flight copyNextSampleBuffer() on either queue.
        videoPumpQueue.async {
            self.audioPumpQueue.async {
                readerToCancel?.cancelReading()
            }
        }

        videoRenderer?.flush()
        // Back to "don't know", NOT to "no audio": nothing is loaded, so there is nothing to
        // assert. A meter must not report absence on the strength of a teardown.
        audioPresence = .unknown
        audioCaveat = nil
        isPlaying = false
        currentTime = 0
        // An outstanding frame-step destination belongs to the file that just left. Left set, it
        // would become the accumulator's base for the first step of the NEXT source (see
        // `stepFrame`), so a step in a freshly loaded file would start from the old one's position.
        pendingStepTarget = nil
        stepFrameIndex = nil
        sampleGrid = nil
        // A full teardown must leave NO transport readout from the departed source: the same
        // incoherence we fixed for scopes (blank-on-disconnect). duration + tcInfo drive the
        // scrubber range and the source/end-timecode readouts; without this a file→stream takeover
        // (this runs via onWillActivateStream) or a disconnect leaves the old file's end timecode
        // (e.g. 01:00:37:17) and scrubber length on screen behind the live source. A stream is not
        // seekable, so zeroed readouts (00:00:00 / empty scrubber) are the correct resting state —
        // no live-transport model is implied here. metadata is intentionally left alone: it drives
        // the metadata-onChange scope wiring, which the connecting stream immediately repopulates.
        duration = 0
        setFileTimecode(nil)
        hasMedia = false
        stillPicture = nil
        stillInfo = nil
        onStillScopeFrame?(nil)
        mediaKind = .none
        currentURL = nil
        // …AND THE SHAPE IS A TRANSPORT READOUT TOO, for exactly the reason the block above gives.
        // It was missed when that reasoning was applied to duration and tcInfo, and the omission
        // only became visible once live sources started publishing a size of their own: a stream
        // taking a deck over (this runs via onWillActivateStream) would otherwise inherit the
        // departed FILE's aspect and hold it until its own first frame arrived — a 4:3 file's lock
        // on a 16:9 stream, which is worse than the no-lock state because it looks deliberate.
        // `abandonLoad` used to clear it for the same reason; that function is gone (a refused load
        // no longer empties the deck — see `rejectLoad`), so `stop()` is now the only teardown that
        // has to state this rule. Note `load()` deliberately does NOT clear it — a file→file open
        // holds the previous shape for the few ms until inspection returns, rather than flashing
        // the 16:9 fallback.
        displaySize = nil
        // …AND THE COLOUR STATE WITH IT, same class of bug, one degree nastier. A deck emptied by
        // an unload — including the deck a live stream is taking the display from — must not hand
        // the next source the departed file's colorspace. Unlike `displaySize`, holding the old
        // value across the gap is not a harmless brief inaccuracy: the layer applies its
        // colorspace at PRESENT time, so the next source's FIRST frame would be drawn through the
        // dead file's space and would stay that way until something presented again.
        loadedHDR10 = nil
        onSourceColorTags?(nil, nil, nil, nil)
        onSourceColorNote?(nil)
        // …and the chroma, for the same reason: the readout must not describe a departed file.
        fileChroma = .undetermined
        libavFileFormatDescription = nil
        containerSlackRoute = false
        containerRouteMetadataAsset = nil
        onSourceChroma?(.notStated, nil)
        // …AND THE GEOMETRY WITH IT, same rule one line down: a stale crop would take 32 px off a
        // file that never declared one, which is a worse failure than the padding it removes, and
        // a stale `pasp` would follow the next file into its exported filename.
        onSourceGeometry?(0, 0, .undeclared, .undeclared, .identity)
        onSourceScan?(.notRead)
    }

    /// Publish the frame size of a LIVE (non-file) source into this deck.
    ///
    /// ── WHY LIVE SOURCES NEED A SETTER AT ALL ──────────────────────────────────────────────
    ///
    /// The file paths learn their shape by INSPECTING an asset — `MediaInspector.displaySize`, or
    /// libav's stream info on the MXF path — and publish it once, from inside this class. A stream
    /// has no asset to inspect: its shape is a property of the decoded pictures arriving on a
    /// transport thread, and the transports do not (and must not) know a `FrameEngine` exists. So
    /// the value arrives from outside, through `LiveDisplaySize` → `DeckRegistry` → here.
    ///
    /// ── WHAT IT IS AND IS NOT ──────────────────────────────────────────────────────────────
    ///
    /// The file value is `naturalSize × preferredTransform` — rotation-corrected, NOT PAR-corrected.
    /// The honest live equivalent is the DECODED BUFFER's dimensions, which is what the callers
    /// pass: no rotation exists to correct (no transport carries one), and no PAR is applied
    /// because none of the three currently gives us one to apply. That makes the two paths agree
    /// on the one thing that matters — both describe the geometry the renderer actually draws into
    /// the video rect — and it means a live value is a SQUARE-PIXEL assumption, stated here rather
    /// than implied.
    ///
    /// nil means "no live picture". Idempotent, and guarded so a per-frame publish that has not
    /// changed cannot republish `@Published` state and re-render the window. MAIN ACTOR.
    public func setLiveDisplaySize(_ size: CGSize?) {
        guard displaySize != size else { return }
        displaySize = size
    }

    public func seek(to seconds: Double) {
        releaseStepPosition()
        let clamped = max(0, min(seconds, duration))
        Task { await beginReading(from: clamped, resumePlaying: isPlaying) }
    }

    /// Monitor a different audio track. Governs PLAYBACK, not just metering: the selected track is
    /// the one that feeds the audio renderer, and — because the tap is teed off that same enqueue —
    /// the meters and the DeckLink audio stream follow it without any further wiring.
    ///
    /// ── THE PICTURE DOES NOT MOVE ─────────────────────────────────────────────────────────────
    ///
    /// This rebuilds the AUDIO reader ONLY. The video reader, the FrameSource, the video renderer
    /// and `synchronizer.rate` are all untouched, so there is no flush, no re-anchor and no
    /// re-preroll on the video side — the frame on screen is not disturbed and playback does not
    /// pause. It reads as a change of what you are hearing, not as a playback glitch.
    ///
    /// This used to rebuild BOTH readers (it called `beginReading`, i.e. the seek path) because a
    /// single `AVAssetReader` carried both tracks and its outputs are frozen at `startReading()` —
    /// MEASURED: `canAdd` is true before the start and false after. Decoupling audio onto its own
    /// reader is what removed that. See `audioReader` for why this cannot introduce drift.
    ///
    /// The audible cost is one renderer flush plus the new reader's spin-up — MEASURED at 3–4 ms
    /// warm for an audio-only reader, against 25–33 ms for the full rebuild this replaced. Under a
    /// frame either way, and this is a deliberate, occasional action.
    ///
    /// No-ops on an unchanged index and on an out-of-range index.
    ///
    /// ⚠️ THE `useLibav` BRANCH IS `beginReading`'S, NOT A SECOND DISPATCH. That function's first
    /// line is the same test for the same reason — which decode path owns this file — and the two
    /// must not be able to disagree about it. Everything BELOW the branch is the AVFoundation
    /// rebuild and reads `audioTracks`, which is empty on the libav path; everything the libav path
    /// needs is in `selectLibavAudioStream`.
    ///
    /// `selectedAudioTrackIndex` is NOT branched — see its declaration. Both paths move the one
    /// shared index, and both keep the invariant that row N is the monitored stream.
    public func selectAudioTrack(_ index: Int) {
        if useLibav {
            selectLibavAudioStream(index)
            return
        }
        guard audioTracks.indices.contains(index), index != selectedAudioTrackIndex else { return }
        selectedAudioTrackIndex = index
        // Positioned at the playhead, NOT at zero. `beginAudioReading` tears down the previous
        // audio session (which drops the old track's PCM from the ring) and starts the new one
        // against the clock that is still running.
        let at = CMTime(seconds: currentTime, preferredTimescale: 600)
        let offset = stage2ArmOffset(from: at.seconds)
        Task { await beginAudioReading(from: at, axisOffset: offset) }
    }

    /// The libav half of `selectAudioTrack`: bind the decoder to a different `AVStream` of the same
    /// file, positioned at the playhead. The demuxer, the video source, the video renderer and
    /// `synchronizer.rate` are all untouched, so — exactly as on the AVFoundation path — this reads
    /// as a change of what you are hearing, not as a playback glitch.
    ///
    /// ── ⚠️ THE ARRAY POSITION IS TRANSLATED HERE, INSIDE THE ENGINE ───────────────────────────
    ///
    /// `InspectorPanel` and the toolbar picker pass an array POSITION and must keep doing so — it
    /// is the number `selectedAudioTrackIndex` holds and the number the rows are enumerated at.
    /// `streams[index].streamIndex` is the `AVStream` index, which is what a decoder is bound with
    /// and what `av_seek_frame` takes; on an MXF the two differ by the video stream sitting at #0.
    /// A UI that passed the stream index would be carrying a libav detail, and the first
    /// interleaved container would make every row off by one.
    ///
    /// (This reads the translation from `libavAudioInfo` rather than from
    /// `metadata.audioTracks[index].sourceStreamIndex`. It is the SAME number — that field is
    /// filled from this array in `audioTrackRow` — but this array is the source of it, is not
    /// published, and exists on the `.mov`-DNxHR sub-path too, where `applyLibavAudioTrack` bails
    /// on `videoTrack != nil` and the rows are AVFoundation's with a nil `sourceStreamIndex`.)
    ///
    /// ── ⚠️ TEARDOWN, THEN SWAP, THEN ARM ─────────────────────────────────────────────────────
    ///
    /// `teardownAudioReading()` is what retires the PREVIOUS arm — `LibavAudioSource.arm` calls
    /// `requestMediaDataWhenReady` with no preceding `stopRequestingMediaData`, which is only safe
    /// because every caller has just done exactly this (`beginLibavReading` does, at its top). It
    /// also bumps `audioSessionToken` so a callback already inside the pump's
    /// `while isReadyForMoreMediaData` loop bows out at its next `current()` check, flushes the
    /// renderer of the old stream's queued PCM, and resets the tap's ring so no sample from the
    /// previous stream is served across the swap. It is a no-op on this path's `audioReader`
    /// (nil here) — the same call `beginLibavReading` already makes for the same reason.
    ///
    /// The swap and the seek are then ordered by the pump queue, not by convention — see
    /// `LibavAudioSource.selectStream`.
    private func selectLibavAudioStream(_ index: Int) {
        guard let info = libavAudioInfo, let source = libavAudioSource,
              info.streams.indices.contains(index), index != selectedAudioTrackIndex else { return }
        let stream = info.streams[index]
        let previous = selectedAudioTrackIndex
        selectedAudioTrackIndex = index
        // Set from the stream we are switching TO, before a single buffer of it has been decoded.
        // It sizes the meters' bars (see `audioPresence`), and it was established once from the
        // decoded stream's channel count in `beginLibavReading` — a switch to a stereo stream that
        // left it at 6 would draw six bars over two channels of audio.
        audioPresence = stream.channels > 0 ? .present(channels: stream.channels) : .unknown

        teardownAudioReading()
        // The same two-step `beginLibavReading` and `beginAudioReading` both perform: the teardown
        // above bumped and discarded, this bumps and keeps. Straight-line main-actor code between
        // them, so nothing can interleave and strand this token stale-on-arrival.
        let audioSession = audioSessionToken
        let audioToken = audioSession.next()
        source.selectStream(stream.streamIndex, fromSeconds: currentTime,
                            isCurrent: { audioSession.isCurrent(audioToken) },
                            completion: { [weak self] ok in
            guard !ok else { return }
            Task { @MainActor in self?.revertLibavAudioSelection(to: previous, failed: stream) }
        })
    }

    /// The stream had no usable decoder, so the swap changed nothing and the PREVIOUS stream is
    /// still bound and still playing (`LibavAudioSource.rebindOnPump` builds before it commits).
    /// Put the selection back so the panel is not marking a row nothing is decoding.
    ///
    /// ⚠️ THE ROW MARK IS THE POINT, NOT TIDINESS. `selectedAudioTrackIndex` is what the meters
    /// take their channel ROLES from and what the inspector marks as monitored; left on a stream
    /// that never bound, the meters would label the old stream's bars with the new stream's layout
    /// — a wrong label on the instrument someone uses to decide which channel is which, which is
    /// the one failure this whole area is written to avoid.
    ///
    /// `open()` enumerates from `codecpar` and never asks whether a decoder exists, so this is a
    /// real state and not a defensive one: an MXF may carry a stream in a codec the vendored
    /// FFmpeg build has no decoder for, and it will be listed and offered.
    private func revertLibavAudioSelection(to index: Int,
                                           failed: LibavAudioSource.AudioInfo.StreamInfo) {
        guard let info = libavAudioInfo, info.streams.indices.contains(index) else { return }
        selectedAudioTrackIndex = index
        let restored = info.streams[index]
        audioPresence = restored.channels > 0 ? .present(channels: restored.channels) : .unknown
        playbackNotice = "Audio stream #\(failed.streamIndex) (\(failed.codecName)) "
            + "couldn’t be decoded — still monitoring stream #\(restored.streamIndex)."
        print("FrameEngine: libav audio stream #\(failed.streamIndex) (\(failed.codecName)) "
            + "has no usable decoder — selection reverted to #\(restored.streamIndex)")
    }

    /// Current frame from the start of the file (0-based).
    public var currentFrame: Int {
        let fps = (metadata?.frameRate ?? 0) > 0 ? metadata!.frameRate : 24
        return Int((currentTime * fps).rounded())
    }

    public var totalFrames: Int {
        // The last frame's index. On the grid, counted from the track (see `frameGrid`); the ceiling a step clamps to.
        if let grid = frameGrid { return grid.lastIndex }
        let fps = (metadata?.frameRate ?? 0) > 0 ? metadata!.frameRate : 24
        return max(Int((duration * fps).rounded()) - 1, 0)
    }

    /// During a scrub drag: just track the target and show it on the clock,
    /// WITHOUT rebuilding the reader every tick (that storms the decoder).
    ///
    /// AND — when a scrub producer exists — hand that position to the seam. This is the whole of
    /// the view's new job: `ContentView` already called this on every slider callback, so "here is
    /// the position" needed no new call site. Everything the view used to own about the request
    /// (the in-flight latch, the media-distance gate, the generation stamp) is gone from it; the
    /// coalescer owns the first, deleted the second, and the token below replaces the third.
    public func scrubSeek(to seconds: Double) {
        releaseStepPosition()
        let clamped = max(0, min(seconds, duration))
        currentTime = clamped
        // libav: the frame whose interval holds the position, at its exact time — the frame the release
        // (`exactSeek` → `beginLibavReading`) will show. Unsnapped, the scrub producer showed the NEXT frame for any
        // position part-way through one, for the reason `beginLibavReading` gives. AVFoundation is unchanged.
        let target = useLibav ? (frameGrid.map { $0.seconds(ofFrame: $0.frame(atSeconds: clamped)) } ?? clamped) : clamped
        scrubCoalescer?.submit(target)
    }

    /// On scrub release (or a discrete seek): do the real reader rebuild.
    public func exactSeek(to seconds: Double) {
        // Release is the natural edge for the drag's `[SCRUB]` summary: it is the one moment that
        // means "that gesture is over". No-op when no producer ran.
        scrubCoalescer?.flushStats(label: currentURL?.lastPathComponent ?? "—")
        seek(to: seconds)
    }

    /// Build the scrub producer for `url`, or tear the old one down and build nothing.
    ///
    /// ── ONE FUNCTION, BOTH COMMIT PATHS, AND THE TEARDOWN IN THE SAME PLACE ───────────────────
    ///
    /// The lifecycle is the one `libavThumbnailSource` used to have — created in `loadAsset`'s PHASE 2 and
    /// in `loadMXF`, released in `stop()` and at the top of the next commit. Only the object is
    /// different. Calling this at the top of a commit with `url: nil` is the teardown.
    ///
    /// ⚠️ THE TOKEN IS CHECKED AT DELIVERY, NOT AT REQUEST, and the difference is a real bug and
    /// not a formality. A scrub frame decoded from the OLD file can reach the renderer AFTER the
    /// new file's `setSourceColorSpace(...)` has been installed on the layer — old pixels drawn
    /// through the new file's colour state. The renderer already has a diagnostic for exactly that
    /// condition (`[EDR] … ⚠️ AFTER a frame was already on screen`). A check at request time is
    /// necessary and not sufficient: the window that matters is between the decode STARTING and
    /// the pixels LANDING, which is precisely the window a load can slip into. So the check lives
    /// in the delivery closure below, one line before the hand-off.
    /// The route the current scrub producer was built for, so `makeFrameProducer` builds the same kind.
    private var scrubRoute: (url: URL, useLibav: Bool)?

    /// The current file decodes through libav (MXF, the container route), not AVFoundation. Nil with no file. Marker
    /// thumbnails read an AVFoundation file frame-exactly themselves (`ExactFrameGrabber`) and use `makeFrameProducer`
    /// only for libav files (docs/MARKERS_PLAN.md §4.4).
    public var frameRouteUsesLibav: Bool? {
        guard let r = scrubRoute, r.url == currentURL else { return nil }
        return r.useLibav
    }

    /// Sent with the file's URL the moment `frameRouteUsesLibav` becomes known for it (`installScrubProducer`), so the
    /// marker thumbnailer can start work it held back for the route (docs/CHAPTER_MARKERS_PLAN.md §14.6). A subject, not
    /// `@Published`: nothing redraws. Only tells; changes nothing in decode, playback or the pull.
    public let frameRouteDecided = PassthroughSubject<URL, Never>()

    /// The pixel format playback and scrub decode this file to (the file's chroma, Stage 3b S2, and its stream's range).
    public var decodePixelFormat: OSType { videoPixelFormat }

    /// A NEW decoder for frames out of band — marker thumbnails (docs/MARKERS_PLAN.md §4.4) — built exactly as the scrub
    /// producer is (same demuxer route, pixel format and ProRes options), but its own: its seeks never touch the scrub
    /// producer's or playback's. The caller owns it and must `close()` it. Nil with no file.
    public func makeFrameProducer() -> ScrubFrameProducer? {
        guard let route = scrubRoute, route.url == currentURL else { return nil }
        return route.useLibav
            ? LibavScrubProducer(url: route.url, pixelFormat: videoPixelFormat,
                                 fileFormatDescription: libavFileFormatDescription,
                                 proResVideoToolbox: proResVideoToolbox(for: route.url),
                                 proResHeaderColor: proResHeaderColor(for: route.url), h264: mxfH264)
            : AVPlayerScrubProducer(url: route.url, pixelFormat: videoPixelFormat)
    }

    private func installScrubProducer(for url: URL?, useLibav: Bool) {
        scrubRoute = url.map { ($0, useLibav) }
        scrubCoalescer?.close()
        scrubCoalescer = nil
        // Bumped on teardown as well as on install, so a completion still in flight from the
        // producer just closed cannot deliver into the next file.
        let token = scrubToken.next()

        guard let url else { return }
        frameRouteDecided.send(url)   // `scrubRoute` is set above: the route is known from here

        // ── TWO PRODUCERS, ONE DESTINATION. THIS BRANCH IS THE WHOLE SELECTION. ───────────────
        //
        // It sits exactly where the overlay branch used to be selected, and it is the ONLY place
        // the corpus is split. `useLibav` is the same flag playback already routes on
        // (`MediaInspector.requiresLibavDecode`, plus MXF unconditionally), so scrub and playback
        // can never disagree about which demuxer a file needs.
        //
        // Below this line nothing is producer-specific: the same coalescer, the same delivery-side
        // token, the same `onScrubFrame` → `presentImmediate`. There is no `CGImage` on either
        // path any more, and therefore no second display path, no second colour-management mode,
        // and no format a scope cannot sample.
        let producer: ScrubFrameProducer = useLibav
            ? LibavScrubProducer(url: url, pixelFormat: videoPixelFormat,
                                 fileFormatDescription: libavFileFormatDescription,
                                 proResVideoToolbox: proResVideoToolbox(for: url),
                                 proResHeaderColor: proResHeaderColor(for: url), h264: mxfH264)
            : AVPlayerScrubProducer(url: url, pixelFormat: videoPixelFormat)
        // The 8-bit flag, as playback sets it (`beginReading`): AVFoundation frames only.
        let eightBit = !useLibav && fileChroma.eightBitSource
        scrubCoalescer = ScrubCoalescer(producer: producer) { [weak self] frame in
            guard let self else { return }
            guard self.scrubToken.isCurrent(token) else { return }   // ← the delivery-side check
            SourceBitDepth.mark(frame.pixelBuffer, eightBit: eightBit)
            self.onScrubFrame?(frame.pixelBuffer, frame.pts)
        }
    }

    /// The source timecode at a time on the file's timeline: the file's start TC plus however many
    /// frames have elapsed.
    ///
    /// ── ⚠️ SECONDS→FRAMES USES THE EXACT RATE, NOT `nfr`, AND THAT IS A CORRECTION ───────────
    ///
    /// This line read `seconds * Double(tc.nfr)` — the INTEGER rate — and for every NTSC-family rate
    /// that is the wrong conversion by exactly the 1000/1001 pulldown factor:
    ///
    ///   * `nfr` is 24 for a 23.976 file, and it is CORRECT for splitting a frame count into
    ///     HH:MM:SS:FF — SMPTE labels count 24 frames per timecode second, which is the whole point
    ///     of the rate. `format(...)` below still takes it, unchanged.
    ///   * But the frame INDEX at time t is `round(t × 23.976)`, not `round(t × 24)`. Using 24
    ///     over-counted by 0.1% — one frame per ~1000, so the readout ran a frame ahead of the
    ///     picture after ~42 s and about fourteen frames ahead by the ten-minute mark.
    ///
    /// It was invisible while the readout was the only consumer: a display that drifts against
    /// itself consistently still looks like a timecode. It stopped being invisible when timecode
    /// ENTRY arrived, because entry closes the loop — type a timecode, seek to it, read it back —
    /// and the loop did not close. Every other frame-index site in this engine (`currentFrame`,
    /// `totalFrames`, `stepFrame`) already used the exact rate; this was the odd one out.
    ///
    /// Rate precedence matches `TimecodeContext` in the app layer, deliberately: the metadata rate is
    /// authoritative and the timecode track's own rate is the fallback, so the readout and the entry
    /// that has to land on it can never derive a frame from two different numbers.
    public func currentSourceTimecode(at seconds: Double) -> String? {
        guard let tc = tcInfo, tc.nfr > 0 else { return nil }
        let declared = metadata?.frameRate ?? 0
        let rate = declared > 0 ? declared : tc.fps
        guard rate > 0 else { return nil }
        let elapsedFrames = Int((seconds * rate).rounded())
        return TimecodeReader.format(frameCount: tc.startFrame + elapsedFrames,
                                     nfr: tc.nfr, fps: tc.fps, dropFrame: tc.dropFrame)
    }

    public func endSourceTimecode() -> String? {
        currentSourceTimecode(at: duration)
    }

    /// ── REFUSE A FILE WITHOUT TOUCHING WHAT IS ALREADY LOADED ───────────────────────────────
    ///
    /// Raise `notice` in the UI's banner and do NOTHING ELSE. The deck keeps its media, its
    /// position, and its playback: you dropped the wrong file, you do not lose the right one.
    ///
    /// ⚠️ THIS IS ONLY SAFE BECAUSE OF WHERE IT IS CALLED FROM, and that is the whole of the
    /// change it belongs to. Every caller is in `loadAsset`'s VETTING PHASE, which runs before the
    /// function has written a single field — see the phase comment there. A refusal reached after
    /// the commit point would leave a half-built deck, which is worse than either outcome.
    ///
    /// ── WHAT THIS REPLACED, AND THE DISTINCTION THAT WAS MISSING ─────────────────────────────
    ///
    /// This used to be `abandonLoad(notice:)`, which reset the engine to its NO-MEDIA state:
    /// `hasMedia = false`, asset/tracks/generator/metadata/displaySize/duration/tcInfo/currentURL
    /// all cleared, the colour tags nil'd. Reasonable-sounding, and wrong for every case that
    /// actually reached it, because it conflated two different events:
    ///
    ///   * **THIS LOAD FAILED BEFORE IT BEGAN.** Nothing was replaced; the media on screen is
    ///     untouched and still correct. Refuse and say so. ← every caller today
    ///   * **THE MEDIA THAT WAS LOADED IS GONE.** The deck is describing something that can no
    ///     longer draw, so leaving `hasMedia` true would show a transport over a dead file.
    ///
    /// Only the second warrants emptying the deck, and nothing in this engine detects it today. A video
    /// reader that dies mid-playback is detected (`videoReadFailed`) but keeps the deck: the sound and the
    /// parts past the damage still play. If a path is ever added that finds the file itself gone (a
    /// `reinspect`, say), it needs the destructive counterpart,
    /// and the fields listed above are what it has to clear — `hasMedia` above all, since that is
    /// what the UI keys its empty state off (`hasSource = engine.hasMedia || activeLiveSource`),
    /// and the colour tags, since a stale source colourspace is invisible until the NEXT source is
    /// drawn through it. It is deliberately not written until something needs it.
    private func rejectLoad(notice: String) {
        playbackNotice = notice
    }

    /// ══════════════════════════════════════════════════════════════════════════════════════════
    ///  TWO PHASES, AND THE BOUNDARY BETWEEN THEM IS THE POINT OF NO RETURN.
    ///
    ///  **PHASE 1 — VET.** Decide whether this file can be played. Writes NOTHING: not one field,
    ///  not the generation counter, not the libav sources. Every refusal lives here, and because
    ///  nothing has been touched yet, refusing is free — the deck keeps playing whatever it had.
    ///
    ///  **PHASE 2 — COMMIT.** Only now is the previous source torn down and the new one installed.
    ///  Past this line the old media is gone and there is no way back, so nothing here may fail
    ///  soft.
    ///
    ///  ⚠️ THE ORDER USED TO BE THE OTHER WAY AROUND, AND IT COST THE USER THEIR FILE. Both
    ///  refusals sat AFTER the teardown, so dropping a still — or an R3D, or anything AVFoundation
    ///  could not open — stopped the libav sources, replaced the asset, the scrub generator, the
    ///  timecode and the duration, and THEN discovered the file was no good and emptied the deck to
    ///  a bare empty state. A mis-drop destroyed the clip that was on screen. The refusal was
    ///  correct; its position was not.
    ///
    ///  ⚠️ MXF IS NOT VETTED, and that is a stated gap rather than an oversight. AVFoundation
    ///  cannot open it at all, so the phase-1 check has nothing to ask; vetting it means opening it
    ///  through libav, which is most of the work of loading it. The MXF path therefore commits
    ///  immediately, exactly as it did before this split — it has never had a refusal to be
    ///  non-destructive about. When it grows one, it belongs in phase 1 with the others.
    /// ══════════════════════════════════════════════════════════════════════════════════════════
    private func loadAsset(url: URL, autoplay: Bool, requestedAtStops entryStops: Int) async {

        // ⚠️ EVERY `await` BELOW IS FOLLOWED BY `loadAbandoned`, BEFORE ANYTHING IS WRITTEN. The engine can be
        // stopped while this load is suspended — the window closed, a live stream took the deck — and `stop()`
        // bumps `loadGeneration`. A load that carried on regardless rebuilt the readers and called `play()` on an
        // engine with no window, and the audio ran to the end of the file (docs/BUGS.md, "closing a window while
        // its file is still loading"). Phase 1 asks only whether the engine was STOPPED (`stopCount`): another load
        // committing meanwhile is not a reason to give up a newer open. Phase 2 asks whether this load is still the
        // current one (`loadGeneration`, which its own commit bumps and which `stop()` bumps too).
        // `entryStops` is the count when the load was REQUESTED (see `load(url:autoplay:)`).
        if loadStopped(since: entryStops, url, at: "the start") { return }

        // ══════════ PHASE 1 — VET. NOTHING BELOW THIS LINE MAY WRITE STATE. ══════════

        // ── WHAT KIND OF FILE THIS IS, AS FAR AS THE TYPE CAN SAY ─────────────────────────────
        //
        // Every entry point passes through here (a drop, ⌘O, a Finder double-click, a drag to the Dock icon), so this
        // is the one place the answer is made. The vet below can still move a file with no video track to `.audioOnly`.
        var vettedKind: MediaKind = .video
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) {
            vettedKind = .still
        }

        // ── A STILL IMAGE ─────────────────────────────────────────────────────────────────────
        //
        // ImageIO opens and decodes it here, in the vet, off the main actor, so a file that fails is refused with the
        // current file left playing, through the same `rejectLoad` as every other refusal. Manifold's colour path is not
        // involved: the picture goes to an `NSImageView`, as macOS shows it (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §2).
        var vettedStill: StillImage?
        if vettedKind == .still {
            let result = await Task.detached(priority: .userInitiated) { StillImageReader.read(url: url) }.value
            if loadStopped(since: entryStops, url, at: "the still image") { return }
            switch result {
            case .refused(let notice, let reason):
                NSLog("[PLAYBACK] refusing %@ — %@. Not loading — the deck keeps what it had.", url.lastPathComponent, reason)
                rejectLoad(notice: notice)
                return
            case .image(let still):
                vettedStill = still
            }
        }

        // Is this the libav path? Asked here because the answer decides whether phase 1 has
        // anything left to do — AVFoundation cannot open an MXF, so there is nothing to ask it.
        let isMXF = url.pathExtension.lowercased() == "mxf"

        // ── AVFOUNDATION OPENED THE CONTAINER BUT EXPOSES NO VIDEO TRACK ──────────────────────
        // Not "the codec is unsupported" — the track is absent from the asset entirely, so there
        // is nothing for AVFoundation to decode. MEASURED cause on the file that prompted this
        // (docs/BUGS.md, *A video `stsd` longer than its entries hides the video track*): a
        // QuickTime whose video `stsd` declares 8 bytes more than its one sample entry. AVFoundation
        // rejects the table and drops the whole track. It is the size MISMATCH that is refused, not
        // a zero-sized box: 1 to 16 bytes of slack, zeros or 0xFF, all hide the track, and removing
        // exactly the slack brings it back. libav reads past it, which is why a stream-copy remux
        // repairs the file and why QuickTime Player and Quick Look (both AVFoundation) cannot open it.
        //
        // So this branch now asks the box scanner what is wrong — HERE and nowhere else, after
        // AVFoundation has already said there is no video track, so a file AVFoundation can play
        // never reaches it. Any slack: the file is read through libav, ProRes decoded by
        // VideoToolbox, nothing written to disk (`ContainerSlackRoute`). Anything else is refused
        // with a banner that says what the scan found. Not a `.mov` / `.mp4` (an R3D, every other
        // container AVFoundation declines): the original refusal, unchanged.
        //
        // All of it is asked BEFORE anything is torn down, which is what makes a refusal cost the
        // user nothing.
        //
        // ── AND THEN, AN AUDIO-ONLY FILE ──────────────────────────────────────────────────────
        // The vet comes first, so a video track hidden by `stsd` slack still wins. A file is audio-only when it has an
        // audio track and either the box scan found no video track declared, or its type is not a movie at all (a WAV,
        // an AIFF, an MP3, an M4A). A movie type the scan cannot see into (an .avi, a .mts) keeps its refusal: its video
        // may simply be unreadable here, and a card saying "audio-only" would be false (docs/STILLS_AND_AUDIO_ONLY_PLAN.md
        // §5.1). MXF never reaches this branch, so audio-only MXF behaves as it did, and that behaviour is UNKNOWN.
        //
        // ⚠️ THE ASSET IS OPENED ONCE AND CARRIED INTO PHASE 2. Re-creating it after the commit
        // would ask the file system the same question twice and — worse — leave the possibility of
        // the two answers differing. A routed file carries it too, for its metadata only.
        var vettedAsset: AVURLAsset?
        var vettedTrack: AVAssetTrack?
        var containerRoute = false
        var containerRouteEntry: FourCharCode = 0
        if !isMXF, vettedKind != .still {
            let asset = AVURLAsset(url: url)
            let videoTrack = try? await asset.loadTracks(withMediaType: .video).first
            if loadStopped(since: entryStops, url, at: "the video track") { return }
            if let vTrack = videoTrack {
                vettedAsset = asset
                vettedTrack = vTrack
            } else {
                // Off the main actor: the scan reads the movie box and libav opens the file.
                let verdict = await Task.detached(priority: .userInitiated, operation: { ContainerSlackRoute.vet(url: url) }).value
                if loadStopped(since: entryStops, url, at: "the container vet") { return }
                switch verdict {
                case .route(_, _, let sampleEntry):
                    vettedAsset = asset
                    containerRoute = true
                    containerRouteEntry = sampleEntry
                case .refuse(let notice):
                    NSLog("[PLAYBACK] no video track — refusing %@. Not loading — the deck keeps what it had.",
                          url.lastPathComponent)
                    rejectLoad(notice: notice)
                    return
                case .noVideoDeclared(let notice):
                    let hasAudio = await Self.hasAudioTrack(asset)
                    if loadStopped(since: entryStops, url, at: "the audio track") { return }
                    guard hasAudio else {
                        NSLog("[PLAYBACK] no video or audio track — refusing %@. Not loading — the deck keeps what it had.",
                              url.lastPathComponent)
                        rejectLoad(notice: notice)
                        return
                    }
                    vettedAsset = asset
                    vettedKind = .audioOnly
                case .notApplicable:
                    let isMovie = UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
                    let hasAudio = await Self.hasAudioTrack(asset)
                    if loadStopped(since: entryStops, url, at: "the audio track") { return }
                    guard !isMovie, hasAudio else {
                        NSLog("[PLAYBACK] no video track — AVFoundation exposes no readable video track for "
                            + "%@. Not loading — the deck keeps what it had.", url.lastPathComponent)
                        rejectLoad(notice: isMovie ? "This file couldn’t be opened — its video track is unreadable."
                                                   : "This file couldn’t be opened — it has no readable audio track.")
                        return
                    }
                    vettedAsset = asset
                    vettedKind = .audioOnly
                }
            }
        }

        // ══════════ PHASE 2 — COMMIT. THE PREVIOUS SOURCE ENDS HERE. ══════════

        stillPicture = vettedStill?.picture
        stillInfo = vettedStill?.info
        onStillScopeFrame?(vettedStill?.scopeFrame)
        mediaKind = vettedKind
        // THE OLD FILE'S TRANSPORT ENDS WITH IT. Every route below stops the clock, and only `play()` starts it again, so
        // a file replaced while playing with autoplay off kept `isPlaying` and `shuttleRate`: Pause on the button, a
        // stopped clock, and a Play that did nothing, because there was no Play to press.
        setShuttleRate(0)
        currentURL = url
        onSourceCommitted?(url)
        // A new file gets a clean slate for the degraded-playback notice: the previous file's
        // "video only" banner must not persist onto one whose audio reads fine. NOT done in phase
        // 1: a refused load must leave the current file's notice alone, since that file is still
        // the one on screen.
        playbackNotice = nil
        playbackError = nil
        resetReadFailures()
        libavOpenFailed = false
        mxfEssence = nil
        mxfCannotDecode = false
        pictureCaveat = nil
        audioCaveat = nil
        audioFallbackAnnounced = false
        containerSlackRoute = containerRoute
        containerRouteMetadataAsset = nil

        // Retire any inspection Tasks still in flight from a previous load before starting this one.
        loadGeneration &+= 1
        let generation = loadGeneration
        // …and any frame step the PREVIOUS file had outstanding, for the reason given in `stop()`.
        // The bump above is what makes a drain loop already running notice and retire itself.
        pendingStepTarget = nil
        stepFrameIndex = nil
        sampleGrid = nil                                 // the previous file's frames; rebuilt below if AVFoundation

        // New file: retire any prior libav sources (bound to the old file). The
        // per-file libav video+audio sources are created lazily in beginLibavReading.
        libavSource?.stop(); libavSource = nil
        libavAudioSource?.stop(); libavAudioSource = nil
        libavAudioInfo = nil                             // with its source — see `stop()`
        // The scrub producer is retired HERE and rebuilt below once `useLibav` is known — the
        // second half of the same lifecycle, and the bump this performs is what makes an in-flight
        // frame from the outgoing file fail its delivery check instead of landing on the new one.
        installScrubProducer(for: nil, useLibav: false)

        if let still = vettedStill {
            loadStill(still)
            return
        }

        // An audio-only file has no picture, so no HDR10 metadata to read and no colour edge to publish it on.
        if vettedKind == .audioOnly, let asset = vettedAsset {
            await loadAudioOnly(asset: asset, url: url, autoplay: autoplay, generation: generation)
            return
        }

        // Colour S7 follow-up 2: the file's HDR10 static metadata, BEFORE any route below publishes the colour edge,
        // so the renderer's first colour state for this file carries it and SDI frame #0 goes out with the file's
        // values. Off the main actor (the reader opens the file with libav); stream-level only, no decode.
        let hdr10 = await Task.detached(priority: .userInitiated) { HDR10MetadataReader.read(url: url) }.value
        if loadAbandoned(generation, url, at: "the HDR10 metadata") { return }
        loadedHDR10 = hdr10.hasAny ? hdr10 : nil

        // MXF: AVFoundation can't demux it — route straight to libav (container-based
        // detection; not a VT-failed fallback). Its metadata comes from libav.
        if isMXF {
            self.asset = nil
            self.videoTrack = nil
            await loadMXF(url: url, autoplay: autoplay)
            return
        }

        // The container route: AVFoundation has the file but not its video track (phase 1).
        if containerSlackRoute, let metadataAsset = vettedAsset {
            self.asset = nil
            self.videoTrack = nil
            await loadContainerSlackRoute(url: url, metadataAsset: metadataAsset,
                                          sampleEntry: containerRouteEntry, autoplay: autoplay)
            return
        }

        guard let asset = vettedAsset, let vTrack = vettedTrack else { return }   // unreachable
        self.asset = asset

        // Same inspection as AVPlayerEngine, via the shared inspector. Both publish only if this
        // load is still the current one (see `loadGeneration`).
        setFileTimecode(MediaInspector.timecode(for: url))
        Task { [weak self] in
            let meta = await MediaInspector.metadata(for: asset, url: url)
            await MainActor.run {
                guard let self, self.loadGeneration == generation else { return }
                self.metadata = meta
            }
        }
        Task { [weak self] in
            let size = await MediaInspector.displaySize(for: asset)
            await MainActor.run {
                guard let self, self.loadGeneration == generation else { return }
                self.displaySize = size
            }
        }

        let loadedDuration = try? await asset.load(.duration)
        if loadAbandoned(generation, url, at: "the duration") { return }
        if let dur = loadedDuration {
            let seconds = CMTimeGetSeconds(dur)
            if seconds.isFinite { self.duration = seconds }
        }

        self.videoTrack = vTrack
        // The track was found in phase 1, so by here the media is genuinely playable.
        self.hasMedia = true
        // ALL of them, not `.first` — see `audioTracks`. Selection resets to track 1 for a new file.
        let loadedAudioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if loadAbandoned(generation, url, at: "the audio tracks") { return }
        self.audioTracks = loadedAudioTracks
        self.selectedAudioTrackIndex = 0

        // Range (8-bit): capture the SOURCE's signaled range (same format-
        // description determination the inspector uses) and reset the user
        // override to Auto for the new file (transient per-file). The override never
        // changes the decode; it drives the shader's expansion via effectiveIsFullRange.
        rangeOverride = .auto
        useLibav = false
        libavFileFormatDescription = nil
        let videoFormats = try? await vTrack.load(.formatDescriptions)
        if loadAbandoned(generation, url, at: "the video format") { return }
        // THE ORIENTATION, read here so it is published with the rest of the geometry, before `beginReading`.
        let loadedTransform = try? await vTrack.load(.preferredTransform)
        if loadAbandoned(generation, url, at: "the track matrix") { return }
        let orientation = MediaInspector.orientation(for: loadedTransform ?? .identity, source: url.lastPathComponent)
        if let formats = videoFormats, let fmt = formats.first {
            sourceRange = MediaInspector.sourceColorRange(for: fmt)
            // ── THE DISPLAY'S COLOUR STATE, ESTABLISHED HERE AND NOT FROM `metadata` ─────────
            //
            // THIS POINT, AND NOT ONE LINE LATER, IS THE WHOLE FIX. It is the same format
            // description the range determination above already has in hand, so the codes cost
            // nothing to read; it is on the main actor, in the same turn; and it is BEFORE
            // `beginReading` at the bottom of this function, which is the ONLY thing that
            // creates a reader and therefore the only thing that can enqueue a frame. Nothing
            // between here and there produces a picture, so no frame can reach the renderer
            // before the layer has been told what it is looking at.
            //
            // The `metadata` observer still calls the same renderer method later with the same
            // three codes; that call is now a no-op re-assert (the renderer compares before
            // acting). It stays because it is also where the DeckLink output and the scope
            // headers are re-derived, which genuinely do belong to the full inspection.
            let codes = MediaInspector.colorCodes(for: fmt)
            onSourceColorTags?(codes.primaries, codes.transfer, codes.matrix, loadedHDR10)
            // ── THE CONTAINER AGAINST THE FILE'S OWN BITSTREAM (colour S3) ──────────────────────
            // Where the SPS reader can see into the file (H.264 / HEVC), compare and say so. Logged
            // and shown, never acted on: the codes above stay what drives the picture.
            let bitstream = BitstreamColorCheck.check(
                codecType: CMFormatDescriptionGetMediaSubType(fmt), atoms: FileChromaProbe.atoms(of: fmt),
                container: codes)
            if let bitstream { print(bitstream.logLine) }
            onSourceColorNote?(bitstream?.readout)
            // ── THE ACTIVE PICTURE, ESTABLISHED AT THE SAME POINT AND ON THE SAME ARGUMENT ────
            //
            // Every clause of the paragraph above applies unchanged: same format description,
            // same main-actor turn, and above all BEFORE `beginReading`, which is the only thing
            // that can enqueue a frame. That placement is what closes the ordering hazard the
            // parking pattern would otherwise carry — a frame arriving before its aperture would
            // render uncropped and then force a reallocation of the offscreen ring. It cannot,
            // because no frame of this source exists yet.
            let encoded = CMVideoFormatDescriptionGetDimensions(fmt)
            onSourceGeometry?(Int(encoded.width), Int(encoded.height),
                              MediaInspector.cleanAperture(for: fmt),
                              MediaInspector.pixelAspect(for: fmt), orientation)
            // Interlaced I3: the field structure, at the same point, read as the Inspector reads it (I1).
            onSourceScan?(FileScanProbe.resolve(url: url, formatDescription: fmt, mxf: false))
            // DNxHR can't decode through VideoToolbox; route it to libav. Its real
            // range (DNxHR/MXF ACLR) comes from libav's color_range, applied in
            // beginLibavReading — overriding the often-untagged AVFoundation read.
            useLibav = MediaInspector.requiresLibavDecode(fmt)
            libavFileFormatDescription = useLibav ? fmt : nil
            // The frame grid, for this path only (see `frameGrid`). Read here, before `beginReading`, so the first
            // step has it.
            let grid = useLibav ? nil : await Self.makeFrameGrid(for: vTrack, url: url)
            if loadAbandoned(generation, url, at: "the frame grid") { return }
            sampleGrid = grid
            // ── THE FILE'S CHROMA, AT THE SAME POINT AND ON THE SAME ARGUMENT (Stage 3b S2) ──────
            // Before `installScrubProducer` below and before `beginReading`: both read
            // `videoPixelFormat`, so this one answer is what both decoders are built with. libav
            // files are read from libav's `pix_fmt`, which the format description does not carry.
            adoptFileChroma(useLibav ? FileChromaProbe.resolveLibav(url: url)
                                     : FileChromaProbe.resolve(formatDescription: fmt))
        } else {
            sourceRange = .untagged
            // NO FORMAT DESCRIPTION IS ALSO AN ANSWER, and it must be published rather than
            // skipped: leaving the previous file's codes standing is the stale-colour bug in its
            // purest form. nils resolve to the renderer's 709 default.
            onSourceColorTags?(nil, nil, nil, nil)
            onSourceColorNote?(nil)
            // NO FORMAT DESCRIPTION MEANS NEITHER ATOM IS DECLARED, which is an answer and must
            // be published for the same reason the nil codes are.
            onSourceGeometry?(0, 0, .undeclared, .undeclared, .identity)
            onSourceScan?(.notRead)
            adoptFileChroma(FileChromaResolver.resolve(.unknown, basis: "no format description",
                                                       force420: false, forceReason: ""))
        }
        updateEffectiveRange()

        // The scrub producer, at the same point in the same commit and for the same reason: the
        // decoder has to be warm before the first grab, not built by it. No-op unless the Stage 1
        // flag is on; skipped for libav files, which have no AVFoundation route.
        installScrubProducer(for: url, useLibav: useLibav)

        installTimeObserverIfNeeded()

        print("FrameEngine: loaded — duration \(self.duration)s, audio tracks: \(self.audioTracks.count) (monitoring \(self.audioTracks.isEmpty ? "none" : "#\(self.selectedAudioTrackIndex + 1)"))")
        if loadAbandoned(generation, url, at: "the first read") { return }
        await beginReading(from: 0, resumePlaying: autoplay)
    }

    /// The shape an audio-only file publishes for the window sizer: the card's, and not a raster. Nothing reports it as a
    /// picture size, because the raster sizes and their readout are gated off (`MediaKind.feedsRenderer`).
    public static let audioOnlyCardSize = CGSize(width: 1280, height: 720)

    private static func hasAudioTrack(_ asset: AVURLAsset) async -> Bool {
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        return !tracks.isEmpty
    }

    /// Phase 2 of an audio-only file (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §5.1). Everything the video commit establishes
    /// for a picture is stated here as "none", so the previous file's colour, geometry and frame cannot outlive it.
    private func loadAudioOnly(asset: AVURLAsset, url: URL, autoplay: Bool, generation: Int) async {
        retirePreviousPicture()
        self.asset = asset
        displaySize = Self.audioOnlyCardSize

        setFileTimecode(MediaInspector.timecode(for: url))
        Task { [weak self] in
            let meta = await MediaInspector.metadata(for: asset, url: url)
            await MainActor.run {
                guard let self, self.loadGeneration == generation else { return }
                self.metadata = meta
            }
        }

        let loadedDuration = try? await asset.load(.duration)
        if loadAbandoned(generation, url, at: "the duration") { return }
        let seconds = loadedDuration.map(CMTimeGetSeconds) ?? 0
        self.duration = seconds.isFinite ? seconds : 0

        self.hasMedia = true
        let loadedAudioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if loadAbandoned(generation, url, at: "the audio tracks") { return }
        self.audioTracks = loadedAudioTracks
        self.selectedAudioTrackIndex = 0

        installTimeObserverIfNeeded()
        print("FrameEngine: loaded audio-only — duration \(self.duration)s, audio tracks: \(self.audioTracks.count)")
        await beginReading(from: 0, resumePlaying: autoplay)
    }

    /// A file that committed but could not be opened (the libav open failed, for any reason) looks like a first open of
    /// it in a fresh window: a black picture, no duration or playhead, and none of the previous file's colour tags,
    /// geometry, scan, range, audio state or Inspector rows (`metadata` nil, so the Inspector shows nothing, and the window
    /// blanks the scopes on that edge). What the commit already stated about THIS file stays: its name, chroma, timecode.
    ///
    /// The picture goes black through `onClearPicture`, i.e. `MetalVideoRenderer.clearToBlack()`, the call a live
    /// disconnect makes. Nothing on the render, present or pull path changes. `clearToBlack` alone does not touch the
    /// output's staging ring, which is why an emptied window's running output holds its last frame.
    ///
    /// A RUNNING SDI/HDMI OUTPUT GOES TO BLACK here, unlike an emptied window's: `onDropOutputFrames` drops the renderer's staged
    /// frames (`dropDeckLinkFrames`), and with the offscreen invalidated nothing converts a new one, so the card's fill
    /// finds no frame and sends black. A convert already in flight when the drop lands would still publish one slot of the
    /// previous file, which the card would then hold; so the drop runs again 100 ms later, while this failed load is
    /// still the current one. Nothing else on the output path changes.
    private func showFailedOpen() {
        onClearPicture?()
        onDropOutputFrames?()
        let generation = loadGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self, self.loadGeneration == generation, self.libavOpenFailed, self.libavSource == nil else { return }
            self.onDropOutputFrames?()
        }
        metadata = nil
        duration = 0
        currentTime = 0
        parkTransport(at: .zero)        // the playhead reads the synchronizer, not only `currentTime`
        sampleGrid = nil
        displaySize = nil
        onSourceColorTags?(nil, nil, nil, nil)
        onSourceColorNote?(nil)
        onSourceGeometry?(0, 0, .undeclared, .undeclared, .identity)
        onSourceScan?(.notRead)
        sourceRange = .untagged
        updateEffectiveRange()
        audioPresence = .unknown
    }

    /// Whether this Mac lacks a decoder for `format`, for an H.264 MXF. Off the main actor: the first check in a run decodes a picture.
    private func macCannotDecode(_ format: SPSFormat) async -> Bool {
        if H264MXFRefusal.current.open { return true }
        let answer = await Task.detached(priority: .userInitiated) { DecodeCapability.remembered(format) }.value
        NSLog("[PLAYBACK] decode capability for %@: %@", ReadFailure.formatName(format), "\(answer)")
        return answer == .cannotDecode
    }

    /// Everything a file with nothing for the renderer has to end and state as "none", so the previous file's colour,
    /// geometry and frame cannot outlive it.
    private func retirePreviousPicture() {
        // THE PREVIOUS VIDEO SOURCE ENDS HERE, because no `beginReading` video branch will retire it. Bumped first, so its
        // pump sees it is no longer current and cannot land a frame after the wipe. The libav sources went at the commit.
        _ = sessionToken.next()
        setTransportRate(0)
        currentSource?.stop()
        currentSource = nil
        videoSinkGate.roomAvailable()   // a pump parked on a full queue goes now, as in `stop()`
        let oldReader = reader
        reader = nil
        videoPumpQueue.async {
            self.audioPumpQueue.async { oldReader?.cancelReading() }
        }
        videoRenderer?.flush()
        onClearPicture?()

        self.videoTrack = nil
        useLibav = false
        libavFileFormatDescription = nil
        loadedHDR10 = nil
        onSourceColorTags?(nil, nil, nil, nil)
        onSourceColorNote?(nil)
        onSourceGeometry?(0, 0, .undeclared, .undeclared, .identity)
        onSourceScan?(.notRead)
        fileChroma = .undetermined
        onSourceChroma?(.notStated, nil)
        rangeOverride = .auto
        sourceRange = .untagged
        updateEffectiveRange()
    }

    /// Phase 2 of a still (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §3.1). The commit has stored the picture; this ends what
    /// the previous file was doing. Nothing here reaches the renderer but "none", and `metadata` stays nil, so nothing
    /// describes the still to the output: the output's picture is `DeckRegistry.updateHeldPicture`'s.
    private func loadStill(_ still: StillImage) {
        retirePreviousPicture()
        teardownAudioReading()
        asset = nil
        metadata = nil
        setFileTimecode(nil)
        duration = 0
        currentTime = 0
        isPlaying = false
        audioTracks = []
        selectedAudioTrackIndex = 0
        audioPresence = .absent
        parkTransport(at: .zero)
        displaySize = CGSize(width: still.picture.width, height: still.picture.height)
        hasMedia = true
        print("[STILL] \(still.info.fileName): \(still.info.format) \(still.info.dimensions) · \(still.info.hdr.typeRow)"
              + (still.info.headroomRow.map { " · \($0)" } ?? ""))
    }

    /// The file changed on disk. A rewrite that no longer opens leaves what is on screen, as a refusal does.
    private func reinspectStill(url: URL) async {
        let result = await Task.detached(priority: .userInitiated) { StillImageReader.read(url: url) }.value
        guard currentURL == url, mediaKind == .still else { return }
        switch result {
        case .image(let still):
            stillPicture = still.picture
            stillInfo = still.info
            onStillScopeFrame?(still.scopeFrame)
            displaySize = CGSize(width: still.picture.width, height: still.picture.height)
        case .refused(let notice, let reason):
            NSLog("[PLAYBACK] re-reading %@ failed — %@", url.lastPathComponent, reason)
            playbackNotice = notice
        }
    }

    /// The audio-only half of `beginReading`: the same audio steps, with no video reader, pump or frame grid. Seek, loop
    /// and step all come through `beginReading`, so they follow.
    private func beginAudioOnlyReading(from time: Double, resumePlaying: Bool, exactStart: CMTime?) async {
        let token = sessionToken.next()
        setTransportRate(0)
        teardownAudioReading()
        let start = exactStart ?? CMTime(seconds: time, preferredTimescale: 600)
        parkTransport(at: start)
        // The clock observer publishes `currentTime` while it moves; a paused seek has to say so itself.
        currentTime = CMTimeGetSeconds(start)
        await beginAudioReading(from: start)
        guard sessionToken.isCurrent(token) else { return }
        if resumePlaying { play() }
    }

    /// True — and logged — when the load that started at `generation` has been overtaken while it was suspended:
    /// `stop()` bumps the generation, and so does a newer load's commit. The caller returns at once, before writing
    /// anything, so a stopped engine is left exactly as `stop()` left it.
    private func loadAbandoned(_ generation: Int, _ url: URL, at step: String) -> Bool {
        guard loadGeneration != generation else { return false }
        NSLog("[PLAYBACK] load of %@ abandoned at %@ — the engine was stopped, or a newer load took over",
              url.lastPathComponent, step)
        return true
    }

    /// Phase 1's question, which is narrower: was the engine STOPPED since the load began? Not "did the generation
    /// move" — an older load committing while a newer one is still being vetted must not make the newer one give up.
    private func loadStopped(since stops: Int, _ url: URL, at step: String) -> Bool {
        guard stopCount != stops else { return false }
        NSLog("[PLAYBACK] load of %@ abandoned at %@ — the engine was stopped", url.lastPathComponent, step)
        return true
    }

    // MARK: - File chroma (Stage 3b S2)

    /// Take the resolver's answer for this file: hold it (both decoders read it), log it, tell the
    /// renderer, and, when it carries less than the file has, say so in the banner. NEVER SILENT
    /// (CLAUDE.md): the only reduction the resolver makes on its own is the DEBUG force switch, and
    /// that is named.
    private func adoptFileChroma(_ resolved: ResolvedChroma) {
        fileChroma = resolved
        deliveredFormatChecked = false
        print(resolved.logLine)
        onSourceChroma?(resolved.source, resolved.reason)
        if let reason = resolved.reason { raiseChromaNotice(source: resolved.source, reason: reason) }
    }

    /// The decoder did not deliver the format it was asked for (`delivered` nil: it would not start
    /// at it). THE FALLBACK: from here on this file is carried at 4:2:0 by BOTH decoders, so scrub
    /// and playback stay equal, and the readout and the banner say why. An 8-bit 4:2:0 file asked for
    /// `420v` falls back to `x420` the same way: still 4:2:0, but with VideoToolbox's vertical chroma filter.
    /// A full-range stream falls back to `xf20`, never `x420`: the range is part of the answer (`ResolvedChroma.fallback`).
    private func chromaFallback(delivered: OSType?, requested: OSType) {
        guard let fallback = fileChroma.fallback(requested: requested, delivered: delivered) else { return }
        print("[CHROMA-FILE] ⚠️ FALLBACK: \(fallback.reason ?? "")")
        adoptFileChroma(fallback)
        deliveredFormatChecked = true
        installScrubProducer(for: currentURL, useLibav: useLibav)
    }

    private func raiseChromaNotice(source: SourceChroma, reason: String) {
        let label: String
        if case .declared(let c) = source { label = c.label } else { label = "higher-resolution" }
        if source == .declared(.c420) {
            // The 8-bit fallback (`chromaFallback`): the chroma resolution is kept, its vertical detail is not.
            playbackNotice = "This file’s 8-bit color could not be decoded exactly (\(reason)). "
                + "The picture, scopes, SDI output and frame export carry slightly softer vertical color detail."
            return
        }
        playbackNotice = "This file’s color is \(label), but Manifold is showing it at 4:2:0 (\(reason)). "
            + "The picture, scopes, SDI output and frame export carry 4:2:0 color resolution."
    }

    /// The periodic clock observer that publishes `currentTime` and stops at the end.
    /// Shared by the AVFoundation and libav/MXF load paths (added once).
    private func installTimeObserverIfNeeded() {
        guard timeObserver == nil else { return }
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = synchronizer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let t = CMTimeGetSeconds(time)
            guard t.isFinite else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.duration > 0 && t >= self.duration {
                    self.currentTime = self.duration
                    // LOOP fires only from NORMAL FORWARD PLAY, i.e. shuttleRate == 1 — the rate
                    // play() establishes. NOT 0: setShuttleRate treats 0 as PAUSED (isPlaying = false),
                    // so a `shuttleRate == 0` test here could never be true while playing. Hitting the
                    // end while JKL-shuttling (2/4/8x) keeps the existing stop-and-hold, so a fast
                    // shuttle never silently wraps. Loop-at-head (reverse) is out of scope: reverse has
                    // its own head-stop in reverseStep and never reaches this observer.
                    //
                    // The wrap is a full beginReading re-seek, and this observer only ticks at ~0.1s,
                    // so the wrap point is quantized and a small hitch is expected — accepted for v1.
                    // beginReading also flushes the renderers, so DeckLink output may show its neutral
                    // fallback for a beat at the wrap.
                    if self.isPlaying && self.isLooping && self.shuttleRate == 1 {
                        // resumePlaying: true re-establishes 1x play; beginReading resets currentTime.
                        Task { await self.beginReading(from: 0, resumePlaying: true) }
                    } else if self.isPlaying {
                        self.setTransportRate(0)
                        self.isPlaying = false
                        self.shuttleRate = 0
                        self.applyAudioMute()
                    }
                } else if !self.isPlaying, self.stepFrameIndex != nil {
                    // Paused on a step: the step owns `currentTime` (its frame's exact time). A clock value from
                    // before the latest rebuild must not overwrite it (see `stepFrameIndex`).
                    return
                } else {
                    self.currentTime = t
                }
            }
        }
    }

    /// The MXF load path. AVFoundation has no MXF demuxer, so it can't open the file
    /// at all — MXF routes DIRECTLY to libav (not an AVFoundation-attempt-then-fall-
    /// back). All the facts AVFoundation normally supplies (duration, size, fps,
    /// color) are read from libav in `beginLibavReading` (gated on `videoTrack == nil`).
    /// A `.mov` whose video track AVFoundation cannot see (`ContainerSlackRoute`): the MXF shape — libav
    /// demuxes and supplies the video facts — with ProRes decoded by VideoToolbox, and AVFoundation still
    /// reading what it can (creation date, creator, software, captions) for the inspector. (Chapters come from
    /// the libav chapter reader on every route: docs/CHAPTER_MARKERS_PLAN.md §2.5, `MarkerModel`.)
    private func loadContainerSlackRoute(url: URL, metadataAsset: AVURLAsset, sampleEntry: FourCharCode,
                                         autoplay: Bool) async {
        self.hasMedia = true
        setFileTimecode(MediaInspector.timecode(for: url))   // the tmcd atom walk is unaffected by the stsd
        self.audioTracks = []                              // libav picks the stream, as for MXF
        self.selectedAudioTrackIndex = 0
        self.rangeOverride = .auto
        self.useLibav = true
        libavFileFormatDescription = nil                  // AVFoundation has none for this track
        containerRouteMetadataAsset = metadataAsset
        containerRouteSampleEntry = sampleEntry
        adoptFileChroma(FileChromaProbe.resolveLibav(url: url))
        installScrubProducer(for: url, useLibav: true)
        installTimeObserverIfNeeded()
        // Non-blocking, auto-dismissed. Raised after the commit's clean slate above, so it is this file's.
        playbackNotice = ContainerSlackRoute.notice
        await beginReading(from: 0, resumePlaying: autoplay)
    }

    /// What AVFoundation can still read from a routed file, laid over libav's video facts. libav's
    /// metadata (`applyLibavMetadata`) supplies everything about the picture; these are the rows the
    /// asset supplies for any `.mov` and libav does not. Published only if the load is still current.
    private func mergeContainerRouteMetadata(url: URL) {
        guard let asset = containerRouteMetadataAsset else { return }
        let generation = loadGeneration
        Task { [weak self] in
            let av = await MediaInspector.metadata(for: asset, url: url)
            await MainActor.run {
                guard let self, self.loadGeneration == generation, var meta = self.metadata else { return }
                // The codec by its sample entry, as the inspector names it for any `.mov` ("ProRes 4444",
                // not libav's "prores").
                if self.containerRouteSampleEntry != 0 {
                    meta.codecName = MediaInspector.codecName(fourCC: self.containerRouteSampleEntry)
                }
                meta.creationDate = av.creationDate
                meta.creator = av.creator
                meta.software = av.software
                if meta.textTracks.isEmpty { meta.textTracks = av.textTracks }
                if meta.startTimecode == nil { meta.startTimecode = av.startTimecode }
                self.metadata = meta
            }
        }
    }

    private func loadMXF(url: URL, autoplay: Bool) async {
        self.hasMedia = true
        setFileTimecode(MediaInspector.timecode(for: url))   // nil for MXF until libav's container timecode, below
        self.videoTrack = nil                              // AVFoundation blind → libav supplies metadata
        self.audioTracks = []                              // libav picks the stream; no selection to offer
        self.selectedAudioTrackIndex = 0
        self.rangeOverride = .auto
        self.useLibav = true
        libavFileFormatDescription = nil                  // MXF: no description of its own
        // The chroma first (Stage 3b S2): the scrub producer below and the playback source are both
        // built with it. AVFoundation is blind to MXF, so it is libav's `pix_fmt`.
        var essence: MXFVideoEssence?
        let chroma = FileChromaProbe.resolveLibav(url: url) { essence = MXFEssenceProbe.read($0, videoIndex: $1, url: url) }
        mxfEssence = essence
        if let h264 = mxfH264 {
            let generation = loadGeneration
            let missing = await macCannotDecode(h264.format)
            if loadAbandoned(generation, url, at: "the H.264 decoder check") { return }
            mxfCannotDecode = missing
            // FFmpeg has no pix_fmt for it. The range half of the format follows the stream's flag, which VideoToolbox converts by.
            let policy = FileChromaPolicy.current
            adoptFileChroma(FileChromaResolver.resolve(.declared(.c422), basis: "H.264 SPS chroma_format_idc 2",
                                                       force420: policy.force420, forceReason: policy.reason,
                                                       fullRange: h264.decoderFullRange))
        } else {
            adoptFileChroma(chroma)
        }
        // Both commit paths call this, so neither can forget it. MXF resolves to the LIBAV
        // producer inside — AVFoundation is blind to MXF for scrub exactly as it is for playback.
        installScrubProducer(for: url, useLibav: true)
        installTimeObserverIfNeeded()
        await beginReading(from: 0, resumePlaying: autoplay)
    }

    /// Populate the UI-facing metadata/duration/size from libav's stream facts, for
    /// the MXF path where AVFoundation supplies nothing. Color codes drive the layer
    /// colorspace (via the metadata observer → setSourceColorSpace) exactly as the
    /// AVFoundation-read codes do; the shader's YCbCr matrix still comes from the
    /// pixel-buffer attachment the source sets. Called on the main actor.
    private func applyLibavMetadata(_ info: LibavFrameSource.StreamInfo, url: URL) {
        if info.durationSeconds.isFinite, info.durationSeconds > 0 { self.duration = info.durationSeconds }
        // ⚠️ ENCODED DIMENSIONS AS THE DISPLAY SIZE, WHICH IS NOT WHAT THE AVFOUNDATION PATH NOW
        // DOES. That path applies the clean aperture and the pixel aspect ratio
        // (`MediaInspector.displaySize`); this one applies neither, because `StreamInfo` carries
        // neither. libav has both to give — `AVStream.sample_aspect_ratio` and the codec's
        // cropping — so the gap is in what we ask for, not in what is available. An anamorphic MXF
        // therefore still draws squeezed. Stated here and on `displaySize` so the divergence is a
        // recorded decision rather than a latent one; `SRTFrameRouter` carries the same note for
        // the SRT path.
        // Turned by the stream's display matrix, as the AVFoundation path's is by the track's.
        let orientation = PictureOrientation.read(displayMatrix: info.displayMatrix ?? []).applied
        let shown = orientation.displayedSize(width: info.width, height: info.height)
        if info.width > 0, info.height > 0 { self.displaySize = CGSize(width: shown.width, height: shown.height) }

        var meta = VideoMetadata()
        meta.orientation = orientation
        meta.fileName = url.lastPathComponent
        meta.container = url.pathExtension.uppercased()
        meta.codecName = info.codecName
        meta.width = info.width
        meta.height = info.height
        meta.frameRate = info.frameRate
        // MXF: the picture descriptor is the container. A routed `.mov` has no format description to read
        // `fiel` from, so its container reading is empty and the bitstream decides (I1).
        meta.scan = FileScanProbe.resolve(url: url, formatDescription: nil,
                                          mxf: url.pathExtension.lowercased() == "mxf")
        meta.applyInterlacedRate()
        meta.colorPrimariesCode = info.primariesCode
        meta.transferFunctionCode = info.transferCode
        meta.colorMatrixCode = info.matrixCode
        // Resolve the human-readable names the SAME way the .mov path does (the
        // inspector renders `labeled(name, code)`; without the name it shows "— (1)").
        meta.colorPrimaries = MediaInspector.primariesName(forCode: info.primariesCode)
        meta.transferFunction = MediaInspector.transferName(forCode: info.transferCode)
        meta.colorMatrix = MediaInspector.matrixName(forCode: info.matrixCode)
        // Sony's own names, where no code exists (H.264 in MXF).
        if info.primariesCode == nil, let name = info.cameraPrimaries { meta.colorPrimaries = name }
        if info.transferCode == nil, let name = info.cameraTransfer { meta.transferFunction = name }
        // ⚠️ Carry the DECLARED state through, all three of it. This used to be a ternary on a
        // Bool, so the libav path could print "Video (Legal)" for a file that had said nothing —
        // a positive claim the file never made. `.untagged` renders as "Untagged".
        meta.colorRange = info.declaredRange.displayName
        // …and when only libav's decoder supplied it, say it was assumed, as the chain readout does for an
        // assumed axis (`StreamInfo.rangeAssumed`; ProRes in a routed `.mov`). The file declared nothing.
        if info.rangeAssumed { meta.colorRange += " — assumed" }
        meta.startTimecode = info.startTimecode   // MXF Material Package TC (libav)
        // Same HDR10 reader the AVFoundation path uses, so the inspector's HDR10 section
        // reads identically whichever backend supplied the rest of the metadata.
        (meta.hdr10, meta.dolbyVision) = HDR10MetadataReader.readWithDolbyVision(url: url)

        // Feed the SAME transport time-display path the .mov tmcd path uses: build a
        // TimecodeReader.Result from libav's TC string + frame rate so the scrubber/
        // controls show REAL timecode (start TC + elapsed), not a 00:00:00 counter.
        // Nil string → no source TC (transport falls back to the elapsed counter).
        // Stage 4 (CHAPTER_MARKERS_PLAN §13): the one precedence, with libav's string as source 2 — a `tmcd` track (a
        // routed `.mov`) wins over it, and a file with neither falls to QuickTime user data and XMP. The rate is after
        // the I2 rate rule (unchanged for progressive).
        // This runs on every libav (re)read of the file; the atom walks run once per file and container string.
        let tcKey = "\(url.path)|\(info.startTimecode ?? "")|\(meta.frameRate)"
        if tcKey != libavTimecodeKey {
            libavTimecodeKey = tcKey
            setFileTimecode(MediaInspector.timecode(for: url, containerTimecode: info.startTimecode, fps: meta.frameRate),
                            fromLibav: true)
        }

        // Data rate: estimate from file size / duration (libav reports no per-stream
        // bit_rate for MXF DNxHR; video dominates so audio/overhead is negligible) —
        // same "estimated" spirit as the .mov path's estimatedDataRate.
        var fileSize: Int64 = 0
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
            meta.fileModifiedDate = attrs[.modificationDate] as? Date
            meta.fileCreatedDate = attrs[.creationDate] as? Date
            fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        }
        if fileSize > 0, info.durationSeconds > 0 {
            meta.videoDataRate = Double(fileSize) * 8 / info.durationSeconds
        }
        self.metadata = meta
    }

    /// ONE audio row per audio stream in the container, so an MXF's Audio section lists what the
    /// file actually holds. Closes the gap documented on `audioPresence`: `MediaInspector` reads an
    /// `AVURLAsset`, `loadMXF` never calls it, and `metadata.audioTracks` therefore stayed EMPTY for
    /// every MXF — including ones playing audio perfectly — so the inspector showed no audio rows.
    ///
    /// ── ⚠️ ROW N IS DECODED STREAM N, AND SEVERAL THINGS DEPEND ON IT ─────────────────────────
    ///
    /// These rows are now SELECTABLE — `audioTrackCount` is sourced from the same
    /// `libavAudioInfo.streams` array (`streams.count`) and `selectLibavAudioStream` binds a
    /// decoder to `streams[N].streamIndex` — so the enumeration below is not merely a description
    /// any more, it is the list the user picks from and the list the engine binds through.
    ///
    /// `ContentView` feeds the meters `audioTracks[selectedAudioTrackIndex].roles`, and
    /// `InspectorPanel` marks row `selectedAudioTrackIndex` as monitored. Rows are built here by
    /// `map` over `streams`, which preserves order and count, and the switch translates through
    /// that same array — so position N means the same stream to the rows, to the count and to the
    /// decoder. ⚠️ Anything that reorders or filters this `map` breaks all three at once.
    ///
    /// ── ⚠️ WHY THE GUARD, AND WHY IT IS THE SAME ONE `applyLibavMetadata` USES ────────────────
    ///
    /// A `.mov` carrying DNxHR reaches this branch too — libav decodes its video — but its
    /// `metadata` came from `MediaInspector`, which enumerated the asset and holds ALL of its audio
    /// tracks. Writing these rows over that complete list would be a downgrade wearing the shape of
    /// a fix. `videoTrack == nil` means "AVFoundation is blind to this container", which is exactly
    /// the condition under which this path is the only source of the fact.
    ///
    /// MAIN ACTOR, and NOT a second `metadata` assignment. `FrameEngine` is `@MainActor` and
    /// `beginLibavReading` is one of its methods, so this runs on the main actor. It is called from
    /// the same straight-line stretch that ran `applyLibavMetadata` about twenty lines earlier with
    /// no suspension between them, so it MUTATES the metadata that call published rather than
    /// replacing it — there is no window in which a second assignment could race or clobber the
    /// first, and SwiftUI coalesces the two `objectWillChange` emissions into one update.
    private func applyLibavAudioTrack(_ ainfo: LibavAudioSource.AudioInfo) {
        guard videoTrack == nil, !ainfo.streams.isEmpty else { return }
        // Optional-chained: `applyLibavMetadata` runs under the identical `videoTrack == nil`
        // condition and has already published a `metadata`, so this is a mutation of that value.
        // If it somehow has not, dropping the rows is better than publishing ones with no file facts.
        self.metadata?.audioTracks = ainfo.streams.map { Self.audioTrackRow(for: $0) }
    }

    /// Caption-service rows for the libav path, closing the SAME blindness `applyLibavAudioTrack`
    /// closes for audio. `MediaInspector` reads an `AVURLAsset`; `loadMXF` never calls it because
    /// AVFoundation cannot open MXF at all (-11828, failing at `assetProperty_Tracks`), so
    /// `metadata.textTracks` was EMPTY for every MXF — including ones that declare two caption
    /// services and carry data in both.
    ///
    /// ── ⚠️ WHY THIS SITS BESIDE `applyLibavMetadata` AND NOT IN `loadMXF` ─────────────────────
    ///
    /// `applyLibavMetadata` REPLACES `self.metadata` wholesale, and it runs on every
    /// `beginLibavReading` — which is every seek and every loop restart, not only the load. Rows
    /// written once at load time would be wiped by the first loop and never come back. So they are
    /// re-applied wherever the value they live in is rebuilt, which is exactly the rule
    /// `applyLibavAudioTrack` already follows for the audio rows.
    ///
    /// ⚠️ AND THAT RATE IS WHY THE SCAN HAD TO BE CHEAP, WHICH IT IS. It skips
    /// `avformat_find_stream_info` (the MXF demuxer already types every stream during
    /// `open_input`) and sets `AVDISCARD_ALL` on the video and audio, measuring **4.9–6.5 ms**
    /// end to end on the 5.2 GB fixture — against 120–143 ms for the probe alone had it been left
    /// in. That is what lets this be an inline, synchronous call rather than a Task with a
    /// `loadGeneration` guard and an ordering race against the metadata it has to mutate.
    ///
    /// ⚠️ AND IT IS CHEAP HERE SPECIFICALLY BECAUSE `LibavFrameSource.open()` RAN FIRST, a few
    /// lines above, on the same URL: the container header is already in the page cache. Cold,
    /// the same call measured ~150 ms. Moving this call earlier than the source open would
    /// change that and would need a Task. See `CaptionPresenceReader.services(inANCTrackOf:)`.
    ///
    /// The `videoTrack == nil` guard is the same one `applyLibavMetadata` uses, for the same
    /// reason: a `.mov` carrying DNxHR reaches this path too, and ITS captions already came from
    /// `MediaInspector`, which enumerated the asset properly and reads `clcp` sample data
    /// AVFoundation exposes and an ANC scan would not find. Overwriting that here would be a
    /// downgrade wearing the shape of a fix.
    ///
    /// PRESENCE ONLY. These rows describe what the file declares and whether it carries bytes.
    /// Nothing here decodes a caption, and nothing downstream may present them as selectable —
    /// `CaptionController` and the Aa menu remain an SRT-sidecar feature and are untouched.
    private func applyLibavTextTracks(url: URL) {
        guard videoTrack == nil else { return }
        let rows = CaptionPresenceReader.services(inANCTrackOf: url)
        guard !rows.isEmpty else { return }
        // Optional-chained for the reason `applyLibavAudioTrack` states: `applyLibavMetadata` ran
        // on the same straight-line stretch immediately above with no suspension between, so this
        // MUTATES the metadata that call published rather than replacing it.
        self.metadata?.textTracks = rows
        // The counts the inspector no longer prints — see CaptionDataPresence.statement.
        CaptionPresenceLog.emit(rows, source: url.lastPathComponent)
    }

    /// One inspector row from one libav audio stream.
    ///
    /// ── THE NAMING GOES THROUGH THE AVFOUNDATION PATH'S OWN FUNCTIONS, ON PURPOSE ─────────────
    ///
    /// `MediaInspector.audioLayout(from:channelCount:)` for the name + confidence, and
    /// `AudioChannelLayoutBridge.roles(from:)` for the per-channel roles — the same two readers the
    /// AVFoundation path uses, fed the description `open()` built for THIS stream. ⚠️ **NOT
    /// `stream.layoutName`**: that is `av_channel_layout_describe` output ("5.1(side)"), a different
    /// vocabulary from the one `AudioTrackInfo.layoutName` holds. Two namers for one fact is how an
    /// MXF and a MOV of the same mix come to disagree in the same panel.
    ///
    /// ⚠️ AND THE THREE-TIER SHAPE IS USED AS-IS. `audioLayout` returns `.declared` only for a real
    /// declaration; a stream that declares nothing lands on `.inferred`/`.undeclared` and the row
    /// shows a channel count, italic and dimmed, rather than a layout name invented from the count.
    /// Nothing here adds a name the file did not give.
    ///
    /// STATIC AND PURE, so it cannot pick up a fact about the MONITORED stream while describing a
    /// different one — the mistake this whole change is one instance of avoiding.
    private static func audioTrackRow(for stream: LibavAudioSource.AudioInfo.StreamInfo) -> AudioTrackInfo {
        var row = AudioTrackInfo()
        // ⚠️ THE DISPLAY NAME, NOT FFmpeg's IDENTIFIER. `stream.codecName` is `avcodec_get_name`
        // output ("pcm_s24le") — an internal identifier that must not reach the inspector while the
        // AVFoundation path shows "PCM" for the same content. `audioFormatID` is the same codec
        // spelled as CoreAudio spells it, which lets both paths read ONE name list. Nil means no
        // CoreAudio equivalent, and then the FFmpeg identifier IS the honest answer — the same
        // fallback `audioCodecName` itself makes to a raw four-character code.
        row.codecName = stream.audioFormatID.map(MediaInspector.audioCodecName) ?? stream.codecName
        row.channelCount = stream.channels
        row.sampleRate = Double(stream.sampleRate)
        row.bitDepth = stream.bitsPerRawSample
        // The number a decoder IS bound with — see `AudioTrackInfo.sourceStreamIndex`. Reported
        // for the inspector's benefit; the switch itself reads `libavAudioInfo`, which is where
        // this came from, rather than round-tripping through published metadata.
        row.sourceStreamIndex = Int(stream.streamIndex)
        if let fmt = stream.formatDescription {
            let layout = MediaInspector.audioLayout(from: fmt, channelCount: stream.channels)
            row.layoutName = layout.name
            row.layoutConfidence = layout.confidence
            row.roles = AudioChannelLayoutBridge.roles(from: fmt) ?? []
        } else {
            // No description means nothing could be built to READ a layout out of, which is not the
            // same as a file that declared nothing — but it reaches a viewer the same way, and the
            // channel count is still a fact. Same fallback `MediaInspector.audioTracks` makes for a
            // track with no format description; no layout is guessed from the count.
            row.layoutName = stream.channels > 0 ? "\(stream.channels) ch" : "—"
            row.layoutConfidence = .undeclared
        }
        return row
    }

    /// Resolve override + source range into the effective full-range flag the
    /// shader uses. Auto trusts the tag (full only if tagged-full); Full and Legal
    /// force their respective ranges. The decode is the same regardless (the file's
    /// stored codes) — only this flag changes, so the shader expands (legal/video) or
    /// passes through (full).
    private func updateEffectiveRange() {
        let isFull: Bool
        switch rangeOverride {
        case .auto:  isFull = (sourceRange == .full)
        case .full:  isFull = true
        case .legal: isFull = false
        }
        effectiveIsFullRange = isFull
        rangeLock.lock(); effectiveRangeMirror = isFull; rangeLock.unlock()
    }

    /// Effective full-range flag, readable from the render thread (CVDisplayLink).
    public nonisolated func currentEffectiveIsFullRange() -> Bool {
        rangeLock.lock(); defer { rangeLock.unlock() }
        return effectiveRangeMirror
    }

    /// Apply a manual range override. The buffer holds the file's stored codes
    /// whatever the override says, so only the shader's expansion flag changes. No reader
    /// rebuild needed; the next rendered frame (or a forced refresh when paused) reflects it.
    public func setRangeOverride(_ override: RangeOverride) {
        guard override != rangeOverride else { return }
        rangeOverride = override
        updateEffectiveRange()
    }

    /// Stage 3a: the libav decode path (DNxHR), continuous clock-driven playback.
    /// The source is created+opened ONCE per file (then nil after a file change);
    /// each call seeks it to `time` and re-arms the decode pump with a fresh session
    /// token. The pump is paced by the SAME renderer backpressure the AVFoundation
    /// source uses, and the synchronizer is the master clock — so play/pause/seek
    /// all work through the existing transport.
    private func beginLibavReading(from time: Double, resumePlaying: Bool) async {
        guard let url = currentURL, let videoRenderer else { return }
        // This file failed to open: nothing to read, and no retry (`libavOpenFailed`). The failed open already
        // tore down the previous source, so there is nothing to stop here either.
        if libavSource == nil, libavOpenFailed { return }

        let token = sessionToken.next()
        setTransportRate(0)
        currentSource?.stop(); currentSource = nil      // retire any AVFoundation pump
        // ⚠️ AND THE AVFOUNDATION AUDIO READER, WHICH IS A SEPARATE SESSION SINCE THE DECOUPLING.
        // This branch RETURNS before `beginReading`'s own teardown, so without this an AVF audio
        // reader left over from a previously-loaded .mov would keep pumping into the shared
        // renderer underneath an MXF — the previous file's sound over the new file's picture.
        teardownAudioReading()
        videoRenderer.stopRequestingMediaData()          // stop the prior pump arm
        videoRenderer.flush(); onFlush?()

        // Create + open once per file. The libav-reported range is authoritative for
        // DNxHR (ACLR), where AVFoundation's FullRangeVideo extension is often absent.
        if libavSource == nil {
            let source = LibavFrameSource(url: url,
                                          pixelFormat: videoPixelFormat,
                                          fileFormatDescription: libavFileFormatDescription,
                                          proResVideoToolbox: proResVideoToolbox(for: url),
                                          proResHeaderColor: proResHeaderColor(for: url),
                                          h264: mxfH264,
                                          pacingRenderer: videoRenderer,
                                          pumpQueue: videoPumpQueue)
            source.sinkGate = videoSinkGate
            source.activity = rendererActivity
            #if MANIFOLD_CARDCLOCK
            source.pumpWatch = pumpWatch
            #endif
            do {
                // open() enables auto-threaded decode so the 4K 10-bit source cost
                // doesn't contend with the render pipeline (locks 23.976fps).
                if mxfCannotDecode, let h264 = mxfH264 { throw LibavFrameSource.LibavError.macCannotDecode(h264.format) }
                let info = try source.open()
                // ⚠️ THE RENDER DECISION FOLLOWS THE BUFFER, NOT THE FILE — AND THOSE ARE NOT
                // ALWAYS THE SAME FACT. `updateEffectiveRange` maps `.full` to shader passthrough
                // and everything else to a legal→full expand, so what it needs to know is what
                // range THE PIXELS ARE IN. On every path but one that equals what the file
                // declares, which is why `info.declaredRange` sat here and was right.
                //
                // The DNxHR 4:4:4 VideoToolbox route broke that identity: VT performs the
                // full→legal compression itself on the way to a VIDEO-RANGE pixel format, so its
                // buffer is already legal while the file still declares Full — and the shader
                // expanded it a second time (lifted blacks, compressed highlights). MEASURED:
                // x420 luma 78…908 vs xf20 16…987 on the same frame, an exact 64 + v×876/1023.
                //
                // ⚠️ `info.declaredRange` IS UNCHANGED AND STILL FEEDS THE INSPECTOR (see
                // `applyLibavMetadata`). It is the truth about the FILE and the Range row reading
                // "Full" on that file is CORRECT. Only this line moved.
                //
                // ⚠️ AND `bufferColorRange` DEFAULTS TO `declaredRange`, so every other source is
                // bit-for-bit unchanged: libav+swscale and AVFoundation hand over buffers
                // carrying the source's own codes (4:4:4 H.264 / HEVC flagged full range is the
                // known exception, open in docs/BUGS.md), and this reads exactly what it read
                // before.
                //
                // WHY NOT THE OTHER TWO OPTIONS, both considered and rejected:
                //   • Reporting the buffer's range AS the file's range would have made the
                //     inspector say "Video (Legal)" about a file that is full range — making the
                //     picture right by making the instrument lie. That is the exact false-claim
                //     defect docs/BUGS.md records fixing.
                //   • Requesting a FULL-range pixel format (`xf20`) from VT instead would keep one
                //     value serving both, but it changes the format flowing through the whole app
                //     for one profile and lands on a shader branch untested on this path — and it
                //     is unverified whether VT symmetrically EXPANDS a legal 4:4:4 source into
                //     `xf20`, which would simply invert the bug. No fixture exists to check it.
                sourceRange = source.bufferColorRange
                updateEffectiveRange()
                // ⚠️ THE HONEST HALF. Non-nil means libav is about to decode a DNxHR 4:4:4 file
                // and the colour will be wrong — so say so, in BOTH places, because they do
                // different jobs: the banner is seen at load and then dismisses itself, and the
                // inspector row is the standing statement for as long as the file is open.
                //
                // ⚠️ WE DO NOT REFUSE THE FILE. Green and playing with an explanation beats
                // nothing at all: the timecode, the audio and the captions are all still correct
                // and someone may be here for exactly those.
                pictureCaveat = source.pictureCaveat
                if let caveat = source.pictureCaveat, !caveat.isEmpty {
                    playbackNotice = DNxHRVideoToolboxDecoder.PictureCaveat.banner
                    print("FrameEngine: \(DNxHRVideoToolboxDecoder.PictureCaveat.banner)")
                }
                // The route can fall back to libav mid-file, and the buffers revert to carrying
                // the source's own range when it does. Weak on both sides: the engine owns the
                // source, and this closure is stored inside it.
                source.onDecodeRouteChanged { [weak self, weak source] in
                    Task { @MainActor in
                        guard let self, let source else { return }
                        self.sourceRange = source.bufferColorRange
                        self.updateEffectiveRange()
                        // The route died mid-file, so the picture just became untrustworthy —
                        // raise the banner here too, for the same reason it is raised at load.
                        if self.pictureCaveat == nil, source.pictureCaveat != nil {
                            self.playbackNotice = DNxHRVideoToolboxDecoder.PictureCaveat.banner
                        }
                        self.pictureCaveat = source.pictureCaveat
                    }
                }
                // Same rule as the AVFoundation path, at this path's equivalent point: libav has
                // just told us what the stream declares, and the decode pump is armed BELOW this
                // block, so this precedes the first frame. On the MXF path AVFoundation supplies
                // nothing at all, so without this the layer would keep the previous file's space
                // for the whole of the load — and `applyLibavMetadata` (which does carry these
                // codes) is both later and behind a SwiftUI update pass.
                onSourceColorTags?(info.primariesCode, info.transferCode, info.matrixCode, loadedHDR10)
                // The container drives this path's picture now (`ContainerColorPolicy`). Where the decoder's frames
                // state something else (ffmpeg's DNxHR decoder: bt709 on every frame), the readout's Tags line says
                // so, as it does for an H.264 / HEVC file's bitstream. The note is cleared at unload (`stop()`).
                onSourceColorNote?(info.colorNote)   // H.264 in MXF states its own at once; nil for every other file
                source.onColorDisagreement = { [weak self] line in
                    Task { @MainActor in self?.onSourceColorNote?(line) }
                }
                // AND CLEAR THE GEOMETRY, at this path's equivalent point and above the pump.
                // libav decodes with `apply_cropping` on by default, so a frame off this path has
                // already had any declared aperture removed — the renderer must not remove it a
                // second time. (Its encoded-size guard would refuse anyway; this states the
                // intent rather than relying on the arithmetic to fall out right.) On a .mov-DNx
                // file the AVFoundation branch above ran first and published the real aperture,
                // so this is also the line that retracts it. The `pasp` goes with it: libav
                // supplies its own sample aspect and this path does not read it, so claiming a
                // declaration we have not read would be worse than claiming none.
                //
                // THE RASTER AND THE ORIENTATION ARE STATED, though (docs/BUGS.md, iPhone clips, 2026-10-29): libav's own
                // display matrix, on the raster libav decodes to, so the renderer's encoded-size guard applies the turn
                // to exactly these buffers. With no aperture declared, nothing is cropped, as before.
                onSourceGeometry?(info.width, info.height, .undeclared, .undeclared,
                                  MediaInspector.orientation(libavDisplayMatrix: info.displayMatrix,
                                                             source: url.lastPathComponent))
                // Interlaced I3: the field structure is not geometry and survives the decode, so it is restated here
                // from this path's own reading (as `applyLibavMetadata` reads it).
                onSourceScan?(FileScanProbe.resolve(
                    url: url, formatDescription: libavFileFormatDescription, mxf: url.pathExtension.lowercased() == "mxf"))
                // MXF: AVFoundation is blind to the container, so the UI facts
                // (duration/size/fps/color/codec) come from libav. .mov-DNx already
                // has them from AVFoundation (videoTrack set) — leave those untouched.
                if videoTrack == nil {
                    applyLibavMetadata(info, url: url)
                    applyLibavTextTracks(url: url)
                    // A routed .mov: AVFoundation still reads the rest (creation date, captions).
                    if containerSlackRoute { mergeContainerRouteMetadata(url: url) }
                }
                // The libav path's frame grid, from the decoder's own timeline: before the arm below, so the first
                // seek, step and typed timecode land on its frames.
                sampleGrid = Self.makeLibavFrameGrid(info, url: url)
                print("FrameEngine: libav opened — \(info.width)x\(info.height), "
                    + "src \(info.sourcePixelFormat), range \(info.rangeName), "
                    + "matrix \(info.matrixName), audio=\(info.hasAudio)")
            } catch {
                // A camera-raw MXF (0.9.7; docs/BUGS.md, "name Sony X-OCN"): libav has no entry for Sony's labels, so its codec is
                // `none`. Only then, read the Picture Essence Coding label from the file's header partition (never the essence) and
                // log it on this line, so a tester's diagnostics show what was found.
                let isMXF = url.pathExtension.lowercased() == "mxf"
                var cameraRaw: MXFEssenceCoding.CameraRaw?
                var essenceNote = ""
                if case LibavFrameSource.LibavError.noDecoder(let name, _) = error, name == "none", isMXF {
                    let labels = MXFEssenceCoding.pictureEssenceCodings(url: url)
                    cameraRaw = MXFEssenceCoding.recognize(any: labels)
                    essenceNote = " · picture essence coding "
                        + (labels.isEmpty ? "not found in the header" : labels.map(MXFEssenceCoding.dotted).joined(separator: ", "))
                        + (cameraRaw.map { " (\($0.name))" } ?? "")
                }
                print("FrameEngine: libav open failed for \(url.lastPathComponent): \(error)\(essenceNote)")
                // Say why, ONCE for this load, never a silent black window: a missing decoder names the codec (J2K audit
                // Stage 0); anything else is "Manifold couldn't open this file." with libav's reason in plain words and a
                // next step (`OpenFailure`). `libavOpenFailed` stops seeks from retrying, so a closed banner stays closed.
                libavOpenFailed = true
                switch error {
                case LibavFrameSource.LibavError.noDecoder(let name, let longName):
                    let general = cameraRaw?.message ?? UnsupportedCodec.message(
                        name: name, longName: longName, container: isMXF ? "MXF" : nil)
                    switch mxfEssence {
                    case .refused(let refusal): playbackError = refusal.message
                    case .decodable, nil: playbackError = general
                    }
                case LibavFrameSource.LibavError.macCannotDecode(let format):
                    playbackError = ReadFailure.macCannotDecode(format: ReadFailure.formatName(format)).message
                case LibavFrameSource.LibavError.open(let code):
                    playbackError = OpenFailure.message(OpenFailure.reason(libavCode: code))
                case LibavFrameSource.LibavError.noVideoStream:
                    playbackError = OpenFailure.message(.noVideo)
                case LibavFrameSource.LibavError.decoderOpen:
                    playbackError = OpenFailure.message(.videoNotPrepared)
                default:
                    playbackError = OpenFailure.message(.unknown)
                }
                // The previous file must not stay on screen, or on the output, under it.
                showFailedOpen()
                return
            }
            // Same consumer wiring as the AVFoundation source: reference renderer +
            // Metal tap, both fed off the source's onVideoFrame.
            let vRenderer = videoRenderer
            let frameTap = onVideoFrame
            let activity = rendererActivity
            source.onVideoFrame = { sb in
                vRenderer.enqueue(sb)
                activity.enqueued(pts: CMSampleBufferGetPresentationTimeStamp(sb).seconds)
                frameTap?(sb)
            }
            libavSource = source

            // Audio (if present): decode the audio stream to interleaved-float PCM
            // and feed the SHARED audioRenderer on the SAME synchronizer → A/V sync
            // is free. Absent audio → video-only (no source created).
            let audio = LibavAudioSource(url: url, pacingRenderer: audioRenderer, pumpQueue: audioPumpQueue)
            if let ainfo = try? audio.open() {
                let aRenderer = audioRenderer
                let tap = audioTap   // local capture (thread-safe class) — no main-actor hop on the pump
                // Teed at decode time, enqueued when the renderer takes it: the tap runs
                // `TapLookahead.seconds` ahead of the renderer (§19.12).
                audio.onDecoded = { sb in
                    tap.ingest(sb, path: .libav)   // D4b-1 tee — does not alter the enqueued buffer
                }
                audio.onAudioFrame = { sb in
                    aRenderer.enqueue(sb)
                }
                libavAudioSource = audio
                // The ONLY place an MXF's channel count is knowable — see `audioPresence`.
                let channels = ainfo.channels
                Task { @MainActor [weak self] in self?.audioPresence = .present(channels: channels) }
                print("FrameEngine: libav audio — \(ainfo.codecName) \(ainfo.sampleRate)Hz "
                    + "\(ainfo.channels)ch (\(ainfo.layoutName))")
                // The other streams, when there are any. Printed with FFmpeg's own identifiers and
                // stream NUMBERS, because a diagnostics reader is comparing this against ffprobe,
                // not against the inspector. Says plainly which one is being decoded — describing
                // four streams while decoding one is exactly the state that needs stating.
                if ainfo.streams.count > 1 {
                    for s in ainfo.streams {
                        let mark = s.streamIndex == ainfo.decoded.streamIndex ? " ← decoded" : ""
                        print("FrameEngine: libav audio stream #\(s.streamIndex) — \(s.codecName) "
                            + "\(s.sampleRate)Hz \(s.channels)ch (\(s.layoutName))\(mark)")
                    }
                }
                // KEPT, not discarded. `audioTrackCount` counts these streams and
                // `selectLibavAudioStream` translates an array position through them — see
                // `libavAudioInfo`. Assigned in the same straight-line, no-suspension stretch that
                // publishes the rows below, so the count and the rows become visible together.
                libavAudioInfo = ainfo
                applyLibavAudioTrack(ainfo)
            } else {
                // POSITIVE evidence of absence, not merely a lack of evidence: the demuxer opened
                // the file and found no audio stream.
                Task { @MainActor [weak self] in self?.audioPresence = .absent }
                print("FrameEngine: libav — no audio stream (video-only)")
            }
        }

        // Anchor the clock at the seek target, then seek + arm both pumps.
        //
        // ── ⚠️ TWO TOKENS, AND THE COMMENT THAT USED TO SAY "THE SAME SESSION TOKEN" NAMED THE BUG
        //
        // Arming the AUDIO pump on `sessionToken` made the VIDEO token the audio pump's only
        // retirement authority on this path, which is exactly the coupling `audioSessionToken`
        // exists to prevent (see its declaration). Retiring libav audio alone meant bumping the
        // video token, which stops `LibavFrameSource` mid-playback — the stutter the two-token
        // split was built to remove, reintroduced on the one path that never got the split.
        //
        // It is also a live gap TODAY, independent of any track switch. `teardownAudioReading`
        // promises that an in-flight pump callback "bows out at its next check rather than racing
        // the cancel", and it delivers that by bumping `audioSessionToken`. Its
        // `stopRequestingMediaData()` prevents FURTHER callbacks, but a callback already inside
        // `arm`'s `while renderer.isReadyForMoreMediaData` loop re-tests `current()` — the VIDEO
        // token — finds it unchanged, and keeps enqueuing pre-flush frames into a renderer that
        // was just flushed. The AVFoundation audio pump has never had that window; this closes it
        // for libav by giving both pumps the same authority.
        let session = sessionToken
        // ⚠️ ORDERED, NOT ASSUMED. `teardownAudioReading()` near the top of this function already
        // bumped `audioSessionToken` and DISCARDED the result; the bump below supersedes that one
        // and keeps its value. Between the two there is no suspension point — this function is
        // `async`, but that whole stretch is straight-line main-actor code: it contains no `await`
        // at all, and its one early `return` is the libav-open failure, which never reaches here.
        // So no other `teardownAudioReading()` caller (`stop()`, `beginLiveAudio`,
        // `beginAudioReading`) can interleave between them and strand this token stale-on-arrival.
        //
        // This is the SAME two-step `beginAudioReading` performs on the AVFoundation path —
        // teardown bumps and discards, the new session bumps and keeps — so both paths now
        // establish audio currency identically rather than by two different rules.
        let audioSession = audioSessionToken
        let audioToken = audioSession.next()
        // ── THE START IS A FRAME'S EXACT TIME, NOT `time` ─────────────────────────────────────────────────────
        // The libav sources keep the first frame whose pts is at or after the start. Started at `time` itself, a
        // time part-way into frame N (a typed timecode's quarter-frame nudge, a mid-frame scrub release) dropped
        // frame N and showed N+1, and the clock, anchored in 600ths, sat off the frame (docs/BUGS.md, "a typed
        // timecode lands one frame late on MXF and every libav-decoded file"). From the grid: the frame whose
        // interval holds `time`, as the AVFoundation reader presents, and the clock on that frame exactly.
        let start: CMTime = frameGrid.map { $0.time(ofFrame: $0.frame(atSeconds: time)) }
            ?? CMTime(seconds: time, preferredTimescale: 600)
        let startSeconds = frameGrid == nil ? time : start.seconds
        parkTransport(at: start)
        // A read that stops before the end of the file: logged and shown, once per file, as on the AVFoundation path.
        let generation = loadGeneration
        libavSource?.onReadFailure = { [weak self] failure in
            Task { @MainActor [weak self] in self?.libavVideoReadFailed(failure, start: startSeconds, generation: generation) }
        }
        libavAudioSource?.onReadFailure = { [weak self] failure in
            Task { @MainActor [weak self] in
                self?.audioReadFailed(failure.detail, soundEnd: failure.lastFrame, start: startSeconds, generation: generation)
            }
        }
        libavSource?.arm(fromSeconds: startSeconds, isCurrent: { session.isCurrent(token) })
        libavAudioSource?.arm(fromSeconds: startSeconds, isCurrent: { audioSession.isCurrent(audioToken) })
        if resumePlaying { play() }
    }

    // MARK: - Live (push-source) audio

    /// Where a live source hands decoded PCM. Holds the renderer and the tap directly so a network
    /// or decode thread can enqueue without hopping to the main actor — the same local-capture
    /// discipline the file and libav pumps use.
    public final class LiveAudioSink: @unchecked Sendable {
        private let renderer: AVSampleBufferAudioRenderer
        private let tap: AudioTapBuffer
        /// The ASRC (docs/AUDIO_RESAMPLER_DESIGN.md §7 step 3). One per session: `beginLiveAudio`
        /// constructs it, `endLiveAudio` retires it. Reachable ONLY from here, and only a live
        /// transport ever obtains a sink — which is what keeps file playback and HLS out of it by
        /// construction (§1.3, §1.4).
        private let resample: LiveAudioResampleStage
        /// The loop that moves the stage's ratio (step 4d, §2.2). Sampled once per input buffer,
        /// here, on the transport's enqueue thread. In EVERY configuration: this is the product's
        /// drift correction now, not an instrument.
        private let steering: LiveAudioResampleSteering
        /// ⚠️ THE PATH IS A CONSTRUCTION PARAMETER, NOT A CONSTANT, AND THAT IS A CORRECTION.
        /// `enqueue` hardcoded `.whep`, which was true while WHEP was the only live source
        /// reaching this sink and silently wrong the moment a second one did: SRT audio would
        /// have been labelled WHEP in the tap's stats and in its format-change callback — a
        /// mislabel that reads as a real observation and would be believed.
        private let path: AudioTapBuffer.SourcePath
        /// Calibration mode's beep detector slot (§19.10), the engine's: empty unless calibration is
        /// on. In every configuration.
        private let calibration: CalibrationBeepTap
        #if DEBUG || MANIFOLD_TELEMETRY
        /// Read-only observer of what this sink hands the renderer. See `LiveAudioRendererProbe`.
        private let probe: LiveAudioRendererProbe?
        /// Step 2's paired (target, timebase) read. See `LiveAudioPairedProbe`.
        private let paired: LiveAudioPairedProbe?
        fileprivate init(renderer: AVSampleBufferAudioRenderer, tap: AudioTapBuffer,
                         path: AudioTapBuffer.SourcePath, resample: LiveAudioResampleStage,
                         steering: LiveAudioResampleSteering, calibration: CalibrationBeepTap,
                         probe: LiveAudioRendererProbe?, paired: LiveAudioPairedProbe?) {
            self.renderer = renderer; self.tap = tap; self.path = path; self.resample = resample
            self.steering = steering; self.calibration = calibration; self.probe = probe; self.paired = paired
            // [AV-CONTENT] (pre-ship removal, docs/BUGS.md): on whenever the renderer probe is, which needs
            // `MANIFOLD_LIVE_PROBES=1` (batch B).
            self.beepIn = probe != nil ? AVContentBeepDetector(tag: "in") : nil
            self.beepOut = probe != nil ? AVContentBeepDetector(tag: "out") : nil
        }
        private let beepIn: AVContentBeepDetector?
        private let beepOut: AVContentBeepDetector?

        // [STARVE] / [ZERO] (pre-ship removal, docs/BUGS.md, "device-output mutes"): the enqueue
        // thread only. `lastFrontier` is the output-axis end of everything enqueued so far.
        private var lastFrontier: Double?
        private var lastEnqueueHost: Double?
        private var zeroRun = 0
        private var zeroRunStart = 0.0

        /// RENDERER STARVATION, MEASURED, NOT INFERRED: the renderer plays its queue at its
        /// timebase, so a timebase already past the end of everything enqueued before this call
        /// means it ran dry, for at least that long, and played silence. Read against the
        /// steering's own timebase read, so no extra clock read and no timer. Also exact-zero
        /// runs ≥ 5 ms in what is handed to the renderer (on all channels), which separates
        /// silence this app WROTE from silence the renderer made by starving.
        private func noteStarvationAndZeros(_ out: [CMSampleBuffer], read: LiveAudioResampleSteering.PairedRead?) {
            let tag = path.rawValue.uppercased()
            let firstPTS = out.first.map { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) }
            if let read, let f = lastFrontier, read.timebase.isFinite {
                let dry = read.timebase - f
                if dry > 0.0005 {
                    let end = Self.outputEnd(of: out.last) ?? .nan
                    NSLog("[%@-STARVE] renderer ran DRY: timebase %.6f is %.1f ms past the end of "
                        + "everything enqueued (%.6f) — silence heard from host ≈%.4f to ≈%.4f · "
                        + "previous enqueue %.1f ms before · this refill starts %+.1f ms and ends "
                        + "%+.1f ms against the playhead (%d buffer(s))",
                          tag, read.timebase, dry * 1e3, f, read.t0 - dry, read.t0,
                          ((read.t0 - (lastEnqueueHost ?? read.t0)) * 1e3),
                          ((firstPTS ?? .nan) - read.timebase) * 1e3, (end - read.timebase) * 1e3,
                          out.count)
                }
            }
            if let end = Self.outputEnd(of: out.last) { lastFrontier = max(lastFrontier ?? end, end) }
            lastEnqueueHost = read?.t0 ?? CACurrentMediaTime()
            for sb in out { scanZeros(sb, tag: tag) }
        }

        private func scanZeros(_ sb: CMSampleBuffer, tag: String) {
            guard let fmt = CMSampleBufferGetFormatDescription(sb),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
                  asbd.mSampleRate > 0, asbd.mBitsPerChannel == 32,
                  asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
                  let block = CMSampleBufferGetDataBuffer(sb) else { return }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            let n = CMSampleBufferGetNumSamples(sb), ch = Int(asbd.mChannelsPerFrame)
            var words = [UInt32](repeating: 0, count: n * ch)
            guard words.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: min($0.count, CMBlockBufferGetDataLength(block)),
                destination: $0.baseAddress!) }) == noErr else { return }
            let minRun = Int(0.005 * asbd.mSampleRate)
            for i in 0..<n {
                var zero = true
                // +0.0 and −0.0 both count as exact zero (float); Int32 0 is bit-identical.
                for c in 0..<ch where words[i * ch + c] & 0x7FFF_FFFF != 0 { zero = false; break }
                if zero {
                    if zeroRun == 0 { zeroRunStart = pts + Double(i) / asbd.mSampleRate }
                    zeroRun += 1
                } else {
                    if zeroRun >= minRun {
                        NSLog("[%@-ZERO] exact-zero run of %d samples (%.1f ms) enqueued to the "
                            + "renderer at pts %.6f", tag, zeroRun,
                              Double(zeroRun) / asbd.mSampleRate * 1e3, zeroRunStart)
                    }
                    zeroRun = 0
                }
            }
        }
        #else
        fileprivate init(renderer: AVSampleBufferAudioRenderer, tap: AudioTapBuffer,
                         path: AudioTapBuffer.SourcePath, resample: LiveAudioResampleStage,
                         steering: LiveAudioResampleSteering, calibration: CalibrationBeepTap) {
            self.renderer = renderer; self.tap = tap; self.path = path; self.resample = resample
            self.steering = steering; self.calibration = calibration
        }
        #endif
        /// The tap gets the ORIGINAL buffer; the renderer gets the RESAMPLED one.
        ///
        /// ⚠️ THE ORDER IS LOAD-BEARING, AND NOT FOR THE REASON THIS COMMENT USED TO GIVE. It read
        /// "tee to the tap, then to the renderer — the SAME order and the same two consumers the
        /// file pump feeds". With the resampler in the path the two consumers are on DIFFERENT
        /// CLOCKS and must receive DIFFERENT AUDIO (docs/AUDIO_RESAMPLER_DESIGN.md §1.2, §4.2):
        ///
        ///   * the TAP feeds DeckLink, which reads it by the staged VIDEO frame's source PTS and
        ///     plays it out on the card's own crystal. Resampled audio there would stamp this Mac's
        ///     headphone-crystal offset onto a broadcast signal. It also feeds the meters, which
        ///     must show the source's levels and clips, not a filter's intersample overshoot (§4.3).
        ///     So the tap sees the transport's samples on the transport's axis — unchanged.
        ///   * the RENDERER plays on the Mac's audio device, and it is the only consumer whose
        ///     clock the resampler exists to track. It sees the stage's output axis.
        ///
        /// Mute, the fader, the shuttle gate and `deckLinkOwnsAudio` all act on the renderer,
        /// downstream of both, and are unchanged (§4.5).
        ///
        /// `afterWait`: see `LiveAudioResampleSteering.sample`.
        public func enqueue(_ sampleBuffer: CMSampleBuffer, afterWait: Bool = false) {
            tap.ingest(sampleBuffer, path: path)
            // Calibration mode (§19.10): the transport's buffer, on its axis (content time), as the
            // tap gets it. One lock and a nil test while calibration is off.
            calibration.scan(sampleBuffer)
            #if DEBUG || MANIFOLD_TELEMETRY
            beepIn?.scan(sampleBuffer)
            #endif
            let out = resample.process(sampleBuffer)
            guard !out.isEmpty else { return }
            // AFTER the stage, so this buffer's block is in the content-time map; the ratio it sets
            // applies from the next block. One paired read per sink call (§2.1's cadence).
            // The renderer queue's absolute depth is measured against the END of what is about to
            // be enqueued — log-only (the steering window line); nothing acts on it.
            let read = steering.sample(enqueuedFrontier: Self.outputEnd(of: out.last), afterWait: afterWait)
            #if DEBUG || MANIFOLD_TELEMETRY
            // ⚠️ ON THE RESAMPLER'S OUTPUT SIDE, AND THAT IS §4.1 ITEM 1. These used to sit before the
            // tee, reading the transport's buffer — which, once the stage is in the path, is no
            // longer what the renderer receives. The gap histogram would then read perfect about a
            // stream the renderer never sees. They now read exactly what is enqueued: one probe row
            // per renderer buffer, and the step-2 paired figures from the steering's own read, so
            // the timebase is read once per buffer rather than twice.
            for sb in out { probe?.willEnqueue(sb) }
            if let read { paired?.sample(read.t0, read.timebase, read.t1) }
            for sb in out { beepOut?.scan(sb) }
            if probe != nil { noteStarvationAndZeros(out, read: read) }
            #endif
            for sb in out { renderer.enqueue(sb) }
        }

        // ── HOW LONG A MISSING PACKET CAN BE WAITED FOR ──
        /// Kept in hand on the computer: the starvation hold acts at 20 ms, and a packet still has to be decoded, resampled
        /// and enqueued. SDI has no hold, only the decode.
        private static let computerReserve = 0.060, sdiReserve = 0.040
        private let latencyLock = NSLock()
        private var deviceLatency = 0.0, latencyReadHost = -Double.infinity

        /// Seconds until the computer or SDI, whichever is first, has to have sound after the last that was enqueued. nil
        /// when neither is playing yet. Nothing here adds delay: it is how much of the existing queue is left. Any thread.
        public func secondsUntilNeeded() -> Double? {
            let computer = steering.queuedSeconds().map { $0 - Self.computerReserve - outputDeviceLatency() }
            let sdi = tap.secondsUntilRead().map { $0 - Self.sdiReserve }
            guard let computer else { return sdi }
            return min(computer, sdi ?? computer)
        }

        /// As last read. Read again at most every 2 s, and elsewhere: Core Audio can take its time to answer.
        private func outputDeviceLatency() -> Double {
            let now = CACurrentMediaTime()
            latencyLock.lock(); defer { latencyLock.unlock() }
            if now - latencyReadHost > 2 {
                latencyReadHost = now
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let self else { return }
                    let seconds = FrameEngine.outputLatencySeconds(ofDevice: self.renderer.audioOutputDeviceUniqueID)
                    self.latencyLock.lock(); self.deviceLatency = seconds; self.latencyLock.unlock()
                }
            }
            return deviceLatency
        }

        /// The transport re-pinned its sample axis to the source (`audioPTSTicks`'s 25 ms tolerance).
        /// Recorded for splice matching (step 5, §2.4) — call it BEFORE enqueueing the re-pinned
        /// buffer. A re-pin within the stage's 1 s bridge keeps its timing there and never steps the
        /// error; past it, it is an axis BREAK and can. Either way the line is on record.
        public func noteInputAxisRePin(divergenceSeconds: Double) {
            steering.noteEvent("axis RE-PINNED", host: CACurrentMediaTime(), jumped: nil,
                               detail: String(format: "the sample axis had run %+.1f ms from the "
                                              + "source", divergenceSeconds * 1000))
        }

        /// Output-axis end of `sb`: its PTS plus its frames at the format's sample rate. nil when
        /// either is unavailable, which the steering records as "no depth for this read".
        private static func outputEnd(of sb: CMSampleBuffer?) -> Double? {
            guard let sb,
                  let fmt = CMSampleBufferGetFormatDescription(sb),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
                  asbd.mSampleRate > 0 else { return nil }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            guard pts.isFinite else { return nil }
            return pts + Double(CMSampleBufferGetNumSamples(sb)) / asbd.mSampleRate
        }
    }

    /// Open the shared audio renderer to a live push source, with the synchronizer's timebase
    /// anchored to `clockSeconds` — the live clock's current reading.
    ///
    /// ── WHY THE SYNCHRONIZER IS ANCHORED RATHER THAN LEFT ALONE ───────────────────────────────
    ///
    /// A live source presents VIDEO through `MetalVideoRenderer`, paced by `LiveClock.now()`; the
    /// synchronizer is not involved in that at all. But `AVSampleBufferAudioRenderer` presents by
    /// PTS against a timebase, so for audio to land with the picture the timebase has to read the
    /// SAME timeline LiveClock does. Anchoring it here and stamping every buffer with its live-clock
    /// presentation time is what makes "the audio is scheduled by the existing LiveClock" literally
    /// true rather than approximately true.
    ///
    /// ⚠️ RATE 1.0 IS AN ASSUMPTION WITH A KNOWN EXPIRY. LiveClock slews its own rate slightly off
    /// 1.0 to regulate the VIDEO buffer depth; the synchronizer here runs at exactly 1.0. The two
    /// therefore diverge at the slew rate, which is small but not zero. `liveAudioDrift` reports the
    /// gap so a lip-sync measurement can see it rather than inferring it, and so the decision about
    /// whether it matters is made from a number.
    /// ⚠️ DOES NOT ANCHOR THE TIMEBASE, AND MUST NOT — THE ANCHOR TIME IS NOT KNOWN YET.
    ///
    /// This used to take `startingAt clockSeconds` and hand it straight to `synchronizer.setRate`.
    /// That was wrong on the WHEP path in a way that made audio permanently unschedulable:
    ///
    ///   * `LiveClock.now()` returns `-.infinity` — a DELIBERATE sentinel — until the first VIDEO
    ///     frame calls `registerFrame`. Audio never calls it and cannot anchor the clock.
    ///   * This function runs when the ANSWER is applied, which is necessarily before any video
    ///     frame has arrived. So `clockSeconds` was `-.infinity` essentially every time.
    ///   * `CMTime(seconds: -.infinity, preferredTimescale:)` is an INVALID CMTime, so the
    ///     synchronizer was anchored to nothing and `currentTime()` read as NaN.
    ///
    /// The anchor is now taken by `anchorLiveAudio(at:)`, from the first audio packet that sees a
    /// FINITE clock — the first moment the value actually exists. Until then the renderer holds at
    /// rate 0 with nothing scheduled, which is the correct state: video is not presenting yet either.
    /// `path` names which live transport is feeding this sink. It reaches the tap's stats, the
    /// tap's format-change callback AND the mirror's log tag, so it is the one value that decides
    /// whether a line about this session names the transport that produced it.
    ///
    /// ⚠️ NO DEFAULT, AND THE MISSING DEFAULT IS THE FIX. This used to default to `.whep` "so the
    /// existing WHEP call site is unchanged", which made the parameter optional at exactly the
    /// moment a second transport arrived — `WindowDeck` wired SRT's seam by copying WHEP's line,
    /// the default silently applied, and an entire SRT session logged `AudioTap[WHEP]`. The
    /// LiveAudioSink note below already called that class of mislabel out ("reads as a real
    /// observation and would be believed") and then a defaulted parameter reintroduced it one
    /// layer up. A required argument is what makes a new transport unable to inherit WHEP's name.
    ///
    /// ── ⚠️ `cushion` IS NOT THE LIVE CLOCK'S BUFFER DEPTH. THE NAME IS A TRAP. ───────────────
    ///
    /// It has exactly two consumers — `mirrorLiveAudio`'s `let target = m.senderPTS - cushion`, and
    /// `liveAudioDrift`, which adds it back — and in both, what it actually means is:
    ///
    ///     HOW FAR BEHIND THE MAPPING'S `senderPTS` DOES THIS TRANSPORT STAMP ITS AUDIO PTS?
    ///
    /// It positions the synchronizer timebase on the SAME AXIS as the PTS the caller will feed it.
    /// A transport that stamps absolute sender time passes 0. A transport that stamps on
    /// `LiveClock.now()` — which is held `startupDepth` behind the sender timeline — passes that
    /// depth. Pass the wrong one and desktop audio is early or late by exactly the difference,
    /// while every log continues to read healthy.
    ///
    /// It happened to equal the buffer depth for WHEP only because WHEP's receiver rebased through
    /// `now()`. It no longer does (it stamps absolute sender time, the SRT shape), so WHEP passes 0.
    /// The value is per-session state (`mirror.cushion`), so one transport's answer can never reach
    /// another's.
    ///
    /// ── `awaitsSenderReport` — THE AUDIO IS RTP ─────────────────────────────────────────────
    ///
    /// True when this session's audio and video arrive as separate RTP streams, whose senders RFC 3550
    /// §6.4.1 requires to send RTCP Sender Reports. Two things follow, both keyed on this and never on
    /// a server:
    ///   * the session gets a `SenderReportLineFit` (step 4e-2, §2.6): its `offset(t)` replaces
    ///     `cushion` and its slope enters the reference rate. False → no fit object exists at all.
    ///   * the first anchor waits for the first SR PAIR (an audio and a video SR) as well as for the
    ///     picture (§2.7), so the first offset comes from the first pair.
    /// SRs reach the fit through `liveAudioSenderReport(_:ntp:rtp:audioOrigin:videoOrigin:)`.
    /// Required, for the reason `path` is.
    public func beginLiveAudio(cushion: Double,
                               path: AudioTapBuffer.SourcePath,
                               awaitsSenderReport: Bool) -> LiveAudioSink {
        // A live source is not a file: retire any file audio session first so two producers can
        // never feed the renderer at once.
        teardownAudioReading()
        liveAudioActive = true
        liveAudioAnchor = nil
        mirror.lock.lock()
        mirror.active = true; mirror.cushion = cushion; mirror.mirrored = false
        mirror.path = path
        mirror.smoothedRate = 1.0; mirror.haveSmoothed = false
        mirror.lastHost = 0; mirror.firstHost = 0
        mirror.pushedMedia = 0; mirror.pushedHost = 0
        mirror.changes = 0; mirror.pushes = 0; mirror.ticks = 0; mirror.lastStatsHost = 0
        mirror.sessionHost = CACurrentMediaTime()
        mirror.firstMappingHost = nil; mirror.presentedHost = nil
        mirror.awaitsSenderReport = awaitsSenderReport
        mirror.senderReportHost = nil; mirror.senderReportAbandoned = false
        mirror.heldMapping = nil; mirror.heldEvaluations = 0
        mirror.appliedOffset = cushion; mirror.appliedSlope = 0
        mirror.lock.unlock()
        // ── THE SR LINE (step 4e-2, §2.6), PER SESSION, WHERE AND ONLY WHERE THE AUDIO IS RTP ──────
        // Fresh every session: no prior is carried over (OBS's slope varies 0–70 ppm between
        // sessions, §6.7). On SRT and NDI `make` returns nil — absent, not neutral — and the one line
        // below says which case the session is in.
        let timeline: LiveAVTimeline = awaitsSenderReport
            ? .rtpSenderReports : .oneTimeline(Self.oneTimelineReason(path))
        let fitTag = "[\(path.rawValue.uppercased())-SRFIT]"
        let srFit = SenderReportLineFit.make(timeline: timeline, tag: fitTag,
                                             reportsWindows: LiveClock.telemetryIsEnabled,
                                             log: { NSLog("%@", $0) })
        NSLog("%@", SenderReportLineFit.sessionLine(tag: fitTag, timeline: timeline))
        // The gate's SR half opens on the first PAIR, which is also the first line (§2.7).
        srFit?.onFirstLine = { [weak self] in self?.liveAudioSenderReportPair() }
        audioRenderer.flush()
        synchronizer.rate = 0      // held until the first mirrored mapping arrives
        applyAudioMute()
        audioPresence = .unknown   // "don't know yet" until the first packet establishes channels
        // ── THE RESAMPLER IS PER SESSION, CONSTRUCTED HERE ─────────────────────────────────────
        // A superseded session's stage is retired first, so a transport still holding the old sink
        // cannot feed the renderer once the new session owns it. Its axis state (anchor, filter
        // history, phase) must not survive the `teardownAudioReading()` + `flush()` boundary above
        // (§4.4), and a fresh object is the only way that is true by construction.
        liveAudioResample?.retire()
        let resample = LiveAudioResampleStage(
            tag: "[\(path.rawValue.uppercased())-RESAMPLE]",
            reportsWindows: LiveClock.telemetryIsEnabled,
            log: { NSLog("%@", $0) })
        liveAudioResample = resample
        // ── THE LOOP (step 4d), PER SESSION, IN EVERY CONFIGURATION ───────────────────────────
        // It owns every timebase write this session makes after the hold above, so the count it
        // logs is the session's `setRate` count. The mode is captured here: flipping the switch
        // mid-session takes effect at the next connect, never under a running loop.
        let mode: LiveAudioResampleSteering.Mode = Self.liveAudioRatioPinned ? .pinned : .loop
        let steering = LiveAudioResampleSteering(
            tag: "[\(path.rawValue.uppercased())-RESAMPLE]", mode: mode, stage: resample,
            reportsWindows: LiveClock.telemetryIsEnabled,
            readTimebase: { [synchronizer] in CMTimeGetSeconds(synchronizer.currentTime()) },
            hostNow: { CACurrentMediaTime() },
            write: { [synchronizer, mirror] outputSeconds, host, origin in
                #if DEBUG || MANIFOLD_TELEMETRY
                mirror.lock.lock(); let probe = mirror.probe; mirror.lock.unlock()
                probe?.recordRateSet(rate: 1.0, mediaTime: outputSeconds, origin: origin.label)
                #endif
                synchronizer.setRate(1.0,
                                     time: CMTime(seconds: outputSeconds, preferredTimescale: 90_000),
                                     atHostTime: CMTime(seconds: host, preferredTimescale: 90_000))
            },
            // The starvation hold (§18.16): the renderer is about to run dry, so the timebase stops
            // where it stands rather than playing past the end of the queue.
            hold: { [synchronizer, mirror] outputSeconds, host in
                #if DEBUG || MANIFOLD_TELEMETRY
                mirror.lock.lock(); let probe = mirror.probe; mirror.lock.unlock()
                probe?.recordRateSet(rate: 0, mediaTime: outputSeconds, origin: "starvation hold")
                #endif
                synchronizer.setRate(0,
                                     time: CMTime(seconds: outputSeconds, preferredTimescale: 90_000),
                                     atHostTime: CMTime(seconds: host, preferredTimescale: 90_000))
            },
            log: { NSLog("%@", $0) },
            // The fit's window line, and its slope cross-check against the renderer queue (log only):
            // what the target used at the window's end, beside the window's median depth.
            windowCompanion: srFit.map { fit in { @Sendable [mirror] facts in
                mirror.lock.lock()
                let offset = mirror.appliedOffset, slope = mirror.appliedSlope
                let bufferError = mirror.liveClockBufferError
                mirror.lock.unlock()
                return fit.windowLines(time: facts.elapsed, rendererDepth: facts.rendererDepthMedian,
                                       appliedOffset: offset, appliedSlope: slope,
                                       excluded: facts.excluded,
                                       loop: .init(saturated: facts.saturated, integral: facts.integral,
                                                   liveClockBufferError: bufferError),
                                       offsetMoved: facts.offsetMoved)
            } })
        // A superseded session's steering may still hold an armed starvation deadline: retire it
        // before this session owns the synchronizer, so it can never hold this session's timebase.
        mirror.lock.lock()
        let superseded = mirror.steering
        mirror.steering = steering; mirror.srFit = srFit
        mirror.lock.unlock()
        superseded?.retire()
        // ── THE PER-SOURCE AUDIO OFFSET O (§19.1) ──────────────────────────────────────────────
        // Held by the steering, in its line; nothing is anchored yet, so a start value is placed by
        // the first anchor with no splice. The SDI read takes the same O, for this session only.
        audioTap.clearLiveReadOffset()
        // SDI follows the sender's line too, and waits for it as the anchor below does (`setLiveReadLine`).
        // SRT's sound and picture are on one timeline: a flat line, so the card's steps are crossfaded, as on NDI.
        if srFit != nil { audioTap.awaitLiveReadLine() } else { audioTap.setLiveReadLine(offset: 0, slope: 0, atTime: 0) }
        // The session value (the bookmark's, or what the user has nudged it to): every session this
        // connect opens starts on it, so a transport's own reconnect keeps the user's offset.
        let startOffset = liveAudioSessionOffset
        // A saved advance is judged at playback start (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, 7).
        steering.onStartOffsetRefused = { [weak self] r in self?.liveAudioStartOffsetRefused(r) }
        if startOffset != 0 { applyLiveAudioOffset(startOffset, steering: steering) }
        // An input jump past the stage's bridge is the one input event that can step the content
        // error (§4.1 item 2), so it is on record for the splice it may cause. Set before the sink
        // exists, so before any `process`.
        resample.onAxisBreak = { [weak steering] ms in
            steering?.noteEvent("axis BREAK", host: CACurrentMediaTime(), jumped: nil,
                                detail: String(format: "input axis BREAK %+.1f ms — the stage drained "
                                               + "and re-anchored its output axis", ms))
        }
        NSLog("[%@-RESAMPLE] steering %@ — %@", path.rawValue.uppercased(), mode.rawValue,
              mode == .loop
                ? "ratio carries the correction (§2.2); coarse branch at 250 ms level / 50 ms step "
                  + "on content time; the 10 ms position branch is OFF"
                : "ratio held at 1.0, controller idle, coarse branch off; step 3's 10 ms position "
                  + "branch is ON (debug back-out switch)")
        #if DEBUG || MANIFOLD_TELEMETRY
        // Per SESSION, so a reconnect starts a fresh gap accounting rather than carrying the
        // disconnect across as one enormous hole.
        liveAudioProbe?.detach()
        // `MANIFOLD_LIVE_PROBES` (batch B, docs/TEST_HOOK_AUDIT.md §11.3): without it there is no renderer probe, and so
        // no [AV-CONTENT] beep detector, no [STARVE]/[ZERO] scan and no paired probe — nothing scans audio per buffer.
        let probe = LiveClock.telemetryIsEnabled && LiveDiagnostics.probes
            ? LiveAudioRendererProbe(tag: path.rawValue.uppercased()) : nil
        probe?.attach(to: audioRenderer)
        probe?.recordRateSet(rate: 0, mediaTime: .nan, origin: "beginLiveAudio (hold)")
        liveAudioProbe = probe
        setProbeForRateLog(probe)
        // `synchronizer` is `nonisolated(unsafe)` and the closure only reads it, so the probe can
        // sample from the transport's own thread without a main-actor hop — which is the whole
        // point of measuring on the enqueue thread.
        let paired = LiveClock.telemetryIsEnabled && LiveDiagnostics.probes
            ? LiveAudioPairedProbe(tag: "[\(path.rawValue.uppercased())-PAIRED]",
                                   readTimebaseSeconds: { [synchronizer] in
                                       CMTimeGetSeconds(synchronizer.currentTime())
                                   },
                                   // Step 4a: `actual` on content time. The identity while the
                                   // ratio is pinned at 1.0.
                                   contentTime: { [resample] in
                                       resample.inputTime(atOutputTime: $0)
                                   })
            : nil
        liveAudioPairedProbe = paired
        setPairedProbe(paired)
        return LiveAudioSink(renderer: audioRenderer, tap: audioTap, path: path,
                             resample: resample, steering: steering, calibration: calibrationBeepTap,
                             probe: probe, paired: paired)
        #else
        return LiveAudioSink(renderer: audioRenderer, tap: audioTap, path: path,
                             resample: resample, steering: steering, calibration: calibrationBeepTap)
        #endif
    }

    /// Why a transport's audio and video already share one timeline — the text of its session line.
    /// Log wording only; the decision is `awaitsSenderReport` (RTP or not), never this.
    private nonisolated static func oneTimelineReason(_ path: AudioTapBuffer.SourcePath) -> String {
        switch path {
        case .srt: return "MPEG-TS over SRT: audio and video PTS are on the one program clock"
        case .ndi: return "NDI: audio and video are both stamped on this host's clock at pull"
        case .hls: return "HLS: AVPlayer presents audio and video from one media timeline"
        default: return "\(path.rawValue): audio and video are on one timeline"
        }
    }

    /// HLS never opens a live-audio session (AVPlayer owns its audio), so it names its case here.
    public nonisolated static func logSingleTimelineSession(_ path: AudioTapBuffer.SourcePath) {
        NSLog("%@", SenderReportLineFit.sessionLine(tag: "[\(path.rawValue.uppercased())-SRFIT]",
                                                    timeline: .oneTimeline(oneTimelineReason(path))))
    }

    /// Mirror state, reachable from the threads `mirrorLiveAudio` runs on (the WHEP source thread
    /// and the display tick). Separate from `liveAudioActive`/`liveAudioAnchor`, which are
    /// main-actor state read by the UI — the two describe the same session but are read from
    /// different isolation domains, and merging them would put a lock on the main-actor path.
    final class LiveAudioMirrorState: @unchecked Sendable {
        let lock = NSLock()
        var active = false
        var cushion: Double = 0
        var mirrored = false          // has at least one mapping landed?

        /// Which transport opened this session — the mirror's LOG TAG, and nothing else.
        ///
        /// ⚠️ THE MIRROR IS TRANSPORT-AGNOSTIC AND ITS LOG WAS NOT. `mirrorLiveAudio` is fed by
        /// whichever live source holds the clock; both of its lines were nevertheless hardcoded
        /// `[WHEP-AUDIO]`, so an SRT session reported its timebase mirroring under WHEP's tag —
        /// the same class of mislabel as `LiveAudioSink`'s hardcoded `.whep`, and just as
        /// believable, because the numbers in those lines are real.
        var path: AudioTapBuffer.SourcePath = .whep

        // ── RATE SMOOTHING STATE ───────────────────────────────────────────────────────────
        var smoothedRate: Double = 1.0
        var haveSmoothed = false
        var lastHost: Double = 0
        /// Host time of the first mapping, for the τ ramp. 0 until the first mapping lands.
        var firstHost: Double = 0
        // Where the timebase was last anchored — always at rate 1.0 (step 3). Read only by the
        // pinned back-out switch's position branch.
        var pushedMedia: Double = 0
        var pushedHost: Double = 0
        // Counters — `changes` is mappings received, `pushes` is timebase writes (the first anchor,
        // and on the pinned switch its position branch).
        #if DEBUG || MANIFOLD_TELEMETRY
        /// The renderer probe for this session, reachable from the nonisolated rate-set sites.
        /// Guarded by this object's `lock` like everything else here.
        var probe: LiveAudioRendererProbe?
        /// Step 2's paired-read probe, reachable from `mirrorLiveAudio` / `anchorLiveAudio` for
        /// the same reason `probe` is: those are nonisolated and cannot see main-actor state.
        var pairedProbe: LiveAudioPairedProbe?
        #endif
        /// The session's loop (step 4d). Every timebase write after the hold goes through it; the
        /// mirror hands it the target line on every evaluation.
        var steering: LiveAudioResampleSteering?
        /// The session's SR line (step 4e-2, §2.6). Non-nil only where audio and video are separate
        /// RTP streams; nil — not a neutral object — on SRT and NDI.
        var srFit: SenderReportLineFit?
        /// The offset and slope the last evaluation applied: `cushion` and 0 without a fit. The
        /// offset is what `liveAudioDrift` adds back, as it used to add the constant cushion.
        var appliedOffset: Double = 0
        var appliedSlope: Double = 0
        /// LiveClock's picture-buffer error at the latest mapping (for the WHEP level hold's
        /// settled-reference rule, §18.20); nil until LiveClock has a depth reading.
        var liveClockBufferError: Double?
        var changes = 0
        var pushes = 0
        /// Heartbeat evaluations — `onMappingTick`, the mapping re-stated at the control cadence
        /// whether or not it changed. COUNTED SEPARATELY FROM `changes` ON PURPOSE: the ratio the
        /// stats line exists to produce is change→push, and folding ~10 ticks/second into `changes`
        /// would destroy exactly the number that diagnosed the dead band. Kept apart, the same line
        /// now reads the starvation directly — `1 change + 98 ticks` is the failure, stated.
        var ticks = 0
        var lastStatsHost: Double = 0

        // ── THE FIRST-ANCHOR GATE (docs/AUDIO_RESAMPLER_DESIGN.md §2.7, step 4b) ─────────────
        //
        // `mirrored` stays false, and the synchronizer at rate 0, until the gate opens: at the
        // clock's first presentation, and on a transport that carries RTCP, also at the first audio
        // Sender Report — the later of the two. Keyed on the clock's event and on the SR's
        // presence, never on which transport or server it is.
        /// Host time `beginLiveAudio` opened the session: the origin every startup figure is from.
        var sessionHost: Double = 0
        /// Host time the first mapping arrived — where the pre-4b code anchored.
        var firstMappingHost: Double?
        /// Host time of the clock's first presentation, once `liveAudioPresented` has run.
        var presentedHost: Double?
        /// The session's audio is RTP, so RFC 3550 §6.4.1 requires Sender Reports of its sender.
        var awaitsSenderReport = false
        /// Host time of the first SR PAIR — an audio and a video SR, and so the first line (4e-2).
        var senderReportHost: Double?
        /// Set when the gate opened without one — the deviation is logged once.
        var senderReportAbandoned = false
        /// The newest mapping seen while held, so an SR that arrives after the presentation can
        /// anchor at once instead of waiting for the next heartbeat.
        var heldMapping: LiveClock.Mapping?
        /// Mirror evaluations suppressed by the gate — reported on the first-anchor line.
        var heldEvaluations = 0
    }

    // ── THE BACK-OUT SWITCH (step 4d): PIN THE RATIO AT 1.0, i.e. STEP 3 ─────────────────────────
    //
    // Process-wide, default OFF (the loop runs). Set only by the app, under `#if DEBUG` — a launch
    // argument or Debug ▸ Resampler Ratio — so Release cannot reach it. Read once per session in
    // `beginLiveAudio`. Pinned restores step 3 exactly: ratio 1.0, controller idle, coarse branch
    // off, and the two 10 ms position branches (the mirror's, and NDI's re-anchor) back on.
    private nonisolated static let ratioPinLock = NSLock()
    private nonisolated(unsafe) static var ratioPinned = false

    public nonisolated static var liveAudioRatioPinned: Bool {
        ratioPinLock.lock(); defer { ratioPinLock.unlock() }
        return ratioPinned
    }

    /// Takes effect at the next `beginLiveAudio`.
    public nonisolated static func setLiveAudioRatioPinned(_ pinned: Bool) {
        ratioPinLock.lock(); ratioPinned = pinned; ratioPinLock.unlock()
        NSLog("[RESAMPLE] ratio %@ from the next connect (debug switch)",
              pinned ? "PINNED at 1.0 — step 3 behavior" : "on the LOOP — step 4")
    }

    /// Whether the CURRENT session runs pinned. NDI asks this to decide whether its own 10 ms
    /// re-anchor is live (pinned) or retired into the coarse branch (loop).
    public nonisolated var liveAudioSessionPinsRatio: Bool {
        mirror.lock.lock(); defer { mirror.lock.unlock() }
        return mirror.steering?.mode == .pinned
    }

    /// How long past the first presentation audio waits for the first SR PAIR (an audio and a video
    /// Sender Report) before anchoring at offset 0 and logging which stream is missing.
    ///
    /// ── RE-DERIVED AT STEP 4e-2, NOW THAT THE GATE NEEDS BOTH STREAMS: 1.5 s (was 2 s) ─────────
    ///
    /// Measured, eight WHEP connects on two servers (steps 4b, 4d, 4e-1 and the SR probe runs):
    ///   * both servers send SRs on both streams at exactly 1.0 per second;
    ///   * the first pair was computable +27 … +37 ms after the session opened on MediaMTX and
    ///     +1106 … +1108 ms on Cloudflare, which sends both SRs in one compound packet;
    ///   * against the first presentation, the latest first SR was +23 ms (Cloudflare, warm connect,
    ///     step 4b); every other connect had its pair BEFORE the picture.
    /// A sender at a 1.0 s interval that RFC 3550 §6.3.1 randomises over [0.5, 1.5] reports within
    /// 1.5 s of starting a stream, and each stream started ≥ 0.29 s before the first presentation
    /// (the startup fill). Waiting for BOTH does not lengthen that — the two run in parallel. So
    /// 1.5 s covers a first report a full randomised interval late even had the stream started at the
    /// presentation, which is 65× the latest measured.
    ///
    /// ⚠️ STILL A BOUND ON SILENCE, AND IT STILL CANNOT TELL "NEVER" FROM "SLOW": a compliant sender
    /// at the 5 s minimum interval may take up to 7.5 s. Missing the bound costs little now: audio
    /// starts at offset 0, and the late pair starts the fit — the target moves by the first Δ, which
    /// the loop absorbs as error, or the coarse step branch takes as one splice if it is > 50 ms.
    private nonisolated static let senderReportWaitSeconds = 1.5

    /// EMA time constant for the mirrored rate, in seconds.
    ///
    /// ⚠️ SINCE RESAMPLER STEP 3 THIS EMA REACHES NOTHING BUT LOG LINES — the mirror's 10 s stats
    /// line and the paired probe's comparison figure (§2.2 keeps it as that). Nothing pushes it as a
    /// rate and nothing feeds it to the ratio. The derivations below, here and on the ramp
    /// constants, are why it was chosen when it WAS the rate pushed to the renderer; they are kept
    /// as the provenance of the logged figure, not as a live constraint on audio pitch.
    ///
    /// ⚠️ CHOSEN FROM THE MEASURED SENDER CLOCK, NOT PICKED FOR FEEL. `[WHEP-DRIFT]` puts the real
    /// sender/receiver ratio at σ = 0.021%, |err| max 0.042% — a total spread of **1.1 cents**. The
    /// control loop meanwhile swings the full ±0.5% rail, **17.3 cents peak-to-peak**, at up to
    /// `controlHz` = 10 Hz. So ~94% of the rate signal is buffer-depth correction, not clock
    /// tracking, and for audio that correction IS varispeed — a 17-cent warble at 10 Hz.
    ///
    /// 30 s sits between the two timescales by a wide margin in both directions: it is 300× the
    /// P-loop's 0.1 s update interval and ~30× the ~1 s depth wobble, so depth transients are
    /// attenuated to nothing; while a genuine sender offset is very nearly a constant, so it is
    /// still tracked to within a few percent of its value inside a minute.
    nonisolated private static let liveAudioRateTau = 30.0

    /// ── STARTUP CONVERGENCE: A SHORT TIME CONSTANT THAT RAMPS TO THE STEADY-STATE ONE ────────
    ///
    /// THE DEFECT THIS FIXES: the EMA starts with no history. It is seeded at 1.0 while the clock
    /// is typically already railed near 1.004 (44.6% of samples sit at a rail), so the mirrored
    /// rate lags reality by ~0.4% and position error accrues at ~4 ms/s until it trips the position
    /// tolerance. Measured over a 13-minute run: every excursion above 30 ms fell in the first 27
    /// seconds, as a monotonic ramp followed by a correction. Steady state was fine — middle and
    /// last thirds ran mean +3.5 ms, σ 3.2 ms, range −5.4…+11.3 ms.
    ///
    /// ⚠️ WHY NOT SEED FROM THE CLOCK'S RATE AT ANCHOR (the obvious one-liner): at anchor time the
    /// clock is most often AT A RAIL, so seeding from that single instantaneous sample seeds the
    /// filter with the very excursion it exists to reject — trading a 4 ms/s ramp for a τ-long
    /// unwind of a 0.5% bias. Averaging quickly beats copying one sample.
    ///
    /// τ is therefore ramped linearly from `liveAudioRateTauFast` to `liveAudioRateTau` over
    /// `liveAudioRateRamp` seconds of session time.
    ///
    /// ⚠️ THE STEADY STATE CANNOT REGRESS, AND THAT IS BY CONSTRUCTION RATHER THAN BY MEASUREMENT:
    /// once elapsed ≥ `liveAudioRateRamp`, τ is exactly `liveAudioRateTau` and the filter is
    /// bit-identical to the one that produced those numbers. The ramp is unreachable after 10 s,
    /// so it can only affect the window where the excursions actually were.

    /// 2 s ≈ 20 P-loop updates at `controlHz` — enough to average out per-tick noise, short enough
    /// that the EMA is within ~5% of the true rate by 3τ ≈ 6 s.
    nonisolated private static let liveAudioRateTauFast = 2.0

    /// 10 s. All measured excursions >30 ms were inside the first 27 s, so full smoothing is in
    /// place well before the steady-state regime the constraint protects begins.
    nonisolated private static let liveAudioRateRamp = 10.0

    /// ⚠️ PART OF THE PINNED BACK-OUT SWITCH (Debug ▸ Resampler Ratio), AND NOTHING ELSE READS IT.
    ///
    /// Step 3's position branch: with the ratio pinned at 1.0 nothing else corrects position, so a
    /// pinned session re-anchors the timebase when the clock's line has moved this far from the
    /// last push. The loop has no position branch at all (step 4d: the steering's coarse branch took
    /// its job, on content time). Step 7 removed the product gate this value used to belong to
    /// (`liveAudioPositionTolerance`, beside `liveAudioRateThreshold`, whose reader went at step 3);
    /// the value lives on here only so the back-out switch still behaves exactly as step 3 did. It
    /// goes with the switch in the pre-ship pass.
    private nonisolated static let pinnedPositionBranchTolerance = 0.010
    private let mirror = LiveAudioMirrorState()

    #if DEBUG || MANIFOLD_TELEMETRY
    /// The renderer-path probe for the CURRENT live session, or nil when telemetry is off.
    /// Retired in `endLiveAudio` and replaced in `beginLiveAudio`.
    private var liveAudioProbe: LiveAudioRendererProbe?

    /// ⚠️ A SECOND HANDLE, ON `mirror`, BECAUSE THE RATE SETS HAPPEN OFF THE MAIN ACTOR.
    /// `mirrorLiveAudio` and `anchorLiveAudio` are `nonisolated` and run on the transport's thread
    /// or the display tick; `liveAudioProbe` above is main-actor state and cannot be read from
    /// there. `LiveAudioMirrorState` exists for exactly this reason and already carries the lock
    /// those functions take, so the handle lives there rather than behind a second lock that would
    /// have to be ordered against the first.
    private nonisolated var liveAudioProbeForRateLog: LiveAudioRendererProbe? {
        mirror.lock.lock(); defer { mirror.lock.unlock() }
        return mirror.probe
    }
    private nonisolated func setProbeForRateLog(_ p: LiveAudioRendererProbe?) {
        mirror.lock.lock(); mirror.probe = p; mirror.lock.unlock()
    }

    /// Step 2's paired probe for the current session. Same two-handle arrangement, same reason.
    private var liveAudioPairedProbe: LiveAudioPairedProbe?
    private nonisolated var pairedProbeForReference: LiveAudioPairedProbe? {
        mirror.lock.lock(); defer { mirror.lock.unlock() }
        return mirror.pairedProbe
    }
    private nonisolated func setPairedProbe(_ p: LiveAudioPairedProbe?) {
        mirror.lock.lock(); mirror.pairedProbe = p; mirror.lock.unlock()
    }
    #endif

    /// Hand `LiveClock`'s mapping, minus the cushion or the SR line, to the resampler's loop as its
    /// target, and take the session's one timebase write at the first anchor.
    ///
    /// ⚠️ SINCE RESAMPLER STEP 3 THIS NO LONGER MOVES THE TIMEBASE TO FOLLOW THE CLOCK. It used to:
    /// `LiveClock` rewrites its mapping from seven places and slews `rate` within ±0.5%, a timebase
    /// pinned once at 1.0 followed none of it (190 ms in 3–4 minutes), and re-anchoring on every
    /// mapping was the fix — at one ~50 ms mute per write (§11.11). Now the timebase is written
    /// once, and the audio follows the clock through the resampler's ratio and splices, steered per
    /// buffer against the line this function supplies (`LiveAudioResampleSteering`).
    ///
    /// ⚠️ THE CUSHION GOES ON THE HOST ANCHOR, NOT THE MEDIA STAMPS. Video's anchor is pinned
    /// `startupDepth` into the future (`registerFrame`), and the loop then holds the buffer at
    /// `targetDepth`, so a video frame is presented `targetDepth` after it arrives. Audio stamps
    /// carry sender-timeline values with no such offset. Subtracting the cushion HERE gives audio
    /// the same lead without touching the timestamps, so the two paths' PTS values stay directly
    /// comparable when someone photographs them side by side.
    ///
    /// `nil` means un-anchored (`reset()`): hold the renderer rather than guess.
    ///
    /// NONISOLATED because it is called from `LiveClock`'s callback, which fires on whichever
    /// thread changed the mapping. `AVSampleBufferRenderSynchronizer` handles its own
    /// thread-safety for `setRate` — the same rationale as `currentSyncTime()` above.
    /// ⚠️ `tick` MARKS A HEARTBEAT RATHER THAN A PUBLICATION, AND IT AFFECTS NOTHING BUT COUNTERS.
    /// `LiveClock.onMappingTick` delivers the same mapping re-expressed at the current instant (a
    /// different point on the same line, same slope), so every decision below is deliberately
    /// identical for both. The flag exists so the stats line can keep reporting change→push, which
    /// is the ratio that diagnosed the dead band and would be destroyed by folding ticks into it.
    ///
    /// ⚠️ THE HEARTBEAT IS STILL LOAD-BEARING, FOR A NARROWER REASON THAN IT WAS INSTALLED FOR. The
    /// loop no longer depends on this function being called — it evaluates per audio buffer. What
    /// does run only in here: WHEP's SR-line offset reaching the loop's target, and the first-anchor
    /// gate's two time fallbacks (and, on the pinned back-out switch, step 3's position branch).
    /// A settled or railed clock publishes nothing, so without the tick those stop. The full
    /// re-derivation is at `LiveClock.onMappingTick`. Do not "optimise" the tick path away on the
    /// grounds that the mapping has not changed.
    public nonisolated func mirrorLiveAudio(_ mapping: LiveClock.Mapping?, tick: Bool = false) {
        mirrorLiveAudio(mapping, origin: tick ? .heartbeat : .change)
    }

    /// What delivered a mirror evaluation. `.gate` is the first-anchor gate opening on an event
    /// (the first presentation, or the first Sender Report) — neither a mapping change nor a tick,
    /// so it is counted as neither.
    private enum MirrorOrigin { case change, heartbeat, gate }

    /// The clock's first presentation (`LiveClock.onFirstPresentation`). Opens the first-anchor
    /// gate's presentation half and, if nothing else is awaited, anchors NOW on the mapping the
    /// picture started on rather than at the next heartbeat. §2.7, step 4b.
    ///
    /// ⚠️ RELIES ON THE SESSION BEING OPEN BEFORE THE PICTURE PRESENTS, which both mirrored
    /// transports guarantee: SRT opens it at `activate`, WHEP when the answer is applied, and both
    /// precede any media. A presentation that arrived with no session open is dropped here, and the
    /// gate's presentation fallback (`presentationWaitSeconds`) is what keeps that from being
    /// silent audio.
    public nonisolated func liveAudioPresented(_ mapping: LiveClock.Mapping) {
        mirror.lock.lock()
        guard mirror.active, mirror.presentedHost == nil else { mirror.lock.unlock(); return }
        mirror.presentedHost = CACurrentMediaTime()
        mirror.lock.unlock()
        mirrorLiveAudio(mapping, origin: .gate)
    }

    /// A discontinuous move of the picture's timeline (`LiveClock.onPositionJump`): snap, freeze
    /// guard, queue-full, target step, startup realign. Put on record for the splice it causes
    /// (step 5, §2.4). Any thread; the clock calls it BEFORE publishing the moved mapping, which
    /// is what lets the match look only backwards. No session open → dropped.
    public nonisolated func liveAudioPositionJump(_ jump: LiveClock.PositionJump) {
        // A startup realign precedes the first presentation, so precedes the session's first anchor
        // (§2.7): it cannot cause a splice, and on record it could only be mis-matched to one.
        guard jump.kind != .startupRealign else { return }
        mirror.lock.lock()
        let steering = mirror.steering
        mirror.lock.unlock()
        steering?.noteEvent(jump.kind.rawValue, host: jump.host, jumped: jump.jumped,
                            detail: jump.detail)
        // The WHEP level hold's session-start reference moves with a deliberate line move (§18.20).
        mirror.lock.lock()
        let fit = mirror.srFit
        mirror.lock.unlock()
        fit?.noteLineJump(jump.jumped)
    }

    /// One RTCP Sender Report, audio or video, already matched to its stream by SSRC. Network
    /// thread, every SR. `audioOrigin` / `videoOrigin` are the raw RTP timestamps the receivers
    /// rebase to zero (T_a0 / T_v0), once the bridge has seen them. Dropped when the session has no
    /// fit — which is every session whose audio is not RTP.
    public nonisolated func liveAudioSenderReport(isAudio: Bool, ntp: UInt64, rtp: UInt32,
                                                  audioOrigin: UInt32?, videoOrigin: UInt32?) {
        mirror.lock.lock()
        let fit = mirror.active ? mirror.srFit : nil
        mirror.lock.unlock()
        fit?.noteSenderReport(isAudio ? .audio : .video, ntp: ntp, rtp: rtp,
                              audioOrigin: audioOrigin, videoOrigin: videoOrigin)
    }

    /// One second's least-delayed packet on a track, for the fit's check of the reports (`ArrivalLine`). Network thread.
    public nonisolated func liveAudioEarliestPacket(isAudio: Bool, rtp: UInt32, host: Double) {
        mirror.lock.lock()
        let fit = mirror.active ? mirror.srFit : nil
        mirror.lock.unlock()
        fit?.noteArrival(isAudio ? .audio : .video, rtp: rtp, host: host)
    }

    /// The negotiated answer, for the fit's CNAME note (§2.6 decision b). Logged once; never gates.
    public nonisolated func liveAudioAnswerSDP(_ sdp: String) {
        mirror.lock.lock()
        let fit = mirror.active ? mirror.srFit : nil
        mirror.lock.unlock()
        guard let fit else { return }
        let names = SenderReportLineFit.sdpCNAMEs(sdp)
        fit.noteSDPCNAMEs(audio: names.audio, video: names.video)
    }

    /// The session's first SR pair made the first line (the fit's `onFirstLine`, network thread,
    /// once). Opens the gate's SR half; if the picture has already presented, anchors now on the
    /// newest held mapping (a point on the same line the clock is using — the heartbeat's argument).
    private nonisolated func liveAudioSenderReportPair() {
        mirror.lock.lock()
        guard mirror.active, mirror.senderReportHost == nil else { mirror.lock.unlock(); return }
        let now = CACurrentMediaTime()
        mirror.senderReportHost = now
        let pending = (!mirror.mirrored && mirror.presentedHost != nil) ? mirror.heldMapping : nil
        let late = mirror.senderReportAbandoned
        let sinceSession = now - mirror.sessionHost
        let tag = "[\(mirror.path.rawValue)-AUDIO]"
        let steering = mirror.steering
        mirror.lock.unlock()
        if late {
            // The one SR event that moves the target by more than a re-levelling: on record for the
            // splice it may cause (step 5).
            steering?.noteEvent("late SR pair", host: now, jumped: nil,
                                detail: String(format: "first SR pair +%.0f ms after the session "
                                               + "opened, after the gate fell back to offset 0",
                                               sinceSession * 1000))
            NSLog("%@ first SR PAIR arrived LATE, +%.0f ms after the session opened — after the gate "
                + "gave up on it. The sender is slow rather than absent. The SR line applies from the "
                + "next evaluation: the target moves by the first offset, absorbed by the loop as "
                + "error (or one splice if > 50 ms).", tag, sinceSession * 1000)
        }
        if let pending { mirrorLiveAudio(pending, origin: .gate) }
    }

    /// Bound on waiting for a first presentation once a mapping exists. The picture presents within
    /// the startup fill (0.4 s target) plus a frame; five seconds without one is a video path that
    /// is not presenting at all, and holding audio hostage to it would turn a video fault into
    /// silence as well. Anchors on the first-mapping rule (pre-4b behaviour) and says so.
    private nonisolated static let presentationWaitSeconds = 5.0

    /// The gate's decision. Call under `mirror.lock`.
    private nonisolated func firstAnchorGateLocked(now: Double)
        -> (open: Bool, withoutPresentation: Bool, withoutSenderReport: Bool) {
        guard let presented = mirror.presentedHost else {
            let waited = mirror.firstMappingHost.map { now - $0 } ?? 0
            return (waited >= Self.presentationWaitSeconds, true, false)
        }
        guard mirror.awaitsSenderReport, mirror.senderReportHost == nil else { return (true, false, false) }
        return (now - presented >= Self.senderReportWaitSeconds, false, true)
    }

    private nonisolated func mirrorLiveAudio(_ mapping: LiveClock.Mapping?, origin: MirrorOrigin) {
        let tick = origin == .heartbeat
        mirror.lock.lock()
        let active = mirror.active
        let cushion = mirror.cushion
        let wasMirrored = mirror.mirrored
        // The transport's own tag — read under the same lock as everything else this session owns.
        let tag = "[\(mirror.path.rawValue)-AUDIO]"
        let steering = mirror.steering
        let srFit = mirror.srFit
        // ⚠️ `mirrored` IS NO LONGER SET HERE ON THE FIRST MAPPING. It means "the first anchor has
        // been pushed", and since step 4b that waits for the gate below; it is set where the push
        // is decided. An un-anchor (`nil`, the clock's `reset()`) re-arms the gate for its stream.
        if mapping == nil {
            mirror.mirrored = false
            mirror.presentedHost = nil; mirror.firstMappingHost = nil; mirror.heldMapping = nil
        }
        mirror.lock.unlock()
        guard active else { return }

        guard let m = mapping,
              m.senderPTS.isFinite, m.hostTime.isFinite, m.rate.isFinite, m.rate > 0 else {
            // Un-anchored, or a mapping we cannot represent. Holding is correct: video is not
            // presenting either, and a guessed timebase is what produced the -inf failure before.
            #if DEBUG || MANIFOLD_TELEMETRY
            liveAudioProbeForRateLog?.recordRateSet(rate: 0, mediaTime: .nan,
                                                    origin: "mirrorLiveAudio (un-anchored hold)")
            #endif
            steering?.hold()
            synchronizer.rate = 0
            return
        }
        // ── THE TARGET LINE ───────────────────────────────────────────────────────────────
        //
        // (This block used to be "anchor faithfully, rate slowly": position pushed exactly, the
        // rate smoothed and throttled. Step 3 stopped the rate pushes and step 4d the position
        // pushes; the loop now does both jobs on content time, and this only supplies its line.)
        // `cushion` = how far behind `senderPTS` the CALLER stamps its audio (see `beginLiveAudio`),
        // NOT the clock's buffer depth. This puts the timebase on the caller's PTS axis.
        //
        // ── STEP 4e-2: ON RTP A/V THE OFFSET IS THE SR LINE, NOT A CONSTANT (§2.6) ─────────────────
        // `offset(senderPTS)` takes `cushion`'s slot with its sign convention, and the line's slope
        // enters the REFERENCE RATE as rate·(1 − b) — never the ratio. The sign is derived at
        // `SenderReportLineFit.reference`. Evaluated outside the mirror lock: the fit has its own.
        // No line yet (before the first pair, or the gate's fallback) → the constant, 0 on WHEP.
        // An updated line reaches the loop as a moved target, i.e. ordinary error — never a write.
        let fitted = srFit?.evaluate(atVideoTime: m.senderPTS)
        let offset = fitted?.offset ?? cushion
        let slope = fitted?.slope ?? 0
        let reference = SenderReportLineFit.reference(videoMedia: m.senderPTS, rate: m.rate,
                                                      offset: offset, slope: slope)
        let target = reference.media

        mirror.lock.lock()
        mirror.appliedOffset = offset; mirror.appliedSlope = slope
        mirror.liveClockBufferError = m.bufferError
        // ⚠️ THE `min(1.0, …)` CLAMP IS KEPT, AND IT IS NO LONGER LOAD-BEARING IN THE CASE THAT
        // MADE IT VISIBLE. With the heartbeat feeding this at `controlHz`, `dt` is ~0.1 s and the
        // clamp never binds — the pathology it was caught in (a 25 s gap advancing a τ=30 s filter
        // as though one second had passed, so `smoothedRate` never converged and the drift restarted
        // at the same slope after every correction) is now unreachable, because the gap is.
        //
        // IT STAYS BECAUSE IT GUARDS A DIFFERENT GAP. Evaluation can still pause for reasons that
        // are not this defect: the display link stalls, the app is suspended, a source reconnects.
        // Without the clamp a 60 s hole gives `alpha = 1 - exp(-2) = 0.86`, which effectively SNAPS
        // `smoothedRate` to whatever single instantaneous rate the clock happened to be carrying on
        // the first evaluation after the hole — most likely a rail, since 44.6% of samples sit at
        // one. That is precisely the "seed from one sample" mistake the τ-ramp note above rejects,
        // arriving by a different door. The clamp bounds one evaluation's authority over the filter,
        // which is worth having whether or not gaps are expected.
        let dt = mirror.haveSmoothed ? max(0.0, min(1.0, m.hostTime - mirror.lastHost)) : 0.0
        if mirror.haveSmoothed {
            // dt-based EMA so the constant means seconds, not "per callback" — the callback rate
            // varies with what the control loop is doing and must not change the filter.
            let elapsed = m.hostTime - mirror.firstHost
            let ramp = min(1.0, max(0.0, elapsed / Self.liveAudioRateRamp))
            let tau = Self.liveAudioRateTauFast
                    + (Self.liveAudioRateTau - Self.liveAudioRateTauFast) * ramp
            let alpha = 1.0 - exp(-dt / tau)
            mirror.smoothedRate += alpha * (m.rate - mirror.smoothedRate)
        } else {
            mirror.smoothedRate = m.rate
            mirror.haveSmoothed = true
            mirror.firstHost = m.hostTime
        }
        mirror.lastHost = m.hostTime
        switch origin {
        case .heartbeat: mirror.ticks += 1
        case .change: mirror.changes += 1
        case .gate: break
        }

        // ── THE FIRST-ANCHOR GATE (§2.7, step 4b) ─────────────────────────────────────────────
        //
        // The session's one rate write waits for the clock's FIRST PRESENTATION — when §10.10's
        // realign window closes — and, where the audio is RTP, for its first Sender Report too.
        // Anchoring on the first mapping put the mirror on a line the startup realigns then moved
        // by 68–110 ms, and each move reached the renderer as a position write (§11.4 note 2).
        //
        // While held, the synchronizer stays at rate 0 and enqueued audio waits in the renderer;
        // at the anchor, `setRate(1.0, time: target)` starts it at the target and the renderer
        // discards what is already late. Everything above (the EMA) runs as before.
        var gateNote: (withoutPresentation: Bool, withoutSenderReport: Bool)?
        var gateTimes: (session: Double, firstMapping: Double?, presented: Double?,
                        senderReport: Double?, held: Int, awaitsSR: Bool)?
        if !wasMirrored {
            let now = CACurrentMediaTime()
            if mirror.firstMappingHost == nil { mirror.firstMappingHost = now }
            let gate = firstAnchorGateLocked(now: now)
            guard gate.open else {
                mirror.heldMapping = m
                mirror.heldEvaluations += 1
                mirror.lock.unlock()
                return
            }
            mirror.mirrored = true
            gateNote = (gate.withoutPresentation, gate.withoutSenderReport)
            if gate.withoutSenderReport { mirror.senderReportAbandoned = true }
            gateTimes = (mirror.sessionHost, mirror.firstMappingHost, mirror.presentedHost,
                         mirror.senderReportHost, mirror.heldEvaluations, mirror.awaitsSenderReport)
        }

        // ── STEP 4d: THE LOOP HOLDS POSITION; THE MIRROR ONLY ANCHORS AND FEEDS IT THE LINE ─────
        //
        // `AVSampleBufferAudioRenderer` mutes for ~50 ms on EVERY rate write (docs/
        // LIVECLOCK_AUDIO_MIRROR_FINDINGS.md §11.11). Since step 3 the synchronizer runs at exactly
        // 1.0 from the first anchor; since step 4d the resampler's ratio carries the correction,
        // steered per buffer on CONTENT time against the line handed to it below (§2.1, §2.2).
        //
        // ⚠️ THE 10 ms POSITION BRANCH IS OFF ON THE LOOP. It compared this open-loop `predicted`
        // with the mapping, and under a working loop the timebase drifts from the target BY DESIGN
        // (§2.1): it would fire on a correct loop. Its job — snaps, freeze guard, re-anchors — is
        // now the steering's coarse branch (§2.4: 250 ms level, 50 ms step, on content time), which
        // sees them as a moved line. It survives only behind the pinned (step 3) back-out switch.
        //
        // Every timebase write is at rate 1.0 (step 3), so `predicted` advances at exactly 1.0 from
        // the last push, and on the pinned path `positionError` is the accumulated divergence of
        // the clock's line from a unity line — step 3's quantity.
        let pinned = steering?.mode == .pinned
        let predicted = mirror.pushedMedia + (m.hostTime - mirror.pushedHost)
        let positionError = wasMirrored ? abs(target - predicted) : .infinity
        let tolerance = Self.pinnedPositionBranchTolerance
        let shouldPush = !wasMirrored || (pinned && positionError > tolerance)
        let smoothedNow = mirror.smoothedRate
        if shouldPush {
            mirror.pushedMedia = target
            mirror.pushedHost = m.hostTime
            mirror.pushes += 1
        }
        let changes = mirror.changes, pushes = mirror.pushes, ticks = mirror.ticks
        let statsDue = m.hostTime - mirror.lastStatsHost >= 10.0
        if statsDue { mirror.lastStatsHost = m.hostTime }
        mirror.lock.unlock()

        #if DEBUG || MANIFOLD_TELEMETRY
        // ── STEP 2's REFERENCE LINE, PUSHED RATHER THAN PULLED ────────────────────────────
        //
        // §2.1's target is `senderPTS + (t1 - hostTime) * rate - cushion`, which is exactly
        // (`target`, `m.hostTime`, `m.rate`) evaluated at t1. Handing it to the probe means the
        // audio thread never calls `LiveClock.now()` and so never waits behind the 10 Hz video
        // control loop for a measurement.
        //
        // ⚠️ `m.rate` FOR THE TARGET, `smoothedNow` ALONGSIDE IT, AND THE PAIR IS THE POINT.
        // `m.rate` is what the clock currently believes and is what §2.1's formula asks for.
        // `smoothedNow` was what the mirror would PUSH, and the step-2 candidate for the ratio's
        // feed-forward; since step 4 it reaches neither and is a logged comparison figure only
        // (§2.2). The first smoke run showed why both were logged: the instantaneous rate swung
        // ±3400 ppm across 80 s, which swamped a per-window fit of `err` and would have been read as
        // a clock ratio.
        //
        // AFTER the unlock, not before: `noteReference` takes the probe's own lock, and nesting
        // it inside the mirror's would create a second lock order for no benefit. Before the
        // `shouldPush` gate, because the reference describes where the audio should be — true on
        // every mapping whether or not this one produces a `setRate`.
        // Less O (§19.1): this drift figure stays blind to the audio offset, as `liveAudioDrift` does.
        pairedProbeForReference?.noteReference(media: target - (steering?.userOffsetSeconds ?? 0),
                                               host: m.hostTime,
                                               rate: reference.rate, smoothed: smoothedNow)
        #endif
        // The loop's target line (§2.8): the mapping minus the offset, on every evaluation, at the
        // mapping's rate times (1 − SR slope). A snap or re-anchor moves it, and the steering sees
        // that as a step (§2.4). `pictureLate` is how far the picture is behind that line (0 on a
        // healthy stream): the starvation recovery tracks a late picture rather than the line.
        steering?.setReference(media: target, host: m.hostTime, rate: reference.rate,
                               pictureLate: m.pictureLate)
        // The same line, to the SDI read: the card plays by the picture's own time, so it needs the offset and
        // not the target. Only where there is a fit; SRT and NDI stamp both on one timeline.
        if srFit != nil { audioTap.setLiveReadLine(offset: offset, slope: slope, atTime: m.senderPTS) }

        // ⚠️ EMITTED BEFORE THE PUSH GUARD, AND THAT ORDERING IS THE WHOLE POINT OF THIS LINE.
        // It used to sit after `guard shouldPush`, while `lastStatsHost` was advanced before it —
        // so a 10 s window that came due without a push consumed the window and printed nothing.
        // The effect was to report only the windows that happened to end in a push, which made the
        // change→call ratio — the one number this line exists to produce — read far too low: two
        // lines in 67 s claiming 3 mapping changes, against 37 rate changes visible in the 1 Hz
        // [LIVECLOCK] series over the same run. A throttle that reports only when the throttled
        // thing fires cannot measure what it is throttling.
        if statsDue {
            NSLog("%@ mirror — %d mapping change(s) + %d heartbeat tick(s) → %d setRate call(s) "
                + "· smoothedRate=%.5f · clockRate=%.5f · posErr=%.1f ms%@%@",
                  tag, changes, ticks, pushes, smoothedNow, m.rate,
                  positionError.isFinite && pinned ? positionError * 1000 : .nan,
                  pinned ? (shouldPush ? "" : " · (no push this window)")
                         : " · LOOP: posErr not used — the steering line carries the error",
                  srFit == nil ? "" : String(format: " · line %+.3f ms, on SDI %@", offset * 1000,
                                             audioTap.servedLiveReadLine.map { String(format: "%+.3f ms", $0 * 1000) } ?? "not read"))
        }

        guard shouldPush else { return }
        // Through the steering, the session's one writer: it places the timebase on content time,
        // counts the write, and logs its origin to the rate probe. The first anchor is the
        // session's rate write (rate 0 → 1.0); a later one is the pinned position branch, or the
        // gate re-opening after a clock reset (`mapping == nil` re-arms it).
        steering?.anchor(media: target, host: m.hostTime, rate: reference.rate,
                         reason: !wasMirrored ? "anchor after a clock reset"
                             : String(format: "pinned position branch, %@, err %.1f ms",
                                      tick ? "heartbeat" : "mapping change",
                                      positionError * 1000))
        if !wasMirrored {
            NSLog("%@ timebase MIRRORED — first anchor: senderPTS=%.3fs host=%.3fs "
                + "clockRate=%.5f → synchronizer rate %.1f for the session; %@ offset=%+.3f ms (%@), "
                + "slope %+.2f ppm → timebase=%.3fs",
                  tag, m.senderPTS, m.hostTime, m.rate, 1.0,
                  pinned ? String(format: "PINNED (step 3): position branch at %.0f ms.",
                                  tolerance * 1000)
                         : "LOOP (step 4d): no position branch, coarse branch in the steering.",
                  offset * 1000,
                  srFit == nil ? "the transport's constant cushion"
                      : fitted == nil ? "NO SR LINE — offset 0 until the first pair"
                      : "the SR line", slope * 1e6, target)
            if let g = gateTimes {
                // ── STEP 4b's STARTUP LINE ─────────────────────────────────────────────────────
                // Every time is ms after `beginLiveAudio`. `+added` is what the gate cost against
                // the pre-4b rule (anchor at the first mapping); `after picture` is the audio-start
                // delay the picture sees. Same line on every mirrored transport, so SRT's reads as
                // the no-regression check.
                let now = CACurrentMediaTime()
                func ms(_ h: Double?) -> String {
                    h.map { String(format: "+%.0f", ($0 - g.session) * 1000) } ?? "—"
                }
                let srText: String = g.awaitsSR
                    ? (g.senderReport != nil ? ms(g.senderReport) : "NONE")
                    : "n/a (no RTCP)"
                NSLog("%@ FIRST-ANCHOR GATE — opened on %@ · first mapping %@ ms · first presentation "
                    + "%@ ms · first SR pair %@ ms · anchor %@ ms · +added %.0f ms vs first mapping · "
                    + "audio after picture %@ ms · %d evaluation(s) held",
                      tag,
                      gateNote?.withoutPresentation == true ? "the PRESENTATION FALLBACK"
                        : gateNote?.withoutSenderReport == true ? "the SR FALLBACK"
                        : origin == .gate ? "the event" : "a mapping evaluation",
                      ms(g.firstMapping), ms(g.presented), srText, ms(now),
                      g.firstMapping.map { (now - $0) * 1000 } ?? .nan,
                      g.presented.map { String(format: "%.0f", (now - $0) * 1000) } ?? "—",
                      g.held)
                if gateNote?.withoutPresentation == true {
                    NSLog("%@ ⚠️ NO FIRST PRESENTATION within %.1f s of the first mapping — the "
                        + "picture is not presenting. Anchored on the first-mapping rule (the "
                        + "pre-4b behavior) rather than hold audio hostage to a video fault.",
                          tag, Self.presentationWaitSeconds)
                }
                if gateNote?.withoutSenderReport == true {
                    NSLog("%@ ⚠️ SENDER DEVIATION: no SR pair within %.1f s of the first presentation "
                        + "— %@. RFC 3550 §6.4.1 requires Sender Reports of every active sender (one "
                        + "that is merely slow is compliant up to 7.5 s, §6.3.1 — this cannot tell the "
                        + "two apart). Anchored at offset 0; a late SR pair starts the fit then. "
                        + "Nothing about the server is special-cased.",
                          tag, Self.senderReportWaitSeconds,
                          srFit?.missingForFirstPair ?? "no fit")
                }
            }
        }
    }

    /// ── THE DIRECT ANCHOR — FOR A TRANSPORT THAT HAS NO `LiveClock` TO MIRROR ────────────────
    ///
    /// Sets the audio timebase to `mediaTime` at `hostTime`, at rate 1.0, unconditionally. It is the
    /// sibling of `mirrorLiveAudio` for a caller that produces no `LiveClock.Mapping` — today, NDI.
    ///
    /// ⚠️ WHY THIS EXISTS RATHER THAN A `public init` ON `LiveClock.Mapping`. NDI owns no LiveClock,
    /// so it has no mapping to mirror. Its target is its own anchor line, `mediaNow − lead` on the
    /// pull clock (docs/AUDIO_RESAMPLER_DESIGN.md §2.8): set here, and then held by the resampler's
    /// loop, which evaluates it per buffer. (The original argument was about the mirror's rate/
    /// position push gate, which could never have re-anchored a transport running at rate 1.0.
    /// That gate is gone — step 7 — and on the loop nothing re-anchors at all.)
    ///
    /// ⚠️ AND IT WOULD HAVE BEEN A LIE ABOUT PROVENANCE. A `LiveClock.Mapping` fabricated by a
    /// transport that owns no `LiveClock` is a value of a type named after a clock that does not
    /// exist for it. The mapping type stays what it says it is.
    ///
    /// ── WHY UNCONDITIONAL ───────────────────────────────────────────────────────────────────
    ///
    /// Every call is a write, by the caller's decision: the first anchor, a Desktop Audio Lead change
    /// (Debug ▸ Desktop Audio Lead, in either mode), and — only with the ratio pinned (the back-out
    /// switch) — NDI's own 10 ms re-anchor. On the loop, with the lead left alone, NDI calls it once
    /// per session and the resampler holds the line from there. **The
    /// policy — how far is too far, how often to look — belongs to the caller; the mechanism
    /// belongs here.** (It used to be contrasted with the mirror's throttled rate pushes; the mirror
    /// pushes no rate since step 3.)
    ///
    /// ⚠️ NOTHING IN WHEP'S OR SRT'S PATH REACHES THIS. They mirror; `mirrorLiveAudio` is unchanged
    /// and does not call this. A transport uses one or the other, never both.
    ///
    /// NONISOLATED for the same reason `mirrorLiveAudio` and `currentSyncTime()` are: the caller is
    /// a pump thread, and `AVSampleBufferRenderSynchronizer` handles its own thread-safety.
    ///
    /// No-op unless a live-audio session is open (`beginLiveAudio`), so a late call from a pump that
    /// is still draining after `endLiveAudio` cannot resurrect the timebase.
    public nonisolated func anchorLiveAudio(mediaTime: Double, hostTime: Double) {
        guard mediaTime.isFinite, hostTime.isFinite else { return }
        mirror.lock.lock()
        let active = mirror.active
        let first = active && !mirror.mirrored
        let tag = "[\(mirror.path.rawValue)-AUDIO]"
        let steering = mirror.steering
        if active {
            // `mirrored` is what `liveAudioDrift` keys its readiness on, so a directly-anchored
            // session reports drift exactly as a mirrored one does.
            mirror.mirrored = true
            // Keep the mirror's own model in step even though nothing reads it on this path: if a
            // mapping ever did arrive for this session, it must not compute `predicted` from a
            // stale anchor that predates every direct push.
            mirror.pushedMedia = mediaTime
            mirror.pushedHost = hostTime
            mirror.pushes += 1
        }
        mirror.lock.unlock()
        guard active else { return }

        #if DEBUG || MANIFOLD_TELEMETRY
        // ⚠️ RATE 1.0, AND THAT IS NOT A PLACEHOLDER — IT IS WHAT MAKES NDI's NUMBER DIFFERENT.
        // This transport has no mapping and no rate to mirror: the timebase is set once and left,
        // so the target advances at exactly mach time. The error the probe then accumulates is the
        // audio device crystal against mach — §5.1's "-7.8 ppm, a property of the output device" —
        // and NOT a sender-vs-receiver figure like SRT's and WHEP's. Do not pool them.
        // `smoothed: 1.0` because there is nothing to smooth: this path never computes a rate.
        // Less O (§19.1), as on the mirrored path: blind to the audio offset.
        pairedProbeForReference?.noteReference(media: mediaTime - (steering?.userOffsetSeconds ?? 0),
                                               host: hostTime, rate: 1.0, smoothed: 1.0)
        #endif
        // Through the steering, the session's one writer (step 4d). The anchor line — `mediaTime`
        // at `hostTime`, rate 1.0 — is also NDI's TARGET line for the loop (§2.8): set here and
        // left, so the error the loop nulls is the device crystal against mach, the +7 ppm.
        steering?.anchor(media: mediaTime, host: hostTime, rate: 1.0,
                         reason: "NDI caller re-anchor")
        if first {
            NSLog("%@ timebase ANCHORED DIRECTLY (no LiveClock) — media=%.3fs at host=%.3fs, "
                + "rate 1.0. %@",
                  tag, mediaTime, hostTime,
                  steering?.mode == .pinned
                    ? "PINNED (step 3): re-anchors from here are the caller's 10 ms closed loop."
                    : "LOOP (step 4d): this line is the steering's target; the caller's 10 ms "
                      + "re-anchor is retired into the coarse branch.")
        }
    }

    /// Everything the live-audio renderer will tell us about its own state, in one atomic-ish read.
    ///
    /// ⚠️ NOTHING HAS EVER READ ANY OF THIS, AND THAT IS THE POINT OF ADDING IT. The live path
    /// (`LiveAudioSink.enqueue`) pushes UNCONDITIONALLY: it consults neither
    /// `isReadyForMoreMediaData` nor `requestMediaDataWhenReady`, and it never looks at `status` or
    /// `error`. The FILE paths all do — `LibavAudioSource`, `FileFrameSource`, `LibavFrameSource`
    /// and `beginAudioReading` every one drive a `requestMediaDataWhenReady` +
    /// `while isReadyForMoreMediaData` pump. So a renderer that has gone `.failed`, or that is
    /// refusing data, is INVISIBLE on the live path and would present as "audio is wrong" with every
    /// counter upstream reading clean.
    ///
    /// `rate` is read from the synchronizer rather than assumed: `anchorLiveAudio` sets 1.0, but
    /// `setRate` is documented to update the rate property synchronously and the TIMEBASE
    /// asynchronously, and `delaysRateChangeUntilHasSufficientMediaData` (default YES) can hold a
    /// rate change until a renderer says it has enough data. Neither has ever been confirmed to
    /// stick.
    ///
    /// NONISOLATED — read from a pump thread, same thread-safety rationale as `currentSyncTime()`.
    public struct LiveAudioRendererState: Sendable {
        public let isReadyForMoreMediaData: Bool
        public let hasSufficientMediaDataForReliablePlaybackStart: Bool
        /// 0 unknown · 1 rendering · 2 failed — `AVQueuedSampleBufferRenderingStatus.rawValue`.
        public let statusRawValue: Int
        public let errorDescription: String?
        public let synchronizerRate: Float
        public let timebaseSeconds: Double
        /// Public so a caller can build the "engine is gone" placeholder rather than making the
        /// whole thing optional at every use site.
        public init(isReadyForMoreMediaData: Bool,
                    hasSufficientMediaDataForReliablePlaybackStart: Bool,
                    statusRawValue: Int, errorDescription: String?,
                    synchronizerRate: Float, timebaseSeconds: Double) {
            self.isReadyForMoreMediaData = isReadyForMoreMediaData
            self.hasSufficientMediaDataForReliablePlaybackStart =
                hasSufficientMediaDataForReliablePlaybackStart
            self.statusRawValue = statusRawValue
            self.errorDescription = errorDescription
            self.synchronizerRate = synchronizerRate
            self.timebaseSeconds = timebaseSeconds
        }

        public var statusLabel: String {
            switch statusRawValue {
            case 0:  return "unknown"
            case 1:  return "rendering"
            case 2:  return "FAILED"
            default: return "status \(statusRawValue)"
            }
        }
    }

    public nonisolated func liveAudioRendererState() -> LiveAudioRendererState {
        LiveAudioRendererState(
            isReadyForMoreMediaData: audioRenderer.isReadyForMoreMediaData,
            hasSufficientMediaDataForReliablePlaybackStart:
                audioRenderer.hasSufficientMediaDataForReliablePlaybackStart,
            statusRawValue: audioRenderer.status.rawValue,
            errorDescription: audioRenderer.error?.localizedDescription,
            synchronizerRate: synchronizer.rate,
            timebaseSeconds: CMTimeGetSeconds(synchronizer.currentTime()))
    }

    /// The live source has established its channel count — publish it so the meters size their bars
    /// from the DECODER rather than growing into shape as audio arrives.
    public func liveAudioEstablished(channels: Int) {
        audioPresence = channels > 0 ? .present(channels: channels) : .unknown
    }

    /// The live source carries no audio at all, established positively (the server declined the
    /// m-section, or the stream has none). Distinct from `.unknown`, which is "not yet".
    public func liveAudioAbsent() {
        audioPresence = .absent
    }

    /// How far the synchronizer's timebase has drifted from the live clock, in seconds. Positive =
    /// audio timebase is AHEAD of the video clock. Nil when no live audio session is running.
    /// ⚠️ THIS GUARDED ON `liveAudioAnchor`, WHICH NOTHING SETS ANY MORE — so it returned nil for
    /// an entire 125 s verification run and printed `timebase−clock=n/a` throughout, which is
    /// precisely the number that was supposed to prove the mirror was holding. `liveAudioAnchor`
    /// was written by `anchorLiveAudio(at:)`; when the mirror replaced that, its only writer went
    /// with it and this guard was left keyed to a field frozen at nil. The mirror's own state is
    /// the correct predicate: it is set exactly when a mapping has actually reached the timebase.
    public func liveAudioDrift(against clockSeconds: Double) -> Double? {
        // Blind to the per-source audio offset O (Robbie, 2026-10-01): O is added back, as the
        // cushion is, so this stays the MIRROR ERROR. While a change is in the renderer's queue
        // (≤ a queue, ~0.2–0.5 s) it reads the step the listener has not heard yet.
        guard let heard = liveAudioHeardMinusClock(against: clockSeconds) else { return nil }
        mirror.lock.lock()
        let o = mirror.steering?.userOffsetSeconds ?? 0
        mirror.lock.unlock()
        return heard + o
    }

    /// The content being HEARD, on the clock's axis, minus the clock: `liveAudioDrift` without O
    /// added back, so a per-source audio offset shows in full (§19.1). The renderer's at-glass
    /// telemetry (`[AV-LAG]`, `[AV-CONTENT]`) reads this — it measures what is heard. Identical to
    /// `liveAudioDrift` while O = 0.
    public func liveAudioHeardMinusClock(against clockSeconds: Double) -> Double? {
        mirror.lock.lock()
        let ready = mirror.active && mirror.mirrored
        mirror.lock.unlock()
        guard ready, clockSeconds.isFinite else { return nil }
        let raw = CMTimeGetSeconds(synchronizer.currentTime())
        guard raw.isFinite else { return nil }
        // ⚠️ ON CONTENT TIME (step 4d, §2.1). Under the loop the raw timebase drifts from the clock
        // BY DESIGN, by exactly the ppm the ratio absorbs; compared raw, this would report the
        // correction as an error. The identity while the ratio is at 1.0.
        let timebase = liveAudioResample?.inputTime(atOutputTime: raw) ?? raw
        // The timebase deliberately runs `cushion` behind the live clock (see `mirrorLiveAudio`),
        // so that offset is removed here. What remains is the MIRROR ERROR — how far the audio
        // timebase has slipped from the mapping it is tracking — which is what this is read for.
        // Reporting the raw difference would show a constant −0.400 s and bury the signal.
        return (timebase + liveAudioCushionValue) - clockSeconds
    }

    /// Calibration's read at a flash (docs/AUDIO_RESAMPLER_DESIGN.md §19.15): the heard −
    /// clock above, together with the line offset it added back, from ONE read of the mirror.
    public struct LiveAudioCalibrationRead: Sendable, Equatable {
        /// `liveAudioHeardMinusClock`'s figure: the audio heard, moved onto the video axis by
        /// `lineOffset`, minus the clock.
        public let heardMinusClock: Double
        /// The offset in the target playback is steering to right now: the SR line on WHEP (`offset`
        /// in `mirrorLiveAudio`, the same value handed to the steering with its reference), the
        /// constant cushion (0) on SRT and NDI.
        public let lineOffset: Double
        public init(heardMinusClock: Double, lineOffset: Double) {
            self.heardMinusClock = heardMinusClock; self.lineOffset = lineOffset
        }
    }

    /// ⚠️ CALIBRATION ONLY. `liveAudioHeardMinusClock` stays as it is for `[AV-LAG]`/`[AV-CONTENT]`.
    ///
    /// Calibration's beeps are on the AUDIO transport's axis, and on WHEP the audio stamped p − offset
    /// is the audio played with picture p. So the heard figure needs the audio heard on that same
    /// axis: heardMinusClock − lineOffset, which is exactly `timebase − clock`. Calibration subtracts
    /// it (`CalibrationMeasurement.addFlash(…, lineOffset:)`); before the fix it used heardMinusClock
    /// alone and read what is heard − offset (§19.15). The offset is read under the same lock as the
    /// readiness, and the timebase once, so both terms are this instant's.
    public func liveAudioCalibrationRead(against clockSeconds: Double) -> LiveAudioCalibrationRead? {
        mirror.lock.lock()
        let ready = mirror.active && mirror.mirrored
        let lineOffset = mirror.appliedOffset
        mirror.lock.unlock()
        guard ready, clockSeconds.isFinite, lineOffset.isFinite else { return nil }
        let raw = CMTimeGetSeconds(synchronizer.currentTime())
        guard raw.isFinite else { return nil }
        let timebase = liveAudioResample?.inputTime(atOutputTime: raw) ?? raw
        return LiveAudioCalibrationRead(heardMinusClock: (timebase + lineOffset) - clockSeconds,
                                        lineOffset: lineOffset)
    }

    // MARK: - The per-source audio offset O (docs/AUDIO_RESAMPLER_DESIGN.md §19.1, stage A)

    /// Set the current live session's audio offset O (seconds, + = heard later). The steering moves
    /// its line and requests one splice (no timebase write); only an accepted value reaches the SDI
    /// read. nil when no live-audio session is open. Any thread.
    @discardableResult
    public nonisolated func setLiveAudioOffset(_ seconds: Double) -> LiveAudioResampleSteering.UserOffsetOutcome? {
        mirror.lock.lock()
        let steering = mirror.active ? mirror.steering : nil
        mirror.lock.unlock()
        guard let steering else { return nil }
        return applyLiveAudioOffset(seconds, steering: steering)
    }

    /// O now for the current live session (0 without one).
    public nonisolated var liveAudioOffset: Double {
        mirror.lock.lock(); defer { mirror.lock.unlock() }
        return mirror.steering?.userOffsetSeconds ?? 0
    }

    /// The most the current session's sound can move EARLIER now, seconds: the steering's own refusal
    /// figure (the queue's 10 s low point less keep, fade and margin). nil with no anchored session.
    public nonisolated func liveAudioAvailableAdvance() -> Double? {
        mirror.lock.lock()
        let steering = mirror.active ? mirror.steering : nil
        mirror.lock.unlock()
        return steering?.availableAdvanceSeconds()
    }

    // MARK: - Calibration mode (docs/AUDIO_RESAMPLER_DESIGN.md §19.2, §19.10)

    /// The beep detector's slot on every live sink this engine opens. EMPTY unless calibration is on
    /// (the app's `SyncCalibrationModel` starts and stops it), in every configuration.
    public nonisolated let calibrationBeepTap = CalibrationBeepTap()

    /// An Opus packet's length in frames at 48 kHz, from its header (`OpusPacketLength`, for the app's WHEP receiver).
    public nonisolated static func opusPacketFrames(_ packet: UnsafeRawBufferPointer) -> Int? { OpusPacketLength.frames(packet) }

    @discardableResult
    private nonisolated func applyLiveAudioOffset(_ seconds: Double, steering: LiveAudioResampleSteering)
        -> LiveAudioResampleSteering.UserOffsetOutcome {
        let outcome = steering.setUserOffset(seconds)
        switch outcome {
        case let .applied(_, new, _), let .pending(_, new):
            // The SDI read moves with the renderer (§19.1), crossfaded; live sessions only.
            audioTap.setLiveReadOffset(new)
            liveAudioSessionOffset = new
        default: break
        }
        return outcome
    }

    /// Playback start refused the session's saved advance (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10,
    /// decision 7): the steering already runs at O = 0. Bring the rest of the session with it — the SDI
    /// read, and the session value a transport's own reconnect would start on — and tell the app, which
    /// says so and leaves the bookmark's value alone. Any thread (the mirror's or NDI's pump).
    private nonisolated func liveAudioStartOffsetRefused(_ r: LiveAudioResampleSteering.StartOffsetRefusal) {
        audioTap.setLiveReadOffset(0)
        liveAudioSessionOffset = 0
        onLiveAudioStartOffsetRefused?(r.requested, r.available)
    }

    /// The app's hook for a refused saved advance: (requested O, advance available), seconds. Called on
    /// the audio pump's thread; the receiver hops to main. Set once, at window setup.
    public nonisolated(unsafe) var onLiveAudioStartOffsetRefused: ((Double, Double) -> Void)?

    /// THE range of O, in whole ms, for the app's field and nudge: the steering's one constant
    /// (`LiveAudioResampleSteering.userOffsetRange`), not a second copy of it.
    public nonisolated static var liveAudioOffsetRangeMs: ClosedRange<Int> {
        let r = LiveAudioResampleSteering.userOffsetRange
        return Int((r.lowerBound * 1000).rounded())...Int((r.upperBound * 1000).rounded())
    }

    /// The SESSION value of O (seconds): what each `beginLiveAudio` starts at. The app sets it at
    /// connect (from the bookmark, or 0) and `setLiveAudioOffset` keeps it current on every accepted
    /// change, so a transport's reconnect inside one connect keeps the user's offset. Any thread.
    public nonisolated var liveAudioSessionOffset: Double {
        get { sessionOffsetLock.lock(); defer { sessionOffsetLock.unlock() }; return sessionOffset }
        set { sessionOffsetLock.lock(); sessionOffset = newValue.isFinite ? newValue : 0; sessionOffsetLock.unlock() }
    }
    private nonisolated let sessionOffsetLock = NSLock()
    private nonisolated(unsafe) var sessionOffset = 0.0

    /// The offset the mirror last applied — the constant cushion, or on RTP A/V the SR line's
    /// offset (step 4e-2) — readable on the main actor for `liveAudioDrift`.
    private var liveAudioCushionValue: Double {
        mirror.lock.lock(); defer { mirror.lock.unlock() }
        return mirror.appliedOffset
    }

    public func endLiveAudio() {
        // Guarded on ACTIVE, not on the anchor: a session that never saw a finite clock still has a
        // renderer and a tap to retire. Keying this to the anchor would leak exactly the session
        // that failed to start.
        guard liveAudioActive else { return }
        liveAudioActive = false
        liveAudioAnchor = nil
        mirror.lock.lock()
        mirror.active = false; mirror.mirrored = false
        let steering = mirror.steering
        mirror.steering = nil
        let srFit = mirror.srFit
        mirror.srFit = nil
        mirror.lock.unlock()
        steering?.finish()
        srFit?.finish()
        // The SDI read is shared with file playback: the session's O ends with it (§19.1).
        audioTap.clearLiveReadOffset()
        // Calibration mode's detectors, counted since launch: all zero unless calibration was on
        // (§19.10's "off = zero work" evidence). Every configuration.
        NSLog("[CALIBRATION] live audio session end — detector work this launch: %@",
              SyncCalibrationCounters.snapshot.text)
        #if DEBUG || MANIFOLD_TELEMETRY
        liveAudioProbe?.recordRateSet(rate: 0, mediaTime: .nan, origin: "endLiveAudio")
        // Writes the final window before the observations go, so the last 10 s are not lost.
        liveAudioProbe?.detach()
        liveAudioProbe = nil
        setProbeForRateLog(nil)
        // Same discipline: write the final window before the observations go.
        liveAudioPairedProbe?.finish()
        liveAudioPairedProbe = nil
        setPairedProbe(nil)
        #endif
        // Destroyed here (§4.6). After `retire()` returns, no call on this session's sink can reach
        // the renderer; the 32-frame tail the filter still holds goes with the flush below.
        liveAudioResample?.retire()
        liveAudioResample = nil
        synchronizer.rate = 0
        audioRenderer.flush()
        audioTap.reset()
        audioPresence = .unknown
    }

    /// The current live session's resampler stage. Main-actor state; the sink holds its own
    /// reference and the transport thread only ever reaches the stage through the sink.
    private var liveAudioResample: LiveAudioResampleStage?

    private var liveAudioAnchor: Double?
    /// A live-audio session is open. DISTINCT from `liveAudioAnchor`, which is only set once the
    /// clock becomes finite — there is a real window where a session is running and unanchored.
    private var liveAudioActive = false

    // MARK: - The audio reading session (independent of the video reader)

    /// Retire the current audio reader and pump. Leaves the VIDEO side completely alone.
    ///
    /// Bumps `audioSessionToken` first so an in-flight pump callback bows out at its next check
    /// rather than racing the cancel, then serializes the cancellation behind the audio pump queue
    /// so it cannot overlap an `copyNextSampleBuffer()` already running there.
    private func teardownAudioReading() {
        _ = audioSessionToken.next()
        cardResample?.retire()
        cardResample = nil
        audioRenderer.stopRequestingMediaData()
        let toCancel = audioReader
        audioReader = nil
        audioPumpQueue.async { toCancel?.cancelReading() }
        audioRenderer.flush()
        audioTap.reset()   // the ring holds the previous track/position — never serve across a swap
    }

    /// Build and start the audio reader for the currently selected track, positioned at `start`,
    /// and wire the pump that feeds the shared `audioRenderer` and the tap.
    ///
    /// Called from `beginReading` (load / seek — both readers move together) and from
    /// `selectAudioTrack` (track switch — ONLY this side moves). It never touches `reader`,
    /// `currentSource`, `synchronizer.rate` or the video renderer, which is what makes a track
    /// switch invisible on the picture.
    ///
    /// ⚠️ `synchronizer.setRate` IS DELIBERATELY NOT CALLED HERE. The timebase is the one clock both
    /// renderers share; re-anchoring it for an audio-side rebuild would move the picture. Buffers
    /// carry their own source pts and the synchronizer places them against the clock that is already
    /// running — including discarding the few milliseconds that are already past by the time the
    /// reader spins up (MEASURED at 3–4 ms warm), which is why the splice is inaudible.
    private func beginAudioReading(from start: CMTime, axisOffset: Double = 0) async {
        teardownAudioReading()

        // A STOPPED ENGINE NEVER BUILDS A READER. `stop()` clears `hasMedia`; a track switch or a seek queued
        // just before it must not bring the sound back after the window has gone (docs/BUGS.md, "closing a window
        // while its file is still loading").
        guard hasMedia else { return }

        guard let asset, let aTrack = audioTrack else {
            // No audio track at all: POSITIVE evidence of absence for a file we have opened, so the meters are
            // entitled to say "NO AUDIO TRACK" rather than sit at silence. The ONLY case that may say so.
            audioPresence = .absent
            audioCaveat = nil
            return
        }

        // ⚠️ THE TOKEN IS TAKEN BEFORE THE FIRST `await`, NOT AFTER IT. Taken after, a call suspended across a
        // `stop()` (or a newer seek or track switch) minted a fresh token on resuming, which made the stale call
        // the CURRENT one: it built a reader and its pump fed the renderer of a stopped engine. Taken here, anything
        // that tears the audio down meanwhile (`teardownAudioReading` bumps it) is seen, and this call bows out.
        let token = audioSessionToken.next()
        let format = try? await aTrack.load(.formatDescriptions).first
        guard audioSessionToken.isCurrent(token) else { return }

        let settings: [String: Any]
        let channels: Int
        switch Self.audioOutputSetup(for: format) {
        case .unreadable(let reason, let declared):
            audioUnreadable(reason, channels: declared)
            return
        case .settings(let s, let n):
            settings = s
            channels = n
        }

        guard let newReader = try? AVAssetReader(asset: asset) else {
            audioUnreadable("no reader", channels: channels); return
        }
        newReader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        let out = AVAssetReaderTrackOutput(track: aTrack, outputSettings: settings)
        out.alwaysCopiesSampleData = false
        guard newReader.canAdd(out) else {
            audioUnreadable("track refused", channels: channels); return
        }
        newReader.add(out)

        guard newReader.startReading() else {
            // ── THE FAILURE THAT USED TO BLACK OUT THE PICTURE ────────────────────────────────
            // On the old shared reader this took the video down with it and needed a
            // retry-without-audio rebuild. Now it is contained: the video reader is already
            // running and is not involved. We lose this file's audio and say so — once in the
            // banner, and for as long as the file is open in the inspector and the meters.
            NSLog("[PLAYBACK] audio reader startReading failed: %@", String(describing: newReader.error))
            let e = newReader.error as NSError?
            let under = (e?.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            audioUnreadable("error \(e?.code ?? 0)" + (under.map { " / " + Self.osStatusText($0) } ?? ""),
                            channels: channels)
            return
        }
        audioFallbackAnnounced = false
        audioCaveat = nil
        self.audioReader = newReader

        let aRenderer = audioRenderer
        let tap = audioTap          // thread-safe class, captured locally — no main-actor hop
        let session = audioSessionToken
        let progress = AudioReadProgress()
        let generation = loadGeneration
        // The tap look-ahead (§19.12): the tap is filled `TapLookahead.seconds` past what the
        // renderer has taken, so SDI never waits on the renderer's refill timer. One per arm —
        // this closure's — so a seek / switch drops it with the token. See `TapLookaheadPump`.
        let lookahead = TapLookaheadPump<CMSampleBuffer>(duration: TapLookahead.duration(of:))
        // Stage 2 (§10.27): the resampler sits after the tap, so the tap and SDI keep the original samples.
        var resample: CardAudioResample?
        if CardClockStage2.enabled {
            #if MANIFOLD_CARDCLOCK
            let windows = true
            #else
            let windows = false
            #endif
            let box = CardAudioResample(axisOffset: axisOffset, reportsWindows: windows, log: { print($0) })
            if cardResampleWanted { box.activate(); cardAudioSteering.carry(onto: box) }
            if axisOffset != 0 { print(String(format: "[CARDLOCK] Stage 2: new arm at %.6f on the old output axis, offset %+.3f ms", start.seconds, axisOffset * 1e3)) }
            resample = box
        }
        cardResample = resample
        #if MANIFOLD_CARDCLOCK
        let aw = audioWatch; aw.armed()
        let enqueueAudio: (CMSampleBuffer) -> Void = { sb in
            aw.enqueued(CMSampleBufferGetPresentationTimeStamp(sb).seconds)
            if let resample { for o in resample.process(sb) { aRenderer.enqueue(o) } } else { aRenderer.enqueue(sb) }
        }
        #else
        let enqueueAudio: (CMSampleBuffer) -> Void = { sb in
            if let resample { for o in resample.process(sb) { aRenderer.enqueue(o) } } else { aRenderer.enqueue(sb) }
        }
        #endif
        aRenderer.requestMediaDataWhenReady(on: audioPumpQueue) { [weak self] in
            guard self != nil, session.isCurrent(token) else {
                aRenderer.stopRequestingMediaData(); return
            }
            let outcome = lookahead.service(
                isReady: { aRenderer.isReadyForMoreMediaData },
                isCurrent: { session.isCurrent(token) },
                next: {
                    if newReader.status == .reading, let sb = out.copyNextSampleBuffer() {
                        progress.end = CMSampleBufferGetPresentationTimeStamp(sb).seconds + TapLookahead.duration(of: sb)
                        return sb
                    }
                    // Asked once per arm: the look-ahead never calls again after a nil. A cancel (seek, track switch,
                    // close) is `.cancelled`, never a failure.
                    if VideoReadEnd(newReader.status) == .failed, session.isCurrent(token) {
                        let codes = ReadFailure.codes(newReader.error), end = progress.end
                        Task { @MainActor [weak self] in
                            self?.audioReadFailed(codes, soundEnd: end, start: start.seconds, generation: generation)
                        }
                    }
                    return nil
                },
                ingest: { tap.ingest($0, path: .avFoundation) },   // D4b-1 tee — does not alter the buffer
                enqueue: enqueueAudio)
            #if MANIFOLD_CARDCLOCK
            aw.callback(outcome: "\(outcome)")
            #endif
            if outcome != .waiting { aRenderer.stopRequestingMediaData() }
        }

        // The channel count the meters label, from the track's own ASBD — the same description the
        // settings were built from, so it is already in hand (`audioOutputSetup` refused a count of 0).
        audioPresence = .present(channels: channels)
    }

    /// The track HAS audio and this file's audio will not be heard. Says so three ways, each for its own
    /// reader: the meters (`audioPresence`, never `.absent` here), the inspector (`audioCaveat`, standing for as
    /// long as the file is open), and the banner (once per file — `beginReading` runs on every seek).
    ///
    /// `reason` is SHORT on purpose: it is the inspector row's value, and a long one is cut off at the row's width
    /// (measured in a 640×360 window). The full error is in the `[PLAYBACK]` log line beside it.
    private func audioUnreadable(_ reason: String, channels: Int) {
        NSLog("[PLAYBACK] audio not read: %@", reason)
        audioPresence = .unreadable(channels: channels)
        let audioOnly = mediaKind == .audioOnly
        audioCaveat = "Couldn’t be read (\(reason))" + (audioOnly ? "" : " — video only")
        if !audioFallbackAnnounced {
            audioFallbackAnnounced = true
            playbackNotice = "This file’s audio track couldn’t be read" + (audioOnly ? "." : " — playing video only.")
        }
    }

    /// The video reader failed (`AVAssetReader.Status.failed`): log it, and say so once per file (docs/BUGS.md, "a file that
    /// stops decoding partway"). The transport is left alone: the sound runs on, and a seek past the damage plays.
    /// `lastFrame` is the last frame this reader gave, nil when it gave none; `start` is where it began.
    private func videoReadFailed(_ error: Error?, lastFrame: Double?, start: Double, generation: Int) async {
        guard loadGeneration == generation else { return }
        guard noteVideoReadFailure(ReadFailure.codes(error), lastFrame: lastFrame, start: start) else { return }

        // Off the main actor: the capability check decodes a picture.
        let track = videoTrack
        let past = lastFrame ?? (start > 0 ? start : nil)
        let pastText = past.map { positionText(at: $0) }
        let failure = await Task.detached(priority: .userInitiated) { () -> ReadFailure in
            let fmt = try? await track?.load(.formatDescriptions).first
            let format = fmt.flatMap { FileChromaProbe.spsFormat(of: $0) }
            return ReadFailure.judge(readFrames: lastFrame != nil, past: pastText, error: error, format: format) {
                let answer = DecodeCapability.check(format)
                NSLog("[PLAYBACK] decode capability for %@: %@", format.map { "\($0)" } ?? "no known format", "\(answer)")
                return answer
            }
        }.value
        guard loadGeneration == generation, readFailureAnnounced else { return }
        guard let message = failure.bannerMessage(dolbyVision: metadata?.dolbyVision) else {
            pictureReadStop = nil   // said by the Dolby Vision banner, so it can't stand for a failure of the sound
            dolbyVisionPictureUnread = true
            return
        }
        showReadFailure(message, isPicture: true)
    }

    /// The libav pump's read stopped before the end of the file: a read or decode error, or a truncated file. As
    /// `videoReadFailed`, without the capability check: libav has its decoder open, so "this Mac can't" is never the answer. H.264 in
    /// MXF has no libav decoder; its check ran at the load, and runs again here only if that one couldn't tell and nothing decoded.
    private func libavVideoReadFailed(_ failure: LibavReadTracker.Failure, start: Double, generation: Int) {
        guard loadGeneration == generation,
              noteVideoReadFailure(failure.detail, lastFrame: failure.lastFrame, start: start) else { return }
        let past = (failure.lastFrame ?? (start > 0 ? start : nil)).map { positionText(at: $0) }
        guard failure.lastFrame == nil, let format = mxfH264?.format else {
            return showReadFailure(ReadFailure.unreadable(past: past).message, isPicture: true)
        }
        Task { [weak self] in
            guard let self else { return }
            let missing = await self.macCannotDecode(format)
            guard self.loadGeneration == generation, self.readFailureAnnounced else { return }
            self.showReadFailure((missing ? ReadFailure.macCannotDecode(format: ReadFailure.formatName(format))
                                          : .unreadable(past: past)).message, isPicture: true)
        }
    }

    /// Log it, every time. True the first time in this load, when it is also shown.
    private func noteVideoReadFailure(_ detail: String, lastFrame: Double?, start: Double) -> Bool {
        NSLog("[PLAYBACK] video read failed %@: %@",
              lastFrame.map { String(format: "after the frame at %.3f s", $0) } ?? String(format: "with no frame read from %.3f s", start), detail)
        guard !readFailureAnnounced else { return false }
        readFailureAnnounced = true
        pictureReadStop = lastFrame ?? start
        return true
    }

    /// The audio reader stopped before the end of the track, on either path. The picture and the clock carry on.
    /// `soundEnd` is where the sound this reader gave ends, nil when it gave none; `start` is where it began.
    private func audioReadFailed(_ detail: String, soundEnd: Double?, start: Double, generation: Int) {
        guard loadGeneration == generation else { return }
        NSLog("[PLAYBACK] audio read failed %@: %@",
              soundEnd.map { String(format: "after %.3f s", $0) } ?? String(format: "with no sound read from %.3f s", start), detail)
        guard !audioReadFailureAnnounced else { return }
        audioReadFailureAnnounced = true
        soundReadStop = soundEnd ?? start
        let past = soundEnd ?? (start > 0 ? start : nil)
        showReadFailure(ReadFailure.soundMessage(past: past.map { positionText(at: $0) }), isPicture: false)
    }

    private func showReadFailure(_ message: String, isPicture: Bool) {
        guard let stop = isPicture ? pictureReadStop : soundReadStop,
              let text = ReadFailure.banner(adding: message, isPicture: isPicture, stop: stop,
                                            otherStop: isPicture ? soundReadStop : pictureReadStop, showing: playbackError)
        else { return }
        playbackError = text
    }

    private func resetReadFailures() {
        readFailureAnnounced = false
        audioReadFailureAnnounced = false
        pictureReadStop = nil
        soundReadStop = nil
        if dolbyVisionPictureUnread { dolbyVisionPictureUnread = false }
    }

    /// A position for a sentence: the source timecode, else elapsed time.
    private func positionText(at seconds: Double) -> String {
        if let tc = currentSourceTimecode(at: seconds) { return tc }
        let tenths = Int((max(seconds, 0) * 10).rounded(.down))
        return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }

    /// An OSStatus as its four-character code when it is one (`'fmt?'`), else as a number.
    private static func osStatusText(_ code: Int) -> String {
        let v = UInt32(truncatingIfNeeded: code)
        let bytes = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xFF) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return "\(code)" }
        return "'" + String(decoding: bytes, as: UTF8.self) + "'"
    }

    private enum AudioOutputSetup {
        case settings([String: Any], channels: Int)
        case unreadable(reason: String, channels: Int)
    }

    /// LPCM output settings for an audio track, with the channel count taken from the track's OWN
    /// ASBD rather than left for AVFoundation to infer, and a channel layout ALWAYS stated.
    ///
    /// 32-bit signed int (not 16): a reference tool must not downconvert. 24-bit sources reach the
    /// renderer + the D4b-1 audio tap at full precision; the tap reads the ASBD generically (int32
    /// pass-through), and AVSampleBufferAudioRenderer accepts int32 interleaved LPCM, so the
    /// system-audio path is unaffected. This also matches the libav/MXF path's fidelity. Nothing
    /// here downmixes — the channel COUNT is preserved exactly as the source carries it.
    ///
    /// WHY THE CHANNEL COUNT IS EXPLICIT. Omitting `AVNumberOfChannelsKey` makes AVFoundation
    /// derive the output channel count from the source's channel layout. MEASURED: on an ARRI
    /// ALEXA Mini ProRes whose 5-channel track advertises layout tag 0xFFFF0000 — Unknown ORed
    /// with a channel count of ZERO, contradicting its own 5-channel ASBD — that derivation
    /// produces an invalid output format and startReading fails with paramErr (-50). Bit depth is
    /// irrelevant to that failure: int16, int24, int32 and float32 all failed identically.
    ///
    /// WHY THE LAYOUT IS EXPLICIT TOO, AT EVERY COUNT. The count alone was not enough: with no
    /// `AVChannelLayoutKey` AVFoundation still derives the output LAYOUT from the source's, and a
    /// stereo track whose layout is 52 bytes for a 12-byte tag (TCMOP, 2026-10-21) failed the same
    /// way. The old code stated a layout only above stereo. `AudioOutputLayout.decide` now always
    /// supplies one, and trusts the source's own only after checking its size and channel count —
    /// see that type for what it does with each malformed shape and why 1 and 2 channels keep a
    /// valid source layout rather than being forced to Mono and Stereo.
    ///
    /// A track with no readable stream description, or one that reports 0 channels, is unreadable:
    /// there is no code path left that can build LPCM settings with no channel count.
    private static func audioOutputSetup(for fmt: CMFormatDescription?) -> AudioOutputSetup {
        guard let fmt, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else {
            return .unreadable(reason: "no stream description", channels: 0)
        }
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels > 0 else {
            return .unreadable(reason: "0 channels", channels: 0)
        }

        var layoutSize = 0
        let sourceLayout = CMAudioFormatDescriptionGetChannelLayout(fmt, sizeOut: &layoutSize).map { UnsafeRawPointer($0) }
        let layout = AudioOutputLayout.decide(source: sourceLayout, size: layoutSize, channels: channels)
        if let note = layout.note {
            NSLog("[PLAYBACK] audio track: %@", note)
        }

        return .settings([
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layout.layout
        ], channels: channels)
    }

    /// `exactStart`, when given, is where the reader starts instead of `time` in 600ths — a frame step's exact frame
    /// time (`drainPendingSteps`). Every other caller passes none, and reads exactly as before.
    private func beginReading(from time: Double, resumePlaying: Bool, exactStart: CMTime? = nil) async {
        // A STOPPED ENGINE NEVER BUILDS READERS. `stop()` clears `hasMedia`; a loop wrap, a seek or a
        // re-inspection queued just before a window closed must not start the file again behind it.
        guard hasMedia else { return }
        if mediaKind == .audioOnly {
            await beginAudioOnlyReading(from: time, resumePlaying: resumePlaying, exactStart: exactStart)
            return
        }
        if useLibav {
            await beginLibavReading(from: time, resumePlaying: resumePlaying)
            return
        }
        guard let asset, let vTrack = videoTrack, let videoRenderer else { return }

        // Retire any prior pump session.
        let token = sessionToken.next()

        setTransportRate(0)
        currentSource?.stop()           // retire the prior session's video pump
        currentSource = nil

        // BOTH readers move on a seek. The audio side retires through its own teardown (bumping
        // `audioSessionToken`, flushing the renderer and resetting the tap for the pts
        // discontinuity); `beginAudioReading` at the bottom re-establishes it at the new position.
        // A scrub therefore still moves picture and sound together — decoupling changed which
        // operations move ONE side, not whether a seek moves both.
        teardownAudioReading()

        let oldReader = reader
        reader = nil
        videoPumpQueue.async {
            self.audioPumpQueue.async {
                oldReader?.cancelReading()
            }
        }
        videoRenderer.flush()
        onFlush?()

        guard let newReader = try? AVAssetReader(asset: asset) else {
            print("FrameEngine: reader create failed"); return
        }
        let start = exactStart ?? CMTime(seconds: time, preferredTimescale: 600)
        newReader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)

        // The file decode now flows through the FrameSource seam: FileFrameSource
        // owns the video output + pump and emits frames via onVideoFrame (wired to
        // the consumers below). Always decode videoPixelFormat (the file's resolved
        // format — Stage 3b S2; the scrub producer reads the same value), which delivers
        // the file's stored values, unclipped: a video-range format, or its full-range
        // twin when an H.264 / HEVC stream says full range. Range handling happens in the
        // shader via effectiveIsFullRange. Asking for the OTHER range makes VideoToolbox
        // convert: a limited stream asked for full is pre-expanded and clipped, and a
        // full-range stream asked for video range lands on 64…940.
        // Currency is gated by the session token — the SAME monotonic authority the
        // engine already uses (bumped to `token` above). A superseded source's pump
        // sees this go false and bows out without touching the shared renderer, so
        // rapid create→retire churn (J jog, aggressive scrub) can't let a dying
        // source cancel the live one.
        let session = sessionToken
        guard let source = FileFrameSource(reader: newReader,
                                           track: vTrack,
                                           pixelFormat: videoPixelFormat,
                                           pacingRenderer: videoRenderer,
                                           pumpQueue: videoPumpQueue,
                                           isCurrent: { session.isCurrent(token) }) else {
            print("FrameEngine: cannot add video output"); return
        }
        source.sinkGate = videoSinkGate
        source.activity = rendererActivity
        #if MANIFOLD_CARDCLOCK
        source.pumpWatch = pumpWatch
        #endif

        // ── THE VIDEO READER CARRIES VIDEO ONLY ───────────────────────────────────────────────
        // Audio lives on its own reader (see `audioReader`), so there is nothing here that could
        // fail on the audio track's behalf. The retry-without-audio rebuild this function used to
        // carry — written for the ARRI ALEXA Mini 0xFFFF0000 layout that failed -11800/paramErr -50
        // and left the tester looking at a black screen — is gone with the coupling that caused it.
        // A failure here is the VIDEO's, and there is no longer anything to drop and retry without.
        guard newReader.startReading() else {
            NSLog("[PLAYBACK] video reader startReading failed: %@", String(describing: newReader.error))
            // A reader that will not start at the file's native chroma gets ONE retry at 4:2:0, said
            // in the readout and the banner (Stage 3b S2). Never silent, and never a second retry: a reader
            // that fails at x420 (xf20 for a full-range stream) too fails for a reason that is not chroma.
            if fileChroma.canFallBack {
                chromaFallback(delivered: nil, requested: videoPixelFormat)
                await beginReading(from: time, resumePlaying: resumePlaying, exactStart: exactStart)
            } else {
                await videoReadFailed(newReader.error, lastFrame: nil, start: start.seconds, generation: loadGeneration)
            }
            return
        }
        let reader = newReader
        let activeSource = source

        self.reader = reader
        parkTransport(at: start)

        // Route the FrameSource's frames to the SAME two consumers as before:
        // the reference AVSampleBufferVideoRenderer (display + sync clock) and the
        // engine's Metal tap (onVideoFrame, set by the UI). Set unconditionally so
        // the display path enqueues even when no Metal tap is attached — exactly
        // the old pump's behavior, just routed through the protocol.
        let vRenderer = videoRenderer
        let frameTap = onVideoFrame
        // The delivered format, checked once per file on the first frame (Stage 3b S2): the reader
        // was ASKED for the resolved format, and a different answer is the fallback the readout and
        // the banner must state. One flag read per frame on the pump queue; the check hops to main.
        let requested = videoPixelFormat
        let checkFormat = !deliveredFormatChecked
        deliveredFormatChecked = true
        var firstFrame = checkFormat
        // An 8-bit source's frames are flagged for the shader's exact ×4 (`SourceBitDepth`): the
        // file's SPS said so, once per load. Every frame, so a frame always carries its own answer.
        let eightBit = fileChroma.eightBitSource
        let activity = rendererActivity
        activeSource.onVideoFrame = { [weak self] sb in
            if let pb = CMSampleBufferGetImageBuffer(sb) { SourceBitDepth.mark(pb, eightBit: eightBit) }
            if firstFrame {
                firstFrame = false
                if let pb = CMSampleBufferGetImageBuffer(sb) {
                    let got = CVPixelBufferGetPixelFormatType(pb)
                    if got != requested {
                        Task { @MainActor [weak self] in self?.chromaFallback(delivered: got, requested: requested) }
                    }
                }
            }
            vRenderer.enqueue(sb)
            activity.enqueued(pts: CMSampleBufferGetPresentationTimeStamp(sb).seconds)
            frameTap?(sb)
        }
        // The reader failed partway: the pump has stopped, as at the end of the file. Logged and shown, once per file.
        let generation = loadGeneration
        let startSeconds = start.seconds
        activeSource.onReadFailure = { [weak self] error in
            let a = activity.snapshot()
            let last = a.enqueuedSinceArm > 0 ? a.lastEnqueuedPTS : nil
            Task { @MainActor [weak self] in
                await self?.videoReadFailed(error, lastFrame: last, start: startSeconds, generation: generation)
            }
        }
        self.currentSource = activeSource
        try? activeSource.start()

        // AUDIO, on its own reader, positioned at the SAME source time. A seek moves both readers;
        // a track switch calls this one alone. Awaited rather than fired-and-forgotten so
        // `audioPresence` is settled before this function returns — the meters key their empty
        // states off it, and a load that returned with it still stale would flash "NO AUDIO TRACK"
        // over a file that has some.
        //
        // ⚠️ BOTH CHECKS BELOW ARE THE SAME QUESTION — is this still the current session? — asked at the
        // two points where the answer can have changed. `stop()` and every newer `beginReading` bump
        // `sessionToken`; `beginAudioReading` suspends. Without them a session overtaken during that
        // suspension went on to call `play()` (docs/BUGS.md, "closing a window while its file is still
        // loading").
        guard sessionToken.isCurrent(token) else { return }
        // ── THE SOUND STARTS WITH THE FIRST FRAME, NOT AT THE TARGET ─────────────────────────────────────────────
        // The video reader's first frame is the one whose interval holds `start` (599.999396 for a seek to 600 at 59.94),
        // so its sound begins up to a frame before the target. Read from `start`, those samples were never decoded, and
        // SDI's first run lost them: 15–29 samples at 59.94 (CARD_CLOCK_FINDINGS.md §10.23, item 1). The audio reader
        // starts at that frame's time instead. The clock stays at `start`; the system renderer drops what is already
        // past it, as at any splice. The libav path already arms at the frame's time (`beginLibavReading`).
        let audioStart = frameGrid.map { CMTimeMinimum(start, $0.time(ofFrame: $0.frame(atSeconds: start.seconds))) } ?? start
        await beginAudioReading(from: audioStart)
        guard sessionToken.isCurrent(token) else { return }

        if resumePlaying { play() }
        print("FrameEngine: reading from \(time)s (audio reader: \(audioReader != nil))")
    }
}

// AVAssetReader/AVAssetReaderTrackOutput predate Swift concurrency and have no
// Sendable annotation. Each session's instances are exclusively owned by one pump
// queue, so the unchecked conformance is safe.
extension AVAssetReader: @retroactive @unchecked Sendable {}
extension AVAssetReaderTrackOutput: @retroactive @unchecked Sendable {}

/// Thread-safe session counter so a background pump can tell if it's been
/// superseded by a newer reading session (seek/reload) without touching the
/// main actor.
private final class SessionToken: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
    func isCurrent(_ token: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return token == value
    }
    /// The current session, without starting a new one.
    func peek() -> Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// Stage 2's delayed stop (§10.29): the sound's clock is stopped on the timer's own queue, under a lock that a cancel takes too, so a
/// transport write on main that cancels it can never be followed by this stop.
private final class Stage2StopTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true
    private let own: AVSampleBufferRenderSynchronizer
    init(_ own: AVSampleBufferRenderSynchronizer) { self.own = own }
    func cancel() { lock.lock(); live = false; lock.unlock() }
    /// Stops the clock if not cancelled; true if it did.
    func fire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard live else { return false }
        live = false
        own.rate = 0
        return true
    }
}

/// Where the sound an audio reader has given so far ends. One per arm, touched only on the audio pump queue.
private final class AudioReadProgress: @unchecked Sendable {
    var end: Double?
}
