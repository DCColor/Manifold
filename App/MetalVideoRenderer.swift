import Foundation
import AppKit          // E2: NSScreen — EDR headroom query
import Metal
import CoreVideo
import CoreMedia
import QuartzCore
import ImageIO
import StillImageInfo
import UniformTypeIdentifiers
import ManifoldCore   // ScrubProducerFlags.stats — gates the [SETTLE] measurement
#if DEBUG
import CryptoKit     // ⚠️ SPIKE — SHA-256 for the [CSPROBE] source-vs-dest verdict.
#endif
import ManifoldCore      // UnfairLock — priority-donating lock for the live frame queue
import ColorimetryModel   // SourceColorProvenance — the source colour tier the readout prints
import SyncCalibration   // calibration mode's flash detector (docs/AUDIO_RESAMPLER_DESIGN.md §19.10)
import FrameQueuePolicy  // the paused-picture rules: which end a full queue trims, when the seek fallback may draw
import LUTCube           // colour S6: the Interpretation LUT's tables (docs/COLOR_MANAGEMENT_FINDINGS.md §6.11)
import FileScan          // interlaced I4: the window's field view (docs/INTERLACED_FINDINGS.md §14)
import PictureGeometry   // a file's orientation, applied in the offscreen pass (docs/BUGS.md, iPhone clips, 2026-10-29)
import OutputPacing      // the DeckLink output pacer's rate and statistics (docs/DISPLAY_LINK_PER_WINDOW_PLAN.md §4.4)
import FrameShareFormat  // Export Frame's and Share Frame's file name, Share Frame's SDR JPEG (Robbie, 2026-11-15)

// `UnfairLock` used to be defined here. It now lives in ManifoldCore (Sources/ManifoldCore/
// UnfairLock.swift) because LiveClock needs the same primitive and ManifoldCore cannot depend on
// the App layer. Hoisted rather than copied — see that file for the inversion argument and the
// "nothing slow under this lock" rule that keeps donation from backfiring.

/// Matches the shader's ColorParams struct (memory layout).
private struct ColorParams {
    var a: Float  // Cr -> R
    var b: Float  // Cb -> G
    var c: Float  // Cr -> G
    var d: Float  // Cb -> B
    var isFullRange: Int32        // 0 = video/legal (expand), 1 = full (passthrough)
    var chromaConvention: Int32   // full-range only: 0 = full-swing (÷255), 1 = Resolve (×219/224)
    /// Stage 3b S1 (D4): +½ luma pixel in normalized u for x422 (co-sited 4:2:2 chroma); exactly 0
    /// for every other format, so x420 and x444 take the arithmetic they always did.
    var chromaShiftU: Float = 0
    /// 1 = this buffer was widened from an 8-bit source (`SourceBitDepth`): the shader takes each sample
    /// to exactly ×4 (clears the two low bits) before anything else. 0 for every other buffer, which
    /// then takes the arithmetic it always did. §6.10, *8-bit sources mapped exactly ×4*.
    /// 2 = the same, from a full-range H.264 / HEVC file or stream (`ChromaSubsampling.isFullRangeTwin`): its white is 8-bit 255, which
    /// ×4 makes 1020, so the shader's full-range branch divides by 1020 instead of 1023.
    var eightBitSource: Int32 = 0
    /// Interlaced I3: 1 = this x420 buffer is a woven interlaced picture, so the shader reconstructs each line's chroma
    /// from its own field (`InterlacedChroma`, FileScan). 0 for every other buffer, which takes the arithmetic it always did.
    var fieldChroma: Int32 = 0
}

/// Matches the shader's CropRect struct (memory layout). The ACTIVE PICTURE's uv range inside the
/// decoded buffer, bound to the offscreen pass's VERTEX stage at buffer(0). `.identity` (0,0,1,1)
/// is what every source without a cropping `clap` binds, so those files render byte-for-byte what
/// they rendered before the crop existed.
private struct CropRect {
    var u0: Float
    var v0: Float
    var u1: Float
    var v1: Float
    static let identity = CropRect(u0: 0, v0: 0, u1: 1, v1: 1)
}

/// Matches the shader's PictureOrient struct (memory layout): `PictureOrientation.sampling`, bound to the offscreen pass's
/// VERTEX stage at buffer(1). `.identity` (1 0 0 1) is what every unrotated file binds, and it reproduces the texture
/// coordinates the pass computed before orientation existed, bit for bit.
private struct PictureOrient {
    var m00: Float
    var m01: Float
    var m10: Float
    var m11: Float
    init(_ o: PictureOrientation) {
        let m = o.sampling
        m00 = Float(m.m00); m01 = Float(m.m01); m10 = Float(m.m10); m11 = Float(m.m11)
    }
}

/// Matches the shader's WaveformParams struct (memory layout). GPU waveform prototype.
private struct WaveformParams {
    var width: UInt32      // source (offscreen) width
    var height: UInt32     // source (offscreen) height
    var scopeW: UInt32     // histogram column buckets
    var bins: UInt32       // luma bins (histogram rows)
    var rowStride: UInt32  // process every rowStride-th source row
    var kr: Float          // YCbCr luma coeff for R (from source colorMatrixCode)
    var kb: Float          // YCbCr luma coeff for B
}

/// Matches the shader's ParadeParams struct (memory layout). GPU RGB parade. Same layout
/// as WaveformParams; kept separate for the clearer `colW` field name (per-channel width).
private struct ParadeParams {
    var width: UInt32      // source (offscreen) width
    var height: UInt32     // source (offscreen) height
    var colW: UInt32       // per-channel column buckets
    var bins: UInt32       // value bins (histogram rows)
    var rowStride: UInt32  // process every rowStride-th source row
}

/// Matches the shader's VectorscopeParams struct (memory layout). GPU vectorscope — a
/// square plane×plane 2-D chroma histogram (different geometry from the value histograms).
private struct VectorscopeParams {
    var width: UInt32       // source (offscreen) width
    var height: UInt32      // source (offscreen) height
    var plane: UInt32       // square chroma-plane side
    var rowStride: UInt32   // process every rowStride-th source row
    var chromaScale: Float  // chromaScaleFrac — chroma units → fraction of the plane
    var kr: Float           // YCbCr luma coeff for R (from source colorMatrixCode)
    var kb: Float           // YCbCr luma coeff for B
}

/// Matches the shader's CIEParams struct (memory layout). GPU CIE chromaticity scope — a
/// planeW×planeH 2-D u'v' histogram. `curve` and `rgbToXYZ` come from `ColorimetryTable` (colour S3):
/// the shader holds no primaries of its own. u/v Min/Max are the u'v' plane bounds.
private struct CIEParams {
    var width: UInt32          // source (offscreen) width
    var height: UInt32         // source (offscreen) height
    var planeW: UInt32         // histogram width  (u' axis)
    var planeH: UInt32         // histogram height (v' axis)
    var curve: Int32           // `ScopeCurve`: 0 = γ2.4, 13 = sRGB, 16 = PQ, 18 = HLG
    var useUV: UInt32          // 1 = u'v' (Stage A; xy deferred)
    var uMin: Float            // u' plane lower bound
    var uMax: Float            // u' plane upper bound
    var vMin: Float            // v' plane lower bound
    var vMax: Float            // v' plane upper bound
    /// Linear source RGB → XYZ, row-major, from the source's primaries in the table.
    var rgbToXYZ: (Float, Float, Float, Float, Float, Float, Float, Float, Float)
}

/// Matches the shader's RGBToV210Params struct (memory layout). DeckLink RGB→v210 (10-bit YUV
/// 4:2:2) convert — src (offscreen) and dst (DeckLink output) dimensions are decoupled so a
/// native-res mismatch clamps rather than reads out of bounds. `dstRowWords` = v210 rowBytes / 4.
private struct RGBToV210Params {
    var srcWidth: UInt32
    var srcHeight: UInt32
    var dstWidth: UInt32
    var dstHeight: UInt32
    var dstRowWords: UInt32
    var kr: Float          // YCbCr matrix luma coeff for R (from source colorMatrixCode)
    var kb: Float          // YCbCr matrix luma coeff for B
    /// `V210ChromaMode` of the frame being converted (Stage 3b S1): pair average for 4:2:0 (as
    /// before), the co-sited sample for 4:2:2, the D3 halfband for 4:4:4.
    var chromaMode: UInt32 = V210ChromaMode.pairAverage.rawValue
    /// Colour S7, D4: 1 → convert the picture's P3 primaries to Rec.2020 before the YCbCr encode (SDI only), 0 → the
    /// pixels as they are (the pre-S7 kernel, by construction).
    var gamutConvert: UInt32 = 0
    /// The picture's curve (`ScopeCurve`), decoded before `gamutMatrix` and re-encoded after.
    var gamutCurve: Int32 = 0
    /// Linear rendered-P3 → linear Rec.2020, row-major (`SDIPrimariesConversion.matrix`).
    var gamutMatrix: (Float, Float, Float, Float, Float, Float, Float, Float, Float) = (1, 0, 0, 0, 1, 0, 0, 0, 1)
    /// SDI scaling (§6.11, *SDI scaling*): the picture's rectangle in the output and the resample's tap counts. Read
    /// only by the placed kernels; the native `rgbToV210` never reads them.
    var picX: UInt32 = 0
    var picY: UInt32 = 0
    var picW: UInt32 = 0
    var picH: UInt32 = 0
    var tapsH: UInt32 = 0
    var tapsC: UInt32 = 0
    var tapsV: UInt32 = 0
}

/// Colour S7 (D1): what a rendered frame goes out with — its output signal, and the YCbCr matrix code its v210 is
/// encoded with. Installed on the render thread with the colour state, carried with the frame through the offscreen
/// ring and the v210 staging, and handed to the bridge with the pixels, so the tag and the pixels are one frame's.
struct FrameOutputState: Equatable {
    var signal: OutputSignal
    var v210MatrixCode: Int?

    static let initial = FrameOutputState(signal: .sdr709, v210MatrixCode: nil)
}

/// The v210 uniforms for a frame: its matrix, its chroma, and D4's conversion when its signal asks for one.
private func makeV210Params(srcWidth: Int, srcHeight: Int, dstWidth: Int, dstHeight: Int, rowBytes: Int,
                            chroma: ChromaSubsampling?, output: FrameOutputState) -> RGBToV210Params {
    let m = ycbcrKrKb(forMatrixCode: output.v210MatrixCode)
    var params = RGBToV210Params(srcWidth: UInt32(srcWidth), srcHeight: UInt32(srcHeight),
                                 dstWidth: UInt32(dstWidth), dstHeight: UInt32(dstHeight),
                                 dstRowWords: UInt32(rowBytes / 4), kr: m.kr, kb: m.kb,
                                 chromaMode: V210ChromaMode(carrying: chroma).rawValue)
    if let c = output.signal.primariesConversion {
        let g = c.matrix.flatMap { $0.map(Float.init) }
        params.gamutConvert = 1
        params.gamutCurve = c.curve.rawValue
        params.gamutMatrix = (g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7], g[8])
    }
    return params
}

/// BT YCbCr matrix (Kr, Kb) selected STRICTLY by the source CICP matrix-coefficient code (D5) —
/// never inferred from primaries. The table is `YCbCrMatrix` (ColorimetryModel, unit-tested), shared
/// with the scope header label and the live buffer tags so the three cannot disagree:
///   matrixCode 1 (709)       → Kr 0.2126, Kb 0.0722   (also nil / 2 / unknown)
///   matrixCode 9 (2020)      → Kr 0.2627, Kb 0.0593
///   matrixCode 5 or 6 (601)  → Kr 0.299,  Kb 0.114    (5 = BT.470BG, same matrix as 6)
/// Feeds the waveform and vectorscope maths and the DeckLink RGB→v210 encode.
private func ycbcrKrKb(forMatrixCode code: Int?) -> (kr: Float, kb: Float) {
    let m = YCbCrMatrix(cicp: code)
    return (m.kr, m.kb)
}

/// Renders decoded NV12 video frames to a CAMetalLayer, presentation-timed:
/// the tap enqueues frames (with PTS); a CVDisplayLink draws the frame matching
/// the current playback clock each display refresh. Engine-agnostic — it knows
/// nothing about FrameEngine, only a clock closure returning the current time.
final class MetalVideoRenderer {

    // E1 (was M3b), and the OFFSCREEN DECISION OF 2026-12-11. Two formats, read this before changing either.
    //
    // `renderPixelFormat` (rgba16Float) is the DRAWABLE's format: the EDR container Apple specifies for extended
    // dynamic range, and the CAMetalLayer's. The window's display copy writes it. It replaced
    // rgb10a2Unorm (E1) because a unorm target hardware-clamps to [0,1] and EDR *is* values above 1.0 (the legal gray
    // ramp already peaks at 1.000977, which rgb10a2 destroyed on every frame).
    //
    // `offscreenPixelFormat` (rgba32Float) is the OFFSCREEN RING's format: the picture the scopes, the DeckLink v210
    // convert, the exports and the display copy all read. It was rgba16Float too until 2026-12-11. The field view's
    // texture takes the same format (`encodeFieldView`): into a half target its float4 `write` truncated toward zero.
    //
    // ⚠️ WHY FLOAT32, AND WHY THE E1 REJECTION WAS REVERSED (Robbie, 2026-12-11; docs/BUGS.md "scope combing").
    // E1 rejected an rgba32Float offscreen because it "doubles hot-path bandwidth and offscreen memory to erase noise
    // the prior container was itself manufacturing": the half grid is not aligned to the 10-bit grid, so exports and
    // SDI could land ±1 code away, symmetric and sub-LSB. That noise turned out NOT to be harmless for the scopes. The
    // waveform rebuilds luma from the stored R′G′B′; with half storage each pixel's three channels round differently,
    // so pixels of one 10-bit code spill into the neighboring luma bin. For a video-range source the range expansion
    // leaves 147 of the 1024 bins empty by arithmetic, and the spill turned those gaps into low-count bins at a 7-bin
    // period: regular dim rows (combing) in the waveform on real footage, which no trace-building rule could separate
    // from real data. In float32 no pixel left its code's bin except at the codes on or next to a bin's rounding tie
    // (210, 502, 794 and their neighbors), which the kernels' binning rule now places deterministically (`scopeBin` in
    // PassthroughShader.metal; docs/BUGS.md, "rounding-tie").
    //   Measured (M4 Max, ProRes 422 HQ, scopes open), half → float32:
    //   - tester footage, waveform dim rows on screen at a 561-row plot: 83–127 → 0–4 per frame;
    //   - render GPU per frame: +0.2 ms at UHD 23.976 to 119.88, +0.8 ms at 8K; scope GPU time unchanged;
    //   - memory: the 2-texture ring 133 → 265 MB at UHD, 531 → 1,062 MB at 8K, PER WINDOW (docs/BUGS.md: watch
    //     on lower-memory Macs);
    //   - no change in dropped or late frames on the window or on SDI;
    //   - SDI v210 byte-identical with no LUT; through an Interpretation LUT ±1 code on 8 % of samples, and the
    //     float32 one is the exact rounding (luma 99.99 % against 94.07 % for half); Export Frame ±1 code on 6–15 %
    //     of samples, each the single correct rounding of the fragment's value (half reached 0.75 code); the window
    //     ±1 8-bit level on 2–7 % of samples (its linear resample now reads unrounded texels).
    //
    // The passthrough fragment for a float32 target returns float4 (`passthroughFragmentF32`): stored exactly, no
    // narrowing. For a half target it must return half4, rounded in the shader (the ROP truncates; see the note above
    // `passthroughFragment` in PassthroughShader.metal). The display copy and Reference sample the offscreen with a
    // LINEAR filter, which on a float32 texture needs `supports32BitFloatFiltering`: expected on every Apple silicon
    // Mac (Apple7 and later), checked only on an M4 Max; a GPU without it keeps the rgba16Float offscreen and today's fragment, and says so once
    // (`[OFFSCREEN]`). The scopes and the DeckLink kernels `read()` the offscreen as float and do not care about
    // its format. The CPU readback (export) does: see `readbackBytesPerPixel` and `rgba32FloatToRGBA16`.
    static let renderPixelFormat: MTLPixelFormat = .rgba16Float

    /// Bytes per pixel of `renderPixelFormat` (4 × half). The CPU readback sizes its rows with
    /// `readbackBytesPerPixel(_:)`, from the texture's own format: an inline `width * 4` once silently under-read a
    /// float target (half a row per row).
    static let renderBytesPerPixel: Int = 8

    /// True when the offscreen ring is rgba32Float: always, unless the GPU cannot filter 32-bit float textures
    /// (`supports32BitFloatFiltering`), which the window's display copy and Reference need. See the decision above.
    static let offscreenIsFloat32: Bool = MTLCreateSystemDefaultDevice()?.supports32BitFloatFiltering ?? false
    /// The offscreen ring's format. See the decision above.
    static let offscreenPixelFormat: MTLPixelFormat = offscreenIsFloat32 ? .rgba32Float : renderPixelFormat
    /// The passthrough fragment that writes `offscreenPixelFormat` (float4 for float32, half4 for the half fallback).
    static let passthroughFragmentName = offscreenIsFloat32 ? "passthroughFragmentF32" : "passthroughFragment"

    /// Bytes per pixel of a texture the CPU reads back (`readback`): 16 for rgba32Float, else `renderBytesPerPixel`.
    static func readbackBytesPerPixel(_ format: MTLPixelFormat) -> Int { format == .rgba32Float ? 16 : renderBytesPerPixel }
    /// The raw-readback file extension for a row stride: `rgba32f` for float32 rows, `rgba16f` for half rows.
    static func readbackExtension(width: Int, bytesPerRow: Int) -> String { bytesPerRow >= width * 16 ? "rgba32f" : "rgba16f" }

    let metalLayer = CAMetalLayer()

    /// Returns the current playback time in seconds. Set by the owner before start().
    var clock: (() -> Double)? { didSet { wakeDisplayLink() } }

    /// Returns true when transport is PAUSED (synchronizer rate 0). Read per-refresh on
    /// the render thread (thread-safe accessor). Gates the post-seek one-shot render (see
    /// displayTick) to the paused state ONLY — normal playback keeps the strict pts<=now
    /// selection untouched. When nil, defaults to paused (safe: the relaxation is a
    /// one-shot and only fires right after a flush anyway).
    var isPausedProvider: (() -> Bool)? { didSet { wakeDisplayLink() } }

    /// Called on the CVDisplayLink render thread at the END of every renderPixelBuffer —
    /// i.e. every time the offscreen texture is updated to a new displayed frame (normal
    /// playback, paused refresh, AND the post-seek relaxed render). Lets the scopes couple
    /// their sampling to the render instead of a free-running timer, eliminating the
    /// timer/render misalignment latency. The callback must NOT block: it just triggers the
    /// scopes, which commit their own compute command buffers (the render never waits on
    /// scope work). Set by the owner; same set-on-main / read-on-render-thread pattern as
    /// the providers above. Fires only when the offscreen was actually written (after the
    /// render command buffer is committed — a bailed render doesn't signal).
    var onFrameRendered: (() -> Void)?

    /// Returns the engine's effective full-range flag (override + source range).
    /// Read per-frame on the render thread; the engine's accessor is thread-safe.
    /// When nil, defaults to video/legal (expand).
    var isFullRangeProvider: (() -> Bool)?

    /// Called at the TOP of every display tick, before a frame is selected — the hook a PULL
    /// source needs to put a frame in the queue on our clock rather than pushing on its own.
    /// (NDI's FrameSync works this way: it holds the jitter buffer and hands over whatever frame
    /// is current when we ask.) Runs on the CVDisplayLink thread, so it must not block: an
    /// implementation may only do the cheap capture + enqueue, never wait on the network.
    /// Nil for push sources (file playback), which are unaffected by this.
    var onDisplayTick: (() -> Void)? { didSet { wakeDisplayLink() } }

    #if DEBUG
    /// Measurement only, DEBUG only (pre-ship review: docs/BUGS.md). Called on the CVDisplayLink
    /// thread each time a queued frame is selected for display, with its PTS and how many older due
    /// frames were discarded unseen on the same tick. NDI installs it to log how long its pictures
    /// actually wait between pull and display — the quantity its picture delay is supposed to set.
    /// Must not block. Nil otherwise.
    var onFrameSelected: ((_ pts: Double, _ skipped: Int) -> Void)?

    /// Measurement only, DEBUG only — `[AV-LAG]`, listed for pre-ship removal (docs/BUGS.md, "SRT:
    /// the picture drifts from its own timestamps"). Given the live clock's `now()`, returns the
    /// audio content being heard minus that `now()`, in seconds (the engine's `liveAudioDrift`), or
    /// nil with no live audio. Called at most once a second on the CVDisplayLink thread.
    var avLagAudioMinusClock: ((Double) -> Double?)?
    /// One sampled tick awaiting its drawable's on-glass time. Render thread only: set in
    /// `performDisplayTick`, consumed by `presentDrawable` in the same tick, cleared after it.
    private var avLagProbe: (tick: Double, now: Double, audioMinusClock: Double, pts: Double)?
    private var avLagLastSample: Double = 0
    /// [AV-CONTENT] (pre-ship removal, docs/BUGS.md): the last selected PTS and whether it was a
    /// flash-beep fixture flash (a full-white frame over black). Render thread only.
    private var avContentLastPts = -Double.infinity
    private var avContentLastWasFlash = false
    #endif

    /// CALIBRATION MODE's flash detector (docs/AUDIO_RESAMPLER_DESIGN.md §19.2, §19.10). SHIPS, in
    /// every configuration, and exists only while calibration is on: the window's
    /// `SyncCalibrationModel` installs one at start and removes it at stop. With none installed a
    /// tick costs one lock and a nil test — no sampling, no buffer, no timer.
    ///
    /// On each NEW selected frame it samples the 16 × 16 luma grid; on the first frame of a flash it
    /// reads `heard(now)` (the engine's heard − clock, O included, and the line offset that figure
    /// added back, from one read: §19.15) and calls `onFlash(pts, read)`.
    /// Both closures run on the CVDisplayLink thread and must not block.
    final class CalibrationFlashTap {
        let detector = FlashDetector()
        let heard: (Double) -> FrameEngine.LiveAudioCalibrationRead?
        let onFlash: (_ pts: Double, _ read: FrameEngine.LiveAudioCalibrationRead) -> Void
        init(heard: @escaping (Double) -> FrameEngine.LiveAudioCalibrationRead?,
             onFlash: @escaping (Double, FrameEngine.LiveAudioCalibrationRead) -> Void) {
            self.heard = heard; self.onFlash = onFlash
        }
    }
    private let calibrationLock = UnfairLock()
    private var calibrationFlashStorage: CalibrationFlashTap?
    /// Set on main by calibration's start and stop; read once per display tick.
    var calibrationFlash: CalibrationFlashTap? {
        get { calibrationLock.lock(); defer { calibrationLock.unlock() }; return calibrationFlashStorage }
        set { calibrationLock.lock(); calibrationFlashStorage = newValue; calibrationLock.unlock(); wakeDisplayLink() }
    }

    /// The source's frame interval as the queue measures it (median of recent PTS deltas), seconds; 0
    /// until known. Calibration's spread rule and "Get Sync Clip…" read it. Any thread.
    var measuredFrameInterval: Double {
        queueLock.lock(); defer { queueLock.unlock() }
        return cachedFrameInterval
    }

    /// One display tick's view of the frame queue, as the live control loop needs to see it.
    ///
    /// Every field is captured in ONE `queueLock` critical section (the same one that performs
    /// selection), so they are mutually consistent: `hadEligibleFrame` describes the very
    /// selection that produced the `oldest`/`newest` edges reported alongside it. Sampling them
    /// separately would let the queue change between reads and hand the clock a state that never
    /// actually existed.
    struct DepthSample {
        /// Seconds of buffered lead ahead of the clock (`newestQueuedPTS − now`, half-frame
        /// corrected). The control loop's regulated signal.
        let spanSeconds: Double
        /// Queued frame count AFTER this tick's consumption.
        let count: Int
        /// PTS of the oldest queued frame, or nil if the queue is empty. The freeze guard's
        /// evidence: how far ahead of the clock the NEAREST reachable frame sits.
        let oldestPTS: Double?
        /// PTS of the newest queued frame, or nil if the queue is empty. What a coarse re-anchor
        /// positions the clock relative to.
        let newestPTS: Double?
        /// Whether a frame satisfied `pts <= now` on this tick. False with a NON-EMPTY queue is
        /// the freeze signature — normal for a tick or two between frames, pathological when sustained.
        let hadEligibleFrame: Bool
    }

    /// Buffer-depth telemetry for LIVE sources: called once per display tick, AFTER the queue is
    /// unlocked. The live source forwards this to its `LiveClock` control loop (ManifoldCore can't
    /// read the renderer, so the queue state is PUSHED from here). Nil for file/NDI — a pure no-op
    /// for them. Set on main by the live source's start(); cleared on stop().
    var onDepthSample: ((DepthSample) -> Void)?

    /// The queue hit `maxQueued` on enqueue — under a live source, by definition excess buffer.
    /// Called on the SOURCE thread, AFTER `queueLock` is released, with the newest queued PTS and
    /// the post-trim count. The live source forwards it to `LiveClock.overflowReanchor`, which
    /// moves the CLOCK (the only thing that removes latency) instead of relying on the drop-oldest
    /// trim (which removes none — see that method). Nil for file/NDI, where the shallow default
    /// bound is a plain backstop and there is no clock to re-anchor.
    var onQueueOverflow: ((_ newestPTS: Double, _ count: Int) -> Void)?

    /// LIVE sources only: while it returns a PTS, the live clock is measuring its start-up window and
    /// the picture is HELD — the tick selects and presents nothing, discards queued frames at or below
    /// that PTS unseen, and still pushes its depth sample. nil (the closure, or its value) = select as
    /// usual. Installed with `onDepthSample` by `LiveDisplayRoute`, removed with it.
    var presentationHoldFloor: (() -> Double?)? { didSet { wakeDisplayLink() } }

    /// Returns the engine's full-range chroma convention rawValue (0 = full-swing,
    /// 1 = Resolve). Read per-frame on the render thread (thread-safe accessor).
    /// Only affects the full-range path. When nil, defaults to 1 (Resolve).
    var chromaConventionProvider: (() -> Int32)?

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    /// Dedicated command queue for GPU scope compute (dispatchScopeKernel), SEPARATE from
    /// the render's commandQueue. This is the scope-latency fix: on the shared queue, a
    /// scope's compute buffer executed in-order AFTER the render buffer — which includes the
    /// present/vsync wait — so every scope cycle waited ~a frame behind the render and they
    /// piled up (~4:1 coalescing, 4–5 frames late). On its own queue, scope work runs
    /// CONCURRENTLY with renders instead of behind them, and — just as important — a render
    /// never waits behind scope buffers (removes the latent playback-delay risk).
    private let scopeCommandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    /// Colour S6, L1: the library the LUT pipelines are specialised from (`makeLUTInstall`).
    private let shaderLibrary: MTLLibrary
    /// ⚠️ EXPERIMENT 2 SCAFFOLD — the display-only copy stage that replaces the offscreen→drawable
    /// blit. Identity transform today; it exists to prove the structure is free and bit-exact.
    /// Optional so a failure to build it falls back to the blit rather than killing the renderer.
    private let displayCopyPipelineState: MTLRenderPipelineState?
    /// Colour S1 — the Reference display stage (`displayReferenceFragment`). A SEPARATE pipeline, so
    /// OS and Bypass keep `displayCopyPipelineState` and cannot change: they never bind this one.
    /// nil if it failed to build, in which case Reference falls back to the identity copy and the
    /// log says so once.
    private let displayReferencePipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache!

    // GPU scopes. Compute pipelines for the scope kernels + REUSABLE device histogram
    // buffers (shared storage so the CPU can read them back). Buffers grow on demand and
    // are never per-frame-allocated; each scope consumer gates to one in-flight compute at
    // a time, so reuse can't tear. (Waveform: Phase 1. Parade: Phase 2 — same pattern, one
    // buffer with 3 R/G/B regions.)
    private let waveformPipelineState: MTLComputePipelineState?
    private var histogramBuffer: MTLBuffer?
    private let paradePipelineState: MTLComputePipelineState?
    private var paradeHistogramBuffer: MTLBuffer?
    /// The YRGB parade's two histograms (0.9.5). ITS OWN, never `histogramBuffer` or `paradeHistogramBuffer`: each
    /// model gates only its own compute, so a waveform or parade in another slot would tear a shared buffer
    /// (docs/SCOPES_095_PLAN.md §1.4). Same pipelines as the waveform and the parade.
    private var yrgbLumaHistogramBuffer: MTLBuffer?
    private var yrgbRGBHistogramBuffer: MTLBuffer?
    private let vectorscopePipelineState: MTLComputePipelineState?
    private var vectorscopeHistogramBuffer: MTLBuffer?
    private let ciePipelineState: MTLComputePipelineState?
    private var cieHistogramBuffer: MTLBuffer?
    /// CIE scope mode: true = CIE 1976 u'v', false = CIE 1931 xy. Flipped live on main, from the CIE
    /// gear menu or the "CIE: Switch xy / u′v′" shortcut (no default key; `ShortcutCatalog`);
    /// read on main in computeCIEGPU. The CIE scope's graticule mirrors this (kept in sync by
    /// the toggle) so scatter + overlay agree on the mode.
    var cieUseUV: Bool = true

    // DeckLink output (D-real). A DEDICATED queue (like scopeCommandQueue) converts the readable
    // offscreen (rgb10a2) → 10-bit v210 on each render completion (PUSH model), into a DOUBLE-
    // BUFFERED pair of .shared staging buffers sized to the DeckLink OUTPUT frame (rowBytes*height).
    // The DeckLink callback thread only memcpys the FRONT buffer — no GPU wait there. All fields
    // guarded by deckLinkLock except the pipeline/queue (immutable after init).
    private let deckLinkPipelineState: MTLComputePipelineState?
    /// SDI scaling (§6.11, *SDI scaling*): a source that is not the mode's raster, placed 1:1 (`rgbToV210Placed`) or
    /// scaled (`sdiResampleVertical` then `rgbToV210Scaled`). The native pipeline above is untouched.
    private let deckLinkPlacedPipelineState: MTLComputePipelineState?
    private let deckLinkVerticalPipelineState: MTLComputePipelineState?
    private let deckLinkScaledPipelineState: MTLComputePipelineState?
    private let deckLinkCommandQueue: MTLCommandQueue
    /// Interlaced I4: the window's field view (`fieldViewKernel`), display only. nil → every view draws as Weave.
    private let fieldViewPipelineState: MTLComputePipelineState?
    private let deckLinkLock = NSLock()
    private var deckLinkStaging: [MTLBuffer] = []      // the ring (`deckLinkRingCount`); [frontIndex] is the newest
    private var deckLinkFrontIndex = 0
    private var deckLinkFrameReady = false             // front holds a complete converted frame

    // ── THE CARD GETS THE FRAME DUE AT ITS SLOT, NOT THE LATEST (docs/BUGS.md, 2026-10-26) ─────────────────────────
    // A frame reaches the front 0.5–11 ms after it is due (the display tick it renders on, then the convert). The card
    // used to take whatever was in front at its pull, so whenever its pull fell inside that spread the pulls landed on
    // either side of a swap: the same frame twice, then a skip. Measured: at 182 of 183 repeats the next frame was
    // already due and not yet in front. Now the converted frames are kept in a ring with their source pts, and while a
    // FILE plays the pull hands over the newest frame due at least `deckLinkPullMargin` before the slot's time, read
    // from a slot timeline that ignores the callback's own jitter. Paused (the clock still), a live source, or anything
    // the timed choice cannot serve gets the newest frame, as before.
    static let deckLinkRingCount = 4
    private var deckLinkSlotPts: [Double] = []         // per ring slot: source pts of its frame, NaN while empty/written
    private var deckLinkSlotSignal: [OutputSignal] = []
    private var deckLinkSlotSeq: [UInt64] = []         // completion order; the newest slot has the largest
    private var deckLinkSeq: UInt64 = 0
    /// Pull by time only for a file (`setDeckLinkPullByTime`, DeckLinkService with each source format). A live source
    /// keeps the newest-frame pull until the change is verified on a non-Cloudflare server (CLAUDE.md).
    private var deckLinkPullByTime = false
    /// One card frame in seconds (the output mode's), for the slot timeline. 0 = unknown: newest-frame pull.
    private var deckLinkCardFrame: Double = 0
    /// Slot timeline: each pull's host time less its slot index × one card frame, over the last 64 pulls. Its MINIMUM
    /// is the timeline: a callback is only ever late (measured: sd 1.3 ms, up to 26 ms late, two pulls 0.44 ms apart).
    private var deckLinkSlotOffsets: [Double] = []
    private var deckLinkLastPull: (host: Double, clock: Double)?
    private var deckLinkLastPullTimed = false
    /// The source pts of the frame last handed to the card: what is on the wire (`currentDeckLinkSourcePts`).
    private var deckLinkHandedPts: Double = .nan
    /// Stage 1c (docs/CARD_CLOCK_FINDINGS.md §10.22): whether the pull that handed it was timed, and a count of frames handed.
    private var deckLinkHandedTimed = false
    private var deckLinkHandSeq: UInt64 = 0
    /// Convert number of the live picture last handed, and the allowance (`liveSlotLocked`). `deckLinkLock`.
    private var deckLinkLiveSeq: UInt64 = 0
    private var deckLinkLiveReadyTicks = 1
    private var tickEdge = TickEdgeNudge()   // tick thread only
    private var deckLinkPullTimedNow = false
    /// Export Diagnostics' card-hold rule (`CardHoldFilter`, ManifoldCore): which timed repeats are counted. `deckLinkLock`.
    private var deckLinkHoldFilter = CardHoldFilter()
    /// Stage 1c follow-up (C6, §10.23): on a timed pull, the latest source time a frame may have and be due at this slot (the pull's
    /// target plus its hysteresis band). The picture's line: a frame is first shown at the first slot whose due time reaches its pts.
    private var deckLinkPullDueNow: Double = .nan
    private var deckLinkHandedDue: Double = .nan
    /// B5 (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §5.3, 0.9.3): an audio-only file on the card's clock. The output carries a held
    /// picture (the file's card, or black), and each fill asks `noteDeckLinkVirtualPull` for the frame a matched-rate file would
    /// show at that slot: a card-frame grid on the content clock, one frame per slot while playing. The bridge's runs, Stage 2's
    /// picture line and the card lock read it as any file's frames (`currentDeckLinkHanded`).
    private var deckLinkVirtual = false
    /// The virtual timeline's state and decision (`VirtualTimeline`, OutputPacing): its anchor, its own slot-time history and the
    /// frame last handed, with the 1 ms hysteresis at the half-frame edge (0.9.7). Its anchor is the clock wherever the timeline last
    /// restarted (a park, a seek, a step, a loop's wrap): a grid counted from content 0 put the first frame after a park off the grid
    /// (1905.000 s at 23.976) before the play position, where the reader has no sound (chain 28, §10.31). `deckLinkLock`.
    private var deckLinkVirtualTimeline = VirtualTimeline()
    /// Recent display-tick intervals while output runs; their median sets the pull margin.
    private var deckLinkTickIntervals: [Double] = []
    private var deckLinkLastTick: Double = 0
    #if DEBUG
    /// [CADENCE] (MANIFOLD_DECKLINK_CADENCE_LOG=1): the host time the front buffer last changed. Measurement only.
    private var deckLinkFrontSwapHost = Double.nan
    func deckLinkFrontForCadence() -> (pts: Double, host: Double, swapAgoMs: Double, clock: Double) {
        let source = clock?() ?? .nan
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        let now = CACurrentMediaTime()
        let handed = deckLinkHandedPts.isFinite ? deckLinkHandedPts : deckLinkFrontPts
        return (deckLinkFrameReady ? handed : .nan, now, (now - deckLinkFrontSwapHost) * 1000, source)
    }
    /// [CADENCE] every front swap: its host time and source pts, so a frame that was in front between two pulls and
    /// never pulled can be told from one that never reached the front.
    /// `=2` (the card-pull measurement build, `CardPullPhaseLog`) keeps these lines too, so the soak tools that read them still do.
    static let cadenceLog = ["1", "2"].contains(ProcessInfo.processInfo.environment["MANIFOLD_DECKLINK_CADENCE_LOG"] ?? "")
    /// The tick thread's own (`displayTick`), `=2` only: the tick before's host, this tick's interval and the tick before's
    /// duration, for [TICKPHASE] and [LATE-SWAP].
    private var ppLastTickHost = Double.nan
    private var ppTickInterval = Double.nan
    private var ppPrevTickDuration = Double.nan
    /// Test switch (§9.2), `MANIFOLD_DECKLINK_LATE_SWAP_AT="120,247:2,374:ms6"`, parsed like `MANIFOLD_DECKLINK_SLIP_AT`
    /// (`LateSwapSchedule`). Each entry fires once, at the first new frame at or past its content time while playing at 1× with
    /// output on: ticks mode withholds that frame from the window's selection for n pacer ticks (a late swap, as a tick crossing
    /// its due time makes one); `msN` delays its publish to the DeckLink ring by N ms (a slow convert). Read once, at init.
    static let lateSwapEntries = LateSwapSchedule.parse(ProcessInfo.processInfo.environment["MANIFOLD_DECKLINK_LATE_SWAP_AT"] ?? "")
    static let lateSwapArmed = !lateSwapEntries.isEmpty
    /// Tick thread only, under `queueLock`.
    private var lateSwapTickEntries = MetalVideoRenderer.lateSwapEntries.filter { if case .ticks = $0.mode { return true }; return false }
    private var lateSwapHold: (pts: Double, ticksLeft: Int)?
    /// The convert's completion; `lateSwapPublishLock`.
    private let lateSwapPublishLock = NSLock()
    private var lateSwapPublishEntries = MetalVideoRenderer.lateSwapEntries.filter {
        if case .publishDelay = $0.mode { return true }; return false
    }
    /// Test switch (Stage 2, docs/CARD_CLOCK_FINDINGS.md §10.29): `MANIFOLD_DECKLINK_SLIP_AT="120:-1,240:+1"` moves the timed pull's
    /// target by that many card frames once the source clock passes each time, for the rest of the session, which is what a slip of
    /// the card against the picture clock does: −1 hands one frame twice, +1 skips one. Under `deckLinkLock`.
    private var deckLinkSlipPending: [(at: Double, frames: Double)] = {
        (ProcessInfo.processInfo.environment["MANIFOLD_DECKLINK_SLIP_AT"] ?? "").split(separator: ",").compactMap { item in
            let p = item.split(separator: ":"); guard p.count == 2, let at = Double(p[0]), let f = Double(p[1]) else { return nil }
            return (at, f)
        }
    }()
    private var deckLinkSlipShift = 0.0
    #endif
    /// Option B, "plain B" (docs/WINDOW_PRESENT_PATH.md §4.5, §7.5): while the output pacer presents, the layer's
    /// `presentsWithTransaction` is false and a pacer present is `cb.present(drawable)` before the commit, with no
    /// `waitUntilScheduled` and no `CATransaction`, on every tick (a colour-state or resize tick included), and the present gate keeps
    /// one drawable spare at any display rate. Set on the tick thread only (`performDisplayTick`'s top). `MANIFOLD_PACER_PRESENT_TX`,
    /// read once, here (`PacerSwitches.presentUntransacted`). **Unset (or `=0`) is plain B, the 0.9.5 default alongside C+** (Robbie,
    /// 2026-11-20, after nights 6 and 7, docs/CARD_PULL_MARGIN.md §19–§20). `=1` restores the transactional present, a diagnostic
    /// off-switch. **Every configuration, Release included**, like C+: Release and Profile run this same code. Only the present-path
    /// measurement (`PresentTimingLog`, `MANIFOLD_PRESENT_TIMING`) and the [AV-LAG] probe around it are DEBUG.
    static let pacerPresentNoTx = PacerSwitches.presentUntransacted(ProcessInfo.processInfo.environment["MANIFOLD_PACER_PRESENT_TX"])
    /// Option C (docs/CARD_PULL_MARGIN.md §7 C): the output pacer holds its new-frame ticks' phase against the frames' due times.
    /// `MANIFOLD_PACER_PHASE`, read once, here (`PacerSwitches.phaseMode`). **Unset is C+ (2), the 0.9.5 default** (Robbie,
    /// 2026-11-19, after night 5, §18). `=1` is plain option C. `=0` is off: the pacer is made without a phase sample, so its loop
    /// runs `deadline += step` as before 0.9.5, and nothing below is computed. **Every configuration, Release included** (Robbie,
    /// 2026-11-19): Release and Profile run this same code, and the switch is a diagnostic off-switch in both, like
    /// `MANIFOLD_CARDLOCK_1B`. Only the card-pull measurement logging (`CardPullPhaseLog`, `[TICKPHASE]`, `[PULLPHASE]`) is DEBUG.
    static let pacerPhaseMode: Int = PacerSwitches.phaseMode(ProcessInfo.processInfo.environment["MANIFOLD_PACER_PHASE"])
    static let pacerPhaseEnabled = pacerPhaseMode >= 1
    /// C+ (docs/CARD_PULL_MARGIN.md §17.3), `MANIFOLD_PACER_PHASE` unset or `=2`: the renderer hands the pacer one value, the pull phase (the
    /// handed frame's lead at a timed pull plus the x of the tick that rendered it), and the pacer moves its phase earlier inside the
    /// guard band so the lead is at least P + 0.5 ms. The pull's selection and its margin are not touched: the value is read after
    /// the pull, from what it handed. Off (=1, =0): nothing below is recorded.
    static let pacerLeadEnabled = pacerPhaseMode == 2
    /// Option C: what this tick's selection saw, for the pacer to take right after the tick (the same thread: the pacer calls
    /// `displayTick` synchronously). Tick thread only.
    private var pacerPhaseSample: PacerPhaseSample = .inactive
    /// C+: a leaf lock (taken under `deckLinkLock` at the publish and the pull, and alone on the tick and pacer threads).
    private let pacerLeadLock = NSLock()
    /// C+: the x of each recent new-frame tick, by the frame's pts (tick thread writes; the publish reads). `pacerLeadLock`.
    private var pacerLeadTickX: [(pts: Double, x: Double)] = []
    /// C+: the x of the tick that rendered each ring slot's frame, written at the publish. `deckLinkLock`.
    private var deckLinkSlotX = [Double](repeating: .nan, count: MetalVideoRenderer.deckLinkRingCount)
    /// C+: this Play's pull phases (timed pulls that handed a new frame), cleared at every untimed pull. `deckLinkLock`.
    private var pacerLeadSamples: [Double] = []
    /// C+: their median once there are 4, for the pacer. `pacerLeadLock`.
    private var pacerLeadPullPhase: Double?
    /// Each ring slot's publish host, written beside the ring under `deckLinkLock` at the publish: C+'s pull phase reads it, and so
    /// does the DEBUG card-pull measurement's pull record (`MANIFOLD_DECKLINK_CADENCE_LOG=2`). Written only when one of them is on.
    private var deckLinkSlotPublishHost = [Double](repeating: .nan, count: MetalVideoRenderer.deckLinkRingCount)
    private var deckLinkConverting = false             // one-in-flight gate (push path)
    private var deckLinkActive = false                 // only convert while DeckLink output is running
    private var deckLinkOutputSize: (w: Int, h: Int)?  // DeckLink output frame dims (e.g. 3840x2160)
    private var deckLinkRowBytes = 0                   // v210 row stride (128-byte aligned), matches the frame
    private var deckLinkResMismatchLogged = false      // one-time native-res-mismatch log
    /// The source's declared pixel aspect for the SDI placement (D6), nil when undeclared. Written on main by
    /// `setSourceGeometry`, read by the convert; guarded by `deckLinkLock`.
    private var deckLinkPixelAspect: Double?
    /// Interlaced I2: the file is interlaced, so its SDI placement keeps the rows 1:1 (`SDIPlacement.fieldsKept`). Written
    /// on main by `setDeckLinkSourceInterlaced` (DeckLinkService, with each source format), read by the convert; guarded
    /// by `deckLinkLock`.
    private var deckLinkSourceInterlaced = false
    /// The placement last reported (edge-triggered, like the mismatch); guarded by `deckLinkLock`.
    private var deckLinkLastPlacement: SDIPlacement?
    /// The scaled path's taps and intermediate, rebuilt when the placement changes. Touched by the convert, which the
    /// one-in-flight gate serialises, so a frame's intermediate is never written while the previous frame reads it;
    /// and released, under `deckLinkLock`, once output has stopped and no convert is in flight
    /// (`endDeckLinkConvertLocked`, `stopDeckLinkOutput`; SDI scaling follow-up F5).
    private var deckLinkScaler: DeckLinkScaler?
    /// SDI scaling follow-up F1: how a picture that is not the mode fills it (Settings ▸ SDI scaling). Written on main by
    /// `setDeckLinkScaling`, read by the convert; guarded by `deckLinkLock`.
    private var deckLinkScaling: SDIScaling = .default

    /// D8: the placement of the picture in the output, each time it changes, on MAIN. nil when output stops.
    var onDeckLinkPlacement: ((SDIPlacement?) -> Void)?

    /// Set when the raster does not match the output frame and the card is therefore getting
    /// neutral, cleared when it matches again. Carries the sentence the UI shows; nil = matched.
    /// Delivered on MAIN, edge-triggered, installed by `DeckLinkService`.
    var onDeckLinkRasterMismatch: ((String?) -> Void)?
    /// D4b-2: SOURCE PTS (seconds) of the frame sitting in the FRONT v210 staging buffer — i.e. the
    /// frame the DeckLink fill block is handing to the card. NaN when no converted frame is ready.
    /// This is the number the whole A/V alignment hangs on: displayTick chooses a frame by PTS, and
    /// that PTS is carried through the convert and published HERE, alongside the pixels it belongs to,
    /// when the convert's GPU work completes and the buffer becomes the front. So "what is on the wire"
    /// and "what source time is on the wire" are published atomically under the same lock — the audio
    /// callback can never read a source time that belongs to a different frame than the one it's paired
    /// with. Guarded by deckLinkLock (written on a Metal completion thread, read on the SDK audio thread).
    private var deckLinkFrontPts: Double = .nan
    /// Colour S7 (D1): the output signal of the frame in the FRONT staging buffer, published with its pixels under
    /// `deckLinkLock`, so the fill block hands the card a frame and its own tag together.
    private var deckLinkFrontSignal: OutputSignal = .sdr709

    /// v210 row stride: 128-byte aligned, 48 px per 128 bytes. Matches IDeckLinkOutput
    /// RowBytesForPixelFormat(bmdFormat10BitYUV, width) (e.g. 3840 → 10240, no padding).
    static func v210RowBytes(width: Int) -> Int { ((width + 47) / 48) * 128 }

    // Offscreen render targets — the source of truth for display (1:1 blitted to the
    // drawable), frame export, and scopes. A RING (not a single texture): the render writes
    // into offscreenWriteIndex, then — once that render's GPU work COMPLETES — publishes that
    // index as offscreenReadableIndex. Consumers (export, CPU readback, GPU scopes) only ever
    // sample the readable buffer, i.e. a FULLY-written frame. This is what makes moving scope
    // compute to its own command queue SAFE:
    //   • read-after-write: readable is published in the render's completion handler, so a
    //     reader never sees a half-written frame (no cross-queue event needed).
    //   • write-during-read: the render's NEXT write targets a DIFFERENT ring texture, so a
    //     scope reading the readable buffer on its own queue can't race the render overwriting
    //     it — that buffer isn't reused until offscreenRingCount renders later (~2 frames),
    //     far longer than a scope's ~ms read.
    private static let offscreenRingCount = 2
    private var offscreenRing: [MTLTexture] = []
    private var offscreenSize: (w: Int, h: Int)?
    private var offscreenWriteIndex = 0             // render thread only
    private let offscreenIndexLock = NSLock()
    private var offscreenReadableIndex = -1         // guarded: set in render completion, read by consumers
    /// The chroma of the buffer rendered into the READABLE slot, published with the index under the
    /// same lock (Stage 3b S1). The offscreen is RGB; this is the only record of how much chroma the
    /// picture had, and the v210 output's reduction (`V210ChromaMode`) depends on it.
    private var offscreenReadableChroma: ChromaSubsampling?
    /// Colour S7 (D1): the output state the READABLE slot was rendered under, published with it the same way.
    private var offscreenReadableOutput = FrameOutputState.initial

    /// The most-recently-COMPLETED offscreen frame — the single source of truth for export,
    /// CPU readback, and GPU scopes. Nil until the first render completes. Same name as the
    /// old single texture, so all readers are unchanged; only renderPixelBuffer writes the
    /// ring directly.
    private var offscreenTexture: MTLTexture? { readableOffscreen()?.texture }

    /// The readable slot, the chroma rendered into it and the output state it was rendered under, read together so
    /// they are the same frame.
    private func readableOffscreen() -> (texture: MTLTexture, chroma: ChromaSubsampling?, output: FrameOutputState)? {
        offscreenIndexLock.lock(); defer { offscreenIndexLock.unlock() }
        guard offscreenReadableIndex >= 0, offscreenReadableIndex < offscreenRing.count else { return nil }
        return (offscreenRing[offscreenReadableIndex], offscreenReadableChroma, offscreenReadableOutput)
    }

    // Frame queue: PTS (seconds) + pixel buffer, ordered by PTS. Guarded by lock.
    private struct QueuedFrame { let pts: Double; let pixelBuffer: CVPixelBuffer; let color: StreamColorEdge? }
    private var frameQueue: [QueuedFrame] = []
    /// Which queued stream frames may be drawn yet (`StreamColorEdge`). Guarded by `queueLock`.
    private var colorGate = FrameColorGate()
    private let queueLock = UnfairLock()   // priority-donating; dissolves the live-path inversion
    /// Recent inter-frame PTS deltas (presentation order) + their cached median Δ, for the depth
    /// half-frame correction (see the depth read in performDisplayTick). Written in `enqueue`, read in
    /// `performDisplayTick` — BOTH under `queueLock`. The median is recomputed in `enqueue` (emit
    /// thread) so the render-thread depth read stays an O(1) load, honoring the priority-inversion
    /// discipline. Median+clamp keeps Δ stable (it's structural / fps-only) so the correction adds no
    /// jitter to the very signal it cleans.
    private var ptsDeltaHistory: [Double] = []
    private let ptsDeltaHistoryMax = 8
    /// Last-good median inter-frame interval Δ. 0 until ≥2 valid deltas seen — while 0 the correction
    /// is a no-op (+0), which is correct: with no cadence known yet, don't fabricate buffered lead.
    /// Only ever set from a valid median, so it never holds a rejected/outlier value.
    private var cachedFrameInterval: Double = 0
    /// Default queue bound (file/NDI path). Shallow on purpose — a file rides the synchronizer, not
    /// this buffer. A live source raises it via `maxQueuedOverride` for control-loop headroom.
    let defaultMaxQueued = 12   // bounded buffer; NDI sizes its picture-delay bound from it
    /// Live-path override for the queue bound. nil → `defaultMaxQueued`. Set on main by the live
    /// source's start() (e.g. 30) to give the LiveClock control loop room above the shallow file
    /// default; restored to nil on stop(). Evaluated inside `enqueue` under `queueLock`.
    var maxQueuedOverride: Int?
    private var maxQueued: Int { maxQueuedOverride ?? defaultMaxQueued }

    /// A FILE's decode pump asks this before decoding a frame (`VideoSinkGate`, 0.9.1, docs/BUGS.md, the 120 fps freeze):
    /// false while the queue is full, so the pump parks instead of handing over a frame the queue would have to evict.
    /// Live sources do not ask; their bound and its overflow report are unchanged.
    func queueHasRoom() -> Bool {
        queueLock.lock(); defer { queueLock.unlock() }
        return frameQueue.count < maxQueued
    }
    /// Called, outside `queueLock`, whenever frames leave the queue (a tick's selection, the paused relaxed render, a
    /// flush): resumes a file's pump parked on a full queue. Wired to the engine's `VideoSinkGate`.
    var onQueueRoom: (() -> Void)?
    #if MANIFOLD_CARDCLOCK
    /// ⚠️ PRE-SHIP REMOVAL, with `PumpWatch`: the queue's depth and bound for the freeze watch's gate line (docs/CARD_CLOCK_FINDINGS.md §10.14).
    func queueDepthForWatch() -> (count: Int, max: Int) {
        queueLock.lock(); defer { queueLock.unlock() }
        return (frameQueue.count, maxQueued)
    }
    #endif
    // A file's evictions (the backstop below): counted under `queueLock`, logged at most once a second from `enqueue`.
    private var fileEvictionsPending = 0
    private var fileEvictionsLastLog: CFTimeInterval = 0
    // The freeze guard (render thread only): the clock time at which a playing file's queue was first seen full with
    // every frame still in the future, and whether this episode has been logged. Log only; it changes nothing.
    private var freezeGuardSince: Double?
    private var freezeGuardReported = false

    /// Created and released on `linkQueue` only (see the idle note below).
    private var displayLink: CVDisplayLink?

    // ── THE LINK FOLLOWS THE WINDOW'S DISPLAY; SDI FOLLOWS NO DISPLAY (0.9.1, docs/DISPLAY_LINK_PER_WINDOW_PLAN.md) ───────
    //
    // The link used to be made on the active displays and never moved, so it ticked at the MAIN display's rate wherever
    // the window was (docs/BUGS.md, 2026-10-31). Now every link is pointed at the display the window is on: at bind, when
    // the window changes screen, when the displays are reconfigured, and on every new link (`makeDisplayLink`, so the
    // −6660 recreation lands there too). `retargetDisplayLink` is the one entry.
    //
    // ⚠️ AND WHILE THIS RENDERER FEEDS DECKLINK OUTPUT, THE LINK DOES NOT TICK AT ALL. Every SDI frame is made by this
    // render, so a window-paced render would make SDI depend on a desktop display. The `OutputPacer` ticks instead, at a
    // rate set by the card's mode and the source (§4.4), from `beginDeckLinkOutput` to `stopDeckLinkOutput`. ONE TICK
    // SOURCE AT A TIME: the switch runs on `linkQueue`, stopping one (which waits for its tick in flight) before starting
    // the other, so `performDisplayTick` stays on one thread at a time. The idle stop and wake act on whichever is active.
    /// The display the window is on, for every link. `linkQueue` only.
    private var linkTargetDisplay: CGDirectDisplayID?
    /// While output runs, the tick source. `linkQueue` only; nil otherwise.
    private var outputPacer: OutputPacer?

    // ── A PAUSED WINDOW STOPS ITS DISPLAY LINK ────────────────────────────────────────────────
    //
    // While paused with nothing to do, every tick finds no frame due and no one-shot armed, so the link
    // only burns wakeups: 120 a second per window, for nothing (docs/BUGS.md, 2026-10-24). After
    // `idleAfter` of such ticks the link stops; ANY input that could need a render wakes it, and nothing
    // else changes — the tick is the same code, the one-shots are the same one-shots.
    //
    // WHAT WAKES IT: every setter that arms a one-shot (refresh, immediate, colour state, drawable size,
    // geometry, flush/seek, clear), every `enqueue`, installing or removing a clock / pause provider / pull
    // hook / hold floor / calibration tap, and the engine's clock rate changing (Play, shuttle — wired in
    // `DeckRegistry.configure`). A NEW REASON TO RENDER WHILE PAUSED MUST COME THROUGH ONE OF THOSE, which
    // it already had to: a paused tick never rendered without a one-shot.
    //
    // WHAT NEVER IDLES: anything not paused (`isPausedProvider` must say true — every live route says
    // false), a pull source, a held live clock and a calibration tap.
    //
    // ⚠️ START AND STOP RUN ON `linkQueue`, NEVER MAIN. `primeDeckLinkFrame` arms a refresh from the
    // DeckLink queue and waits for its convert; if waking needed main, a start that main waits on would
    // time out to neutral. `CVDisplayLinkStop` waits for an in-flight callback, and the callback never
    // waits on `linkQueue` or holds `idleLock` across anything, so neither can deadlock the other. A stale
    // stop is dropped by the generation check: a wake after the decision bumps it.
    private let linkQueue = DispatchQueue(label: "com.graviton.manifold.displaylink")
    private let idleLock = NSLock()
    private var idleStopped = false          // idleLock
    private var wakeGeneration: UInt64 = 0   // idleLock
    private var lastActiveTick: CFTimeInterval = 0          // CVDisplayLink thread only
    private var lastSeenWakeGeneration: UInt64 = .max      // CVDisplayLink thread only
    private var nextRunningCheck: CFTimeInterval = 0   // idleLock
    private var lastTickAt: CFTimeInterval = 0         // idleLock; written by every tick (`noteIdleTick`)
    private static let idleAfter: CFTimeInterval = 0.5
    /// A link meant to run that has not ticked for this long is not running (a tick comes every 4–17 ms).
    private static let silentLink: CFTimeInterval = 0.25
    #if DEBUG
    private var idleTicksSinceStart = 0      // CVDisplayLink thread; read on linkQueue only while stopped
    /// DEBUG `MANIFOLD_IDLE_FAIL_START=1` (pre-ship removal, docs/BUGS.md): every restart of the link is made to fail
    /// as CoreVideo's did (`kCVReturnError`), so the recovery in `ensureRunningOnQueue` runs on every wake.
    private static let failStart = ProcessInfo.processInfo.environment["MANIFOLD_IDLE_FAIL_START"] == "1"
    // The watchdog's clocks: when the last tick began and ended (CVDisplayLink thread; read racily on linkQueue, which
    // is enough to tell "no tick" from "a tick that never ended").
    private var watchTickBegan: CFTimeInterval = 0
    private var watchTickEnded: CFTimeInterval = 0
    #endif

    /// Any thread. Something may need a render: count it, and restart the link if idle stopped it. While wakes keep
    /// coming, also check at most every 250 ms that a link meant to run is ticking (`ensureRunningOnQueue`); an idle
    /// window gets no wakes, so this costs it nothing.
    func wakeDisplayLink() {
        idleLock.lock()
        wakeGeneration &+= 1
        let resume = idleStopped
        idleStopped = false
        let now = CACurrentMediaTime()
        let verify = !resume && now >= nextRunningCheck && now - lastTickAt > Self.silentLink
        if resume || verify { nextRunningCheck = now + Self.silentLink }
        idleLock.unlock()
        #if DEBUG
        if resume || verify { armWatchdog(wokeAt: now) }
        #endif
        guard resume || verify else { return }
        linkQueue.async { [weak self] in self?.ensureRunningOnQueue(resuming: resume) }
    }

    /// `linkQueue`. Start the link if it is not running, and make sure the start took.
    ///
    /// ⚠️ A START CAN BE REFUSED. CoreVideo refused to restart a link that had sat idle-stopped across a display
    /// change (`CVDisplayLinkStart` → `kCVReturnError`, -6660; running false). The wake had already cleared
    /// `idleStopped`, so every later wake took the link for running and none restarted it: the window and the
    /// DeckLink output never rendered again (docs/BUGS.md, the neutral stall, 2026-10-25). So: check the start;
    /// if it did not take, recreate the link; if that fails too, mark it stopped so the next wake tries again.
    /// Never leave `idleStopped` false on a link that is not running.
    private func ensureRunningOnQueue(resuming: Bool) {
        // While output runs the pacer is the tick source, and it cannot refuse a start.
        if let pacer = outputPacer {
            #if DEBUG
            rpLastTickWall = 0
            idleTicksSinceStart = 0
            #endif
            pacer.setRunning(true)
            return
        }
        guard let link = displayLink else { return }   // `stop()` took it: not ours to start
        if !resuming {
            idleLock.lock()
            let silent = !idleStopped && CACurrentMediaTime() - lastTickAt > Self.silentLink
            idleLock.unlock()
            // An idle stop that ran since the wake leaves the restart to the next wake; a tick since then means it runs.
            guard silent else { return }
            print("[IDLE] ⚠️ display link meant to run has not ticked for \(Int(Self.silentLink * 1000)) ms — restarting it")
        }
        #if DEBUG
        rpLastTickWall = 0          // the stopped interval is not a tick interval
        idleTicksSinceStart = 0
        #endif
        var rc = Self.setRunning(link, true)
        #if DEBUG
        if Self.failStart { Self.setRunning(link, false); rc = kCVReturnError }
        #endif
        if rc == kCVReturnSuccess { return }
        print("[IDLE] ⚠️ display link would not restart (CVDisplayLinkStart → \(rc)) — recreating it")
        Self.setRunning(link, false)
        if let fresh = makeDisplayLink(), Self.setRunning(fresh, true) == kCVReturnSuccess {
            displayLink = fresh
            idleLock.lock(); lastTickAt = CACurrentMediaTime(); idleLock.unlock()
            print("[IDLE] display link recreated and running on display \(CVDisplayLinkGetCurrentCGDisplay(fresh))")
        } else {
            idleLock.lock(); idleStopped = true; idleLock.unlock()
            print("[IDLE] ⚠️ display link could not be recreated — the next wake tries again")
        }
    }

    #if DEBUG
    /// DEBUG: a wake not followed by a tick within 500 ms is logged with the link's state. The proof that the stall
    /// is gone counts these (docs/BUGS.md).
    private func armWatchdog(wokeAt: CFTimeInterval) {
        linkQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.idleLock.lock(); let stopped = self.idleStopped; self.idleLock.unlock()
            guard !stopped, self.watchTickBegan < wokeAt, self.displayLink != nil else { return }   // nil: a closed window
            let inFlight = self.watchTickBegan > self.watchTickEnded
            FileHandle.standardError.write(Data(String(format: "[IDLE] ⚠️ WATCHDOG: no tick in 500 ms after a wake · last tick began %.3f s before the wake%@\n",
                wokeAt - self.watchTickBegan, inFlight ? " and is STILL IN FLIGHT" : "").utf8))
        }
    }
    #endif

    /// `linkQueue`. The one place the link is started or stopped.
    @discardableResult
    private static func setRunning(_ link: CVDisplayLink, _ running: Bool) -> CVReturn {
        running ? CVDisplayLinkStart(link) : CVDisplayLinkStop(link)
    }

    /// CVDisplayLink thread, after every tick. Quiet for `idleAfter` → queue a stop.
    private func noteIdleTick() {
        let now = CACurrentMediaTime()
        #if DEBUG
        idleTicksSinceStart += 1
        #endif
        idleLock.lock(); let generation = wakeGeneration; lastTickAt = now; idleLock.unlock()
        refreshLock.lock()
        let armed = pendingRefresh || pendingSeekRender || pendingClear || pendingImmediate != nil
            || pendingColorState != nil || pendingDrawableSize != nil || pendingGeometry != nil
            || pendingFieldChroma != nil || pendingFieldView != nil
        refreshLock.unlock()
        let canIdle = !armed && onDisplayTick == nil && presentationHoldFloor == nil && calibrationFlash == nil
            && deferredPresent == nil && isPausedProvider?() == true
        if generation != lastSeenWakeGeneration || !canIdle {
            lastSeenWakeGeneration = generation
            lastActiveTick = now
            return
        }
        guard now - lastActiveTick >= Self.idleAfter else { return }
        lastActiveTick = now   // one stop request per quiet interval, not one per tick
        linkQueue.async { [weak self] in self?.stopForIdle(generation: generation) }
    }

    /// `linkQueue`. Stop only if nothing woke the link since the tick that asked.
    private func stopForIdle(generation: UInt64) {
        idleLock.lock()
        guard wakeGeneration == generation, !idleStopped, outputPacer != nil || displayLink != nil else { idleLock.unlock(); return }
        idleStopped = true
        idleLock.unlock()
        var rc = kCVReturnSuccess
        if let pacer = outputPacer { pacer.setRunning(false) } else if let link = displayLink { rc = Self.setRunning(link, false) }
        #if DEBUG
        FileHandle.standardError.write(Data(("[IDLE] display link stopped (paused, nothing to draw) after \(idleTicksSinceStart) ticks"
            + (rc == kCVReturnSuccess ? "" : " · CVDisplayLinkStop → \(rc) ⚠️") + "\n").utf8))
        #endif
    }

    // Last rendered frame + a refresh request, so a range-override change while
    // PAUSED (no new frame arriving) still re-renders with the new shader flag.
    // lastPixelBuffer is touched only on the render thread; pendingRefresh is
    // guarded because setNeedsRefresh() is called from the main thread.
    private var lastPixelBuffer: CVPixelBuffer?
    /// SOURCE PTS of `lastPixelBuffer`, so a paused re-render (shader-flag change) carries the same
    /// source time forward instead of losing it. Render thread only, like lastPixelBuffer.
    private var lastPixelBufferPts: Double = .nan
    /// The source time of the frame on screen: the last one drawn, for markers (docs/MARKERS_PLAN.md §3.2, D2). Written on
    /// the render thread, read on main, so behind its own lock. Nil after a clear.
    private let presentedLock = NSLock()
    private var presentedPtsStorage: Double = .nan
    var presentedPTS: Double? {
        presentedLock.lock(); defer { presentedLock.unlock() }
        return presentedPtsStorage.isNaN ? nil : presentedPtsStorage
    }
    private let refreshLock = NSLock()
    private var pendingRefresh = false

    // Set by flush() (i.e. a seek). Arms a ONE-SHOT relaxed render in displayTick: while
    // PAUSED, if no queued frame satisfies the strict pts<=now gate (a decoder that seeks
    // to the frame just AFTER the target — libav overshoot), render the nearest queued
    // frame anyway so the paused offscreen (scope data source) + display reflect the
    // seeked-to frame instead of the previous one. Guarded (set on main via flush(), read
    // on the render thread). Decoder-agnostic; does NOT touch the playing-state path.
    private var pendingSeekRender = false

    /// THE THIRD OFF-CLOCK ONE-SHOT — armed by `presentImmediate(pixelBuffer:pts:)` (main),
    /// serviced and cleared in `performDisplayTick` (render thread), guarded by `refreshLock`
    /// like the two above it. Holds the buffer ITSELF, which is what distinguishes it from its
    /// siblings and is the whole point: `pendingRefresh` re-renders `lastPixelBuffer` and
    /// `pendingSeekRender` re-renders the head of `frameQueue`, so both can only ever show a
    /// frame the renderer already had. This one carries a frame in from outside, so a producer
    /// that is not the playback pump can put a picture on the screen.
    ///
    /// LATEST-WINS by construction: arming twice before a tick services it drops the older
    /// buffer. That is the required behaviour for a drag (only the newest position matters),
    /// not an accident of using an Optional.
    private var pendingImmediate: (pixelBuffer: CVPixelBuffer, pts: Double)?

    #if DEBUG
    /// ── THE RELEASE SETTLE, MEASURED AT THE DISPLAY ───────────────────────────────────────────
    ///
    /// The scrub producer seeks at INFINITE tolerance and `exactSeek` does not, so the frame the
    /// drag was showing and the frame the transport lands on are chosen by two different rules and
    /// need not be the same one. On all-intra every frame is a sync sample and they agree; on
    /// long-GOP the toleranced seek snaps to a keyframe and the settle is however far that is.
    ///
    /// This measures it where it is visible rather than inferring it from either decoder: the pts
    /// of the last frame `presentImmediate` put on screen, against the pts of the first frame the
    /// QUEUE put on screen after the next flush. One line per release, `MANIFOLD_SCRUB_STATS=1`.
    ///
    /// `settleScrubPts` is render-thread only (written in the immediate branch, read in the queue
    /// branch). `settleArmed` is main→render like its `pendingRefresh` neighbours.
    private var settleScrubPts: Double = .nan
    private var settleArmed = false
    /// ⚠️ NOT `cachedFrameInterval`, AND THAT IS THE WHOLE POINT OF A SECOND VARIABLE. `flush()`
    /// clears the PTS-delta history at every seek — correctly, so a stale Δ is never applied across
    /// a discontinuity — which means the median is 0 or half-seeded at exactly the moment this
    /// report fires, and the first settle after each drag came out as `nan frames`. The source's
    /// frame duration does not change across a seek, so the last well-seeded value is the right
    /// one to divide by. Latched, never cleared.
    private var settleFrameIntervalHint: Double = 0
    #endif

    // One-shot "wipe to black" armed by clearToBlack() (main) when a source is torn down with
    // nothing to replace it — serviced on the render thread so nextDrawable() stays single-threaded.
    private var pendingClear = false

    /// Request a one-shot re-render of the current frame (e.g. after a range
    /// override change while paused). Picked up on the next display refresh.
    func setNeedsRefresh() {
        refreshLock.lock(); pendingRefresh = true; refreshLock.unlock()
        wakeDisplayLink()
    }

    /// Present `pixelBuffer` on the NEXT display tick, bypassing BOTH `frameQueue` and the
    /// `pts <= clock()` selection gate. The entry point a producer that is not the playback pump
    /// needs — a scrub producer decoding to the drag position while the transport sits paused.
    ///
    /// ── WHY THE GATE HAS TO BE BYPASSED AND NOT SATISFIED ─────────────────────────────────────
    ///
    /// During a drag the synchronizer clock is PINNED (`scrubSeek` moves `currentTime`, a
    /// published property, and deliberately does not rebuild the reader or move the master
    /// clock). So a frame decoded for a position AHEAD of the pin carries `pts > now` and the
    /// strict gate in `performDisplayTick` rejects it — for as long as the drag stays forward of
    /// where it started, which is half of every drag. Neither existing one-shot rescues it:
    /// `pendingRefresh` only re-renders the frame already held, and `pendingSeekRender` is armed
    /// by `flush()` and picks the head of a queue this producer never writes to. Enqueuing the
    /// frame instead would put it in a structure ordered by a clock that is not moving, where it
    /// would sit until the transport rolled past it. Hence: no queue, no gate.
    ///
    /// The alternatives were moving the pinned clock during the drag, and swapping the clock out
    /// the way the live routes do. Both were rejected — the first puts a transport mutation on a
    /// gesture's hot path, the second nests a second save/restore protocol over `clock` /
    /// `isPausedProvider` inside the one `LiveDisplayRoute` already runs. See docs/BUGS.md,
    /// "the three ways to fix it, and why (a) wins".
    ///
    /// ── WHAT THE CALLER GETS FOR FREE, BECAUSE THIS FUNNELS INTO `renderPixelBuffer` ──────────
    ///
    /// Everything downstream of frame selection, unchanged and in the usual order: the offscreen
    /// ring write and its publication as readable, `onFrameRendered` (so the SCOPES sample this
    /// frame — they never moved during a drag, because a `CGImage` overlay is not a frame),
    /// `pushDeckLinkConvert` (so SDI carries it), and the drawable present. There is no second
    /// render path to keep in step, which is the reason this is one line of state rather than a
    /// parallel pipeline.
    ///
    /// ⚠️ IT ALSO INHERITS `presentsSinceFlush`, which still matters: that counter is read by the
    /// `[EDR]` "colour state installed after N present(s) of this source" report, and an immediate
    /// present landing between a `flush()` and the seeked-to frame moves that count. It reports
    /// the truth — a frame really was presented — so this is a note for whoever reads that line,
    /// not a defect.
    ///
    /// NOT dropped by `flush()` — a seek does not invalidate a frame a producer has already
    /// decoded and handed over — but IS dropped by `clearToBlack()`, for the same reason
    /// `pendingRefresh` is: nothing may repaint over the wipe.
    ///
    /// ── ⚠️ THE GEOMETRY RULE EVERY CALLER OF THIS OWES, AND THE FIXTURE THAT ENFORCES IT ─────
    ///
    /// `pixelBuffer` must be the DECODER'S OWN buffer, at ENCODED geometry — no pixel-aspect
    /// applied, no clean-aperture crop. This function renders it through exactly the path a
    /// queued playback frame takes, and that path applies neither: it draws the full encoded
    /// buffer and lets the layer scale it into the aspect-fit video rect. A producer that hands
    /// over display geometry instead puts a second, disagreeing geometry rule on the same screen.
    ///
    /// This is a MEASURED fact, not a caution, and this comment is now its only home. It used to
    /// live on `FrameEngine.makeScrubPreviewGenerator`, which is deleted: that generator was an
    /// `AVAssetImageGenerator`, whose `apertureMode` defaults to clean-aperture, and on ARRI
    /// open-gate ProRes 4444 XQ (encoded 2944×2160, clean aperture 2880×2160, pasp 1:1) the
    /// default returned 720×540 against `.encodedPixels`' 736×540 — 32 px lost each side. The
    /// generator is gone; the reason it needed that line is not, because any producer that
    /// reached the screen through a display-geometry API would reintroduce it.
    ///
    /// ⚠️ AND IT MATTERS MORE SINCE THE RENDERER STARTED CROPPING, NOT LESS. This path now applies
    /// the clean aperture itself, at the offscreen. A producer that pre-cropped would be cropped a
    /// SECOND time and lose another 32 px per side — so "encoded geometry, no aperture applied" is
    /// now the input contract of a transform rather than merely a consistency preference.
    ///
    /// ✅ CHECKED, AND NO LONGER A PREDICTION. `AVPlayerItemVideoOutput` vends the decoded frame
    /// and applies no aperture rule: on that same ARRI fixture the producer delivered 2944×2160,
    /// every frame of the drag — even though AVFoundation's own `naturalSize` reports the 2880
    /// clean aperture. THE MEASUREMENT STANDS; THE EQUALITY IT WAS CITED FOR DOES NOT. It used to
    /// read "…against a playback offscreen of 2944×2160", and that offscreen is now 2880×2160 by
    /// design, so producer-equals-offscreen is no longer the passing condition.
    /// `debugCheckScrubGeometry` below is the standing check and has been rewritten to say so; it
    /// is arithmetic on purpose, because a reintroduced crop looks like a slightly soft preview
    /// rather than like a geometry bug.
    ///
    /// Call from MAIN. `pts` is the frame's SOURCE time and rides through to the DeckLink audio
    /// alignment exactly as a queued frame's does; pass `.nan` only if it is genuinely unknown.
    func presentImmediate(pixelBuffer: CVPixelBuffer, pts: Double) {
        #if DEBUG
        debugCheckScrubGeometry(pixelBuffer)
        #endif
        refreshLock.lock(); pendingImmediate = (pixelBuffer, pts); refreshLock.unlock()
        wakeDisplayLink()
    }

    #if DEBUG
    /// THE ARRI OPEN-GATE CHECK, MADE ARITHMETIC. The rule above says a producer owes ENCODED
    /// geometry; this is the line that finds out.
    ///
    /// ── ⚠️ REWRITTEN: IT COMPARES AGAINST THE DECLARED ENCODED SIZE, NOT AGAINST THE OFFSCREEN ─
    ///
    /// It used to compare the producer's buffer against the offscreen, on the premise — stated in
    /// its own doc comment — that "the offscreen is sized from the playback buffer, so it IS the
    /// encoded raster". THE RENDERER NOW CROPS, so that premise is retired: a 2944×2160 producer
    /// against a 2880×2160 offscreen is the CORRECT state on every `clap` file, and the old form
    /// would have fired ⚠️ on every one of them, every drag, accusing the scrub path of precisely
    /// the crop the renderer performs deliberately.
    ///
    /// Rewritten against `mainSourceGeometry` — the encoded raster as the FILE declared it — the
    /// check asserts TWO things where it asserted one:
    ///
    ///   1. THE PRODUCER HANDED OVER ENCODED GEOMETRY. `producer == declared encoded`. This is the
    ///      contract in the rule above, and it is now the input contract of a transform.
    ///   2. THE OFFSCREEN IS THAT RASTER MINUS THE APERTURE. `offscreen == encoded − crop`. This
    ///      is the fix itself, checked at the only point where both numbers are in hand.
    ///
    /// Either failing is a distinct defect and the message says which. It exists because both are
    /// invisible by eye: a reintroduced clean-aperture crop is 32 px per side on the fixture that
    /// exposed it (2944 encoded → 2880 clean), which reads as a slightly soft preview rather than
    /// as a geometry bug. One line per distinct pairing, so a drag prints it once and not 200 times.
    private func debugCheckScrubGeometry(_ pb: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        // The DECLARED raster, not the drawn one. Nil until this source published an aperture,
        // which is before its first frame — so nil here means there is genuinely nothing to check.
        guard let source = mainSourceGeometry, source.encodedWidth > 0 else { return }
        guard let playback = offscreenTexture else { return }   // nothing to compare against yet
        // The colour tags the producer attached, read back off the buffer that arrived. This is
        // the mechanism behind "MXF HDR previews are no longer SDR": the old libav path swscaled
        // to 8-bit RGBA and expanded range on the way, so a PQ file could not arrive as PQ. A
        // scrub buffer that reports SMPTE_ST_2084_PQ here is carrying the source's transfer into
        // the same shader and the same EDR layer the played frame goes through.
        func tag(_ key: CFString) -> String {
            (CVBufferCopyAttachment(pb, key, nil) as? String)
                .map { $0.replacingOccurrences(of: "kCVImageBuffer", with: "") } ?? "—"
        }
        let fourCC = CVPixelBufferGetPixelFormatType(pb)
        let fmt = String(bytes: [UInt8((fourCC >> 24) & 0xFF), UInt8((fourCC >> 16) & 0xFF),
                                 UInt8((fourCC >> 8) & 0xFF), UInt8(fourCC & 0xFF)], encoding: .ascii) ?? "?"
        let colour = "\(fmt) trc=\(tag(kCVImageBufferTransferFunctionKey))"
            + " pri=\(tag(kCVImageBufferColorPrimariesKey))"
            + " mtx=\(tag(kCVImageBufferYCbCrMatrixKey))"
        let encW = source.encodedWidth, encH = source.encodedHeight
        // The offscreen is the active picture TURNED: exchanged for a quarter turn.
        let expected = source.orientation.displayedSize(width: source.crop?.width ?? encW,
                                                        height: source.crop?.height ?? encH)
        let expectedW = expected.width, expectedH = expected.height
        let key = "\(w)x\(h)/\(encW)x\(encH)/\(playback.width)x\(playback.height)/\(colour)"
        guard debugGeomReported.insert(key).inserted else { return }

        let producerOK = (w == encW && h == encH)
        let offscreenOK = (playback.width == expectedW && playback.height == expectedH)
        let cropNote = source.crop.map { "crop \($0.displayString)\($0.isExact ? "" : " (rounded)")" }
            ?? "no crop"

        if producerOK && offscreenOK {
            print("[SCRUB-GEOM] ✓ producer \(w)x\(h) == encoded \(encW)x\(encH)"
                + " — encoded geometry, no aperture rule applied by the producer;"
                + " offscreen \(playback.width)x\(playback.height) == encoded − aperture"
                + " (\(cropNote)) | \(colour)")
            return
        }
        if !producerOK {
            print("[SCRUB-GEOM] ⚠️ producer \(w)x\(h) != encoded \(encW)x\(encH)"
                + " — Δ \((encW - w) / 2) px/side, \((encH - h) / 2) px/top."
                + " A clean-aperture crop or a PAR resample is being applied on the SCRUB PATH,"
                + " where the renderer already applies the aperture itself — this frame would be"
                + " cropped twice. | \(colour)")
        }
        if !offscreenOK {
            print("[SCRUB-GEOM] ⚠️ offscreen \(playback.width)x\(playback.height) !="
                + " \(expectedW)x\(expectedH) — encoded \(encW)x\(encH) minus the declared"
                + " aperture (\(cropNote)). The renderer is not cropping to what the file declares."
                + " | \(colour)")
        }
    }
    /// Main-thread only (`presentImmediate`'s caller). Cleared by nothing: the set is bounded by
    /// the number of distinct size pairings a session sees, which is one per file.
    private var debugGeomReported: Set<String> = []
    #endif

    init?() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("MetalVideoRenderer: no Metal device"); return nil
        }
        guard let queue = device.makeCommandQueue() else {
            print("MetalVideoRenderer: no command queue"); return nil
        }
        guard let library = device.makeDefaultLibrary() else {
            print("MetalVideoRenderer: no default library (shader not compiled in?)"); return nil
        }
        // ⚠️ SPECIALISED WITH NO CONSTANT DEFINED, NOT `makeFunction(name:)` — MEASURED (colour S6, L1). The
        // fragment declares the LUT's function constants, and Metal refuses to build a pipeline from the
        // unspecialised function ("Use newFunctionWithName:constantValues:"). An empty set defines none of
        // them, so `kLUTOn` is false and the LUT path is compiled out: the everyday fragment is the one
        // before S6 (P1, 0 codes against HEAD).
        guard let vfn = library.makeFunction(name: "passthroughVertex"),
              let ffn = try? library.makeFunction(name: Self.passthroughFragmentName, constantValues: MTLFunctionConstantValues()) else {
            print("MetalVideoRenderer: shader functions not found"); return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = Self.offscreenPixelFormat
        if !Self.offscreenIsFloat32 {
            print("[OFFSCREEN] ⚠️ this GPU cannot filter 32-bit float textures: the offscreen stays rgba16Float, and the waveform "
                + "can comb on video-range sources (docs/BUGS.md, scope combing)")
        }

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else {
            print("MetalVideoRenderer: pipeline creation failed"); return nil
        }

        // ⚠️ EXPERIMENT 2 SCAFFOLD — display copy pipeline (identity). Same colour-attachment
        // format as the render target and the layer, so the pass is format-neutral.
        if let cv = library.makeFunction(name: "displayCopyVertex"),
           let cf = library.makeFunction(name: "displayCopyFragment") {
            let cdesc = MTLRenderPipelineDescriptor()
            cdesc.vertexFunction = cv
            cdesc.fragmentFunction = cf
            cdesc.colorAttachments[0].pixelFormat = Self.renderPixelFormat
            self.displayCopyPipelineState = try? device.makeRenderPipelineState(descriptor: cdesc)
        } else {
            self.displayCopyPipelineState = nil
        }
        // Colour S1 — same vertex stage and attachment format as the copy; only the fragment differs.
        if let rv = library.makeFunction(name: "displayCopyVertex"),
           let rf = library.makeFunction(name: "displayReferenceFragment") {
            let rdesc = MTLRenderPipelineDescriptor()
            rdesc.vertexFunction = rv
            rdesc.fragmentFunction = rf
            rdesc.colorAttachments[0].pixelFormat = Self.renderPixelFormat
            self.displayReferencePipelineState = try? device.makeRenderPipelineState(descriptor: rdesc)
        } else {
            self.displayReferencePipelineState = nil
        }
        if displayReferencePipelineState == nil {
            print("[REFERENCE] ⚠️ the Reference pipeline failed to build — Reference will show the identity copy")
        }

        // GPU scope compute pipelines (same default library). Non-fatal if either fails —
        // that scope simply falls back to its CPU path; the display path is unaffected.
        if let wfn = library.makeFunction(name: "waveformKernel") {
            self.waveformPipelineState = try? device.makeComputePipelineState(function: wfn)
        } else {
            self.waveformPipelineState = nil
        }
        if let pfn = library.makeFunction(name: "paradeKernel") {
            self.paradePipelineState = try? device.makeComputePipelineState(function: pfn)
        } else {
            self.paradePipelineState = nil
        }
        if let vfn = library.makeFunction(name: "vectorscopeKernel") {
            self.vectorscopePipelineState = try? device.makeComputePipelineState(function: vfn)
        } else {
            self.vectorscopePipelineState = nil
        }
        if let cfn = library.makeFunction(name: "cieKernel") {
            self.ciePipelineState = try? device.makeComputePipelineState(function: cfn)
        } else {
            self.ciePipelineState = nil
        }
        // DeckLink RGB→v210 convert pipeline (same default library). Non-fatal if it fails — DeckLink
        // output just won't have real frames (the fill falls back to neutral black).
        if let dfn = library.makeFunction(name: "rgbToV210") {
            self.deckLinkPipelineState = try? device.makeComputePipelineState(function: dfn)
        } else {
            self.deckLinkPipelineState = nil
        }
        // Interlaced I4: the field view. Non-fatal: without it the window shows the woven frame (Weave), and says so.
        self.fieldViewPipelineState = library.makeFunction(name: "fieldViewKernel")
            .flatMap { try? device.makeComputePipelineState(function: $0) }
        // SDI scaling. Non-fatal in the same way: without them a non-native source holds neutral and says so.
        self.deckLinkPlacedPipelineState = library.makeFunction(name: "rgbToV210Placed")
            .flatMap { try? device.makeComputePipelineState(function: $0) }
        self.deckLinkVerticalPipelineState = library.makeFunction(name: "sdiResampleVertical")
            .flatMap { try? device.makeComputePipelineState(function: $0) }
        self.deckLinkScaledPipelineState = library.makeFunction(name: "rgbToV210Scaled")
            .flatMap { try? device.makeComputePipelineState(function: $0) }

        self.device = device
        self.commandQueue = queue
        // Dedicated scope queue (falls back to the render queue if creation fails — degraded
        // to the old shared-queue behavior, but never nil).
        let scopeQueue = device.makeCommandQueue() ?? queue
        scopeQueue.label = "com.graviton.manifold.scope"
        self.scopeCommandQueue = scopeQueue
        // Dedicated DeckLink convert queue (separate from render + scope queues, same rationale).
        let dlQueue = device.makeCommandQueue() ?? queue
        dlQueue.label = "com.graviton.manifold.decklink"
        self.deckLinkCommandQueue = dlQueue
        self.pipelineState = pipeline
        self.shaderLibrary = library

        metalLayer.device = device
        metalLayer.pixelFormat = Self.renderPixelFormat
        // framebufferOnly = false so the drawable texture can be used as a blit
        // source for on-demand frame export (exportCurrentFrame). Minor cost; no
        // effect on the normal display path.
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = true
        #if DEBUG
        // Card-pull measurement (docs/CARD_PULL_MARGIN.md, *Measurement build*): the switches are read, and the log created, here
        // on init, never first on the tick, fill or completion threads.
        if CardPullPhaseLog.enabled { _ = CardPullPhaseLog.shared }
        // The present-path measurement (docs/WINDOW_PRESENT_PATH.md §4.1, MANIFOLD_PRESENT_TIMING=1): created here, likewise.
        if PresentTimingLog.enabled { _ = PresentTimingLog.shared }
        _ = Self.lateSwapArmed
        #endif

        // ── THE PRESENT IS OURS TO TIME ─────────────────────────────────────────────────
        //
        // presentsWithTransaction = TRUE: the present is committed as part of a CATransaction on the
        // render thread rather than being scheduled by the GPU out of band. Without it the layer's
        // BOUNDS (changed by AppKit on main, ~72/s during a drag) and the layer's CONTENTS (presented
        // by us at the source frame rate) land in different transactions, so the compositor can show
        // a frame produced for one geometry inside another. The cost is a `waitUntilScheduled()` on
        // the render thread before each present — see `presentDrawable`, which is the single place
        // that protocol is implemented, and the presMs column of [RENDER-PERF], which is where its
        // price is visible.
        metalLayer.presentsWithTransaction = true

        // ── AND THE DRAWABLE IS OURS TO SIZE ────────────────────────────────────────────
        //
        // ⚠️ THERE IS NO `autoResizeDrawable` TO TURN OFF HERE. That property is on MTKView, not on
        // CAMetalLayer; a raw layer has only `drawableSize`, which starts out as bounds ×
        // contentsScale. So "we size it explicitly" is not a flag, it is a discipline: `setLayoutSize`
        // (main) → the top of `performDisplayTick` (render thread) is the one writer, and it writes
        // the LAYOUT-derived size.
        //
        // That is what removes the old conflict, and the conflict was real: the render thread used to
        // write `drawableSize = SOURCE size` on every frame while the layer's own default tracked
        // bounds × contentsScale, so the drawable's size during a resize was whichever of the two
        // moved last. Both now compute the same number from the same input, so there is nothing left
        // to disagree about — and the value they agree on is the display raster, not the source.
        metalLayer.drawableSize = .zero   // "no layout reported yet" — see the fallback in renderPixelBuffer
        // Colorspace AND the EDR opt-in are set per SOURCE in setSourceColorSpace(...), from the
        // file's CICP tags. wantsExtendedDynamicRangeContent is deliberately NOT set here — see
        // the E2 note there for why it is HDR-conditional rather than globally on.

        // ── NO TONE MAP ON THE DISPLAY PATH. THE DECISION, MADE EXPLICIT ──────────────────────
        //
        // ⚠️ THIS IS EXPECTED TO CHANGE NOTHING TODAY, AND THAT IS THE POINT. This layer already
        // gets the untone-mapped path incidentally: it declares no `contentsHeadroom` and no
        // `edrMetadata`, so its drawables have UNKNOWN headroom, and CGImage.h's rule — "The image
        // with unknown content headroom will be excluded from tone mapping" — excludes them. The
        // correct behaviour is currently a SIDE EFFECT of two absent properties, which is a thing
        // any future change could remove without anyone noticing. This states the intent instead,
        // so that adding a headroom tag later cannot silently start tone-mapping the reference
        // picture.
        //
        // WHY NOT TONE-MAPPED — the decision is recorded in full in docs/BUGS.md ("DECISION: the
        // desktop picture is the REFERENCE and does not tone-map"). The short form:
        //   1. THE SCOPES READ THE SAME OFFSCREEN THIS PATH DOES. A picture that rolls a highlight
        //      off while this app's own waveform shows it against the ceiling contradicts itself,
        //      and the operator cannot tell which to believe.
        //   2. SO DOES DECKLINK. SDI and desktop are fed the same values and must agree.
        //   3. EDR headroom MOVES — with display brightness, ambient light, and what else is
        //      composited (measured here: granted 4.483 against a potential of 8.965). A picture
        //      that changes when you nudge the brightness slider is not a reference picture.
        //
        // ⚠️ `.never` MAY BE IGNORED ON THIS LAYER, AND THAT WOULD NOT CHANGE ANYTHING. The same
        // property was set on the scrub overlay's CALayer and measured to have NO effect on a
        // CGImage-contents layer (docs/BUGS.md, 2026-08-28). It is set here for its declarative
        // value; the behaviour it asks for is the behaviour already in force by another route.
        // If it turns out to be honoured, it becomes load-bearing — see the note in BUGS.md.
        //
        // macos(15.0) — at the deployment floor, no availability branch. Set HERE, on main, at
        // construction, BEFORE any render thread exists: the state before any colour state arrives.
        //
        // ⚠️ IT VARIES SINCE 2026-10-30 (docs/HLG_MACOS_MODE_PLAN.md). As macOS Shows It hands an HLG
        // picture to the system's HLG adjustment (`edrMetadata = .hlg`, `.ifSupported`) and a PQ picture to
        // its HDR10 tone map (`edrMetadata = .hdr10`, `.automatic`; §3.10c), and `.never` would block both,
        // so the render thread's colour-state install also writes this property, from
        // `PendingColorState.toneMapMode`. `.never` everywhere else: Reference, Bypass, SDR.
        metalLayer.toneMapMode = .never

        // Once per PROCESS, not once per renderer. Headroom is a property of the display, not of
        // this object, so there is nothing to say a second time — and a renderer is constructed
        // per window. (This guard also predates the ContentView fix, where a @State default-value
        // expression was rebuilding the renderer on every SwiftUI update; see RendererStore.)
        Self.logStartupHeadroomOnce

        let cacheStatus = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        guard cacheStatus == kCVReturnSuccess else {
            print("MetalVideoRenderer: texture cache creation failed (\(cacheStatus))"); return nil
        }
        installReferenceObservers()
        installHeadroomMonitor()
        installLinkTargetObservers()
    }

    deinit {
        referenceObservers.forEach { NotificationCenter.default.removeObserver($0) }
        headroomObservers.forEach { NotificationCenter.default.removeObserver($0) }
        linkTargetObservers.forEach { NotificationCenter.default.removeObserver($0) }
        headroomTimer?.invalidate()
        stop()
    }

    // MARK: - Colour S1: what moves the Reference plan without a source change

    /// The view hosting `metalLayer`, set by `MetalHostView`. Weak: the view tree owns the view.
    ///
    /// ⚠️ NOT `metalLayer.delegate`. `MetalSurfaceView` assigns the layer to the view directly, and
    /// the layer's delegate is then not the view — measured in S1: resolving through the delegate
    /// found no screen, so every display read as uncalibrated and the log named no display.
    weak var hostView: NSView?

    /// The screen this renderer's window is on.
    private var hostingScreen: NSScreen? { hostView?.window?.screen }

    /// MAIN. This window's number, for the `[EDR] headroom` line: one renderer per window, so with several windows open
    /// a display change logs one line each, and the number says which (a title would put file names in the log).
    private var hostWindowNumber: Int? { hostView?.window?.windowNumber }

    /// MAIN. The host view has a window now (or a different one): read that window's headroom, and
    /// re-plan if in Reference.
    func hostViewDidMoveToWindow() {
        sampleHeadroom(context: "window on screen")
        retargetDisplayLink(reason: "window shown")
        windowVisibilityChanged()
        guard displayTransform == .reference else { return }
        publishColorState()
        sourceColorStateChanged()
    }

    /// The Reference plan depends on the DISPLAY (its calibration, its profile) as well as the
    /// source, so it is recomputed when the window moves screen, when a display's profile changes,
    /// and when the user edits a display's calibration. Cheap, and a no-op outside Reference.
    private func installReferenceObservers() {
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [NSWindow.didChangeScreenNotification,
                                          NSWindow.didChangeScreenProfileNotification,
                                          DisplayCalibrationStore.didChange]
        for name in names {
            referenceObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, self.displayTransform == .reference else { return }
                // A window notification for ANOTHER window says nothing about this one.
                if let w = note.object as? NSWindow, w !== self.hostView?.window { return }
                self.publishColorState()
                self.sourceColorStateChanged()
            })
        }
    }

    // MARK: - Colour S4: the headroom of this window's display

    /// Posted on the **main thread** when `displayHeadroom` moves visibly. `object` is the renderer.
    /// A notification for the same reason as `sourceColorStateDidChange`: `ContentView` takes no new
    /// modifiers.
    static let displayHeadroomDidChange = Notification.Name("ManifoldDisplayHeadroomDidChange")

    /// MAIN. The last EDR reading of THIS window's screen, and that screen's name. The chain readout's
    /// Headroom line and the `[EDR] headroom (display change …)` log both come from this one sample.
    private(set) var displayHeadroom: EDRHeadroom?
    private var displayHeadroomScreenID: CGDirectDisplayID?
    private var headroomObservers: [NSObjectProtocol] = []
    private var headroomTimer: Timer?

    /// ── WHY A TIMER AS WELL AS NOTIFICATIONS ─────────────────────────────────────────────────
    ///
    /// Moving the window arrives as `didChangeScreen`, and the macOS HDR switch as a profile or
    /// screen-parameters change (§6.7 measured the switch reassigning the LG's profile). A brightness
    /// change moves `potential` and posts nothing at all, and nor does a grant moving `current`. So a
    /// half-second read of two numbers on the window's own screen backs the notifications up, which
    /// keeps every case inside S4's "within 1 s". It logs and posts only on a change the readout would
    /// SHOW (`EDRHeadroom.differsVisibly`), so a quiet display costs two property reads and no output.
    /// Whichever path sees a change first logs it; the other then finds nothing to say.
    private var linkTargetObservers: [NSObjectProtocol] = []

    /// The link follows the window (docs/DISPLAY_LINK_PER_WINDOW_PLAN.md §3.2): this window changing screen, and any display
    /// reconfiguration (a display connected, removed or re-moded can move the window, or take its display away). The bind
    /// is `hostViewDidMoveToWindow`. Unlike the Reference observers these run in every display mode.
    private func installLinkTargetObservers() {
        let nc = NotificationCenter.default
        linkTargetObservers.append(nc.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] note in
            // A window notification for ANOTHER window says nothing about this one.
            guard let self, let w = note.object as? NSWindow, w === self.hostView?.window else { return }
            self.retargetDisplayLink(reason: "window moved")
            // The system's tone map is set up for the display the layer's state was installed on, and stays set up for it
            // until the state is installed again: a PQ picture opened on one display read 1–3 codes low on the next
            // (docs/BUGS.md, 2026-11-03). Reference republishes in its own observer, and Bypass has no tone map.
            if self.displayTransform == .os { self.publishColorState() }
        })
        linkTargetObservers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                  object: nil, queue: .main) { [weak self] _ in
            self?.retargetDisplayLink(reason: "display reconfiguration")
        })
        linkTargetObservers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let w = note.object as? NSWindow, w === self.hostView?.window else { return }
            self.windowVisibilityChanged()
        })
    }

    private func installHeadroomMonitor() {
        let nc = NotificationCenter.default
        let windowEvents: [(Notification.Name, String)] = [
            (NSWindow.didChangeScreenNotification, "display change — window moved"),
            (NSWindow.didChangeScreenProfileNotification, "display change — profile changed"),
        ]
        for (name, context) in windowEvents {
            headroomObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                // A window notification for ANOTHER window says nothing about this one.
                guard let self, let w = note.object as? NSWindow, w === self.hostView?.window else { return }
                self.sampleHeadroom(context: context)
            })
        }
        headroomObservers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            self?.sampleHeadroom(context: "display change — screen parameters")
        })
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.sampleHeadroom(context: "display change — headroom moved")
        }
        RunLoop.main.add(timer, forMode: .common)
        headroomTimer = timer
    }

    /// MAIN. Read this window's screen; on a visible change (or a different screen), store, log once
    /// and post. No window yet means nothing to read and nothing to say.
    private func sampleHeadroom(context: String) {
        guard let screen = hostingScreen else { return }
        let reading = EDRHeadroom(current: Double(screen.maximumExtendedDynamicRangeColorComponentValue),
                                  potential: Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue),
                                  reference: Double(screen.maximumReferenceExtendedDynamicRangeColorComponentValue))
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let movedScreen = id != displayHeadroomScreenID
        if !movedScreen, let last = displayHeadroom, !reading.differsVisibly(from: last) { return }
        // ⚠️ THE CONTEXT COMES FROM WHAT CHANGED, NOT FROM WHICH EVENT ARRIVED FIRST. Measured: a move
        // between displays posts `didChangeScreenProfile` BEFORE `didChangeScreen`, so the first S4 run
        // logged every move as "profile changed".
        let said = (movedScreen && displayHeadroomScreenID != nil) ? "display change — window moved" : context
        displayHeadroom = reading
        displayHeadroomScreenID = id
        Self.logEDRHeadroom(context: said, screen: screen, window: hostWindowNumber)
        NotificationCenter.default.post(name: Self.displayHeadroomDidChange, object: self)
    }

    // MARK: - The display raster

    /// The view's laid-out size, in POINTS, plus its backing scale. Called from
    /// `MetalHostView.layout()` — i.e. on main, once per AppKit layout pass, ~72/s during a live
    /// resize.
    ///
    /// ── WHY THE DRAWABLE IS SIZED FROM THE LAYOUT AND NOT FROM THE SOURCE ────────────────
    ///
    /// It used to be `drawableSize = source size`, with `autoResizeDrawable` left at its default of
    /// TRUE. Those two are in direct conflict: Core Animation resized the drawable from the layer's
    /// bounds on every layout pass and the render thread wrote the source size back on every frame,
    /// so during a resize the drawable's size was whichever of the two wrote last. Both writers also
    /// touched the same CAMetalLayer from different threads.
    ///
    /// Now `autoResizeDrawable` is FALSE and this is the only input: the drawable is the DISPLAY
    /// RASTER, at the resolution the picture is actually shown at. The consequences are worth being
    /// explicit about, because two of them are improvements and one is a real cost:
    ///
    ///   * The offscreen→drawable stage becomes a RESAMPLE instead of a 1:1 copy. That resample was
    ///     always happening — Core Animation did it, at a filter we did not choose, after present.
    ///     It now happens in our render pass, under a filter we state.
    ///   * A 1080p source in a 4K window is now rendered AT 4K rather than presented at 1080p and
    ///     upscaled by the compositor.
    ///   * COST: the drawable is reallocated when the layout size changes. During a live resize that
    ///     is once per layout pass. Measured as acceptable — see the RENDER-PERF note in
    ///     `recordRenderPerf` — but it is the reason this is coalesced below rather than written per
    ///     call.
    ///
    /// ⚠️ THE OFFSCREEN IS UNAFFECTED AND MUST STAY THAT WAY. It remains at SOURCE resolution
    /// (`ensureOffscreenTexture`) — specifically the source's ACTIVE PICTURE, which is a per-source
    /// constant and does not move with the window — because the scopes, the DeckLink v210 convert
    /// and the frame export all read it and all of them mean SOURCE pixels. A waveform must not
    /// change because the window was resized. Sizing the offscreen from the layout would be a
    /// measurement bug wearing a performance optimisation's clothes.
    func setLayoutSize(points: CGSize, scale: CGFloat) {
        let pixels = CGSize(width: (points.width * scale).rounded(),
                            height: (points.height * scale).rounded())
        guard pixels.width >= 1, pixels.height >= 1 else { return }
        // Coalesce on main. A live resize reports ~72/s and most passes are the same size (AppKit
        // lays out for reasons other than a size change); only a genuine change is worth a lock.
        guard pixels != lastReportedLayoutPixels else { return }
        lastReportedLayoutPixels = pixels

        refreshLock.lock()
        pendingDrawableSize = pixels
        // A PAUSED window must re-render, or the resized drawable keeps whatever was in the
        // recycled buffer. `pendingRefresh` is the file's existing "re-present the last frame"
        // one-shot and is exactly the right signal — the same one a colour-state change uses.
        pendingRefresh = true
        refreshLock.unlock()
        wakeDisplayLink()
    }

    // MARK: - Source colorspace (set once per source)

    /// The source's raw CICP color tags, retained per source for the GPU CIE scope. The
    /// layer-colorspace path below CONSUMES the codes into a CGColorSpace and keeps nothing,
    /// but the CIE kernel needs the numeric primaries (RGB→XYZ matrix choice) and transfer
    /// (linearization EOTF) directly. Set at the TOP of setSourceColorSpace — before the
    /// colorspace guard — so they survive even if CGColorSpace construction fails. nil → 709.
    private(set) var sourcePrimariesCode: Int?
    private(set) var sourceTransferCode: Int?
    /// Source CICP matrix-coefficient code — selects the DeckLink v210 YCbCr ENCODING matrix (D5),
    /// STRICTLY from this field (never inferred from primaries). nil/2/unknown → 709.
    private(set) var sourceMatrixCode: Int?

    /// Colour S6, L3. MAIN. A live source has let go (`liveSourceReleased`) and no source has stated its colour
    /// since. `WindowDeck.hasSource` reads it, because the deck still owns the stream while the release announces.
    private(set) var liveSourceWasReleased = false
    private var releasingLiveSource = false

    /// Where the three codes above came from. Stated by the caller, **never derived here** — see
    /// `SourceColorProvenance`. Seeded to `.assumed`, which is what a renderer with no source is.
    private(set) var sourceColorProvenance: SourceColorProvenance = .assumed

    /// Colour S7 (D7): the source's HDR10 static metadata, as `setSourceColorSpace` received it — a file's MDCV / CLLI,
    /// SRT's SEI; nil when the source states none. MAIN. Reaches the output signal only (the static metadata the
    /// HDMI InfoFrame carries); the picture is never rendered from it (§6.2, no tone-map).
    private(set) var sourceHDR10: HDR10StaticMetadata?

    /// Colour S7. MAIN. The output signal of the colour state last published (`publishColorState`): what a frame
    /// rendered now goes out with. The Signal line and the `[DeckLink] signal →` log read it.
    private(set) var pictureOutputSignal: OutputSignal = .sdr709
    /// The same value for the DeckLink queue, guarded by `deckLinkLock`: what an output START tags its frames with
    /// until the first picture arrives (D5). Read at each start, so a re-establish never replays a stale value.
    private var deckLinkCurrentSignal: OutputSignal = .sdr709

    /// The model's view of `HDR10StaticMetadata`: each half only when the source declared it.
    static func sourceHDRMetadata(_ m: HDR10StaticMetadata) -> SourceHDRMetadata {
        var out = SourceHDRMetadata()
        if let d = m.mastering {
            if d.hasPrimaries {
                func c(_ v: CIExy) -> Chromaticity { Chromaticity(v.x, v.y) }
                out.primaries = MasteringPrimaries(red: c(d.red), green: c(d.green), blue: c(d.blue), white: c(d.whitePoint))
            }
            if d.hasLuminance { out.maxLuminance = d.maxLuminance; out.minLuminance = d.minLuminance }
        }
        if let l = m.contentLight { out.maxCLL = l.maxCLL; out.maxFALL = l.maxFALL }
        return out
    }

    /// DeckLink queue. The signal an output start tags its first frames with.
    func deckLinkStartSignal() -> OutputSignal {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        return deckLinkCurrentSignal
    }

    /// ── SOURCE CODES AND PICTURE CODES (colour S6, L2; §6.11 D3) ────────────────────────────────
    ///
    /// The three `source*Code`s above say what the SOURCE is: the Source line, the override's decode matrix,
    /// provenance. The three `picture*Code`s say what the PICTURE is, and everything downstream of the LUT reads
    /// them: the layer colorspace, EDR, the scope headers (`ScopeColorFeed`) and scope maths, the SDI tag, the v210
    /// matrix, the export ICC, Reference's plan and the CIE scope. They are the LUT's stated output space while a
    /// LUT is loaded (`lutOutputSpace`), else the source codes — identical, so a window with no LUT, or a LUT at
    /// Same as Source, is configured exactly as before L2. MAIN THREAD; written only by `resolvePictureCodes`,
    /// which `setSourceColorSpace` and `setInterpretationLUT` call. Nothing else writes them.
    private(set) var picturePrimariesCode: Int?
    private(set) var pictureTransferCode: Int?
    private(set) var pictureMatrixCode: Int?
    /// True when a LUT's stated output space supplied the picture codes (never at Same as Source).
    private(set) var pictureStatedByLUT = false
    /// The LUT's output space (D4); `.auto` reads as Same as Source. Set only through `setInterpretationLUT`.
    private(set) var lutOutputSpace: ColorimetryOverride = .auto

    /// Colour S3: the file's container tags disagree with its own bitstream (`BitstreamColorCheck`), in
    /// the readout's words; nil when they agree, when the reader cannot see the bitstream, and for
    /// every live source. A readout fact ONLY — it changes no code above and reaches no scope: the
    /// container's tags still drive the picture (§6.11, *Decided for S3*).
    private(set) var sourceColorNote: String?

    /// MAIN THREAD (hops if not). Set by the file load path on the same edges as the colour tags.
    func setSourceColorNote(_ note: String?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.setSourceColorNote(note) }
            return
        }
        guard note != sourceColorNote else { return }
        sourceColorNote = note
        if let note { print("[COLOR-BITSTREAM] readout: " + note) }
        sourceColorStateChanged()
    }

    /// The range the shader is actually applying, or **nil when no source has stated one**.
    ///
    /// Read from `isFullRangeProvider` — the same closure the shader reads — rather than from a
    /// second copy, so the readout cannot disagree with the picture. nil is NOT "limited": a
    /// renderer with no provider has no answer, and a readout that prints "limited" there is
    /// guessing. Every live path sets it at activation (NDI and HLS pin legal, WHEP and SRT state
    /// the stream's), and the file path sets it at deck setup from the engine's resolved range —
    /// which already folds in the user's range override.
    var sourceIsFullRange: Bool? { isFullRangeProvider.map { $0() } }

    /// Posted on the **main thread** when the source colour state a readout describes has moved —
    /// the codes, their provenance, or the range. `object` is the renderer, so a per-window
    /// observer can filter to its own.
    ///
    /// ⚠️ **THIS EXISTS BECAUSE `ContentView` CANNOT AFFORD ANOTHER `.onChange`** — the same
    /// constraint §6.7 records and that `DeckRegistry.setDisplayTransform` already works around.
    /// A notification costs that file nothing and reaches a per-window observer directly.
    static let sourceColorStateDidChange = Notification.Name("ManifoldSourceColorStateDidChange")

    /// Posted on the **main thread** when the chain readout's Chroma line has moved: the chroma the
    /// renderer is drawing, what the source declared, or the reason they differ. `object` is the
    /// renderer. Stage 3b S1 (D10): the renderer is the ONLY thing that feeds that line.
    static let chromaStateDidChange = Notification.Name("ManifoldChromaStateDidChange")

    // MARK: - Chroma (Stage 3b — native chroma end to end; CLAUDE.md)

    /// DEBUG only, read once at launch from the environment and NEVER from `defaults`:
    /// `MANIFOLD_FORCE_CHROMA_420=1` makes every path that would carry 4:2:2 or 4:4:4 convert to
    /// x420 instead, so the fallback's readout and banner can be tested on a Mac that never needs
    /// them (P10). Pre-ship removal (docs/BUGS.md). Always false in Release.
    static let forceChroma420Variable = "MANIFOLD_FORCE_CHROMA_420"
    #if DEBUG
    static let forceChroma420 = ProcessInfo.processInfo.environment[forceChroma420Variable] == "1"
    #else
    static let forceChroma420 = false
    #endif
    /// The reason a path gives when `forceChroma420` is what lowered its chroma.
    static let forceChroma420Reason = "forced to 4:2:0 by MANIFOLD_FORCE_CHROMA_420"

    #if DEBUG
    // MARK: - [PLAYBACK-STATS] (Stage 3b S2, P8; pre-ship list, docs/BUGS.md)

    /// `MANIFOLD_PLAYBACK_STATS=1` (launch environment, never `defaults`): once a second while the
    /// transport runs, what the display tick did with the frame queue. `dropped`: frames discarded
    /// unseen because a newer one was already due. `late`: a frame selected on a tick although it was
    /// already due on the tick before, so the decode had not delivered it in time. The question P8
    /// asks of 4K 4:4:4 and HQX at native chroma: does the bigger buffer cost a frame.
    static let playbackStatsEnabled = ProcessInfo.processInfo.environment["MANIFOLD_PLAYBACK_STATS"] == "1"
    /// RENDER THREAD only.
    private var playbackStatsLastNow: Double = -1
    private var playbackStats = (presented: 0, dropped: 0, late: 0, since: CFTimeInterval(0))
    private var playbackStatsReportedFirst = false

    /// RENDER THREAD. Called once per selected frame.
    private func notePlaybackStats(pts: Double, dropped: Int, now: Double, prevNow: Double) {
        guard Self.playbackStatsEnabled, isPausedProvider?() == false else { return }
        let step = now - prevNow
        // A seek moves the clock in one tick; a frame selected across it is not late.
        let continuous = step > 0 && step < 0.1
        // The first picture this renderer shows, with the frames discarded unseen on the same tick: what the first
        // line's `dropped` holds before anything was on screen (a live connect's catch-up; docs/BUGS.md).
        if !playbackStatsReportedFirst {
            playbackStatsReportedFirst = true
            print(String(format: "[PLAYBACK-STATS] first picture pts=%.3f now=%.3f dropped-before-it=%d",
                         pts, now, dropped))
        }
        playbackStats.presented += 1
        playbackStats.dropped += dropped
        if continuous, pts <= prevNow { playbackStats.late += 1 }
        let t = CACurrentMediaTime()
        if playbackStats.since == 0 { playbackStats.since = t }
        if t - playbackStats.since >= 1 {
            print(String(format: "[PLAYBACK-STATS] t=%.3f presented=%d dropped=%d late=%d pts=%.3f",
                         now, playbackStats.presented, playbackStats.dropped, playbackStats.late, pts))
            // Card-clock measurement (pre-ship removal, docs/BUGS.md): the file clock against the host with output off, where [CADENCE] has no rows.
            if ProcessInfo.processInfo.environment["MANIFOLD_CARDCLOCK_LOG"] == "1", let c = clock?() {
                print(String(format: "[CARDCLOCK-FILE] host %.6f clock %.6f", CACurrentMediaTime(), c))
            }
            playbackStats = (0, 0, 0, t)
        }
    }
    #endif

    /// What the source declared about its chroma, and why the carried chroma is lower when it is.
    /// MAIN THREAD. Set by the source through `setSourceChroma`, cleared by `liveSourceReleased`.
    private(set) var sourceChroma: SourceChroma = .notStated
    private(set) var chromaReason: String?
    /// A fact about the decode that is not a chroma loss ("software decode", SRT). Same lifetime.
    private(set) var chromaNote: String?

    /// The pixel format of the last buffer drawn. Written on the RENDER thread (on change only),
    /// read on main by the readout, cleared on main at a live release: hence the lock.
    private let carriedLock = NSLock()
    private var carriedPixelFormatLocked: OSType?
    var carriedPixelFormat: OSType? {
        carriedLock.lock(); defer { carriedLock.unlock() }; return carriedPixelFormatLocked
    }

    /// A source states its chroma (and, when it carries less than it has, why). Any thread; the
    /// state is held and announced on main, like `setSourceColorSpace`'s announcement.
    func setSourceChroma(_ chroma: SourceChroma, reason: String? = nil, note: String? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.setSourceChroma(chroma, reason: reason, note: note) }
            return
        }
        guard chroma != sourceChroma || reason != chromaReason || note != chromaNote else { return }
        sourceChroma = chroma
        chromaReason = reason
        chromaNote = note
        announceChromaState()
    }

    /// MAIN THREAD. Post the change, and log the readout's own text, so an unattended run reads the
    /// same words the chain readout shows (one line per change, never per frame).
    private func announceChromaState() {
        print("[CHROMA] " + ChromaReadout.text(carried: carriedPixelFormat, source: sourceChroma,
                                               reason: chromaReason, note: chromaNote))
        NotificationCenter.default.post(name: Self.chromaStateDidChange, object: self)
    }

    /// Whether the last buffer drawn was flagged 8-bit. RENDER THREAD only; nil before the first.
    private var lastEightBitSource: Bool?

    /// RENDER THREAD: one `[BITDEPTH]` line per change of the 8-bit flag, never per frame — so a run's
    /// log says which frames the shader took to exactly ×4 (§6.10, *8-bit sources mapped exactly ×4*).
    private func noteEightBitSource(_ eightBit: Bool) {
        guard eightBit != lastEightBitSource else { return }
        lastEightBitSource = eightBit
        NSLog("[BITDEPTH] %@", eightBit
              ? "8-bit source — samples taken to exactly ×4 (low two bits cleared)"
              : "not flagged 8-bit — samples as decoded")
    }

    /// RENDER THREAD: note the format of the buffer about to be drawn; tell main only on change.
    private func noteCarriedPixelFormat(_ pf: OSType) {
        carriedLock.lock()
        let changed = carriedPixelFormatLocked != pf
        carriedPixelFormatLocked = pf
        carriedLock.unlock()
        guard changed else { return }
        DispatchQueue.main.async { self.announceChromaState() }
    }

    /// Posted on the **main thread** when a live source has let go of this renderer — after its
    /// source colour has been cleared. `object` is the renderer. `ScopeColorFeed` blanks the
    /// window's scope traces on it, which is the one trace wipe HLS ever had.
    static let liveSourceDidRelease = Notification.Name("ManifoldLiveSourceDidRelease")

    /// The colour state waiting to be installed on the layer, handed from MAIN to the RENDER
    /// THREAD. Guarded by `refreshLock`, like every other main→render one-shot on this type.
    ///
    /// See the threading note on `setSourceColorSpace` for why the layer is not written on main.
    private struct PendingColorState {
        /// ⚠️ OPTIONAL SINCE PHASE 2a, AND `nil` IS A VALUE HERE — NOT "NOTHING TO DO".
        /// `nil` is Bypass: it is installed on the layer exactly as a real colorspace is, and
        /// means "perform no conversion" (measured, §6.6). "Nothing to do" is `pendingColorState`
        /// itself being nil, one level up. Collapsing the two would make Bypass unreachable.
        let colorSpace: CGColorSpace?
        let wantsEDR: Bool
        /// Colour S1. nil = the identity copy (OS, Bypass, and the Reference cases that need no
        /// shader). Installed with the colorspace, on the render thread, so a frame is never drawn
        /// with one and declared with the other.
        let reference: ReferenceShaderParams?
        /// Colour S5. The CICP matrix the PICTURE decodes with while the source state is `.overridden`,
        /// else nil (the buffer's own tag, as always). Installed with the rest, so a frame is never
        /// decoded under one override and declared under another.
        let decodeMatrix: Int?
        /// Colour S6, L1. The window's Interpretation LUT, or nil. Installed with the rest, so a frame is
        /// never drawn with a LUT the colour state it was published with did not include.
        let lut: InterpretationLUTInstall?
        /// Colour S7 (D1). What a frame drawn under this state goes out with on the DeckLink output.
        let output: FrameOutputState
        /// As macOS Shows It (docs/HLG_MACOS_MODE_PLAN.md): the system's HLG adjustment for an HLG picture (§3), its HDR10
        /// tone map for a PQ picture (§3.10c), or nil. Installed with the colorspace, so a frame is never presented under
        /// one and declared under the other. nil in every other case.
        let edrMetadata: CAEDRMetadata?
        /// `.never` except where `edrMetadata` is set: `.never` would block it (`CALayer.h`, "Never tone map contents").
        /// `.ifSupported` with HLG, `.automatic` with HDR10 (each measured against the system's own result).
        let toneMapMode: CALayer.ToneMapMode
        /// The publish number, logged on install (0.9.1, docs/BUGS.md mode-change warning).
        let seq: UInt64
        /// True when this state, or one it replaced before the render thread took it, came from a SOURCE edge: new
        /// codes in `setSourceColorSpace`, other than the teardown clear and an override set or removed. Only such a
        /// state is judged against `presentsSinceFlush`: a frame of this source presented before it was drawn through a
        /// state that was not this source's. Every other publish (a mode, LUT, display, calibration or override change,
        /// or the teardown clear) replaces a state that was this source's own, so the frame on
        /// screen was right for its state, and the re-present moves it to the new one. Measured 2026-10-30: 84 mode
        /// switches, PQ and HLG, paused and playing, no frame presented under an older state than the one installed.
        let sourceEdge: Bool
        /// The stream color change this state was published for (`StreamColorEdge.id`), else 0. A numbered state waits here for the
        /// first frame of its change; every other state is installed at the top of the next tick.
        let edge: UInt64
    }
    private var pendingColorState: PendingColorState?
    /// RENDER THREAD ONLY. The newest stream color change installed.
    private var installedColorEdge: UInt64 = 0
    /// MAIN. The change the published state belongs to; 0 when it belongs to no frame.
    private var publishedColorEdge: UInt64 = 0
    /// MAIN. Inside `applyColorEdge`.
    private var applyingColorEdge = false
    /// MAIN. While a prepared change waits for its frame: the picture codes of the frames still on screen, for the scope maths, and
    /// whether an announcement is owed once it is installed.
    private var codesUntilColorEdge: (primaries: Int?, transfer: Int?, matrix: Int?)?
    private var colorEdgeAnnouncementOwed = false
    /// MAIN. The last publish number (`PendingColorState.seq`).
    private var colorStatePublishSeq: UInt64 = 0
    /// MAIN. Set by `setSourceColorSpace` around its publish only, so that publish is marked as a source edge.
    private var publishingSourceEdge = false
    /// MAIN. True while the published colour state hands HLG to macOS's HLG adjustment (As macOS Shows It, HLG picture).
    /// The chain readout's verdict reads it; it says what was published, which the `[EDR]` read-back confirms on install.
    private(set) var hlgAdjustmentActive = false
    /// MAIN. While the published colour state hands a PQ picture to macOS's HDR10 tone map (As macOS Shows It, §3.10c):
    /// where its metadata came from, for the log and the `[EDR]` lines. nil otherwise. Read by the chain readout's verdict.
    private(set) var pqToneMapMetadata: String?
    var pqToneMapActive: Bool { pqToneMapMetadata != nil }
    /// RENDER THREAD ONLY. The LUT in force (`PendingColorState.lut`), or nil: the everyday pipeline.
    private var activeLUT: InterpretationLUTInstall?
    /// MAIN. The window's LUT, published with every colour state (decision 5: kept across source changes,
    /// so no source edge clears it). Set only through `setInterpretationLUT`.
    private(set) var interpretationLUT: InterpretationLUTInstall?
    /// RENDER THREAD ONLY. The override's matrix in force (`PendingColorState.decodeMatrix`), or nil.
    private var activeDecodeMatrix: Int?
    /// RENDER THREAD ONLY. The output state in force (`PendingColorState.output`), carried with each frame rendered.
    private var activeOutput = FrameOutputState.initial
    /// RENDER THREAD ONLY. The Reference shader parameters in force, installed from
    /// `pendingColorState` at the top of the tick, exactly like the layer's colorspace.
    private var activeReference: ReferenceShaderParams?
    /// RENDER THREAD ONLY. The layer's `EDRMetadata` (set or not) and `toneMapMode` as last read back, so the read-back
    /// line prints on a change only. `toneMapMode` nil until the first install.
    private var activeEDRMetadataSet = false
    private var activeToneMapMode: CALayer.ToneMapMode?

    /// Colour S2 — the key event that started or ended a hold, so the render thread can log when the
    /// first frame drawn in the new state actually reaches the glass. Main parks it with the colour state
    /// (under `refreshLock`); the render thread takes both in the same locked read, so the stamp
    /// can only attach to the state it belongs to.
    private var pendingCompareStamp: (time: CFTimeInterval, label: String)?
    /// RENDER THREAD ONLY.
    private var activeCompareStamp: (time: CFTimeInterval, label: String)?

    /// MAIN. Colour S2: stamp a hold's key event before the mode change it causes.
    func markCompareEvent(_ label: String, at time: CFTimeInterval) {
        refreshLock.lock(); pendingCompareStamp = (time, label); refreshLock.unlock()
    }

    /// MAIN. The Reference decision for the current source on this window's display, or nil outside
    /// Reference. The chain readout's Transform line is `referencePlan?.summary`.
    private(set) var referencePlan: ReferencePlan?
    private var referenceObservers: [NSObjectProtocol] = []

    /// ── THE TWO INPUTS THE INSTALLED COLOUR STATE IS COMPUTED FROM. MAIN THREAD ONLY. ────────
    ///
    /// Phase 2a (§6.4) makes what reaches the layer a function of TWO things rather than one: the
    /// source's declared colorspace, and this window's display-transform mode. They arrive from
    /// different places at unrelated times — a source load vs. a menu pick — and in either order,
    /// so each is stored and `publishColorState()` recomputes from both. Deriving the mode's
    /// effect at the park site instead would mean a mode set before the first source load was
    /// silently dropped.
    ///
    /// `sourceDerivedColorSpace` is the OUTPUT of `makeColorSpace`, i.e. exactly what used to be
    /// handed straight to `pendingColorState`. Keeping the derivation itself untouched is what
    /// makes the OS path byte-identical to the pre-Phase-2a behaviour BY CONSTRUCTION rather than
    /// by test: in `.os` the value installed is the same object the old code installed.
    /// `private(set)` since Phase 2b: the chain readout reports the SOURCE curve, and it must read
    /// the same value the layer is fed rather than re-deriving it from the CICP codes. Two
    /// derivations of one thing is how a readout starts disagreeing with the picture.
    private(set) var sourceDerivedColorSpace: CGColorSpace?

    /// This window's display-transform mode, mirrored onto the renderer. Seeded to the same
    /// default `WindowChrome` uses, so a renderer that is never told is in OS.
    private var displayTransform: DisplayTransformMode = DisplayTransformMode.defaultMode

    /// The EDR opt-in the current source asks for — `transfer == 16 || transfer == 18`, computed
    /// in `setSourceColorSpace` and stored for the same reason as `sourceDerivedColorSpace`: a
    /// mode change has to be able to re-publish the colour state without a source load.
    private var sourceWantsEDR = false

    /// Colour S6, L2: the colorspace and EDR opt-in of the PICTURE codes — what the layer, Reference and the
    /// export are given. With no stated LUT output these ARE `sourceDerivedColorSpace` (the same object) and
    /// `sourceWantsEDR`, which keeps `.os` byte-identical by construction. Written only by `resolvePictureCodes`.
    private(set) var pictureDerivedColorSpace: CGColorSpace?
    private var pictureWantsEDR = false

    /// ── THE SOURCE'S DECLARED GEOMETRY, HANDED FROM MAIN TO THE RENDER THREAD ────────────
    ///
    /// ⚠️ THIS TYPE HAS NO FORMAT DESCRIPTION AND WILL NOT BE GETTING ONE. `presentImmediate` and
    /// `enqueue` both take a bare `CVPixelBuffer`, and a `CVPixelBuffer` carries neither a `clap`
    /// nor a `pasp`. So both declarations arrive the only way they can: as a PER-SOURCE hand-off,
    /// at the same site and under the same discipline as `setSourceColorSpace` — MAIN COMPUTES,
    /// THE RENDER THREAD INSTALLS, parked under `refreshLock`, consumed at the top of
    /// `performDisplayTick`.
    ///
    /// ⚠️ TWO DECLARATIONS, AND ONLY ONE OF THEM IS APPLIED TO PIXELS. They ride together because
    /// they are read off the same format description in the same main-actor turn, NOT because
    /// they mean the same kind of thing:
    ///
    ///   * `crop` IS APPLIED. It sizes the offscreen and the offscreen pass samples it, which is
    ///     what puts the active picture — and only the active picture — in front of the scopes,
    ///     the v210 convert and the export.
    ///   * `orientation` IS APPLIED (docs/BUGS.md, iPhone clips, 2026-10-29). Like the crop it is a fact about the
    ///     PICTURE, not about the display: an iPhone clip stored 3840×2160 with a 90° turn IS a 2160×3840 picture, and
    ///     its waveform, its export and its SDI frame are of that picture. So it sizes the offscreen (exchanged for a
    ///     quarter turn) and the offscreen pass samples by it. The crop is in stored coordinates and is applied inside
    ///     the turn.
    ///   * `pixelAspect` IS DELIBERATELY NEVER APPLIED. The desqueeze is a DISPLAY transform and
    ///     it stops at the drawable; the offscreen is source pixels and every consumer of it
    ///     means source pixels. This field exists so the frame export can WRITE THE RATIO INTO
    ///     THE FILE (PNG `pHYs` + a filename tag) without baking it into the samples. Anything
    ///     that starts scaling by it has misread the pipeline — see `exportCurrentFrame`.
    ///
    /// The encoded size travels WITH the crop and is not decoration. It is the guard that makes a
    /// double crop impossible: the rect is only applied to a buffer whose dimensions match the
    /// raster the `clap` was declared against. A producer that already cropped (libav's
    /// `apply_cropping` is on by default, and the MXF path goes through libav) hands over a 2880
    /// buffer, which does not match the declared 2944, and the renderer declines rather than
    /// cropping 32 px off a picture that has already lost them.
    private struct SourceGeometry: Equatable {
        let encodedWidth: Int
        let encodedHeight: Int
        let crop: CleanApertureCrop?         // nil → nothing to crop; use the whole buffer
        let pixelAspect: DeclaredPixelAspect // CARRIED, NEVER APPLIED — see above. Of the STORED pixel.
        let orientation: PictureOrientation  // APPLIED — see above

        /// The pixel aspect of a DISPLAYED pixel: the stored one's, exchanged by a quarter turn. What the export writes
        /// and what SDI placement desqueezes by, since both describe the offscreen, which is displayed pixels.
        var displayedPixelAspect: DeclaredPixelAspect {
            guard case .declared(let h, let v) = pixelAspect, orientation.swapsAxes else { return pixelAspect }
            return .declared(horizontal: v, vertical: h)
        }
    }
    /// Parked by `setSourceGeometry` (main), installed at the top of `performDisplayTick`.
    private var pendingGeometry: SourceGeometry?
    /// RENDER THREAD ONLY. What `renderPixelBuffer` actually crops by. nil until a source declares
    /// one, and set back to a cleared value when a deck is emptied.
    private var activeGeometry: SourceGeometry?
    /// MAIN THREAD ONLY — the same value `setSourceGeometry` last parked. Two main-thread readers,
    /// and neither could use the render thread's copy:
    ///
    ///   * the scrub-geometry check (`presentImmediate` → `debugCheckScrubGeometry`), which
    ///     compares a producer's buffer against the ENCODED raster rather than the offscreen;
    ///   * `exportCurrentFrame`, which needs the PIXEL ASPECT to annotate the PNG.
    private var mainSourceGeometry: SourceGeometry?
    /// Interlaced I3: parked by `setSourceInterlaced` (main) under `refreshLock`, installed at the top of
    /// `performDisplayTick` into `activeFieldChroma` (RENDER THREAD ONLY), which the offscreen pass reads per frame.
    private var pendingFieldChroma: Bool?
    private var activeFieldChroma = false
    private var mainSourceInterlaced = false   // MAIN THREAD ONLY: the no-op guard
    /// Whether the last buffer drawn took the per-field chroma. RENDER THREAD only. Starts false, so a progressive
    /// file logs nothing: one `[SCAN]` line when a file turns it on, one when it goes off.
    private var lastFieldChroma = false
    /// Interlaced I4: the window's field view and the field order it is read against. Parked by `setFieldView` (main) under
    /// `refreshLock`, installed at the top of `performDisplayTick` into `activeFieldView` (RENDER THREAD ONLY).
    private var pendingFieldView: (view: FieldView, order: FieldOrder?)?
    private var activeFieldView: (view: FieldView, order: FieldOrder?) = (.weave, nil)
    private var mainFieldView: (view: FieldView, order: FieldOrder?) = (.weave, nil)   // MAIN THREAD ONLY: the no-op guard
    /// The display-only texture a field view is drawn into (offscreen-sized). RENDER THREAD ONLY; nil until a view first needs it.
    private var fieldViewTexture: MTLTexture?
    #if DEBUG
    /// The texture the last completed frame's display copy sampled — the offscreen slot in Weave, `fieldViewTexture` in a field
    /// view — with its view. Set in the render completion under `offscreenIndexLock`; read by the measurement read-back
    /// (`MANIFOLD_DISPLAY_READBACK`, §14.2 decision 10).
    private var readableDisplaySource: (texture: MTLTexture, view: FieldView, order: FieldOrder?)?
    #endif

    /// ── THE DISPLAY RASTER, HANDED FROM MAIN TO THE RENDER THREAD ────────────────────────
    ///
    /// The drawable is sized from the LAYOUT, in device pixels, and no longer from the source. See
    /// `setLayoutSize` for why, and `installPendingDrawableSize` for where it lands.
    ///
    /// Under `refreshLock` and installed at the top of `performDisplayTick`, for exactly the reason
    /// `pendingColorState` is: `drawableSize` is a CAMetalLayer property, the render thread is
    /// inside `nextDrawable()` on that same layer, and writing it from main is the concurrent
    /// mutation this file's threading note already forbids. One writer, one thread.
    private var pendingDrawableSize: CGSize?

    /// The layout size most recently reported by the view, in device pixels. MAIN THREAD ONLY —
    /// it exists so `setLayoutSize` can drop the ~72/s of identical reports a live resize produces
    /// without taking `refreshLock` for each one.
    private var lastReportedLayoutPixels: CGSize = .zero

    /// True once a colour state has been queued at least once. MAIN THREAD ONLY — it exists purely
    /// to stop the "same codes, do nothing" early-out from swallowing the very FIRST call, whose
    /// codes (nil, nil, nil) match the initial values of the three stored codes. Deliberately not
    /// set from the render thread: a flag read on main should be written on main.
    private var hasQueuedColorState = false

    /// ── THE SEAM THE VERBOSE COLOUR DIAGNOSTIC IS GATED ON ───────────────────────────────────
    ///
    /// True once a source has published a REAL colour state; cleared by the `(nil, nil, nil)` clear
    /// that every teardown posts (`FrameEngine.stop`). So it means "this source has already been
    /// diagnosed", which is the distinction the `[CSPROBE]` block was always implicitly sized for
    /// and never actually expressed.
    ///
    /// ⚠️ NOT `hasQueuedColorState`, WHICH LOOKS LIKE THE SAME THING AND IS NOT. That one is set
    /// true on the first install and NEVER reset — it is a process-lifetime latch guarding the
    /// re-assert no-op, so reusing it here would emit the diagnostic once per LAUNCH rather than
    /// once per source, and every file after the first would open undiagnosed.
    private var hasDiagnosedColorForSource = false

    /// The EDR opt-in the last headroom line was logged against, so a mid-source change that
    /// FLIPS it still reports — see the gate in `setSourceColorSpace`. nil = never logged.
    private var lastLoggedEDROptIn: Bool?

    /// Presents since the last `flush()`, i.e. since the current source began.
    ///
    /// ⚠️ SINCE THE FLUSH, NOT SINCE LAUNCH, AND THE DIFFERENCE IS THE WHOLE POINT. A cumulative
    /// count answers the wrong question the moment a deck opens a SECOND file: frames of the
    /// previous file were legitimately presented, so any non-zero total would read as a fault.
    /// A flush is the source boundary (every load and every seek goes through one), so counting
    /// from there is what makes "did this source's colour state land before this source's first
    /// frame?" a question with a true answer. Written on the render thread; reset under
    /// `refreshLock` in `flush()`.
    private var presentsSinceFlush: UInt64 = 0

    /// Derive the layer's colorspace from the source's authoritative color tags
    /// (CICP codes from MediaInspector) and hand it to the render thread to install.
    ///
    /// ── CALLED BEFORE THE FIRST FRAME EXISTS, NOT WHENEVER INSPECTION FINISHES ──────────────
    ///
    /// The load path calls this through `FrameEngine.onSourceColorTags` at the point the video
    /// track's format description is in hand and BEFORE `beginReading` — the only thing that can
    /// produce a frame. It used to be driven solely by `.onChange(of: engine.metadata)`, i.e. by
    /// a detached inspection Task plus a SwiftUI update pass, which lost the race to the first
    /// present. That observer still calls this with the same three codes; the equality check
    /// below turns it into a no-op re-assert.
    ///
    /// ── THREADING: THE LAYER IS WRITTEN ON THE RENDER THREAD, AND ONLY THERE ────────────────
    ///
    /// `CAMetalLayer` is not safe to mutate concurrently with drawable acquisition, and the
    /// render thread calls `nextDrawable()` / `present()` / sets `drawableSize` on this same
    /// layer every tick. The old code wrote `colorspace` and `wantsExtendedDynamicRangeContent`
    /// from MAIN inside a `CATransaction`, and its comment claimed the transaction made that
    /// safe. It does not: a transaction orders the mutation with respect to the layer tree's
    /// commit, not with respect to another thread inside `nextDrawable`. It was only ever
    /// ACCIDENTALLY safe, because it fired once per source at a moment when — as it turns out —
    /// the race with the first frame was usually being lost anyway.
    ///
    /// Two things make that no longer good enough, and they arrive together: this fix makes the
    /// call land in the middle of a load rather than after it, and mid-stream colorimetry changes
    /// (an NDI source switch, an in-band SPS change on WHEP/SRT) make a SECOND call during live
    /// playback ordinary rather than hypothetical.
    ///
    /// So the discipline is the one the rest of this file already uses for `pendingClear`,
    /// `pendingRefresh` and `pendingSeekRender`: MAIN COMPUTES, THE RENDER THREAD INSTALLS.
    /// The CGColorSpace is built here (pure CoreGraphics, no layer involved), parked under
    /// `refreshLock`, and applied at the TOP of `performDisplayTick` — before that tick can touch
    /// a drawable. There is then exactly one writer of the layer's colour properties, on one
    /// thread, and it can never interleave with a present.
    ///
    /// `pendingRefresh` is set with it so the state also reaches a frame that is ALREADY on
    /// screen: a colorspace applies at present time, so a change with nothing new to draw would
    /// otherwise sit installed and invisible until the next frame — which, paused, means until
    /// the user hits play. That is precisely the bug this whole change exists to remove, and the
    /// re-render is what closes it for the mid-session case as well as the load case.
    /// ── THE DISPLAY TRANSFORM FOR THIS WINDOW — Phase 2a, §6.4 ──────────────────────────────
    ///
    /// Call from MAIN. Mirrors `WindowChrome.displayTransform` onto the renderer and re-publishes
    /// the colour state, so the change reaches a frame that is ALREADY on screen.
    ///
    /// ⚠️ **THE RE-PRESENT IS THE WHOLE POINT, AND IT IS NOT OPTIONAL.** A `CAMetalLayer` applies
    /// its colorspace AT PRESENT TIME. Installing a new one with nothing to draw leaves it sitting
    /// on the layer, invisible, until the next present — which on a paused deck means until the
    /// user hits play. That is the 2026-08-11 first-frame bug exactly (`docs/BUGS.md`, "A file's
    /// first frame is presented before the layer knows what colour it is"), and it is worth
    /// knowing that A WINDOW NUDGE DOES NOT REPAIR IT: re-compositing a window is not re-presenting
    /// its drawable. `publishColorState` sets `pendingRefresh`, which is the only thing that does.
    ///
    /// Comparing this control against a paused reference frame is the primary way it will be used
    /// (§6.1 — the modes are a comparison instrument), so "works only during playback" would not
    /// be a rough edge, it would be the feature failing in its main case.
    func setDisplayTransform(_ mode: DisplayTransformMode) {
        // ⚠️ NOT GUARDED BY `hasQueuedColorState`, and deliberately separate from the re-assert
        // no-op in `setSourceColorSpace`. That guard compares CICP CODES, which a mode change does
        // not touch — routing a mode change through it would compare it against the wrong thing
        // and swallow it. This guard compares the mode.
        guard displayTransform != mode else { return }
        displayTransform = mode
        print("[EDR] display transform → \(mode.logLabel)"
            + (mode == .bypass ? "  ⚠️ DIAGNOSTIC — no color management, never correct (§6.1)" : ""))
        publishColorState()
        // The readout's Transform line comes from `referencePlan`, which exists only after the
        // publish above.
        sourceColorStateChanged()
    }

    /// Park the colour state computed from BOTH inputs, for the render thread to install.
    ///
    /// The one place the display-transform mode is applied, so there is exactly one answer to
    /// "what reaches the layer" no matter which input changed. MAIN THREAD ONLY.
    ///
    /// ⚠️ **`.os` MUST STAY BYTE-IDENTICAL TO THE PRE-PHASE-2a PATH** — that is the no-regression
    /// guarantee for everyone who never touches this control, and it is bought here by installing
    /// the *same object* `makeColorSpace` returned, with the *same* EDR flag, exactly as the old
    /// code did. The mode is a choice between that value and `nil`, and nothing else in the colour
    /// path is conditional on it. Anything that makes `.os` compute rather than pass through has
    /// broken the guarantee.
    ///
    /// The two exceptions, 2026-10-30 (docs/HLG_MACOS_MODE_PLAN.md): an HLG picture in `.os` also gets the system's HLG
    /// adjustment, and a PQ picture its HDR10 tone map (§3.10c) (`edrMetadata`, `toneMapMode`). Their pixels are
    /// unchanged; only the layer's presentation metadata differs. Every SDR picture in `.os` is installed exactly as before.
    ///
    /// Colour S6, L2: THREE inputs now — the source, the mode, and the LUT. Everything published here that
    /// describes the picture comes from the PICTURE codes (`pictureDerivedColorSpace`, `pictureWantsEDR`, the
    /// Reference plan); only the decode matrix comes from the SOURCE codes, because it decodes the source.
    private func publishColorState() {
        guard let cs = pictureDerivedColorSpace else { return }
        colorStatePublishSeq &+= 1

        // ⚠️ `nil` IS THE PAYLOAD IN BYPASS, NOT AN ERROR. Measured in Phase 1 (§6.6): a layer with
        // `colorspace = nil` performs NO CONVERSION. The LG discriminates there — sRGB and its
        // display profile genuinely differ — and `nil` tracked the display profile, not sRGB.
        //
        // Stated to the limit it was actually measured: "performs no conversion" and "substitutes
        // the display's own profile" are indistinguishable IN PRINCIPLE, because declaring the
        // destination as the source IS an identity transform, so both models predict every
        // observation. What is settled is that `nil` substitutes nothing ELSE — sRGB, the
        // plausible candidate, is ruled out.
        let installed: CGColorSpace?
        var reference: ReferenceShaderParams? = nil
        // HLG in As macOS Shows It only (docs/HLG_MACOS_MODE_PLAN.md): the picture's transfer, not the source's, so a LUT
        // stated as HLG gets the adjustment and an HLG source under a LUT stated as 709 does not. Reference and Bypass
        // never get it: Reference transcodes HLG to PQ itself and does not tone-map (DECISION 2026-08-28, as amended).
        let hlgAdjust = displayTransform == .os && pictureTransferCode == 18 && Self.edrMetadataAvailable
        // PQ in As macOS Shows It (docs/HLG_MACOS_MODE_PLAN.md §3.10c): the system's HDR10 tone map, `.automatic` + `hdr10`,
        // measured to reproduce QuickTime Player at headroom 1.0 (ASUS, every grey bar) and 4.48 (LG, by eye). At ANY
        // headroom: the compositor adapts to the display, so these values don't change when the window moves or HDR is
        // toggled. They are installed again on a move all the same (`installLinkTargetObservers`).
        // The picture's transfer, as for HLG. Reference and Bypass never get it: Reference is absolute, 1.0 = 100 nits.
        let pqToneMap = displayTransform == .os && pictureTransferCode == 16 && Self.edrMetadataAvailable
        // The source's mastering luminance, only when it describes the picture: a LUT's stated output is not the graded
        // picture the metadata describes (as `OutputSignal` below). Otherwise the system defaults, which measured
        // identical on screen to a file's 1000-nit mastering (§3.10c a).
        let pqMastering = pqToneMap && !pictureStatedByLUT
            ? sourceHDR10?.mastering.flatMap { $0.hasLuminance && $0.maxLuminance > $0.minLuminance ? $0 : nil } : nil
        let edrMetadata: CAEDRMetadata?
        let toneMapMode: CALayer.ToneMapMode
        if hlgAdjust {
            (edrMetadata, toneMapMode) = (CAEDRMetadata.hlg, .ifSupported)
        } else if pqToneMap {
            // `opticalOutputScale` 100 is the header's "1.0 = diffuse white of 100 nits" (`CAEDRMetadata.h`). On this
            // PQ-encoded rgba16Float drawable 100, 203 and 10 000 measured byte-identical (§3.10b finding 4).
            // ⚠️ `.automatic`, NOT `.ifSupported`: with the same metadata `.ifSupported` gives a different, darker curve,
            // rejected in §3.8. `.automatic` with no metadata does not tone-map at all (§3.10b (a)).
            (edrMetadata, toneMapMode) = (pqMastering.map {
                CAEDRMetadata.hdr10(minLuminance: Float($0.minLuminance), maxLuminance: Float($0.maxLuminance), opticalOutputScale: 100)
            } ?? CAEDRMetadata.hdr10(displayInfo: nil, contentInfo: nil, opticalOutputScale: 100), .automatic)
        } else {
            (edrMetadata, toneMapMode) = (nil, .never)
        }
        switch displayTransform {
        case .os:
            installed = cs
            referencePlan = nil
        case .bypass:
            installed = nil
            referencePlan = nil
        case .reference:
            // Colour S1. The plan reads the renderer's codes — never the buffer tags — so an override
            // reaches the display transform as it reaches everything else (§6.9 finding 11). Since L2 the
            // PICTURE codes: a LUT stated as PQ is planned as PQ.
            let screen = hostingScreen
            // 0.9.1: an HLG picture is transcoded to PQ and its layer tagged PQ, built by the constructor every PQ source's
            // layer comes from. Only for HLG, and only for primaries a PQ layer exists for (else the plan refuses).
            let pq = pictureTransferCode == 18 && HLGToPQ.luminanceWeights(primariesCode: picturePrimariesCode) != nil
                ? Self.makeColorSpace(primaries: picturePrimariesCode, transfer: 16, matrix: pictureMatrixCode) : nil
            let plan = ReferencePlan.make(transferCode: pictureTransferCode, primariesCode: picturePrimariesCode,
                                          sourceColorSpace: cs, pqColorSpace: pq,
                                          calibration: DisplayCalibrationStore.shared.calibration(for: screen),
                                          displayName: screen?.localizedName)
            if plan != referencePlan { print(plan.logLine) }
            referencePlan = plan
            installed = plan.layerColorSpace
            reference = plan.shader
        }

        refreshLock.lock()
        // Colour S5: an override's matrix decodes the picture. A stream's override already re-tags its
        // buffers, so for a stream this is the tag it carries anyway; a FILE's buffers keep the file's tag,
        // and without this a file override would move the scopes, SDI and readout but not the picture.
        // Never set on Auto, so every un-overridden source decodes exactly as before.
        let decodeMatrix = sourceColorProvenance == .overridden ? (sourceMatrixCode ?? 1) : nil
        // Colour S7: the output signal, from the picture codes and the source's HDR10 metadata — the source's only
        // when it describes the picture: a LUT's stated output space is not the graded picture its metadata describes.
        let signal = OutputSignal.resolve(picturePrimaries: picturePrimariesCode, pictureTransfer: pictureTransferCode,
                                          source: pictureStatedByLUT ? nil : sourceHDR10.map(Self.sourceHDRMetadata))
        pendingColorState = PendingColorState(colorSpace: installed, wantsEDR: pictureWantsEDR,
                                              reference: reference, decodeMatrix: decodeMatrix,
                                              lut: interpretationLUT,
                                              output: FrameOutputState(signal: signal,
                                                                       v210MatrixCode: signal.sdiMatrixCode(pictureMatrix: pictureMatrixCode)),
                                              edrMetadata: edrMetadata, toneMapMode: toneMapMode,
                                              seq: colorStatePublishSeq,
                                              // A source edge not yet installed stays one when a later publish replaces it.
                                              sourceEdge: publishingSourceEdge || (pendingColorState?.sourceEdge ?? false),
                                              edge: publishedColorEdge)
        // A stream's change is drawn with its own frame, so there is no frame on screen to draw again under it.
        if !applyingColorEdge { pendingRefresh = true }
        refreshLock.unlock()
        wakeDisplayLink()
        hlgAdjustmentActive = hlgAdjust
        let pqLine = !pqToneMap ? nil
            : pqMastering.map { String(format: "mastering %g–%g nits, from the source", $0.minLuminance, $0.maxLuminance) }
              ?? (pictureStatedByLUT ? "system defaults: the picture is a LUT's stated output"
                                     : "system defaults: the source declares no mastering luminance")
        if pqLine != pqToneMapMetadata {
            pqToneMapMetadata = pqLine
            if let pqLine { print("[EDR] PQ → macOS HDR10 tone map: toneMapMode automatic · hdr10 (\(pqLine)) — AS MACOS SHOWS IT") }
        }
        deckLinkLock.lock(); deckLinkCurrentSignal = signal; deckLinkLock.unlock()
        if signal != pictureOutputSignal {
            pictureOutputSignal = signal
            print("[DeckLink] signal → \(signal.logLine)")
        }
    }

    /// MAIN. Colour S6, L2 (D3): recompute the picture codes, colorspace and EDR opt-in from the source codes
    /// and the LUT. The ONLY writer of the `picture*` state. Returns true when the picture's codes moved.
    ///
    /// ⚠️ NOT STATED → THE SOURCE'S OWN OBJECT. With no LUT, or a LUT at Same as Source, the colorspace is
    /// `sourceDerivedColorSpace` itself, not a rebuild of it: the no-LUT path installs exactly what it did
    /// before L2, by construction (the same guarantee `publishColorState` states for `.os`).
    @discardableResult
    private func resolvePictureCodes() -> Bool {
        let before = (picturePrimariesCode, pictureTransferCode, pictureMatrixCode, pictureStatedByLUT)
        let r = PictureCodes.resolve(source: (sourcePrimariesCode, sourceTransferCode, sourceMatrixCode),
                                     lutLoaded: interpretationLUT != nil, lutOutput: lutOutputSpace)
        (picturePrimariesCode, pictureTransferCode, pictureMatrixCode, pictureStatedByLUT)
            = (r.primaries, r.transfer, r.matrix, r.statedByLUT)
        if r.statedByLUT {
            pictureDerivedColorSpace = Self.makeColorSpace(primaries: r.primaries, transfer: r.transfer, matrix: r.matrix)
            pictureWantsEDR = (r.transfer == 16 || r.transfer == 18)
        } else {
            pictureDerivedColorSpace = sourceDerivedColorSpace
            pictureWantsEDR = sourceWantsEDR
        }
        let moved = before != (picturePrimariesCode, pictureTransferCode, pictureMatrixCode, pictureStatedByLUT)
        if moved { onPictureCodesChanged?() }
        return moved
    }

    /// MAIN. Called when the picture codes change (a source edge, a LUT or its output space). `WindowDeck` publishes
    /// `pictureIsHDR` from it, for Share Frame's "(SDR)" titles (Robbie, 2026-11-15).
    var onPictureCodesChanged: (() -> Void)?

    /// MAIN. The PICTURE is PQ or HLG (picture codes, not source codes: a LUT stated as 709 makes an HDR source SDR here).
    var pictureIsHDR: Bool { ShareLabel.isHDR(transfer: pictureTransferCode) }

    /// The `[EDR]` suffix that says the layer is configured from the LUT's stated output space; empty otherwise,
    /// so every no-LUT line reads exactly as before L2.
    private var pictureLogSuffix: String {
        guard pictureStatedByLUT else { return "" }
        func c(_ v: Int?) -> String { v.map(String.init) ?? "–" }
        return "  — the LUT's stated output space, CICP \(c(picturePrimariesCode))-\(c(pictureTransferCode))-"
            + "\(c(pictureMatrixCode)) (source \(c(sourcePrimariesCode))-\(c(sourceTransferCode))-\(c(sourceMatrixCode)))"
    }

    /// The two `[EDR]` lines that say what reaches the layer: its colorspace in the current mode, and the EDR opt-in.
    /// From the PICTURE (L2), worded exactly as before when no LUT states an output space.
    ///
    /// ⚠️ REPORTS WHAT REACHES THE LAYER, NOT WHAT THE SOURCE DERIVED TO. In Bypass the layer
    /// gets `nil` and this line would otherwise name a colorspace the picture is not being
    /// drawn through — the exact class of instrument bug §6.5 records twice (the probe that
    /// compared ICC encodings as strings, and `recordPTSContinuity` comparing Doubles): a log
    /// that describes the intent instead of the installed state sends someone hunting a shift
    /// that is not where the line says it is.
    private func logLayerState() {
        guard let cs = pictureDerivedColorSpace else { return }
        let csName = Self.colorSpaceIdentity(cs)
        let layerLine: String
        switch displayTransform {
        case .os:
            layerLine = "\(csName)  (wideGamut=\(cs.isWideGamutRGB))"
        case .bypass:
            layerLine = "nil — BYPASS, no conversion  (source derived \(csName))"
        case .reference:
            // The plan's colorspace, not the picture's: for HLG they differ (0.9.1, the layer is tagged PQ).
            if let planCS = referencePlan?.layerColorSpace {
                let shader: String
                switch referencePlan?.shader?.mode {
                case nil: shader = ", identity copy"
                case 2:   shader = ", HLG → PQ shader (BT.2408, 1000 nits)  (source derived \(csName))"
                default:  shader = ", BT.1886 shader"
                }
                layerLine = "\(Self.colorSpaceIdentity(planCS))  (wideGamut=\(planCS.isWideGamutRGB))  — REFERENCE" + shader
            } else {
                layerLine = "nil — REFERENCE on a calibrated display, no conversion  (source derived \(csName))"
            }
        }
        print("[EDR] layer colorspace = " + layerLine + pictureLogSuffix)
        print("[EDR] wantsExtendedDynamicRangeContent = \(pictureWantsEDR)"
            + (pictureWantsEDR ? "  (HDR transfer \(pictureTransferCode.map(String.init) ?? "nil") → EDR ON)"
                               : "  (SDR source → EDR OFF, unchanged path)")
            + pictureLogSuffix)
        print("[EDR] EDRMetadata = "
            + (hlgAdjustmentActive ? "HLG (macOS HLG adjustment, follows display peak) · toneMapMode = ifSupported — AS MACOS SHOWS IT"
               : pqToneMapMetadata.map { "HDR10 (\($0); macOS HDR10 tone map, follows display) · toneMapMode = automatic — AS MACOS SHOWS IT" }
               ?? "nil · toneMapMode = never"))
    }

    /// Whether As macOS Shows It can hand HDR to the system: `CAEDRMetadata.hlg` with `toneMapMode = .ifSupported` for HLG
    /// (docs/HLG_MACOS_MODE_PLAN.md §3.6a, measured: `.never` blocks it, `.ifSupported` gives one conversion, equal to ColorSync's
    /// HLG → SDR at headroom 1.0, and matched QuickTime by eye at headroom 4.48), and `CAEDRMetadata.hdr10` with `.automatic`
    /// for PQ (§3.10c, matched QuickTime on screen at 1.0 and by eye at 4.48).
    static let edrMetadataAvailable: Bool = {
        guard CAEDRMetadata.isAvailable else {
            print("[EDR] ⚠️ CAEDRMetadata unavailable — HLG and PQ in As macOS Shows It get no system tone map")
            return false
        }
        return true
    }()

    /// - Parameter provenance: **where these codes came from, stated by the caller.** Required,
    ///   and deliberately without a default: `SourceColorProvenance` records why deriving it here
    ///   was wrong for NDI and WHEP, and a default would let the next source in re-introduce the
    ///   same defect silently. A source whose undeclared axes arrive as nil passes
    ///   `.fromCodes(...)`, which says so at the call site.
    /// Announce that the source colour state a readout describes has moved.
    ///
    /// Called from `setSourceColorSpace` for the codes, and from the **range** observer in
    /// `ContentView` — a range override changes no CICP code but does change the Source line, and
    /// there is no other edge that would carry it.
    ///
    /// Main thread; hops if it has to, because a live source's publish site is not always main.
    func sourceColorStateChanged() {
        // A stream's change is announced when its first frame is drawn (`colorEdgeInstalled`), not while it waits.
        if Thread.isMainThread, applyingColorEdge { colorEdgeAnnouncementOwed = true; return }
        let post = { NotificationCenter.default.post(
            name: Self.sourceColorStateDidChange, object: self) }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }

    /// A live source has let go of this renderer (`SavedDisplayProviders.restore`, the one point
    /// every live teardown reaches — normal disconnect and drop-on-error alike). MAIN THREAD.
    ///
    /// Forgets the departed stream's source colour with the same nil codes `FrameEngine.stop()`
    /// publishes for a file, so the renderer, the chain readout and the scope headers stop
    /// describing a stream that is gone. Safe after `clearToBlack`: the render thread consumes
    /// the pending clear first and drops the retained frame, so the re-present this sets has
    /// nothing to repaint.
    func liveSourceReleased() {
        // Colour S6, L3: released BEFORE the clearing call announces, so the readout and the scope headers read
        // "no source" at once. Without it the deck still owned the stream for that announcement, and the scope
        // header named the LUT's stated space for a millisecond after the teardown (measured, L3 run a).
        liveSourceWasReleased = true
        releasingLiveSource = true
        setSourceColorSpace(primaries: nil, transfer: nil, matrix: nil, provenance: .assumed)
        releasingLiveSource = false
        setSourceColorNote(nil)
        // The departed stream's chroma goes with its colour: the readout must not describe it.
        carriedLock.lock(); carriedPixelFormatLocked = nil; carriedLock.unlock()
        sourceChroma = .notStated
        chromaReason = nil
        chromaNote = nil
        announceChromaState()
        NotificationCenter.default.post(name: Self.liveSourceDidRelease, object: self)
    }

    /// `hdr10` (colour S7, D7): the source's HDR10 static metadata, or nil when it states none. It describes the
    /// output's static metadata only. Every caller that knows a source's metadata passes it on every call.
    func setSourceColorSpace(primaries: Int?, transfer: Int?, matrix: Int?,
                             provenance: SourceColorProvenance, hdr10: HDR10StaticMetadata? = nil) {
        // Colour S6, L3: any source stating its colour ends the released state (`liveSourceReleased` sets it,
        // around its own clearing call). Before the no-op guard: a new source can state the cleared codes.
        if !releasingLiveSource { liveSourceWasReleased = false }
        // A color stated outside a stream's frames (an activation, a teardown, a file) is installed at once.
        if !applyingColorEdge {
            publishedColorEdge = 0
            codesUntilColorEdge = nil
            colorEdgeAnnouncementOwed = false
        }
        // A RE-ASSERT OF THE SAME CODES IS A NO-OP. The metadata observer now arrives second with
        // the values the load path already published; without this it would re-post the state,
        // re-render a frame and print the [EDR] block a second time per source.
        //
        // ⚠️ THE PROVENANCE IS PART OF THE COMPARISON. An NDI override to the preset the stream
        // was already assumed to be — Auto 709 → Rec.709 (SDR) — moves no code at all, and
        // without this term it would be swallowed here and the readout would keep saying
        // "assumed" about a user assertion.
        if hasQueuedColorState, sourcePrimariesCode == primaries,
           sourceTransferCode == transfer, sourceMatrixCode == matrix,
           sourceColorProvenance == provenance, sourceHDR10 == hdr10 {
            return
        }
        hasQueuedColorState = true
        // Same source, not a source edge (0.9.1, `PendingColorState.sourceEdge`): the teardown clear, and an override
        // set or removed (NDI or file). Read before the provenance below is replaced.
        let sameSource = (primaries == nil && transfer == nil && matrix == nil)
            || provenance == .overridden || sourceColorProvenance == .overridden
        // Store the raw CICP codes FIRST (before the colorspace guard) so the CIE scope can
        // pick its RGB→XYZ matrix + EOTF even when CGColorSpace construction below fails.
        sourcePrimariesCode = primaries
        sourceTransferCode = transfer
        sourceMatrixCode = matrix
        sourceColorProvenance = provenance
        sourceHDR10 = hdr10
        // ⚠️ `defer`, AND NOT A CALL HERE — MEASURED, BECAUSE THE WRONG ORDER RENDERS AS SOMETHING
        // PLAUSIBLE. Announcing at this point publishes the new CICP codes while
        // `sourceDerivedColorSpace` still holds the PREVIOUS source's colorspace, and the chain
        // readout recomputes from both: its Source line said `PQ … CICP 9-16-9 — overridden` and
        // its VERDICT, which compares the source curve against the display's, still said "passing
        // this picture through unchanged" — the 709 answer, under a PQ heading. Deferring puts the
        // announcement after `sourceDerivedColorSpace` is installed on EVERY exit path, including
        // the `makeColorSpace` guard below.
        defer { sourceColorStateChanged() }
        // Never assign nil — makeColorSpace guarantees non-nil, but guard anyway.
        guard let cs = Self.makeColorSpace(primaries: primaries, transfer: transfer, matrix: matrix) else { return }

        // E2 — EDR opt-in, DELEGATE-FIRST: we do NOT decode PQ/HLG ourselves. The buffer stays
        // transfer-ENCODED (PQ code values), the layer carries the matching PQ/HLG colorspace
        // (makeColorSpace above resolves (9,16) → kCGColorSpaceITUR_2100_PQ), and macOS applies
        // the EOTF and tone-maps to the display's headroom. This flag is what lets it: without
        // it the drawable is SDR-clamped and PQ diffuse white (0.58 in the buffer) shows as 58%
        // grey instead of white.
        //
        // HDR-CONDITIONAL, not globally on. The flag is scoped to PQ (16) and HLG (18) sources
        // and left OFF for everything else, so the SDR path's layer configuration is bit-for-bit
        // what it was before E2 — SDR cannot regress, by construction rather than by test.
        // That matters for two concrete reasons:
        //   1. SDR is committed and validated; the E1 gate work showed how easily a "global,
        //      surely-harmless" flag reaches the output.
        //   2. Our SDR content is NOT confined to [0,1]: the legal ramp peaks at 1.000977, and
        //      E1's float target now PRESERVES that superwhite instead of clamping it. Whether a
        //      global EDR opt-in would lift those values above SDR white in a non-extended
        //      CoreMedia709 space is exactly the kind of question we should not be guessing at.
        //      Scoping the flag to HDR sources removes the question instead of betting on it.
        let isHDRTransfer = (transfer == 16 || transfer == 18)   // PQ / HLG

        // HAND OFF; DO NOT ASSIGN. The layer's colour properties are written on the render thread
        // only — see the threading note above. `pendingRefresh` rides along so a frame already on
        // screen is re-presented under the new state rather than waiting for the next one.
        sourceDerivedColorSpace = cs
        sourceWantsEDR = isHDRTransfer
        // Colour S6, L2: the picture codes follow the source unless a LUT states its output.
        resolvePictureCodes()
        publishingSourceEdge = !sameSource
        publishColorState()
        publishingSourceEdge = false

        // NOTE: edrMetadata (CAEDRMetadata) is set for TWO cases only, by `publishColorState`: an HLG or a
        // PQ picture in As macOS Shows It (docs/HLG_MACOS_MODE_PLAN.md §3 and §3.10c, 2026-10-30). Everything
        // else, Reference PQ included, displays from colorspace + the opt-in alone, as E3 established.

        // ── ⚠️ THREE TIERS OF LOGGING, BECAUSE THIS IS NO LONGER A ONCE-PER-SOURCE EVENT ────
        //
        // Every line below was written when a colour state arrived EXACTLY ONCE PER FILE OPEN, and
        // the volume was sized for that. It is no longer true: an ABR source (HLS) re-publishes on
        // every rendition change, because renditions are tagged individually — a measured bipbop
        // ramp moved primaries/matrix 6→1 as it stepped 416×234 → HD. A flapping ladder on a poor
        // link does it repeatedly. Unconditional, that emitted ~17 lines plus an `NSApp.windows`
        // walk per step and buried the `[HLS]` heartbeat that reports fps and latency.
        //
        // So the tiers are, cheapest and most frequent first:
        //
        //   1. THE STATE ITSELF — always. Three lines, no allocation beyond the strings, and it is
        //      the record of what the layer is actually set to. A mid-stream change MUST show up
        //      here or the log stops describing the picture; it is marked as such so a reader can
        //      tell a rendition step from a source load without counting lines.
        //   2. EDR HEADROOM — on a source load, and on any change that FLIPS the EDR opt-in. The
        //      headroom is a property of the DISPLAY, not the source, so re-reading it per
        //      rendition is nearly always noise — but an SDR→PQ rendition step is exactly when it
        //      becomes decision-relevant, so that case is kept.
        //   3. THE `[CSPROBE]` DUMP — source load only. Thirteen lines describing a CGColorSpace,
        //      whose own header calls it "⚠️ TEMPORARY". It answers "what did CoreVideo build from
        //      these tags", which is a question about the TAGS, and a rendition step that reports
        //      its tags in tier 1 has already answered everything tier 3 would repeat.
        //
        // ⚠️ THE CLEAR IS NOT A SOURCE. `(nil, nil, nil)` is the teardown post, and it neither
        // diagnoses nor logs headroom — there is nothing to describe. It RESETS the latch, which
        // is what makes "per source" mean per source rather than per launch.
        let isClear = (primaries == nil && transfer == nil && matrix == nil)
        let isFirstForSource = !hasDiagnosedColorForSource

        let origin = isClear ? " (cleared — no source)"
                             : (isFirstForSource ? "" : " (MID-SOURCE CHANGE — e.g. an ABR rendition step)")
        print("[EDR] source tags: primaries=\(primaries.map(String.init) ?? "nil") "
            + "transfer=\(transfer.map(String.init) ?? "nil") "
            + "matrix=\(matrix.map(String.init) ?? "nil")\(origin)")
        // What reaches the layer (see `logLayerState`). Colour S6, L2: the layer is configured from the PICTURE, which is the source unless a LUT states its
        // output space; then these two lines name the picture and say so (`pictureLogSuffix`).
        logLayerState()

        if isClear {
            hasDiagnosedColorForSource = false
            lastLoggedEDROptIn = nil
            return
        }

        // ⚠️ THE CONTEXT IS DERIVED, NOT HARDCODED. It read `"source load"` unconditionally, which
        // printed `headroom (source load)` in the middle of a ladder step when nothing had loaded —
        // a line that would be read later as evidence of a load that never happened.
        let edrFlipped = (lastLoggedEDROptIn != nil && lastLoggedEDROptIn != pictureWantsEDR)
        if isFirstForSource || edrFlipped {
            // Colour S4: THIS window's screen (BUGS.md hazard rule 3), not the app's main window.
            Self.logEDRHeadroom(context: isFirstForSource ? "source load"
                                                          : "EDR opt-in changed mid-source",
                                screen: Thread.isMainThread ? hostingScreen : nil,
                                window: Thread.isMainThread ? hostWindowNumber : nil)
            lastLoggedEDROptIn = pictureWantsEDR
        }

        guard isFirstForSource else { return }
        hasDiagnosedColorForSource = true

        #if DEBUG   // ⚠️ TEMPORARY — delete these 3 lines with the dumpColorSpaceDiagnostic block.
        Self.dumpColorSpaceDiagnostic(cs, primaries: primaries, transfer: transfer,
                                      matrix: matrix, layer: metalLayer)
        #endif
    }

    /// ── THE SOURCE'S DECLARED GEOMETRY, SET ONCE PER SOURCE, EXACTLY LIKE ITS COLOUR STATE ───
    ///
    /// Call from MAIN, with the ENCODED raster (`CMVideoFormatDescriptionGetDimensions`) and the
    /// `clap` and `pasp` atoms as declared. `(0, 0, .undeclared, .undeclared)` is the CLEAR —
    /// publish it on teardown and on every source that declares nothing, for the same reason
    /// `setSourceColorSpace(nil, nil, nil)` exists: a deck emptied by an unload must not hand the
    /// next source the departed file's geometry. Holding a stale crop is worse than holding no
    /// crop, because it would take 32 px off a file that never asked for it; holding a stale
    /// `pasp` would put another file's squeeze in this one's exported filename.
    ///
    /// The two atoms are used very differently — one crops the pixels, one only annotates an
    /// exported file and never touches a sample. See `SourceGeometry` for that split.
    ///
    /// ── THE ORDERING HAZARD, AND WHY IT DOES NOT FIRE ────────────────────────────────────────
    ///
    /// The parking pattern brings the hazard the colour state used to have: a frame landing before
    /// the aperture would render UNCROPPED, and the aperture's arrival would then reallocate the
    /// offscreen ring — one wrong frame and one realloc, at source load.
    ///
    /// It does not happen, and the reason is placement rather than luck. `FrameEngine` calls this
    /// from the SAME point it calls `setSourceColorSpace`: on the main actor, off the format
    /// description already in hand, and BEFORE `beginReading` — which is the only thing in that
    /// function that creates a reader and therefore the only thing that can enqueue a frame.
    /// Nothing between that call and there produces a picture. The libav branch calls it at that
    /// path's equivalent point, above the decode pump. So the aperture is installed before the
    /// source's first frame exists, by construction, exactly as the colour state is — and the
    /// `presents=0` line the tick already prints is the standing evidence for both.
    ///
    /// The residual case is a LIVE source, which has no `clap` to declare: it clears, the clear is
    /// idempotent, and the encoded-size guard in `renderPixelBuffer` refuses to apply a crop to a
    /// buffer that does not match the declared raster anyway. There is no path on which a wrong
    /// crop survives a frame.
    ///
    /// `pendingRefresh` rides along for the same reason it does on the colour state: a paused deck
    /// whose aperture changed must re-render, or the offscreen keeps the previous geometry until
    /// the user hits play.
    func setSourceGeometry(encodedWidth: Int, encodedHeight: Int,
                           aperture: DeclaredCleanAperture,
                           pixelAspect: DeclaredPixelAspect,
                           orientation: PictureOrientation = .identity) {
        let crop = CleanApertureCrop.resolve(encodedWidth: encodedWidth,
                                             encodedHeight: encodedHeight,
                                             aperture: aperture)
        let state = SourceGeometry(encodedWidth: encodedWidth, encodedHeight: encodedHeight,
                                   crop: crop, pixelAspect: pixelAspect, orientation: orientation)
        // A RE-ASSERT OF THE SAME GEOMETRY IS A NO-OP, like the colour state's. The metadata
        // observer is not the only caller and must not re-post what the load path already set.
        guard mainSourceGeometry != state else { return }
        mainSourceGeometry = state
        // SDI placement (D6) desqueezes the OFFSCREEN, which is displayed pixels: the turned pixel's aspect.
        deckLinkLock.lock(); deckLinkPixelAspect = state.displayedPixelAspect.ratio; deckLinkLock.unlock()
        // PERMANENT, one line per source that is turned (or whose matrix is refused, which the engine logs). Says what was
        // applied, so a picture that looks wrong can be told from a file that says something else.
        if !orientation.isIdentity {
            let shown = orientation.displayedSize(width: crop?.width ?? encodedWidth, height: crop?.height ?? encodedHeight)
            print("[ORIENT] \(orientation.logToken) (\(orientation.description)): stored "
                + "\(encodedWidth)x\(encodedHeight) → displayed \(shown.width)x\(shown.height)")
        }

        if let crop {
            // PERMANENT, AND REGISTERED IN `LogPartitioner.manifoldTags`. One line per source
            // that actually crops, and the only place an INEXACT crop becomes visible outside
            // the inspector — see
            // `CleanApertureCrop` for why rounding is the chosen policy and why it has to be said
            // out loud when it happens.
            print("[CLAP] active picture \(crop.displayString) of encoded "
                + "\(encodedWidth)x\(encodedHeight)"
                + (crop.isExact ? " — exact, 1:1"
                                : " — ⚠️ DECLARATION ROUNDED to the 2-px chroma grid; the crop is"
                                  + " bit-exact but sits up to 1 px from where the file declared it"))
        }

        refreshLock.lock()
        pendingGeometry = state
        pendingRefresh = true
        refreshLock.unlock()
        wakeDisplayLink()
    }

    /// Interlaced I3 (docs/INTERLACED_FINDINGS.md §8): whether this deck's file is woven interlaced, so its 4:2:0
    /// chroma is reconstructed per field (`InterlacedChroma.perField`). Published by the engine on the same edges as the
    /// geometry, ahead of the first frame, and false at unload; parked and installed on the render thread like the
    /// geometry, with a re-render so a paused frame is redrawn. Live sources never set it (streams are I6).
    func setSourceInterlaced(_ perField: Bool) {
        guard mainSourceInterlaced != perField else { return }
        mainSourceInterlaced = perField
        refreshLock.lock()
        pendingFieldChroma = perField
        pendingRefresh = true
        refreshLock.unlock()
        wakeDisplayLink()
    }

    /// Interlaced I4 (docs/INTERLACED_FINDINGS.md §3, §14): how THIS WINDOW shows a woven interlaced picture. Call from MAIN,
    /// only through `DeckRegistry.setFieldView` and the deck's source-change reset. Display only: the view is drawn into a
    /// separate texture that the display copy samples; the offscreen ring, and so the scopes, SDI and export, never see it.
    /// Parked and installed on the render thread like the field chroma, with a re-render so a paused frame is redrawn.
    func setFieldView(_ view: FieldView, order: FieldOrder?) {
        guard mainFieldView.view != view || mainFieldView.order != order else { return }
        // In Weave the order draws nothing, so an order change alone (every interlaced load and unload) is parked for the
        // next tick without a log line, a redraw or a wake (§14.4, W1: the first runs logged "→ WEAVE" at each load).
        if view == .weave && mainFieldView.view == .weave {
            mainFieldView.order = order
            refreshLock.lock()
            pendingFieldView = (view, order)
            refreshLock.unlock()
            return
        }
        mainFieldView = (view, order)
        print("[FIELDS] window view → \(view.logLabel)"
            + (view == .weave ? " — both fields woven, as stored"
                              : " (\(view.detail(order))) — DISPLAY ONLY; scopes, SDI and export read the woven frame")
            + (view != .weave && fieldViewPipelineState == nil ? "  ⚠️ no field-view pipeline: the window shows Weave" : ""))
        refreshLock.lock()
        pendingFieldView = (view, order)
        pendingRefresh = true
        refreshLock.unlock()
        wakeDisplayLink()
    }

    /// Fires `logEDRHeadroom` exactly once per process (lazy static = dispatch_once).
    private static let logStartupHeadroomOnce: Void = {
        logEDRHeadroom(context: "startup")
    }()

    /// Log the display's EDR headroom. Values >1.0 are the multiple of SDR white the display can
    /// reach; this is the number a future EDRMetadata / tone-mapping stage has to map into.
    ///
    /// ── ⚠️ READ `potential` BEFORE `current`, AND DO NOT COLLAPSE THEM ──────────────────────
    ///
    /// They answer different questions and only one of them is about the DISPLAY:
    ///
    ///   * `potential` — can this display do EDR AT ALL right now? `1.0` means no, and it is the
    ///     macOS HDR switch for that display that moves it (Settings ▸ Displays ▸ High Dynamic
    ///     Range). Nothing about any layer can be inferred while it reads 1.0.
    ///   * `current` — has anything actually been GRANTED headroom? A layer that never asked, or
    ///     asked and lost, reads 1.0 here on a display whose `potential` is 8.9654.
    ///
    /// ⚠️ **THIS LINE USED TO GET THAT WRONG, AND IT WAS THE EXACT MISREADING `docs/BUGS.md`'s EDR
    /// MEASUREMENT HAZARD EXISTS TO PREVENT.** It appended "NO HEADROOM — EDR is inert on this
    /// display" whenever `current <= 1.0001`, ignoring `potential` — a claim about the DISPLAY made
    /// from a number about the LAYER. Measured 2026-09-22 (§6.7): with the LG in macOS HDR mode it
    /// printed that sentence while `potential = 8.9654`, which is the opposite of the truth. The
    /// hazard section records the same error costing a working instrument once already, in the
    /// other direction — "the metric is inert on this machine" concluded while the display sat in
    /// SDR mode the whole time. Three states, stated separately, is what stops it recurring.
    ///
    /// `screen` is the renderer's own window's screen where the caller has one (colour S4). Only the
    /// startup line, which runs before any window exists, falls back to the app's main window. `window` is that
    /// window's number, printed as `(window n)` after the display (LG session, 2026-10-22); nil prints nothing.
    private static func logEDRHeadroom(context: String, screen own: NSScreen? = nil, window: Int? = nil) {
        let screen = own ?? NSApp?.mainWindow?.screen ?? NSApp?.windows.first?.screen ?? NSScreen.main
        guard let s = screen else { print("[EDR] headroom (\(context)): no screen"); return }
        let cur = s.maximumExtendedDynamicRangeColorComponentValue
        let pot = s.maximumPotentialExtendedDynamicRangeColorComponentValue
        let ref = s.maximumReferenceExtendedDynamicRangeColorComponentValue
        // THE DISPLAY'S ANSWER FIRST, THEN THE LAYER'S. Each branch names which of the two it is
        // talking about, so the line cannot be read as a verdict on the other one.
        let verdict: String
        if pot <= 1.0001 {
            verdict = String(format: "   <<< display offers no EDR headroom (potential %.1f)", pot)
        } else if cur <= 1.0001 {
            verdict = String(format: "   <<< headroom available (potential %.4f) but not granted "
                                   + "to this layer (current %.1f)", pot, cur)
        } else {
            verdict = String(format: "   <<< headroom granted (current %.4f of potential %.4f)", cur, pot)
        }
        print(String(format: "[EDR] headroom (%@) on \"%@\"%@: current=%.4f potential=%.4f reference=%.4f%@",
                     context, s.localizedName, window.map { " (window \($0))" } ?? "", cur, pot, ref, verdict))
    }

    /// Build a CoreVideo nclc attachments dict from MediaInspector's authoritative
    /// codes and run it through CVImageBufferCreateColorSpaceFromAttachments — the
    /// SAME function the reference AVSampleBufferDisplayLayer path uses. This yields
    /// the CoreMedia-family space (correct 709 toe, matches reference) but fed from
    /// stable source tags, not the flaky per-frame buffer. Absent/nil/unknown tags
    /// fall back to the full 709 attachment set; never returns nil.
    ///
    /// ── COLOUR S3: EACH AXIS FROM THE ONE TABLE ─────────────────────────────────────────────
    ///
    /// This was a switch over (primaries, transfer) PAIRS — (12, _), (9, 16), (9, 18), (1, 1), else
    /// 709 — so every pair it did not list lost its primaries: Rec.2020 SDR (9, 1) and (9, 14), DCI-P3
    /// (11), SMPTE-C (6) and EBU (5) were all drawn with 709 primaries (§7.3). Each axis now comes from
    /// `ColorimetryTable` (ColorimetryModel), the same table the CIE scope reads. Measured offline over
    /// 960 triples (`build/colour-s3/s3-probe.txt`): the only spaces that change are primaries 5, 6, 9
    /// and 11 under an SDR transfer; the other 704 are CFEqual and ICC-byte-identical to the switch.
    private static func makeColorSpace(primaries: Int?, transfer: Int?, matrix: Int?) -> CGColorSpace? {
        let layer = ColorimetryTable.layerAttachments(primaries: primaries, transfer: transfer, matrix: matrix)
        if let why = layer.hdrFallback { print("[EDR] ⚠️ " + why) }
        let a = layer.coreVideo
        let dict: [CFString: Any] = [
            kCVImageBufferColorPrimariesKey: a.primaries,
            kCVImageBufferTransferFunctionKey: a.transfer,
            kCVImageBufferYCbCrMatrixKey: a.matrix
        ]
        if let cs = CVImageBufferCreateColorSpaceFromAttachments(dict as CFDictionary)?.takeRetainedValue() {
            return cs
        }
        // Last resort so the layer is never untagged.
        return CGColorSpace(name: CGColorSpace.itur_709)
    }

    /// A HONEST short identifier for a CGColorSpace, for logging only.
    ///
    /// ── WHY `cs.name` ALONE IS NOT ENOUGH ──────────────────────────────────────────────────
    ///
    /// `CGColorSpaceCopyName` returns nil for the space
    /// `CVImageBufferCreateColorSpaceFromAttachments` hands back for a P3 D65 source, so every P3
    /// clip logged `layer colorspace = <unnamed>` — a line that named nothing and, repeated per
    /// source, read as a defect in the derivation rather than a gap in the label.
    ///
    /// ⚠️ THE SPACE IS NOT `kCGColorSpaceDisplayP3`, AND THIS MUST NOT SAY THAT IT IS. Measured:
    /// it CFEquals none of the tested constants — not DisplayP3, not ITUR_709, not CoreMedia709,
    /// not sRGB (the `[CSPROBE] identity (CFEqual)` line below prints `matches NONE`). Substituting
    /// the constant's name because the primaries look right would be asserting an identity the
    /// runtime denies, and the whole reason this log line exists is to say what the layer actually
    /// got. What the space DOES carry is an ICC `desc` reading "Apple P3", so that is what is
    /// reported — quoted and labelled as the ICC description, so it reads as a profile's own words
    /// and never as a CoreGraphics constant.
    ///
    /// Deliberately NOT inside the `#if DEBUG` diagnostic block: the `[EDR]` lines ship, and a
    /// shipped log that says `<unnamed>` is the thing being fixed. It parses only the `desc` tag —
    /// enough for a name, and no attempt to characterise the space (that is `dumpColorSpaceDiagnostic`,
    /// which is DEBUG-only and stays that way).
    private static func colorSpaceIdentity(_ cs: CGColorSpace) -> String {
        if let name = cs.name { return String(name) }
        guard let icc = cs.copyICCData() as Data? else { return "<unnamed, no ICC profile>" }
        let b = [UInt8](icc)
        func u32(_ o: Int) -> Int {
            guard o + 4 <= b.count else { return 0 }
            return Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
        }
        func sig(_ o: Int) -> String {
            guard o + 4 <= b.count else { return "" }
            return String(bytes: b[o..<(o + 4)], encoding: .isoLatin1) ?? ""
        }
        // Tag table: count at +128, then 12-byte (signature, offset, size) records.
        var desc: (offset: Int, size: Int)?
        let count = u32(128)
        for i in 0..<min(count, 64) where sig(132 + 12 * i) == "desc" {
            desc = (u32(132 + 12 * i + 4), u32(132 + 12 * i + 8))
            break
        }
        guard let (o, size) = desc else { return "<unnamed, no ICC desc>" }
        // Two encodings. ICC v4 'mluc' holds UTF-16BE strings in a record table; v2 'desc' is an
        // ASCII run after a count. Decoding an 'mluc' as Latin-1 yields space-separated mojibake.
        var text = ""
        switch sig(o) {
        case "mluc" where u32(o + 8) > 0:
            let len = u32(o + 20), off = u32(o + 24)
            if off > 0, o + off + len <= b.count {
                text = String(bytes: b[(o + off)..<(o + off + len)], encoding: .utf16BigEndian) ?? ""
            }
        case "desc":
            let n = u32(o + 8)
            let end = min(o + 12 + max(n - 1, 0), o + size, b.count)
            if o + 12 <= end { text = String(bytes: b[(o + 12)..<end], encoding: .isoLatin1) ?? "" }
        default:
            break
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !text.isEmpty else { return "<unnamed, ICC desc empty>" }
        return "<unnamed> ICC desc “\(text.prefix(60))”"
    }

    // ══════════════════════════════════════════════════════════════════════════════════════════
    // ⚠️⚠️  TEMPORARY DIAGNOSTIC — DELETE WHOLESALE.  ⚠️⚠️
    //
    // Answers one question: what transfer function does the CGColorSpace from makeColorSpace
    // actually carry? Reads the ICC bytes rather than trusting the name. Nothing in the app depends
    // on this; it only prints.
    //
    // TO REMOVE: delete this entire `#if DEBUG … #endif` block, and the 3-line `#if DEBUG` call to
    // `dumpColorSpaceDiagnostic` in `setSourceColorSpace`. Those two edits are the whole footprint —
    // no other file, no project.yml entry, no state.
    // ══════════════════════════════════════════════════════════════════════════════════════════
    #if DEBUG
    /// What one probe run learned, so SOURCE and DESTINATION can be compared. ⚠️ SPIKE.
    private struct ColorSpaceProbe {
        var icc: Data?
        /// The rTRC encoding, for reporting: `curv/count=1/gamma=1.960938`, `para/ft=0/[…]`.
        /// ⚠️ REPORTING ONLY. The verdict compares `evalR`, never this — see `dumpDestinationColorSpace`.
        var rTRC: String = "UNREAD"
        /// The rTRC decoded to a FUNCTION. This is what the verdict compares.
        var evalR: ((Double) -> Double)?
    }

    /// Most recent SOURCE probe, so a DISPLAY CHANGE re-verdicts without reopening a file.
    /// Main-thread only. ⚠️ SPIKE.
    private static var lastSourceProbe: ColorSpaceProbe?
    /// Destination ICC hash at the last dump — the SUPPRESSION key, not an annotation. ⚠️ SPIKE.
    private static var lastDestinationHash: String?

    private static func dumpColorSpaceDiagnostic(_ cs: CGColorSpace,
                                                 primaries: Int?, transfer: Int?, matrix: Int?,
                                                 layer: CAMetalLayer? = nil) {
        func p(_ s: String) { print("[CSPROBE][SOURCE] " + s) }
        p("──────────────────────────────────────────────────────────────────")
        p("CICP in: primaries=\(primaries.map(String.init) ?? "nil") "
          + "transfer=\(transfer.map(String.init) ?? "nil") matrix=\(matrix.map(String.init) ?? "nil")")
        let probe = probeAndDump(cs, label: "SOURCE")
        lastSourceProbe = probe
        _ = observeDisplayChangesOnce
        dumpDestinationColorSpace(context: "source load", against: probe, layer: layer)
    }

    /// The reusable half: read a `CGColorSpace`'s ICC bytes and print them. The destination probe
    /// is THE SAME PARSING against a different profile, so this is called twice, not written twice.
    @discardableResult
    private static func probeAndDump(_ cs: CGColorSpace, label: String) -> ColorSpaceProbe {
        func p(_ s: String) { print("[CSPROBE][\(label)] " + s) }
        var out = ColorSpaceProbe()
        p("CGColorSpaceCopyName    : \(cs.name.map { String($0) } ?? "<nil / UNNAMED>")")
        p("isWideGamutRGB=\(cs.isWideGamutRGB)  usesITUR_2100TF=\(CGColorSpaceUsesITUR_2100TF(cs))")

        // IDENTITY comparison — CFEqual against the actual constants, never inferred from the name.
        let candidates: [(String, CFString)] = [
            ("ITUR_709", CGColorSpace.itur_709),
            ("CoreMedia709", "kCGColorSpaceCoreMedia709" as CFString),
            ("DisplayP3", CGColorSpace.displayP3),
            ("ITUR_2020", CGColorSpace.itur_2020),
            ("ITUR_2100_PQ", CGColorSpace.itur_2100_PQ),
            ("ITUR_2100_HLG", CGColorSpace.itur_2100_HLG),
            ("SRGB", CGColorSpace.sRGB),
        ]
        let hits = candidates.compactMap { label, c -> String? in
            guard let ref = CGColorSpace(name: c) else { return nil }
            return CFEqual(cs, ref) ? label : nil
        }
        p("identity (CFEqual)      : \(hits.isEmpty ? "matches NONE of the tested constants" : hits.joined(separator: ", "))")

        guard let icc = cs.copyICCData() as Data? else {
            p("CGColorSpaceCopyICCData : nil — no ICC representation")
            out.rTRC = "NO-ICC"
            return out
        }
        out.icc = icc
        let b = [UInt8](icc)
        func u16(_ o: Int) -> Int { o + 2 <= b.count ? Int(b[o]) << 8 | Int(b[o + 1]) : 0 }
        func u32(_ o: Int) -> UInt32 {
            guard o + 4 <= b.count else { return 0 }
            return UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
        }
        func s15(_ o: Int) -> Double { Double(Int32(bitPattern: u32(o))) / 65536.0 }
        func sig(_ o: Int) -> String {
            guard o + 4 <= b.count else { return "????" }
            return String(bytes: b[o..<(o + 4)], encoding: .isoLatin1) ?? "????"
        }

        p("ICC: \(b.count) bytes  version \(b.count > 9 ? "\(b[8]).\(b[9] >> 4)" : "?")  "
          + "class=\(sig(12)) space=\(sig(16)) pcs=\(sig(20))")

        var tags: [String: (Int, Int)] = [:]
        let n = Int(u32(128))
        for i in 0..<min(n, 64) {
            let o = 132 + 12 * i
            tags[sig(o)] = (Int(u32(o + 4)), Int(u32(o + 8)))
        }
        p("tags (\(n)): \(tags.keys.sorted().joined(separator: ", "))")

        // ⚠️ SPIKE — the rTRC ENCODING as a string, for the report. Derived from the same bytes
        // the loop below prints. NOT used for the verdict; see `dumpDestinationColorSpace`.
        out.rTRC = {
            guard let (o, _) = tags["rTRC"] else { return "ABSENT" }
            switch sig(o) {
            case "curv":
                let c = Int(u32(o + 8))
                if c == 0 { return "curv/count=0/identity" }
                if c == 1 { return String(format: "curv/count=1/gamma=%.6f", Double(u16(o + 12)) / 256.0) }
                return "curv/count=\(c)/table"
            case "para":
                let ft = u16(o + 8)
                let np = [0: 1, 1: 3, 2: 4, 3: 5, 4: 7][ft] ?? 0
                return "para/ft=\(ft)/[" + (0..<np).map { String(format: "%.6f", s15(o + 12 + 4 * $0)) }
                    .joined(separator: ",") + "]"
            default:
                return "type=\(sig(o))"
            }
        }()

        if let (o, sz) = tags["desc"] {
            // Two encodings to handle: v2 'desc' is ASCII at +12 after a count; v4 'mluc' is a
            // record table whose strings are UTF-16BE. Decoding the latter as Latin-1 yields
            // space-separated mojibake, which is how this was first written.
            let type = sig(o)
            var txt = ""
            if type == "mluc", Int(u32(o + 8)) > 0 {
                let len = Int(u32(o + 20)), off = Int(u32(o + 24))
                if off > 0, o + off + len <= b.count {
                    txt = String(bytes: b[(o + off)..<(o + off + len)], encoding: .utf16BigEndian) ?? ""
                }
            } else if type == "desc" {
                let count = Int(u32(o + 8))
                let end = min(o + 12 + max(count - 1, 0), o + sz, b.count)
                if o + 12 <= end { txt = String(bytes: b[(o + 12)..<end], encoding: .isoLatin1) ?? "" }
            }
            p("desc ('\(type)')           : \(txt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))")
        }
        // Primaries / white point.
        for t in ["rXYZ", "gXYZ", "bXYZ", "wtpt"] {
            guard let (o, _) = tags[t] else { continue }
            let x = s15(o + 8), y = s15(o + 12), z = s15(o + 16)
            let sum = x + y + z
            let xy = sum != 0 ? String(format: "  xy=(%.4f, %.4f)", x / sum, y / sum) : ""
            p(String(format: "%@                    : X=%.6f Y=%.6f Z=%.6f%@", t, x, y, z, xy))
        }
        // CICP tag, if this is one of the modern v4 profiles.
        if let (o, _) = tags["cicp"] {
            p("cicp                    : primaries=\(b[o + 8]) TRANSFER=\(b[o + 9]) "
              + "matrix=\(b[o + 10]) fullRange=\(b[o + 11])   ← declared, not approximated")
        }
        if tags["A2B0"] != nil {
            p("A2B0                    : present — transfer carried as a LUT, not a TRC curve")
        }

        // ── THE QUESTION: what are the TRC tags? ──────────────────────────────────────────────
        var evalR: ((Double) -> Double)?
        for t in ["rTRC", "gTRC", "bTRC"] {
            guard let (o, _) = tags[t] else { p("\(t)                    : ABSENT"); continue }
            let type = sig(o)
            var ev: ((Double) -> Double)?
            switch type {
            case "curv":
                let count = Int(u32(o + 8))
                if count == 0 {
                    p("\(t)                    : curveType count=0 → IDENTITY (linear)")
                    ev = { $0 }
                } else if count == 1 {
                    // u8Fixed8Number — ICC's single-gamma encoding. A PURE POWER LAW.
                    let g = Double(u16(o + 12)) / 256.0
                    p(String(format: "%@                    : curveType count=1 → PURE POWER LAW, gamma=%.6f", t, g))
                    ev = { pow($0, g) }
                } else {
                    let v = (0..<count).map { Double(u16(o + 12 + 2 * $0)) / 65535.0 }
                    let idx = [0, 1, 2, 4, count / 8, count / 4, count / 2, count - 1].filter { $0 < count }
                    p("\(t)                    : curveType count=\(count) (table) samples "
                      + Set(idx).sorted().map { String(format: "%d:%.6f", $0, v[$0]) }.joined(separator: " "))
                    ev = { x in
                        let pos = x * Double(count - 1)
                        let i = min(Int(pos), count - 2), f = pos - Double(i)
                        return v[i] * (1 - f) + v[i + 1] * f
                    }
                }
            case "para":
                let ft = u16(o + 8)
                let np = [0: 1, 1: 3, 2: 4, 3: 5, 4: 7][ft] ?? 0
                let q = (0..<np).map { s15(o + 12 + 4 * $0) }
                let shape = ft == 0 ? "Y=X^g  PURE POWER LAW"
                          : (ft == 3 || ft == 4) ? "PIECEWISE (the BT.709/sRGB shape)"
                          : "Y=(aX+b)^g form"
                p("\(t)                    : parametricCurveType functionType=\(ft) — \(shape)")
                p("                          params: " + q.map { String(format: "%.6f", $0) }.joined(separator: " "))
                if ft == 0, let g = q.first { ev = { pow($0, g) } }
                if ft == 3, q.count == 5 {
                    ev = { x in x >= q[4] ? pow(q[1] * x + q[2], q[0]) : q[3] * x }
                }
            default:
                p("\(t)                    : type '\(type)' — not a TRC curve type")
            }
            if t == "rTRC" { evalR = ev }
        }

        // Numerical verdict — compare the actual curve against the candidates.
        // ⚠️ SPIKE — publish the decoded curve BEFORE the guard, so a probe whose curve exists
        // still hands it back when the candidate comparison below is skipped.
        out.evalR = evalR

        guard let f = evalR else {
            p("──────────────────────────────────────────────────────────────────")
            return out
        }
        func bt709(_ x: Double) -> Double { x < 0.081 ? x / 4.5 : pow((x + 0.099) / 1.099, 1 / 0.45) }
        let xs = (0...256).map { Double($0) / 256.0 }
        let tests: [(String, (Double) -> Double)] = [
            ("x^1.961", { pow($0, 1.961) }),
            ("x^2.2", { pow($0, 2.2) }),
            ("x^2.4 (BT.1886)", { pow($0, 2.4) }),
            ("piecewise BT.709", bt709),
            ("sRGB", { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }),
        ]
        p("rTRC vs candidates (max abs deviation over [0,1]):")
        for (label, fn) in tests.sorted(by: { a, b in
            xs.map { abs(f($0) - a.1($0)) }.max()! < xs.map { abs(f($0) - b.1($0)) }.max()!
        }) {
            let err = xs.map { abs(f($0) - fn($0)) }.max()!
            // Padded in Swift, not by the format string: "%-18@" does NOT pad a bridged String.
            let name = label.padding(toLength: 18, withPad: " ", startingAt: 0)
            p(String(format: "   %@ max err = %.3e%@", name, err, err < 1e-4 ? "   ← MATCH" : ""))
        }
        p("shadow detail (where a piecewise toe would show):")
        for x in [0.01, 0.02, 0.04, 0.081, 0.2] {
            p(String(format: "   f(%.3f) = %.6f   piecewise709 = %.6f   ratio = %.2fx",
                     x, f(x), bt709(x), bt709(x) / max(f(x), 1e-9)))
        }
        p("──────────────────────────────────────────────────────────────────")
        return out
    }

    // ══════════════════════════════════════════════════════════════════════════════════════════
    // ⚠️ PHASE 1 SPIKE — THE DESTINATION HALF. TEMPORARY, DELETE WITH THE REST OF THIS BLOCK.
    //
    // Phase 0 established that ⌃⌥⇧B showed nothing on the LG because the display's assigned
    // profile IS γ1.9609 — ColorSync's transform was identity. This half is the instrument that
    // says so per machine, so a null A/B is never again mistaken for evidence about γ1.9609.
    // ══════════════════════════════════════════════════════════════════════════════════════════

    private static func sha256Hex(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// The screen the picture is on. ⚠️ **THE ONE RESOLVER** — every name printed anywhere in this
    /// block comes from here, which is the fix for the original probe's `window moved to "?"`
    /// header: the notification path resolved a name from the notification's own window while the
    /// body resolved one from here, and the two disagreed. There is now one path and one name.
    ///
    /// Prefers the layer's own view — the renderer is PER-WINDOW, so `NSApp.mainWindow` is the
    /// wrong answer in a two-window session and, on a two-display desk, the wrong DISPLAY.
    private static func hostScreen(for layer: CAMetalLayer?) -> NSScreen? {
        if let view = layer?.delegate as? NSView, let s = view.window?.screen { return s }
        return NSApp?.mainWindow?.screen ?? NSApp?.windows.first?.screen ?? NSScreen.main
    }

    /// The layer last probed, so a display-change dump re-probes THE SAME WINDOW rather than
    /// whichever happens to be key. Weak: the renderer owns the layer. ⚠️ SPIKE.
    private static weak var lastProbedLayer: CAMetalLayer?

    /// The display's profile, and which API produced it.
    private static func destinationColorSpace(for screen: NSScreen) -> (CGColorSpace, String)? {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let did = CGDirectDisplayID(num.uint32Value)
            return (CGDisplayCopyColorSpace(did), "CGDisplayCopyColorSpace(displayID=\(did))")
        }
        if let ns = screen.colorSpace?.cgColorSpace {
            return (ns, "NSScreen.colorSpace (no NSScreenNumber)")
        }
        return nil
    }

    /// Dump the DESTINATION profile through the same parser as the source, and state whether the
    /// A/B has anything to show on this display. ⚠️ SPIKE.
    private static func dumpDestinationColorSpace(context: String,
                                                  against source: ColorSpaceProbe?,
                                                  layer: CAMetalLayer? = nil) {
        func p(_ s: String) { print("[CSPROBE][DEST] " + s) }
        let isSourceLoad = (context == "source load")
        if isSourceLoad { lastProbedLayer = layer }
        let probeLayer = layer ?? lastProbedLayer

        // ⚠️ RESOLVED QUIETLY FIRST — NOTHING PRINTS UNTIL WE KNOW THE DUMP IS WORTH PRINTING.
        // The original probe printed the whole block and then ANNOTATED it with "(destination
        // profile unchanged)", which is not suppression: a display-change storm produced about a
        // dozen full dumps and buried the one that had changed. The early return below is the fix.
        guard let screen = hostScreen(for: probeLayer) else {
            p("no NSScreen — cannot probe the destination (\(context))"); return
        }
        guard let (dstCS, via) = destinationColorSpace(for: screen) else {
            p("no destination colorspace from either API — \"\(screen.localizedName)\""); return
        }
        let hash = (dstCS.copyICCData() as Data?).map { sha256Hex($0) }
        if !isSourceLoad, let h = hash, h == lastDestinationHash {
            p("unchanged — \"\(screen.localizedName)\" sha256=\(h.prefix(16))… (\(context)) — dump suppressed")
            return
        }
        lastDestinationHash = hash

        p("──────────────────────────────────────────────────────────────────")
        p("NSScreen                : \"\(screen.localizedName)\"   (\(context))")
        p("obtained via            : \(via)")
        if let ns = screen.colorSpace?.cgColorSpace, !CFEqual(ns, dstCS) {
            p("⚠️ NSScreen.colorSpace DISAGREES with CGDisplayCopyColorSpace — NSScreen says "
              + "\(ns.name.map { String($0) } ?? "<unnamed>")")
        }
        let dst = probeAndDump(dstCS, label: "DEST")

        // ── THE LINE THIS WHOLE ADDITION EXISTS FOR ──────────────────────────────────────────
        p("══════════════════════════════════════════════════════════════════")
        guard let src = source else {
            p("VERDICT: no source profile probed yet — open a file. (\(context))")
            p("══════════════════════════════════════════════════════════════════")
            return
        }
        switch (src.icc, dst.icc) {
        case let (sIcc?, dIcc?):
            let sh = sha256Hex(sIcc), dh = sha256Hex(dIcc)
            p("source ICC  : \(sIcc.count) bytes  sha256=\(sh.prefix(16))…   rTRC \(src.rTRC)")
            p("dest   ICC  : \(dIcc.count) bytes  sha256=\(dh.prefix(16))…   rTRC \(dst.rTRC)")
            if sh == dh {
                p("VERDICT: profiles are BYTE-IDENTICAL — ColorSync's transform is IDENTITY.")
                p("  → Declaring the colorspace and declaring nil are the same operation here.")
                return
            }
            // ⚠️ COMPARED NUMERICALLY, NOT AS STRINGS, AND THAT IS NOT PEDANTRY.
            //
            // MEASURED: source `curv/count=1/gamma=1.960938` vs the LG's `para/ft=0/[1.960999]`.
            // Those strings DIFFER — two ICC encodings — and the curves agree to 1.1e-05, which is
            // 0.012 of a 10-bit code. A string comparison calls that a real difference and sends
            // someone hunting a shadow shift that cannot exist. The first draft did exactly that.
            guard let sf = src.evalR, let df = dst.evalR else {
                p("VERDICT: no evaluator for the \(src.evalR == nil ? "SOURCE" : "DEST") curve — "
                  + "cannot answer numerically. The encodings above are all there is.")
                p("══════════════════════════════════════════════════════════════════")
                return
            }
            var worst = 0.0, worstAt = 0.0
            for i in 0...1024 {
                let x = Double(i) / 1024.0
                let d = abs(sf(x) - df(x))
                if d > worst { worst = d; worstAt = x }
            }
            let codes10 = worst * 1023.0
            p(String(format: "max |source − dest| = %.3e at x=%.3f   → %.4f codes at 10-bit",
                     worst, worstAt, codes10))
            if codes10 < 0.5 {
                p("VERDICT: bytes differ, TONE CURVES DO NOT (within half a 10-bit code).")
                p("  → ColorSync's tone transform is effectively IDENTITY. A null A/B result here")
                p("    is NOT evidence about γ1.9609 — it says this display IS γ1.9609.")
            } else {
                p("VERDICT: the TONE CURVES GENUINELY DIFFER.")
                p(String(format: "  → ColorSync has a real tone transform (%.1f codes at 10-bit).", codes10))
            }
        case (nil, _): p("VERDICT: SOURCE has no ICC representation — cannot compare.")
        case (_, nil): p("VERDICT: DESTINATION has no ICC representation — cannot compare.")
        }
        p("══════════════════════════════════════════════════════════════════")
    }

    /// Re-probe on a display change. Armed lazily from the first source dump. ⚠️ SPIKE.
    ///
    /// ⚠️ NEITHER HANDLER RESOLVES A NAME. Both hand the work to `dumpDestinationColorSpace`,
    /// which resolves through `hostScreen` — the single resolver. That is the fix for the original
    /// probe's disagreeing header.
    private static let observeDisplayChangesOnce: Void = {
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                       object: nil, queue: .main) { _ in
            dumpDestinationColorSpace(context: "display change — screen parameters",
                                      against: lastSourceProbe)
        }
        nc.addObserver(forName: NSWindow.didChangeScreenNotification,
                       object: nil, queue: .main) { _ in
            dumpDestinationColorSpace(context: "display change — window changed screen",
                                      against: lastSourceProbe)
        }
    }()

    #endif

    // MARK: - Frame intake (called from the engine's tap, background queue)

    /// Enqueue a decoded frame for presentation-timed display.
    ///
    /// `color` (live sources): the color change this frame was decoded under, the same object on every frame until the next change. The
    /// frame is not drawn until that change is ready, and the two reach the window and the SDI output together (`FrameColorGate`).
    /// nil: the color the renderer already has.
    func enqueue(_ sampleBuffer: CMSampleBuffer, color: StreamColorEdge? = nil) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard pts.isFinite else { return }

        let frame = QueuedFrame(pts: pts, pixelBuffer: pixelBuffer, color: color)
        queueLock.lock()
        if let color, colorGate.isStale(color.id) { queueLock.unlock(); return }
        // Ordered insert — keeps frameQueue sorted ascending by pts WITHOUT an O(n log n) sort under
        // the lock. Frames arrive at or near the tail (NDI stamps monotonic PTS; WHEP/VideoToolbox
        // emits in presentation order; the synth harness only reorders locally across B-frames), so
        // scanning backward from the end lands the insertion point in O(1) amortized for in-order
        // arrivals (O(n) worst case). The drop-oldest trim and the depth read (last?.pts, .count)
        // below both depend on this ascending order, so the invariant they rely on is preserved.
        var i = frameQueue.count
        while i > 0, frameQueue[i - 1].pts > frame.pts { i -= 1 }
        // Track the inter-frame PTS interval for the depth half-frame correction. Use the SORTED-order
        // predecessor (frameQueue[i-1]), NOT the last-arrived frame, so a B-frame reorder can't produce a
        // negative delta. Clamp out dup-PTS (≤0) and dropped-frame/absurd (>0.5s) gaps here; the MEDIAN
        // below rejects the 2Δ dropped-frame outliers that survive the clamp. Recompute the median NOW
        // (emit thread) so the render-thread depth read is just a cachedFrameInterval load.
        if i > 0 {
            let d = frame.pts - frameQueue[i - 1].pts
            if d > 0, d <= 0.5 {
                ptsDeltaHistory.append(d)
                if ptsDeltaHistory.count > ptsDeltaHistoryMax {
                    ptsDeltaHistory.removeFirst(ptsDeltaHistory.count - ptsDeltaHistoryMax)
                }
                if ptsDeltaHistory.count >= 2 {
                    let sorted = ptsDeltaHistory.sorted()
                    let mid = sorted.count / 2
                    cachedFrameInterval = sorted.count.isMultiple(of: 2)
                        ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
                }
            }
        }
        frameQueue.insert(frame, at: i)
        // Bound the queue. The removeFirst trim is retained as the MECHANICAL BACKSTOP — the array
        // must not grow without limit — but it is no longer the policy. Dropping the oldest frame
        // removes no latency at all (depth is `newest − now`, which eviction does not move) while
        // discarding exactly the frames about to become eligible; left as the only response, that
        // slides the whole window into the future until nothing satisfies `pts <= now` and the
        // renderer freezes. So: report the overflow to the live source, which re-anchors the CLOCK.
        // Captured under the lock, fired after it (see below) — never call out under queueLock.
        var overflow: (newestPTS: Double, count: Int)?
        // ── A PAUSED FILE KEEPS ITS OLDEST FRAMES ────────────────────────────────────────────────
        //
        // While a file is paused the oldest queued frame is the one the pinned clock is waiting for: a
        // step or seek flushes the queue and the new reader delivers the target first. Dropping oldest
        // dropped exactly that frame. Measured 2026-10-16 (docs/BUGS.md, "a paused step or seek can come
        // to rest one or two frames past its target"): on small, fast-decoding frames the pacing renderer
        // accepts 13–15 frames in ~3 ms after a step, before any tick has consumed the target; the 13th
        // evicted it, and the relaxed render below drew the next survivor, 1–3 frames late, for good.
        //
        // So a paused file drops its NEWEST frames instead (`FrameQueuePolicy.trimEnd`, with its tests): future
        // frames, which matter only if play resumes, against the frame on screen now. Live sources are never paused
        // (`isPausedProvider = { false }` on every live route), so their drop-oldest backstop and its
        // overflow report to the clock are untouched. The paused read is the synchronizer's rate:
        // lock-free and cheap under `queueLock`.
        if frameQueue.count > maxQueued,
           FrameQueuePolicy.trimEnd(paused: isPausedProvider?() == true) == .newest {
            frameQueue.removeLast(frameQueue.count - maxQueued)
        } else if frameQueue.count > maxQueued {
            // A file has no clock to re-anchor: count the eviction so it is logged (below). With the pump's
            // backpressure (`queueHasRoom`) this should never happen to a file; a non-zero count is the evidence.
            if onQueueOverflow == nil { fileEvictionsPending += frameQueue.count - maxQueued }
            frameQueue.removeFirst(frameQueue.count - maxQueued)
            if let newest = frameQueue.last?.pts { overflow = (newest, frameQueue.count) }
        }
        let colorToPrepare = colorEdgeToPrepareLocked()
        var evictionLog: String?
        if fileEvictionsPending > 0 {
            let t = CACurrentMediaTime()
            if t - fileEvictionsLastLog >= 1 {
                evictionLog = "[FRAMEQ] queue full (\(maxQueued) frames): evicted \(fileEvictionsPending) oldest frame(s) unseen"
                    + " since the last report — no live clock to re-anchor. A playing file should not get here (the"
                    + " decode pump waits on a full queue)."
                fileEvictionsPending = 0
                fileEvictionsLastLog = t
            }
        }
        queueLock.unlock()
        #if DEBUG
        if CardPullPhaseLog.enabled {   // card-pull measurement: when this decoded frame entered the frame queue
            var r = CardPullPhaseLog.Record(kind: .enqueue)
            r.owner = ObjectIdentifier(self).hashValue; r.host = CACurrentMediaTime(); r.a = pts
            CardPullPhaseLog.shared.append(r)
        }
        #endif
        if let evictionLog { print(evictionLog) }
        if let colorToPrepare { prepareColorEdge(colorToPrepare) }

        // Outside the lock: the sink takes LiveClock's lock, and holding two is how deadlocks are
        // built. Same discipline as onDepthSample below.
        if let overflow { onQueueOverflow?(overflow.newestPTS, overflow.count) }
        wakeDisplayLink()
    }

    /// Clear all queued frames (call on seek).
    func flush() {
        queueLock.lock()
        frameQueue.removeAll()
        // Source-switch boundary (seek, stop, WHEP reconnect — possibly at a different fps): drop the
        // inter-frame Δ history so the depth correction no-ops (+0) until reseeded, rather than applying
        // a stale Δ across the discontinuity / re-anchor transient.
        ptsDeltaHistory.removeAll()
        cachedFrameInterval = 0
        queueLock.unlock()
        // A seek just cleared the queue. Arm the one-shot: if we're paused and the next
        // delivered frame overshoots the pinned clock (pts > now), displayTick renders it
        // anyway so the paused offscreen isn't left on the previous frame.
        // `presentsSinceFlush` is reset with it: a flush IS the source boundary, which is what
        // makes "was the colour state installed before this source's first frame?" answerable at
        // all — see where it is reported, in the tick.
        onQueueRoom?()   // a pump parked on the full queue may run again (the retired session's bows out)
        refreshLock.lock()
        pendingSeekRender = true
        presentsSinceFlush = 0
        #if DEBUG
        frameColorFlushes &+= 1
        settleArmed = true
        #endif
        refreshLock.unlock()
        wakeDisplayLink()
    }

    /// Wipe the screen to BLACK on the next display tick. Called when a source is torn down (NDI
    /// disconnect) with nothing replacing it: the CAMetalLayer otherwise keeps its last presented
    /// drawable, so the final streamed frame stays frozen behind the empty state. Drops the queued
    /// frames so nothing stale is selected, and arms a one-shot black present that runs on the
    /// RENDER thread (main never touches nextDrawable). If a source is still actively producing
    /// frames — e.g. a file kept playing — its next frame simply repaints over the black.
    func clearToBlack() {
        flush()   // drop queued frames; nothing stale left to select
        refreshLock.lock()
        pendingClear = true
        pendingRefresh = false     // don't let a pending refresh repaint the old frame after the wipe
        pendingSeekRender = false  // flush() just armed this; the queue is empty, so it's moot
        pendingImmediate = nil     // same rule: a frame handed in before the wipe must not land after it
        refreshLock.unlock()
        // Invalidate the readable offscreen too: the GPU scopes sample it, so leaving the last
        // streamed frame there would let a scope (re)sample and republish it after the source is
        // gone. -1 makes computeXxxGPU find no frame → no sample → the panels stay blank until a
        // new source renders. (The scope models also blank their published image; see clear().)
        offscreenIndexLock.lock()
        offscreenReadableIndex = -1
        offscreenIndexLock.unlock()
    }

    // MARK: - Display link lifecycle

    func start() {
        linkQueue.sync {
            guard displayLink == nil else { return }
            guard let link = makeDisplayLink() else { print("MetalVideoRenderer: CVDisplayLink create failed"); return }
            // A link just started has not ticked yet: stamp it, so the first wakes do not read it as silent.
            idleLock.lock(); idleStopped = false; lastTickAt = CACurrentMediaTime(); idleLock.unlock()
            // A pacer already ticking (output armed before the window bound) stays the one tick source.
            if outputPacer == nil { Self.setRunning(link, true) }
            displayLink = link
        }
    }

    /// `linkQueue`. A display link on the active displays, pointed at the window's display when it is known, calling this
    /// renderer's tick. `start()` and the recovery in `ensureRunningOnQueue` both make theirs here, so a recreated link
    /// lands on the window's display, not the main one.
    private func makeDisplayLink() -> CVDisplayLink? {
        var link: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&link)
        guard let link else { return nil }
        if let target = linkTargetDisplay {
            let rc = CVDisplayLinkSetCurrentCGDisplay(link, target)
            if rc != kCVReturnSuccess { print("[LINK] ⚠️ new link: display \(target) refused (\(rc)) — on display \(CVDisplayLinkGetCurrentCGDisplay(link))") }
        }
        let callback: CVDisplayLinkOutputCallback = { _, _, outputTime, _, _, userInfo in
            let renderer = Unmanaged<MetalVideoRenderer>.fromOpaque(userInfo!).takeUnretainedValue()
            // When this tick's present will reach the glass, for the frame selection (`WindowPresentTiming.selectionTime`).
            let glass = Double(outputTime.pointee.hostTime) / CVGetHostClockFrequency()
            renderer.displayTick(glassHost: glass > 0 ? glass : nil)
            return kCVReturnSuccess
        }
        CVDisplayLinkSetOutputCallback(link, callback, Unmanaged.passUnretained(self).toOpaque())
        return link
    }

    func stop() {
        linkQueue.sync {
            if let pacer = outputPacer {
                print("[PACER] stopped (window closed) — " + pacer.cancel())
                outputPacer = nil
                setPacerPresents(active: false)
            }
            if let link = displayLink {
                Self.setRunning(link, false)
                displayLink = nil
            }
            idleLock.lock(); idleStopped = false; idleLock.unlock()
        }
        flush()
    }

    // MARK: - Which display the link follows (docs/DISPLAY_LINK_PER_WINDOW_PLAN.md §3)

    /// MAIN. Point the link at the display this window is on now. No screen (not yet on screen, a Space or full-screen
    /// transition): keep the current target. Every trigger comes here: bind, a screen change, a display reconfiguration.
    func retargetDisplayLink(reason: String) {
        guard let screen = hostingScreen,
              let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        else { return }
        let name = screen.localizedName, window = hostWindowNumber.map(String.init) ?? "?"
        linkQueue.async { [weak self] in self?.retargetOnQueue(id, name: name, window: window, reason: reason) }
    }

    /// `linkQueue`. Running or idle-stopped, the link can be moved in place (measured, plan §2.5); a refusal keeps the old one.
    private func retargetOnQueue(_ id: CGDirectDisplayID, name: String, window: String, reason: String) {
        // Same display: nothing to do, unless the displays were reconfigured (its mode, so its rate, may have changed).
        guard id != linkTargetDisplay || reason == "display reconfiguration" else { return }
        let previous = linkTargetDisplay
        linkTargetDisplay = id
        var rc = kCVReturnSuccess
        var hz = Double.nan
        if let link = displayLink {
            rc = CVDisplayLinkSetCurrentCGDisplay(link, id)
            if rc != kCVReturnSuccess { linkTargetDisplay = previous }
            let t = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link)
            if t.timeValue > 0 { hz = Double(t.timeScale) / Double(t.timeValue) }
        }
        if hz.isNaN {   // no link yet: ask a scratch link for the display's rate, for the log and the present cap
            var probe: CVDisplayLink?
            if CVDisplayLinkCreateWithCGDisplay(id, &probe) == kCVReturnSuccess, let probe {
                let t = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(probe)
                if t.timeValue > 0 { hz = Double(t.timeScale) / Double(t.timeValue) }
            }
        }
        if rc == kCVReturnSuccess, hz.isFinite, hz > 0 { setWindowDisplayPeriod(1 / hz) }
        print(String(format: "[LINK] window %@ → display %u \"%@\" (%.3f Hz) · %@ · rc %d%@", window, id, name, hz, reason, rc,
                     displayLink == nil ? " · no link yet: the next one starts there"
                     : outputPacer != nil ? " · DeckLink output: the pacer ticks, the link waits here" : ""))
    }

    // MARK: - The output pacer (docs/DISPLAY_LINK_PER_WINDOW_PLAN.md §4.4)

    /// The source's frame duration in seconds (0 = unknown), for the pacer's rate. `deckLinkLock`.
    private var deckLinkSourceFrame: Double = 0

    /// MAIN, with each source format (DeckLinkService): the source's rate, nil or 0 when unknown. A running pacer is re-rated.
    func setDeckLinkSourceFrameRate(_ fps: Double?) {
        deckLinkLock.lock()
        deckLinkSourceFrame = (fps ?? 0) > 0 ? 1 / fps! : 0
        let active = deckLinkActive
        deckLinkLock.unlock()
        if active { schedulePacer(reason: "source rate changed") }
    }

    /// Any thread, outside `deckLinkLock`: start the pacer, or re-rate a running one, from the card's and the source's frames.
    private func schedulePacer(reason: String) {
        deckLinkLock.lock()
        let card = deckLinkCardFrame, source = deckLinkSourceFrame
        let size = deckLinkOutputSize
        deckLinkLock.unlock()
        guard let timing = OutputPacerTiming.period(cardFrame: card, sourceFrame: source) else {
            print("[PACER] ⚠️ no card or source rate known — the link keeps ticking (\(reason))"); return
        }
        let mode = String(format: "%@ %.3f fps · source %@", size.map { "\($0.w)x\($0.h)" } ?? "?", card > 0 ? 1 / card : 0,
                          source > 0 ? String(format: "%.3f fps", 1 / source) : "rate unknown")
        if Self.pacerPhaseEnabled {   // option C: the pull's matched test, from the same reading of the two rates
            let matched = PacerPhase.isMatched(sourceFrame: source, cardFrame: card)
            linkQueue.async { [weak self] in
                self?.startPacerOnQueue(timing.period, k: timing.ticksPerFrame, mode: mode, reason: reason, phaseMatched: matched)
            }
            return
        }
        linkQueue.async { [weak self] in self?.startPacerOnQueue(timing.period, k: timing.ticksPerFrame, mode: mode, reason: reason) }
    }

    /// `linkQueue`. Stop the link (it waits for a tick in flight), then start the pacer in the link's idle state.
    /// `phaseMatched`: option C and C+ (`MANIFOLD_PACER_PHASE` unset, =1 or =2); nil with it off (=0), and then the pacer is made and re-rated
    /// exactly as before.
    private func startPacerOnQueue(_ period: Double, k: Int, mode: String, reason: String, phaseMatched: Bool? = nil) {
        let line = String(format: "%@ · P %.2f ms (k %d, %.2f Hz)", mode, period * 1000, k, 1 / period)
        if let pacer = outputPacer {
            if let phaseMatched { pacer.setPeriod(period, phaseMatched: phaseMatched) } else { pacer.setPeriod(period) }
            print("[PACER] re-rated for \(line) · \(reason)")
            if let phaseMatched { Self.logPacerPhaseArmed(matched: phaseMatched) }
            return
        }
        if let link = displayLink { Self.setRunning(link, false) }
        setPacerPresents(active: true)
        let pacer: OutputPacer
        if let phaseMatched {
            pacer = OutputPacer(period: period, label: mode, phaseSample: { [weak self] in self?.takePacerPhaseSample() ?? .inactive },
                                phaseMatched: phaseMatched,
                                leadSample: Self.pacerLeadEnabled ? { [weak self] in self?.pacerLeadPullPhaseNow() } : nil) { [weak self] in
                self?.displayTick()
            }
            Self.logPacerPhaseArmed(matched: phaseMatched)
        } else {
            pacer = OutputPacer(period: period, label: mode) { [weak self] in self?.displayTick() }
        }
        outputPacer = pacer
        idleLock.lock(); let stopped = idleStopped; if !stopped { lastTickAt = CACurrentMediaTime() }; idleLock.unlock()
        #if DEBUG
        rpLastTickWall = 0
        #endif
        if !stopped { pacer.setRunning(true) }
        print("[PACER] started for \(line) · \(reason)" + (stopped ? " · idle (paused, nothing to draw) until a wake" : ""))
    }

    /// `linkQueue`. Stop the pacer and join it, then hand the ticks back to the link, on the window's display.
    private func stopPacerOnQueue(reason: String) {
        guard let pacer = outputPacer else { return }
        let summary = pacer.cancel()
        outputPacer = nil
        setPacerPresents(active: false)
        print(PlaybackCounters.logLine)   // Export Diagnostics' numbers, for the soak to check against its log
        idleLock.lock(); let stopped = idleStopped; idleLock.unlock()
        let display = displayLink.map { CVDisplayLinkGetCurrentCGDisplay($0) }
        print("[PACER] stopped (\(reason)) — \(summary) · link back on display \(display.map(String.init) ?? "none")")
        if !stopped { ensureRunningOnQueue(resuming: true) }
    }

    // MARK: - Option C and C+: the pacer's phase against the frame grid (docs/CARD_PULL_MARGIN.md §7 C, §17.3; every configuration)

    /// Called only with the switch on, at each pacer start and re-rate.
    private static func logPacerPhaseArmed(matched: Bool) {
        print("[PACER-PHASE] armed · card and source rates " + (matched ? "matched: the phase is followed while playing at 1×"
                                                                : "not matched: inactive (the pacer as with the switch off)"))
    }

    /// The pacer's thread, right after `displayTick` returned on it: this tick's sample, and the slot cleared, so a tick that did
    /// not reach the selection (an off-clock present, no clock) reads as inactive.
    private func takePacerPhaseSample() -> PacerPhaseSample {
        let s = pacerPhaseSample
        pacerPhaseSample = .inactive
        return s
    }

    /// C+, the pacer's thread: this Play's median pull phase, or nil until 4 timed pulls have handed new frames.
    private func pacerLeadPullPhaseNow() -> Double? {
        pacerLeadLock.lock(); defer { pacerLeadLock.unlock() }
        return pacerLeadPullPhase
    }

    /// C+, the tick thread, after the selection: the new frame's x, for its publish to file beside its ring slot.
    private func notePacerLeadTick(pts: Double, x: Double) {
        guard pts.isFinite, x.isFinite else { return }
        pacerLeadLock.lock()
        pacerLeadTickX.append((pts, x))
        if pacerLeadTickX.count > 8 { pacerLeadTickX.removeFirst() }
        pacerLeadLock.unlock()
    }

    /// C+, `deckLinkLock` held, at a ring publish: the slot's publish host and its tick's x.
    private func notePacerLeadPublishLocked(slot: Int, pts: Double, host: Double) {
        pacerLeadLock.lock()
        let x = pacerLeadTickX.last(where: { $0.pts == pts })?.x ?? .nan
        pacerLeadLock.unlock()
        deckLinkSlotX[slot] = x
    }

    /// C+, `deckLinkLock` held, after the pull handed `slot` (the pull itself is not touched): at a timed pull that handed a new
    /// frame, its pull phase (`PacerPhase.pullPhase`); at an untimed pull (a pause, step, seek, wrap or shuttle) this Play's
    /// samples are dropped, so the next Play starts from its own pulls.
    private func notePacerLeadPullLocked(slot: Int, host: Double, handed: Double, previous: Double) {
        guard deckLinkPullTimedNow else {
            if !pacerLeadSamples.isEmpty {
                pacerLeadSamples.removeAll(keepingCapacity: true)
                pacerLeadLock.lock(); pacerLeadPullPhase = nil; pacerLeadLock.unlock()
            }
            return
        }
        guard handed.isFinite, !(previous.isFinite && handed <= previous),
              let pp = PacerPhase.pullPhase(pullHost: host, publishHost: deckLinkSlotPublishHost[slot], x: deckLinkSlotX[slot])
        else { return }
        pacerLeadSamples.append(pp)
        if pacerLeadSamples.count > 16 { pacerLeadSamples.removeFirst() }
        guard pacerLeadSamples.count >= 4 else { return }
        let m = PacerPhase.median(pacerLeadSamples)
        pacerLeadLock.lock(); pacerLeadPullPhase = m; pacerLeadLock.unlock()
    }

    /// Tick thread, after the selection, switch on only. Active only on a pacer tick (no glass time), playing (the pause provider
    /// says false; nil is paused), the clock at 1× since the previous tick (so not stepping, seeking, shuttling or wrapping), no
    /// live-clock hold, and a file source: every live route installs one of `onDisplayTick` (NDI, HLS), `onDepthSample`,
    /// `presentationHoldFloor` or `onQueueOverflow` (SRT, WHEP, RTMP and the synthetic source), and the file route none. The
    /// rate-mismatch test is the pacer's (`phaseMatched`). x = selectNow − chosenPts for a tick that chose a new frame.
    private func pacerPhaseSampleNow(selectNow: Double, clock: Double, clockHost: Double, previous: (clock: Double, host: Double)?,
                                     newFramePts: Double?, held: Bool) -> PacerPhaseSample {
        guard tickGlassHost == nil, !held, isPausedProvider?() == false,
              onDisplayTick == nil, onDepthSample == nil, presentationHoldFloor == nil, onQueueOverflow == nil,
              PacerPhase.isUnitRate(clock: clock, host: clockHost, previous: previous)
        else { return .inactive }
        return .active(x: newFramePts.map { selectNow - $0 })
    }

    // MARK: - Per-refresh presentation

    /// Called each display refresh (on the CVDisplayLink thread), or by the output pacer. Picks the
    /// newest frame whose PTS <= current playback time and renders it. `glassHost`: the link's output time
    /// (host seconds) for a display-link tick; nil for a pacer tick.
    private func displayTick(glassHost: CFTimeInterval? = nil) {
        tickGlassHost = glassHost
        noteDeckLinkTick(CACurrentMediaTime())   // the pull margin's tick (`deckLinkPullMarginLocked`)
        #if DEBUG
        // DISPLAY-LINK CADENCE: stamp the interval since the previous tick BEFORE any work, so it
        // measures the callback's arrival cadence, not how long this tick takes. See rpLastTickWall.
        let rpTickWall = CACurrentMediaTime()
        if CardPullPhaseLog.enabled {   // card-pull measurement: before rpLastTickWall and the watch clocks move on
            ppTickInterval = rpLastTickWall != 0 ? rpTickWall - rpLastTickWall : .nan
            ppPrevTickDuration = watchTickEnded > watchTickBegan ? watchTickEnded - watchTickBegan : .nan
        }
        if rpLastTickWall != 0 {
            let dt = rpTickWall - rpLastTickWall
            rpTickSum += dt
            rpTickMax = max(rpTickMax, dt)
            rpTickCount += 1
        }
        rpLastTickWall = rpTickWall
        #endif

        // Wrap the per-tick render in an autorelease pool. The CVDisplayLink callback runs on a
        // dedicated CoreVideo thread that has NO run-loop-drained autorelease pool, so the
        // autoreleased CAMetalDrawable returned by nextDrawable() (along with this tick's command
        // buffer and the CVMetalTexture wrappers) would linger until the thread's top-level pool
        // drains — which on this thread is effectively never. A lingering CAMetalDrawable keeps its
        // drawable checked OUT of the CAMetalLayer's (default-3) pool even after it has been presented
        // and scanned out, so the pool drains over a few seconds and nextDrawable() starts BLOCKING on
        // a free drawable — the confirmed live-path stall (drawMs balloons, presented-fps sags, while
        // the display-link interval stays flat). Draining a pool every tick returns each drawable
        // promptly, so the pool never starves under sustained 24fps.
        #if DEBUG
        watchTickBegan = CACurrentMediaTime()
        #endif
        currentTickStart = CACurrentMediaTime()
        #if DEBUG
        // The present-path measurement (MANIFOLD_PRESENT_TIMING=1, PresentTimingLog): pacer ticks only. Off, `ptOn` is false
        // from the static let alone (the gate's lock is not taken) and nothing below that tests it runs.
        let ptOn = PresentTimingLog.enabled && glassHost == nil && pacerPresentsOn
        if ptOn { ptTick = PresentTimingLog.Tick(); ptTick.start = currentTickStart; ptTickActive = true }
        #endif
        autoreleasepool {
            performDisplayTick()
            #if DEBUG
            if ptOn { ptTick.performEnd = CACurrentMediaTime() }
            #endif
            // Pacer mode (addition B): a frame the present gate held back is shown on the first tick the gate allows.
            if deferredPresent != nil { servePacedPresent() }
            #if DEBUG
            if ptOn { ptTick.statsStart = CACurrentMediaTime() }
            #endif
            if pacerPresentsOn { flushPacerPresentStats(now: currentTickStart) }
            #if DEBUG
            if ptOn { ptTick.statsEnd = CACurrentMediaTime() }
            #endif
        }
        noteIdleTick()
        #if DEBUG
        if ptOn { ptTick.end = CACurrentMediaTime(); ptTickActive = false; PresentTimingLog.shared.tick(ptTick) }
        watchTickEnded = CACurrentMediaTime()
        #endif
    }

    // MARK: - A stream's color change and its frame

    /// `queueLock` held. The head frame's change, the first time it is seen at the head.
    private func colorEdgeToPrepareLocked() -> StreamColorEdge? {
        guard let color = frameQueue.first?.color, colorGate.request(color.id) else { return nil }
        return color
    }

    /// Any thread, no lock held.
    private func prepareColorEdge(_ edge: StreamColorEdge) {
        DispatchQueue.main.async { [weak self] in self?.applyColorEdge(edge) }
    }

    /// MAIN. The source states the change's color through `setSourceColorSpace`, which leaves it waiting in `pendingColorState`;
    /// then its frames may be drawn. A change that turns out to state nothing new leaves nothing waiting.
    private func applyColorEdge(_ edge: StreamColorEdge) {
        let before = scopeCodesOnScreen
        publishedColorEdge = edge.id
        applyingColorEdge = true
        edge.apply()
        applyingColorEdge = false
        refreshLock.lock(); let waiting = pendingColorState?.edge == edge.id; refreshLock.unlock()
        if waiting { codesUntilColorEdge = before } else { colorEdgeInstalled() }
        queueLock.lock(); colorGate.markReady(edge.id); queueLock.unlock()
        wakeDisplayLink()
    }

    /// MAIN. The change is on screen (or changed nothing): the scopes and the readouts follow it.
    private func colorEdgeInstalled() {
        codesUntilColorEdge = nil
        guard colorEdgeAnnouncementOwed else { return }
        colorEdgeAnnouncementOwed = false
        sourceColorStateChanged()
    }

    /// RENDER THREAD, between choosing a frame and drawing it. `edge`: the frame's change, 0 for none.
    private func installColorState(forEdge edge: UInt64) {
        guard edge > installedColorEdge else { return }
        refreshLock.lock()
        let colorState = (pendingColorState?.edge ?? .max) <= edge ? pendingColorState : nil
        if colorState != nil { pendingColorState = nil }
        refreshLock.unlock()
        if let colorState { installColorState(colorState, compareStamp: nil) }
        installedColorEdge = edge
        // Queued before this frame's render completes, so the scopes that read the frame read its codes.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.publishedColorEdge == edge else { return }
            self.colorEdgeInstalled()
        }
    }

    /// RENDER THREAD. The one place the layer's color properties and the drawing state change. The transaction it opens is closed by
    /// `closeColorStateTransaction()`, after this tick's present.
    private func installColorState(_ colorState: PendingColorState, compareStamp: (time: CFTimeInterval, label: String)?) {
        if !colorStateTransactionOpen {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            colorStateTransactionOpen = true
        }

        // ⚠️ A `nil` HERE IS BYPASS BEING INSTALLED, NOT A MISSING VALUE — see
        // `PendingColorState.colorSpace`. Do not add a `??` fallback: substituting 709 (or
        // anything else) would silently turn Bypass into a fourth transform nobody asked for,
        // and it would look like it was working.
        metalLayer.colorspace = colorState.colorSpace
        metalLayer.wantsExtendedDynamicRangeContent = colorState.wantsEDR
        // HLG in As macOS Shows It (docs/HLG_MACOS_MODE_PLAN.md). Here, with the colorspace, and above `nextDrawable()`,
        // which `CAMetalLayer.h` requires ("Must be set before calling nextDrawable").
        metalLayer.edrMetadata = colorState.edrMetadata
        metalLayer.toneMapMode = colorState.toneMapMode
        // Read back, so a property the layer silently declines shows in the log rather than being assumed.
        if (metalLayer.edrMetadata != nil) != activeEDRMetadataSet || metalLayer.toneMapMode != activeToneMapMode {
            activeEDRMetadataSet = metalLayer.edrMetadata != nil
            activeToneMapMode = metalLayer.toneMapMode
            print("[EDR] layer read-back: EDRMetadata " + (metalLayer.edrMetadata == nil ? "nil" : "set")
                + " · toneMapMode \(metalLayer.toneMapMode.rawValue)"
                + ((metalLayer.edrMetadata != nil) != (colorState.edrMetadata != nil)
                   || metalLayer.toneMapMode != colorState.toneMapMode ? "  ⚠️ NOT WHAT WAS SET" : ""))
        }
        activeReference = colorState.reference
        activeDecodeMatrix = colorState.decodeMatrix
        activeOutput = colorState.output
        if colorState.lut !== activeLUT {
            activeLUT = colorState.lut
            print("[LUT] render thread: " + (activeLUT.map { "drawing with \($0.logLabel)" } ?? "no LUT — the everyday pipeline"))
        }
        if let compareStamp { activeCompareStamp = compareStamp }
        // ORDERING, STATED WHERE IT CAN BE CHECKED — the line the first-frame bug is read off.
        //
        // `presents=0` means this source's colour state reached the layer before any of its
        // frames reached the screen, which is the property the load path is arranged to
        // guarantee and the one that would regress silently. Non-zero means the old race is
        // back: a frame was presented first and, because a CAMetalLayer applies its colorspace
        // AT PRESENT TIME, was drawn through whatever the layer held before — the `pendingRefresh`
        // queued alongside this is then what repairs it, one tick later, instead of the user
        // pressing play.
        //
        // Ungated, like the rest of the [EDR] family (see the note on `colorSpaceIdentity`):
        // these lines ship, and a tester's diagnostics export is where this gets noticed.
        //
        // ⚠️ ONLY A SOURCE EDGE IS JUDGED (`PendingColorState.sourceEdge`). Until 0.9.1 every install was, and
        // `presentsSinceFlush` counts since the source loaded, so every mode change printed the warning although
        // no frame had been drawn through a state that was not its own (docs/BUGS.md, measured 2026-10-30).
        if colorState.edge != 0, colorState.edge > installedColorEdge {
            print("[EDR] color state #\(colorState.seq) installed on the layer with its stream's first frame of that color"
                + " (after \(presentsSinceFlush) present(s) of this source)")
        } else if colorState.sourceEdge {
            print("[EDR] color state #\(colorState.seq) installed on the layer after \(presentsSinceFlush) present(s) "
                + "of this source"
                + (presentsSinceFlush == 0
                   ? " — BEFORE its first frame, as intended"
                   : " — ⚠️ AFTER a frame was already on screen; that frame was drawn through the"
                     + " previous color state. Re-rendering to repair it."))
        } else {
            print("[EDR] color state #\(colorState.seq) installed on the layer (same source: mode, LUT, display, "
                + "override or teardown); re-presenting the frame on screen under it")
        }
    }

    /// The body of one display-link tick, run inside `displayTick`'s per-tick autorelease pool.
    /// Split out so the pool wraps the WHOLE tick — drawable, command buffer, and texture wrappers
    /// all release at tick end — without the pool's closure swallowing this code's many early
    /// `return`s (a bare `return` inside the pool closure would only exit the closure, not the tick).
    private func performDisplayTick() {
        // Release the PREVIOUS frame's CVMetalTextureCache entries whose backing IOSurfaces are no
        // longer referenced (the in-flight command buffer still retains any it needs, so this can't
        // free a texture that's in use). Without it, the cache accumulates one texture/IOSurface per
        // DISTINCT incoming buffer — bounded for the recycled decode pool, but an unbounded leak for
        // any source of distinct-per-frame surfaces — ballooning texture-creation time on this thread
        // and throttling presentation. CVMetalTextureCacheFlush is the documented fix and is harmless
        // for normal (already-bounded) playback. Same thread as makeTexture, so no extra locking.
        CVMetalTextureCacheFlush(textureCache, 0)

        // ── COLOUR STATE, INSTALLED HERE AND NOWHERE ELSE ─────────────────────────────────────
        //
        // FIRST THING IN THE TICK, before the clear branch, before a frame is selected, and above
        // all before anything acquires or presents a drawable. Two properties come from that
        // placement and neither is incidental:
        //
        //   1. THREAD SAFETY. This is the only writer of the layer's colour properties, and it
        //      runs on the same thread as `nextDrawable`/`present`/`drawableSize`, so a mutation
        //      can never interleave with a present. Main hands over a computed value under
        //      `refreshLock` (see setSourceColorSpace) and touches the layer not at all.
        //   2. ORDERING. A CAMetalLayer applies its colorspace AT PRESENT TIME, so whatever is
        //      installed when a drawable is presented is what that frame is drawn through — and
        //      it stays that way until the NEXT present. Installing at the top of the tick means
        //      any frame this tick presents already carries the current state.
        //
        // The CATransaction is kept: these are still layer-tree mutations and should land as one.
        refreshLock.lock()
        // A stream's color change waits for its first frame (`installColorState(forEdge:)`); anything else is installed here.
        let colorState = (pendingColorState?.edge ?? 0) <= installedColorEdge ? pendingColorState : nil
        if colorState != nil { pendingColorState = nil }
        let compareStamp = pendingCompareStamp
        pendingCompareStamp = nil
        let drawableSize = pendingDrawableSize
        pendingDrawableSize = nil
        let geometry = pendingGeometry
        pendingGeometry = nil
        let fieldChroma = pendingFieldChroma
        pendingFieldChroma = nil
        let fieldView = pendingFieldView
        pendingFieldView = nil
        refreshLock.unlock()

        // THE ACTIVE PICTURE, INSTALLED HERE FOR THE SAME REASON AS THE TWO ABOVE IT — and with
        // one extra property that is specific to it: this is above frame selection, so any frame
        // THIS tick renders is already cropped by the aperture that arrived with it. There is no
        // window in which a frame and its aperture disagree. Unlike the colour state this touches
        // no layer property, so it needs no CATransaction; it is parked and installed here purely
        // to keep the "one writer, one thread" rule that governs everything else on this type.
        if let geometry { activeGeometry = geometry }
        // Interlaced I3: the file's field structure, installed at the same point for the same reason.
        if let fieldChroma { activeFieldChroma = fieldChroma }
        // Interlaced I4: the window's field view, at the same point: any frame this tick draws is drawn in it.
        if let fieldView { activeFieldView = fieldView }

        // THE DISPLAY RASTER, INSTALLED HERE AND NOWHERE ELSE — same placement and the same reason
        // as the colour state above: this is the one thread that touches the layer, and it must
        // land before anything acquires a drawable, because `nextDrawable()` vends a texture of
        // whatever size is current when it is called.
        // OPTION B, PLAIN (docs/WINDOW_PRESENT_PATH.md §4.5, §7.5; the default, every configuration), on this thread because it is the
        // layer's one writer: while the output pacer presents, no transaction, on every tick, a colour-state or resize tick included
        // (`WindowPresentTiming.optionBPresentsWithTransaction`). The mode changes only when the pacer starts or stops. A per-tick
        // switch to a transactional present for a state tick stalled `nextDrawable` 1 s on a Display Transform switch (§7). The cost
        // (§7.4 option 1): such a tick's colour state is committed just after its frame's `cb.commit()`, not in one commit with it.
        // Before `nextDrawable()`, and before the colour transaction opens below. Off the pacer (the link ticks), today's mode.
        if Self.pacerPresentNoTx {
            presentGateLock.lock(); let pacerOn = pacerPresentsActive; presentGateLock.unlock()
            let wantTransaction = WindowPresentTiming.optionBPresentsWithTransaction(pacerPresenting: pacerOn)
            // ⚠️ IN ITS OWN TRANSACTION, ALWAYS. Written bare, this property opens an IMPLICIT transaction on this thread, and a
            // display-link or pacer thread has no run loop to commit it. Every later `CATransaction.commit()` here is then nested in
            // it and reaches nothing: the first link tick after DeckLink output stopped froze a live stream's picture for good, with
            // every present reported as made (0.9.5 to 1.0; docs/BUGS.md 2026-12-24, WINDOW_PRESENT_PATH.md §7.3's secondary suspect).
            // `drawableSize` below opens none (measured). Any other layer property written on this thread belongs in a transaction too.
            if metalLayer.presentsWithTransaction != wantTransaction {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                metalLayer.presentsWithTransaction = wantTransaction
                CATransaction.commit()
            }
        }
        if let drawableSize, metalLayer.drawableSize != drawableSize {
            metalLayer.drawableSize = drawableSize
        }

        // ⚠️ THE COLOUR STATE'S TRANSACTION IS LEFT OPEN UNTIL THIS TICK'S PRESENT (0.9.1, docs/BUGS.md mode-change
        // entry). Committed here on its own, it reached the render server 3–7.5 ms before the repainted frame on a
        // paused deck (measured, 84 switches), so a composite in that gap could show the old picture under the new
        // state. Left open, the present's transaction nests inside it and both land in one commit:
        // `closeColorStateTransaction()` right after the present, or at the end of a tick that presents nothing.
        defer { closeColorStateTransaction() }
        if let colorState { installColorState(colorState, compareStamp: compareStamp) }

        // One-shot screen wipe: a source was torn down with nothing to replace it. Present a black
        // drawable and stop, dropping the retained last frame so no later tick can repaint it.
        refreshLock.lock()
        let doClear = pendingClear
        if doClear { pendingClear = false }
        refreshLock.unlock()
        if doClear {
            lastPixelBuffer = nil
            lastPixelBufferPts = .nan
            presentedLock.lock(); presentedPtsStorage = .nan; presentedLock.unlock()
            deferredPresent = nil   // a held-back frame of the old source must not land after the wipe
            presentBlackFrame()
            return
        }

        // Pull sources first, so a frame captured this tick is eligible for selection THIS tick
        // (and before the clock is read, so its PTS can't land in the future). No-op for push
        // sources — this is nil during file playback.
        onDisplayTick?()

        // ── OFF-CLOCK ONE-SHOT: A FRAME HANDED IN FROM OUTSIDE THE PUMP ───────────────────────
        //
        // Serviced BEFORE the clock is read and before the queue is touched, because that is the
        // entire contract of `presentImmediate`: neither the pinned clock nor the queue may have
        // a say. Rendering and returning is deliberate — a tick presents at most one drawable,
        // and letting selection also run would acquire a second.
        //
        // POSITION, EXACTLY: after `onDisplayTick?()` so a PULL source still captures into the
        // queue on this tick (its frame is queued, not lost, and is selected on the next one),
        // and after the colour-state and drawable-size installs above so the immediate frame is
        // presented through the same layer state a queued frame would have been.
        //
        // COST WHEN NOT ARMED — which is every tick of playback, every live route and every seek:
        // one uncontended lock and one nil test. No queue work, no clock read, no branch taken.
        // The two one-shots below are untouched and still live where they always did, inside the
        // "no frame satisfied the gate" arm of the selection.
        //
        // AND NEITHER OF THEM IS CONSUMED BY TAKING THIS BRANCH. `pendingRefresh` and
        // `pendingSeekRender` are not read, cleared or otherwise touched here, so an immediate
        // present landing on the tick one of them would have fired costs that one-shot a tick
        // (~8 ms) and nothing else — it fires on the next one. That is the correct outcome for
        // `pendingSeekRender` in particular: it means "the seeked-to frame is not on screen yet",
        // and a frame pushed in by a producer does not make that false.
        refreshLock.lock()
        let immediate = pendingImmediate
        pendingImmediate = nil          // cleared AS it is taken — one arm, one present
        refreshLock.unlock()
        if let immediate {
            // NOT counted by `tickPresentedFPS`: that counter reports the on-screen PLAYBACK
            // rate, and a frame pushed in off the clock is not playback. `pendingRefresh` is
            // excluded for the same reason; `pendingSeekRender` counts because the frame it
            // renders IS the one the transport seeked to.
            #if DEBUG
            settleScrubPts = immediate.pts
            #endif
            renderPixelBuffer(immediate.pixelBuffer, pts: immediate.pts)
            return
        }

        guard let now = clock?() else { return }
        // WHICH INSTANT THE FRAME IS CHOSEN FOR (docs/BUGS.md 2026-11-01, a live 59.94 stream on a 60 Hz display). On a
        // display-link tick, the clock carried forward to the time this tick's present reaches the glass, so a due time
        // on a tick boundary cannot fall either side by the callback's jitter. A pacer tick (it feeds SDI), a clock not
        // running at 1× and an unanchored clock select at `now`, as before. Only the selection uses it: the depth
        // sample, the calibration tap and [AV-LAG] keep the clock as read.
        let clockHost = CACurrentMediaTime()
        let selectNow = WindowPresentTiming.selectionTime(clock: now, clockHost: clockHost,
                                                          glassHost: pacerPresentsOn ? nil : tickGlassHost,
                                                          previous: lastClockReading)
        let pacerPhasePrevious = Self.pacerPhaseEnabled ? lastClockReading : nil   // option C's 1× test
        lastClockReading = (now, clockHost)
        // The selection's limit: `selectNow`, except while the DEBUG forced-late-swap switch withholds a frame (`lateSwapLimitLocked`).
        #if DEBUG
        var selectLimit = selectNow
        #else
        let selectLimit = selectNow
        #endif
        #if DEBUG
        let statsPrevNow = playbackStatsLastNow
        playbackStatsLastNow = selectNow
        var ppPrevTickHost = Double.nan
        var ppPacer = false
        if CardPullPhaseLog.enabled || Self.lateSwapArmed {
            ppPrevTickHost = ppLastTickHost
            ppLastTickHost = clockHost
            ppPacer = pacerPresentsOn   // read here, outside `queueLock`: it takes the present gate's lock
        }
        #endif
        // A live clock measuring its start-up window holds the picture (`LiveClock.presentationHoldFloor`).
        // Read before the queue lock, like the clock: it takes the clock's lock.
        let holdFloor = presentationHoldFloor?()
        deckLinkLock.lock()
        let sdiLive = deckLinkActive && !deckLinkPullByTime
        deckLinkLock.unlock()
        if !sdiLive { tickEdge.reset() }

        queueLock.lock()
        #if DEBUG
        if Self.lateSwapArmed, holdFloor == nil, ppPacer {
            selectLimit = lateSwapLimitLocked(selectNow: selectNow, previous: statsPrevNow)
        }
        #endif
        // Find the newest frame with pts <= now.
        var chosen: CVPixelBuffer?
        var chosenPts: Double = -1
        var chosenColor: UInt64 = 0
        var dropCount = 0
        if let holdFloor {
            // HELD: select nothing and present nothing, but go on sampling depth below — the hold
            // exists to measure it. Pictures at or below the floor cannot become due even if the
            // realign moves the clock back by its whole window; they are the pre-anchor backlog, and
            // are discarded unseen rather than left to fill the queue.
            var stale = 0
            while stale < frameQueue.count, frameQueue[stale].pts <= holdFloor { stale += 1 }
            if stale > 0 { frameQueue.removeFirst(stale) }
        } else {
            let limit = sdiLive ? tickEdge.limit(selectLimit) : selectLimit
            // A due stream frame whose color is not ready yet stops the search (`FrameColorGate`); a file's frames never do.
            if let i = colorGate.selection(count: frameQueue.count, limit: limit,
                                           pts: { frameQueue[$0].pts }, edge: { frameQueue[$0].color?.id ?? 0 }) {
                chosen = frameQueue[i].pixelBuffer
                chosenPts = frameQueue[i].pts
                chosenColor = frameQueue[i].color?.id ?? 0
                colorGate.markDrawn(chosenColor)
                dropCount = i
            }
        }
        if sdiLive { tickEdge.note(now: selectNow, drew: chosen == nil ? nil : chosenPts) }
        // Remove everything up to and including the chosen frame (consumed + stale).
        if chosen != nil, dropCount < frameQueue.count {
            frameQueue.removeFirst(dropCount + 1)
        }
        let colorToPrepare = colorEdgeToPrepareLocked()
        // Live-source depth signal, sampled under the lock right AFTER consumption so it reflects the
        // buffer the control loop must hold: span = seconds of buffered lead ahead of the clock
        // (newest queued PTS − now). Pushed to onDepthSample AFTER unlock so the sink never runs under
        // queueLock. No-op for file/NDI (they don't install onDepthSample).
        //
        // HARDENING: report span 0 (truthful "buffer empty") when the queue is empty OR the clock is
        // unanchored — a live clock's pre-anchor sentinel is -.infinity, so `now.isFinite == false`
        // there. This prevents `newestPTS - (-inf) ≈ 1.7e308` poison reaching the control loop. Clamp
        // negative spans to 0 too: a frame already past due is not "negative depth".
        let newest = frameQueue.last?.pts
        // Freeze-guard evidence, captured in the SAME critical section as the selection above so
        // the two describe one consistent instant. `oldest` is read AFTER consumption, so it is
        // the nearest frame the NEXT tick could reach — which is exactly what "the clock is behind
        // the whole queue" has to be measured against.
        let oldest = frameQueue.first?.pts
        // STRUCTURAL-OFFSET CORRECTION (pre-controller): the raw lead (newest − now) is a sawtooth whose
        // EMA-regulated MEAN rests Δ/2 (~half a frame) below the true per-frame fill. Add Δ/2 so the
        // regulated mean equals the fill — making targetDepth ≡ startupDepth ≡ physical buffered lead, so
        // a "0.100 target" means 100 ms of real fill. Δ is the source-agnostic median of recent queued
        // PTS deltas (cachedFrameInterval); it is 0 until seeded → correction is a no-op then. The max(0,)
        // floor is applied AFTER +Δ/2, so the corrected signal reaches 0 at genuine underrun (once the
        // newest frame is ≥ Δ/2 past due) — truthful where it matters for the jitter/underrun tests, and
        // identical to floor-before in the healthy sawtooth regime (raw span never near 0 there).
        let depthSpan: Double = (newest != nil && now.isFinite) ? max(0, (newest! - now) + cachedFrameInterval / 2) : 0
        let depthCount = frameQueue.count
        #if DEBUG
        // ⚠️ `depthCount >= 4` IS NOT DEFENSIVE PADDING — without it this reported two of ten
        // settles in the wrong unit. `cachedFrameInterval` is a median over as few as TWO deltas,
        // and the deltas right after a flush straddle the seek discontinuity, so the value passes
        // through ~0.026 s on a 0.0417 s source before it settles. Latching only from a
        // well-populated queue takes the median from steady-state frames.
        if cachedFrameInterval > 0, depthCount >= 4 { settleFrameIntervalHint = cachedFrameInterval }
        let settleFrameInterval = settleFrameIntervalHint
        #endif
        // THE FREEZE GUARD (log only). A playing file whose queue is full while every frame in it is still in the future
        // can only wait for the clock; if the clock moves half a second on without reaching the oldest, the queue has
        // slid away from it (the 0.9.1 120 fps freeze), or the clock has. Captured here, logged after the lock.
        let queueFullAhead = holdFloor == nil && chosen == nil && onQueueOverflow == nil
            && isPausedProvider?() != true && frameQueue.count >= maxQueued && (oldest.map { $0 > selectNow } ?? false)
        let guardCount = frameQueue.count, guardMax = maxQueued
        queueLock.unlock()
        // The color this frame belongs to, in the tick that draws it and before anything reads it. Before the next change is asked
        // for: main would otherwise put that one in the slot this one is still waiting in.
        if chosen != nil { installColorState(forEdge: chosenColor) }
        if let colorToPrepare { prepareColorEdge(colorToPrepare) }
        if chosen != nil { onQueueRoom?() }
        if Self.pacerPhaseEnabled {   // option C: what this selection saw, for the pacer right after the tick
            pacerPhaseSample = pacerPhaseSampleNow(selectNow: selectNow, clock: now, clockHost: clockHost, previous: pacerPhasePrevious,
                                                   newFramePts: chosen != nil ? chosenPts : nil, held: holdFloor != nil)
            if Self.pacerLeadEnabled, chosen != nil, tickGlassHost == nil { notePacerLeadTick(pts: chosenPts, x: selectNow - chosenPts) }
        }
        if queueFullAhead, let oldest {
            if freezeGuardSince == nil { freezeGuardSince = now }
            if let since = freezeGuardSince, now - since >= 0.5, !freezeGuardReported {
                freezeGuardReported = true
                print(String(format: "[FREEZE-GUARD] playing, queue full (%d/%d) and nothing due for %.2f s of clock: "
                             + "oldest queued %.4f, clock %.4f (%.1f ms ahead). The picture is not advancing.",
                             guardCount, guardMax, now - since, oldest, now, (oldest - now) * 1000))
            }
        } else {
            if freezeGuardReported, chosen != nil {
                print(String(format: "[FREEZE-GUARD] recovered: presented %.4f at clock %.4f", chosenPts, now))
            }
            freezeGuardSince = nil
            freezeGuardReported = false
        }

        onDepthSample?(DepthSample(spanSeconds: depthSpan,
                                   count: depthCount,
                                   oldestPTS: oldest,
                                   newestPTS: newest,
                                   hadEligibleFrame: chosen != nil))

        if let pb = chosen {
            // D4b-2: chosenPts — the SOURCE time of the frame selected for display — is no longer
            // discarded here. It rides with the pixels through the offscreen → v210 convert → staging,
            // and the DeckLink audio callback keys the audio stream to it. Serving audio at the source
            // timestamp the VIDEO carries is what makes A/V alignment structural instead of a guess:
            // it compensates the whole video pipeline delay (offscreen → convert → staging → memcpy →
            // card preroll) for free, because the delay is what the pipeline IS, not something we model.
            // Calibration mode (§19.10): a new frame is sampled only while a tap is installed.
            if let cal = calibrationFlash, cal.detector.isNew(pts: chosenPts) {
                let edge = cal.detector.observe(pts: chosenPts, meanLuma: FlashDetector.meanLuma(pb))
                SyncCalibrationCounters.countFrame(flash: edge)
                if edge, let r = cal.heard(now) { cal.onFlash(chosenPts, r) }
            }
            #if DEBUG
            // [AV-LAG]: once a second, capture this tick for `presentDrawable` to complete with the
            // drawable's on-glass time.
            let avLagTick = CACurrentMediaTime()
            if avLagTick - avLagLastSample >= 1, let hook = avLagAudioMinusClock, let a = hook(now) {
                avLagLastSample = avLagTick
                avLagProbe = (avLagTick, now, a, chosenPts)
            }
            // [AV-CONTENT]: the first tick that shows a flash frame, with the audio being heard.
            if chosenPts != avContentLastPts, let hook = avLagAudioMinusClock {
                avContentLastPts = chosenPts
                let flash = FlashDetector.meanLuma(pb) > FlashDetector.threshold
                if flash && !avContentLastWasFlash, let a = hook(now) {
                    FileHandle.standardError.write(Data(String(format:
                        "[AV-CONTENT] flash pts=%.6f tick=%.4f now=%.6f audio−now=%+.3f ms\n",
                        chosenPts, avLagTick, now, a * 1e3).utf8))
                }
                avContentLastWasFlash = flash
            }
            #endif
            renderPixelBuffer(pb, pts: chosenPts)
            tickPresentedFPS(chosenPts)
            #if DEBUG
            avLagProbe = nil
            onFrameSelected?(chosenPts, dropCount)
            notePlaybackStats(pts: chosenPts, dropped: dropCount, now: selectNow, prevNow: statsPrevNow)
            if CardPullPhaseLog.enabled, ppPacer {   // card-pull measurement: a pacer tick that chose a new frame
                var r = CardPullPhaseLog.Record(kind: .tick)
                r.owner = ObjectIdentifier(self).hashValue
                r.host = clockHost; r.a = selectNow; r.b = chosenPts; r.c = statsPrevNow; r.d = ppPrevTickHost
                r.e = ppTickInterval; r.f = ppPrevTickDuration; r.g = CardPullPhaseLog.shared.mainAgo(at: clockHost)
                CardPullPhaseLog.shared.append(r)
            }
            #endif
            // A frame satisfied the strict gate — the post-seek one-shot is moot. Clear it
            // so a seek that resolves normally (incl. seek-and-play) never touches the
            // relaxed branch below.
            refreshLock.lock(); pendingSeekRender = false; refreshLock.unlock()
            #if DEBUG
            reportSettleIfArmed(landedPts: chosenPts, frameInterval: settleFrameInterval)
            #endif
        } else {
            // No frame satisfies pts<=now (e.g. paused). Two one-shot fallbacks:
            refreshLock.lock()
            let refresh = pendingRefresh; pendingRefresh = false
            let seekRender = pendingSeekRender
            refreshLock.unlock()

            if refresh, let pb = lastPixelBuffer {
                // Range/override change while paused: re-render the last frame so the
                // shader-flag change shows. Same frame → same source time.
                renderPixelBuffer(pb, pts: lastPixelBufferPts)
            } else if seekRender, isPausedProvider?() ?? true {
                // Post-seek + PAUSED: the decoder overshot the seek target (the only
                // queued frame's pts is just past the pinned clock), so the strict gate
                // rejected it. Render the EARLIEST queued frame ONCE so the paused
                // offscreen shows the seeked-to frame instead of the previous one. Fires
                // at most once per seek (cleared on render); the paused-only guard keeps
                // normal playback pacing on the strict gate above. Decoder-agnostic.
                queueLock.lock()
                var nearest = frameQueue.first
                // ── NEVER A WHOLE FRAME LATE ──────────────────────────────────────────────────────
                // This fallback exists for a seek whose first frame lands a FRACTION of a frame past
                // the pinned clock (libav's seek delivers the first frame at or after the time, so a
                // mid-frame seek gets the next one). A frame a whole interval or more past the clock is
                // never that: it means the frame at the clock has not arrived (or was lost), and drawing
                // the later one is the overshoot docs/BUGS.md records. So wait for it: leave the one-shot
                // armed and the queue as it is (`FrameQueuePolicy.relaxedRenderAllowed`, with its tests).
                if let first = nearest,
                   !FrameQueuePolicy.relaxedRenderAllowed(nearestPts: first.pts,
                                                          secondPts: frameQueue.count >= 2 ? frameQueue[1].pts : nil,
                                                          now: now) {
                    nearest = nil
                }
                if nearest != nil { frameQueue.removeFirst() }
                queueLock.unlock()
                if nearest != nil { onQueueRoom?() }
                if let nearest {
                    // TEMP (STEP 1 confirm — REMOVE after validating): prove the overshoot
                    // is why the strict gate rejected the frame (pts > now on a paused seek).
                    #if DEBUG
                    FileHandle.standardError.write(Data(String(
                        format: "[ScopeSeek] paused-seek overshoot: nearest.pts=%.4f now=%.4f Δ=%+.4f → relaxed render\n",
                        nearest.pts, now, nearest.pts - now).utf8))
                    #endif
                    refreshLock.lock(); pendingSeekRender = false; refreshLock.unlock()
                    renderPixelBuffer(nearest.pixelBuffer, pts: nearest.pts)
                    tickPresentedFPS(nearest.pts)
                    #if DEBUG
                    reportSettleIfArmed(landedPts: nearest.pts, frameInterval: settleFrameInterval)
                    #endif
                }
            }
        }
    }

    // Presented-fps tracking: the REAL on-screen playback rate — counts DISTINCT
    // source frames actually selected by displayTick (a frame re-shown across several
    // 60/120Hz refreshes counts once), recomputed once per wall-second. Useful for a
    // pro player to catch dropped frames during review. Touched only on the
    // CVDisplayLink thread. The latest value is exposed via `presentedFPS`; the
    // per-second log is DEBUG-only (no release spam).
    // FUTURE: surface `presentedFPS` on-screen next to the nominal frame rate, with a
    // dropped-frame count (nominal − presented). Not built yet.
    private(set) var presentedFPS: Double = 0
    private var presentedFrameCount = 0
    private var presentedWindowStartNs: UInt64 = 0
    private var lastPresentedPts: Double = -1

    // MARK: Pictures that reach the screen (`ScreenPresentWatch`; docs/BUGS.md 2026-12-24)

    private let screenWatchLock = NSLock()               // leaf
    private var screenWatch = ScreenPresentWatch()       // screenWatchLock
    private var screenShownLogged = 0                    // render thread: `shown` at the last [Play] line

    /// RENDER THREAD, before the present: count this present, and count it as shown when Core Animation says it reached the screen.
    /// A `presentedTime` of 0 is a picture that did not.
    private func watchPresent(of drawable: CAMetalDrawable) {
        drawable.addPresentedHandler { [weak self] d in
            guard let self, d.presentedTime > 0 else { return }
            self.screenWatchLock.lock(); let e = self.screenWatch.noteShown(at: d.presentedTime); self.screenWatchLock.unlock()
            if let e { Self.logScreenEvent(e) }
        }
        screenWatchLock.lock(); let e = screenWatch.notePresent(at: CACurrentMediaTime()); screenWatchLock.unlock()
        if let e { Self.logScreenEvent(e) }
    }

    private static func logScreenEvent(_ e: ScreenPresentWatch.Event) {
        switch e {
        case .stopped(let n, let s):
            PlaybackCounters.addScreenStop()
            NSLog("[SCREEN] ⚠️ PICTURES STOPPED REACHING THE SCREEN — %d presents in %.1f s and none was shown; the window holds an old picture", n, s)
        case .resumed(let s):
            NSLog("[SCREEN] pictures reach the screen again, %.1f s after the last one", s)
        }
    }

    /// MAIN. The host window's visibility: a covered or minimized window's pictures need not be shown, so they are not judged.
    private func windowVisibilityChanged() {
        let v = hostView?.window?.occlusionState.contains(.visible) ?? false
        screenWatchLock.lock(); screenWatch.setVisible(v); screenWatchLock.unlock()
    }

    private func tickPresentedFPS(_ pts: Double) {
        if pts != lastPresentedPts {
            lastPresentedPts = pts
            presentedFrameCount += 1
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if presentedWindowStartNs == 0 { presentedWindowStartNs = nowNs; return }
        let elapsed = nowNs - presentedWindowStartNs
        if elapsed >= 1_000_000_000 {
            presentedFPS = Double(presentedFrameCount) * 1e9 / Double(elapsed)
            #if DEBUG
            screenWatchLock.lock(); let shown = screenWatch.shown; screenWatchLock.unlock()
            if presentedFrameCount > 0 {
                FileHandle.standardError.write(Data(String(format: "[Play] presented %.1f fps · on screen %.1f fps\n", presentedFPS,
                                                           Double(shown - screenShownLogged) * 1e9 / Double(elapsed)).utf8))
            }
            screenShownLogged = shown
            #endif
            presentedWindowStartNs = nowNs
            presentedFrameCount = 0
        }
    }

    #if DEBUG
    // [RENDER-PERF] — per-stage render timing on the CVDisplayLink thread, logged once/sec. Frame
    // PRODUCTION is already ruled out (flat [SYNTH-PERF]); this measures the render side to find what
    // degrades over a synthetic run. tex = CVMetalTextureCache texture creation, draw = nextDrawable()
    // acquire (blocks if drawables/textures accumulate), enc = command encode, pres = present+commit.
    // iosurface flags whether the incoming buffer is IOSurface-backed — a NON-IOSurface copy (the
    // alwaysCopiesSampleData suspect) forces slow CPU uploads. texFail counts makeTexture bails.
    // Shared by normal AND synthetic playback, so the two can be compared directly.
    private var rpWindowStart: Double = 0
    private var rpSamples = 0
    private var rpTexSum = 0.0,  rpTexMax = 0.0
    private var rpDrawSum = 0.0, rpDrawMax = 0.0
    private var rpEncSum = 0.0,  rpEncMax = 0.0
    private var rpPresSum = 0.0, rpPresMax = 0.0
    private var rpCommitSum = 0.0, rpCommitMax = 0.0
    private var rpTexFail = 0
    private var rpLastIOSurface = false

    // DISPLAY-LINK CADENCE — wall-clock interval between consecutive displayTick() invocations.
    // Measured at the TOP of every tick (INCLUDING ticks that render nothing, e.g. paused), so it
    // reflects the CVDisplayLink callback's true firing rate, independent of GPU work. Touched only
    // on the CVDisplayLink thread (same as recordRenderPerf, which flushes these into the log line).
    //   • interval STABLE (~41.7ms @24fps sel / ~16.7ms @60Hz) but presented-fps sags → callback is
    //     on time, frames aren't ready/committed → a GPU-THROUGHPUT problem (look at drawMs/gpuMs).
    //   • interval GROWS when the sag hits → the display-link thread is being starved/blocked →
    //     a SCHEDULING problem, not throughput.
    private var rpLastTickWall = 0.0
    private var rpTickSum = 0.0, rpTickMax = 0.0
    private var rpTickCount = 0

    // ENCODE->PRESENT TAIL, GPU side — filled from the command buffer's addCompletedHandler, which
    // runs on a Metal completion thread (NOT the render thread), so these are guarded. `gpu` is pure
    // GPU execution (cb.gpuEndTime − cb.gpuStartTime); `lat` is end-to-end pipeline latency (commit →
    // completion wall clock), which ABSORBS drawable-pool back-pressure and vsync/present wait — if
    // lat balloons while gpu stays flat, frames are stalling behind present/drawables, not on the GPU.
    private let rpGpuLock = NSLock()
    private var rpGpuSum = 0.0, rpGpuMax = 0.0
    private var rpLatSum = 0.0, rpLatMax = 0.0
    private var rpGpuSamples = 0
    #endif

    // MARK: - Drawing

    /// `pts` is the frame's SOURCE presentation time (seconds). It is carried through the render so the
    /// DeckLink v210 convert can publish it with the converted pixels (D4b-2) — the audio stream keys
    /// off it. NaN is tolerated (means "unknown source time"): the audio path then holds silence rather
    /// than guessing an alignment.
    private func renderPixelBuffer(_ pixelBuffer: CVPixelBuffer, pts: Double) {
        lastPixelBuffer = pixelBuffer   // retained for paused refresh (render thread only)
        lastPixelBufferPts = pts
        presentedLock.lock(); presentedPtsStorage = pts; presentedLock.unlock()
        let width  = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        // Layer colorspace is set ONCE per source in setSourceColorSpace(...) from
        // MediaInspector's authoritative tags — NOT per-frame from the buffer.

        // M3b: pick texture sample formats from the buffer's bit depth. 10-bit x420
        // planes are 16-bit (10 bits MSB-aligned), sampled as r16/rg16; 8-bit 420v
        // as r8/rg8. The two normalize DIFFERENTLY — r16Unorm of an MSB-aligned 10-bit
        // sample is code/1023.984 (= code<<6 / 65535), r8Unorm is code/255 — and the
        // shader's range-expansion constants are in the 10-bit domain to match (see the
        // kCodeMax block in PassthroughShader.metal). The gap is NOT negligible: the old
        // 8-bit constants left legal white ~4 codes low and put neutral chroma off zero,
        // casting grays. The r8/rg8 branch is reached by an 8-bit 4:2:0 FILE and an 8-bit
        // 4:2:0 H.264 STREAM (SRT, WHEP), decoded to 420v because VideoToolbox's x420 filters
        // their chroma vertically (docs/BUGS.md), and as 420f by a full-range 8-bit 4:2:0 file. Such a buffer always takes the shader's 8-bit path (below), whose
        // `exactTimes4` maps an r8Unorm sample n/255 to exactly 4n in the 10-bit domain, so
        // the constants stay 10-bit.
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let is10Bit = Self.isTenBit(pixelFormat)
        // Stage 3b: what this frame carries, for the readout (on change only) and, per ring slot,
        // for the v210 output's chroma reduction.
        noteCarriedPixelFormat(pixelFormat)
        let frameChroma = ChromaSubsampling(rendererFormat: pixelFormat)
        let frameOutput = activeOutput   // colour S7 (D1): the state this frame is drawn under
        #if DEBUG
        noteFrameColor(pixelBuffer, pts: pts)
        #endif
        let lumaFormat: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let chromaFormat: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        // The chroma plane's size is ASKED FOR, not assumed. It used to be hard-coded to
        // (width/2, height/2) — true for the 4:2:0 formats the file paths decode to, but it
        // silently mis-sizes any other subsampling. The NDI receive path arrives as 4:2:2 (x422,
        // chroma = width/2 × FULL height), where the old constant would have sampled half the
        // plane and stretched it over the frame. For every 4:2:0 buffer this is byte-for-byte the
        // value it always computed, so the file paths are untouched.
        //
        // The shader needs no matching change: it samples chroma with NORMALIZED coordinates, so
        // a correctly-sized chroma texture resolves to the right chroma regardless of subsampling.
        //
        // The planeCount guard is the other half of the fix. A single-plane (packed) buffer used
        // to fall straight through to makeTexture(planeIndex: 1) and fail, which returns here and
        // renders NOTHING — a black window with no error, the worst possible symptom. Now the
        // unsupported case is stated once, out loud.
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else {
            logUnsupportedPixelFormatOnce(CVPixelBufferGetPixelFormatType(pixelBuffer))
            return
        }
        let chromaWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        #if DEBUG
        let rpIOSurface = (CVPixelBufferGetIOSurface(pixelBuffer) != nil)
        let rpTexStart = CACurrentMediaTime()
        #endif
        guard let lumaTexture = makeTexture(pixelBuffer, planeIndex: 0,
                                            pixelFormat: lumaFormat,
                                            width: width, height: height),
              let chromaTexture = makeTexture(pixelBuffer, planeIndex: 1,
                                              pixelFormat: chromaFormat,
                                              width: chromaWidth, height: chromaHeight)
        else {
            #if DEBUG
            rpTexFail += 1
            #endif
            return
        }
        #if DEBUG
        let rpTexEnd = CACurrentMediaTime()
        #endif

        // ── THE CLEAN APERTURE, RESOLVED FOR THIS BUFFER ─────────────────────────────────────
        //
        // ⚠️ GUARDED ON THE ENCODED SIZE, AND THE GUARD IS LOAD-BEARING. The rect was declared
        // against a specific raster; applying it to a buffer of a different size would be cropping
        // by a number that does not describe this picture. The concrete case is not hypothetical:
        // libav decodes with `apply_cropping` on by default, so a producer on that path can hand
        // over a buffer that has ALREADY had the aperture removed — and cropping it again would
        // take a second 32 px per side off a picture that is already the active one.
        let crop: CleanApertureCrop? = {
            guard let a = activeGeometry, a.encodedWidth == width, a.encodedHeight == height
            else { return nil }
            return a.crop
        }()
        // THE ACTIVE PICTURE — the decoded buffer's dimensions minus the declared clean aperture,
        // and the size of everything downstream of this pass. Identical to the buffer on any
        // source that declares no cropping `clap`, which is nearly all of them.
        // …TURNED BY THE FILE'S ORIENTATION, under the same encoded-size guard (a buffer that is not the declared raster
        // is not the picture the matrix was declared for either). A quarter turn exchanges the offscreen's sides.
        let orientation: PictureOrientation = {
            guard let a = activeGeometry, a.encodedWidth == width, a.encodedHeight == height else { return .identity }
            return a.orientation
        }()
        let shown = orientation.displayedSize(width: crop?.width ?? width, height: crop?.height ?? height)
        let pictureW = shown.width
        let pictureH = shown.height
        var orient = PictureOrient(orientation)
        var cropRect = CropRect.identity
        if let crop {
            cropRect = CropRect(u0: Float(crop.x) / Float(width),
                                v0: Float(crop.y) / Float(height),
                                u1: Float(crop.x + crop.width) / Float(width),
                                v1: Float(crop.y + crop.height) / Float(height))
        }

        // Render into this frame's ring texture (the ACTIVE PICTURE — see ensureOffscreenTexture),
        // then resample it to the drawable for display. We write the WRITE-index buffer (not the
        // readable one); it's published as readable in the completion handler below, once its GPU
        // write is done.
        //
        // ⚠️ HOISTED ABOVE THE DRAWABLE FALLBACK BELOW, DELIBERATELY. Both fallbacks want the
        // OFFSCREEN's dimensions, not the pixel buffer's, and the least breakable way to state
        // that is to read them off the texture itself. That requires the texture to exist first.
        ensureOffscreenTexture(width: pictureW, height: pictureH)
        let writeIndex = offscreenWriteIndex
        guard writeIndex < offscreenRing.count else { return }
        let offscreen = offscreenRing[writeIndex]

        // ⚠️ THE DRAWABLE IS NO LONGER SIZED FROM THE SOURCE. It is the DISPLAY raster and is
        // installed at the top of `performDisplayTick` from the layout — see `setLayoutSize`. Two
        // fallbacks to the source size remain, and both are degradations rather than policy:
        //
        //   1. PRE-LAYOUT. `autoResizeDrawable` is false, so if the first frame beats the first
        //      layout pass nothing has ever sized the drawable and `nextDrawable()` vends nothing.
        //      The source size makes that frame correct rather than absent; the next layout pass
        //      supersedes it.
        //   2. NO SCALING PIPELINE. The offscreen→drawable stage resamples, and the blit fallback
        //      below cannot scale (`MTLBlitCommandEncoder.copy` requires equal extents). If the
        //      pipeline failed to build we pin the drawable to the OFFSCREEN so the blit is valid
        //      and Core Animation scales it, exactly as it did before this change — a worse
        //      picture, never a black one.
        //
        // ⚠️ AND IT IS THE OFFSCREEN'S SIZE, NOT THE PIXEL BUFFER'S — see trap 1 in the clean-aperture entry of
        // docs/BUGS.md. This fallback pins the drawable so the blit fallback further down has
        // equal extents to copy between; the blit's SOURCE is the offscreen, so the drawable has
        // to match the OFFSCREEN. Stating the pixel buffer's size here was true only while the two
        // were the same number, and on a cropping `clap` file they are not.
        if metalLayer.drawableSize.width < 1 || metalLayer.drawableSize.height < 1
            || displayCopyPipelineState == nil {
            let pinnedSize = CGSize(width: offscreen.width, height: offscreen.height)
            if metalLayer.drawableSize != pinnedSize { metalLayer.drawableSize = pinnedSize }
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = offscreen
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        passDesc.colorAttachments[0].storeAction = .store

        // Encode the offscreen render pass BEFORE acquiring a drawable. This pass targets the ring
        // texture, not the drawable, so nothing here needs one — and acquiring later means a failure
        // in makeCommandBuffer()/makeRenderCommandEncoder() can't leave us holding a drawable we then
        // return from without presenting. A drawable acquired-but-never-presented is NEVER returned to
        // the pool; each such strand permanently shrinks the (default-3) pool until nextDrawable()
        // blocks forever. Acquire the drawable LAST — immediately before the blit that consumes it —
        // so it is checked out for the minimum span and every acquisition is always presented.
        #if DEBUG
        let rpEncStart = CACurrentMediaTime()
        #endif
        guard let cmdBuffer = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: passDesc) else { return }

        var params = colorParams(for: pixelBuffer)
        // CO-SITED 4:2:2 (D4): half a luma pixel, in the BUFFER's normalized u (the texture
        // coordinates are buffer-normalized; the crop only narrows their range). x420 and x444 keep
        // exactly 0, and so exactly the arithmetic they had.
        if frameChroma == .c422 { params.chromaShiftU = 0.5 / Float(width) }
        // THE 8-BIT FLAG, PER FRAME, FROM THE FRAME: the producer that knew the source's bit depth set
        // it on this buffer (`SourceBitDepth`). Absent = not 8-bit = the arithmetic every 10-bit source
        // always had. An 8-bit buffer (420v, 420f) is 8-bit whatever its flag says: its r8 samples are only right through
        // the 8-bit path. A full-range format is only ever a file's or stream's own full-range codes; 2 says so (`ColorParams`).
        let eightBit = SourceBitDepth.isEightBit(pixelBuffer) || !is10Bit
        if eightBit { params.eightBitSource = ChromaSubsampling.isFullRangeTwin(pixelFormat) ? 2 : 1 }
        noteEightBitSource(eightBit)
        // Interlaced I3: a woven interlaced file's 4:2:0 chroma from each line's own field. Only x420 has a vertical
        // upsample to change: x422 and x444 carry a chroma row per line, and every other buffer keeps 0.
        let fieldChroma = activeFieldChroma && frameChroma == .c420
        if fieldChroma { params.fieldChroma = 1 }
        if fieldChroma != lastFieldChroma {
            lastFieldChroma = fieldChroma
            NSLog("[SCAN] %@", fieldChroma ? "chroma: interlaced 4:2:0, reconstructed from each line's own field (I3)"
                                           : "chroma: per-field reconstruction off")
        }
        // Colour S6, L1: a LUT's own pipeline (the same fragment, specialised with the LUT on), or the
        // everyday one. Nothing else in this pass changes with it.
        if let lut = activeLUT {
            encoder.setRenderPipelineState(lut.pipeline)
            if let cube = lut.cube { encoder.setFragmentTexture(cube, index: 2) }
            if let shaper = lut.shaper { encoder.setFragmentBuffer(shaper, offset: 0, index: 1) }
            var lutParams = lut.params
            encoder.setFragmentBytes(&lutParams, length: MemoryLayout<LUTShaderParams>.stride, index: 2)
        } else {
            encoder.setRenderPipelineState(pipelineState)
        }
        // THE CROP, AND THE ONLY PLACE IT IS APPLIED. Bound unconditionally — a Metal vertex
        // function's buffer argument must always have something at its index, and the identity
        // rect is the correct something for a source with no cropping `clap`.
        encoder.setVertexBytes(&cropRect, length: MemoryLayout<CropRect>.stride, index: 0)
        // THE ORIENTATION, bound unconditionally for the same reason; identity for every unturned file.
        encoder.setVertexBytes(&orient, length: MemoryLayout<PictureOrient>.stride, index: 1)
        encoder.setFragmentTexture(lumaTexture, index: 0)
        encoder.setFragmentTexture(chromaTexture, index: 1)
        encoder.setFragmentBytes(&params, length: MemoryLayout<ColorParams>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        // Interlaced I4: what the display stage samples. Weave (and anything the field view cannot draw) samples the offscreen
        // itself, exactly as before I4; a field view first draws into its own display-only texture. Never into the ring.
        let displaySource = encodeFieldView(from: offscreen, into: cmdBuffer) ?? offscreen
        #if DEBUG
        let displaySourceView = displaySource === offscreen ? (view: FieldView.weave, order: activeFieldView.order)
                                                            : activeFieldView
        #endif
        #if DEBUG
        let rpEncEnd = CACurrentMediaTime()
        #endif

        // The render's completion: publish this buffer as the readable frame + trigger scope sampling ONLY once the
        // render's GPU work has COMPLETED — so scopes (on their own queue) read a fully-written frame, never a half-drawn
        // one (read-after-write safety without a cross-queue event). Runs on a Metal completion thread; onFrameRendered
        // just enqueues (non-blocking). One body for both paths below; `commitWall` is the wall clock at the commit.
        func addFrameCompletion(to cb: MTLCommandBuffer, commitWall: CFTimeInterval) {
            cb.addCompletedHandler { [weak self] cb in
                guard let self else { return }
                #if DEBUG
                // GPU-side tail (completion thread): pure GPU exec + end-to-end pipeline latency. Guarded
                // because recordRenderPerf reads/resets these from the render thread. gpuStartTime/EndTime
                // are 0 if the buffer never scheduled; only record a plausible (positive) sample.
                let gpu = cb.gpuEndTime - cb.gpuStartTime
                let lat = CACurrentMediaTime() - commitWall
                if gpu >= 0 {
                    self.rpGpuLock.lock()
                    self.rpGpuSum += gpu; self.rpGpuMax = max(self.rpGpuMax, gpu)
                    self.rpLatSum += lat; self.rpLatMax = max(self.rpLatMax, lat)
                    self.rpGpuSamples += 1
                    self.rpGpuLock.unlock()
                }
                // MANIFOLD_SCOPE_RING_CHECK: this render's GPU interval, against the ring texture it wrote.
                ScopeRingCheck.renderWrote(offscreen, start: cb.gpuStartTime, end: cb.gpuEndTime)
                #endif
                self.offscreenIndexLock.lock()
                self.offscreenReadableIndex = writeIndex
                self.offscreenReadableChroma = frameChroma
                self.offscreenReadableOutput = frameOutput
                #if DEBUG
                self.readableDisplaySource = (displaySource, displaySourceView.view, displaySourceView.order)
                #endif
                self.offscreenIndexLock.unlock()
                #if DEBUG
                ScopePerf.count("frames")
                #endif
                self.onFrameRendered?()
                // PUSH: convert this freshly-completed frame → v210 for DeckLink (no-op if not active).
                // The frame's SOURCE pts rides along so it can be published with the converted pixels.
                self.pushDeckLinkConvert(sourcePts: pts)
            }
        }

        // ── PACER MODE: THE SDI FRAME IS COMMITTED BEFORE ANY DRAWABLE IS ASKED FOR (addition B, plan §4.4) ──────────
        //
        // While DeckLink output runs, this command buffer holds only the offscreen pass (and the field view), and it is
        // committed HERE, with the completion that publishes the frame and pushes its v210 convert. Nothing after this
        // line can delay this frame's SDI: the convert is driven by this buffer's GPU completion on the DeckLink queue,
        // and the drawable is asked for afterwards, in a separate command buffer, by `servePacedPresent`. That present is
        // GATED so it can never block this thread either (which would delay the NEXT frame's selection): at most one
        // present waiting for the glass beside the one on it, so `nextDrawable()` always finds a free drawable in the
        // default pool of three, and none sooner than ¾ of the window's display period after the last, so the window's
        // presents are capped at its own display's rate whatever the pacer's. A present the gate holds back is not lost:
        // the newest frame waits in `deferredPresent` and a later tick shows it.
        if pacerPresentsOn {
            #if DEBUG
            let rpDrawStart = CACurrentMediaTime(), rpDrawEnd = rpDrawStart
            #endif
            notePacerConvertProbe(pts: pts)
            addFrameCompletion(to: cmdBuffer, commitWall: CACurrentMediaTime())
            #if DEBUG
            let rpCommitStart = CACurrentMediaTime()
            #endif
            cmdBuffer.commit()
            #if DEBUG
            let rpCommitEnd = CACurrentMediaTime()
            #endif
            offscreenWriteIndex = (writeIndex + 1) % Self.offscreenRingCount
            pacerPresentStats.rendered += 1
            #if DEBUG
            if ptTickActive { ptTick.newFrame = true }   // the present-path measurement: a new-frame tick
            #endif
            deferredPresent = (displaySource, offscreen.width, offscreen.height)
            let wait = servePacedPresent()
            #if DEBUG
            recordRenderPerf(texture: rpTexEnd - rpTexStart, drawable: wait ?? (rpDrawEnd - rpDrawStart),
                             encode: rpEncEnd - rpEncStart, present: 0, commit: rpCommitEnd - rpCommitStart,
                             iosurface: rpIOSurface)
            #endif
            return
        }

        // Acquire the drawable here and NOWHERE else in the render path. If it comes back nil (pool
        // momentarily empty / the internal ~1s wait elapsed), drop this frame: nothing was checked
        // out, so the pool is unaffected and the next tick retries. The offscreen work encoded above
        // is simply discarded with the uncommitted command buffer.
        #if DEBUG
        let rpDrawStart = CACurrentMediaTime()
        #endif
        guard let drawable = metalLayer.nextDrawable() else { return }
        watchPresent(of: drawable)
        #if DEBUG
        let rpDrawEnd = CACurrentMediaTime()
        #endif

        encodeDisplayStage(from: displaySource, width: offscreen.width, height: offscreen.height,
                           into: cmdBuffer, drawable: drawable)

        // ⚠️ NO `cmdBuffer.present(drawable)` HERE. With `presentsWithTransaction` the present has to
        // happen AFTER the command buffer is scheduled, inside a CATransaction — see
        // `presentDrawable`, below the commit. The completion handler and the commit are unchanged.
        // Wall clock at commit, captured so the completion handler can compute end-to-end latency
        // (commit → GPU-done + present). A growing lat with flat gpu = drawable/present back-pressure.
        addFrameCompletion(to: cmdBuffer, commitWall: CACurrentMediaTime())
        #if DEBUG
        let rpCommitStart = CACurrentMediaTime()
        #endif
        cmdBuffer.commit()
        #if DEBUG
        let rpCommitEnd = CACurrentMediaTime()
        #endif

        reportCompareStamp(on: drawable)
        presentDrawable(drawable, on: cmdBuffer)
        // Counted HERE and not in `presentDrawable`, deliberately: this counter answers "did the
        // colour state reach the layer before this SOURCE's first frame?", and a black-frame present
        // (presentBlackFrame, on teardown) is not one of this source's frames. Counting it there
        // would report 1 where the teardown→new-source path must report 0.
        presentsSinceFlush &+= 1

        #if DEBUG
        let rpPresEnd = CACurrentMediaTime()
        recordRenderPerf(texture:  rpTexEnd    - rpTexStart,
                         drawable: rpDrawEnd   - rpDrawStart,
                         encode:   rpEncEnd    - rpEncStart,
                         // presMs NOW MEANS THE TRANSACTIONAL PRESENT — waitUntilScheduled() plus the
                         // CATransaction — which is the price of `presentsWithTransaction` and the
                         // one number that says whether it is costing us. It used to mean the blit
                         // plus an enqueue-only present(), which was always ~0.02 ms; do not compare
                         // the two across that change.
                         present:  rpPresEnd   - rpCommitEnd,
                         commit:   rpCommitEnd - rpCommitStart,
                         iosurface: rpIOSurface)
        #endif
        // Advance so the NEXT render targets a different ring texture (write-during-read
        // safety: a scope reading this frame's buffer won't be overwritten until the ring
        // wraps ~offscreenRingCount frames later).
        offscreenWriteIndex = (writeIndex + 1) % Self.offscreenRingCount
    }

    /// The offscreen (or the field view) → the drawable, in `cb`. Render thread.
    ///
    /// ⚠️ EXPERIMENT 2 SCAFFOLD — 1:1 offscreen -> drawable as a RENDER PASS rather than a blit.
    /// Still colour-neutral: displayCopyFragment is a bilinear from read() in float, narrowed to
    /// half once; at 1:1 it lands on texel centers, so the drawable is the offscreen rounded to
    /// nearest (docs/BUGS.md, "PQ/HLG window differences", 2026-12-12).
    ///
    /// The point of the shape: this stage reads the offscreen and writes the DRAWABLE, so a
    /// display-only transform placed here cannot be observed by the scopes, the DeckLink v210
    /// convert, or the frame export — all of which read the offscreen ring.
    ///
    /// Falls back to the blit if the pipeline failed to build, so the display path is never lost.
    ///
    /// COLOUR S1: Reference binds its OWN pipeline here and nowhere else. `activeReference` is nil
    /// in OS and Bypass, so those two take exactly the branch they always took.
    private func encodeDisplayStage(from displaySource: MTLTexture, width: Int, height: Int,
                                    into cmdBuffer: MTLCommandBuffer, drawable: CAMetalDrawable) {
        if var reference = activeReference, let refPipeline = displayReferencePipelineState {
            let refDesc = MTLRenderPassDescriptor()
            refDesc.colorAttachments[0].texture = drawable.texture
            refDesc.colorAttachments[0].loadAction = .dontCare   // every texel is written
            refDesc.colorAttachments[0].storeAction = .store
            if let refEnc = cmdBuffer.makeRenderCommandEncoder(descriptor: refDesc) {
                refEnc.setRenderPipelineState(refPipeline)
                refEnc.setFragmentTexture(displaySource, index: 0)
                refEnc.setFragmentBytes(&reference, length: MemoryLayout<ReferenceShaderParams>.stride, index: 0)
                refEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                refEnc.endEncoding()
            }
        } else if let copyPipeline = displayCopyPipelineState {
            let copyDesc = MTLRenderPassDescriptor()
            copyDesc.colorAttachments[0].texture = drawable.texture
            copyDesc.colorAttachments[0].loadAction = .dontCare   // every texel is written
            copyDesc.colorAttachments[0].storeAction = .store
            if let copyEnc = cmdBuffer.makeRenderCommandEncoder(descriptor: copyDesc) {
                copyEnc.setRenderPipelineState(copyPipeline)
                copyEnc.setFragmentTexture(displaySource, index: 0)
                copyEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                copyEnc.endEncoding()
            }
        } else if displaySource.pixelFormat == drawable.texture.pixelFormat, let blit = cmdBuffer.makeBlitCommandEncoder() {
            // (A blit cannot convert formats: the offscreen is rgba32Float and the drawable half, so this fallback draws
            // nothing there; it serves only the rgba16Float fallback. It fires only when the copy pipeline failed to build.)
            // ⚠️ THE SOURCE EXTENT IS THE TEXTURE'S OWN, NOT THE PIXEL BUFFER'S — trap 1 in the
            // clean-aperture entry of docs/BUGS.md, and it is crash-class rather than cosmetic.
            // This copies FROM the offscreen; with a 2880-wide offscreen and a 2944-wide buffer,
            // the old form read 64 px past the end of the texture. It fires only when
            // `displayCopyPipelineState` is nil, which essentially never happens — so it would
            // have shipped untested and failed on a machine where the pipeline failed to build.
            blit.copy(from: displaySource, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
    }

    /// Colour S2: the first present under a held (or released) state reports when it was handed to
    /// the compositor (the `present()` call, render thread) and, when Core Animation reports it, when it
    /// reached the glass. `presentedTime` reads 0 when the frame was not shown OR when the system does
    /// not report it, so a 0 is stated as "not reported", never as a measurement.
    private func reportCompareStamp(on drawable: CAMetalDrawable) {
        guard let stamp = activeCompareStamp else { return }
        activeCompareStamp = nil
        let presentCall = CACurrentMediaTime()
        print(String(format: "[COMPARE] %@: first frame under the new state handed to present() %.1f ms after the key event",
                     stamp.label, (presentCall - stamp.time) * 1000))
        drawable.addPresentedHandler { d in
            let shown = d.presentedTime
            if shown > 0 {
                print(String(format: "[COMPARE] %@: on glass %.1f ms after the key event", stamp.label, (shown - stamp.time) * 1000))
            } else {
                print("[COMPARE] \(stamp.label): presentedTime not reported (0) for that frame")
            }
        }
    }

    // MARK: - The gated desktop present (pacer mode; addition B, docs/DISPLAY_LINK_PER_WINDOW_PLAN.md)

    /// A present whose presented handler has not come in this long is taken as landed (a hidden window may never
    /// report one). Counted, so a run says whether it happened.
    private static let presentGateTimeout: CFTimeInterval = 0.5

    private let presentGateLock = NSLock()
    private var pacerPresentsActive = false      // presentGateLock; written on linkQueue at the pacer switch
    private var windowDisplayPeriod: Double = 0  // presentGateLock; the window's display, from the retarget
    private var presentsInFlight = 0             // presentGateLock; presented handlers decrement it
    /// RENDER THREAD. The newest rendered frame not yet on the desktop, while the gate holds it back.
    private var deferredPresent: (texture: MTLTexture, width: Int, height: Int)?
    private var lastGatedPresentAt: CFTimeInterval = 0   // render thread

    private var pacerPresentsOn: Bool { presentGateLock.lock(); defer { presentGateLock.unlock() }; return pacerPresentsActive }

    private func setPacerPresents(active: Bool) {
        presentGateLock.lock(); pacerPresentsActive = active; presentGateLock.unlock()
        pacerStatsLock.lock(); pacerConvertProbe.removeAll(); pacerConvertLag.reset(); pacerStatsLock.unlock()
    }

    private func setWindowDisplayPeriod(_ period: Double) {
        presentGateLock.lock(); windowDisplayPeriod = period; presentGateLock.unlock()
    }

    /// RENDER THREAD. Show `deferredPresent` if the gate allows; returns the time spent in `nextDrawable()` if it was
    /// called. A frame the gate holds back stays deferred for a later tick. Also the only caller after the pacer stops,
    /// for a frame still deferred then (the gate is harmless there).
    @discardableResult
    private func servePacedPresent() -> Double? {
        guard let pending = deferredPresent else { return nil }
        let now = CACurrentMediaTime()
        #if DEBUG
        // The present-path measurement (MANIFOLD_PRESENT_TIMING=1, PresentTimingLog): only inside a pacer tick that set it.
        // Every `if ptOn` below reads clocks and writes `ptTick`, nothing else; the gate's decisions are unchanged.
        let ptOn = ptTickActive
        if ptOn { ptAttemptBegan(at: now) }
        #endif
        presentGateLock.lock()
        if presentsInFlight > 0, now - lastGatedPresentAt > Self.presentGateTimeout {
            presentsInFlight = 0
            pacerPresentStats.gateTimeouts += 1
        }
        let inFlight = presentsInFlight, period = windowDisplayPeriod
        presentGateLock.unlock()
        #if DEBUG
        if ptOn { ptTick.period = period }
        #endif
        // One waiting, or two on a display above 60 Hz (`WindowPresentTiming.presentsWaitingLimit`; docs/BUGS.md 2026-11-01).
        // Option B (the default; `MANIFOLD_PACER_PRESENT_TX=1` turns it off): one at any rate, so a drawable stays spare (WINDOW_PRESENT_PATH.md §7.5).
        if inFlight > WindowPresentTiming.presentsWaitingLimit(displayPeriod: period, keepSpareDrawable: Self.pacerPresentNoTx) {
            pacerPresentStats.heldInFlight += 1
            #if DEBUG
            if ptOn { ptAttemptEnded(.heldInFlight, inFlight: inFlight) }
            #endif
            return nil
        }
        if period > 0, now - lastGatedPresentAt < period * 0.75 {
            pacerPresentStats.heldRate += 1
            #if DEBUG
            if ptOn { ptAttemptEnded(.heldRate, inFlight: inFlight) }
            #endif
            return nil
        }
        #if DEBUG
        let ptGate = ptOn ? CACurrentMediaTime() : 0
        #endif
        guard let cb = commandQueue.makeCommandBuffer() else {
            #if DEBUG
            if ptOn { ptAttemptEnded(.noBuffer, inFlight: inFlight) }
            #endif
            return nil
        }
        let t0 = CACurrentMediaTime()
        guard let drawable = metalLayer.nextDrawable() else {
            pacerPresentStats.nilDrawable += 1
            #if DEBUG
            if ptOn { ptAttemptEnded(.nilDrawable, inFlight: inFlight) }
            #endif
            return nil
        }
        let wait = CACurrentMediaTime() - t0
        watchPresent(of: drawable)
        pacerPresentStats.drawableWait.add(wait)
        encodeDisplayStage(from: pending.texture, width: pending.width, height: pending.height, into: cb, drawable: drawable)
        #if DEBUG
        let ptEncoded = ptOn ? CACurrentMediaTime() : 0
        #endif
        presentGateLock.lock(); presentsInFlight += 1; presentGateLock.unlock()
        drawable.addPresentedHandler { [weak self] _ in
            guard let self else { return }
            self.presentGateLock.lock(); self.presentsInFlight = max(0, self.presentsInFlight - 1); self.presentGateLock.unlock()
        }
        #if DEBUG
        if ptOn {   // a second handler, logging only: when this present reached the glass
            ptSeq &+= 1
            let seq = ptSeq
            drawable.addPresentedHandler { d in
                PresentTimingLog.shared.glass(seq: seq, presentedTime: d.presentedTime, handlerHost: CACurrentMediaTime())
            }
        }
        let ptHandlers = ptOn ? CACurrentMediaTime() : 0
        #endif
        // Option B: the layer is out of transaction mode this tick, so the present is scheduled on the buffer, before its commit.
        let scheduledPresent = Self.pacerPresentNoTx && !metalLayer.presentsWithTransaction
        if scheduledPresent {
            #if DEBUG
            attachAVLagProbe(to: drawable)
            if ptOn { ptTick.presentHost = CACurrentMediaTime() }
            #endif
            cb.present(drawable)
        }
        cb.commit()
        #if DEBUG
        let ptCommitted = ptOn ? CACurrentMediaTime() : 0
        #endif
        deferredPresent = nil
        lastGatedPresentAt = CACurrentMediaTime()
        pacerPresentStats.presents += 1
        reportCompareStamp(on: drawable)
        #if DEBUG
        if ptOn {
            ptTick.steps.gate = ptGate - now
            ptTick.steps.makeCommandBuffer = t0 - ptGate
            ptTick.steps.nextDrawable = wait
            ptTick.steps.encode = ptEncoded - (t0 + wait)
            ptTick.steps.handler = ptHandlers - ptEncoded
            ptTick.steps.commit = ptCommitted - ptHandlers
            ptTick.steps.stamp = CACurrentMediaTime() - ptCommitted
            ptTick.seq = ptSeq
            ptInPresent = true
        }
        #endif
        presentDrawable(drawable, on: cb, scheduled: scheduledPresent)
        #if DEBUG
        if ptOn { ptInPresent = false; ptAttemptEnded(.presented, inFlight: inFlight) }
        #endif
        presentsSinceFlush &+= 1
        return wait
    }

    #if DEBUG
    /// The present-path measurement (PresentTimingLog), render thread: this tick's record, written only while `ptTickActive`.
    private var ptTick = PresentTimingLog.Tick()
    /// True from the start to the end of a pacer tick with MANIFOLD_PRESENT_TIMING=1; never set otherwise.
    private var ptTickActive = false
    /// True only around `servePacedPresent`'s call to `presentDrawable`, so that call (and no other present) times its steps.
    private var ptInPresent = false
    private var ptSeq: Int64 = 0

    private func ptAttemptBegan(at host: CFTimeInterval) {
        ptTick.attempts &+= 1
        var a = PresentTimingLog.Attempt()
        a.start = host
        a.inRender = ptTick.performEnd.isNaN
        if ptTick.attempts == 1 { ptTick.a1 = a } else if ptTick.attempts == 2 { ptTick.a2 = a }
    }

    private func ptAttemptEnded(_ outcome: PresentTimingLog.Outcome, inFlight: Int) {
        let end = CACurrentMediaTime(), n = Int16(clamping: inFlight)
        if ptTick.attempts == 1 {
            ptTick.a1.end = end; ptTick.a1.outcome = outcome; ptTick.a1.inFlight = n
        } else if ptTick.attempts == 2 {
            ptTick.a2.end = end; ptTick.a2.outcome = outcome; ptTick.a2.inFlight = n
        }
    }
    #endif

    // The B measurement: what the gate did, how long `nextDrawable()` took, and how long after its tick began each frame
    // reached the SDI ring. Logged every 10 s while output runs, beside the pacer's own interval line.
    private struct PacerPresentStats {
        var rendered = 0, presents = 0, heldInFlight = 0, heldRate = 0, nilDrawable = 0, gateTimeouts = 0
        var drawableWait = IntervalStats()
        var since: CFTimeInterval = 0
    }
    private var pacerPresentStats = PacerPresentStats()   // render thread
    /// The tick that is running: its start, for the tick → SDI ring lag. Render thread.
    private var currentTickStart: CFTimeInterval = 0
    /// RENDER THREAD. This tick's glass time (the display link's output time; nil on a pacer tick), and the clock and
    /// host time read by the previous tick, for `WindowPresentTiming.selectionTime`.
    private var tickGlassHost: CFTimeInterval?
    private var lastClockReading: (clock: Double, host: CFTimeInterval)?
    private let pacerStatsLock = NSLock()                 // a leaf: taken under `deckLinkLock`, never around it
    private var pacerConvertProbe: [(pts: Double, tick: CFTimeInterval)] = []   // pacerStatsLock
    private var pacerConvertLag = IntervalStats()                                // pacerStatsLock

    /// RENDER THREAD, pacer mode: remember when this frame's tick began, for `notePacerFramePublished`.
    private func notePacerConvertProbe(pts: Double) {
        guard pts.isFinite else { return }
        pacerStatsLock.lock()
        pacerConvertProbe.append((pts, currentTickStart))
        if pacerConvertProbe.count > 8 { pacerConvertProbe.removeFirst() }
        pacerStatsLock.unlock()
    }

    /// With `deckLinkLock` held, when a converted frame is published to the ring: tick start → in the ring.
    private func notePacerFramePublished(pts: Double) {
        pacerStatsLock.lock()
        if let i = pacerConvertProbe.firstIndex(where: { $0.pts == pts }) {
            pacerConvertLag.add(CACurrentMediaTime() - pacerConvertProbe[i].tick)
            pacerConvertProbe.remove(at: i)
        }
        pacerStatsLock.unlock()
    }

    /// RENDER THREAD, every tick while the pacer runs: the 10 s line.
    private func flushPacerPresentStats(now: CFTimeInterval) {
        if pacerPresentStats.since == 0 { pacerPresentStats.since = now; return }
        let span = now - pacerPresentStats.since
        guard span >= 10 else { return }
        presentGateLock.lock(); let period = windowDisplayPeriod; presentGateLock.unlock()
        pacerStatsLock.lock(); let lag = pacerConvertLag.summary; pacerConvertLag.reset(); pacerStatsLock.unlock()
        let s = pacerPresentStats
        print(String(format: "[PACER] desktop 10 s: rendered %d (%.1f/s) · presented %d (%.1f/s; display %.2f Hz) · held back: "
                     + "in flight %d, rate %d · nil drawable %d · gate timeouts %d · nextDrawable %@ · tick → SDI ring %@",
                     s.rendered, Double(s.rendered) / span, s.presents, Double(s.presents) / span,
                     period > 0 ? 1 / period : .nan, s.heldInFlight, s.heldRate, s.nilDrawable, s.gateTimeouts,
                     s.drawableWait.summary, lag))
        pacerPresentStats = PacerPresentStats(since: now)
    }

    #if DEBUG
    /// Accumulate per-stage render timings and log `[RENDER-PERF]` once/sec. On the CVDisplayLink
    /// thread (renderPixelBuffer is its sole caller). Reading it, to split "callback slow" from "GPU
    /// slow" when presented-fps sags:
    ///   • tick  — display-link callback cadence (avg/max ms between ticks). STABLE while fps sags →
    ///             callback is on time, the problem is downstream (throughput). GROWS with the sag →
    ///             the CVDisplayLink thread is starved/blocked (scheduling), not a GPU limit.
    ///   • tex   — CVMetalTextureCache texture creation (accumulation / non-IOSurface uploads).
    ///   • draw  — nextDrawable() acquisition. CRITICAL: this BLOCKS when the CAMetalLayer drawable
    ///             pool (maximumDrawableCount, default 3) is exhausted — the classic N-frames-then-stall.
    ///   • enc   — command encode (encoder setup through endEncoding).
    ///   • pres  — cmdBuffer.present(drawable) enqueue.
    ///   • commit— cmdBuffer.commit().
    ///   • gpu   — pure GPU execution (gpuEndTime − gpuStartTime), from the completion handler.
    ///   • lat   — end-to-end pipeline latency (commit → completion). lat ballooning while gpu stays
    ///             flat = frames stalling behind present/drawables, NOT GPU work.
    /// (x…) suffixes are the sample counts (tick counts every callback; gpu/lat count completed frames).
    /// `iosurface=N` → the alwaysCopiesSampleData copy stripped IOSurface backing (slow CPU path).
    /// Compare normal vs synthetic runs side by side.
    private func recordRenderPerf(texture: Double, drawable: Double, encode: Double, present: Double, commit: Double, iosurface: Bool) {
        rpSamples += 1
        rpTexSum += texture;   rpTexMax    = max(rpTexMax, texture)
        rpDrawSum += drawable; rpDrawMax   = max(rpDrawMax, drawable)
        rpEncSum += encode;    rpEncMax    = max(rpEncMax, encode)
        rpPresSum += present;  rpPresMax   = max(rpPresMax, present)
        rpCommitSum += commit; rpCommitMax = max(rpCommitMax, commit)
        rpLastIOSurface = iosurface

        let now = CACurrentMediaTime()
        if rpWindowStart == 0 { rpWindowStart = now; return }
        if now - rpWindowStart < 1.0 { return }

        let n = Double(max(1, rpSamples)), ms = 1000.0
        // Snapshot the GPU-side accumulators (written on the completion thread) under the lock.
        rpGpuLock.lock()
        let gN = Double(max(1, rpGpuSamples))
        let gpuAvg = rpGpuSum / gN * ms, gpuMax = rpGpuMax * ms
        let latAvg = rpLatSum / gN * ms, latMax = rpLatMax * ms
        let gpuSamples = rpGpuSamples
        rpGpuSum = 0; rpGpuMax = 0; rpLatSum = 0; rpLatMax = 0; rpGpuSamples = 0
        rpGpuLock.unlock()

        // tickMs = display-link callback cadence (avg/max wall interval between ticks). tN can differ
        // from n: cadence counts EVERY tick (incl. non-rendering), the stage timings only rendered ones.
        let tN = Double(max(1, rpTickCount))

        // footprintMB = process phys_footprint (the number Instruments' "Memory" column tracks),
        // sampled once per log. MONOTONIC CLIMB across a clean run = a buffer/texture accumulation
        // leak on the intake path (the texMs+copyMs climb-and-recover shape predicts this branch);
        // FLAT footprint points the diagnosis at scheduling (emitLateMs) or per-alloc bandwidth/lock
        // contention instead. One task_info call/sec is negligible.
        let footprintMB = Self.processFootprintMB()

        FileHandle.standardError.write(Data(String(format:
            "[RENDER-PERF] n=%d tickMs=%.2f/%.2f(x%d) texMs=%.2f/%.2f drawMs=%.2f/%.2f encMs=%.2f/%.2f presMs=%.2f/%.2f commitMs=%.2f/%.2f gpuMs=%.2f/%.2f latMs=%.2f/%.2f(x%d) footprintMB=%.1f texFail=%d iosurface=%@\n",
            rpSamples,
            rpTickSum / tN * ms,   rpTickMax * ms, rpTickCount,
            rpTexSum / n * ms,     rpTexMax * ms,
            rpDrawSum / n * ms,    rpDrawMax * ms,
            rpEncSum / n * ms,     rpEncMax * ms,
            rpPresSum / n * ms,    rpPresMax * ms,
            rpCommitSum / n * ms,  rpCommitMax * ms,
            gpuAvg, gpuMax,
            latAvg, latMax, gpuSamples,
            footprintMB,
            rpTexFail,
            rpLastIOSurface ? "Y" : "N").utf8))

        rpWindowStart = now
        rpSamples = 0
        rpTexSum = 0; rpTexMax = 0
        rpDrawSum = 0; rpDrawMax = 0
        rpEncSum = 0; rpEncMax = 0
        rpPresSum = 0; rpPresMax = 0
        rpCommitSum = 0; rpCommitMax = 0
        rpTickSum = 0; rpTickMax = 0; rpTickCount = 0
    }

    /// Process physical memory footprint in MB (task_vm_info.phys_footprint — the same figure
    /// Instruments and `jetsam` account against). Returns -1 if the task_info call fails. Cheap
    /// enough to call once per [RENDER-PERF] log; do NOT call it per frame.
    private static func processFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
    #endif

    /// ── THE PRESENT PROTOCOL, IMPLEMENTED ONCE ──────────────────────────────────────────────
    ///
    /// `metalLayer.presentsWithTransaction` is TRUE, which changes how a drawable is presented and
    /// the change is not optional: `cmdBuffer.present(drawable)` DOES NOTHING USEFUL under it. The
    /// drawable must be presented directly, after the command buffer has been SCHEDULED, from
    /// inside a CATransaction — that is what puts the new contents and the layer's current geometry
    /// into the same commit, which is the entire point (see the layer configuration in `init`).
    ///
    /// ⚠️ `waitUntilScheduled()` BLOCKS THIS THREAD. That is the cost, it is real, and it is paid on
    /// every presented frame in steady state — not only during a resize. It waits for the GPU driver
    /// to SCHEDULE the buffer, not to execute it, so it is short; `presMs` in [RENDER-PERF] is the
    /// measurement, and `tickMs` is where it would show up if it ever grew enough to push the
    /// display-link callback off cadence.
    ///
    /// Every present in this file goes through here. If you add a second one, add it here too.
    ///
    /// OPTION B (the default, every configuration; `MANIFOLD_PACER_PRESENT_TX=1` turns it off): `scheduled` true means `servePacedPresent` already encoded
    /// `cmdBuffer.present(drawable)` before the commit, with the layer out of transaction mode; only the colour transaction is closed
    /// here (plain B: open on a colour-state tick, which is now scheduled too, so the state is committed just after the frame's). A present made while the layer is out of transaction mode by any other caller waits for
    /// the schedule and presents directly, with no transaction to join.
    private func presentDrawable(_ drawable: CAMetalDrawable, on cmdBuffer: MTLCommandBuffer, scheduled: Bool = false) {
        if scheduled {
            #if DEBUG
            let ptOn = ptInPresent, t0 = ptOn ? CACurrentMediaTime() : 0
            #endif
            closeColorStateTransaction()
            #if DEBUG
            if ptOn { ptTick.transactional = false; ptTick.steps.colorTx = CACurrentMediaTime() - t0 }
            #endif
            return
        }
        if !metalLayer.presentsWithTransaction {
            cmdBuffer.waitUntilScheduled()
            #if DEBUG
            attachAVLagProbe(to: drawable)
            #endif
            drawable.present()
            closeColorStateTransaction()
            return
        }
        #if DEBUG
        // The present-path measurement (PresentTimingLog): set only by `servePacedPresent` inside a measured pacer tick.
        let ptOn = ptInPresent
        let ptWaitStart = ptOn ? CACurrentMediaTime() : 0
        #endif
        cmdBuffer.waitUntilScheduled()
        #if DEBUG
        let ptWaitEnd = ptOn ? CACurrentMediaTime() : 0
        #endif
        #if DEBUG
        attachAVLagProbe(to: drawable)
        #endif
        #if DEBUG
        let ptBegin = ptOn ? CACurrentMediaTime() : 0
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        #if DEBUG
        if ptOn { ptTick.presentHost = CACurrentMediaTime() }
        #endif
        drawable.present()
        #if DEBUG
        let ptPresented = ptOn ? CACurrentMediaTime() : 0
        #endif
        CATransaction.commit()
        #if DEBUG
        let ptTxCommitted = ptOn ? CACurrentMediaTime() : 0
        #endif
        // The colour state installed this tick, if any, lands in the same commit as this frame.
        closeColorStateTransaction()
        #if DEBUG
        if ptOn {
            ptTick.steps.waitUntilScheduled = ptWaitEnd - ptWaitStart
            ptTick.steps.probe = ptBegin - ptWaitEnd
            ptTick.steps.present = ptPresented - ptBegin
            ptTick.steps.txCommit = ptTxCommitted - ptPresented
            ptTick.steps.colorTx = CACurrentMediaTime() - ptTxCommitted
        }
        #endif
    }

    #if DEBUG
    /// [AV-LAG] (pre-ship removal, docs/BUGS.md). Audio heard at the moment this picture reached
    /// the glass, minus the picture's own PTS: the audio content advances one second per second,
    /// so the tick's reading is carried forward by the present latency. Positive = the picture
    /// is behind its sound. Also split into its parts: frame choice (now − pts), audio against
    /// the clock, and tick → glass. Attached before the present (option B's scheduled present: before the commit).
    private func attachAVLagProbe(to drawable: CAMetalDrawable) {
        guard let p = avLagProbe else { return }
        avLagProbe = nil
        drawable.addPresentedHandler { d in
            let shown = d.presentedTime
            guard shown > 0 else { return }                // dropped, never on glass
            let present = shown - p.tick
            let av = (p.now + p.audioMinusClock + present) - p.pts
            FileHandle.standardError.write(Data(String(format:
                "[AV-LAG] tick=%.4f pts=%.5f now−pts=%+.2f ms audio−now=%+.2f ms tick→glass=%+.2f ms av=%+.2f ms\n",
                p.tick, p.pts, (p.now - p.pts) * 1e3, p.audioMinusClock * 1e3, present * 1e3, av * 1e3).utf8))
        }
    }
    #endif

    /// RENDER THREAD ONLY. True between a colour-state install and the commit it shares with the tick's present.
    private var colorStateTransactionOpen = false

    /// RENDER THREAD ONLY. Commit the colour state's transaction if one is open (see the install in the tick).
    private func closeColorStateTransaction() {
        guard colorStateTransactionOpen else { return }
        colorStateTransactionOpen = false
        CATransaction.commit()
    }

    /// Present ONE cleared (black) drawable, replacing whatever was last on screen. A clear-only
    /// render pass straight to the drawable — no offscreen, no blit, no scope/DeckLink publish
    /// (there is no frame to sample). Render thread only, so it is the sole nextDrawable() caller
    /// exactly as renderPixelBuffer is.
    private func presentBlackFrame() {
        guard let drawable = metalLayer.nextDrawable() else { return }
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        passDesc.colorAttachments[0].storeAction = .store
        guard let cmdBuffer = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: passDesc) else { return }
        encoder.endEncoding()   // clear-only pass — the load action does the work
        cmdBuffer.commit()
        presentDrawable(drawable, on: cmdBuffer)
    }

    /// (Re)create the persistent offscreen render target when missing or when the size changes.
    ///
    /// ⚠️ SIZED FROM THE SOURCE, AND NOT FROM THE LAYOUT. It used to be the same thing as the
    /// drawable; since the drawable became the DISPLAY raster (`setLayoutSize`) it is not. The
    /// offscreen must stay at source resolution because the scopes, the DeckLink v210 convert and
    /// the frame export all read this ring and all of them mean source pixels — a waveform that
    /// changed when the window was resized would be a measurement bug. The window's size reaches
    /// the drawable and stops there.
    ///
    /// ── ⚠️ "SOURCE RESOLUTION" MEANS THE ACTIVE PICTURE, NOT THE ENCODED RASTER ──────────────
    ///
    /// Specifically: the decoded buffer's dimensions with the declared clean aperture removed
    /// (`CleanApertureCrop`), which the offscreen pass samples via a uv sub-rect. On ARRI open gate
    /// that is 2880×2160 out of a 2944×2160 buffer — the 32 columns of codec alignment padding per
    /// side are not source pixels in the sense the rule above intends, and every instrument in the
    /// app was reporting them. See the clean-aperture entry in docs/BUGS.md.
    ///
    /// THE RULE IS NARROWED BY THAT, NOT VIOLATED, AND THE DISTINCTION IS THE WHOLE ARGUMENT. What
    /// the rule forbids the offscreen from depending on is the LAYOUT. The active picture is a
    /// PER-SOURCE CONSTANT: it does not move with the window, the tray, the display or the raster
    /// percentage. Resize the window and the waveform is byte-identical. Only the REFERENT of
    /// "source resolution" moved, and it moved toward the rule's own stated rationale rather than
    /// away from it.
    ///
    /// ── ⚠️ AND THE PROHIBITION THE OLD TEXT DID NOT COVER ────────────────────────────────────
    ///
    ///     NOTHING MAY ASSUME `offscreen.width == CVPixelBufferGetWidth(buffer)`.
    ///
    /// They are equal on most sources and unequal on every file with a cropping `clap`. Anything
    /// reading this ring takes its extent from the TEXTURE — `src.width` / `src.height` — which is
    /// what the four scope kernels, the v210 convert and `readbackRenderedFrame` already do, and
    /// is what makes them inherit the crop with no plumbing. The two blits in `renderPixelBuffer`
    /// did not, and were reading past the end of the texture as a result.
    /// Interlaced I4: draw this window's field view of `woven` into the display-only `fieldViewTexture`, in `cmd`, and
    /// return it; nil in Weave, or when the view cannot be drawn (no pipeline, no texture, a one-row picture), in which case
    /// the display copy samples the woven frame, as it always did. RENDER THREAD ONLY. Reads the offscreen, never writes it.
    private func encodeFieldView(from woven: MTLTexture, into cmd: MTLCommandBuffer) -> MTLTexture? {
        let (view, order) = activeFieldView
        guard let parity = view.parity(order), woven.height > 1,
              let pipeline = fieldViewPipelineState else { return nil }
        // THE OFFSCREEN'S OWN FORMAT (2026-12-11), not `renderPixelFormat`: since the offscreen became rgba32Float, a half
        // target here made the kernel's float4 `write` truncate toward zero (measured: Field 1 matched a round-to-nearest
        // reference on 54.8 % of values, a round-toward-zero one on 100 %), a dark bias of up to one half ULP in every
        // field view. In the woven format a line copy is exact and Deinterlace's mean is the float32 mean. Interlaced
        // sources are at most 1080 lines: about 33 MB per window instead of 17, only while a field view is shown.
        if fieldViewTexture?.width != woven.width || fieldViewTexture?.height != woven.height
            || fieldViewTexture?.pixelFormat != woven.pixelFormat {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: woven.pixelFormat, width: woven.width, height: woven.height, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.shaderRead, .shaderWrite]
            fieldViewTexture = device.makeTexture(descriptor: desc)
        }
        guard let target = fieldViewTexture, let enc = cmd.makeComputeCommandEncoder() else { return nil }
        var params = FieldViewParams(mode: view.shaderMode, parity: UInt32(parity), pad0: 0, pad1: 0)
        enc.setComputePipelineState(pipeline)
        enc.setTexture(woven, index: 0)
        enc.setTexture(target, index: 1)
        enc.setBytes(&params, length: MemoryLayout<FieldViewParams>.stride, index: 0)
        let tpg = MTLSize(width: 16, height: 16, depth: 1)
        enc.dispatchThreadgroups(MTLSize(width: (woven.width + 15) / 16, height: (woven.height + 15) / 16, depth: 1),
                                 threadsPerThreadgroup: tpg)
        enc.endEncoding()
        return target
    }

    /// Mirrors `FieldViewParams` in PassthroughShader.metal (field order and types must match).
    private struct FieldViewParams {
        var mode: UInt32
        var parity: UInt32
        var pad0: UInt32
        var pad1: UInt32
    }

    private func ensureOffscreenTexture(width: Int, height: Int) {
        if !offscreenRing.isEmpty, let size = offscreenSize, size.w == width, size.h == height {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.offscreenPixelFormat, width: width, height: height, mipmapped: false)
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]   // render into it; allow blit / scope-read source
        var ring: [MTLTexture] = []
        for _ in 0..<Self.offscreenRingCount {
            guard let t = device.makeTexture(descriptor: desc) else { return }
            ring.append(t)
        }
        offscreenIndexLock.lock()
        offscreenRing = ring
        offscreenReadableIndex = -1     // no completed frame in the fresh ring yet
        offscreenIndexLock.unlock()
        offscreenWriteIndex = 0
        offscreenSize = (width, height)
    }

    /// Blit the most-recent completed offscreen frame into a CPU-readable shared texture and
    /// read it back (BLOCKING — own command buffer + waitUntilCompleted on the render queue, so
    /// it can't tear against an in-flight render). Used by the ⌃⌥E frame export only; the scopes
    /// sample the offscreen on the GPU (dispatchScopeKernel) and never read the full frame back.
    // E1: the render target is rgba16Float — 8 bytes/pixel, 4 × half (was 4 bytes/pixel packed
    // 10-10-10-2). exportCurrentFrame unpacks this raw form to a 16-bit PNG (rgba16FloatToRGBA16).
    func readbackRenderedFrame() -> (bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int)? {
        guard let src = offscreenTexture else { return nil }
        return readback(src)
    }

    /// The readback itself, of a slot the caller already holds (the DEBUG v210 dump needs the
    /// export and the dump to be the SAME frame).
    private func readback(_ src: MTLTexture) -> (bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int)? {
        let width = src.width
        let height = src.height

        // The source's own format: the offscreen or the field view, both `offscreenPixelFormat` (a stored frame or a still
        // may differ; the readback follows the texture).
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: src.pixelFormat, width: width, height: height, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderRead]
        guard let cpuTex = device.makeTexture(descriptor: desc),
              let cmd = commandQueue.makeCommandBuffer(),
              let blit = cmd.makeBlitCommandEncoder() else {
            return nil
        }
        blit.copy(from: src, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: cpuTex, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let bytesPerRow = width * Self.readbackBytesPerPixel(src.pixelFormat)
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        bytes.withUnsafeMutableBytes { raw in
            cpuTex.getBytes(raw.baseAddress!, bytesPerRow: bytesPerRow,
                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return (bytes, width, height, bytesPerRow)
    }

    /// Shared GPU-scope dispatch (waveform / parade / vectorscope — the "three-of-a-kind"
    /// extraction). Runs a scope compute kernel over the persistent GPU-resident offscreen
    /// texture — NO 33MB frame readback — into a reusable device histogram buffer, and reads
    /// back only the small histogram (a flat [UInt32] of `count`). This is the whole win: the
    /// 8.3M-pixel bin loop moves to the GPU, off the CPU/display path.
    ///
    /// The clear/dispatch/readback boilerplate is identical across the three scopes; only the
    /// pipeline, reusable buffer, uniforms, and histogram `count` differ — injected here. Each
    /// kernel binds: texture(0) = offscreen, buffer(0) = histogram (atomic_uint), buffer(1) =
    /// its uniforms (set by `setParams`). Encodes on the scope's OWN command buffer (not the
    /// render command buffer), so scope work never blocks the display. `completion` fires off
    /// the render thread on Metal's completion thread with the histogram.
    ///
    /// The caller MUST gate to one in-flight compute at a time per buffer (the reusable buffer
    /// is cleared + accumulated + read per call). Returns true if a compute was issued
    /// (completion WILL fire); false otherwise (caller should clear its gate).
    @discardableResult
    private func dispatchScopeKernel(
        pipeline: MTLComputePipelineState?,
        buffer: inout MTLBuffer?,
        count: Int,
        perfName: String,
        setParams: @escaping (MTLComputeCommandEncoder) -> Void,
        completion: @escaping (_ hist: [UInt32]) -> Void
    ) -> Bool {
        guard let pipeline, let hist = scopeHistogramBuffer(&buffer, count: count) else { return false }
        return commitScopePasses([ScopePass(pipeline: pipeline, buffer: hist, count: count, setParams: setParams)],
                                 perfName: perfName) { completion($0[0]) }
    }

    /// One kernel over `scopeTexture` into one histogram: what `commitScopePasses` encodes.
    private struct ScopePass {
        let pipeline: MTLComputePipelineState
        let buffer: MTLBuffer
        let count: Int
        /// The kernel's uniforms at buffer(1). Called synchronously, while encoding.
        let setParams: (MTLComputeCommandEncoder) -> Void
    }

    /// `buffer`, grown on demand to `count` UInt32s (shared, so the CPU can read it back). Nil if `count` is 0 or the
    /// allocation fails.
    private func scopeHistogramBuffer(_ buffer: inout MTLBuffer?, count: Int) -> MTLBuffer? {
        guard count > 0 else { return nil }
        let neededBytes = count * MemoryLayout<UInt32>.stride
        if buffer == nil || buffer!.length < neededBytes {
            buffer = device.makeBuffer(length: neededBytes, options: .storageModeShared)
        }
        return buffer
    }

    /// Encode `passes` into ONE command buffer on the scope queue (each pass zeroes its own histogram, then its kernel
    /// accumulates into it) and call `completion` once, with every histogram in `passes`' order. The single-kernel
    /// scopes send one pass (`dispatchScopeKernel`); the YRGB parade sends two (`computeYRGBGPU`). Every pass's buffer
    /// must belong to the caller alone, which gates to one compute in flight.
    @discardableResult
    private func commitScopePasses(_ passes: [ScopePass], perfName: String,
                                   completion: @escaping (_ hists: [[UInt32]]) -> Void) -> Bool {
        guard !passes.isEmpty, let src = scopeTexture else { return false }
        let width = src.width
        let height = src.height
        #if DEBUG
        ScopePerf.value("src.w", width)   // with cols.<scope>: source pixels per column bucket
        #endif
        // Commit on the DEDICATED scope queue (not the render's) so scope compute runs
        // concurrently with renders instead of serialized behind them + the present/vsync wait.
        // `src` is the readable (completed) frame — safe to read off-queue (see offscreen ring).
        guard let cmd = scopeCommandQueue.makeCommandBuffer() else { return false }

        // Clear this frame's histograms to zero (blit fill), then accumulate.
        if let blit = cmd.makeBlitCommandEncoder() {
            for pass in passes {
                blit.fill(buffer: pass.buffer, range: 0..<(pass.count * MemoryLayout<UInt32>.stride), value: 0)
            }
            blit.endEncoding()
        }

        // Several passes dispatch CONCURRENTLY (0.9.5 YRGB follow-up): each writes only its own histogram and they all
        // only read `src`, so no pass depends on another and no barrier is needed between them; the zero-fill above is
        // in an earlier encoder, which Metal orders before this one. Atomic sums do not depend on order, so every
        // histogram is the same as from a serial encoder. One pass keeps the default serial encoder, so the four
        // single-kernel scopes encode exactly as before.
        guard let enc = passes.count > 1 ? cmd.makeComputeCommandEncoder(dispatchType: .concurrent)
                                         : cmd.makeComputeCommandEncoder() else { return false }
        let tpg = MTLSize(width: 16, height: 16, depth: 1)
        let tgs = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
        for pass in passes {
            enc.setComputePipelineState(pass.pipeline)
            enc.setTexture(src, index: 0)
            enc.setBuffer(pass.buffer, offset: 0, index: 0)
            pass.setParams(enc)   // scope-specific uniforms at buffer(1) — called synchronously
            enc.dispatchThreadgroups(tgs, threadsPerThreadgroup: tpg)
        }
        enc.endEncoding()

        cmd.addCompletedHandler { cb in
            #if DEBUG
            ScopePerf.gpuTime(perfName, seconds: cb.gpuEndTime - cb.gpuStartTime)
            // MANIFOLD_SCOPE_RING_CHECK: this pass's GPU interval, against the texture it read.
            ScopeRingCheck.scopeRead(src, start: cb.gpuStartTime, end: cb.gpuEndTime, scope: perfName)
            #endif
            // GPU done — read the small histograms out of the shared buffers (one copy each).
            completion(passes.map { pass in
                let ptr = pass.buffer.contents().bindMemory(to: UInt32.self, capacity: pass.count)
                return Array(UnsafeBufferPointer(start: ptr, count: pass.count))
            })
        }
        cmd.commit()
        return true
    }

    // MARK: A still's frame for the scopes

    /// A still reaches the scopes and nothing else: this texture holds the file's stored values, and only the four
    /// `computeXGPU` calls read it, in place of the offscreen ring. Render, display, SDI and export never see it, and
    /// its codes are deliberately NOT the source or picture codes: those set the layer's colourspace and EDR behind the
    /// `NSImageView`, which is macOS's picture and stays as B0 measured it, and a loaded LUT would restate them as its
    /// output, which says nothing about a file the LUT never touches (docs/STILLS_AND_AUDIO_ONLY_PLAN.md, B0 result).
    private var stillScopeTexture: MTLTexture?
    private(set) var stillScopeColor: StillScopeColor?

    /// Main actor only, like the scope calls that read it. Nil when the source is anything but a still.
    func setStillScopeFrame(_ frame: StillScopeFrame?) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard frame != nil || stillScopeTexture != nil else { return }
        stillScopeColor = frame?.color
        stillScopeTexture = frame.flatMap(makeStillScopeTexture)
        if stillScopeTexture == nil { stillScopeColor = nil }
        // The headers, then one sample: nothing renders for a still, so nothing else would trigger it.
        sourceColorStateChanged()
        if stillScopeTexture != nil { onFrameRendered?() }
    }

    /// `rgba16Unorm`: the scope kernels read normalized floats, so the 16-bit stored values go in unchanged, and a
    /// float texture would round them.
    private func makeStillScopeTexture(_ frame: StillScopeFrame) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: frame.width,
                                                                  height: frame.height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        frame.pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, frame.width, frame.height), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: frame.bytesPerRow)
        }
        return texture
    }

    /// What the scopes read: a still's frame while one is held, else the readable offscreen.
    private var scopeTexture: MTLTexture? { stillScopeTexture ?? offscreenTexture }

    /// The codes the scope maths use, matching `scopeTexture`. `ScopeColorFeed` writes the headers from the same place.
    private var scopeCodes: (primaries: Int?, transfer: Int?, matrix: Int?) {
        if let c = stillScopeColor { return (c.primaries, c.transfer, c.matrix) }
        return scopeCodesOnScreen
    }

    /// MAIN. The picture codes of the frames being drawn: the renderer's own, except while a stream's change waits for its frame.
    private var scopeCodesOnScreen: (primaries: Int?, transfer: Int?, matrix: Int?) {
        codesUntilColorEdge ?? (picturePrimariesCode, pictureTransferCode, pictureMatrixCode)
    }

    #if DEBUG
    /// `MANIFOLD_SCOPE_PROBE=1`: the code a scope actually binned, so a reading can be checked against the file. For each
    /// fifth of the width, the mean bin; and the lowest and highest bin anywhere. Row 0 is the top bin.
    private func probeScope(_ name: String, _ hist: [UInt32], columns: Int, bins: Int) {
        guard ProcessInfo.processInfo.environment["MANIFOLD_SCOPE_PROBE"] != nil,
              hist.count >= columns * bins else { return }
        var lowest = bins, highest = -1
        var samples: [String] = []
        let wanted = Set([0, 1, 2, 3, 4].map { min(columns - 1, $0 * (columns - 1) / 4) })
        for column in 0..<columns {
            var sum = 0.0, count = 0.0
            for row in 0..<bins {
                let n = hist[row * columns + column]
                guard n > 0 else { continue }
                let bin = bins - 1 - row
                lowest = min(lowest, bin); highest = max(highest, bin)
                sum += Double(bin) * Double(n); count += Double(n)
            }
            if wanted.contains(column), count > 0 { samples.append(String(format: "%.1f", sum / count)) }
        }
        print("[SCOPE-PROBE] \(name): bins \(lowest)...\(highest) of \(bins - 1) · column means \(samples.joined(separator: " "))")
    }
    #endif

    /// GPU luma-waveform histogram (Phase 1). scopeW*bins buffer, layout hist[row*scopeW +
    /// bucket] matching the CPU path. Thin wrapper over dispatchScopeKernel.
    @discardableResult
    func computeWaveformGPU(
        scopeW: Int, bins: Int, rowStride: Int,
        completion: @escaping (_ hist: [UInt32], _ scopeW: Int, _ bins: Int) -> Void
    ) -> Bool {
        guard let src = scopeTexture else { return false }
        // Luma weights from the PICTURE's YCbCr matrix ONLY (never inferred from primaries) — read
        // live so a mid-session source change re-weights on the next sample. nil/2/unknown → 709.
        // Colour S6, L2: the picture codes, so a LUT's stated output is weighed as what it is.
        let m = ycbcrKrKb(forMatrixCode: scopeCodes.matrix)
        #if DEBUG
        ScopePerf.value("cols.wf", scopeW)
        #endif
        var params = WaveformParams(width: UInt32(src.width), height: UInt32(src.height),
                                    scopeW: UInt32(scopeW), bins: UInt32(bins),
                                    rowStride: UInt32(max(1, rowStride)),
                                    kr: m.kr, kb: m.kb)
        return dispatchScopeKernel(
            pipeline: waveformPipelineState, buffer: &histogramBuffer, count: scopeW * bins, perfName: "wf",
            setParams: { $0.setBytes(&params, length: MemoryLayout<WaveformParams>.stride, index: 1) },
            completion: { [weak self] hist in
                #if DEBUG
                self?.probeScope("waveform", hist, columns: scopeW, bins: bins)
                ScopePerf.dumpHistogram("wf", hist, columns: scopeW, bins: bins)
                #endif
                completion(hist, scopeW, bins)
            })
    }

    /// GPU RGB-parade histograms (Phase 2). Three per-channel regions in ONE buffer, laid
    /// out [R | G | B], each colW*bins (total 3*colW*bins). The caller slices the flat
    /// result into R/G/B. Thin wrapper over dispatchScopeKernel.
    @discardableResult
    func computeParadeGPU(
        colW: Int, bins: Int, rowStride: Int,
        completion: @escaping (_ hist: [UInt32], _ colW: Int, _ bins: Int) -> Void
    ) -> Bool {
        guard let src = scopeTexture else { return false }
        #if DEBUG
        ScopePerf.value("cols.parade", colW)
        #endif
        var params = ParadeParams(width: UInt32(src.width), height: UInt32(src.height),
                                  colW: UInt32(colW), bins: UInt32(bins),
                                  rowStride: UInt32(max(1, rowStride)))
        return dispatchScopeKernel(
            pipeline: paradePipelineState, buffer: &paradeHistogramBuffer, count: colW * bins * 3, perfName: "parade",
            setParams: { $0.setBytes(&params, length: MemoryLayout<ParadeParams>.stride, index: 1) },
            completion: { [weak self] hist in
                #if DEBUG
                for (i, name) in ["parade R", "parade G", "parade B"].enumerated() {
                    self?.probeScope(name, Array(hist[(i * colW * bins)..<((i + 1) * colW * bins)]), columns: colW, bins: bins)
                }
                ScopePerf.dumpHistogram("parade", hist, columns: colW, bins: bins, regions: 3)
                #endif
                completion(hist, colW, bins)
            })
    }

    /// GPU YRGB-parade histograms (0.9.5, docs/SCOPES_095_PLAN.md §1.4, option A): the Y waveform's kernel at
    /// `scopeW = colW` and the RGB parade's kernel at the same `colW`, in ONE command buffer with one completion.
    ///
    /// ⚠️ Y IS THE WAVEFORM'S Y BY CONSTRUCTION, AND THESE LINES ARE WHY. Same pipeline (`waveformKernel`), the same
    /// `scopeCodes.matrix` through the same `ycbcrKrKb`, the same `WaveformParams`: at equal columns the histogram is
    /// the waveform's, bin for bin. R, G and B are `paradeKernel`'s, unchanged. No shader is involved but those two. The
    /// model re-samples on `pictureMatrixCode`, as the waveform does. `y` is `colW*bins`; `rgb` is `[R | G | B]`, each
    /// `colW*bins`, as `computeParadeGPU` returns it.
    @discardableResult
    func computeYRGBGPU(
        colW: Int, bins: Int, rowStride: Int,
        completion: @escaping (_ y: [UInt32], _ rgb: [UInt32], _ colW: Int, _ bins: Int) -> Void
    ) -> Bool {
        guard let src = scopeTexture, let lumaPipeline = waveformPipelineState,
              let rgbPipeline = paradePipelineState,
              let yBuf = scopeHistogramBuffer(&yrgbLumaHistogramBuffer, count: colW * bins),
              let rgbBuf = scopeHistogramBuffer(&yrgbRGBHistogramBuffer, count: colW * bins * 3) else { return false }
        let m = ycbcrKrKb(forMatrixCode: scopeCodes.matrix)
        #if DEBUG
        ScopePerf.value("cols.yrgb", colW)
        #endif
        var lumaParams = WaveformParams(width: UInt32(src.width), height: UInt32(src.height),
                                        scopeW: UInt32(colW), bins: UInt32(bins),
                                        rowStride: UInt32(max(1, rowStride)),
                                        kr: m.kr, kb: m.kb)
        var rgbParams = ParadeParams(width: UInt32(src.width), height: UInt32(src.height),
                                     colW: UInt32(colW), bins: UInt32(bins),
                                     rowStride: UInt32(max(1, rowStride)))
        let passes = [
            ScopePass(pipeline: lumaPipeline, buffer: yBuf, count: colW * bins,
                      setParams: { $0.setBytes(&lumaParams, length: MemoryLayout<WaveformParams>.stride, index: 1) }),
            ScopePass(pipeline: rgbPipeline, buffer: rgbBuf, count: colW * bins * 3,
                      setParams: { $0.setBytes(&rgbParams, length: MemoryLayout<ParadeParams>.stride, index: 1) }),
        ]
        return commitScopePasses(passes, perfName: "yrgb") { [weak self] hists in
            #if DEBUG
            self?.probeScope("yrgb Y", hists[0], columns: colW, bins: bins)
            ScopePerf.dumpHistogram("yrgbY", hists[0], columns: colW, bins: bins)
            ScopePerf.dumpHistogram("yrgbRGB", hists[1], columns: colW, bins: bins, regions: 3)
            #endif
            completion(hists[0], hists[1], colW, bins)
        }
    }

    /// GPU vectorscope histogram (Phase 3). A square plane×plane 2-D chroma histogram,
    /// layout hist[py*plane + px] matching the CPU path (Cb horizontal, Cr up). Thin wrapper
    /// over dispatchScopeKernel. `chromaScale` = VectorscopeScopeModel.chromaScaleFrac.
    @discardableResult
    func computeVectorscopeGPU(
        plane: Int, chromaScale: Float, rowStride: Int,
        completion: @escaping (_ hist: [UInt32], _ plane: Int) -> Void
    ) -> Bool {
        guard let src = scopeTexture else { return false }
        // Chroma matrix (Kr/Kb) from the picture's matrix code ONLY (never from primaries — that
        // drives the graticule, not the math). Read live; nil/2/unknown → 709. Picture codes since L2.
        let m = ycbcrKrKb(forMatrixCode: scopeCodes.matrix)
        var params = VectorscopeParams(width: UInt32(src.width), height: UInt32(src.height),
                                       plane: UInt32(plane), rowStride: UInt32(max(1, rowStride)),
                                       chromaScale: chromaScale, kr: m.kr, kb: m.kb)
        return dispatchScopeKernel(
            pipeline: vectorscopePipelineState, buffer: &vectorscopeHistogramBuffer, count: plane * plane, perfName: "vs",
            setParams: { $0.setBytes(&params, length: MemoryLayout<VectorscopeParams>.stride, index: 1) },
            completion: { completion($0, plane) })
    }

    /// GPU CIE chromaticity histogram (Phase 4). A planeW×planeH 2-D u'v' histogram, layout
    /// hist[row*planeW + col] (v' up — the row flip is in-kernel). The RGB→XYZ matrix + EOTF
    /// come from `ColorimetryTable` for the STORED picture CICP codes (picturePrimariesCode /
    /// pictureTransferCode, nil → 709; the source's unless a LUT states its output, L2). Thin wrapper over dispatchScopeKernel; non-fatal if the pipeline is nil (the
    /// CIE scope simply doesn't draw — display unaffected).
    @discardableResult
    func computeCIEGPU(
        planeW: Int, planeH: Int,
        completion: @escaping (_ hist: [UInt32], _ planeW: Int, _ planeH: Int) -> Void
    ) -> Bool {
        guard let src = scopeTexture else { return false }
        // Mode + plane bounds from the single shared source of truth (also used by the graticule).
        let bounds = CIEPlaneBounds.forMode(useUV: cieUseUV)
        // Colour S3: the matrix and the curve from the one table — the same primaries the layer's
        // colorspace was built with (`makeColorSpace`), so the scope plots the picture that is shown.
        // Colour S6, L2: the PICTURE codes — a LUT's stated output space is what the CIE plots.
        let m = ColorPrimaries.resolve(scopeCodes.primaries).rendered.rgbToXYZ.flatMap { $0.map(Float.init) }
        var params = CIEParams(width: UInt32(src.width), height: UInt32(src.height),
                               planeW: UInt32(planeW), planeH: UInt32(planeH),
                               curve: ScopeCurve(transferCode: scopeCodes.transfer).rawValue,
                               useUV: cieUseUV ? 1 : 0,
                               uMin: bounds.aMin, uMax: bounds.aMax, vMin: bounds.bMin, vMax: bounds.bMax,
                               rgbToXYZ: (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8]))
        return dispatchScopeKernel(
            pipeline: ciePipelineState, buffer: &cieHistogramBuffer, count: planeW * planeH, perfName: "cie",
            setParams: { $0.setBytes(&params, length: MemoryLayout<CIEParams>.stride, index: 1) },
            completion: { completion($0, planeW, planeH) })
    }

    #if DEBUG
    /// One line per release, on the render thread. Fires only when a scrub frame was actually the
    /// last thing on screen — a bare arrow-step or a timecode seek arms the flush but leaves
    /// `settleScrubPts` NaN, so those print nothing. Cleared as it fires: one drag, one line.
    private func reportSettleIfArmed(landedPts: Double, frameInterval: Double) {
        refreshLock.lock()
        let armed = settleArmed
        if armed { settleArmed = false }
        refreshLock.unlock()
        guard armed, ScrubProducerFlags.stats, settleScrubPts.isFinite, landedPts.isFinite else {
            if armed { settleScrubPts = .nan }
            return
        }
        let delta = landedPts - settleScrubPts
        let frames = frameInterval > 0 ? delta / frameInterval : Double.nan
        print(String(format:
            "[SETTLE] scrub frame pts=%.4f → first played frame pts=%.4f | Δ=%+.4f s = %+.2f frames"
            + " (Δt=%.4f s)", settleScrubPts, landedPts, delta, frames, frameInterval))
        settleScrubPts = .nan
    }
    #endif

    // MARK: - v210 convert cost (DEBUG only, TEMPORARY — Stage 1 measurement)

    #if DEBUG
    /// ⚠️ STAGE-1 MEASUREMENT SCAFFOLDING. `[V210]`.
    ///
    /// THE ONE THING NEITHER SPIKE CAUGHT. `avpvomeas.swift` and `libavmeas.swift` both stop at the
    /// rgba16Float offscreen — correct for "will the scopes keep up", wrong for this — so the cost
    /// of the RGB→v210 compute dispatch that every offscreen write drags behind it when DeckLink
    /// output is running has never been measured at drag rate. It matters BEFORE Stage 2, because
    /// Stage 2 deletes the overlay and with it the fallback: if the convert cannot keep up at 4K
    /// with a card running, that has to be known while there is still something to fall back to.
    ///
    /// `offered` vs `converted` is the interesting pair, not the mean. The convert is gated
    /// one-in-flight, so an offered-but-skipped frame is SDI silently dropping a scrub position —
    /// the picture moves and the wire does not. `skipped` counting up while `gpu` stays flat is
    /// back-pressure; `gpu` climbing is the dispatch itself being the cost.
    private let v210Lock = NSLock()
    private var v210Offered = 0        // guarded by deckLinkLock (incremented inside it)
    private var v210Skipped = 0        // ditto
    private var v210Samples = 0
    private var v210WallSum: Double = 0
    private var v210GpuSum: Double = 0
    private var v210GpuMax: Double = 0
    /// Guarded by `deckLinkLock` (written inside the convert's completion, under that lock).
    private var v210PtsMin: Double = .nan
    private var v210PtsMax: Double = .nan

    /// Print and reset. Called from the scrub-drag edges in `ContentView` so a drag's numbers and
    /// the interval before it can be read against each other. Silent when the card is not running.
    func debugFlushV210Stats(label: String) {
        deckLinkLock.lock()
        let offered = v210Offered, skipped = v210Skipped, active = deckLinkActive
        let ptsMin = v210PtsMin, ptsMax = v210PtsMax
        v210Offered = 0; v210Skipped = 0
        v210PtsMin = .nan; v210PtsMax = .nan
        deckLinkLock.unlock()

        v210Lock.lock()
        let n = v210Samples, wall = v210WallSum, gpu = v210GpuSum, gpuMax = v210GpuMax
        v210Samples = 0; v210WallSum = 0; v210GpuSum = 0; v210GpuMax = 0
        v210Lock.unlock()

        guard offered > 0 || n > 0 else { return }
        let size = offscreenTexture.map { "\($0.width)x\($0.height)" } ?? "—"
        print(String(format:
            "[V210] %@ src=%@ active=%@ offered=%d converted=%d skipped=%d (%.0f%%) | "
            + "gpu mean=%.2f max=%.2f ms | encode→done mean=%.2f ms | SDI frontPts %.3f→%.3f s (span %.3f)",
            label, size, active ? "yes" : "no", offered, n, skipped,
            offered > 0 ? Double(skipped) * 100 / Double(offered) : 0,
            n > 0 ? gpu * 1000 / Double(n) : .nan, gpuMax * 1000,
            n > 0 ? wall * 1000 / Double(n) : .nan,
            ptsMin, ptsMax, ptsMax - ptsMin))
    }
    #endif

    // MARK: - DeckLink output (D-real: RGB offscreen → v210 10-bit, push-on-render, pull-latest)

    /// Begin DeckLink output for a fixed output frame size. Allocates the ring of .shared staging buffers (dst v210 =
    /// rowBytes*height each, `deckLinkRingCount` of them) and arms the push convert. `frameDuration` is one card frame in
    /// seconds, for the pull's slot timeline. Called from the App (DeckLinkService) when scheduled playback starts.
    /// Idempotent.
    func beginDeckLinkOutput(width: Int, height: Int, frameDuration: Double) {
        armDeckLinkOutput(width: width, height: height, frameDuration: frameDuration)
        // From here the card's mode and the source pace this renderer, not its display (plan §4.4). Outside the lock: the
        // switch waits for a tick in flight, and a tick takes `deckLinkLock`.
        if deckLinkActiveNow { schedulePacer(reason: "DeckLink output started") }
    }

    private var deckLinkActiveNow: Bool { deckLinkLock.lock(); defer { deckLinkLock.unlock() }; return deckLinkActive }

    private func armDeckLinkOutput(width: Int, height: Int, frameDuration: Double) {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        let rowBytes = Self.v210RowBytes(width: width)
        if deckLinkOutputSize?.w != width || deckLinkOutputSize?.h != height || deckLinkStaging.count != Self.deckLinkRingCount {
            let bytes = rowBytes * height   // v210: full padded rows
            deckLinkStaging = (0..<Self.deckLinkRingCount).compactMap { _ in
                device.makeBuffer(length: bytes, options: .storageModeShared)
            }
            deckLinkOutputSize = (width, height)
            deckLinkRowBytes = rowBytes
        }
        deckLinkFrontIndex = 0
        deckLinkFrameReady = false
        deckLinkConverting = false
        deckLinkResMismatchLogged = false
        deckLinkFrontPts = .nan          // no frame on the wire yet → audio has nothing to align to
        resetDeckLinkRingLocked()
        deckLinkCardFrame = frameDuration > 0 ? frameDuration : 0
        deckLinkActive = (deckLinkStaging.count == Self.deckLinkRingCount)
    }

    /// DeckLink queue, after `beginDeckLinkOutput`, only while PAUSED: ask for one render of the current frame and
    /// wait, bounded, for its v210 convert to land, so the card's first scheduled frame carries the picture.
    /// Returns the milliseconds waited, or nil if nothing converted in time (no frame on screen yet).
    ///
    /// ⚠️ WITHOUT THIS A PAUSED SOURCE SENDS BLACK UNTIL SOMETHING RENDERS. The convert is pushed only from a render's
    /// completion, and the frame on screen was rendered before output existed (`deckLinkActive` false, convert a
    /// no-op). `beginDeckLinkOutput` clears `deckLinkFrameReady`, and a paused render loop only renders on a one-shot
    /// refresh or seek — so the card got neutral until Play (docs/BUGS.md, found in L4, 2026-10-22).
    func primeDeckLinkFrame(timeout: TimeInterval) -> Double? {
        setNeedsRefresh()
        let t0 = CACurrentMediaTime()
        while true {
            deckLinkLock.lock(); let ready = deckLinkFrameReady; deckLinkLock.unlock()
            let ms = (CACurrentMediaTime() - t0) * 1000
            if ready { return ms }
            if ms >= timeout * 1000 { return nil }
            usleep(1000)
        }
    }

    #if DEBUG
    /// The placement last converted, as "x,y w×h of sw×sh ×scale", for `FrameDump`'s DUMP_ON_PLACEMENT (pre-ship
    /// removal with it, docs/BUGS.md). nil before the first convert and after output stops.
    var deckLinkPlacementForDebug: String? {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        guard let p = deckLinkLastPlacement else { return nil }
        return "\(p.x),\(p.y) \(p.width)×\(p.height) of \(p.sourceWidth)×\(p.sourceHeight) ×" + String(format: "%.4f", p.scale)
    }
    #endif

    /// SDI scaling follow-up F1: Fit to mode or 1:1 pixels. Takes effect on the next converted frame.
    func setDeckLinkScaling(_ scaling: SDIScaling) {
        deckLinkLock.lock(); deckLinkScaling = scaling; deckLinkLock.unlock()
    }

    /// Interlaced I2: whether the source's SDI picture must keep its fields (rows 1:1). Next converted frame.
    func setDeckLinkSourceInterlaced(_ interlaced: Bool) {
        deckLinkLock.lock(); deckLinkSourceInterlaced = interlaced; deckLinkLock.unlock()
    }

    /// B5: the held picture runs on a virtual frame timeline (see `deckLinkVirtual`), or not. Each edge starts a fresh pull history.
    func setDeckLinkVirtualTimeline(_ on: Bool) {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        guard on != deckLinkVirtual else { return }
        deckLinkVirtual = on
        resetDeckLinkRingLocked()
    }

    /// B5, SDK thread, after the fill copied the held picture for slot `index`: the frame a matched-rate file would hand there. The
    /// same slot timeline as the pull (`deckLinkPullSlotLocked`): the minimum of the paced pulls' offsets. While the clock runs at
    /// 1×, one card frame per slot, from the frame handed last, unless the target has moved more than half a frame from it (plus the
    /// 1 ms band on the repeat side, 0.9.7) (a real drift, or the first pull of a Play); paused, a seek or a shuttle, the grid frame at
    /// the clock, untimed. No margin: nothing is rendered, so the content at the pull's slot time is the content to show. The
    /// decision is `VirtualTimeline` (OutputPacing), where it is tested.
    func noteDeckLinkVirtualPull(index: Int64) {
        let clockNow = clock?()
        let host = CACurrentMediaTime()
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        guard deckLinkVirtual else { return }
        let f = deckLinkCardFrame
        guard f > 0, let clock = clockNow, clock.isFinite else {
            deckLinkHandedPts = .nan; deckLinkHandedTimed = false; deckLinkHandSeq &+= 1; deckLinkLastPull = nil
            deckLinkVirtualTimeline.invalidate()
            return
        }
        let pull = deckLinkVirtualTimeline.pull(index: index, host: host, clock: clock, frame: f)
        let pts = pull.pts, timed = pull.timed
        deckLinkHandedPts = pts
        deckLinkHandedTimed = timed
        deckLinkHandedDue = .nan
        deckLinkHandSeq &+= 1
    }

    /// True for a file: the pull hands the card the frame due at its slot (see `deckLinkRingCount`). False for a live
    /// source, which keeps the newest-frame pull. Written on main by DeckLinkService with each source format.
    func setDeckLinkPullByTime(_ byTime: Bool) {
        deckLinkLock.lock(); deckLinkPullByTime = byTime; deckLinkLock.unlock()
    }

    /// A live source's allowance on SDI, in pacer ticks (`liveSlotLocked`). NDI sets 2: its pictures are taken from the network on one
    /// tick and drawn on another, so the time one becomes ready can move by two. Everything else, 1.
    func setDeckLinkLiveReadyTicks(_ ticks: Int) {
        deckLinkLock.lock(); deckLinkLiveReadyTicks = ticks; deckLinkLock.unlock()
    }

    /// Empty ring, no pull history. Called with `deckLinkLock` held.
    private func resetDeckLinkRingLocked() {
        deckLinkSlotPts = Array(repeating: .nan, count: Self.deckLinkRingCount)
        deckLinkSlotSignal = Array(repeating: .sdr709, count: Self.deckLinkRingCount)
        deckLinkSlotSeq = Array(repeating: 0, count: Self.deckLinkRingCount)
        deckLinkLiveSeq = 0
        deckLinkSlotOffsets.removeAll(keepingCapacity: true)
        deckLinkLastPull = nil
        deckLinkLastPullTimed = false
        deckLinkHandedPts = .nan
        deckLinkHandedTimed = false
        deckLinkHandedDue = .nan
        deckLinkHoldFilter = CardHoldFilter()   // a repeat still pending was never confirmed: not a hold
        deckLinkVirtualTimeline.reset()
    }

    /// The slot the next convert writes: an empty one, else the oldest. Called with `deckLinkLock` held.
    private func deckLinkWriteSlotLocked() -> Int {
        if let empty = deckLinkSlotPts.indices.first(where: { deckLinkSlotPts[$0].isNaN }) { return empty }
        return deckLinkSlotSeq.indices.min(by: { deckLinkSlotSeq[$0] < deckLinkSlotSeq[$1] }) ?? 0
    }

    /// A convert completed: its slot now holds that frame. Called with `deckLinkLock` held.
    private func publishDeckLinkSlotLocked(_ slot: Int, pts: Double, signal: OutputSignal) {
        guard slot < deckLinkSlotPts.count else { return }
        notePacerFramePublished(pts: pts)
        deckLinkSeq &+= 1
        deckLinkSlotPts[slot] = pts.isFinite ? pts : -.infinity   // a frame without a pts is never chosen by time
        deckLinkSlotSignal[slot] = signal
        deckLinkSlotSeq[slot] = deckLinkSeq
    }

    /// Display link thread, while output runs: the tick interval, for the pull margin.
    private func noteDeckLinkTick(_ now: Double) {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        guard deckLinkActive else { deckLinkLastTick = 0; return }
        if deckLinkLastTick > 0, case let dt = now - deckLinkLastTick, dt > 0.002, dt < 0.05 {
            deckLinkTickIntervals.append(dt)
            if deckLinkTickIntervals.count > 32 { deckLinkTickIntervals.removeFirst() }
        }
        deckLinkLastTick = now
    }

    /// How long before a slot's time its frame must have been due: one display tick (the frame renders on the first
    /// tick after it is due) plus 10 ms for the render and the convert. Measured on the LG at 120 Hz: a frame reached
    /// the front 0.5–10.9 ms after it was due, so 18.3 ms leaves 7.4 ms. 1/60 s is assumed until ticks are seen.
    private var deckLinkPullMarginLocked: Double {
        let sorted = deckLinkTickIntervals.sorted()
        let tick = sorted.isEmpty ? 1.0 / 60 : sorted[sorted.count / 2]
        return tick + 0.010
    }

    /// Clear the one-in-flight gate; if output has stopped meanwhile, release the scaler now that nothing reads it
    /// (F5). Every path that ends a convert comes through here. Called with `deckLinkLock` held.
    private func endDeckLinkConvertLocked() {
        deckLinkConverting = false
        if !deckLinkActive { releaseDeckLinkScalerLocked(when: "after the last convert") }
    }

    /// F5: drop the scaler's intermediate and taps (up to ~199 MB, 6144×3240 into 2160p) and say what the Metal device
    /// holds before and after. A command buffer still in flight retains what it encoded, so this only ends OUR hold.
    /// Called with `deckLinkLock` held, and only when no convert is in flight.
    private func releaseDeckLinkScalerLocked(when: String) {
        // No local strong reference may outlive the nil below, or `after` is read while the scaler is still alive:
        // the one read here ends with its scope.
        let bytes: Int, w: Int, h: Int
        do {
            guard let held = deckLinkScaler else { return }
            (bytes, w, h) = (held.allocatedBytes, held.placement.sourceWidth, held.placement.height)
        }
        let before = device.currentAllocatedSize
        deckLinkScaler = nil
        let after = device.currentAllocatedSize
        print(String(format: "DeckLink: SDI scaler released %@ — %.1f MB (%d×%d intermediate + taps); Metal device "
                             + "allocated %.1f → %.1f MB", when, Double(bytes) / 1e6, w, h,
                     Double(before) / 1e6, Double(after) / 1e6))
    }

    /// The staged frames describe a source that has gone: nothing may reach the card or anchor its audio until a new frame
    /// is converted. `clearToBlack` does not touch this ring. The buffers and the armed convert stay, so the next frame
    /// goes straight out (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §0, item 2).
    func dropDeckLinkFrames() {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        deckLinkFrameReady = false
        deckLinkFrontPts = .nan
        resetDeckLinkRingLocked()
    }

    /// Stop DeckLink output: disarm the convert and release the staging buffers, and the scaler's (F5) — now, or when
    /// the convert in flight completes.
    func stopDeckLinkOutput() {
        deckLinkLock.lock()
        deckLinkActive = false
        if !deckLinkConverting { releaseDeckLinkScalerLocked(when: "at output stop") }
        deckLinkFrameReady = false
        deckLinkStaging = []
        deckLinkOutputSize = nil
        deckLinkRowBytes = 0
        deckLinkFrontPts = .nan
        resetDeckLinkRingLocked()
        let wasMismatched = deckLinkResMismatchLogged
        deckLinkResMismatchLogged = false
        let hadPlacement = deckLinkLastPlacement != nil
        deckLinkLastPlacement = nil
        deckLinkLock.unlock()
        if hadPlacement { DispatchQueue.main.async { self.onDeckLinkPlacement?(nil) } }
        // A re-establish at a NEW mode goes stop → start, and the mismatch it is fixing would
        // otherwise still be on screen afterwards: the restart clears the latch, so the match path
        // never fires and never takes the warning down. Clear it here, where the output the warning
        // was about genuinely ends.
        if wasMismatched { DispatchQueue.main.async { self.onDeckLinkRasterMismatch?(nil) } }
        // Output is over: the window's display paces it again. Async on `linkQueue` like the start, so no caller waits.
        linkQueue.async { [weak self] in self?.stopPacerOnQueue(reason: "DeckLink output stopped") }
    }

    /// PUSH: convert the just-completed offscreen → v210 into the BACK staging buffer, then (on GPU
    /// completion) swap it to FRONT. Driven from the render completion handler. One-in-flight gated
    /// so converts never pile up; no-op when DeckLink output isn't active. Native-res guard: if the
    /// offscreen dims ≠ output dims, skip (mark not-ready) + log once — scaling is a later stage.
    private func pushDeckLinkConvert(sourcePts: Double) {
        deckLinkLock.lock()
        #if DEBUG
        // [V210] — the cost neither scrub spike measured. Both harnesses stopped at the
        // rgba16Float offscreen, which is the right boundary for the SCOPES question and the wrong
        // one for this: during a drag the offscreen is written at drag rate, and every write drags
        // a full-raster RGB→v210 compute dispatch behind it. Counted here, before the gate, so a
        // convert DROPPED by the one-in-flight latch is visible as itself rather than as a missing
        // sample — on 4K that drop is the mechanism that would keep SDI behind the picture.
        if deckLinkActive {
            v210Offered += 1
            if deckLinkConverting { v210Skipped += 1 }
        }
        #endif
        guard deckLinkActive, !deckLinkConverting, deckLinkStaging.count == Self.deckLinkRingCount,
              let outSize = deckLinkOutputSize else { deckLinkLock.unlock(); return }
        let backIndex = deckLinkWriteSlotLocked()
        let back = deckLinkStaging[backIndex]
        deckLinkSlotPts[backIndex] = .nan   // being written: no pull may choose it
        deckLinkConverting = true
        deckLinkLock.unlock()

        guard let pipeline = deckLinkPipelineState, let readable = readableOffscreen() else {
            deckLinkLock.lock(); endDeckLinkConvertLocked(); deckLinkLock.unlock(); return
        }
        let src = readable.texture
        // SDI scaling (§6.11, *SDI scaling*): where this frame's picture sits in the output. A source that IS the mode
        // is native and takes the pre-existing kernel below, untouched; anything else is placed 1:1 or scaled to fit
        // (D3, D4), with video black around it. Placed from the frame's own size, so a raster that changes under a
        // running mode (an ABR rung) is placed at once, not refused.
        // Under Fit to mode (F1) a picture is scaled up or down to meet the mode's sides; under 1:1 pixels, as before.
        deckLinkLock.lock()
        let pixelAspect = deckLinkPixelAspect
        // I2: an interlaced picture is never resampled vertically, so each output row is one of its own field's rows.
        let placement = SDIPlacement.fit(sourceWidth: src.width, sourceHeight: src.height, pixelAspect: pixelAspect,
                                         outputWidth: outSize.w, outputHeight: outSize.h, scaling: deckLinkScaling,
                                         interlaced: deckLinkSourceInterlaced)
        let placementChanged = placement != deckLinkLastPlacement
        deckLinkLastPlacement = placement
        deckLinkLock.unlock()
        if placementChanged {
            print("DeckLink: SDI \(outSize.w)×\(outSize.h) · \(placement.summary)"
                + (placement.pixelAspectDeclared ? "" : " (pixel aspect not declared — square assumed)"))
            DispatchQueue.main.async { self.onDeckLinkPlacement?(placement) }
        }
        if !placement.isNative {
            pushDeckLinkPlacedConvert(readable: readable, placement: placement, back: back, backIndex: backIndex,
                                      outSize: outSize, sourcePts: sourcePts)
            return
        }
        reportDeckLinkRasterMatch()

        guard let cmd = deckLinkCommandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            deckLinkLock.lock(); endDeckLinkConvertLocked(); deckLinkLock.unlock(); return
        }
        #if DEBUG
        let v210EncodeStart = CACurrentMediaTime()
        #endif
        // Matrix selected by the picture's matrix code ONLY (never from primaries). Colour S6, L2: the PICTURE codes,
        // so a LUT stated as 2020 is encoded with 2020's kr/kb. Colour S7 (D1): the codes THIS frame was rendered
        // under, carried with it from the render thread, not the main thread's current ones read here on a Metal
        // completion thread; and D4's P3 → 2020 conversion when its signal asks for it.
        let frameOutput = readable.output
        var params = makeV210Params(srcWidth: src.width, srcHeight: src.height, dstWidth: outSize.w, dstHeight: outSize.h,
                                    rowBytes: deckLinkRowBytes, chroma: readable.chroma, output: frameOutput)
        enc.setComputePipelineState(pipeline)
        enc.setTexture(src, index: 0)
        enc.setBuffer(back, offset: 0, index: 0)
        enc.setBytes(&params, length: MemoryLayout<RGBToV210Params>.stride, index: 1)
        // One thread per OUTPUT 6-pixel GROUP: grid ceil(dstWidth/6) × dstHeight.
        let tpg = MTLSize(width: 16, height: 16, depth: 1)
        let tgs = MTLSize(width: (((outSize.w + 5) / 6) + 15) / 16, height: (outSize.h + 15) / 16, depth: 1)
        enc.dispatchThreadgroups(tgs, threadsPerThreadgroup: tpg)
        enc.endEncoding()

        cmd.addCompletedHandler { [weak self] cb in
            guard let self else { return }
            #if DEBUG
            // Forced-late-swap switch, msN mode (docs/CARD_PULL_MARGIN.md §9.2): this frame reaches the ring N ms late.
            if Self.lateSwapArmed, let delay = self.lateSwapPublishDelay(pts: sourcePts) { Thread.sleep(forTimeInterval: delay) }
            #endif
            #if DEBUG
            // Wall time covers encode → GPU done, i.e. what the convert costs the pipeline; `gpu`
            // is the dispatch alone. The two differ by queue wait, which is the number that grows
            // when a drag outruns the card.
            self.v210Lock.lock()
            self.v210WallSum += CACurrentMediaTime() - v210EncodeStart
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            if gpu >= 0 { self.v210GpuSum += gpu; self.v210GpuMax = max(self.v210GpuMax, gpu) }
            self.v210Samples += 1
            self.v210Lock.unlock()
            #endif
            self.deckLinkLock.lock()
            // The back buffer is now a COMPLETE frame → make it the front; clear the gate. The frame's
            // SOURCE pts is published in the SAME critical section as the pixels it belongs to, so the
            // audio callback can never pair a source time with the wrong frame (D4b-2).
            self.deckLinkFrontIndex = backIndex
            let swapHost = CACurrentMediaTime()
            self.deckLinkSlotPublishHost[backIndex] = swapHost   // every configuration: `liveSlotLocked` reads it
            #if DEBUG
            self.deckLinkFrontSwapHost = swapHost
            #endif
            if Self.pacerLeadEnabled {   // C+, every configuration: the slot's publish host and its tick's x
                self.notePacerLeadPublishLocked(slot: backIndex, pts: sourcePts, host: swapHost)
            }
            self.deckLinkFrontPts = sourcePts
            self.deckLinkFrontSignal = frameOutput.signal
            self.publishDeckLinkSlotLocked(backIndex, pts: sourcePts, signal: frameOutput.signal)
            #if DEBUG
            // The SOURCE time the card is now being fed. Tracked as a span so the `[V210]` line can
            // say whether SDI actually swept the dragged range — "converts happened" and "the wire
            // followed the drag" are different claims, and only the second one is the behaviour
            // change Stage 1 is meant to demonstrate.
            if sourcePts.isFinite {
                self.v210PtsMin = self.v210PtsMin.isFinite ? min(self.v210PtsMin, sourcePts) : sourcePts
                self.v210PtsMax = self.v210PtsMax.isFinite ? max(self.v210PtsMax, sourcePts) : sourcePts
            }
            #endif
            self.deckLinkFrameReady = true
            self.endDeckLinkConvertLocked()
            self.deckLinkLock.unlock()
            #if DEBUG
            if Self.cadenceLog { print(String(format: "[CADENCE-SWAP] host %.6f pts %.6f", swapHost, sourcePts)) }
            if CardPullPhaseLog.enabled {   // card-pull measurement: the publish, after the lock, beside [CADENCE-SWAP]
                var r = CardPullPhaseLog.Record(kind: .publish)
                r.owner = ObjectIdentifier(self).hashValue; r.host = swapHost; r.a = sourcePts
                CardPullPhaseLog.shared.append(r)
            }
            #endif
        }
        cmd.commit()
    }

    /// SDI scaling (§6.11, *SDI scaling*): convert a frame whose raster is not the mode's. Unscaled → one dispatch of
    /// `rgbToV210Placed`; scaled → `sdiResampleVertical` into the intermediate, then `rgbToV210Scaled`. Every output
    /// pixel is written (the picture, or video black around it, D5), so the staging buffer holds a whole frame. The
    /// completion publishes the frame exactly as the native path does. Called with the one-in-flight gate held.
    private func pushDeckLinkPlacedConvert(readable: (texture: MTLTexture, chroma: ChromaSubsampling?, output: FrameOutputState),
                                           placement: SDIPlacement, back: MTLBuffer, backIndex: Int,
                                           outSize: (w: Int, h: Int), sourcePts: Double) {
        let src = readable.texture
        func release(_ why: String) {
            deckLinkLock.lock()
            deckLinkFrameReady = false
            endDeckLinkConvertLocked()
            let alreadyLogged = deckLinkResMismatchLogged
            deckLinkResMismatchLogged = true
            deckLinkLock.unlock()
            if !alreadyLogged {
                print("DeckLink D-real: ⚠️ \(why) — holding neutral")
                let message = "source \(src.width)x\(src.height) cannot be placed in output \(outSize.w)x\(outSize.h) — no picture"
                DispatchQueue.main.async { self.onDeckLinkRasterMismatch?(message) }
            }
        }
        guard let placedPipeline = deckLinkPlacedPipelineState, let verticalPipeline = deckLinkVerticalPipelineState,
              let scaledPipeline = deckLinkScaledPipelineState else {
            release("the SDI placement pipelines did not build"); return
        }
        var params = makeV210Params(srcWidth: src.width, srcHeight: src.height, dstWidth: outSize.w, dstHeight: outSize.h,
                                    rowBytes: deckLinkRowBytes, chroma: readable.chroma, output: readable.output)
        params.picX = UInt32(placement.x); params.picY = UInt32(placement.y)
        params.picW = UInt32(placement.width); params.picH = UInt32(placement.height)

        var scaler: DeckLinkScaler?
        if !placement.isUnscaled {
            if deckLinkScaler?.placement != placement {
                deckLinkScaler = DeckLinkScaler(device: device, placement: placement)
            }
            guard let sc = deckLinkScaler else { release("the SDI scaler's buffers could not be allocated"); return }
            scaler = sc
            params.tapsH = UInt32(sc.tapsH); params.tapsC = UInt32(sc.tapsC); params.tapsV = UInt32(sc.tapsV)
        }
        reportDeckLinkRasterMatch()

        guard let cmd = deckLinkCommandQueue.makeCommandBuffer() else {
            deckLinkLock.lock(); endDeckLinkConvertLocked(); deckLinkLock.unlock(); return
        }
        #if DEBUG
        let v210EncodeStart = CACurrentMediaTime()
        #endif
        let tpg = MTLSize(width: 16, height: 16, depth: 1)
        let groupGrid = MTLSize(width: (((outSize.w + 5) / 6) + 15) / 16, height: (outSize.h + 15) / 16, depth: 1)
        if let sc = scaler, let vEnc = cmd.makeComputeCommandEncoder() {
            // Two encoders: the second reads what the first wrote (Metal orders them; the texture is hazard-tracked).
            vEnc.setComputePipelineState(verticalPipeline)
            vEnc.setTexture(src, index: 0)
            vEnc.setTexture(sc.intermediate, index: 1)
            vEnc.setBytes(&params, length: MemoryLayout<RGBToV210Params>.stride, index: 0)
            vEnc.setBuffer(sc.indicesV, offset: 0, index: 1)
            vEnc.setBuffer(sc.weightsV, offset: 0, index: 2)
            vEnc.dispatchThreadgroups(MTLSize(width: (src.width + 15) / 16, height: (placement.height + 15) / 16, depth: 1),
                                      threadsPerThreadgroup: tpg)
            vEnc.endEncoding()
        }
        guard let enc = cmd.makeComputeCommandEncoder() else {
            deckLinkLock.lock(); endDeckLinkConvertLocked(); deckLinkLock.unlock(); return
        }
        if let sc = scaler {
            enc.setComputePipelineState(scaledPipeline)
            enc.setTexture(sc.intermediate, index: 0)
            enc.setBuffer(back, offset: 0, index: 0)
            enc.setBytes(&params, length: MemoryLayout<RGBToV210Params>.stride, index: 1)
            enc.setBuffer(sc.indicesH, offset: 0, index: 2)
            enc.setBuffer(sc.weightsH, offset: 0, index: 3)
            enc.setBuffer(sc.indicesC, offset: 0, index: 4)
            enc.setBuffer(sc.weightsC, offset: 0, index: 5)
            enc.dispatchThreadgroups(groupGrid, threadsPerThreadgroup: tpg)
        } else {
            enc.setComputePipelineState(placedPipeline)
            enc.setTexture(src, index: 0)
            enc.setBuffer(back, offset: 0, index: 0)
            enc.setBytes(&params, length: MemoryLayout<RGBToV210Params>.stride, index: 1)
            enc.dispatchThreadgroups(groupGrid, threadsPerThreadgroup: tpg)
        }
        enc.endEncoding()

        let frameOutput = readable.output
        cmd.addCompletedHandler { [weak self] cb in
            guard let self else { return }
            #if DEBUG
            // Forced-late-swap switch, msN mode (docs/CARD_PULL_MARGIN.md §9.2): this frame reaches the ring N ms late.
            if Self.lateSwapArmed, let delay = self.lateSwapPublishDelay(pts: sourcePts) { Thread.sleep(forTimeInterval: delay) }
            #endif
            #if DEBUG
            self.v210Lock.lock()
            self.v210WallSum += CACurrentMediaTime() - v210EncodeStart
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            if gpu >= 0 { self.v210GpuSum += gpu; self.v210GpuMax = max(self.v210GpuMax, gpu) }
            self.v210Samples += 1
            self.v210Lock.unlock()
            #endif
            // The same publication as the native path: pixels, source pts and signal in one critical section.
            self.deckLinkLock.lock()
            self.deckLinkFrontIndex = backIndex
            let swapHost = CACurrentMediaTime()
            self.deckLinkSlotPublishHost[backIndex] = swapHost   // every configuration: `liveSlotLocked` reads it
            #if DEBUG
            self.deckLinkFrontSwapHost = swapHost
            #endif
            if Self.pacerLeadEnabled {   // C+, every configuration: the slot's publish host and its tick's x
                self.notePacerLeadPublishLocked(slot: backIndex, pts: sourcePts, host: swapHost)
            }
            self.deckLinkFrontPts = sourcePts
            self.deckLinkFrontSignal = frameOutput.signal
            self.publishDeckLinkSlotLocked(backIndex, pts: sourcePts, signal: frameOutput.signal)
            #if DEBUG
            if sourcePts.isFinite {
                self.v210PtsMin = self.v210PtsMin.isFinite ? min(self.v210PtsMin, sourcePts) : sourcePts
                self.v210PtsMax = self.v210PtsMax.isFinite ? max(self.v210PtsMax, sourcePts) : sourcePts
            }
            #endif
            self.deckLinkFrameReady = true
            self.endDeckLinkConvertLocked()
            self.deckLinkLock.unlock()
            #if DEBUG
            if Self.cadenceLog { print(String(format: "[CADENCE-SWAP] host %.6f pts %.6f", swapHost, sourcePts)) }
            if CardPullPhaseLog.enabled {   // card-pull measurement: the publish, after the lock, beside [CADENCE-SWAP]
                var r = CardPullPhaseLog.Record(kind: .publish)
                r.owner = ObjectIdentifier(self).hashValue; r.host = swapHost; r.a = sourcePts
                CardPullPhaseLog.shared.append(r)
            }
            #endif
        }
        cmd.commit()
    }

    /// D4b-2 (SDK audio-callback thread): the SOURCE time of the frame currently in the FRONT v210
    /// staging buffer — the frame the card is being fed. NaN when no converted frame is ready (output
    /// just started, no file loaded, or a resolution mismatch is holding neutral), which the audio path
    /// reads as "nothing to align to" and answers with silence. Same lock as the staging buffers, so
    /// this time and those pixels are always the same frame.
    /// Stage 1c (SDK thread, after each fill; docs/CARD_CLOCK_FINDINGS.md §10.22): the frame last handed, whether its pull was timed,
    /// whether this source pulls by time (a file), and the count of frames handed, all under the staging lock, so they are one pull's.
    /// C6 (§10.23): also the pull's due time (NaN unless timed) and the source's frame duration (0 when not known), so the bridge can
    /// place a file whose rate differs from the output's on the picture's own line.
    func currentDeckLinkHanded(pts: UnsafeMutablePointer<Double>, timed: UnsafeMutablePointer<ObjCBool>,
                               byTime: UnsafeMutablePointer<ObjCBool>, handSeq: UnsafeMutablePointer<UInt64>,
                               due: UnsafeMutablePointer<Double>, sourceFrame: UnsafeMutablePointer<Double>) {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        if deckLinkVirtual {   // B5: the virtual frame timeline, a matched-rate file's
            pts.pointee = deckLinkHandedPts
            timed.pointee = ObjCBool(deckLinkHandedTimed)
            byTime.pointee = true
            handSeq.pointee = deckLinkHandSeq
            due.pointee = .nan
            sourceFrame.pointee = deckLinkCardFrame
            return
        }
        pts.pointee = deckLinkFrameReady ? deckLinkHandedPts : .nan
        timed.pointee = ObjCBool(deckLinkHandedTimed)
        byTime.pointee = ObjCBool(deckLinkPullByTime)
        handSeq.pointee = deckLinkHandSeq
        due.pointee = deckLinkHandedTimed ? deckLinkHandedDue : .nan
        sourceFrame.pointee = deckLinkSourceFrame
    }

    func currentDeckLinkSourcePts() -> Double {
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        if deckLinkVirtual { return deckLinkHandedPts }   // B5
        guard deckLinkFrameReady else { return .nan }
        // The frame last handed to the card is the one on the wire (since 2026-10-26 it can be older than the front).
        return deckLinkHandedPts.isFinite ? deckLinkHandedPts : deckLinkFrontPts
    }

    /// Take the mismatch warning down, once, when the raster starts matching again. Reads and
    /// clears the same latch the mismatch branch sets, under the same lock.
    private func reportDeckLinkRasterMatch() {
        deckLinkLock.lock()
        let wasMismatched = deckLinkResMismatchLogged
        deckLinkResMismatchLogged = false
        deckLinkLock.unlock()
        guard wasMismatched else { return }
        print("DeckLink D-real: source raster now matches the output — picture restored")
        DispatchQueue.main.async { self.onDeckLinkRasterMismatch?(nil) }
    }

    /// PULL (DeckLink callback thread): memcpy a converted frame from the ring into the DeckLink v210 frame pointer,
    /// respecting rowBytes, for scheduled frame `index`. Returns nil if no converted frame is ready yet or dims don't
    /// match (caller fills neutral). The ONLY work on the callback thread — NO GPU wait. The lock is held across the
    /// memcpy, and a slot is marked empty under the lock before a convert writes it, so the copy is tear-free.
    ///
    /// WHICH FRAME (see `deckLinkRingCount`): while a file plays, the newest frame due at least the pull margin before
    /// this slot's time on the source clock, never one older than the frame handed last; paused, a live source, or with
    /// no frame to serve that, the newest frame, as before 2026-10-26.
    ///
    /// Colour S7 (D1): returns the frame's own output signal, read under the same lock as its pixels.
    func copyLatestDeckLinkFrame(into dst: UnsafeMutableRawPointer, rowBytes: Int, width: Int, height: Int,
                                 index: Int64) -> OutputSignal? {
        let clockNow = clock?()            // before the lock: a clock takes its own
        let host = CACurrentMediaTime()
        deckLinkLock.lock(); defer { deckLinkLock.unlock() }
        guard deckLinkFrameReady, deckLinkStaging.count == Self.deckLinkRingCount,
              let outSize = deckLinkOutputSize, outSize.w == width, outSize.h == height else { return nil }
        let slot = deckLinkPullSlotLocked(index: index, host: host, clock: clockNow)
        let srcRowBytes = deckLinkRowBytes   // v210 stride (matches the frame's; equal for 48-multiple widths)
        let srcPtr = deckLinkStaging[slot].contents()
        if rowBytes == srcRowBytes {
            memcpy(dst, srcPtr, srcRowBytes * height)
        } else {
            for y in 0..<height {
                memcpy(dst.advanced(by: y * rowBytes), srcPtr.advanced(by: y * srcRowBytes), srcRowBytes)
            }
        }
        let pts = deckLinkSlotPts[slot]
        // Export Diagnostics (`PlaybackCounters`, every build): a timed pull after a timed pull that handed the same frame again, at a
        // matched rate, past the opening frames after a transport event, and confirmed by a later newer frame (`CardHoldFilter`).
        let matchedRate = deckLinkSourceFrame > 0 && abs(deckLinkSourceFrame - deckLinkCardFrame) < deckLinkCardFrame * 1e-4
        let confirmedHolds = deckLinkHoldFilter.pull(host: host, timed: deckLinkPullTimedNow, pts: pts.isFinite ? pts : .nan,
                                                     matched: matchedRate)
        if confirmedHolds > 0 { PlaybackCounters.addCardHoldsWhilePlaying(confirmedHolds) }
        if Self.pacerLeadEnabled { notePacerLeadPullLocked(slot: slot, host: host, handed: pts, previous: deckLinkHandedPts) }
        deckLinkHandedPts = pts.isFinite ? pts : .nan
        deckLinkHandedTimed = deckLinkPullTimedNow
        deckLinkHandedDue = deckLinkPullTimedNow ? deckLinkPullDueNow : .nan
        deckLinkHandSeq &+= 1
        #if DEBUG
        if CardPullPhaseLog.enabled { notePullPhaseLocked(index: index, host: host, clock: clockNow) }
        #endif
        return deckLinkSlotSignal[slot]
    }

    #if DEBUG
    // MARK: - Card-pull measurement build (docs/CARD_PULL_MARGIN.md, *Measurement build*). DEBUG, behind its switches only.

    /// The fill callback, `deckLinkLock` held, after the pull: copy what it did into one record. Reads only; formats nothing.
    /// The target is read back from `deckLinkPullDueNow`, which a timed pull sets to its target plus its 2 ms hysteresis
    /// (`deckLinkPullSlotLocked`); the pull itself is not touched.
    private func notePullPhaseLocked(index: Int64, host: Double, clock: Double?) {
        var r = CardPullPhaseLog.Record(kind: .pull)
        r.owner = ObjectIdentifier(self).hashValue
        r.index = index
        r.host = host
        r.a = clock ?? .nan
        r.b = deckLinkHandedPts
        r.c = deckLinkPullTimedNow ? deckLinkPullDueNow - 0.002 : .nan
        r.d = deckLinkPullMarginLocked
        r.e = deckLinkCardFrame
        r.f = deckLinkSourceFrame
        r.g = deckLinkFrontPts
        let p = deckLinkSlotPts, q = deckLinkSlotPublishHost
        if p.count == 4, q.count == 4 {
            r.ring = (p[0], p[1], p[2], p[3])
            r.ringHost = (q[0], q[1], q[2], q[3])
        }
        r.flag = deckLinkPullTimedNow
        CardPullPhaseLog.shared.append(r)
    }

    /// Forced-late-swap switch, ticks mode (§9.2). The tick thread, `queueLock` held, only while output's pacer ticks. Returns the
    /// selection's limit: `selectNow`, or just below a withheld frame's pts while it is withheld. An entry fires at the first new
    /// frame at or past its time while playing at 1× (the clock moved forward by under 0.1 s since the tick before); entries already
    /// passed by then (a seek, a wrap, a Play from further on) fire together as one, and the line names the latest.
    private func lateSwapLimitLocked(selectNow: Double, previous: Double) -> Double {
        if var hold = lateSwapHold {
            if hold.ticksLeft > 0 {
                hold.ticksLeft -= 1
                lateSwapHold = hold
                return min(selectNow, hold.pts - 1e-6)
            }
            lateSwapHold = nil
            return selectNow
        }
        guard let first = lateSwapTickEntries.first, isPausedProvider?() != true,
              previous.isFinite, selectNow > previous, selectNow - previous < 0.1 else { return selectNow }
        var candidate = Double.nan
        for frame in frameQueue { if frame.pts <= selectNow { candidate = frame.pts } else { break } }
        guard candidate.isFinite, candidate >= first.at else { return selectNow }
        var fired = first
        var passed = 0
        while let e = lateSwapTickEntries.first, candidate >= e.at { fired = e; lateSwapTickEntries.removeFirst(); passed += 1 }
        guard case .ticks(let n) = fired.mode else { return selectNow }
        lateSwapHold = (candidate, n - 1)
        let clock = selectNow, at = fired.at, skipped = passed - 1
        DispatchQueue.global(qos: .utility).async {
            print(String(format: "[LATE-SWAP-TEST] pts %.6f held %d tick(s) at clock %.6f · entry %.3f s", candidate, n, clock, at)
                + (skipped > 0 ? " · \(skipped) earlier entr\(skipped == 1 ? "y" : "ies") passed with it" : ""))
        }
        return min(selectNow, candidate - 1e-6)
    }

    /// Forced-late-swap switch, msN mode (§9.2). The convert's completion, before the publish: the delay to apply to this frame,
    /// or nil. Fires at the first frame at or past an entry's time while the file is not paused; passed entries fire with it.
    private func lateSwapPublishDelay(pts: Double) -> Double? {
        guard pts.isFinite, isPausedProvider?() != true else { return nil }
        lateSwapPublishLock.lock()
        var fired: LateSwapEntry?
        var passed = 0
        while let e = lateSwapPublishEntries.first, pts >= e.at { fired = e; lateSwapPublishEntries.removeFirst(); passed += 1 }
        lateSwapPublishLock.unlock()
        guard let fired, case .publishDelay(let delay) = fired.mode else { return nil }
        let at = fired.at, skipped = passed - 1
        DispatchQueue.global(qos: .utility).async {
            print(String(format: "[LATE-SWAP-TEST] pts %.6f publish delayed %.1f ms · entry %.3f s", pts, delay * 1000, at)
                + (skipped > 0 ? " · \(skipped) earlier entr\(skipped == 1 ? "y" : "ies") passed with it" : ""))
        }
        return delay
    }
    #endif

    /// The test switch's shift of the timed pull's target (`deckLinkSlipPending`); 0 outside DEBUG. Called with `deckLinkLock` held.
    private func deckLinkSlipShiftLocked(clock: Double, index: Int64) -> Double {
        #if DEBUG
        if let k = deckLinkSlipPending.firstIndex(where: { clock >= $0.at }) {
            let slip = deckLinkSlipPending.remove(at: k)
            deckLinkSlipShift += slip.frames * deckLinkCardFrame
            print(String(format: "[SLIP-TEST] pull target moved %+.0f card frame(s) at clock %.6f (slot %lld)", slip.frames, clock, index))
        }
        return deckLinkSlipShift
        #else
        return 0
        #endif
    }

    /// A live source: each converted picture gets its own slot, in convert order, as a file's do. Nothing new is waiting: the
    /// picture last handed goes again, and from then on one is always waiting. One is dropped only when the oldest waiting picture has
    /// waited more than a card frame and a band. The band is one pacer tick (pictures become ready in tick steps, so their ready
    /// time can move by one; NDI, two: `setDeckLinkLiveReadyTicks`) and 2 ms for the callback's own unevenness. A source at another
    /// rate than the card's (30 on 59.94, 25 on 24) keeps the newest. Within 1% counts as the card's rate: a session keeps its first
    /// measured rate, which can be a little off (HLS 59.94 read 59.908), and 60 on 59.94 only drops one in a thousand.
    private func liveSlotLocked(newest: Int, host: Double) -> Int {
        let f = deckLinkCardFrame
        if f <= 0 || (deckLinkSourceFrame > 0 && abs(deckLinkSourceFrame - f) >= f * 1e-2) || deckLinkLiveSeq == 0 {
            deckLinkLiveSeq = deckLinkSlotSeq[newest]; return newest
        }
        var waiting = deckLinkSlotPts.indices.filter { !deckLinkSlotPts[$0].isNaN && deckLinkSlotSeq[$0] > deckLinkLiveSeq }
            .sorted { deckLinkSlotSeq[$0] < deckLinkSlotSeq[$1] }
        // The same picture converted again (a redraw) is not a new one.
        while waiting.count > 1, deckLinkSlotPts[waiting[0]] == deckLinkHandedPts { waiting.removeFirst() }
        guard !waiting.isEmpty else {
            if let held = deckLinkSlotPts.indices.first(where: { deckLinkSlotSeq[$0] == deckLinkLiveSeq && !deckLinkSlotPts[$0].isNaN }) { return held }
            return newest
        }
        let ticks = deckLinkTickIntervals.sorted()
        let tick = ticks.isEmpty ? f / 2 : min(ticks[ticks.count / 2], f / 2)
        // At 50 and 59.94 a tick is half a frame, and one is enough there (NDI 59.94, measured).
        let band = tick * (tick < f * 0.4 ? Double(deckLinkLiveReadyTicks) : 1) + 0.002
        while waiting.count > 1, host - deckLinkSlotPublishHost[waiting[0]] > f + band { waiting.removeFirst() }
        deckLinkLiveSeq = deckLinkSlotSeq[waiting[0]]
        return waiting[0]
    }

    /// The ring slot to hand over for scheduled frame `index`. Called with `deckLinkLock` held.
    private func deckLinkPullSlotLocked(index: Int64, host: Double, clock: Double?) -> Int {
        deckLinkPullTimedNow = false   // Stage 1c: true only on the timed branch below
        deckLinkPullDueNow = .nan
        let newest = deckLinkFrontIndex
        guard deckLinkPullByTime, deckLinkCardFrame > 0, let clock, clock.isFinite else {
            deckLinkLastPull = nil
            return deckLinkPullByTime ? newest : liveSlotLocked(newest: newest, host: host)
        }
        // The slot timeline: the earliest recent pull, carried forward a card frame per slot. Kept while paused, so it
        // is settled by the time Play is pressed.
        // Only a PACED pull (more than half a card frame after the one before) is recorded. The preroll's pulls (slots 0–3)
        // and a catch-up burst come within ~1.5 ms of each other, so their offsets sit up to ~3 frames low; in the window
        // they set its minimum until they leave it at slot 67, when the target jumped that much later at once and the
        // pull skipped a frame (61 of 100 output starts at 23.976, 20 of 100 at 59.94; CARD_CLOCK_FINDINGS.md §10.23,
        // item 5). With no paced pull yet, the pull's own offset stands in, as before.
        let slotBase = Double(index) * deckLinkCardFrame
        let paced = deckLinkLastPull.map { host - $0.host > deckLinkCardFrame / 2 } ?? false
        if paced {
            deckLinkSlotOffsets.append(host - slotBase)
            if deckLinkSlotOffsets.count > 64 { deckLinkSlotOffsets.removeFirst() }
        }
        let slotHost = slotBase + (deckLinkSlotOffsets.min() ?? (host - slotBase))
        let last = deckLinkLastPull
        deckLinkLastPull = (host, clock)
        guard let last else { return newest }
        let dc = clock - last.clock, dh = host - last.host
        let handed = deckLinkHandedPts
        let pts = deckLinkSlotPts
        // Paused, or a pause landing (after a timed pull, the clock ran slower than real time): the frame on screen, as
        // before, but reached one frame per pull from the frame handed last, so a pause neither holds nor skips.
        let wasTimed = deckLinkLastPullTimed
        deckLinkLastPullTimed = false
        if abs(dc) < 1e-4 || (wasTimed && dc < dh - 0.002) {
            guard handed.isFinite, pts[newest] > handed else { return newest }
            var next = newest
            for k in pts.indices where pts[k].isFinite && pts[k] > handed && pts[k] < pts[next] { next = k }
            return next
        }
        // Timed only while the clock runs no faster than real time since the last pull: Play, including the pull on
        // which it started from a pause. A step, a seek, a loop's wrap or a fast shuttle: the newest frame, as before;
        // the next timed pull picks up from the frame handed then.
        guard dc > 0, dc <= dh + 0.002 else { return newest }
        deckLinkLastPullTimed = true
        deckLinkPullTimedNow = true
        let target = clock - (host - slotHost) - deckLinkPullMarginLocked + deckLinkSlipShiftLocked(clock: clock, index: index)
        let hysteresis = 0.002
        deckLinkPullDueNow = target + hysteresis   // C6: a frame one past the one handed last is taken up to here
        // The band of the one-new-frame-per-pull rule below. At a rate mismatch (C6), the 2 ms above: frames repeat by design there, and
        // the bridge's line is built on that due time. At a MATCHED rate, half a card frame: a matched file advances exactly one frame
        // per slot, so only a real drift of the clock against the card of more than half a frame may move the choice. With 2 ms, a
        // session whose phase put the next frame's due time near the band's edge (the margin, a display tick + 10 ms, is ~1.65 ms over
        // a 59.94 frame at 120 Hz) held one frame whenever a pull wobbled past it: 6 of 101 restarts at 59.94, gate on and off
        // (docs/CARD_CLOCK_FINDINGS.md §10.30).
        let matched = deckLinkSourceFrame > 0 && abs(deckLinkSourceFrame - deckLinkCardFrame) < deckLinkCardFrame * 1e-4
        let band = matched ? deckLinkCardFrame / 2 : hysteresis
        // Never an older frame than the one handed last, unless that frame is ahead of the clock: a loop's wrap or a
        // seek back started a new timeline, and its frames are all "older".
        let floor = handed.isFinite && handed <= clock + deckLinkCardFrame ? handed : -Double.infinity
        var due: Int?
        for k in pts.indices where pts[k].isFinite && pts[k] >= floor && pts[k] <= target + 1e-4 {
            if due.map({ pts[k] > pts[$0] }) ?? true { due = k }
        }
        // HYSTERESIS TOWARD ONE NEW FRAME PER PULL. The slot clock wobbles ~0.4 ms (measured), so a target that sits on a
        // frame's due time would alternate between the two frames: a repeat, then a skip. Within `hysteresis` of the
        // boundary, the frame after the one handed last wins. A real drift of the card against the source still moves
        // the choice, once, when it passes the band.
        if floor.isFinite {
            var next: Int?
            for k in pts.indices where pts[k].isFinite && pts[k] > floor {
                if next.map({ pts[k] < pts[$0] }) ?? true { next = k }
            }
            if let next {
                if due.map({ pts[$0] <= floor }) ?? true {
                    if pts[next] <= target + band { due = next }                // would repeat
                } else if let d = due, pts[d] > pts[next], pts[d] > target - band {
                    due = next                                                  // would skip
                }
            }
        }
        if let due { return due }
        // Nothing due yet: hold the frame handed last if it is still in the ring, else the earliest frame there is.
        if floor.isFinite, let held = pts.indices.first(where: { pts[$0] == floor }) { return held }
        var earliest: Int?
        for k in pts.indices where pts[k].isFinite && pts[k] > target {
            if earliest.map({ pts[k] < pts[$0] }) ?? true { earliest = k }
        }
        return earliest ?? newest
    }

    /// Unpack an rgba16Float (4 × half) buffer to 16-bit RGBA (alpha skipped/opaque).
    /// Channel order R,G,B,A (byteOrder16Little).
    ///
    /// E1: this replaces rgb10a2ToRGBA16, which unpacked packed 10-10-10-2 by hand — a bit
    /// layout the float target no longer has. The ENCODING it produced is preserved: each
    /// channel is quantized to a 10-bit code and left-shifted ×64 into the 16-bit range, so
    /// full white stays 1023<<6 = 65472 (not 65535) exactly as the old export wrote it. E1 is
    /// a container migration, not an export-format change.
    ///
    /// This is NOT bit-identical to the old export, and cannot be — half's grid is not aligned
    /// to the 10-bit grid, so re-quantizing here lands ±1 code away wherever the value sits
    /// near a 10-bit rounding boundary. Measured: full-range ramp exports bit-identical (0 of
    /// 8.29M px differ); legal-range ramp differs by ±1 code on 8.8% of pixels, symmetric and
    /// unbiased. See the E1 note on renderPixelFormat.
    ///
    /// Two consequences worth naming, both deferred to E2 rather than silently "fixed" here:
    ///   - The ×64 shift re-quantizes to 10 bits, discarding the extra precision half carries.
    ///     Keeping the old encoding is the point; widening it is an export change.
    ///   - Values >1.0 — the whole reason for the float target — are CLAMPED here. A 16-bit
    ///     integer PNG cannot represent them at all, so an EDR export needs a different
    ///     container (half-float TIFF/EXR): an E2+ decision, not something to fake now. This
    ///     DOES bite today: the legal ramp's 1.000977 superwhite is clamped back to 1023.
    ///
    /// Rounding mode is measured to be irrelevant here (round-half-even and round-half-away
    /// agree on every sample) — a half times 1023 essentially never lands on an exact .5.
    /// `rgba16FloatToRGBA16` for the rgba32Float offscreen: the same clamp, 10-bit quantization and ×64 shift, from
    /// float32 instead of half, so each code is the single correct rounding of the fragment's value (2026-12-11).
    private static func rgba32FloatToRGBA16(_ src: [UInt8], width: Int, height: Int, bytesPerRow: Int) -> [UInt16] {
        var out = [UInt16](repeating: 0, count: width * 4 * height)
        src.withUnsafeBytes { inRaw in
            let f = inRaw.bindMemory(to: Float.self)
            let rowFloats = bytesPerRow / MemoryLayout<Float>.stride
            out.withUnsafeMutableBufferPointer { outBuf in
                for y in 0..<height {
                    for x in 0..<width {
                        let p = y * rowFloats + x * 4, o = (y * width + x) * 4
                        for ch in 0..<3 {
                            let v = min(max(f[p + ch], 0.0), 1.0)
                            outBuf[o + ch] = UInt16((v * 1023.0).rounded(.toNearestOrEven)) << 6
                        }
                        outBuf[o + 3] = 0xFFFF
                    }
                }
            }
        }
        return out
    }

    private static func rgba16FloatToRGBA16(_ src: [UInt8], width: Int, height: Int, bytesPerRow: Int) -> [UInt16] {
        var out = [UInt16](repeating: 0, count: width * 4 * height)
        src.withUnsafeBytes { inRaw in
            let halfs = inRaw.bindMemory(to: Float16.self)
            let rowHalfs = bytesPerRow / MemoryLayout<Float16>.stride
            out.withUnsafeMutableBufferPointer { outBuf in
                for y in 0..<height {
                    let inRow = y * rowHalfs
                    let outRow = y * width * 4
                    for x in 0..<width {
                        let p = inRow + x * 4
                        let o = outRow + x * 4
                        for ch in 0..<3 {
                            let v = min(max(Float(halfs[p + ch]), 0.0), 1.0)   // E2: >1.0 clamped
                            let code10 = UInt16((v * 1023.0).rounded(.toNearestOrEven))
                            outBuf[o + ch] = code10 << 6
                        }
                        outBuf[o + 3] = 0xFFFF
                    }
                }
            }
        }
        return out
    }

    // MARK: - Frame export (on-demand, manual)

    /// Read back the most-recently-rendered frame and write it to a PNG on the
    /// Desktop, tagged with the layer's source-derived colorspace so a
    /// non-color-managed app (e.g. Resolve) reads the raw code values. Manual only.
    ///
    /// `diagnosticSet` (Help ▸ Export Frame for Support…, `exportFrameForSupport`): also write the v210 dump, the raw
    /// readback and its JSON beside the PNG, as every export did until 2026-10-24. Export Frame itself writes the PNG
    /// alone (docs/SHORTCUTS_AUDIT.md §8 item 1); the PNG is the same bytes either way.
    func exportCurrentFrame(diagnosticSet: Bool = false) {
        guard let export = captureFrameExport(diagnosticSet: diagnosticSet) else { return }
        // Write into the user-chosen folder (security-scoped, resolved from a bookmark),
        // or ~/Desktop by default / on stale bookmark. Image encoding/colorspace above
        // is unchanged — only the destination differs.
        // The name (Robbie, 2026-11-15) is "<clip> <HH-MM-SS-FF>" or "<stream> <date time>", the same frame twice gets
        // " 2", " 3" as in Finder: an export never replaces an earlier one.
        Preferences.shared.withExportDirectory { root in
            var dir = root
            // Settings ▸ Frame Export ▸ "Put exported frames in a folder per clip" (item 7, default off): <root>/<clip>/.
            // A file in the way, or a folder that cannot be made: the root, and the banner says so.
            if Preferences.shared.exportFramesPerClipFolder, let folder = export.folderName {
                switch FrameFileName.clipFolder(in: root, name: folder) {
                case .folder(let url):
                    dir = url
                case .root(_, let reason):
                    print("[EXPORT] per-clip folder unavailable (\(reason == .fileInTheWay ? "a file is in the way" : "could not create"))"
                        + " — saving to the export folder")
                    onExportNotice?(FrameFileName.fallbackNotice(folder: folder, reason: reason))
                }
            }
            writeFrameExport(export, to: FrameFileName.uniqueURL(in: dir, base: export.baseName,
                                                                 suffix: export.parTag.map { "_\($0)" } ?? "", ext: "png"))
        }
    }

    /// The window's frame name (`FrameName`): the base, without extension or pixel-aspect tag ("<clip name> <HH-MM-SS-FF>"
    /// for a file, "<stream name> <date time>" for a stream), and the per-clip folder's name. Set by `WindowDeck`; MAIN
    /// THREAD, read when a frame is captured. nil, or nil from it: `FrameFileName.fallbackBase` and no folder.
    var frameNameProvider: (() -> FrameName?)?

    /// The window's banner, for an export that could not go where the settings said (the per-clip folder). MAIN THREAD.
    var onExportNotice: ((String) -> Void)?

    /// The window's banner for a finished save (docs/BUGS.md, 0.9.6 UI polish item 3): the file written, or why it could not
    /// be. Called by `writeFrameExport` once per save, after any `onExportNotice` for the same export. MAIN THREAD.
    var onFrameSaved: ((FrameSaveNotice) -> Void)?

    /// Share Frame… (Robbie, 2026-11-15; FrameShare.swift): the frame Export Frame would capture, as an 8-bit SDR JPEG
    /// (quality 0.9, sRGB, `ShareJPEG`: one ColorSync draw, which tone-maps HLG and PQ), under Export Frame's base name with
    /// `.jpg`, written into `folder` for the share sheet. Export Frame's PNG is unchanged. SILENT: no `[EXPORT]` lines,
    /// since they carry the path; the only line a share leaves is FrameSharer's "[SHARE] frame shared". nil: no frame, or
    /// the write failed.
    func writeFrameForShare(into folder: URL) -> URL? {
        guard let export = captureFrameExport(diagnosticSet: false),
              let jpeg = ShareJPEG.encode(export.image, properties: export.properties) else { return nil }
        // " SDR" at the end of the name when the picture is PQ or HLG, as the menu says "(SDR)" (Robbie, 2026-11-15).
        let url = folder.appendingPathComponent(ShareLabel.fileName(base: export.baseName, parTag: export.parTag,
                                                                    pictureIsHDR: pictureIsHDR))
        do { try jpeg.write(to: url, options: .atomic) } catch { return nil }
        return url
    }

    /// Help ▸ Export Frame for Support… (Robbie, 2026-10-24): the diagnostic set — `.png`, `.v210` (exactly what goes
    /// to SDI), `.rgba32f` (the renderer's output, float32; `.rgba16f` on the half fallback) and `.v210.json` (what a
    /// reader needs) — through a save panel. A
    /// public support feature, not a debug action: no `#if DEBUG`, no `ShortcutDebugGate`. The bytes are
    /// `exportCurrentFrame(diagnosticSet: true)`'s; only the name and the folder are the user's.
    ///
    /// The frame is captured at the click, before the panel opens, so a playing source exports the frame that was on
    /// screen when it was asked for. The suggested name carries the date and time, never the source's name: the files
    /// may be sent to support, and the name is the one part a user may not look at. The panel says what the files hold.
    ///
    /// ⚠️ NEVER ADDED TO THE DIAGNOSTICS EXPORT. These files carry the picture; Export Diagnostics carries text about
    /// the session and nothing else. A user sends them deliberately or not at all.
    func exportFrameForSupport(window: NSWindow?) {
        guard let export = captureFrameExport(diagnosticSet: true) else { return }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let name = "Manifold-frame-\(f.string(from: Date()))" + (export.parTag.map { "_\($0)" } ?? "") + ".png"

        #if DEBUG
        // MANIFOLD_FRAME_EXPORT_DIR (pre-ship removal, docs/BUGS.md): an unattended run writes the set into this folder
        // under the suggested name instead of offering the save panel, whose contents are drawn out of process and
        // cannot be driven by Accessibility (MANIFOLD_DIAG_EXPORT_PATH's reason). Unset, nothing changes.
        if let dir = ProcessInfo.processInfo.environment["MANIFOLD_FRAME_EXPORT_DIR"], !dir.isEmpty {
            writeFrameExport(export, to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            return
        }
        #endif

        let panel = NSSavePanel()
        panel.title = "Export Frame for Support"
        panel.message = "Includes the current frame's picture. Share only with people allowed to see this footage."
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [.png]
        panel.isExtensionHidden = false
        Preferences.shared.withExportDirectory { panel.directoryURL = $0 }
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.writeFrameExport(export, to: url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { panel.begin(completionHandler: done) }
    }

    /// One frame, read back once, ready to write: the PNG's image and properties and, for the diagnostic set, the v210
    /// dump and the raw readback it came from.
    struct FrameExport {
        let image: CGImage
        let properties: [CFString: Any]?
        let colorSpace: CGColorSpace
        let width: Int, height: Int
        let pixelAspect: DeclaredPixelAspect
        let parTag: String?
        /// `FrameFileName`'s base, no pixel-aspect tag, no extension. Export Frame for Support names its own files.
        let baseName: String
        /// The per-clip folder's name (item 7), or nil when there is no source name.
        let folderName: String?
        let readback: [UInt8], readbackBytesPerRow: Int
        let v210Dump: V210Dump?
        #if DEBUG
        /// Interlaced I4's measurement read-back (§14.2 decision 10): the texture the display copy sampled for this frame, and
        /// the view it was drawn in. nil unless `MANIFOLD_DISPLAY_READBACK=1`.
        var display: (bytes: [UInt8], bytesPerRow: Int, view: FieldView, order: FieldOrder?)? = nil
        #endif
    }

    #if DEBUG
    /// `MANIFOLD_DISPLAY_READBACK=1` (launch environment; pre-ship removal with `MANIFOLD_FRAME_EXPORT_DIR`, docs/BUGS.md):
    /// Export Frame for Support also writes `<name>.display.rgba32f` (the offscreen in Weave, the field view texture, which
    /// takes the offscreen's format, in the others; `.display.rgba16f` on the half fallback and before 2026-12-11) and
    /// `<name>.display.json`, whose `format` says which. Unset, nothing changes.
    private static let displayReadbackEnabled = ProcessInfo.processInfo.environment["MANIFOLD_DISPLAY_READBACK"] == "1"
    #endif

    private func captureFrameExport(diagnosticSet: Bool) -> FrameExport? {
        // ONE SLOT, READ ONCE: the PNG and the v210 dump below are the same frame.
        guard let readable = readableOffscreen(), let frame = readback(readable.texture) else {
            print("[EXPORT] no rendered frame yet"); return nil
        }
        let (bytes, width, height, bytesPerRow) = frame
        let v210Dump = diagnosticSet
            ? makeV210Dump(of: readable.texture, chroma: readable.chroma, output: readable.output) : nil

        // CRITICAL: tag with the SOURCE-derived colorspace (CoreMedia709), NOT deviceRGB/sRGB —
        // so the consumer reads the raw code values under the file's real colorspace.
        //
        // ⚠️ READS `sourceDerivedColorSpace`, NOT `metalLayer.colorspace`, AND THE DIFFERENCE IS
        // A BUG THAT PHASE 2a WOULD OTHERWISE HAVE INTRODUCED. This line used to be
        // `metalLayer.colorspace ?? itur_709`, which was correct only while the two could not
        // disagree. In Bypass the layer holds `nil` by design, that `??` would fire, and a P3 or
        // PQ file would export TAGGED 709 — a wrong tag on a written file, produced by a display
        // setting, with nothing saying so.
        //
        // The export is not a display path: it reads the offscreen (`readbackRenderedFrame`),
        // which is UPSTREAM of the layer and identical in every mode, so the pixels it writes do
        // not depend on the display transform and its tag must not either. Same boundary the
        // scopes and SDI sit on. The 709 fallback is kept for its original case — no source
        // loaded yet — where it remains what `makeColorSpace` would have produced anyway.
        //
        // Colour S6, L2: the PICTURE's colorspace — the source's, unless a LUT states its output space, in which
        // case the pixels written ARE that space and the ICC must say so.
        let cs = pictureDerivedColorSpace ?? CGColorSpace(name: CGColorSpace.itur_709)!
        // The readback is the offscreen's own format: rgba32Float (or rgba16Float on the fallback, see
        // `offscreenIsFloat32`). Unpack to 16-bit RGBA with the SAME ENCODING the rgb10a2 path used (10-bit code in
        // the high bits). From float32 each code is the single correct rounding of the fragment's value; the half
        // path landed ±1 code off on 6–15 % of samples (2026-12-11). See rgba32FloatToRGBA16.
        let rgba16 = Self.readbackExtension(width: width, bytesPerRow: bytesPerRow) == "rgba32f"
            ? Self.rgba32FloatToRGBA16(bytes, width: width, height: height, bytesPerRow: bytesPerRow)
            : Self.rgba16FloatToRGBA16(bytes, width: width, height: height, bytesPerRow: bytesPerRow)
        let outBytesPerRow = width * 8   // 4 channels × 16-bit
        let data = rgba16.withUnsafeBytes { Data($0) }
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(width: width, height: height,
                                    bitsPerComponent: 16, bitsPerPixel: 64,
                                    bytesPerRow: outBytesPerRow, space: cs,
                                    bitmapInfo: bitmapInfo, provider: provider,
                                    decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent) else {
            print("[EXPORT] CGImage creation failed"); return nil
        }

        // ── THE PIXEL ASPECT TRAVELS WITH THE FILE; THE PIXELS STAY NATIVE ───────────────────
        //
        // ⚠️ DECIDED, AND IT IS A DECISION RATHER THAN AN OMISSION: the export is the OFFSCREEN's
        // geometry — the active picture at encoded pixel dimensions — and is NOT desqueezed. That
        // is what the rest of the app already does. The offscreen is source pixels, the scopes
        // read source pixels, SDI carries source pixels, and the desqueeze is a DISPLAY transform
        // that stops at the drawable (`displayCopyFragment`). An export that baked in a display
        // decision would be the one thing in the pipeline that did. It is also what a frame export
        // is FOR — dropping into Resolve or Flip, comparing against the file, reading a value off
        // a pixel — and every one of those reads the metadata itself.
        //
        // So the ratio has to reach the file some other way, and it does, twice:
        //
        //   1. THE PNG `pHYs` CHUNK, which is the correct mechanism: a reader that honours it
        //      displays the frame at the right proportions with no help from anyone.
        //   2. A `_par2-1` MARKER IN THE FILENAME, which pHYs cannot do — the filename survives
        //      being copied, emailed and dropped into a folder of stills, and a human can read it
        //      when a viewer silently ignores the chunk.
        //
        // ⚠️ THREE-STATE HONESTY APPLIES HERE TOO, and this is where it lands. `.undeclared` and a
        // declared 1:1 are DIFFERENT STATEMENTS and the file says so differently:
        //
        //   * `.declared(h, v)` — write the chunk, INCLUDING for 1:1. The file stated its pixels
        //     are square and the export repeats that statement.
        //   * `.undeclared`     — write NO CHUNK AT ALL. Omission is the carry-through of "the
        //     file said nothing". A viewer treats a chunk-less PNG as square either way, so the
        //     rendered result matches a 1:1 chunk — but writing one would be inventing a
        //     declaration the source never made, which is exactly what `DeclaredPixelAspect`'s
        //     third state exists to prevent.
        //
        // The FILENAME tag is gated differently and deliberately so: it is present only when the
        // frame actually needs a desqueeze, i.e. declared AND not square. See `filenameTag`.
        // The DISPLAYED pixel's aspect: the export is of the offscreen, which a quarter turn has turned.
        let pixelAspect = mainSourceGeometry?.displayedPixelAspect ?? .undeclared
        let parTag = pixelAspect.filenameTag

        // ⚠️ MEASURED, NOT ASSUMED, BECAUSE THE OBVIOUS KEYS DO NOT WORK.
        // `kCGImagePropertyPNGXPixelsPerMeter` / `…YPixelsPerMeter` are IGNORED ON WRITE — they
        // produce no `pHYs` chunk at all (verified by writing a file and walking its chunks).
        // The top-level DPI keys DO produce one, unit=1 (metre).
        //
        // ImageIO converts DPI → px/m as `round(dpi / 0.0254)`, so a naive 72/144 dpi pair lands
        // on 2835/5669 and states a ratio of 1.99965 rather than 2. We therefore choose the
        // INTEGER px/m pair first and express it back as DPI, which round-trips exactly (verified
        // for 1:1, 3:2, 2:1 and 40:33 on this exact 16-bit/709 image shape).
        //
        // DIRECTION, since it is easy to invert: `pHYs` is pixels PER METRE, so the axis with the
        // WIDER pixels has the LOWER density. `pasp` h:v is pixel width:height, hence
        // `yPPM / xPPM == h / v`.
        //
        // The scale factor `k` anchors the LARGER density at 72 dpi so the nominal figure stays in
        // a sane print range; the ratio is exact for any k, so k only affects the absolute number.
        // That number is not a claim about physical size — the chunk is being used here as an
        // aspect carrier, which is what unit=1 forces on us (there is no ImageIO route to the
        // spec's unit=0 "aspect only" form).
        var properties: [CFString: Any]? = nil
        if let r = pixelAspect.reduced {
            let k = max(1, 2835 / max(r.horizontal, r.vertical))   // 2835 px/m == 72 dpi
            let xPPM = k * r.vertical, yPPM = k * r.horizontal
            properties = [kCGImagePropertyDPIWidth: Double(xPPM) * 0.0254,
                          kCGImagePropertyDPIHeight: Double(yPPM) * 0.0254]
        }

        // The name (Robbie, 2026-11-15): the window's, read now, at the capture; `_par2-1` stays after it (above).
        let name = frameNameProvider?()
        var export = FrameExport(image: cgImage, properties: properties, colorSpace: cs, width: width, height: height,
                                 pixelAspect: pixelAspect, parTag: parTag,
                                 baseName: name?.base ?? FrameFileName.fallbackBase(date: Date()), folderName: name?.folder,
                                 readback: bytes, readbackBytesPerRow: bytesPerRow, v210Dump: v210Dump)
        #if DEBUG
        if diagnosticSet, Self.displayReadbackEnabled {
            offscreenIndexLock.lock(); let source = readableDisplaySource; offscreenIndexLock.unlock()
            if let source, let d = readback(source.texture) {
                export.display = (d.bytes, d.bytesPerRow, source.view, source.order)
            } else {
                print("[FIELDS] display read-back: nothing drawn yet")
            }
        }
        #endif
        return export
    }

    /// The PNG at `url`, and the diagnostic set's files beside it when the export carries a v210 dump.
    /// The PNG alone, at `url`, logging nothing. Export Frame and Export Frame for Support write it here; Share Frame writes a JPEG (`writeFrameForShare`).
    private static func encodePNG(_ export: FrameExport, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, export.image, export.properties as CFDictionary?)
        return CGImageDestinationFinalize(dest)
    }

    private func writeFrameExport(_ export: FrameExport, to url: URL) {
        if Self.encodePNG(export, to: url) {
            // The name now carries the clip's or stream's name, with spaces: the diagnostics redactor has to know this path
            // literally to withhold it from the line below (privacy P1, SessionPaths.swift).
            SessionPaths.note(url)
            let cs = export.colorSpace
            let csName = cs.name.map { "\($0)" } ?? "\(cs)"
            print("[EXPORT] wrote \(url.path)")
            print("[EXPORT] texture format=\(Self.offscreenPixelFormat) colorspace=\(csName)")
            // SAY WHAT WENT INTO THE FILE, including the absence. "pHYs omitted" is a
            // reportable outcome, not a silent default — see the three-state note above.
            print("[EXPORT] \(export.width)x\(export.height) native pixels (not desqueezed)"
                + " | pixel aspect \(export.pixelAspect.displayString)"
                + " | pHYs \(export.properties == nil ? "omitted (nothing declared)" : "written")")
            if export.v210Dump != nil {
                Self.writeV210Dump(export.v210Dump, readback: export.readback,
                                   readbackBytesPerRow: export.readbackBytesPerRow, besidePNG: url)
            }
            #if DEBUG
            if let d = export.display {
                let stem = url.deletingPathExtension()
                // The texture the display copy sampled: the offscreen (rgba32Float) in Weave, the field view (half)
                // otherwise. The extension and `format` say which, from the row stride.
                let ext = Self.readbackExtension(width: export.width, bytesPerRow: d.bytesPerRow)
                let meta: [String: Any] = ["width": export.width, "height": export.height, "bytesPerRow": d.bytesPerRow,
                                           "view": d.view.rawValue, "fieldOrder": d.order?.rawValue ?? "none",
                                           "format": ext]
                do {
                    try Data(d.bytes).write(to: stem.appendingPathExtension("display." + ext))
                    try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])
                        .write(to: stem.appendingPathExtension("display.json"))
                    print("[FIELDS] display read-back \(stem.lastPathComponent).display.\(ext) — view \(d.view.logLabel)")
                } catch {
                    print("[FIELDS] display read-back write failed: \(error)")
                }
            }
            #endif
            onFrameSaved?(.saved(url: url, note: nil))
        } else {
            // The encoder says only that it failed; the folder says why (0.9.6 UI polish item 3). No path in the log line.
            let folder = url.deletingLastPathComponent()
            let failure = FrameSaveFailure.diagnose(folder: folder, neededBytes: Int64(export.width) * Int64(export.height) * 8)
            print("[EXPORT] PNG write failed (\(failure.logLabel))")
            onFrameSaved?(.failed(failure.message(fileName: url.lastPathComponent, folderName: folder.lastPathComponent)))
        }
    }

    // MARK: - The v210 dump (Stage 3b S1; shipped with Help ▸ Export Frame for Support… since 2026-10-24)

    /// What the DeckLink output would carry for one offscreen slot: the SAME `rgbToV210` pipeline and
    /// uniforms `pushDeckLinkConvert` uses, at the slot's own raster (no output mode needed, so it
    /// runs without a card). How P1–P5 read the SDI bytes (COLOR_MANAGEMENT_FINDINGS.md §6.10).
    struct V210Dump {
        let bytes: Data
        let width: Int, height: Int, rowBytes: Int
        let chromaMode: V210ChromaMode
        let kr: Float, kb: Float
        /// Colour S7, D4: "P3 D65 → Rec. 2020" when the dump converted the primaries, else nil (and absent from the
        /// JSON, which then reads as it did before S7).
        let sdiPrimaries: String?
    }

    private func makeV210Dump(of src: MTLTexture, chroma: ChromaSubsampling?, output: FrameOutputState) -> V210Dump? {
        guard let pipeline = deckLinkPipelineState else { print("[V210-DUMP] no v210 pipeline"); return nil }
        let w = src.width, h = src.height, rowBytes = Self.v210RowBytes(width: w)
        guard let buf = device.makeBuffer(length: rowBytes * h, options: .storageModeShared),
              let cmd = commandQueue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder()
        else { print("[V210-DUMP] could not allocate"); return nil }
        // As the SDI convert does, from the slot's own output state (S7: its matrix, and D4's conversion).
        let mode = V210ChromaMode(carrying: chroma)
        var params = makeV210Params(srcWidth: w, srcHeight: h, dstWidth: w, dstHeight: h, rowBytes: rowBytes,
                                    chroma: chroma, output: output)
        let m = (kr: params.kr, kb: params.kb)
        enc.setComputePipelineState(pipeline)
        enc.setTexture(src, index: 0)
        enc.setBuffer(buf, offset: 0, index: 0)
        enc.setBytes(&params, length: MemoryLayout<RGBToV210Params>.stride, index: 1)
        let tpg = MTLSize(width: 16, height: 16, depth: 1)
        let tgs = MTLSize(width: (((w + 5) / 6) + 15) / 16, height: (h + 15) / 16, depth: 1)
        enc.dispatchThreadgroups(tgs, threadsPerThreadgroup: tpg)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return V210Dump(bytes: Data(bytes: buf.contents(), count: rowBytes * h),
                        width: w, height: h, rowBytes: rowBytes, chromaMode: mode, kr: m.kr, kb: m.kb,
                        sdiPrimaries: output.signal.primariesConversion.map { "\($0.from.name) → Rec. 2020" })
    }

    /// Beside the PNG: `<stem>.v210` (raw, rowBytes stride), `<stem>.rgba32f` (the raw offscreen readback the dump and
    /// the PNG came from, float32; `.rgba16f` on the half fallback) and `<stem>.v210.json` (what a reader needs, with
    /// `readbackBytesPerRow`).
    private static func writeV210Dump(_ dump: V210Dump?, readback: [UInt8], readbackBytesPerRow: Int,
                                      besidePNG png: URL) {
        guard let dump else { return }
        let stem = png.deletingPathExtension()
        let v210URL = stem.appendingPathExtension("v210")
        // The raw readback is float32 (`.rgba32f`) on the rgba32Float offscreen, half (`.rgba16f`) on the fallback.
        let rawURL = stem.appendingPathExtension(Self.readbackExtension(width: dump.width, bytesPerRow: readbackBytesPerRow))
        var meta: [String: Any] = ["width": dump.width, "height": dump.height, "rowBytes": dump.rowBytes,
                                   "chromaMode": Int(dump.chromaMode.rawValue), "kr": dump.kr, "kb": dump.kb,
                                   "readbackBytesPerRow": readbackBytesPerRow]
        if let p = dump.sdiPrimaries { meta["sdiPrimaries"] = p }
        do {
            try dump.bytes.write(to: v210URL)
            try Data(readback).write(to: rawURL)
            try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])
                .write(to: stem.appendingPathExtension("v210.json"))
            print("[V210-DUMP] wrote \(v210URL.path) \(dump.width)x\(dump.height) rowBytes=\(dump.rowBytes)"
                + " chromaMode=\(dump.chromaMode) kr=\(dump.kr) kb=\(dump.kb) | readback \(rawURL.lastPathComponent)")
        } catch {
            print("[V210-DUMP] write failed: \(error)")
        }
    }

    /// Read the YCbCr matrix from the pixel buffer's attachment and return the
    /// RGB conversion coefficients. Defaults to Rec.709 if absent/unknown.
    ///
    /// The attachment is read through `YCbCrMatrix.cicpCode(forCoreVideo:)` and the coefficients come from
    /// `YCbCrMatrix.decodeCoefficients` — the reading and the table the file reader and the scope maths use,
    /// so the picture and the scopes decode a tag the same way. Before 2026-10-12 this matched only
    /// `ITU_R_601_4` / `ITU_R_2020` (CoreMedia's `YCbCrMatrix#5` fell to 709) and carried its own 601
    /// constants, which were the limited-range ones and so expanded 601 chroma twice (§6.11).
    /// RENDER THREAD. The last `[MATRIX]` line printed, so it prints once per change, never per frame.
    private var lastMatrixAgreement: String?

    /// RENDER THREAD. One `[MATRIX]` line whenever the pair changes: the matrix the PICTURE decodes with
    /// (this buffer's tag) beside the one the scope maths, the DeckLink encode and the readout use (the
    /// renderer's `sourceMatrixCode`). This is the case (g) check (§6.11, S3-4): the two must agree, and
    /// the line says so, or says DISAGREE with both readings.
    private func noteMatrixAgreement(picture: YCbCrMatrix, tag: String?) {
        let code = sourceMatrixCode
        let rest = YCbCrMatrix(cicp: code)
        // Colour S6, L2: after a LUT with a stated output space the scopes and SDI use the PICTURE's matrix, which
        // legitimately differs from the decode; the line says so. The agreement checked is still decode vs source.
        let after = pictureStatedByLUT && pictureMatrixCode != code
            ? " · after the LUT, scopes and SDI use \(YCbCrMatrix(cicp: pictureMatrixCode).label) (its stated output)" : ""
        let line = "[MATRIX] picture decodes \(picture.label) (buffer tag \(tag ?? "none")) · scopes, SDI and "
            + "readout use \(rest.label) (CICP \(code.map(String.init) ?? "absent → 709")) — "
            + (picture == rest ? "agree" : "⚠️ DISAGREE") + after
        guard line != lastMatrixAgreement else { return }
        lastMatrixAgreement = line
        print(line)
    }

    #if DEBUG
    /// `MANIFOLD_FRAME_COLOR_TRACE=<n>` (launch environment): one `[FRAME-COLOR]` line for each of the first n frames drawn after a
    /// flush, and for every later frame whose own tags or drawing state differ from the frame before it, or disagree with each
    /// other. The frame's tags are the ones its source stamped at decode, so OK means the window, the scope maths and the SDI
    /// tag all describe this frame; WRONG means one of them describes another. Read with no LUT and in As macOS Shows It.
    private static let frameColorTrace = Int(ProcessInfo.processInfo.environment["MANIFOLD_FRAME_COLOR_TRACE"] ?? "") ?? 0
    private var frameColorCount = 0        // render thread
    private var frameColorLast = ""        // render thread
    private var frameColorFlush: UInt64 = 0   // render thread
    private var frameColorFlushes: UInt64 = 0 // refreshLock

    /// RENDER THREAD, before the frame is drawn.
    private func noteFrameColor(_ pb: CVPixelBuffer, pts: Double) {
        guard Self.frameColorTrace > 0 else { return }
        refreshLock.lock(); let flushes = frameColorFlushes; refreshLock.unlock()
        if flushes != frameColorFlush { frameColorFlush = flushes; frameColorCount = 0 }
        frameColorCount += 1
        func code(_ key: CFString, _ f: (CFString) -> Int32) -> Int? {
            (CVBufferCopyAttachment(pb, key, nil) as? String).map { Int(f($0 as CFString)) }.flatMap { $0 == 2 ? nil : $0 }
        }
        let p = code(kCVImageBufferColorPrimariesKey, CVColorPrimariesGetIntegerCodePointForString)
        let t = code(kCVImageBufferTransferFunctionKey, CVTransferFunctionGetIntegerCodePointForString)
        let m = code(kCVImageBufferYCbCrMatrixKey, CVYCbCrMatrixGetIntegerCodePointForString)
        let want = OutputSignal.resolve(picturePrimaries: p, pictureTransfer: t, source: nil)
        let hdr = t == 16 || t == 18
        let window = metalLayer.wantsExtendedDynamicRangeContent == hdr
        let sdi = activeOutput.signal.eotf == want.eotf && activeOutput.signal.colorimetry == want.colorimetry
        let c = (primaries: picturePrimariesCode, transfer: pictureTransferCode, matrix: pictureMatrixCode)
        let scopes = (c.transfer ?? 1) == (t ?? 1) && (c.matrix ?? 1) == (m ?? 1) && (c.primaries ?? 1) == (p ?? 1)
        func s(_ v: Int?) -> String { v.map(String.init) ?? "-" }
        let state = "frame \(s(p))-\(s(t))-\(s(m)) | window \(window ? "ok" : "WRONG") (EDR \(metalLayer.wantsExtendedDynamicRangeContent), "
            + "\(metalLayer.colorspace.map(Self.colorSpaceIdentity) ?? "nil")) | scopes \(scopes ? "ok" : "WRONG") (\(s(c.primaries))-\(s(c.transfer))-\(s(c.matrix)))"
            + " | sdi \(sdi ? "ok" : "WRONG") (\(activeOutput.signal.logLine))"
        let ok = window && scopes && sdi
        guard frameColorCount <= Self.frameColorTrace || state != frameColorLast else { return }
        frameColorLast = state
        print(String(format: "[FRAME-COLOR] #%d host %.4f pts %.4f %@ | ", frameColorCount, CACurrentMediaTime(), pts, ok ? "OK" : "WRONG") + state)
    }
    #endif

    private func colorParams(for pixelBuffer: CVPixelBuffer) -> ColorParams {
        let tag = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        // Colour S5: under an override the override's matrix, which is the renderer's own code — the one
        // the scopes, SDI and readout use — so the `[MATRIX]` line agrees by construction and says why.
        let pictureMatrix = YCbCrMatrix(cicp: activeDecodeMatrix ?? YCbCrMatrix.cicpCode(forCoreVideo: tag))
        let k = pictureMatrix.decodeCoefficients
        noteMatrixAgreement(picture: pictureMatrix,
                            tag: activeDecodeMatrix.map { "\(tag ?? "none"), overridden → CICP \($0)" } ?? tag)

        // Range flag comes from ENGINE STATE (override + source range), NOT the
        // buffer format. The buffer holds the source's stored codes, unclipped; the engine
        // decides whether the shader expands (legal/video) or passes through
        // (full). Read per-frame so an override change shows on the next frame.
        //
        // ⚠️ AN SRT OR WHEP FRAME STATES ITS OWN (`StreamRange`): the stream can change range, and the frames either side
        // of the change are in the queue together. No other source marks its frames, so a file still takes the engine's.
        let streamRange = StreamRange.isFullRange(pixelBuffer)
        let isFull: Int32 = (streamRange ?? isFullRangeProvider?() ?? false) ? 1 : 0
        // Full-range chroma convention from engine state (0=full-swing, 1=Resolve).
        // Only consulted by the full-range branch; nil defaults to Resolve. A stream is H.273's full swing.
        let chromaConv: Int32 = streamRange != nil ? 0 : chromaConventionProvider?() ?? 1

        return ColorParams(a: k.a, b: k.b, c: k.c, d: k.d, isFullRange: isFull, chromaConvention: chromaConv)
    }

    /// Read the content's transfer function from the pixel buffer attachment.
    /// Returned as a CICP-ish code: 1=709, 16=PQ, 18=HLG, else 0.
    private func transferCode(for pixelBuffer: CVPixelBuffer) -> Int {
        let tf = (CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String) ?? ""
        let tf709 = kCVImageBufferTransferFunction_ITU_R_709_2 as String
        let tfPQ = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        let tfHLG = kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        switch tf {
        case tf709: return 1
        case tfPQ: return 16
        case tfHLG: return 18
        default: return 0
        }
    }

    /// True for the 10-bit biplanar CV formats whose planes are 16-bit-per-sample (10 bits
    /// high-aligned) — i.e. the ones the shader's 10-bit-domain constants are written for.
    ///
    /// The 4:2:2 pair (x422 / xf22) is here for the NDI receive path (and, from Stage 3b, every 4:2:2
    /// source): NDI's 8-bit packed UYVY is
    /// converted to x422 on arrival precisely BECAUSE it puts the samples in this domain, where
    /// the existing shader math is already correct. The subsampling differs from x420 but the
    /// SAMPLE ENCODING — which is all this predicate is about — is identical.
    static func isTenBit(_ pf: OSType) -> Bool {
        pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || pf == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || pf == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            // Stage 3b S1: 4:4:4 (x444 / xf44), the same MSB-aligned 10-bit encoding with a
            // full-size chroma plane. Without these a 4:4:4 buffer fell into the 8-bit branch.
            || pf == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
            || pf == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
    }

    /// One-time complaint about a pixel format this renderer can't sample (a packed/single-plane
    /// buffer). Render-thread only — a per-frame log here would be 60 lines a second.
    private var loggedUnsupportedPixelFormat = false
    private func logUnsupportedPixelFormatOnce(_ pf: OSType) {
        guard !loggedUnsupportedPixelFormat else { return }
        loggedUnsupportedPixelFormat = true
        let fourCC = String(bytes: [UInt8((pf >> 24) & 0xFF), UInt8((pf >> 16) & 0xFF),
                                    UInt8((pf >> 8) & 0xFF), UInt8(pf & 0xFF)], encoding: .ascii) ?? "????"
        print("MetalVideoRenderer: unsupported pixel format '\(fourCC)' — needs a biplanar "
            + "(2-plane) YCbCr buffer; nothing will be drawn for this source")
    }

    private func makeTexture(_ pixelBuffer: CVPixelBuffer, planeIndex: Int,
                             pixelFormat: MTLPixelFormat, width: Int, height: Int) -> MTLTexture? {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            pixelFormat, width, height, planeIndex, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return texture
    }
}

// MARK: - The Interpretation LUT (colour S6, L1 — docs/COLOR_MANAGEMENT_FINDINGS.md §6.11, *S6 — LUT*)

/// Mirrors `LUTParams` in PassthroughShader.metal (field order + type must match exactly).
struct LUTShaderParams {
    var shaperMin: SIMD4<Float>
    var shaperMax: SIMD4<Float>
    var cubeMin: SIMD4<Float>
    var cubeMax: SIMD4<Float>
    var shaperSize: UInt32
    var cubeSize: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
}

/// A LUT ready to draw with: the fragment specialised for it, its tables on the GPU, its parameters.
/// Immutable once built, so the render thread can hold it while main replaces it. Built off the main
/// thread (`MetalVideoRenderer.makeLUTInstall`), installed with the colour state.
final class InterpretationLUTInstall {
    let name: String
    let lut: CubeLUT
    let interpolation: CubeInterpolation
    let pipeline: MTLRenderPipelineState
    /// The 3D table as an `rgba32Float` 3D texture, read with `read()` (never sampled).
    let cube: MTLTexture?
    /// The 1D table, one `float4` per row. A buffer, not a 1D texture: a 65 536-row shaper is longer than
    /// a 1D texture may be.
    let shaper: MTLBuffer?
    let params: LUTShaderParams

    init(name: String, lut: CubeLUT, interpolation: CubeInterpolation, pipeline: MTLRenderPipelineState,
         cube: MTLTexture?, shaper: MTLBuffer?, params: LUTShaderParams) {
        (self.name, self.lut, self.interpolation, self.pipeline) = (name, lut, interpolation, pipeline)
        (self.cube, self.shaper, self.params) = (cube, shaper, params)
    }

    /// `name.cube — 3D 33³ · tetrahedral`
    var logLabel: String { "\(name) — \(lut.shapeDescription) · \(interpolation.rawValue)" }
}

extension MetalVideoRenderer {

    /// ANY THREAD. Build everything the GPU needs for `lut`: the specialised pipeline, the 3D texture, the
    /// shaper buffer. Nothing here touches renderer state, so it runs off the main thread with the parse.
    /// nil, with the reason logged, if Metal refuses any part — and then nothing is installed.
    func makeLUTInstall(_ lut: CubeLUT, name: String, interpolation: CubeInterpolation) -> InterpretationLUTInstall? {
        let constants = MTLFunctionConstantValues()
        var hasShaper = lut.shaper != nil, hasCube = lut.cube != nil, tetra = interpolation == .tetrahedral
        constants.setConstantValue(&hasShaper, type: .bool, index: 0)
        constants.setConstantValue(&hasCube, type: .bool, index: 1)
        constants.setConstantValue(&tetra, type: .bool, index: 2)
        let pipeline: MTLRenderPipelineState
        do {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = shaderLibrary.makeFunction(name: "passthroughVertex")
            desc.fragmentFunction = try shaderLibrary.makeFunction(name: Self.passthroughFragmentName, constantValues: constants)
            desc.colorAttachments[0].pixelFormat = Self.offscreenPixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            print("[LUT] ⚠️ the LUT pipeline failed to build — nothing installed: \(error)")
            return nil
        }

        var params = LUTShaderParams(shaperMin: .zero, shaperMax: .one, cubeMin: .zero, cubeMax: .one,
                                     shaperSize: 0, cubeSize: 0)
        var shaperBuffer: MTLBuffer?
        if let s = lut.shaper {
            var rows = [SIMD4<Float>](repeating: .zero, count: s.size)
            for i in 0..<s.size { let r = s.row(i); rows[i] = SIMD4(r.x, r.y, r.z, 0) }
            shaperBuffer = device.makeBuffer(bytes: rows, length: rows.count * MemoryLayout<SIMD4<Float>>.stride,
                                             options: .storageModeShared)
            guard shaperBuffer != nil else { print("[LUT] ⚠️ could not allocate the shaper — nothing installed"); return nil }
            params.shaperMin = SIMD4(s.domain.min, 0); params.shaperMax = SIMD4(s.domain.max, 1)
            params.shaperSize = UInt32(s.size)
        }
        var cubeTexture: MTLTexture?
        if let c = lut.cube {
            let d = MTLTextureDescriptor()
            d.textureType = .type3D
            d.pixelFormat = .rgba32Float
            (d.width, d.height, d.depth) = (c.size, c.size, c.size)
            d.usage = .shaderRead
            d.storageMode = .shared
            guard let t = device.makeTexture(descriptor: d) else {
                print("[LUT] ⚠️ could not allocate the 3D table — nothing installed"); return nil
            }
            // Red fastest, then green, then blue: the file's order IS the texture's (x, y, z) order.
            let n = c.size
            var texels = [Float](repeating: 0, count: n * n * n * 4)
            for k in 0..<(n * n * n) {
                texels[4 * k] = c.values[3 * k]; texels[4 * k + 1] = c.values[3 * k + 1]
                texels[4 * k + 2] = c.values[3 * k + 2]; texels[4 * k + 3] = 1
            }
            texels.withUnsafeBytes {
                t.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                          withBytes: $0.baseAddress!, bytesPerRow: n * 16, bytesPerImage: n * n * 16)
            }
            cubeTexture = t
            params.cubeMin = SIMD4(c.domain.min, 0); params.cubeMax = SIMD4(c.domain.max, 1)
            params.cubeSize = UInt32(n)
        }
        return InterpretationLUTInstall(name: name, lut: lut, interpolation: interpolation, pipeline: pipeline,
                                        cube: cubeTexture, shaper: shaperBuffer, params: params)
    }

    /// MAIN. The window's Interpretation LUT, or nil to remove it, and its stated output space (`.auto` = Same as
    /// Source, D4). **The one setter of the picture's colour** (L2, D3): the picture codes are the LUT's output space
    /// while a LUT is loaded, else the source codes, and only this and `setSourceColorSpace` move them (through
    /// `resolvePictureCodes`). Published with the colour state, so the render thread installs the LUT at the top of a
    /// tick, with the colorspace, and re-presents the frame on screen. When the picture codes move, the colour
    /// announcement goes out, so the scope headers (`ScopeColorFeed`) and the chain readout follow; the caller
    /// re-tags SDI (`DeckLinkService.sourceColorChanged`) for the deck the card follows, as the file override does.
    ///
    /// Removing the LUT returns the output space to Same as Source: a stated space without a LUT states nothing.
    func setInterpretationLUT(_ install: InterpretationLUTInstall?, outputSpace: ColorimetryOverride) {
        let space: ColorimetryOverride = install == nil ? .auto : outputSpace
        let lutMoved = install !== interpretationLUT
        guard lutMoved || space != lutOutputSpace else { return }
        interpretationLUT = install
        let spaceMoved = space != lutOutputSpace
        lutOutputSpace = space
        if lutMoved { print("[LUT] " + (install.map { "set: \($0.logLabel)" } ?? "removed")) }
        if spaceMoved || (lutMoved && install != nil && space != .auto) {
            print("[LUT] output space → \(PictureCodes.outputLabel(space))")
        }
        let pictureMoved = resolvePictureCodes()
        publishColorState()
        guard pictureMoved else { return }
        func c(_ v: Int?) -> String { v.map(String.init) ?? "–" }
        print("[LUT] picture codes → CICP \(c(picturePrimariesCode))-\(c(pictureTransferCode))-\(c(pictureMatrixCode))"
            + (pictureStatedByLUT ? " — the LUT's stated output space" : " — the source's"))
        logLayerState()
        // EDR headroom matters again when the opt-in flips (the same rule as a mid-source change).
        if let last = lastLoggedEDROptIn, last != pictureWantsEDR {
            Self.logEDRHeadroom(context: "EDR opt-in changed by the LUT's output space", screen: hostingScreen,
                                window: hostWindowNumber)
            lastLoggedEDROptIn = pictureWantsEDR
        }
        sourceColorStateChanged()
    }
}

/// SDI scaling (§6.11, *SDI scaling*): one placement's resample — the three tap tables (`SDIResampleTaps`, computed in
/// double and normalised) and the vertical pass's `rgba32Float` intermediate (source width × picture height, so the
/// horizontal pass reads unrounded sums). Rebuilt only when the placement changes.
private final class DeckLinkScaler {
    let placement: SDIPlacement
    let tapsV: Int, tapsH: Int, tapsC: Int
    let indicesV: MTLBuffer, weightsV: MTLBuffer
    let indicesH: MTLBuffer, weightsH: MTLBuffer
    let indicesC: MTLBuffer, weightsC: MTLBuffer
    let intermediate: MTLTexture
    /// What this scaler holds, for the release log (F5): the intermediate plus the six tap tables.
    var allocatedBytes: Int {
        intermediate.allocatedSize + [indicesV, weightsV, indicesH, weightsH, indicesC, weightsC].reduce(0) { $0 + $1.length }
    }

    init?(device: MTLDevice, placement: SDIPlacement) {
        self.placement = placement
        // I2: a fields-kept placement's rows are 1:1, so its vertical pass is the exact identity (`identity`'s note).
        let v = placement.fieldsKept ? SDIResampleTaps.identity(length: placement.height)
            : SDIResampleTaps.lanczos3(sourceLength: placement.sourceHeight, pictureLength: placement.height)
        let h = SDIResampleTaps.lanczos3(sourceLength: placement.sourceWidth, pictureLength: placement.width)
        let c = SDIResampleTaps.lanczos3(sourceLength: placement.sourceWidth, pictureLength: placement.width, stride: 2)
        func buffer<T>(_ a: [T]) -> MTLBuffer? {
            a.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16), options: .storageModeShared) }
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: placement.sourceWidth,
                                                            height: placement.height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let iv = buffer(v.indices), let wv = buffer(v.weights), let ih = buffer(h.indices), let wh = buffer(h.weights),
              let ic = buffer(c.indices), let wc = buffer(c.weights), let tex = device.makeTexture(descriptor: desc) else { return nil }
        (indicesV, weightsV, indicesH, weightsH, indicesC, weightsC) = (iv, wv, ih, wh, ic, wc)
        (tapsV, tapsH, tapsC) = (v.tapsPerOutput, h.tapsPerOutput, c.tapsPerOutput)
        intermediate = tex
        print("DeckLink: SDI scaler — Lanczos-3, \(placement.sourceWidth)×\(placement.sourceHeight) → "
            + "\(placement.width)×\(placement.height), taps V \(tapsV) · H \(tapsH) · C \(tapsC)")
    }
}
