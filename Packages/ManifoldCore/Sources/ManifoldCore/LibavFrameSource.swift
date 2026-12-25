import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox       // its status codes, for the H.264 route
@preconcurrency import AVFoundation
import CFFmpeg
import ColorimetryModel   // ContainerColorPolicy — the container drives the picture
import CodecSupport       // LibavReadTracker — why a read ended; MXFH264
import SPSColor           // SPSFormat

/// A `FrameSource` that decodes with static libav (FFmpeg) instead of
/// AVFoundation/VideoToolbox — for formats VT can't decode (DNxHR → -12906).
///
/// Stage 3a: CONTINUOUS, clock-driven playback. The decode pump is paced by the
/// SAME backpressure the AVFoundation `FileFrameSource` uses — an
/// `AVSampleBufferVideoRenderer`'s `requestMediaDataWhenReady` / `isReadyForMore`
/// readiness — so it fills the renderer's queue without runaway decode, and the
/// `AVSampleBufferRenderSynchronizer` is the master clock. Each emitted frame
/// carries the file's real PTS (best-effort timestamp × stream timebase → CMTime),
/// so the synchronizer and the Metal frameQueue (pts ≤ clock) select correctly.
/// Frames convert to the file's resolved 10-bit biplanar format. Seeking is av_seek_frame to
/// the keyframe + avcodec_flush_buffers + decode-forward to the target.
///
/// Lifecycle/currency matches Stage 1: gated by the engine's session token
/// (injected per arm()), never a per-source flag (that caused the Stage 1 race).
/// The source persists for the file's lifetime; each play/seek re-arms the pump
/// with a fresh token. All libav state is touched only on `pumpQueue` (decode +
/// seek + teardown), never concurrently.
///
/// Note: it deliberately does NOT conform to the bare `FrameSource` protocol
/// (`start()`/`stop()`). Unlike the AVFoundation source (recreated per seek, with a
/// fixed currency baked in at init), this one is PERSISTENT (re-opening the
/// container per scrub would be wasteful) and re-armed with a fresh seek target +
/// session token each time — `arm(fromSeconds:isCurrent:)`. The engine drives it
/// concretely; the seam still holds (frames leave via `onVideoFrame` to the same
/// consumers), the entry shape is just richer.
public final class LibavFrameSource: @unchecked Sendable {

    /// `noDecoder` names the codec (libav's short name and its descriptor's long name, which exist for every codec even
    /// when this build has no decoder for it), for the window's error (`UnsupportedCodec`, J2K audit Stage 0). `open`
    /// carries libav's return code (`avformat_open_input` / `avformat_find_stream_info`), which the window's other error
    /// turns into plain words (`OpenFailure`).
    public enum LibavError: Error { case open(code: Int32), noVideoStream, noDecoder(name: String, longName: String?), decoderOpen,
                                 macCannotDecode(SPSFormat) }

    /// Color/format facts read from the stream — the engine uses `declaredRange` to
    /// set its range flag. `hasAudio` reports whether an audio decode path would be
    /// needed (Stage 3a is video-only).
    public struct StreamInfo: Sendable {
        public let width: Int
        public let height: Int
        /// What the SOURCE declared — THREE STATES, and `.untagged` is a real answer meaning
        /// *the file did not say*, not a synonym for legal.
        ///
        /// ⚠️ **THIS REPLACED AN `isFullRange: Bool` AND THE BOOL IS NOT COMING BACK.** libav has
        /// three range states and this struct used to have two, so `UNSPECIFIED` and `MPEG` both
        /// arrived as `false` and the libav path could never reach
        /// `MediaInspector.SourceColorRange.untagged` — the AVFoundation path could, which is what
        /// made it a defect rather than a simplification. Same three-state honesty as
        /// `DeclaredPixelAspect`, `LayoutConfidence`, `CaptionDataPresence` and `KeychainRead`.
        public let declaredRange: MediaInspector.SourceColorRange
        public let hasAudio: Bool
        public let rangeName: String
        public let sourcePixelFormat: String
        public let matrixName: String
        // Container-sourced facts the engine needs when AVFoundation can't open the
        // file at all (MXF) — for the UI (duration/size/fps) and layer colorspace.
        public let durationSeconds: Double
        public let frameRate: Double
        public let codecName: String
        public let primariesCode: Int?   // CICP (libav enum rawValue == CICP)
        public let transferCode: Int?
        public let matrixCode: Int?
        /// Start timecode as libav formats it (HH:MM:SS:FF, ';FF' for drop-frame) —
        /// the MXF Material Package TC. Nil if the file carries none.
        public let startTimecode: String?

        /// Full range only. ⚠️ **`.untagged` is FALSE here, and that is a LOSS, not a default** —
        /// this getter re-collapses the three states on purpose, so that reaching for it reads as
        /// a deliberate choice at the call site rather than as the only route available. Callers
        /// that need to tell "the file said legal" from "the file said nothing" must read
        /// `declaredRange`. Same shape and same reasoning as `KeychainRead.value`.
        public var isFullRange: Bool { declaredRange == .full }
        /// The range above came from libav's DECODER, not the container: the container stated none
        /// (`color_range` unspecified before `avformat_find_stream_info`) and the decoder filled one in
        /// while probing. MEASURED: ProRes in a `.mov` with an `nclc` box reads 0 before and 1 (MPEG)
        /// after; the MXFs read 1 before and after, from their descriptor. The inspector says "assumed"
        /// (`applyLibavMetadata`), as the chain readout does for an assumed axis. The render decision is
        /// unchanged: `declaredRange` still drives it, and an assumed legal range expands as untagged does.
        public let rangeAssumed: Bool
        /// One frame, exactly: the inverse of libav's guessed rate as a rational (1001/24000 s at 23.976), for the
        /// engine's frame grid (`FrameGrid`). nil when libav has no rate.
        public let frameDuration: CMTime?
        /// The VIDEO stream's frame count: its `nb_frames` when the container states it, else its own duration over
        /// one frame; nil when neither is known (the engine then counts from `durationSeconds`, the container's,
        /// which can include audio past the last picture).
        public let videoFrameCount: Int?
        /// Which of the above `videoFrameCount` came from, for the `[STEP]` line.
        public let videoFrameCountBasis: String
        /// The video stream's display matrix (`AV_PKT_DATA_DISPLAYMATRIX`, nine int32, 16.16): a `.mov`'s track matrix as
        /// libav read it. nil when the stream carries none (MXF has no such field). The engine reduces it to a
        /// `PictureOrientation`, which the renderer applies (docs/BUGS.md, iPhone clips, 2026-10-29).
        public let displayMatrix: [Int32]?
        /// H.264 in MXF only. Sony's names for color no CICP code covers ("S-Gamut3.Cine", "S-Log3"), for the Inspector; the
        /// codes beside them are then nil, and the picture is drawn as Rec. 709.
        public var cameraPrimaries: String? = nil
        public var cameraTransfer: String? = nil
        /// H.264 in MXF only: the readout's Tags line, where the MXF and the stream disagree or the color has a camera name.
        public var colorNote: String? = nil
    }

    public var onVideoFrame: ((CMSampleBuffer) -> Void)?

    /// The CURRENT session's read stopped before the end of the file (`LibavReadTracker.failure`); never for the end of the
    /// file, a skipped bad packet or a superseded session. Called on the pump queue after the pump has stopped. Set before `arm`.
    public var onReadFailure: ((LibavReadTracker.Failure) -> Void)?

    /// The display queue's backpressure, as `FileFrameSource.sinkGate`. Set by the owner before `arm`.
    public var sinkGate: VideoSinkGate?

    #if MANIFOLD_CARDCLOCK
    /// The freeze watch (`PumpWatch`, pre-ship removal). Set by the owner before `arm`.
    public var pumpWatch: PumpWatch?
    #endif

    /// The pacing renderer's watchdog (`PacingRendererWatchdog.swift`): arms and callbacks. Set by the owner before `arm`.
    public var activity: RendererActivity?
    /// The current session's currency check, kept so the watchdog can re-arm without a seek (`rearm`).
    private var armedIsCurrent: (@Sendable () -> Bool)?

    private let url: URL
    /// Decoded CVPixelBuffer format — the SAME parameter `FileFrameSource` carries: the file's
    /// resolved format (`FileChromaProbe`), `x422` for HQX, `x444` for 4:4:4 (Stage 3b S2).
    private let pixelFormat: OSType
    /// The file's own video format description (a `.mov`'s, read by AVFoundation), for the DNxHR
    /// 4:4:4 plug-in route; nil for MXF. See `DNxHRVideoToolboxDecoder.init`.
    private let fileFormatDescription: CMVideoFormatDescription?
    /// Provides the readiness backpressure that paces the pump — same as the AVF source.
    private let pacingRenderer: AVSampleBufferVideoRenderer
    private let pumpQueue: DispatchQueue

    // libav state. Opened on the main actor in `open()`, then only touched on
    // `pumpQueue` (decode/seek) and freed there + in deinit — never concurrently.
    private var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
    private var codecCtx: UnsafeMutablePointer<AVCodecContext>?
    private var pkt: UnsafeMutablePointer<AVPacket>?
    private var frame: UnsafeMutablePointer<AVFrame>?
    private var videoStreamIndex: Int32 = -1
    private var timeBase = AVRational(num: 1, den: 600)
    private var startTimeTicks: Int64 = 0
    private var pool: CVPixelBufferPool?

    /// The VideoToolbox route for DNxHR 4:4:4 — nil for every other file, and nil for a 4:4:4 file
    /// once the route has failed at runtime. See `nextFrame()`.
    private var vtDecoder: DNxHRVideoToolboxDecoder?
    /// Said once, not per frame.
    private var vtFallbackAnnounced = false
    /// The ProRes VideoToolbox route — ONLY for ProRes in a file the engine asks it for (an MXF, or a `.mov`
    /// routed here because AVFoundation could not see its video track, `ContainerSlackRoute`); nil for every
    /// other file and codec, and after a failure. Separate from `vtDecoder` so the DNxHR route is untouched.
    /// See `ProResVideoToolboxDecoder`.
    private let proResVideoToolbox: Bool
    /// MXF: tag and check the route's buffers as libav's decoder did (`FrameEngine.proResHeaderColor(for:)`).
    private let proResHeaderColor: Bool
    private var proResDecoder: ProResVideoToolboxDecoder?
    private var proResFallbackAnnounced = false
    private var proResFormatConfirmed = false
    /// H.264 in MXF, which FFmpeg here can't decode: `codecCtx` stays nil and this is the only decoder. nil for every other file.
    private let h264: MXFH264?
    private var h264Decoder: H264PacketDecoder?
    /// The requested format is CONFIRMED on the first frame rather than assumed. See `nextFrame()`.
    private var vtFormatConfirmed = false
    /// The colour the CONTAINER states (the video stream's `codecpar`, read at open). Every buffer is tagged with
    /// it where it states an axis, on both decode routes (`ContainerColorPolicy`, decided 2026-10-12).
    private var containerColor: LibavPixelConversion.ContainerColor?
    /// The first decoded frame is compared with the container once per file: one `[LIBAV-COLOR]` line, and
    /// `onColorDisagreement` when they differ. pumpQueue only.
    private var containerChecked = false
    /// The readout's Tags line when the container and the decoder disagree. Called at most once per file, from the
    /// pump queue; the engine hops to main.
    public var onColorDisagreement: ((String) -> Void)?
    /// What the FILE declared, kept so the buffer range can revert to it if the VT route falls back.
    private var declaredRangeAtOpen: MediaInspector.SourceColorRange = .untagged
    private let bufferRangeLock = NSLock()
    private var _bufferColorRange: MediaInspector.SourceColorRange = .untagged
    private var _pictureCaveat: String?
    private var routeChanged: (() -> Void)?

    /// **The range of the PIXELS THIS SOURCE IS PRODUCING**, which is not always the range the
    /// FILE declares — and the difference is the whole reason this property exists.
    ///
    /// ⚠️ **THIS IS NOT `StreamInfo.declaredRange` AND MUST NOT BE CONFLATED WITH IT.**
    /// `declaredRange` is the truth about the FILE and feeds the inspector's Range row; it is
    /// correct and does not change. This is the truth about the BUFFER and feeds the render
    /// decision. On every path but one they are identical, which is why one value served both
    /// until now:
    ///
    /// | path | buffer carries | so this returns |
    /// |---|---|---|
    /// | libav + swscale (everything today) | the source's own codes, unconverted | `declaredRange` |
    /// | the DNxHR 4:4:4 VideoToolbox route | **legal**, because VT compresses full→legal on the way to a VIDEO-RANGE pixel format | `.videoLegal` |
    ///
    /// MEASURED on `Mixed Captions.mxf` frame 10: asked for `x420` VideoToolbox returns luma
    /// 78…908, asked for `xf20` it returns 16…987 — and 64 + 16×876/1023 = 77.7, 64 + 987×876/1023
    /// = 909. The compression is exact, so the buffer really is legal and the shader was expanding
    /// it a second time (lifted blacks, compressed highlights).
    public var bufferColorRange: MediaInspector.SourceColorRange {
        bufferRangeLock.lock(); defer { bufferRangeLock.unlock() }; return _bufferColorRange
    }

    /// Why this file's picture cannot be trusted, or nil when it can.
    ///
    /// ⚠️ **NON-NIL MEANS "WE ARE DECODING THIS WRONG AND WE KNOW IT".** Today the one producer is
    /// DNxHR 4:4:4 on a machine without Pro Video Formats: libav refuses the variable ACT flag and
    /// returns green and magenta. The file is fine; our decoder is not. See
    /// `DNxHRVideoToolboxDecoder.PictureCaveat`.
    ///
    /// ⚠️ **IT IS THE EXACT COMPLEMENT OF THE VT ROUTE AND CANNOT COEXIST WITH IT.** Both are set
    /// from one branch on `vtDecoder == nil`, so a machine where the routing works never sees this
    /// and a machine where it does not always does.
    public var pictureCaveat: String? {
        bufferRangeLock.lock(); defer { bufferRangeLock.unlock() }; return _pictureCaveat
    }

    /// Fired when the decode route changes mid-file — which happens exactly once, if the VT route
    /// falls back to libav. Both `bufferColorRange` and `pictureCaveat` change together at that
    /// moment, so one notification covers both. Called from the decode pump.
    public func onDecodeRouteChanged(_ handler: @escaping () -> Void) {
        bufferRangeLock.lock(); routeChanged = handler; bufferRangeLock.unlock()
    }

    /// Set both route-derived facts together. They are always decided by the same branch, so
    /// setting them separately would make it possible for them to disagree.
    private func setRouteState(bufferRange: MediaInspector.SourceColorRange, caveat: String?) {
        bufferRangeLock.lock()
        let changed = _bufferColorRange != bufferRange || _pictureCaveat != caveat
        _bufferColorRange = bufferRange
        _pictureCaveat = caveat
        let handler = routeChanged
        bufferRangeLock.unlock()
        if changed { handler?() }
    }
    private var width = 0
    private var height = 0
    /// After a seek, frames earlier than this (seconds) are decoded-and-discarded so
    /// playback resumes exactly at the target. pumpQueue-only. -1 = no skip pending.
    private var skipToSeconds: Double = -1
    /// What this session has read, and how it ended. pumpQueue-only after `open()`.
    private var readTracker = LibavReadTracker()

    // AVERROR codes (macros that don't import to Swift): AVERROR(EAGAIN) = -EAGAIN;
    // AVERROR_EOF = -FFERRTAG('E','O','F',' ').
    private static let errEAGAIN: Int32 = -Int32(EAGAIN)
    private static let errEOF: Int32 = {
        let tag = UInt32(UInt8(ascii: "E")) | (UInt32(UInt8(ascii: "O")) << 8)
            | (UInt32(UInt8(ascii: "F")) << 16) | (UInt32(UInt8(ascii: " ")) << 24)
        return -Int32(bitPattern: tag)
    }()

    public init(url: URL,
                pixelFormat: OSType,
                fileFormatDescription: CMVideoFormatDescription? = nil,
                proResVideoToolbox: Bool = false,
                proResHeaderColor: Bool = false,
                h264: MXFH264? = nil,
                pacingRenderer: AVSampleBufferVideoRenderer,
                pumpQueue: DispatchQueue) {
        self.url = url
        self.pixelFormat = pixelFormat
        self.fileFormatDescription = fileFormatDescription
        self.proResVideoToolbox = proResVideoToolbox
        self.proResHeaderColor = proResHeaderColor
        self.h264 = h264
        self.pacingRenderer = pacingRenderer
        self.pumpQueue = pumpQueue
    }

    deinit { freeContexts() }

    /// Open the container + decoder and read the stream facts (color, timebase,
    /// start time, audio presence). Cheap (no decode). Called synchronously by the
    /// engine so it can set its range flag before playback. Throws on failure.
    public func open() throws -> StreamInfo {
        var ctx: UnsafeMutablePointer<AVFormatContext>? = nil
        let openCode = avformat_open_input(&ctx, url.path, nil, nil)
        guard openCode == 0, ctx != nil else { throw LibavError.open(code: openCode) }
        // What the CONTAINER states, read before the stream-info probe lets a decoder fill it in.
        let containerRange: AVColorRange = {
            for i in 0..<Int(ctx!.pointee.nb_streams) {
                if let p = ctx!.pointee.streams[i]?.pointee.codecpar, p.pointee.codec_type == AVMEDIA_TYPE_VIDEO {
                    return p.pointee.color_range
                }
            }
            return AVCOL_RANGE_UNSPECIFIED
        }()
        let infoCode = avformat_find_stream_info(ctx, nil)
        guard infoCode >= 0 else { avformat_close_input(&ctx); throw LibavError.open(code: infoCode) }

        var vIdx: Int32 = -1
        var hasAudio = false
        var par: UnsafeMutablePointer<AVCodecParameters>? = nil
        var stream: UnsafeMutablePointer<AVStream>? = nil
        for i in 0..<Int(ctx!.pointee.nb_streams) {
            guard let st = ctx!.pointee.streams[i] else { continue }
            let type = st.pointee.codecpar.pointee.codec_type
            if type == AVMEDIA_TYPE_VIDEO, vIdx < 0 {
                vIdx = Int32(i); par = st.pointee.codecpar; stream = st
            } else if type == AVMEDIA_TYPE_AUDIO {
                hasAudio = true
            }
        }
        guard vIdx >= 0, let par, let stream else { avformat_close_input(&ctx); throw LibavError.noVideoStream }

        containerColor = LibavPixelConversion.ContainerColor(par)
        let cid = par.pointee.codec_id
        var cctxOpt: UnsafeMutablePointer<AVCodecContext>?
        if h264 == nil {
            guard let codec = avcodec_find_decoder(cid) else {
                avformat_close_input(&ctx)
                throw LibavError.noDecoder(name: String(cString: avcodec_get_name(cid)),
                                           longName: avcodec_descriptor_get(cid)?.pointee.long_name.map { String(cString: $0) })
            }
            guard let cctx = avcodec_alloc_context3(codec) else { avformat_close_input(&ctx); throw LibavError.decoderOpen }
            avcodec_parameters_to_context(cctx, par)
            // Multithreaded decode: HQX frame/slice-threads give ~11×, so the 4K 10-bit decode
            // cost stops contending with the render pipeline (locks 23.976fps). BUT thread_count=0
            // (= one thread per core) saturated EVERY core at decode priority, starving the Metal
            // scope-compute completion callbacks — they waited ~190ms for a free GCD thread,
            // landing the scopes ~5 frames behind the picture. Leave ONE core free so completion
            // callbacks + UI get scheduled promptly. Re-verify 24fps holds: decode has ample
            // headroom (one fewer worker on an N-core machine), and the freed core removes the
            // scope-latency starvation. (Cores−1, floor 1.)
            let decodeThreads = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
            cctx.pointee.thread_count = Int32(decodeThreads)
            print("FrameEngine: libav decode threads = \(decodeThreads) (of \(ProcessInfo.processInfo.activeProcessorCount) cores)")
            cctxOpt = cctx
            guard avcodec_open2(cctx, codec, nil) == 0 else {
                avcodec_free_context(&cctxOpt); avformat_close_input(&ctx); throw LibavError.decoderOpen
            }
        }

        // ── THE ROUTE DECISION. Once per file, and this is the ONLY place it is made. ──
        //
        // ⚠️ ONE PROFILE: DNxHR 4:4:4 (libav profile 5 → CID 1270), and only when Apple's plug-in
        // decoder is actually present. HQX and everything else stay on libav, which decodes them
        // correctly today. When Pro Video Formats is absent this is false and the file takes
        // exactly the path it takes today — unchanged behaviour, not a regression.
        //
        // ⚠️ THE libav DECODER IS OPENED ABOVE REGARDLESS, INCLUDING FOR FILES THAT TAKE THIS
        // ROUTE. It is the runtime fallback: if the session dies mid-file, `nextFrame()` hands the
        // very packet that failed to `avcodec_send_packet` and carries on. Skipping `avcodec_open2`
        // to save the allocation would remove the only thing that keeps a dead deck off screen.
        // ⚠️ ONE CONDITION, TWO OUTCOMES, AND THAT IS HOW THE ROUTING AND THE WARNING STAY
        // MUTUALLY EXCLUSIVE. `isProfile444` is a fact about the FILE. Inside it, either we get a
        // working plug-in decoder or we do not, and `vtDecoder == nil` decides which of the two
        // halves applies. There is no path on which both fire and none on which neither does.
        //
        // ⚠️ AND THE TEST IS THE PROFILE, NEVER libav's WARNING TEXT. `Unsupported: variable ACT
        // flag.` is decoder log output with no stability guarantee and is not reachable as a value.
        if DNxHRVideoToolboxDecoder.isProfile444(codecID: cid, profile: par.pointee.profile) {
            if ProVideoDecoderAvailability.isAvailable {
                self.vtDecoder = DNxHRVideoToolboxDecoder(width: par.pointee.width,
                                                          height: par.pointee.height,
                                                          pixelFormat: pixelFormat,
                                                          fileFormatDescription: fileFormatDescription)
            }
            if self.vtDecoder == nil {
                // Either the package is absent, or it is present and the session would not open.
                // Both land here, because both mean the same thing to the person watching: libav
                // is about to decode this and the colour will be wrong.
                print("[DNX-VT] DNxHR 4:4:4 with no usable plug-in decoder — libav will decode it "
                    + "and the color will be wrong. Telling the user.")
            }
        }
        // ── THE PRORES ROUTE: asked for by the engine, never decided here ──
        // An MXF, or a file `ContainerSlackRoute` sent to libav, arrives with the flag set; only its ProRes
        // takes the route (DNx and every other codec keep the decode they had). The libav decoder opened
        // above stays as the fallback, exactly as for DNxHR.
        if proResVideoToolbox, cid == AV_CODEC_ID_PRORES {
            proResDecoder = ProResVideoToolboxDecoder(par, pixelFormat: pixelFormat)
            if proResDecoder == nil {
                print("[PRORES-VT] no VideoToolbox session for this stream — libav's software ProRes decoder "
                    + "will decode it")
            }
        }

        self.fmtCtx = ctx
        self.codecCtx = cctxOpt
        self.h264Decoder = h264.map { H264PacketDecoder($0, pixelFormat: pixelFormat) }
        self.pkt = av_packet_alloc()
        self.frame = av_frame_alloc()
        self.videoStreamIndex = vIdx
        self.timeBase = stream.pointee.time_base
        let st = stream.pointee.start_time
        self.startTimeTicks = (st == Int64.min) ? 0 : st     // AV_NOPTS_VALUE → 0
        // H.264: the SPS's size, its crop applied. FFmpeg's is the coded one for a Sony HD clip (1088).
        self.width = h264?.picture.width ?? Int(par.pointee.width)
        self.height = h264?.picture.height ?? Int(par.pointee.height)

        let range = par.pointee.color_range
        let srcPix = h264 != nil ? "yuv422p10 (SPS)" : av_get_pix_fmt_name(AVPixelFormat(par.pointee.format)).map { String(cString: $0) } ?? "?"

        // Container facts for the AVFoundation-blind (MXF) load path.
        let durTicks = ctx!.pointee.duration
        let durationSeconds = (durTicks == Int64.min) ? 0 : Double(durTicks) / 1_000_000
        // MXF often leaves avg_frame_rate unset; av_guess_frame_rate falls back to
        // r_frame_rate / codec timebase so we get 23.976 like the .mov path.
        let fr = av_guess_frame_rate(ctx, stream, nil)
        let frameRate = fr.den != 0 ? Double(fr.num) / Double(fr.den) : 0
        let frameDuration: CMTime? = (fr.num > 0 && fr.den > 0)
            ? CMTime(value: CMTimeValue(fr.den), timescale: CMTimeScale(fr.num)) : nil
        let (videoFrameCount, videoFrameCountBasis): (Int?, String) = {
            if stream.pointee.nb_frames > 0 { return (Int(stream.pointee.nb_frames), "stream nb_frames") }
            let d = stream.pointee.duration
            if d > 0, d != Int64.min, let fd = frameDuration {
                let seconds = Double(d) * Double(stream.pointee.time_base.num) / Double(stream.pointee.time_base.den)
                return (Int((seconds / fd.seconds).rounded()), "stream duration")
            }
            return (nil, "container duration")
        }()
        LibavDeclaredEnd.readOnly(vIdx, of: ctx!)
        readTracker = LibavDeclaredEnd.tracker(ctx!, stream, url: url, frameDuration: frameDuration?.seconds ?? 0)
        var codecName = String(cString: avcodec_get_name(cid))
        if codecName == "dnxhd" { codecName = "DNxHR" }
        if let h264 { codecName = "H.264 \(h264.format.profileName)" }
        func cicp(_ raw: some BinaryInteger) -> Int? {   // 0 reserved, 2 unspecified → nil
            let v = Int(raw); return (v == 0 || v == 2) ? nil : v
        }
        // Start timecode: libav's mxf demuxer surfaces the MATERIAL PACKAGE TC at the
        // format metadata "timecode" (pre-formatted, drop-frame ';' handled). Fall
        // back to a stream-level "timecode" (e.g. MOV tmcd) for robustness.
        var startTimecode: String? = av_dict_get(ctx!.pointee.metadata, "timecode", nil, 0)
            .map { String(cString: $0.pointee.value) }
        if startTimecode == nil {
            for i in 0..<Int(ctx!.pointee.nb_streams) {
                if let st = ctx!.pointee.streams[i],
                   let e = av_dict_get(st.pointee.metadata, "timecode", nil, 0) {
                    startTimecode = String(cString: e.pointee.value); break
                }
            }
        }
        // RANGE — libav first, and the container consulted ONLY when libav said nothing.
        //
        // ⚠️ libav is NOT uniformly blind here and must not be treated as if it were: `mxfdec`
        // maps the CDCIDescriptor's Black/WhiteRefLevel correctly, and was right on every fixture
        // where it spoke. It is silent only for the RGBADescriptor (4:4:4 DNxHR), whose
        // ComponentMin/MaxRef it does not read. So the fallback FILLS SILENCE and never overrides
        // a stated answer — the two can never disagree, because the second reader is not asked
        // unless the first abstained. See MXFDeclaredRange for why that is deliberate.
        var declaredRange: MediaInspector.SourceColorRange
        var rangeProvenance: String
        let rangeAssumed = (range == AVCOL_RANGE_JPEG || range == AVCOL_RANGE_MPEG)
            && containerRange == AVCOL_RANGE_UNSPECIFIED
        switch range {
        case AVCOL_RANGE_JPEG:
            declaredRange = .full;       rangeProvenance = rangeAssumed ? "libav decoder; the container states none" : "libav"
        case AVCOL_RANGE_MPEG:
            declaredRange = .videoLegal; rangeProvenance = rangeAssumed ? "libav decoder; the container states none" : "libav"
        default:
            declaredRange = MXFDeclaredRange.read(url: url)
            rangeProvenance = declaredRange == .untagged
                ? "libav silent, container declares nothing"
                : "libav silent, MXF picture descriptor"
        }

        var codes = (primaries: Int(par.pointee.color_primaries.rawValue), transfer: Int(par.pointee.color_trc.rawValue),
                     matrix: Int(par.pointee.color_space.rawValue))
        var note: String?
        if let h264 {
            // No decoder filled anything in, so what is above is the MXF's own statement (`MXFRange`).
            let mxf: Bool? = declaredRange == .untagged ? nil : declaredRange == .full
            let range = MXFRange.resolve(container: mxf, stream: h264.streamFullRange, sLog: h264.camera.isSLog)
            declaredRange = range.fullRange.map { $0 ? .full : .videoLegal } ?? .untagged
            rangeProvenance = range.note ?? (mxf == nil ? "the MXF states none; the stream's flag" : "the MXF")
            // Each axis: the MXF's statement, else the stream's, as the buffers are tagged.
            let stream = h264.streamCodes, stated = codes
            codes = (ContainerColorPolicy.resolve(container: stated.primaries, decoder: stream.primaries, .primaries),
                     ContainerColorPolicy.resolve(container: stated.transfer, decoder: stream.transfer, .transfer),
                     ContainerColorPolicy.resolve(container: stated.matrix, decoder: stream.matrix, .matrix))
            let differ = ContainerColorPolicy.disagreements(container: stated, decoder: stream)
            let camera = [h264.camera.transferName, h264.camera.primariesName].compactMap { $0 }
            note = [ContainerColorPolicy.readout(differ, decoder: "H.264"), range.note,
                    camera.isEmpty ? nil : camera.joined(separator: " / ") + ", shown as Rec. 709"]
                .compactMap { $0 }.joined(separator: " · ")
            print("[H264-MXF] range \(declaredRange.displayName) (\(rangeProvenance)) · color \(codes.primaries)-\(codes.transfer)-\(codes.matrix)"
                + " · camera \(camera.isEmpty ? "states none" : camera.joined(separator: " / "))")
        }

        // ⚠️ THE RENDER DECISION FOLLOWS THE BUFFER; THE INSPECTOR KEEPS FOLLOWING THE FILE.
        // `declaredRange` goes into StreamInfo untouched. This is the separate, parallel fact —
        // and note the default is `declaredRange`, so every path that is not the VT route behaves
        // EXACTLY as it does today. The absence of a conversion means "nothing changed", never a
        // new default.
        declaredRangeAtOpen = declaredRange
        setRouteState(
            bufferRange: vtDecoder != nil ? .videoLegal : declaredRange,
            caveat: DNxHRVideoToolboxDecoder.isProfile444(codecID: cid, profile: par.pointee.profile)
                    && vtDecoder == nil ? DNxHRVideoToolboxDecoder.PictureCaveat.short : nil)

        return StreamInfo(
            width: width, height: height,
            declaredRange: declaredRange,
            hasAudio: hasAudio,
            rangeName: "\(declaredRange.displayName) (\(rangeProvenance))",
            sourcePixelFormat: srcPix,
            matrixName: Self.matrixName(par.pointee.color_space),
            durationSeconds: durationSeconds,
            frameRate: frameRate,
            codecName: codecName,
            primariesCode: cicp(codes.primaries),
            transferCode: cicp(codes.transfer),
            matrixCode: cicp(codes.matrix),
            startTimecode: startTimecode,
            rangeAssumed: rangeAssumed,
            frameDuration: frameDuration,
            videoFrameCount: videoFrameCount,
            videoFrameCountBasis: videoFrameCountBasis,
            displayMatrix: Self.displayMatrix(par),
            cameraPrimaries: h264?.camera.primariesName,
            cameraTransfer: h264?.camera.transferName,
            colorNote: note?.isEmpty == false ? note : nil)
    }

    /// The stream's display matrix from its coded side data, or nil. Read from the parameters, which is where the
    /// demuxer puts it (FFmpeg 7+: `AVCodecParameters.coded_side_data`).
    private static func displayMatrix(_ par: UnsafeMutablePointer<AVCodecParameters>) -> [Int32]? {
        guard let sd = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data,
                                               AV_PKT_DATA_DISPLAYMATRIX),
              sd.pointee.size >= 9 * MemoryLayout<Int32>.size, let data = sd.pointee.data
        else { return nil }
        return data.withMemoryRebound(to: Int32.self, capacity: 9) { Array(UnsafeBufferPointer(start: $0, count: 9)) }
    }

    /// Seek to `time` and arm the continuous decode pump for this session. The pump
    /// is paced by the renderer's readiness (identical to the AVF source) and gated
    /// by `isCurrent` (the engine's session token) so rapid seek/stop churn is safe.
    /// Must be called after the engine has stopped the renderer's prior arm.
    public func arm(fromSeconds time: Double, isCurrent: @escaping @Sendable () -> Bool) {
        // Seek runs on pumpQueue BEFORE the first pump pull (serial queue ordering).
        pumpQueue.async { [weak self] in self?.seekOnPump(toSeconds: time) }
        armedIsCurrent = isCurrent
        armRequest(isCurrent: isCurrent)
    }

    /// Re-arm the current session's request WITHOUT a seek: the decoder carries on where it was. For the renderer watchdog,
    /// after it has stopped and flushed a stalled renderer (`FrameEngine.recoverPacingRenderer`). No-op before the first arm.
    public func rearm() {
        guard let isCurrent = armedIsCurrent else { return }
        armRequest(isCurrent: isCurrent)
    }

    private func armRequest(isCurrent: @escaping @Sendable () -> Bool) {
        let renderer = pacingRenderer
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
        // A local function so a parked pump can be resumed with the same body (`FileFrameSource.start`).
        func pump(_ source: LibavFrameSource?) {
            activity?.callback()
            #if MANIFOLD_CARDCLOCK
            watch?.callback()
            #endif
            // Superseded / deallocated: bow out WITHOUT stopping the shared renderer
            // (the new session already re-armed it) — the Stage 1 race fix.
            guard let source, current() else {
                #if MANIFOLD_CARDCLOCK
                watch?.exit(source == nil ? .released : .superseded)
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
                // The window's queue is full: park, don't decode (`VideoSinkGate`).
                if let gate, !gate.hasRoom {
                    #if MANIFOLD_CARDCLOCK
                    watch?.exit(.parked)
                    gate.park { [weak source] in watch?.resumed(); queue.async { pump(source) } }
                    #else
                    gate.park { [weak source] in queue.async { pump(source) } }
                    #endif
                    return
                }
                guard let sb = source.nextFrame(isCurrent: current) else {
                    // H.264 looking for a good frame gives up when a seek or a new file takes over: not the end of anything.
                    if source.h264 != nil, !current() {
                        #if MANIFOLD_CARDCLOCK
                        watch?.exit(.superseded)
                        #endif
                        return
                    }
                    #if MANIFOLD_CARDCLOCK
                    watch?.exit(.endOfStream, detail: "libav nextFrame returned nil")
                    #endif
                    activity?.ended()
                    renderer.stopRequestingMediaData()
                    // The end of the file, or a read that stopped short of it (docs/BUGS.md, "a file that stops decoding
                    // partway"). `current()`: a seek or a close that landed meanwhile owns the window now.
                    if current() {
                        if let failure = source.readTracker.failure() { failed?(failure) }
                        else if let note = source.readTracker.endNote() { NSLog("[PLAYBACK] video read to the end with errors: %@", note) }
                    }
                    return
                }
                if let recovered = source.readTracker.frame(at: CMSampleBufferGetPresentationTimeStamp(sb).seconds,
                                                            duration: CMSampleBufferGetDuration(sb).seconds) {
                    NSLog("[PLAYBACK] video: %@", recovered)
                }
                emit?(sb)
                #if MANIFOLD_CARDCLOCK
                watch?.emitted(pts: CMSampleBufferGetPresentationTimeStamp(sb).seconds)
                #endif
            }
            #if MANIFOLD_CARDCLOCK
            if renderer.status == .failed { watch?.noteFailed { String(describing: renderer.error) } }
            watch?.exit(.notReady)
            #endif
        }
        renderer.requestMediaDataWhenReady(on: pumpQueue) { [weak self] in pump(self) }
    }

    /// Stop the pump and free libav resources. The renderer is stopped by the engine
    /// (ordered, main actor); this frees the C contexts on pumpQueue so it can't
    /// overlap an in-flight decode. Idempotent (deinit also frees as a safety net).
    public func stop() {
        pumpQueue.async { [weak self] in self?.freeContexts() }
    }

    private func freeContexts() {
        if codecCtx != nil { avcodec_free_context(&codecCtx) }
        if fmtCtx != nil { avformat_close_input(&fmtCtx) }
        if pkt != nil { av_packet_free(&pkt) }
        if frame != nil { av_frame_free(&frame) }
        // Watchdogged — see DNxHRVideoToolboxDecoder.shutdown(). Bounded at 3 s even if the
        // decoder process has died, so closing a file can never stall the deck indefinitely.
        vtDecoder?.shutdown()
        vtDecoder = nil
        proResDecoder?.shutdown()
        proResDecoder = nil
        h264Decoder?.shutdown()
        h264Decoder = nil
        pool = nil
    }

    // MARK: - Decode + seek (pumpQueue only)

    private func seekOnPump(toSeconds time: Double) {
        readTracker.begin(at: time)
        guard let fmtCtx else { return }
        let target = startTimeTicks
            + Int64((time * Double(timeBase.den) / Double(timeBase.num)).rounded())
        av_seek_frame(fmtCtx, videoStreamIndex, target, AVSEEK_FLAG_BACKWARD)
        if let codecCtx { avcodec_flush_buffers(codecCtx) }
        skipToSeconds = time
    }

    /// Decode the next video frame and convert it, discarding frames before a pending
    /// seek target. Returns nil at end-of-stream. Robust send/receive loop (works for
    /// intra DNxHR and reordered codecs alike).
    private func nextFrame(isCurrent: () -> Bool) -> CMSampleBuffer? {
        if h264Decoder != nil { return nextFrameViaH264(isCurrent: isCurrent) }
        guard let fmtCtx, let codecCtx, let pkt, let frame else { return nil }
        // ⚠️ ONE Bool TEST — this is the whole per-frame cost on files that do not take the route.
        if vtDecoder != nil, let sb = nextFrameViaVideoToolbox() { return sb }
        if proResDecoder != nil, let sb = nextFrameViaProRes() { return sb }
        while true {
            let ret = avcodec_receive_frame(codecCtx, frame)
            if ret == 0 {
                let ts = frame.pointee.best_effort_timestamp != Int64.min
                    ? frame.pointee.best_effort_timestamp : frame.pointee.pts
                let sec = ptsSeconds(ts)
                if skipToSeconds >= 0, sec + 1e-6 < skipToSeconds {
                    av_frame_unref(frame); continue            // pre-target: discard
                }
                skipToSeconds = -1
                let sb = convert(frame, pts: ptsCMTime(ts), duration: durationCMTime(frame))
                av_frame_unref(frame)
                if sb == nil { readTracker.ended(-Int32(ENOMEM)) }   // no picture buffer: ends the pump, so say so
                return sb
            }
            if ret != Self.errEAGAIN { readTracker.ended(ret); return nil }   // drained, or an unexpected decode error
            // Decoder wants input: feed one packet (NULL at input EOF to drain).
            let rret = av_read_frame(fmtCtx, pkt)
            if rret < 0 { readTracker.ended(rret); _ = avcodec_send_packet(codecCtx, nil); continue }
            if pkt.pointee.stream_index == videoStreamIndex { send(pkt, to: codecCtx) }
            av_packet_unref(pkt)
        }
    }

    /// Hand libav a packet. One it refuses is damaged: counted for the log, and the next packet carries on.
    private func send(_ pkt: UnsafeMutablePointer<AVPacket>, to codecCtx: UnsafeMutablePointer<AVCodecContext>) {
        let ret = avcodec_send_packet(codecCtx, pkt)
        if ret < 0, ret != Self.errEAGAIN, ret != Self.errEOF { readTracker.packetFailed(ret) }
    }

    /// The DNxHR 4:4:4 route: read compressed packets with libav, decode them with Apple's plug-in.
    ///
    /// ⚠️ **NOTHING ELSE MOVES.** The demux, the range read, the ANC caption scan, the audio
    /// tracks, the geometry and the clean aperture all still come from libav exactly as before —
    /// this changes the destination of the compressed packet and nothing else.
    ///
    /// Returns nil to mean **"fall back"**, having already disabled the route and pushed the
    /// offending packet into the libav decoder, so the caller's normal loop picks up seamlessly.
    private func nextFrameViaVideoToolbox() -> CMSampleBuffer? {
        guard let fmtCtx, let codecCtx, let pkt, let decoder = vtDecoder else { return nil }
        while true {
            let rret = av_read_frame(fmtCtx, pkt)
            if rret < 0 { readTracker.ended(rret); return nil }   // let the libav loop drain
            guard pkt.pointee.stream_index == videoStreamIndex else {
                av_packet_unref(pkt); continue
            }
            let ts = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
            let sec = ptsSeconds(ts)
            // Same seek-discard rule as the libav path, applied BEFORE decoding rather than after:
            // DNxHR is all-intra, so a pre-target packet can be dropped without decoding it at all.
            if skipToSeconds >= 0, sec + 1e-6 < skipToSeconds {
                av_packet_unref(pkt); continue
            }
            let pts = ptsCMTime(ts)
            let duration = pkt.pointee.duration > 0
                ? CMTime(value: pkt.pointee.duration &* Int64(timeBase.num), timescale: timeBase.den)
                : CMTime.invalid

            guard let pixelBuffer = decoder.decode(packet: pkt, pts: pts, duration: duration) else {
                // ⚠️ RUNTIME FALLBACK. Said ONCE, not per frame, and the packet that failed is not
                // dropped — it goes straight to libav so the picture continues from this frame.
                if !vtFallbackAnnounced {
                    vtFallbackAnnounced = true
                    print("[DNX-VT] decode failed — falling back to libav for the rest of this "
                        + "file. The picture will be wrong on 4:4:4 (green/magenta) but the deck "
                        + "keeps playing. See docs/BUGS.md → \"the narrow MXF plan is VIABLE\".")
                }
                decoder.shutdown()
                vtDecoder = nil
                // The buffers revert to libav's (source range again) AND the picture becomes
                // untrustworthy, at the same instant and for the same reason.
                setRouteState(bufferRange: declaredRangeAtOpen,
                              caveat: DNxHRVideoToolboxDecoder.PictureCaveat.short)
                send(pkt, to: codecCtx)
                av_packet_unref(pkt)
                return nil
            }
            av_packet_unref(pkt)

            // ⚠️ CONFIRMED, NOT ASSUMED — once per file. If the decoder ever hands back something
            // other than the contract, treat it as a failure and fall back rather than pushing an
            // unexpected format at the renderer.
            //
            // The confirm follows the request (Stage 3b S2): the file's resolved format, `x444`.
            if !vtFormatConfirmed {
                vtFormatConfirmed = true
                let got = CVPixelBufferGetPixelFormatType(pixelBuffer)
                guard got == pixelFormat else {
                    print("[DNX-VT] expected \(fourCCString(pixelFormat)), got \(fourCCString(got)) "
                        + "— falling back to libav")
                    decoder.shutdown()
                    vtDecoder = nil
                    setRouteState(bufferRange: declaredRangeAtOpen,
                                  caveat: DNxHRVideoToolboxDecoder.PictureCaveat.short)
                    return nil
                }
                print("[DNX-VT] decoding DNxHR 4:4:4 through Apple's plug-in; \(fourCCString(got)) confirmed "
                    + "(\(CVPixelBufferGetWidth(pixelBuffer))×\(CVPixelBufferGetHeight(pixelBuffer)))")
            }
            skipToSeconds = -1
            // The plug-in's buffer carries VideoToolbox's tags; the container's statements go on top, as on the
            // libav route. (This route decodes without an AVFrame, so there is no decoder statement to compare.)
            if let containerColor { LibavPixelConversion.stampContainerColor(pixelBuffer, containerColor) }
            return Self.makeSampleBuffer(pixelBuffer, pts: pts, duration: duration)
        }
    }

    /// The ProRes route: libav reads the packet, VideoToolbox decodes it. Same contract as
    /// `nextFrameViaVideoToolbox`: nil means "fall back", with the failed packet already handed to libav.
    ///
    /// Differs from the DNxHR route in two ways only. There is no caveat to raise on fallback: libav's
    /// ProRes decoder decodes correctly, just in software and through swscale. And the buffer's range does
    /// not move: ProRes is coded legal, and VideoToolbox's video-range output is that same legal signal.
    private func nextFrameViaProRes() -> CMSampleBuffer? {
        guard let fmtCtx, let codecCtx, let pkt, let decoder = proResDecoder else { return nil }
        while true {
            let rret = av_read_frame(fmtCtx, pkt)
            if rret < 0 { readTracker.ended(rret); return nil }   // let the libav loop drain
            guard pkt.pointee.stream_index == videoStreamIndex else {
                av_packet_unref(pkt); continue
            }
            let ts = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
            let sec = ptsSeconds(ts)
            // ProRes is all-intra: a pre-target packet is dropped without decoding it.
            if skipToSeconds >= 0, sec + 1e-6 < skipToSeconds {
                av_packet_unref(pkt); continue
            }
            let pts = ptsCMTime(ts)
            let duration = pkt.pointee.duration > 0
                ? CMTime(value: pkt.pointee.duration &* Int64(timeBase.num), timescale: timeBase.den)
                : CMTime.invalid
            // MXF: what libav's decoder would have said about this frame's colour, its frame header (read before the
            // packet is unreferenced below). nil on the container route, which keeps the container-only tagging.
            let headerColor = proResHeaderColor ? ProResVideoToolboxDecoder.headerColor(pkt) : nil

            guard let pixelBuffer = decoder.decode(packet: pkt, pts: pts, duration: duration) else {
                if !proResFallbackAnnounced {
                    proResFallbackAnnounced = true
                    print("[PRORES-VT] decode failed — libav's software ProRes decoder takes the rest of this file")
                }
                decoder.shutdown()
                proResDecoder = nil
                send(pkt, to: codecCtx)
                av_packet_unref(pkt)
                return nil
            }
            av_packet_unref(pkt)

            if !proResFormatConfirmed {
                proResFormatConfirmed = true
                let got = CVPixelBufferGetPixelFormatType(pixelBuffer)
                guard got == pixelFormat else {
                    print("[PRORES-VT] expected \(fourCCString(pixelFormat)), got \(fourCCString(got)) "
                        + "— libav's software ProRes decoder takes this file")
                    decoder.shutdown()
                    proResDecoder = nil
                    return nil
                }
                print("[PRORES-VT] decoding through VideoToolbox; \(fourCCString(got)) confirmed "
                    + "(\(CVPixelBufferGetWidth(pixelBuffer))×\(CVPixelBufferGetHeight(pixelBuffer)))")
            }
            skipToSeconds = -1
            // MXF: tagged as libav's frame of this packet would be, and checked against the container once per file,
            // as libav's route did: same policy, same `[LIBAV-COLOR]` line, same readout.
            if let headerColor {
                LibavPixelConversion.stampResolvedColor(pixelBuffer, containerColor, decoder: headerColor)
                checkContainer(againstDecoder: headerColor)
            } else if let containerColor {
                LibavPixelConversion.stampContainerColor(pixelBuffer, containerColor)
            }
            return Self.makeSampleBuffer(pixelBuffer, pts: pts, duration: duration)
        }
    }

    /// The H.264 route: libav reads the packet, VideoToolbox decodes it. nil ends the read; there is nothing to fall back to.
    ///
    /// A packet that gives no picture is counted, as one libav refuses is, and the next is tried: the last picture holds. After
    /// `failureLimit` in a row the read stops and says so, or a hopeless file would be read to its end at disk speed first.
    private func nextFrameViaH264(isCurrent: () -> Bool) -> CMSampleBuffer? {
        guard let fmtCtx, let pkt, let h264, let decoder = h264Decoder else { return nil }
        var failures = 0
        while isCurrent() {
            let rret = av_read_frame(fmtCtx, pkt)
            if rret < 0 { readTracker.ended(rret); return nil }
            defer { av_packet_unref(pkt) }
            guard pkt.pointee.stream_index == videoStreamIndex else { continue }
            let ts = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
            // Every frame stands alone: a pre-target packet is dropped without decoding it.
            if skipToSeconds >= 0, ptsSeconds(ts) + 1e-6 < skipToSeconds { continue }
            let pts = ptsCMTime(ts)
            let duration = pkt.pointee.duration > 0
                ? CMTime(value: pkt.pointee.duration &* Int64(timeBase.num), timescale: timeBase.den)
                : CMTime.invalid
            switch decoder.decode(UnsafeRawBufferPointer(start: pkt.pointee.data, count: Int(pkt.pointee.size)), pts: pts, duration: duration) {
            case .picture(let image):
                skipToSeconds = -1
                LibavPixelConversion.stampResolvedColor(image, containerColor, decoder: h264.streamCodes)
                return Self.makeSampleBuffer(image, pts: pts, duration: duration)
            case .failed(let status):
                readTracker.packetFailed(status)
                failures += 1
                if failures == H264PacketDecoder.failureLimit { readTracker.ended(status); return nil }
            case .streamChanged:
                readTracker.ended(kVTFormatDescriptionChangeNotSupportedErr)
                return nil
            }
        }
        return nil
    }

    private func fourCCString(_ code: OSType) -> String {
        let bytes = [UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
                     UInt8((code >> 8) & 0xff), UInt8(code & 0xff)]
        return String(bytes: bytes.map { $0 >= 32 && $0 < 127 ? $0 : UInt8(ascii: "?") },
                      encoding: .ascii) ?? "????"
    }

    private func ptsSeconds(_ ticks: Int64) -> Double {
        Double(ticks - startTimeTicks) * Double(timeBase.num) / Double(timeBase.den)
    }

    /// Exact PTS as CMTime in stream-timebase units (engine timeline: 0 at start).
    private func ptsCMTime(_ ticks: Int64) -> CMTime {
        CMTime(value: (ticks - startTimeTicks) &* Int64(timeBase.num), timescale: timeBase.den)
    }

    private func durationCMTime(_ frame: UnsafeMutablePointer<AVFrame>) -> CMTime {
        let d = frame.pointee.duration
        guard d > 0 else { return .invalid }
        return CMTime(value: d &* Int64(timeBase.num), timescale: timeBase.den)
    }

    // MARK: - AVFrame → CVPixelBuffer / CMSampleBuffer (pumpQueue only)

    /// swscale does the whole format conversion (→ P010/P210/P410 at the file's own chroma,
    /// planar→biplanar) in one pass, straight into the pixel buffer's planes — no intermediate
    /// copy, range preserved (the shader expands).
    private func convert(_ frame: UnsafeMutablePointer<AVFrame>, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        let W = Int(frame.pointee.width)
        let H = Int(frame.pointee.height)

        guard let pool = ensurePool(width: W, height: H),
              let pixelBuffer = makePixelBuffer(from: pool) else { return nil }

        // ⚠️ SHARED WITH `LibavScrubProducer`, DELIBERATELY. The scrub frame and the playback
        // frame have to be the same pixels through the same conversion or the whole argument for
        // the producer collapses; two copies of this is how they would drift apart silently.
        guard LibavPixelConversion.fillPixelBuffer(pixelBuffer, from: frame,
                                                   cvFormat: pixelFormat, container: containerColor) else { return nil }
        checkContainerAgainstDecoder(frame)
        return Self.makeSampleBuffer(pixelBuffer, pts: pts, duration: duration)
    }

    /// Once per file, on the first frame the libav route converts: the container's statement against the decoder's.
    /// Logged either way; a disagreement also goes to the readout. Nothing changes on account of it — the buffers
    /// already carry the container's statement.
    private func checkContainerAgainstDecoder(_ frame: UnsafeMutablePointer<AVFrame>) {
        checkContainer(againstDecoder: LibavPixelConversion.ContainerColor.decoder(frame))
    }

    /// The same check from the decoder's three codes, for the ProRes VideoToolbox route, which has no libav frame:
    /// its codes are the frame header's, which is what libav's decoder would have put on the frame.
    private func checkContainer(againstDecoder decoder: (primaries: Int, transfer: Int, matrix: Int)) {
        guard !containerChecked, let containerColor else { return }
        containerChecked = true
        let d = ContainerColorPolicy.disagreements(
            container: (containerColor.primaries, containerColor.transfer, containerColor.matrix), decoder: decoder)
        let name = codecCtx.flatMap { avcodec_get_name($0.pointee.codec_id) }.map { String(cString: $0) } ?? "libav"
        print("[LIBAV-COLOR] container \(containerColor.triple) · \(name) decoder frame "
            + "\(decoder.primaries)-\(decoder.transfer)-\(decoder.matrix) — "
            + (d.isEmpty ? "agree (axes the container does not state follow the decoder)"
                         : "⚠️ DISAGREE on " + d.map(\.axis.rawValue).joined(separator: ", ") + " — container used"))
        if let line = ContainerColorPolicy.readout(d, decoder: name) { onColorDisagreement?(line) }
    }

    private func ensurePool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pool, self.width == width, self.height == height { return pool }
        // Pre-warm enough buffers for the frames in flight (Metal frameQueue caps at
        // 12, plus the reference renderer's queue + decode headroom) so steady-state
        // playback recycles instead of churning fresh 4K 10-bit (~16MB) IOSurfaces.
        guard let newPool = LibavPixelConversion.makePool(width: width, height: height,
                                                          cvFormat: pixelFormat,
                                                          minimumBufferCount: 20) else { return nil }
        self.pool = newPool
        self.width = width
        self.height = height
        return newPool
    }

    private func makePixelBuffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess else { return nil }
        return pb
    }

    private static func makeSampleBuffer(_ pb: CVPixelBuffer, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: pb, formatDescriptionOut: &formatDesc) == noErr,
            let formatDesc else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pb, formatDescription: formatDesc,
            sampleTiming: &timing, sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }

    // MARK: - libav color enum → human-readable names (logging only; the CoreVideo
    // attachment mapping lives in LibavPixelConversion, shared with the scrub producer)

    /// ⚠️ **`ACLR` DOES NOT CARRY THE RANGE — this used to say it did.** A matched full/legal
    /// fixture pair (`TEST OMNISCOPE_FULL/LEGAL.mxf`) carries BYTE-IDENTICAL `ACLR` atoms and
    /// differs only in the picture descriptor's reference levels. Measured 2026-09-09; the old
    /// strings named `ACLR=1`/`ACLR=2` and would have sent the next reader to the wrong atom.
    /// `StreamInfo.rangeName` is now built from the resolved state plus its provenance, so a log
    /// line says which reader answered. Kept for any caller that has only an `AVColorRange`.
    private static func rangeName(_ r: AVColorRange) -> String {
        switch r {
        case AVCOL_RANGE_JPEG: return "Full (libav JPEG)"
        case AVCOL_RANGE_MPEG: return "Legal (libav MPEG)"
        default: return "Unspecified (libav)"
        }
    }

    private static func matrixName(_ s: AVColorSpace) -> String {
        switch s {
        case AVCOL_SPC_BT709: return "Rec.709"
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: return "Rec.2020"
        case AVCOL_SPC_SMPTE170M, AVCOL_SPC_BT470BG: return "Rec.601"
        default: return "Unspecified→709"
        }
    }
}
