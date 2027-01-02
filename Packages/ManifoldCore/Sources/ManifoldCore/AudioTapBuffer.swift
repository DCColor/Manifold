import Foundation
import AVFoundation
import CoreMedia
import AudioToolbox
import LiveAudioResample
import AudioResample
import LiveDiagnostics

/// D4b-1: PCM audio TAP + PTS-keyed ring buffer.
///
/// Tees decoded audio at the two FrameEngine enqueue sites (AVFoundation reader + libav source),
/// normalizes BOTH producers to ONE card-ready format — **32-bit signed integer, interleaved,
/// source-native sample rate + channel count** — and holds a rolling ~4 s window keyed by source
/// PTS so D4b-2's DeckLink audio callback can later ask "give me N frames starting at source time T"
/// (T = synchronizer clock). NOTHING is sent to the card in this stage: this is capture + buffer +
/// format only.
///
/// Thread-safety: a single `NSLock` guards the ring + indices + format, matching the DeckLink
/// staging-buffer discipline. Writes come off the decode/enqueue thread(s); reads (D4b-2) come off
/// the card callback thread. `@unchecked Sendable` because all mutable state is lock-guarded (the
/// class is captured as a local in the enqueue closures, like the renderers, so it never crosses
/// the FrameEngine main-actor boundary).
public final class AudioTapBuffer: @unchecked Sendable {

    /// Which decode path produced a tapped buffer. NOT logging-only any more: the raw value is
    /// the LOG TAG the live-audio mirror prints under, so it is the single thing that decides
    /// whether a line about a session names the transport that actually produced it.
    public enum SourcePath: String, Sendable {
        case avFoundation = "AVF", libav = "libav", ndi = "NDI", whep = "WHEP", srt = "SRT"
        case hls = "HLS"
    }

    /// The normalized capture format. `channelCount` is the SOURCE interleaved channel count (what the
    /// ring stores); `deckLinkChannelCount` is that count padded UP to the nearest SDK-legal value
    /// (2/8/16/32/64) that D4b-2 will schedule (padding with silent channels happens at schedule time,
    /// not in the ring).
    public struct Format: Equatable {
        public let sampleRate: Double
        public let channelCount: Int
        public let deckLinkChannelCount: Int
        public let path: SourcePath

        /// STAGE 3: per-channel role names the SOURCE DECLARED, in interleave order, or EMPTY when
        /// it declared none. Read off the tapped `CMSampleBuffer`'s AudioChannelLayout by
        /// `AudioChannelLayoutBridge` — the same reader `MediaInspector` uses on a file's track.
        ///
        /// ⚠️ EMPTY MEANS "SHOW NUMBERS", NOT "WORK IT OUT FROM THE COUNT". A six-channel feed that
        /// declares no usable layout meters as 1–6, and that is the finished behaviour, not a gap:
        /// `MediaInspector` will name a LAYOUT from a count alone ("5.1 (inferred)") but per-channel
        /// labels are the one place an inference would be indistinguishable from a declaration, over
        /// the exact instrument someone uses to decide which channel is which. Count-implies-layout
        /// is the guess this codebase refuses; it is refused here too.
        ///
        /// ⚠️ THIS IS WHY IT LIVES ON THE FORMAT AND NOT BESIDE `metadata.audioTracks`. A live
        /// source has no `AVAssetTrack`, so the track-list route cannot reach it; the tap is the one
        /// thing every producer — AVF, libav, NDI, WHEP, SRT — already passes through.
        public var roles: [String] = []

        public init(sampleRate: Double, channelCount: Int, deckLinkChannelCount: Int,
                    path: SourcePath, roles: [String] = []) {
            self.sampleRate = sampleRate
            self.channelCount = channelCount
            self.deckLinkChannelCount = deckLinkChannelCount
            self.path = path
            self.roles = roles
        }
    }

    /// Snapshot for the logging/validation hook + future preference UI.
    public struct Stats: Equatable {
        public var buffersIngested: Int
        public var framesHeld: Int      // frames currently retained (≤ capacity)
        public var lastPTS: Double      // source time of the newest sample held (s), NaN if none
        public var format: Format?
    }

    // MARK: - State (all guarded by `lock`)

    private let lock = NSLock()

    private var ring: [Int32] = []          // interleaved Int32, capacityFrames * channels
    private var capacityFrames = 0
    private var channels = 0
    private var sampleRate: Double = 0
    private var writeHead = 0               // next frame slot (mod capacityFrames)
    private var framesWritten = 0           // total frames written this session (monotonic)
    private var basePTS: Double = .nan      // source time (s) of session frame 0; NaN until first buffer
    /// The per-source audio offset O on the SDI read (docs/AUDIO_RESAMPLER_DESIGN.md §19.1): O > 0 =
    /// heard later, so `read` serves `startTime − O`, a change crossfaded. LIVE SESSIONS ONLY —
    /// FrameEngine sets it while a live-audio session is open and clears it when the session ends,
    /// because the card's read closure is shared with file playback. At 0 the read is the pre-offset read.
    private var liveReadOffset = LiveReadOffsetFader()
    private var currentFormat: Format?
    private var buffersIngested = 0
    private var lastLoggedFrames = 0
    /// Where SDI's reading has got to. See `secondsUntilRead`.
    private var readFront = LiveReadFront()

    /// Rolling window length. 4 s, raised from 2 s with the file pumps' tap look-ahead
    /// (docs/AUDIO_RESAMPLER_DESIGN.md §19.12).
    ///
    /// ⚠️ THE WINDOW MUST HOLD EVERYTHING FROM THE CARD'S CURSOR TO THE NEWEST INGESTED SAMPLE, and
    /// on a file that span is set by the renderer, not by the card. Before play the renderer
    /// prefills 1.64–2.01 s (MEASURED); mid-file the tap leads the cursor by up to 1.96 s with the
    /// look-ahead, and by up to 2.43 s when the renderer is unmuted. A 2 s window overwrote the
    /// cursor's samples in each of those cases (the start-of-play underrun, and 83–88 underruns a
    /// minute unmuted). 4 s left ≥ 1.5 s of headroom over every case measured then.
    ///
    /// 8 s since 2026-11-12 (docs/CARD_CLOCK_FINDINGS.md §10.26): just after a DeckLink output start while
    /// a file plays, the tap leads the picture by up to 4.87 s (restart stress at 23.976 and 59.94; steady
    /// play 2.5 s), so a 4 s window had already dropped the samples the card's first run needed: the sound
    /// came back 100–500 samples into its frame at 59.94 and up to 387 ms late at 23.976. 8 s leaves
    /// ≥ 3 s over that.
    ///
    /// MEMORY: 8 s × rate × channels × 4 bytes (Int32), allocated when the format is set. At 48 kHz:
    /// 1.5 MB per channel — 3.1 MB stereo, 12.3 MB at 8 ch, 24.6 MB at 16 ch (double that at 96 kHz).
    /// One ring per engine.
    private let windowSeconds: Double = 8.0

    /// If an incoming buffer's PTS deviates from the expected running time by more than this, treat it
    /// as a discontinuity (a seek not routed through `reset()`, or a gap) and re-anchor rather than
    /// serve stale samples across the jump.
    private let discontinuityToleranceSeconds = 0.050

    /// D4b-2: fired when the capture format is first established, or changes (rate/channels) — i.e.
    /// exactly when the ring is (re)configured. NOT fired for a `reset()` (a seek keeps the format).
    ///
    /// This exists because the DeckLink audio stream is not like the system renderer: the card must be
    /// ENABLED with a fixed sample rate + channel count BEFORE scheduled playback starts, so "the file
    /// turned out to have 5.1 at 48k" is news the output has to act on — by re-establishing itself. The
    /// alternative (reading the format at output-start time) loses the race whenever output is enabled
    /// before a file is loaded, which is the common order.
    ///
    /// Called on the decode/enqueue thread, OUTSIDE the lock, so the handler may call back into the
    /// audio stack without deadlocking.
    public var onFormatChange: (@Sendable (Format) -> Void)?

    public init() {}

    // MARK: - Exposed format / presence

    /// True once PCM has actually started flowing (i.e. the file has a decodable audio track). A
    /// video-only file never sets a format, so this stays false.
    public var hasAudio: Bool { lock.lock(); defer { lock.unlock() }; return currentFormat != nil }

    /// The current normalized capture format, or nil before the first buffer / for a video-only file.
    public var format: Format? { lock.lock(); defer { lock.unlock() }; return currentFormat }

    /// A consistent snapshot of buffer state for the validation hook / future UI.
    public var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        let last = basePTS.isNaN ? Double.nan : basePTS + Double(framesWritten) / max(sampleRate, 1)
        return Stats(buffersIngested: buffersIngested,
                     framesHeld: min(framesWritten, capacityFrames),
                     lastPTS: last, format: currentFormat)
    }

    /// SDK-legal channel-count mapping. DeckLink accepts ONLY 2/8/16/32/64 embedded audio channels,
    /// so pad UP to the nearest legal count: 1 (mono) → 2, 6 (5.1) → 8, etc.
    public static func deckLinkChannelCount(for channelCount: Int) -> Int {
        if channelCount <= 2 { return 2 }
        if channelCount <= 8 { return 8 }
        if channelCount <= 16 { return 16 }
        if channelCount <= 32 { return 32 }
        return 64
    }

    // MARK: - Reset (seek / scrub / stop discontinuity)

    /// Flush all buffered audio and forget the PTS anchor. Called from FrameEngine at every flush
    /// point (seek, libav re-read, stop) so a PTS jump never serves samples from before the seek. The
    /// format is retained (same file/track); the anchor re-establishes on the next ingested buffer.
    public func reset() {
        upLock.lock(); defer { upLock.unlock() }
        upsampler = nil   // C7: the next buffer starts a new resampled stream, at its own position
        lock.lock(); defer { lock.unlock() }
        writeHead = 0
        framesWritten = 0
        lastLoggedFrames = 0
        basePTS = .nan
        readFront = LiveReadFront()
    }

    // MARK: - The live session's audio offset on the SDI read (§19.1)

    /// O for the current live session (seconds, + = heard later); a change crossfades on SDI
    /// (`LiveReadOffsetFader`).
    public func setLiveReadOffset(_ seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        liveReadOffset.set(seconds)
    }

    /// The live session ended: the read is the pre-offset read again, at once (file playback next).
    public func clearLiveReadOffset() {
        lock.lock(); defer { lock.unlock() }
        liveReadOffset.clear()
    }

    /// A web stream (WHEP) opened: SDI holds its sound until the sender's line is known (`setLiveReadLine`),
    /// as the computer's sound waits for its first anchor.
    public func awaitLiveReadLine() {
        lock.lock(); defer { lock.unlock() }
        liveReadOffset.awaitLine()
    }

    /// The line the computer's sound is steering to: the audio with picture time `t` is stamped
    /// `t − (offset + slope · (t − atTime))`. Followed on SDI without a skip or a repeat (`LiveReadOffsetFader`).
    public func setLiveReadLine(offset: Double, slope: Double, atTime: Double) {
        lock.lock(); defer { lock.unlock() }
        liveReadOffset.setLine(offset: offset, slope: slope, atTime: atTime)
    }

    public var isAwaitingLiveReadLine: Bool { lock.lock(); defer { lock.unlock() }; return liveReadOffset.isAwaitingLine }
    /// The line's offset as SDI last served it; nil while SDI reads nothing.
    public var servedLiveReadLine: Double? { lock.lock(); defer { lock.unlock() }; return liveReadOffset.servedLine }

    public var liveReadOffsetSeconds: Double { lock.lock(); defer { lock.unlock() }; return liveReadOffset.offset }

    // MARK: - Ingest (decode/enqueue thread)

    /// Tee one decoded audio `CMSampleBuffer` just before it is enqueued to the renderer. Reads the
    /// ASBD generically (rate/channels/int-vs-float/bits — path-agnostic), converts the interleaved
    /// PCM to Int32, and appends to the ring keyed by PTS. Does NOT mutate `sampleBuffer` (the retained
    /// block buffer aliases the same data read-only), so the renderer path is unchanged. Cheap: one
    /// linear pass over the samples plus a copy into the ring.
    public func ingest(_ sampleBuffer: CMSampleBuffer, path: SourcePath) {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let ch = Int(asbd.mChannelsPerFrame)
        let rate = asbd.mSampleRate
        guard ch > 0, rate > 0 else { return }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        // Our two decode paths are always interleaved; a non-interleaved multi-channel layout would
        // need de-planarization we don't do here — skip defensively rather than mis-read.
        if nonInterleaved && ch > 1 { return }

        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard pts.isFinite else { return }

        // Pull the interleaved PCM block (retained block buffer stays alive for this scope).
        var abl = AudioBufferList()
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &abl,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard status == noErr, let data = abl.mBuffers.mData else { return }
        _ = blockBuffer   // keep alive until end of scope

        let sampleCount = frames * ch   // interleaved
        var scratch = [Int32](repeating: 0, count: sampleCount)

        if isFloat && bits == 32 {
            // float32 [-1,1] → int32: scale by 2^31, CLAMP to the int32 range (no wrap). A +1.0
            // sample maps to 2^31 which is one past Int32.max, so it clamps to Int32.max (1 LSB);
            // -1.0 maps exactly to Int32.min. Truncation toward zero for in-range values.
            let src = data.assumingMemoryBound(to: Float.self)
            for i in 0..<sampleCount {
                let v = Double(src[i]) * 2147483648.0
                scratch[i] = v >= 2147483647.0 ? Int32.max
                           : (v <= -2147483648.0 ? Int32.min : Int32(v))
            }
        } else if !isFloat && bits == 16 {
            // int16 → int32: lossless widen, sample in the high 16 bits (× 65536). Full-scale is
            // preserved so amplitude matches the float path (0 dBFS ≈ int32 full-scale).
            let src = data.assumingMemoryBound(to: Int16.self)
            for i in 0..<sampleCount { scratch[i] = Int32(src[i]) << 16 }
        } else if !isFloat && bits == 32 {
            // Already int32 interleaved — pass through unchanged.
            let src = data.assumingMemoryBound(to: Int32.self)
            for i in 0..<sampleCount { scratch[i] = src[i] }
        } else if !isFloat && bits == 24 {
            // Defensive (not produced by today's two paths; ready if the AVF reader is later raised to
            // 24-bit): packed 3-byte LE per sample, sign-extend 24→32, then × 256 into int32.
            let bytes = data.assumingMemoryBound(to: UInt8.self)
            for i in 0..<sampleCount {
                let b0 = Int32(bytes[i * 3 + 0]); let b1 = Int32(bytes[i * 3 + 1]); let b2 = Int32(bytes[i * 3 + 2])
                var v = (b2 << 16) | (b1 << 8) | b0
                if (v & 0x0080_0000) != 0 { v |= Int32(bitPattern: 0xFF00_0000) }   // sign-extend
                scratch[i] = v << 8
            }
        } else {
            return   // unsupported sample type
        }

        // Hand the converted Int32 scratch to the shared ring-append — the SAME path the raw NDI
        // push funnels through, so the anchoring + windowing discipline has exactly one copy
        // regardless of which producer supplied the samples.
        // STAGE 3: whatever the producer DECLARED about the channels, read from the same format
        // description the ASBD came from. Nil (no layout, or one the bridge will not translate)
        // becomes [] — "show numbers" — never an inference from `ch`.
        let roles = AudioChannelLayoutBridge.roles(from: fmtDesc).flatMap {
            AudioChannelLayoutBridge.isUsable($0) ? $0 : nil
        } ?? []

        // C7: a file's 44.1 kHz sound is resampled once, here, to 48 kHz: the only rate SDI embeds (`isSupportedForSDI`). Everything
        // after the ring (the bridge's runs, the edges, the A/V mapping) is then the 48 kHz path, unchanged. Live producers keep their
        // own rate (a 44.1 kHz live source stays refused on SDI, as before). The Mac's renderer plays the file itself.
        if (path == .avFoundation || path == .libav), Int(rate.rounded()) == Upsampler.inputRate {
            upLock.lock(); defer { upLock.unlock() }
            scratch.withUnsafeBufferPointer { buf in
                upsample(buf, frames: frames, channels: ch, pts: pts, path: path, roles: roles)
            }
            return
        }
        upLock.lock(); upsampler = nil; upLock.unlock()
        scratch.withUnsafeBufferPointer { buf in
            append(buf, frames: frames, channels: ch, sampleRate: rate, pts: pts, path: path,
                   roles: roles)
        }
    }

    // MARK: - C7: 44.1 kHz files to 48 kHz (docs/CARD_CLOCK_FINDINGS.md §10.23)

    /// One resampled stream: from the input sample `k0` (the file's own 44.1 kHz index) to the 48 kHz grid of the file's time axis.
    ///
    /// ⚠️ ON THE FILE'S OWN 48 kHz GRID, WITH THE GROUP DELAY TAKEN OUT. Output `m` is the band-limited value at input instant
    /// `m × 147/160` (to the Q32.32 increment: 0.008 input samples an hour), so it sits at source time `m / 48000` exactly, whether the
    /// stream started at the file's first sample or after a seek. The start phase is set so that a stream from `k0` uses the same phase
    /// bits as one from 0 (`PolyphaseResampler.setStartPhase`): once its 64-tap window is past the seek, its samples are the same.
    /// The first ~35 outputs after a start see no history (zeros before the seek's first sample), as any cut would.
    final class Upsampler {
        static let inputRate = 44_100
        static let outputRate = 48_000.0
        let resampler: PolyphaseResampler
        let channels: Int
        let k0: Int64              // the first input sample's index on the file's 44.1 kHz axis
        var inputFrames: Int64 = 0  // input frames taken since k0
        var nextOutput: Int64       // the next output's index on the file's 48 kHz axis
        var anchored = false        // the ring re-anchored at this stream's first output
        init(channels: Int, k0: Int64) {
            self.channels = channels
            self.k0 = k0
            let rs = PolyphaseResampler(channels: channels, ratio: Self.outputRate / Double(Self.inputRate))
            let inc = rs.phaseIncrement
            let num = UInt64(k0) << 32
            let m0 = (num + inc - 1) / inc                                     // the first output at or after input k0
            rs.setStartPhase((1 << 32) + m0 * inc + (UInt64(rs.latencyFrames) << 32) - num)
            resampler = rs
            nextOutput = Int64(m0)
        }
    }
    /// The resampled stream; guarded by `upLock`, which is always taken before `lock` (ingest → append; reset).
    private var upsampler: Upsampler?
    private let upLock = NSLock()
    private var upLogged = false

    /// `upLock` held. Resample `frames` interleaved Int32 frames at 44.1 kHz and append the 48 kHz result, keyed on its own axis.
    private func upsample(_ src: UnsafeBufferPointer<Int32>, frames: Int, channels ch: Int, pts: Double,
                          path: SourcePath, roles: [String]) {
        let k = Int64((pts * Double(Upsampler.inputRate)).rounded())
        guard k >= 0 else { return }
        if let u = upsampler, u.channels == ch, u.k0 + u.inputFrames == k {
            // continuous
        } else {
            if let u = upsampler {
                print("AudioTap[\(path.rawValue)]: 44.1 kHz → 48 kHz stream restarted at input \(k) (expected \(u.k0 + u.inputFrames))")
            }
            upsampler = Upsampler(channels: ch, k0: k)
        }
        guard let u = upsampler else { return }
        if !upLogged {
            upLogged = true
            print("AudioTap[\(path.rawValue)]: 44100 Hz file sound resampled to 48000 Hz for SDI (polyphase, \(u.resampler.prototype.taps) taps, "
                + "group delay \(u.resampler.latencyFrames) input samples taken out of the time axis)")
        }
        var input = [[Float]](repeating: [Float](repeating: 0, count: frames), count: ch)
        for f in 0..<frames { for c in 0..<ch { input[c][f] = Float(src[f * ch + c]) / 2147483648.0 } }
        let cap = u.resampler.maximumOutputFrames(for: frames)
        var output = [[Float]](repeating: [Float](repeating: 0, count: cap), count: ch)
        let produced = u.resampler.process(input: input, output: &output)
        u.inputFrames += Int64(frames)
        guard produced > 0 else { return }
        // To 24 bits, rounded: what SDI carries, so the card's own truncation changes nothing.
        var out = [Int32](repeating: 0, count: produced * ch)
        for f in 0..<produced {
            for c in 0..<ch {
                let v = (Double(output[c][f]) * 8_388_608.0).rounded()
                out[f * ch + c] = Int32(max(-8_388_608.0, min(8_388_607.0, v))) << 8
            }
        }
        let outPTS = Double(u.nextOutput) / Upsampler.outputRate
        let force = !u.anchored
        u.anchored = true
        u.nextOutput += Int64(produced)
        out.withUnsafeBufferPointer { buf in
            append(buf, frames: produced, channels: ch, sampleRate: Upsampler.outputRate, pts: outPTS, path: path,
                   roles: roles, forceAnchor: force)
        }
    }

    /// Push raw interleaved Int32 PCM straight into the ring, keyed by source `pts` — the
    /// source-agnostic seam for a producer that already holds card-ready samples and never built a
    /// `CMSampleBuffer`. NDI is that producer: it converts its native float32-PLANAR frames to Int32
    /// interleaved and calls this. Identical ring, anchoring, windowing and `onFormatChange` contract
    /// as `ingest(_:path:)` — the two differ ONLY in how the Int32 samples are obtained. `samples`
    /// holds `frameCount * channelCount` interleaved Int32; nothing is retained past the call.
    ///
    /// Called off the producer's pull thread (the NDI display-tick pull), OUTSIDE any lock the caller
    /// holds, matching `ingest`'s threading contract.
    /// `roles` is the producer's DECLARED per-channel roles in interleave order, or empty when it
    /// declares none — the same contract as `Format.roles`, which this feeds. A producer that
    /// builds no `CMSampleBuffer` has no format description to read a layout out of, so it must
    /// state them here or state nothing. NDI states nothing, which is correct: the SDK's audio
    /// frame carries a channel COUNT and no layout.
    public func pushInterleavedInt32(_ samples: UnsafePointer<Int32>, frameCount: Int,
                                     channelCount ch: Int, sampleRate rate: Double,
                                     pts: Double, path: SourcePath, roles: [String] = []) {
        guard frameCount > 0, ch > 0, rate > 0, pts.isFinite else { return }
        let buf = UnsafeBufferPointer(start: samples, count: frameCount * ch)
        append(buf, frames: frameCount, channels: ch, sampleRate: rate, pts: pts, path: path,
               roles: roles)
    }

    #if DEBUG || MANIFOLD_TELEMETRY
    /// `[AV-CONTENT] beep tap` (`MANIFOLD_LIVE_PROBES=1`): the beeps every source hands this buffer, files and HLS
    /// included, on its own PTS. scripts/live-sync/run.py pairs them with the renderer's `[AV-CONTENT] flash` lines.
    /// The same rule as `AVContentBeepDetector`'s probe. Pushing thread only.
    private struct BeepProbe {
        var sinceLoud = 0.0
        mutating func scan(_ src: UnsafeBufferPointer<Int32>, frames: Int, channels: Int, rate: Double, pts: Double) {
            for i in 0..<frames {
                if src[i * channels].magnitude > 107_374_182 {   // 0.05 of full scale
                    if sinceLoud >= 0.3 {
                        FileHandle.standardError.write(Data(String(
                            format: "[AV-CONTENT] beep tap pts=%.6f\n", pts + Double(i) / rate).utf8))
                    }
                    sinceLoud = 0
                } else { sinceLoud += 1 / rate }
            }
        }
    }
    private var beepProbe = BeepProbe()
    #endif

    /// Shared ring-append (both `ingest` and `pushInterleavedInt32` funnel here): (re)configure the
    /// ring on a first/changed format, anchor or re-anchor the PTS clock, copy `frames` interleaved
    /// Int32 frames into the window, and fire `onFormatChange` after the lock is dropped. `src` holds
    /// `frames * channels` interleaved Int32.
    private func append(_ src: UnsafeBufferPointer<Int32>, frames: Int, channels ch: Int,
                        sampleRate rate: Double, pts: Double, path: SourcePath, roles: [String],
                        forceAnchor: Bool = false) {
        #if DEBUG || MANIFOLD_TELEMETRY
        if LiveDiagnostics.probes { beepProbe.scan(src, frames: frames, channels: ch, rate: rate, pts: pts) }
        #endif
        lock.lock()
        // (Re)configure on first buffer or a format change (rate/channels): size the ring to the window.
        //
        // ⚠️ THE ROLES ARE PART OF THE CHANGE TEST BUT NOT PART OF THE RING RESIZE. A layout that
        // arrives late — the decoder's first packets carrying no declaration and a later one
        // carrying it, which is exactly what an ADTS stream does before its ASC is seen — must
        // still reach the meters, so it re-publishes the format. It must NOT flush the ring: no
        // sample changed shape, and dropping the window would make a late declaration audible as a
        // gap. Hence the two conditions are separated rather than merged into one `if`.
        var newFormat: Format?
        // Built under the lock, printed OUTSIDE it — the DeckLink audio callback takes this same
        // lock at 50 Hz and is realtime-sensitive; a `print` inside it is a stall waiting to be
        // blamed on something else.
        var rolesOnlyLog: String?
        let shapeChanged = currentFormat == nil
            || currentFormat?.sampleRate != rate || currentFormat?.channelCount != ch
        let rolesChanged = currentFormat?.roles != roles
        if shapeChanged {
            channels = ch
            sampleRate = rate
            capacityFrames = max(1, Int((windowSeconds * rate).rounded()))
            ring = [Int32](repeating: 0, count: capacityFrames * ch)
            writeHead = 0; framesWritten = 0; basePTS = .nan
        }
        if shapeChanged || rolesChanged {
            let fmt = Format(sampleRate: rate, channelCount: ch,
                             deckLinkChannelCount: Self.deckLinkChannelCount(for: ch), path: path,
                             roles: roles)
            currentFormat = fmt
            // A roles-only change does NOT fire `onFormatChange`: nothing on the WIRE depends on
            // the names, and that handler re-establishes the DeckLink output — it would interrupt
            // audio in order to relabel a meter. The meters poll `format` and pick it up anyway.
            //
            // ── ⚠️ AND A DELIBERATE AUDIO-TRACK SWITCH DOES NOT CHANGE THAT ────────────────────
            //
            // It looks like it should. Switching between two 6-channel 48 kHz streams that differ
            // only in ORDER (`decl_5_5_5F_51_51F.mxf` carries exactly that pair: L C R Ls Rs LFE
            // against L R C LFE Ls Rs) reaches this branch, not the one above — same rate, same
            // count, different roles — so the ring is not resized and the handler is not fired.
            // The two events are still DIFFERENT and this must keep telling them apart: a late
            // ADTS declaration is one stream clarifying itself mid-flight, a switch is a different
            // stream starting. Do not weaken this test to serve the switch.
            //
            // A switch needs three things, and none of them is this callback:
            //
            //   · the old stream's samples must not be served across the swap — `FrameEngine`'s
            //     `teardownAudioReading()` runs first on BOTH switch paths and calls `reset()`,
            //     which drops the window and the PTS anchor. The ring's backing store is reused,
            //     but `framesWritten` is zeroed, so nothing before the swap is readable.
            //   · the METERS must relabel — they read `metadata.audioTracks[selected].roles`, not
            //     this format, on every path that has rows (see `FrameEngine.audioTrackRow`), and
            //     that moves the instant `selectedAudioTrackIndex` does.
            //   · DECKLINK must be correct — and it does not need re-establishing. The card is
            //     enabled on sample rate and channel COUNT only (`DeckLinkService.audioFormatChanged`
            //     compares exactly those two and returns early when they match, and
            //     `enabledAudioFormat` is read for nothing else); the channel ORDER it transmits is
            //     whatever order the ring holds, which is the new stream's from the first buffer
            //     on. Firing the handler here would tear the SDI output down and bring it back to
            //     transmit the identical signal.
            //
            // A switch that DOES change rate or channel count takes the branch above and
            // re-establishes, exactly as a new file does. That was already true and still is.
            newFormat = shapeChanged ? fmt : nil   // notified after the lock is dropped
            rolesOnlyLog = shapeChanged ? nil
                : "AudioTap[\(path.rawValue)]: channel roles → "
                  + (roles.isEmpty ? "none declared (meters show numbers)" : roles.joined(separator: " "))
        }
        var silence = 0, skip = 0   // WHEP only: a lost or late packet keeps its time (`LiveRingJoin`)
        // Anchor the session clock, or re-anchor on an unexpected PTS jump (seek/gap not routed
        // through reset()).
        if basePTS.isNaN || forceAnchor {
            if forceAnchor { writeHead = 0; framesWritten = 0 }   // C7: a resampled stream's first output anchors the window
            basePTS = pts
        } else {
            let expected = basePTS + Double(framesWritten) / sampleRate
            if abs(pts - expected) > discontinuityToleranceSeconds {
                writeHead = 0; framesWritten = 0; basePTS = pts
            } else if path == .whep {
                (silence, skip) = LiveRingJoin.join(gap: Int(((pts - expected) * sampleRate).rounded()), frames: frames)
            }
        }
        let chan = channels
        let cap = capacityFrames
        ring.withUnsafeMutableBufferPointer { rp in
            for f in 0..<silence {
                let dstBase = ((writeHead + f) % cap) * chan
                for c in 0..<chan { rp[dstBase + c] = 0 }
            }
            for f in skip..<frames {
                let dstBase = ((writeHead + silence + f - skip) % cap) * chan
                let srcBase = f * chan
                for c in 0..<chan { rp[dstBase + c] = src[srcBase + c] }
            }
        }
        writeHead = (writeHead + silence + frames - skip) % cap
        framesWritten += silence + frames - skip
        buffersIngested += 1
        let framesNow = framesWritten
        let doLog = framesNow - lastLoggedFrames >= Int(sampleRate)   // ~ every 1 s of audio
        if doLog { lastLoggedFrames = framesNow }
        let logRate = Int(sampleRate); let logCh = chan; let held = min(framesNow, cap)
        lock.unlock()

        // Outside the lock: the handler re-establishes the DeckLink output (D4b-2), which must not
        // re-enter the ring while we hold it.
        if let newFormat {
            print("AudioTap[\(path.rawValue)]: format → \(Int(newFormat.sampleRate))Hz · "
                + "\(newFormat.channelCount)ch (→ \(newFormat.deckLinkChannelCount)ch on SDI) · roles "
                + (newFormat.roles.isEmpty ? "NONE DECLARED (meters show numbers)"
                                           : newFormat.roles.joined(separator: " ")))
            onFormatChange?(newFormat)
        }
        if let rolesOnlyLog { print(rolesOnlyLog) }

        if doLog {
            print("AudioTap[\(path.rawValue)]: int32 interleaved · \(logRate)Hz · \(logCh)ch · "
                + "pts=\(String(format: "%.3f", pts))s · held≈\(held)f · total=\(framesNow)f")
        }
    }

    // MARK: - Metering (peak scan, UI thread)

    /// How many meters are currently on screen. The peak scan below refuses to run at zero, so a
    /// tray with no meter slot costs NOTHING beyond the ingest that was already happening.
    ///
    /// ⚠️ THIS GATES THE METER, NOT THE TAP. Ingest must keep running regardless: DeckLink's audio
    /// callback pulls from this same ring, and a "sleeping" tap would silence SDI output. What
    /// sleeps is the peak scan — the only work metering adds.
    ///
    /// A COUNT rather than a Bool because the same scope kind can occupy more than one tray slot,
    /// and because two windows can each show a meter against the same engine. Balanced
    /// add/remove pairs from the model's start()/stop(), which are themselves idempotent.
    private var meterSubscribers = 0

    /// Balanced pair. Any thread.
    public func addMeterSubscriber() {
        lock.lock(); meterSubscribers += 1; lock.unlock()
    }

    public func removeMeterSubscriber() {
        lock.lock(); if meterSubscribers > 0 { meterSubscribers -= 1 }; lock.unlock()
    }

    /// The result of one peak scan.
    public struct Peaks: Equatable, Sendable {
        /// Per-channel peak magnitude, 0…1, where 1.0 is Int32 full scale. Linear, NOT dB — the
        /// caller decides the curve, and a linear magnitude is what both a dB conversion and a
        /// full-scale clip test want.
        public var magnitudes: [Float]
        /// Per-channel count of CONSECUTIVE full-scale samples running at the END of this window,
        /// carried so a clip run that straddles two scans is not missed. See `clipRunIn`.
        public var clipRun: [Int]
        /// Frames actually scanned. 0 means the requested time was outside the retained window —
        /// the caller must treat that as "no data", NOT as silence.
        public var framesScanned: Int
    }

    /// Peak-scan `windowSeconds` of audio ending at source time `endTime`, WITHOUT copying samples
    /// out. Returns nil when metering is not subscribed, no format is established, or the window
    /// holds nothing.
    ///
    /// ── WHY A SCAN RATHER THAN `read` + A LOOP IN THE CALLER ─────────────────────────────────
    ///
    /// `read` copies `frameCount * channels` Int32 into the caller's buffer and the caller then
    /// walks it again — two passes over the data and a scratch buffer sized for the worst channel
    /// count. This does one pass, allocates nothing per call, and holds the lock for roughly half
    /// as long. That matters because DeckLink's audio callback takes this same lock at 50 Hz and
    /// is realtime-sensitive; the meter must not become a source of jitter on the card.
    ///
    /// ── WHY IT IS KEYED TO A SOURCE TIME AND NOT TO "THE NEWEST SAMPLES" ─────────────────────
    ///
    /// The ring runs AHEAD of the picture — the audio renderer is fed as fast as it will accept,
    /// so the newest samples held can be most of a second past the frame on screen. A meter fed
    /// from the newest samples would lead the picture by that much, which is exactly wrong for
    /// the question a meter answers ("is there audio on THIS shot"). Pass the synchronizer's
    /// current time and the meter describes what is being heard. See `peaksOfNewest` for the live
    /// case, where there is no such thing as a playhead.
    ///
    /// `clipRunIn` carries the previous scan's trailing full-scale run per channel so a run
    /// spanning two scans is counted continuously; pass an empty array on the first call.
    public func peaks(endingAt endTime: Double, windowSeconds: Double,
                      clipRunIn: [Int] = []) -> Peaks? {
        lock.lock(); defer { lock.unlock() }
        guard meterSubscribers > 0, capacityFrames > 0, channels > 0,
              !basePTS.isNaN, framesWritten > 0, sampleRate > 0 else { return nil }
        let wanted = max(1, Int((windowSeconds * sampleRate).rounded()))
        let endFrame = Int(((endTime - basePTS) * sampleRate).rounded())
        return scanLocked(endFrame: endFrame, frameCount: wanted, clipRunIn: clipRunIn)
    }

    /// Peak-scan the `windowSeconds` most recently INGESTED audio, for producers whose PTS is not
    /// on the caller's timeline.
    ///
    /// ⚠️ NDI IS EXACTLY THAT PRODUCER AND IS WHY THIS EXISTS. It pushes with a monotonic host
    /// timestamp (`NDIService.runAudioPump`), not a synchronizer time, so `peaks(endingAt:)` keyed
    /// to a playhead would miss the window every time and report "no data" forever. For a live
    /// source "newest" IS "now" — there is no playhead to lag behind — so this is not an
    /// approximation on that path, it is the correct question.
    public func peaksOfNewest(windowSeconds: Double, clipRunIn: [Int] = []) -> Peaks? {
        lock.lock(); defer { lock.unlock() }
        guard meterSubscribers > 0, capacityFrames > 0, channels > 0,
              framesWritten > 0, sampleRate > 0 else { return nil }
        let wanted = max(1, Int((windowSeconds * sampleRate).rounded()))
        return scanLocked(endFrame: framesWritten, frameCount: wanted, clipRunIn: clipRunIn)
    }

    /// One pass over `frameCount` frames ending at absolute frame `endFrame` (exclusive), clamped
    /// to what is retained. CALLED UNDER `lock`.
    private func scanLocked(endFrame: Int, frameCount: Int, clipRunIn: [Int]) -> Peaks? {
        let held = min(framesWritten, capacityFrames)
        let firstHeld = framesWritten - held
        let end = min(endFrame, framesWritten)
        let start = max(end - frameCount, firstHeld)
        guard end > start else { return nil }

        var mags = [Float](repeating: 0, count: channels)
        var runs = [Int](repeating: 0, count: channels)
        for c in 0..<channels { runs[c] = c < clipRunIn.count ? clipRunIn[c] : 0 }
        var maxAbs = [Int32](repeating: 0, count: channels)

        for abs in start..<end {
            let base = (abs % capacityFrames) * channels
            for c in 0..<channels {
                let v = ring[base + c]
                // ⚠️ NEGATE IN Int64. `abs(Int32.min)` TRAPS — Int32.min has no positive
                // counterpart — and Int32.min is not a rare value here: it is exactly what a
                // float sample of -1.0 converts to in `ingest`, so full-scale material hits it
                // constantly. Widening first is the whole fix.
                let m = Int32(clamping: Swift.abs(Int64(v)))
                if m > maxAbs[c] { maxAbs[c] = m }
                if m >= Self.clipThresholdInt32 { runs[c] += 1 } else { runs[c] = 0 }
            }
        }
        for c in 0..<channels {
            mags[c] = Float(Double(maxAbs[c]) / 2147483648.0)
        }
        return Peaks(magnitudes: mags, clipRun: runs, framesScanned: end - start)
    }

    /// −0.1 dBFS as an Int32 magnitude. A sample at or above this counts toward a clip run.
    ///
    /// ⚠️ NOT "GREATER THAN 0 dBFS", WHICH IS UNOBSERVABLE HERE. `ingest` CLAMPS float input to
    /// the Int32 range, so a +3 dBFS overshoot and an exactly-0 dBFS sample both arrive as
    /// Int32.max and nothing downstream can tell them apart. Clipping is therefore detected as
    /// material sitting AT the ceiling, which is what the clamp leaves visible.
    static let clipThresholdInt32: Int32 = {
        let magnitude = pow(10.0, -0.1 / 20.0) * 2147483648.0   // −0.1 dBFS
        return Int32(magnitude.rounded())
    }()

    // MARK: - Read (D4b-2: card callback thread) — designed here, wired in D4b-2

    /// Copy `frameCount` interleaved Int32 frames beginning at source time `startTime` (synchronizer
    /// seconds) into `dst` (capacity `frameCount * channelCount` Int32). Returns the number of frames
    /// actually available and copied from the requested start (0 if the requested time is outside the
    /// retained window — the caller pads silence / waits). Never blocks beyond the lock. This is the
    /// seam D4b-2 uses to feed ScheduleAudioSamples from the synchronizer clock.
    public func read(framesStartingAt startTime: Double, frameCount: Int,
                     into dst: UnsafeMutablePointer<Int32>) -> Int {
        lock.lock(); defer { lock.unlock() }
        // No offset and no fade: the pre-offset read, exactly.
        guard !liveReadOffset.isIdentity else {
            return readLocked(framesStartingAt: startTime, frameCount: frameCount, into: dst)
        }
        return liveReadOffset.read(startTime: startTime, frameCount: frameCount, channels: channels,
                                   sampleRate: sampleRate, into: dst) {
            readLocked(framesStartingAt: $0, frameCount: $1, into: $2)
        }
    }

    /// How long until SDI asks for sound newer than any here, if it goes on reading at normal speed. nil when nothing is
    /// reading. For a caller deciding how long a missing packet can be waited for. Any thread.
    public func secondsUntilRead(host: Double = CACurrentMediaTime()) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard !basePTS.isNaN, sampleRate > 0 else { return nil }
        return readFront.seconds(until: basePTS + Double(framesWritten) / sampleRate, host: host)
    }

    private func readLocked(framesStartingAt startTime: Double, frameCount: Int,
                            into dst: UnsafeMutablePointer<Int32>) -> Int {
        guard capacityFrames > 0, channels > 0, !basePTS.isNaN, framesWritten > 0, frameCount > 0 else { return 0 }
        let held = min(framesWritten, capacityFrames)
        let firstHeld = framesWritten - held    // absolute frame index of oldest retained frame
        let end = framesWritten                 // exclusive
        let startFrame = Int(((startTime - basePTS) * sampleRate).rounded())
        readFront.note(end: startTime + Double(frameCount) / sampleRate, host: CACurrentMediaTime())
        if startFrame < firstHeld || startFrame >= end { return 0 }
        var copied = 0
        for i in 0..<frameCount {
            let abs = startFrame + i
            if abs < firstHeld || abs >= end { break }
            let srcBase = (abs % capacityFrames) * channels
            let dstBase = i * channels
            for c in 0..<channels { dst[dstBase + c] = ring[srcBase + c] }
            copied += 1
        }
        return copied
    }
}
