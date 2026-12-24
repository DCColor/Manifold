@preconcurrency import AVFoundation
import CodecSupport

/// A `FrameSource` backed by an `AVAssetReader` reading a local file's video track.
///
/// Stage 1 of the FrameSource seam: the file decode pump that used to live inline
/// in `FrameEngine` is now expressed through the protocol. It produces decoded
/// `CMSampleBuffer`s and hands each one out through `onVideoFrame`; the engine
/// routes those to the same two consumers as before — the on-screen Metal renderer
/// (via the engine's tap) and the reference `AVSampleBufferVideoRenderer`. Frames
/// are byte-for-byte what the old pump produced, so playback is unchanged.
///
/// Scope (deliberately narrow for Stage 1): this owns ONLY the video pump and the
/// video output. The `AVAssetReader` itself is created and torn down by the engine
/// (it is shared with the still-in-engine audio path), and clock / transport / sync
/// remain in `FrameEngine`. The pump is paced by an `AVSampleBufferVideoRenderer`'s
/// readiness — the identical backpressure the old pump used. A later push-based
/// source (libav) will conform to the same `FrameSource` protocol but pace itself.
///
/// Lifecycle under rapid churn (J reverse-jog re-seeks ~10 Hz, a new source per
/// tick): currency is judged by the engine's session token — the SINGLE authority,
/// passed in as `isCurrent` — never a per-source flag that could race it. A
/// superseded pump invocation simply returns; it must NEVER call
/// `stopRequestingMediaData()` on the SHARED renderer, because by the time it runs
/// the next session has already re-armed that renderer and stopping it would kill
/// the live pump. Only the engine (ordered, on the main actor) and a genuine
/// end-of-stream stop the renderer.
public final class FileFrameSource: FrameSource, @unchecked Sendable {

    /// The decoded video output format, parameterized rather than hardcoded so a
    /// non-AVFoundation decoder can vary it without touching the pump. Range expansion
    /// happens in the shader, so the format must be the one that delivers the file's stored
    /// values: a video-range one, except for a full-range H.264 / HEVC stream, which
    /// VideoToolbox converts to 64…940 unless asked for a full-range format
    /// (`FileChromaResolver.decodesFullRange`).
    ///
    /// x420 = 10-bit 4:2:0 biplanar (M3b). This is only a fallback default — FrameEngine
    /// always passes `videoPixelFormat` explicitly, the file's resolved format. It MUST stay 10-bit: the shader's range-expansion constants are
    /// in the 10-bit sample domain (see kCodeMax in PassthroughShader.metal), so handing it
    /// an 8-bit buffer would expand with the wrong constants. It previously defaulted to
    /// 8-bit 420v, which was dead but would have been quietly wrong if ever exercised.
    public static let defaultPixelFormat: OSType = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange

    /// Handed each decoded frame on the pump queue, in addition to nothing else —
    /// this is the only way frames leave the source. Set by the owner before
    /// `start()`. Called on a background queue; consumers hop threads as needed.
    public var onVideoFrame: ((CMSampleBuffer) -> Void)?

    /// The CURRENT session's reader failed partway (`VideoReadEnd.failed`), with its error; never for the end of the file, a
    /// cancel or a superseded session. Called on the pump queue after the pump has stopped. Set by the owner before `start()`.
    public var onReadFailure: ((Error?) -> Void)?

    /// The display queue's backpressure (`VideoSinkGate`): while the window's queue is full the pump parks instead of
    /// decoding a frame the queue would have to evict. Set by the owner before `start()`; nil pumps as before.
    public var sinkGate: VideoSinkGate?

    #if MANIFOLD_CARDCLOCK
    /// The freeze watch (`PumpWatch`, pre-ship removal). Set by the owner before `start()`.
    public var pumpWatch: PumpWatch?
    #endif

    /// The pacing renderer's watchdog (`PacingRendererWatchdog.swift`): arms and callbacks. Set by the owner before `start()`.
    public var activity: RendererActivity?

    private let output: AVAssetReaderTrackOutput
    private let reader: AVAssetReader
    private let pacingRenderer: AVSampleBufferVideoRenderer
    private let pumpQueue: DispatchQueue
    /// Returns true while THIS source is still the engine's current reading session.
    /// Backed by the engine's monotonic session token (the same authority the old
    /// inline pump used), so a seek/reload retires this pump the instant the next
    /// session starts — and this source and the engine can never disagree.
    private let isCurrent: @Sendable () -> Bool

    /// Adds a video output for `track` to `reader` using `pixelFormat`, ready to
    /// pump once the owner has called `reader.startReading()`. Returns nil if the
    /// reader cannot accept the output (mirrors the old `canAdd` guard).
    ///
    /// - Parameters:
    ///   - reader: the shared reader (owned/torn down by the engine).
    ///   - track: the video track to read.
    ///   - pixelFormat: requested decode format; defaults to 420v 8-bit.
    ///   - pacingRenderer: provides the readiness backpressure that paces the pump.
    ///   - pumpQueue: the queue the pump runs on.
    ///   - isCurrent: engine-supplied currency check (its session token).
    public init?(reader: AVAssetReader,
                 track: AVAssetTrack,
                 pixelFormat: OSType = FileFrameSource.defaultPixelFormat,
                 pacingRenderer: AVSampleBufferVideoRenderer,
                 pumpQueue: DispatchQueue,
                 isCurrent: @escaping @Sendable () -> Bool) {
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat
        ]
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        self.output = out
        self.reader = reader
        self.pacingRenderer = pacingRenderer
        self.pumpQueue = pumpQueue
        self.isCurrent = isCurrent
    }

    /// Begin pumping decoded frames out through `onVideoFrame`. Must be called after
    /// the owner has called `reader.startReading()`. The loop drains while the
    /// pacing renderer wants data and the reader is still delivering — identical to
    /// the old inline pump. The renderer watchdog calls it again, after `stop()` and a flush, to re-arm a stalled
    /// renderer on the same session (`FrameEngine.recoverPacingRenderer`): the reader carries on where it was.
    ///
    /// The block captures only locals (renderer, output, reader, the emit closure,
    /// the currency check) — never `self`. So this source may be deallocated the
    /// instant the engine drops it without leaving a `weak self == nil` path that
    /// would stop the shared renderer.
    public func start() throws {
        let renderer = pacingRenderer
        let out = output
        let rdr = reader
        let emit = onVideoFrame
        let failed = onReadFailure
        let current = isCurrent
        let gate = sinkGate
        let queue = pumpQueue
        let activity = self.activity
        activity?.armed()
        #if MANIFOLD_CARDCLOCK
        let watch = pumpWatch
        watch?.armed()
        #endif
        // A local function rather than the closure inline, so a parked pump can be resumed with the same body.
        func pump() {
            activity?.callback()
            #if MANIFOLD_CARDCLOCK
            watch?.callback()
            #endif
            // Superseded by a newer session: do NOT stop the renderer — the new
            // session already re-armed it; just bow out.
            guard current() else {
                #if MANIFOLD_CARDCLOCK
                watch?.exit(.superseded)
                #endif
                return
            }
            while renderer.isReadyForMoreMediaData {
                guard current() else {
                    #if MANIFOLD_CARDCLOCK
                    watch?.exit(.superseded)
                    #endif
                    return
                }
                // The window's queue is full: park rather than decode a frame it would evict. Resumed when the queue
                // takes a frame (`VideoSinkGate`). Before the decode, so nothing is read that cannot be queued.
                if let gate, !gate.hasRoom {
                    #if MANIFOLD_CARDCLOCK
                    watch?.exit(.parked)
                    gate.park { watch?.resumed(); queue.async { pump() } }
                    #else
                    gate.park { queue.async { pump() } }
                    #endif
                    return
                }
                guard rdr.status == .reading, let next = out.copyNextSampleBuffer() else {
                    #if MANIFOLD_CARDCLOCK
                    watch?.exit(.endOfStream, detail: "AVF reader status \(rdr.status.rawValue), error \(rdr.error.map { String(describing: $0) } ?? "none")")
                    #endif
                    // Genuine end-of-stream for the CURRENT session: stop requesting
                    // so the renderer doesn't spin on an exhausted reader.
                    activity?.ended()
                    renderer.stopRequestingMediaData()
                    // A reader that FAILED ends the pump the same way, and says so (docs/BUGS.md, "a file that stops
                    // decoding partway"). `current()`: a seek or a close that landed meanwhile owns the window now.
                    if VideoReadEnd(rdr.status) == .failed, current() { failed?(rdr.error) }
                    return
                }
                // Re-checked AFTER the decode: `copyNextSampleBuffer` takes milliseconds, and a step or seek
                // can retire this session and flush the renderer inside it. Emitting then would put the
                // retired reader's frame — one decoded AHEAD of the old position, so usually later than the
                // new target — into the new session's queue (docs/BUGS.md, the paused-step overshoot).
                guard current() else {
                    #if MANIFOLD_CARDCLOCK
                    watch?.exit(.superseded)
                    #endif
                    return
                }
                emit?(next)
                #if MANIFOLD_CARDCLOCK
                watch?.emitted(pts: CMSampleBufferGetPresentationTimeStamp(next).seconds)
                #endif
            }
            #if MANIFOLD_CARDCLOCK
            if renderer.status == .failed { watch?.noteFailed { String(describing: renderer.error) } }
            watch?.exit(.notReady)
            #endif
        }
        renderer.requestMediaDataWhenReady(on: pumpQueue) { pump() }
    }

    /// Stop requesting frames. Called by the engine on the main actor, ordered
    /// before it re-arms the renderer for the next session (and on full teardown).
    /// The pump block itself never calls this on supersession — only the engine and
    /// a real end-of-stream do — so a retiring source can't cancel the live pump.
    public func stop() {
        pacingRenderer.stopRequestingMediaData()
    }
}
