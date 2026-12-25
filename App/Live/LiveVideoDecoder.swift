//
//  LiveVideoDecoder.swift
//  Manifold
//
//  H.264 and HEVC access units → decoded CVPixelBuffers, via VideoToolbox. SHARED BY EVERY LIVE
//  TRANSPORT: WHEP drives it from RTP, SRT from MPEG-TS, and there is no per-transport branch
//  anywhere below. The CODEC is chosen at init (H.264 unless told otherwise, which is WHEP); HEVC is
//  SRT's (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, Stage 3). The branches below are per codec, never
//  per transport.
//
//  ── IT WAS `WHEPVideoDecoder`, IN App/WebRTC, AND BOTH WERE WRONG ──────────────────────
//
//  Written for WHEP step 3b, then adopted verbatim by SRT stage 3d because it was already
//  transport-agnostic — `decode` takes `pts`/`dts` as CMTime precisely so one signature serves
//  both. What stayed WHEP-shaped was the LABELLING: the type name, the folder, and a hardcoded
//  `[WHEP-DECODE]` prefix on every line it logged. An SRT session's log therefore carried
//  WHEP-labelled decode lines, which is a real problem rather than an untidiness — the
//  diagnostics testers export are triaged by grepping the prefix, and a prefix naming the wrong
//  transport sends that triage to the wrong subsystem.
//
//  So: the type is `LiveVideoDecoder`, it sits alongside the other transport-neutral live
//  pieces (LiveClock's route, LiveDepthTelemetry, LiveSource), and the prefix is an init
//  parameter — see `logTag`. NOTHING ELSE CHANGED; this was a labelling fix, not a rewrite.
//
//  ── WHY THIS IS NEW CODE AND NOT A REUSED DECODER ──────────────────────────────────────
//
//  Manifold had no VTDecompressionSession before this file. The file path decodes through
//  libav (ManifoldCore/LibavFrameSource), which is a demuxer + software decoder built around
//  seeking a container — the wrong shape for a live elementary stream with no container, no
//  seek, and parameter sets that arrive in-band and can change mid-stream. The one other
//  VideoToolbox user, NDIService, uses VTPixelTransferSession (format conversion), not
//  decompression. So this is a live-oriented decode path, deliberately separate.
//
//  ── THREADING ──────────────────────────────────────────────────────────────────────────
//
//  EVERY method here must be called on ManifoldWHEPSession.decodeQueue — the serial queue
//  the bridge hands access units off on. Nothing here locks except the stats snapshot, and
//  that is the reason: one thread owns the session, the format description, and the
//  keyframe state. The only cross-thread entry points are `snapshot()` and
//  `requestStillExport()`, both explicitly locked.
//
//  Decode is SYNCHRONOUS (no kVTDecodeFrame_EnableAsynchronousDecompression), and the reasons
//  are structural rather than a property of any one sender:
//    * The serial queue is then itself the backpressure signal, which is what the bridge's
//      shed-on-backlog counts.
//    * The output callback's `self` travels as an UNRETAINED refcon, which is only safe
//      because the callback cannot outlive the -decode call holding us alive.
//    * `awaitingKeyframe` is read and written from both submit and callback with no lock,
//      which is only sound while those are the same thread.
//  It is NOT "because there are no B-frames". Display order is handled downstream by the
//  renderer's PTS-sorted insert, so a reordering stream needs no change here — it needs
//  honest timestamps, which is what `decode` now takes.
//
//  Step 3b ends at a decoded CVPixelBuffer and a counter. Step 4 takes `onDecodedFrame`
//  and wires it to LiveClock + the renderer.
//

import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SPSColor   // what each SPS declares about colour — handed to the transport — and its chroma format
import ColorimetryModel   // ChromaSubsampling — the output format a stream's chroma asks for (Stage 3b S3)
import ImageIO
import QuartzCore   // CACurrentMediaTime — the monotonic clock the suppression window runs on
import UniformTypeIdentifiers
import VideoToolbox

final class LiveVideoDecoder {

    /// Counters for the client's 1 Hz decode line. Value type: copied out under the lock.
    struct Stats {
        var accessUnitsReceived = 0
        var framesDecoded = 0
        var droppedAwaitingKeyframe = 0
        /// HEVC: RASL pictures of the CRA or BLA decoding (re)started at — they reference pictures
        /// this decoder never had (decision 5). Not decode errors: nothing was submitted.
        var droppedRASL = 0
        var droppedNoFormatDescription = 0
        var sampleBufferFailures = 0
        var decodeErrors = 0
        var formatDescriptionBuilds = 0
        var sessionBuilds = 0
        var awaitingKeyframe = true
        var haveFormatDescription = false
        /// Keyframe requests this decoder actually asked the transport for.
        var keyframeRequests = 0
        /// Requests the suppression window swallowed. THE INTERESTING ONE: before the window
        /// existed this was the number of REDUNDANT PLIs put on the wire, one per undecodable
        /// access unit, for a keyframe that had already been asked for and was still in flight.
        var keyframeRequestsSuppressed = 0
        var width = 0
        var height = 0
        var pixelFormat: OSType = 0
        var lastDecodeError: OSStatus = noErr
        /// What the session was asked to output (Stage 3b S3: the SPS's own chroma). 0 before a session.
        var requestedPixelFormat: OSType = 0
        /// `kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder`, read after each session
        /// create. nil before a session, or if VideoToolbox did not answer.
        var usingHardwareDecoder: Bool?
    }

    /// Fires on the decode queue with each decoded frame, carrying the SENDER-timeline PTS —
    /// whatever the caller passed to `decode`, handed back by VideoToolbox untouched. Step 4
    /// attaches WHEPFrameRouter.deliver here, which promotes
    /// the buffer, maps the PTS through LiveClock and enqueues it on the renderer. The decoder
    /// itself stays display-agnostic: it does not know a renderer exists.
    var onDecodedFrame: ((CVPixelBuffer, CMTime) -> Void)?

    /// Fires on the decode queue with what an SPS declares about colour, ONCE PER CHANGE OF SPS
    /// BYTES (the first SPS included), and BEFORE the access unit carrying it is decoded. Decode is
    /// synchronous, so every frame `onDecodedFrame` delivers after this call was decoded under this
    /// SPS — which is what lets a transport tag each frame with the colour it was actually encoded
    /// with (docs/COLOR_MANAGEMENT_FINDINGS.md §6.9, Stage SPS).
    ///
    /// Here and not in each transport because both have the SPS in hand only on its way into this
    /// decoder, and the byte comparison that says "this is a new SPS" already lives here. The decoder
    /// does not act on the answer: colour is the transport's to state.
    ///
    /// The second value: whether pictures under this SPS are ASKED FOR at full range (`requestedPixelFormat`), which is
    /// what a transport states before it has a picture to read the range from.
    var onSPSColor: ((SPSColor, _ asksFullRange: Bool) -> Void)?

    /// Fires on the decode queue when the decoder needs an IDR it does not have: no format
    /// description yet, or a decode error forced a resync. The client turns this into a PLI.
    ///
    /// ⚠️ CALL IT THROUGH `requestKeyframe(_:)`, NEVER DIRECTLY. Every trigger below is a
    /// PER-ACCESS-UNIT condition, and firing this from one of them puts a request on the wire for
    /// every frame that arrives while we wait — see the suppression window for what that cost.
    var onNeedsKeyframe: (() -> Void)?

    /// Fires on the decode queue AT MOST ONCE per decoder, when VideoToolbox cannot decode this stream
    /// at all: every session create failed, or `noteFailedAttempt`'s rule (`LiveDecodeFailure`) says so after
    /// a session build with no picture ever coming out of it. The words say which, with the status.
    ///
    /// Stage 3b S3: the SRT gate admits every chroma format at up to 10 bits and leaves "can this Mac
    /// decode it" to VideoToolbox's own answer — H.264 4:2:2 and 4:4:4 have no software decoder (−8969,
    /// §6.10 audit), and other chips' hardware is not established. The build has no libav decoder, so
    /// there is nothing to fall back to: the transport refuses the stream with a banner. WHEP sets it for
    /// HEVC only; H.264 over WHEP is unchanged.
    var onUndecodable: ((String) -> Void)?

    // MARK: - Output pixel format
    //
    // x420 (10-bit 4:2:0 biplanar, video range) is REQUESTED even though the stream is 8-bit,
    // because that is the format the rest of Manifold already carries: LibavFrameSource,
    // FileFrameSource and SyntheticLiveSource all produce x420, and MetalVideoRenderer's
    // range-expansion constants live in the 10-bit domain (see the kCodeMax block in
    // PassthroughShader.metal). Its 8-bit r8/rg8 branch is documented as currently
    // unreachable and would need those constants made per-bit-depth to be correct — so
    // handing step 4 a native 420v buffer would produce a picture with cast grays and legal
    // white a few codes low, and the fix would be shader work, not decoder work.
    //
    // VideoToolbox does the 8→10 promotion in its own pipeline, which is cheaper and simpler
    // than us doing it downstream. If the session refuses it, we fall back to VT's native
    // choice and say so loudly, because that fallback has the colour consequence above.
    //
    // ⚠️ THAT PROMOTION IS NOT ×4. VideoToolbox widens 8-bit full-scale (≈ v·1023/255, measured between
    // 4v and 4v+3: mid-grey 128 → 514, white 235 → 943). So every output of an 8-bit SPS is flagged
    // (`SourceBitDepth`, in `handleDecoded`) and the shader clears the two low bits, which is exact
    // (§6.10, *8-bit sources mapped exactly ×4*).
    //
    // STAGE 3b S3/S4: THE REQUEST FOLLOWS THE SPS's CHROMA. x420 above was right for 4:2:0, and is
    // still what every 4:2:0 stream asks for. A 4:2:2 or 4:4:4 stream asks for
    // x422 / x444 instead, the 10-bit biplanar carriers the renderer samples natively (CLAUDE.md, the
    // chroma rule). VideoToolbox's NATIVE 10-bit output for those is packed (p422 / p444), which Metal
    // cannot sample; asking for x422 / x444 costs the same and comes back directly (audit).
    // `ChromaSubsampling.liveDecodeRequest` is the rule, in the package, so its tests reach it.
    //
    // AN 8-BIT 4:2:0 H.264 STREAM ASKS FOR 420v, as an 8-bit 4:2:0 file has since 3c9d17a. VideoToolbox's x420
    // delivery of an 8-bit decode filters chroma vertically by [1 6 1]/8, and so does a 420v → x420 promote; 420v is
    // the decoder's own chroma (measured, docs/BUGS.md, *8-bit H.264 / HEVC streams lose vertical chroma detail in the
    // decode*). The renderer samples it through its 8-bit path, exactly ×4, and both promotes pass it through. The
    // block above is about x420 and stays true for every other stream. HEVC is not covered (unchanged, not run live).
    //
    // A FULL-RANGE STREAM IS ASKED FOR AT FULL RANGE (docs/BUGS.md, *SRT and WHEP: a full-range stream has
    // wrong levels*). VideoToolbox converts to the range of the format asked for, going by the SPS, and at 10-bit 4:2:2
    // it converts wrongly (512 → 576, highlights clipped). A range change mid-stream changes this answer, so it builds
    // a new session (`sessionRequestedPixelFormat`).
    private var requestedPixelFormat: OSType {
        ChromaSubsampling.liveDecodeRequest(chromaFormatIdc: spsChromaFormatIdc,
                                            eightBit: codec == .h264 && spsEightBit,
                                            fullRange: spsFullRange,
                                            force420: MetalVideoRenderer.forceChroma420)
    }

    /// The current SPS's `chroma_format_idc`, nil until one is read (or if it cannot be). Decode queue.
    private var spsChromaFormatIdc: Int?
    /// The current SPS says 8 bits on both planes, so every picture decoded under it is flagged for the
    /// shader's exact ×4. False until an SPS is read, and for one that cannot be read that far: the flag
    /// is never a guess. Decode queue; decode is synchronous, so a picture is flagged by the SPS it was
    /// decoded under.
    private var spsEightBit = false
    /// The current SPS's `video_full_range_flag`. False until an SPS is read, and for one that does not carry it: limited
    /// is the standard's own default. Decode queue.
    private var spsFullRange = false

    // MARK: - DEBUG: software decode (pre-ship list, docs/BUGS.md)

    /// `MANIFOLD_FORCE_SOFTWARE_DECODE=1` (launch environment, NEVER `defaults`): build every session
    /// with the hardware decoder disabled. How Stage 3b S3 tests, on a Mac that never needs them, the
    /// readout's "software decode" note and the refusal of a stream VideoToolbox cannot decode at all
    /// (H.264 4:2:2 has no software decoder). Always false in Release.
    #if DEBUG
    static let forceSoftwareDecode = ProcessInfo.processInfo.environment["MANIFOLD_FORCE_SOFTWARE_DECODE"] == "1"
    #else
    static let forceSoftwareDecode = false
    #endif

    // MARK: - Undecodable (Stage 3b S3)

    /// Failed decode attempts, after a session build, with no picture ever decoded by that session.
    /// What one means is `LiveDecodeFailure`'s rule (ColorimetryModel): an unsupported-format status
    /// refuses the stream at once; a data error waits for the next random-access picture, and only
    /// `LiveDecodeFailure.dataFailuresBeforeRefusal` of those in a row refuse it. S3 first refused on ANY
    /// first failure, which also refused a stream whose first keyframe was merely damaged (§6.10, S3/S4
    /// follow-up); before S3 nothing was ever refused, and a stream VideoToolbox cannot decode sat black.
    private var failuresSinceSessionBuild = 0
    private var framesSinceSessionBuild = 0
    private var reportedUndecodable = false
    /// Set by the output callback when the picture it was handed failed; read by `decode` after the
    /// synchronous submit returns, so one attempt counts once whichever surface reported it.
    private var callbackFailedThisDecode = false

    /// Whether the current session decodes in hardware. nil before a session. Decode queue.
    private(set) var usingHardwareDecoder: Bool?
    /// What the current session was built to request. A new SPS whose chroma asks for a different
    /// format needs a new session even when the old one would accept the format description: it
    /// would go on delivering the old format (a stream switching to 4:2:2 kept at x420). Decode queue.
    private var sessionRequestedPixelFormat: OSType = 0

    /// Fires on the decode queue AT MOST ONCE per decoder, with the banner's words, when the session asked for
    /// `420v` and a picture came out as something else (`ChromaSubsampling.liveEightBitFallback`): the stream plays
    /// on, with VideoToolbox's vertically filtered chroma. Never silent (CLAUDE.md, the chroma rule).
    var onEightBitFallback: ((String) -> Void)?
    private var reportedEightBitFallback = false

    // MARK: - Codec

    /// Which bitstream this decoder reads. Fixed for its life: a transport builds a new decoder for a
    /// new stream, and a stream does not change codec.
    enum Codec {
        case h264
        case hevc
    }
    private let codec: Codec

    // MARK: - State (decode queue only)

    private var session: VTDecompressionSession?
    private var formatDescription: CMFormatDescription?
    private var currentSPS: Data?
    private var currentPPS: Data?
    /// HEVC only: the VPS, and the PPS after the first (an HEVC stream may carry several ids, and
    /// every one must be in the format description). Compared with the SPS and first PPS.
    private var currentVPS: Data?
    private var currentMorePPS: [Data] = []
    /// HEVC only: where decoding may start, and which RASL pictures to skip (decision 5). The rule
    /// is C, in HEVCAccessUnitBuilder, so the harness tests what runs here. Kept closed exactly when
    /// `awaitingKeyframe` is true — see `closeKeyframeGate`.
    private var hevcGate = ManifoldHEVCRandomAccessGate()
    /// One `droppedRASL` line per opening of the gate, not one per picture.
    private var announcedRASLDrop = false
    /// The SPS `onSPSColor` last reported on. Separate from `currentSPS`, which only moves when a
    /// format description is BUILT — a build can fail, and the colour report must not depend on it.
    private var colorSPS: Data?
    private var awaitingKeyframe = true

    // MARK: - Keyframe request suppression (decode queue only)

    /// When the last keyframe request went out; 0 = none outstanding. Decode queue only, which is
    /// what lets it be a plain var — every trigger site is on that queue.
    private var keyframeAskedAt: CFTimeInterval = 0

    /// ── ASK ONCE, THEN WAIT ────────────────────────────────────────────────────────────────
    ///
    /// ⚠️ WITHOUT THIS, ONE FREEZE COSTS ONE PLI PER FRAME. Every trigger below is evaluated per
    /// ACCESS UNIT, and the conditions they test — no format description, keyframe gate closed —
    /// stay true for every access unit until the keyframe actually lands. A measured run showed
    /// 882 access units dropped at the keyframe gate in a single session, i.e. 882 requests for
    /// ONE keyframe. The transport's own 250 ms floor turned that into ~4 PLI/s of pure
    /// redundant feedback on a link that was already losing packets.
    ///
    /// A PLI is a REQUEST WITH A LATENCY, not a command, and the interval has to cover the whole
    /// round: our RTCP out, the SFU forwarding it upstream, the encoder finishing whatever frame
    /// it is on and emitting an IDR, and that IDR arriving. Asking again before that has had time
    /// to happen cannot make it happen sooner — it can only add traffic and, on a server that
    /// honours every request, provoke a burst of back-to-back keyframes whose bitrate spike makes
    /// the congestion worse.
    ///
    /// ── WHY ONE SECOND ────────────────────────────────────────────────────────────────────
    ///
    ///   * IT IS COMFORTABLY LONGER THAN THE ANSWER TAKES. Worst plausible media round trip on
    ///     this transport is a couple of hundred milliseconds (transatlantic, congested), plus an
    ///     encoder response of one or two frame intervals — call it 350 ms all in. A second
    ///     leaves the answer time to arrive before we conclude it is not coming, which is the
    ///     entire job of the number. It is NOT derived from a measurement, because this transport
    ///     CANNOT measure a media round trip — see ManifoldRttSource in RTPReceiver.h for
    ///     the three routes and why all three are closed. A fixed interval chosen with headroom
    ///     is the honest answer; a fraction of the COARSE signalling RTT would look derived and
    ///     would not be.
    ///
    ///   * IT IS SHORT ENOUGH THAT A LOST PLI IS CHEAP. RTCP rides UDP and is not retransmitted,
    ///     so a request CAN simply vanish, and something has to ask again or the picture stays
    ///     frozen forever. One second is the worst-case cost of that, once.
    ///
    ///   * IT MATCHES THE CADENCE ALREADY IN THE SYSTEM. The bridge's stats timer and the
    ///     client's backstop both run at 1 Hz, and the shared floor in
    ///     `-[ManifoldWHEPSession requestKeyframe]` is now 1 s to match. Every path therefore
    ///     agrees on one rate instead of racing at three, and the steady-state ask under a total
    ///     keyframe famine is ONE PLI per second rather than four.
    ///
    /// The window is DELIBERATELY NOT CLEARED BY A DECODED FRAME — only by an acquired KEYFRAME
    /// (see `decode`) and by `invalidate`. A P-frame decoding successfully is not evidence that
    /// the IDR we asked for arrived.
    private static let keyframeReaskWindow: CFTimeInterval = 1.0

    /// Ask the transport for a keyframe, at most once per `keyframeReaskWindow`. Decode queue only.
    private func requestKeyframe() {
        let now = CACurrentMediaTime()
        if keyframeAskedAt > 0, now - keyframeAskedAt < Self.keyframeReaskWindow {
            mutateStats { $0.keyframeRequestsSuppressed += 1 }
            return
        }
        keyframeAskedAt = now
        mutateStats { $0.keyframeRequests += 1 }
        onNeedsKeyframe?()
    }

    // MARK: - Cross-thread state

    private let lock = NSLock()
    private var stats = Stats()
    private var exportRequested = false

    // MARK: - Log identity

    /// The bracketed prefix on EVERY line this decoder emits — `WHEP-DECODE` on the WHEP path,
    /// `SRT-DECODE` on the SRT one. Supplied by the owner, with no default, on purpose.
    ///
    /// ── WHY THIS IS A PARAMETER AND NOT A CONSTANT ─────────────────────────────────────────
    /// This type is transport-agnostic (it takes `pts`/`dts` as CMTime and has no RTP in it), so
    /// both transports use it as-is. It was born on the WHEP path and its prefix was hardcoded
    /// `[WHEP-DECODE]`, which meant an SRT session's log carried WHEP-labelled decode lines —
    /// wrong on its face, and worse than cosmetic once diagnostics exports from testers became
    /// the way faults get reported: a log is only triageable if the prefix names the transport
    /// that produced the line. Splitting the file in two would have duplicated a
    /// VTDecompressionSession to fix a string; this is the whole of the fix.
    ///
    /// NO DEFAULT VALUE. A default is how one transport silently inherits the other's label
    /// again the next time a call site is added.
    private let logTag: String

    // MARK: - Lifecycle

    init(logTag: String, codec: Codec = .h264, feedsAfterFailure: Bool = false) {
        self.logTag = logTag
        self.codec = codec
        self.feedsAfterFailure = feedsAfterFailure
    }

    /// AFTER A REFUSED PICTURE, KEEP FEEDING (HEVC over WHEP; docs/HEVC_WHEP_PLAN.md, Stage 3b). False, the default and
    /// SRT's: a refusal closes the keyframe gate. True: every later picture is still submitted, a keyframe is asked for,
    /// and the picture resumes at the first one VideoToolbox accepts. H.264 keeps the gate, and seldom meets
    /// it: VideoToolbox nearly always decodes an H.264 picture whose reference is missing, damaged. It refuses every such
    /// HEVC picture (−12909, measured), so on HEVC the last good picture stays up until then.
    ///
    /// Only once this session has decoded something: before that a refusal may mean the stream cannot be decoded at
    /// all, which is `noteFailedAttempt`'s count to keep.
    private let feedsAfterFailure: Bool
    /// Pictures refused since the last one accepted. Decode queue.
    private var refusedInARow = 0

    /// A mid-stream refusal, from either surface. True if it is handled by feeding on.
    private func feedsOnAfter(_ status: OSStatus) -> Bool {
        guard feedsAfterFailure, framesSinceSessionBuild > 0, !awaitingKeyframe else { return false }
        refusedInARow += 1
        if refusedInARow == 1 {
            NSLog("[\(logTag)] picture refused (%d) — holding the last one, still submitting, keyframe requested", status)
        }
        requestKeyframe()
        return true
    }

    /// Every "start over from the next keyframe" goes through here, so the H.264 flag and the HEVC
    /// gate can never disagree. Decode queue only. The caller updates the stats as it always did.
    private func closeKeyframeGate() {
        awaitingKeyframe = true
        ManifoldHEVCRandomAccessGateClose(&hevcGate)
    }

    deinit {
        // Belt and braces — the client invalidates explicitly on the decode queue.
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// Decode queue only. Safe to call twice.
    func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        currentSPS = nil
        currentPPS = nil
        currentVPS = nil
        currentMorePPS = []
        colorSPS = nil
        spsChromaFormatIdc = nil
        spsEightBit = false
        usingHardwareDecoder = nil
        closeKeyframeGate()
        keyframeAskedAt = 0
        refusedInARow = 0
    }

    /// Main thread. The next decoded frame is written to a PNG.
    func requestStillExport() {
        lock.lock(); exportRequested = true; lock.unlock()
        NSLog("[\(logTag)] still export armed — the next decoded frame will be written to disk")
    }

    /// Any thread.
    func snapshot() -> Stats {
        lock.lock(); defer { lock.unlock() }
        return stats
    }

    // MARK: - Decode entry point (decode queue only)

    /// `pts` and `dts` are the caller's, in the caller's own timescale — CMTime carries it, so
    /// this signature does not care whether the transport counts in RTP's 90 kHz or an MPEG-TS
    /// time base, and there is no per-transport branch anywhere below.
    ///
    /// `dts` MAY BE `.invalid`, and WHEP passes exactly that: RTP carries no decode timestamp
    /// for H.264 at all, and CoreMedia reads an invalid DTS as "decode order == presentation
    /// order". That is the truth for a stream without B-frames and it is what this path has
    /// always sent. A transport that HAS a real DTS passes it and gets correct display order
    /// on a stream that reorders; that is the whole reason the argument exists.
    ///
    /// HEVC ONLY, AND DEFAULTED SO THE H.264 CALLERS ARE UNCHANGED: `vps`; `morePPS`, every PPS after
    /// `pps` (in id order); `randomAccessType`, the access unit's IRAP nal_unit_type (16–23, 0 for
    /// none), which is what `keyframe` means on HEVC; and `rasl`.
    func decode(accessUnit: Data,
                sps: Data?,
                pps: Data?,
                parameterSetsChanged: Bool,
                keyframe: Bool,
                pts: CMTime,
                dts: CMTime,
                vps: Data? = nil,
                morePPS: [Data] = [],
                randomAccessType: UInt8 = 0,
                rasl: Bool = false) {

        mutateStats { $0.accessUnitsReceived += 1 }

        // (0) A new SPS → what it declares about colour, before this access unit is decoded. A byte
        // comparison per access unit (tens of bytes); the parse runs only when the bytes move.
        if let sps, !sps.isEmpty, sps != colorSPS {
            colorSPS = sps
            switch codec {
            case .h264:
                spsChromaFormatIdc = H264SPSColor.chromaFormatIdc(nal: sps)
                spsEightBit = H264SPSColor.format(nal: sps).map {
                    SourceBitDepth.isEightBit(luma: $0.bitDepthLuma, chroma: $0.bitDepthChroma)
                } ?? false
                let color = H264SPSColor.parse(nal: sps)
                spsFullRange = color.videoFullRangeFlag == true
                onSPSColor?(color, ChromaSubsampling.isFullRangeTwin(requestedPixelFormat))
            case .hevc:
                let format = HEVCSPSColor.format(nal: sps)
                spsChromaFormatIdc = format?.chromaFormatIdc
                spsEightBit = format.map {
                    SourceBitDepth.isEightBit(luma: $0.bitDepthLuma, chroma: $0.bitDepthChroma)
                } ?? false
                let color = HEVCSPSColor.parse(nal: sps)
                spsFullRange = color.videoFullRangeFlag == true
                onSPSColor?(color, ChromaSubsampling.isFullRangeTwin(requestedPixelFormat))
            }
        }

        // (1) In-band parameter sets → format description, rebuilt only on a real change.
        updateFormatDescriptionIfNeeded(sps: sps, pps: pps, vps: vps, morePPS: morePPS,
                                        changed: parameterSetsChanged)

        guard let formatDescription, let session else {
            // No SPS/PPS yet. Normal for the first few packets of a mid-GOP join; slices
            // before the parameter sets are undecodable by definition, not an error.
            mutateStats { $0.droppedNoFormatDescription += 1 }
            requestKeyframe()
            return
        }

        // (5) A decoder cannot start on a P-frame: it has no reference picture, and feeding
        // it one produces a stream of confusing kVTVideoDecoderBadDataErr. Drop until the
        // first IDR after the format description is valid.
        //
        // HEVC: until the first random-access picture of any kind, and then past the RASL pictures
        // of the CRA or BLA it opened on (decision 5) — the rule is ManifoldHEVCRandomAccessGate's.
        if codec == .hevc {
            let wasAwaiting = awaitingKeyframe
            // `if`, not `switch`: the verdict constants are an anonymous C enum, which imports as
            // `Int` against the `Int32` return — `==` bridges that, a `case` pattern does not.
            let verdict = ManifoldHEVCRandomAccessGateAdmit(&hevcGate, randomAccessType, rasl)
            if verdict == ManifoldHEVCGateDropAwaitingRandomAccess {
                mutateStats { $0.droppedAwaitingKeyframe += 1 }
                requestKeyframe()
                return
            }
            if verdict == ManifoldHEVCGateDropRASL {
                mutateStats { $0.droppedRASL += 1 }
                if !announcedRASLDrop {
                    announcedRASLDrop = true
                    NSLog("[\(logTag)] skipping RASL picture(s) — they reference pictures before the "
                          + "random-access picture decoding began at, which this decoder never had")
                }
                return
            }
            if wasAwaiting {
                awaitingKeyframe = false
                keyframeAskedAt = 0
                announcedRASLDrop = false
                mutateStats { $0.awaitingKeyframe = false }
                let name = String(cString: ManifoldHEVCRandomAccessName(randomAccessType))
                NSLog("[\(logTag)] keyframe acquired (%@, NAL %d) — decoding from here%@", name,
                      Int(randomAccessType),
                      hevcGate.skippingRASL ? "; its RASL pictures will be skipped" : "")
            }
        } else if awaitingKeyframe {
            guard keyframe else {
                mutateStats { $0.droppedAwaitingKeyframe += 1 }
                requestKeyframe()
                return
            }
            awaitingKeyframe = false
            // THE ANSWER ARRIVED. Clear the suppression window so the NEXT episode — which may be
            // seconds or an hour away — asks immediately instead of serving out the remainder of
            // a window belonging to a request that has already been satisfied.
            keyframeAskedAt = 0
            mutateStats { $0.awaitingKeyframe = false }
            NSLog("[\(logTag)] keyframe acquired — decoding from here")
        }

        // (2) Access unit → CMSampleBuffer → VTDecompressionSession.
        guard let sampleBuffer = makeSampleBuffer(accessUnit: accessUnit,
                                                  formatDescription: formatDescription,
                                                  pts: pts,
                                                  dts: dts) else {
            mutateStats { $0.sampleBufferFailures += 1 }
            return
        }

        // No flags: synchronous, and submitted in the order the transport delivered — which is
        // decode order. The output callback runs before this call returns. See the file header
        // for why synchronous is structural here and not a bet on the sender's GOP structure.
        var infoFlags = VTDecodeInfoFlags()
        callbackFailedThisDecode = false
        let status = VTDecompressionSessionDecodeFrame(session,
                                                       sampleBuffer: sampleBuffer,
                                                       flags: [],
                                                       frameRefcon: nil,
                                                       infoFlagsOut: &infoFlags)
        if status != noErr || callbackFailedThisDecode {
            noteFailedAttempt(status != noErr ? status : snapshot().lastDecodeError)
        }
        if status != noErr {
            mutateStats {
                $0.decodeErrors += 1
                $0.lastDecodeError = status
            }
            if feedsOnAfter(status) { return }
            // Resync rather than keep feeding a session that just rejected a frame: whatever
            // reference state it had is now suspect.
            closeKeyframeGate()
            mutateStats { $0.awaitingKeyframe = true }
            requestKeyframe()
        } else if feedsAfterFailure, keyframe, !callbackFailedThisDecode {
            keyframeAskedAt = 0   // the answer arrived with the gate open; see the acquisition above
        }
    }

    // MARK: - (1) In-band SPS/PPS → CMVideoFormatDescription

    private func updateFormatDescriptionIfNeeded(sps: Data?, pps: Data?, vps: Data?, morePPS: [Data],
                                                 changed: Bool) {
        guard let sps, let pps, !sps.isEmpty, !pps.isEmpty else { return }
        // HEVC needs its VPS as well: CMVideoFormatDescriptionCreateFromHEVCParameterSets refuses a
        // set without one.
        if codec == .hevc, vps?.isEmpty ?? true { return }

        // The bytes are compared as well as trusting `changed`, so that a decoder attached
        // mid-stream — which never sees a change event, only a steady repeat of the same
        // parameter sets — still builds its first format description. On HEVC the VPS and every
        // PPS are part of the comparison.
        let haveCurrent = formatDescription != nil && session != nil
        if haveCurrent, !changed, currentSPS == sps, currentPPS == pps,
           currentVPS == vps, currentMorePPS == morePPS { return }

        guard let newFormat = makeFormatDescription(sps: sps, pps: pps, vps: vps, morePPS: morePPS) else { return }

        currentSPS = sps
        currentPPS = pps
        currentVPS = vps
        currentMorePPS = morePPS
        formatDescription = newFormat
        mutateStats { $0.formatDescriptionBuilds += 1; $0.haveFormatDescription = true }

        let dimensions = CMVideoFormatDescriptionGetDimensions(newFormat)
        switch codec {
        case .h264:
            NSLog("[\(logTag)] format description built — %dx%d, SPS %d bytes, PPS %d bytes",
                  dimensions.width, dimensions.height, sps.count, pps.count)
        case .hevc:
            NSLog("[\(logTag)] format description built (HEVC) — %dx%d, VPS %d bytes, SPS %d bytes, %d PPS (%d bytes)",
                  dimensions.width, dimensions.height, vps?.count ?? 0, sps.count, 1 + morePPS.count,
                  pps.count + morePPS.reduce(0) { $0 + $1.count })
        }

        // An existing session can often absorb a new format description (same resolution,
        // trivially different SPS). Asking is cheaper and less disruptive than tearing down.
        if let session, sessionRequestedPixelFormat == requestedPixelFormat,
           VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: newFormat) {
            NSLog("[\(logTag)] existing session accepts the new format description — kept")
            return
        }

        if session != nil {
            NSLog("[\(logTag)] format changed incompatibly — rebuilding the session")
            invalidateSessionOnly()
        }
        makeSession(for: newFormat)

        // A fresh session has no reference frames whatever the bitstream says.
        closeKeyframeGate()
        // …and any keyframe request outstanding against the OLD session is not an answer for this
        // one. Clear the window so the gate below can ask again immediately.
        keyframeAskedAt = 0
        mutateStats { $0.awaitingKeyframe = true }
    }

    /// AN INSTANCE METHOD ONLY BECAUSE IT LOGS. It touches no state but `logTag`, which is
    /// per-instance by design; a `static` version would have to be handed the tag to say whose
    /// failure it was reporting, and a decode failure with no transport on it is the thing this
    /// whole change exists to stop producing.
    private func makeFormatDescription(sps: Data, pps: Data, vps: Data?, morePPS: [Data]) -> CMFormatDescription? {
        if codec == .hevc, let vps { return makeHEVCFormatDescription(vps: vps, sps: sps, pps: [pps] + morePPS) }
        var format: CMFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let ppsBase = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return OSStatus(-1)
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { pointerBuffer in
                    sizes.withUnsafeBufferPointer { sizeBuffer in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pointerBuffer.baseAddress!,
                            parameterSetSizes: sizeBuffer.baseAddress!,
                            // 4, matching the depacketizer's AVCC length prefix. Get this
                            // wrong and VT reads garbage NAL lengths, not an error.
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &format)
                    }
                }
            }
        }
        guard status == noErr, let format else {
            NSLog("[\(logTag)] CMVideoFormatDescriptionCreateFromH264ParameterSets failed (%d)", status)
            return nil
        }
        return format
    }

    /// HEVC: VPS, SPS, then every PPS, in one call. Copied into one buffer so a single pointer scope
    /// covers them all — the parameter-set count varies with the stream's PPS ids.
    private func makeHEVCFormatDescription(vps: Data, sps: Data, pps: [Data]) -> CMFormatDescription? {
        let sets = [vps, sps] + pps
        let joined = sets.reduce(Data(), +)
        var format: CMFormatDescription?
        let status: OSStatus = joined.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return OSStatus(-1) }
            var offset = 0
            var pointers: [UnsafePointer<UInt8>] = []
            for set in sets { pointers.append(base + offset); offset += set.count }
            let sizes = sets.map(\.count)
            return pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: sets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        // 4, matching the builder's length prefix, as for H.264.
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &format)
                }
            }
        }
        guard status == noErr, let format else {
            NSLog("[\(logTag)] CMVideoFormatDescriptionCreateFromHEVCParameterSets failed (%d) — %d parameter sets",
                  status, sets.count)
            return nil
        }
        return format
    }

    // MARK: - VTDecompressionSession

    private func invalidateSessionOnly() {
        guard let session else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
        self.session = nil
    }

    private func makeSession(for format: CMFormatDescription) {
        // Hardware is a REQUEST, not a requirement: `Enable…` lets VT fall back to software
        // rather than fail creation, which `Require…` would do. (DEBUG `forceSoftwareDecode`: disabled.)
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: !Self.forceSoftwareDecode
        ]
        failuresSinceSessionBuild = 0
        framesSinceSessionBuild = 0
        refusedInARow = 0
        usingHardwareDecoder = nil
        let preferred = requestedPixelFormat
        let preferredName = ChromaReadout.fourCC(preferred)
        let chromaLabel = ChromaSubsampling(rendererFormat: preferred)?.label ?? "?"
        let spsChroma = spsChromaFormatIdc.flatMap(ChromaSubsampling.init(chromaFormatIdc:))
        let forcedNote = MetalVideoRenderer.forceChroma420 && (spsChroma ?? .c420) > .c420
            ? " — the SPS says \(spsChroma?.label ?? "?"); \(MetalVideoRenderer.forceChroma420Reason)" : ""
        sessionRequestedPixelFormat = preferred

        // Output callback record. The C function pointer must not capture, so `self` travels
        // as an unretained refcon — safe because decode is synchronous on this queue, so the
        // callback cannot outlive the -decode call that is holding us alive.
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, infoFlags, imageBuffer, pts, _ in
                guard let refCon else { return }
                Unmanaged<LiveVideoDecoder>.fromOpaque(refCon)
                    .takeUnretainedValue()
                    .handleDecoded(status: status, infoFlags: infoFlags, imageBuffer: imageBuffer, pts: pts)
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())

        func attributes(pixelFormat: OSType?) -> CFDictionary? {
            guard let pixelFormat else { return nil }
            return [
                kCVPixelBufferPixelFormatTypeKey: pixelFormat,
                // IOSurface + Metal compatibility now, so step 4 can make a texture from
                // this buffer without a copy. Costs nothing to ask for here.
                kCVPixelBufferIOSurfacePropertiesKey: [String: Any]() as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true
            ] as CFDictionary
        }

        var lastStatus: OSStatus = noErr
        for requested in ChromaSubsampling.liveDecodeAttempts(preferred) {
            var created: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                      formatDescription: format,
                                                      decoderSpecification: specification as CFDictionary,
                                                      imageBufferAttributes: attributes(pixelFormat: requested),
                                                      outputCallback: &callback,
                                                      decompressionSessionOut: &created)
            if status == noErr, let created {
                session = created
                // RealTime tells VT this is live: prefer low latency over throughput, and do
                // not batch frames waiting for a fuller pipeline.
                VTSessionSetProperty(created,
                                     key: kVTDecompressionPropertyKey_RealTime,
                                     value: kCFBooleanTrue)
                // Hardware or software, VideoToolbox's own answer (Stage 3b S3): the transport puts
                // "software decode" in the Chroma line when it is false.
                // The Copy rule's +1 lands in a Swift-owned optional, which releases it.
                var hardware: CFTypeRef?
                let copied = withUnsafeMutablePointer(to: &hardware) {
                    VTSessionCopyProperty(created,
                                          key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                          allocator: kCFAllocatorDefault, valueOut: UnsafeMutableRawPointer($0))
                }
                if copied == noErr, let flag = hardware as? Bool {
                    usingHardwareDecoder = flag
                } else if copied == kVTPropertyNotSupportedErr {
                    // MEASURED (§6.10, S3): Apple's hardware decoders answer this property (1); its
                    // software decoders do not support it at all (−12900, before and after decoding),
                    // with hardware disabled or not. Not supported is therefore the software decoder.
                    usingHardwareDecoder = false
                }
                let hw = usingHardwareDecoder.map { $0 ? "yes" : "no" } ?? "unknown"
                mutateStats {
                    $0.sessionBuilds += 1
                    $0.requestedPixelFormat = requested ?? 0
                    $0.usingHardwareDecoder = self.usingHardwareDecoder
                }
                if requested == nil {
                    NSLog("""
                          [\(logTag)] WARNING: VT would not output \(preferredName) — using its native format, \
                          which the transport's promote converts. Hardware decode: \(hw).
                          """)
                } else if let requested, requested != preferred {
                    NSLog("[\(logTag)] WARNING: VT would not output %@ — requesting %@ instead; hardware decode: %@",
                          preferredName, ChromaReadout.fourCC(requested), hw)
                } else {
                    NSLog("[\(logTag)] session created — requesting %@ output (%d-bit %@)%@, hardware preferred; "
                          + "hardware decode: %@", preferredName, ChromaSubsampling.sampledBitDepth(preferred),
                          chromaLabel, forcedNote, hw)
                }
                return
            }
            lastStatus = status
            NSLog("[\(logTag)] VTDecompressionSessionCreate failed (%d)%@", status,
                  requested.map { " for \(ChromaReadout.fourCC($0)) — retrying" } ?? "")
        }
        reportUndecodable("VideoToolbox could not create a decoder for it (\(lastStatus))")
    }

    /// One failed decode attempt (submit or output callback). Decode queue.
    private func noteFailedAttempt(_ status: OSStatus) {
        guard framesSinceSessionBuild == 0 else { return }
        failuresSinceSessionBuild += 1
        switch LiveDecodeFailure(status: status) {
        case .unsupportedFormat:
            reportUndecodable("VideoToolbox has no decoder for its format (\(status))")
        case .data:
            guard failuresSinceSessionBuild >= LiveDecodeFailure.dataFailuresBeforeRefusal else {
                NSLog("[\(logTag)] first picture(s) failed (%d, a data error; %d of %d) — keeping the stream "
                      + "and waiting for the next random-access picture", status, failuresSinceSessionBuild,
                      LiveDecodeFailure.dataFailuresBeforeRefusal)
                return
            }
            reportUndecodable("VideoToolbox failed \(failuresSinceSessionBuild) random-access pictures in a row "
                              + "and decoded none (\(status))")
        }
    }

    private func reportUndecodable(_ why: String) {
        guard !reportedUndecodable else { return }
        reportedUndecodable = true
        NSLog("[\(logTag)] UNDECODABLE: %@ — %@", why,
              onUndecodable != nil ? "the transport refuses the stream" : "no handler; frames keep being dropped")
        onUndecodable?(why)
    }

    // MARK: - (4) Decoded frame → count, and optionally a PNG

    private func handleDecoded(status: OSStatus,
                               infoFlags: VTDecodeInfoFlags,
                               imageBuffer: CVImageBuffer?,
                               pts: CMTime) {
        guard status == noErr else {
            callbackFailedThisDecode = true
            mutateStats { $0.decodeErrors += 1; $0.lastDecodeError = status }
            if feedsOnAfter(status) { return }
            // Surface 2: kVTVideoDecoderBadDataErr (-12909) from a corrupt reference picture
            // arrives HERE, on the output callback, not on the submit return — so this is where
            // a mid-stream decode failure must re-arm the gate. Reuse the SAME startup gate the
            // submit-error path sets in `decode`: drop every following P-frame (each references
            // the poisoned frame and would fail identically) until the next IDR, and ask for one.
            //
            // Guarded on the open→armed transition so a burst logs ONCE and requests ONE PLI:
            // the first failure arms `awaitingKeyframe`, and `decode` then drops subsequent AUs
            // at the keyframe gate before they can reach the decoder, so this branch is not
            // re-entered until an IDR clears it. `decodeErrors` still counts every failure.
            if !awaitingKeyframe {
                closeKeyframeGate()
                mutateStats { $0.awaitingKeyframe = true }
                NSLog("[\(logTag)] decode failed (%d) — dropping to next keyframe, PLI requested", status)
                requestKeyframe()
            }
            return
        }
        if infoFlags.contains(.frameDropped) { return }
        guard let pixelBuffer = imageBuffer else { return }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        framesSinceSessionBuild += 1
        if refusedInARow > 0 {
            NSLog("[\(logTag)] pictures accepted again after %d refused", refusedInARow)
            refusedInARow = 0
        }
        mutateStats {
            $0.framesDecoded += 1
            $0.width = width
            $0.height = height
            $0.pixelFormat = format
        }

        lock.lock()
        let shouldExport = exportRequested
        if shouldExport { exportRequested = false }
        lock.unlock()
        if shouldExport { exportStill(pixelBuffer, width: width, height: height, format: format) }

        // The 8-bit flag, from the SPS this picture was decoded under. Stated both ways: VideoToolbox's
        // pool recycles buffers, and a recycled one may carry a previous stream's answer.
        SourceBitDepth.mark(pixelBuffer, eightBit: spsEightBit)

        if !reportedEightBitFallback,
           let banner = ChromaSubsampling.liveEightBitFallback(requested: sessionRequestedPixelFormat, delivered: format) {
            reportedEightBitFallback = true
            NSLog("[\(logTag)] 8-BIT FALLBACK — asked for %@, VideoToolbox delivered %@; banner: %@",
                  ChromaReadout.fourCC(sessionRequestedPixelFormat), ChromaReadout.fourCC(format), banner)
            onEightBitFallback?(banner)
        }

        // Step 4: WHEPFrameRouter.deliver — promote → LiveClock → renderer.enqueue. Called
        // synchronously on this (decode) queue, which is the handoff contract the router
        // documents; it does its own work there and never blocks on the render thread.
        onDecodedFrame?(pixelBuffer, pts)
    }

    /// One-shot PNG of a decoded frame, so "the counter is climbing" can be checked against
    /// actual pixels. This is a SANITY CHECK, not a colour-managed export: VideoToolbox
    /// picks the RGB conversion, unlike MetalVideoRenderer's ⌃⌥E, which tags the layer's
    /// source-derived colorspace. Judge geometry and content here, not code values.
    private func exportStill(_ pixelBuffer: CVPixelBuffer, width: Int, height: Int, format: OSType) {
        var image: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &image)
        guard status == noErr, let image else {
            NSLog("[\(logTag)] still export failed — VTCreateCGImageFromCVPixelBuffer (%d)", status)
            return
        }

        // The transport is in the FILENAME as well as the log lines: a tester exporting stills
        // from two sessions in one sitting otherwise gets two files distinguishable only by
        // their timestamp.
        let tag = logTag
        let filename = "Manifold_\(tag)_\(width)x\(height)_\(Int(Date().timeIntervalSince1970)).png"
        // Preferences (and its security-scoped bookmark) is main-thread state. `tag` is copied
        // into the closure rather than read through `self`, so this hop retains nothing of ours.
        DispatchQueue.main.async {
            Preferences.shared.withExportDirectory { directory in
                let url = directory.appendingPathComponent(filename)
                guard let destination = CGImageDestinationCreateWithURL(
                    url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                    NSLog("[\(tag)] still export failed — destination create")
                    return
                }
                CGImageDestinationAddImage(destination, image, nil)
                if CGImageDestinationFinalize(destination) {
                    NSLog("[\(tag)] still exported → %@ (%dx%d, decoded as %@)",
                          url.path, width, height, Self.formatName(format))
                } else {
                    NSLog("[\(tag)] still export failed — PNG finalize")
                }
            }
        }
    }

    // MARK: - (2) Access unit → CMSampleBuffer

    private func makeSampleBuffer(accessUnit: Data,
                                  formatDescription: CMFormatDescription,
                                  pts: CMTime,
                                  dts: CMTime) -> CMSampleBuffer? {
        // The AVCC bytes are COPIED into a block buffer the sample buffer owns rather than
        // aliased. Synchronous decode would make aliasing safe today, but a sample buffer
        // that outlives its backing Data is the kind of bug that only shows up under load.
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                        memoryBlock: nil,
                                                        blockLength: accessUnit.count,
                                                        blockAllocator: kCFAllocatorDefault,
                                                        customBlockSource: nil,
                                                        offsetToData: 0,
                                                        dataLength: accessUnit.count,
                                                        flags: 0,
                                                        blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            NSLog("[\(logTag)] CMBlockBufferCreateWithMemoryBlock failed (%d)", status)
            return nil
        }

        status = accessUnit.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(with: base,
                                                 blockBuffer: blockBuffer,
                                                 offsetIntoDestination: 0,
                                                 dataLength: accessUnit.count)
        }
        guard status == kCMBlockBufferNoErr else {
            NSLog("[\(logTag)] CMBlockBufferReplaceDataBytes failed (%d)", status)
            return nil
        }

        // The caller's timestamps, passed through unexamined. An invalid DTS is a legitimate
        // value here, not a placeholder: CoreMedia reads it as "decode order == presentation
        // order", which is what a transport that carries no DTS is actually asserting.
        // Duration is unknown — neither transport supplies one per access unit, and the
        // renderer selects on PTS alone, so a fabricated one would be a guess nothing reads.
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: pts,
                                        decodeTimeStamp: dts)
        var sampleSize = accessUnit.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                           dataBuffer: blockBuffer,
                                           formatDescription: formatDescription,
                                           sampleCount: 1,
                                           sampleTimingEntryCount: 1,
                                           sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 1,
                                           sampleSizeArray: &sampleSize,
                                           sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else {
            NSLog("[\(logTag)] CMSampleBufferCreateReady failed (%d)", status)
            return nil
        }
        return sampleBuffer
    }

    // MARK: - Helpers

    private func mutateStats(_ body: (inout Stats) -> Void) {
        lock.lock(); body(&stats); lock.unlock()
    }

    /// FourCC as text — '420v', 'x420', etc. Cheaper to read in a log than a decimal OSType.
    static func formatName(_ format: OSType) -> String {
        guard format != 0 else { return "none" }
        let bytes = [UInt8((format >> 24) & 0xFF), UInt8((format >> 16) & 0xFF),
                     UInt8((format >> 8) & 0xFF), UInt8(format & 0xFF)]
        let text = String(bytes: bytes, encoding: .ascii) ?? "?"
        return text.allSatisfy { $0.isASCII && !$0.isNewline } ? "'\(text)'" : "\(format)"
    }
}
