//
//  LiveReadOffsetFader.swift
//  LiveAudioResample
//
//  The per-source audio offset O on the SDI read (docs/AUDIO_RESAMPLER_DESIGN.md §19.1, stage A).
//  DeckLink reads the tap by the staged video frame's source PTS (`AudioTapBuffer.read(framesStartingAt:)`),
//  so the same O is applied there as `startTime − O` (O > 0 = heard later), and SDI and the desktop
//  move together. A change crossfades from the old read position to the new, equal power, over the
//  stage's splice fade (10 ms), instead of a hard cut on the wire.
//
//  Here rather than in ManifoldCore so it can be tested: a test bundle cannot link ManifoldCore
//  (libav), and this needs nothing but the read it wraps. `AudioTapBuffer` owns one, under its lock;
//  FrameEngine sets it while a live session is open and clears it when the session ends, because the
//  card's read closure is shared with file playback.
//
//  ── THE WEB STREAM'S LINE (2026-12-26) ────────────────────────────────────────────────────────
//
//  On WHEP the audio that belongs with picture time p is stamped p − Δ(p), where Δ is the line fitted
//  from the sender's reports (`SenderReportLineFit`). The computer's sound has followed it since step
//  4e-2; the SDI read did not, so SDI was out by Δ, a different amount on every connection
//  (docs/BUGS.md, "sound on SDI ignores the sender's clock reports"). `setLine` gives this read the
//  SAME offset and slope the mirror hands the steering, level-hold correction included, and the read is
//  at `startTime − O − Δ`:
//
//    * a small change GLIDES: the delay moves by at most `glideBound`, the loop's own authority, with
//      the read interpolated between samples, so nothing is skipped or repeated;
//    * a change past `stepSeconds`, the steering's own coarse step, crossfades like a change of O;
//    * the card's own catch-up steps (up to 2 samples a call, after the picture on SDI slips a frame) are
//      spread over the read the same way, instead of skipped or repeated;
//    * after a break in the reads (output started, un-muted, re-anchored) the delay is on the line at once.
//
//  HLS uses the same line to follow the sound device's clock (`TapCallbackTiming`). NDI has nothing to follow
//  and sets a flat one, for the spread steps: its pictures are stamped on the display's ticks, so the card's
//  loop is always nudging.
//
//  SRT has nothing to follow either and sets the same flat line, so the card's step with a slipped picture is crossfaded.
//
//  With no line (files) the read is what it was: whole samples, bit for bit.
//

import Accelerate
import AudioResample
import Foundation

public struct LiveReadOffsetFader: Sendable {
    /// The crossfade a change takes on SDI: the stage's own splice fade.
    public static let fadeSeconds = LiveAudioResampleStage.crossfadeSeconds
    /// A line move past this is a step: crossfaded, not glided. The steering's coarse step.
    public static let stepSeconds = LiveAudioResampleSteering.Thresholds.adopted.step
    /// The glide's time constant and its limit: the computer's loop's closed-loop figures (§2.2).
    static let glideTau = 1 / LiveAudioResampleController.Gains.adopted.kp
    static let glideBound = LiveAudioResampleController.Gains.adopted.bound

    /// The card's own step (one settling step, or a slip of the picture on SDI) is crossfaded up to here: the card loop's resync
    /// limit. Past it the read starts afresh, as after a break.
    static let cardStepSeconds = 0.100

    /// The largest cursor correction spread over a read: past the loop's 2 samples, well under any real jump.
    static let nudgeSeconds = 3.0 / 48_000

    /// O now, seconds.
    public private(set) var offset = 0.0
    /// (old total delay, fade frames already served); nil = no fade in progress.
    private var fade: (from: Double, done: Int)?
    private var scratch: [Int32] = []

    /// The line: Δ = `offset + slope · (t − at)`. nil = none (one timeline, or a file).
    private var line: (offset: Double, slope: Double, at: Double)?
    /// Δ as last served, and the source time the last read ended at. nil = the next read starts on the line.
    private var served: (delta: Double, end: Double)?
    /// A web stream whose line has not come yet: SDI holds its sound, as the computer's sound waits.
    public private(set) var isAwaitingLine = false
    private var window: [Int32] = []
    private var plane: [Float] = []
    private var taps: [Float] = []

    public init() {}

    /// No offset, no line and no fade: `read` is exactly the wrapped read.
    public var isIdentity: Bool { offset == 0 && fade == nil && line == nil }

    /// Δ as last served on SDI, seconds; nil before the first read on a line.
    public var servedLine: Double? { served?.delta }

    /// A change starts a fade from the current delay. A change during a fade starts a new one from
    /// the old offset; the rest of the first is not finished.
    public mutating func set(_ seconds: Double) {
        guard seconds.isFinite, seconds != offset else { return }
        fade = (offset + (line == nil ? 0 : served?.delta ?? 0), 0)
        offset = seconds
    }

    /// A web stream's session opened: no sound on SDI until `setLine`.
    public mutating func awaitLine() {
        line = nil; served = nil; isAwaitingLine = true
        _ = Self.filter   // built here, never in the card's callback
    }

    /// The line the computer's sound is steering to now.
    public mutating func setLine(offset o: Double, slope: Double, atTime t: Double) {
        guard o.isFinite, slope.isFinite, t.isFinite else { return }
        if line == nil { _ = Self.filter }
        line = (o, slope, t); isAwaitingLine = false
    }

    /// The session ended: back to the wrapped read at once.
    public mutating func clear() { offset = 0; fade = nil; line = nil; served = nil; isAwaitingLine = false }

    /// Read `frameCount` interleaved frames of `channels` for source time `startTime`, through `base`
    /// (the tap's own read: start, count, destination → frames copied).
    public mutating func read(startTime: Double, frameCount: Int, channels: Int, sampleRate: Double,
                              into dst: UnsafeMutablePointer<Int32>,
                              base: (Double, Int, UnsafeMutablePointer<Int32>) -> Int) -> Int {
        guard !isIdentity else { return base(startTime, frameCount, dst) }
        guard channels > 0, sampleRate > 0, frameCount > 0 else { return base(startTime - offset, frameCount, dst) }

        // Where Δ starts and ends over this read.
        var from = 0.0, to = 0.0, nudge = 0.0
        if let l = line {
            let target = l.offset + l.slope * (startTime - l.at), dt = Double(frameCount) / sampleRate
            if let s = served, abs(startTime - s.end) <= Self.cardStepSeconds + Self.nudgeSeconds {
                from = s.delta
                let jump = startTime - s.end
                // The card's anchor loop moves its cursor by up to 2 samples a call, a hard skip or repeat. Spread over the read.
                // Its settling step (NDI, HLS) and its step with a slipped picture are larger: crossfaded from where the sound was going.
                if abs(jump) <= Self.nudgeSeconds { nudge = jump } else { fade = (offset + from + jump, 0) }
                if abs(target - from) > Self.stepSeconds { fade = (offset + from + jump, 0); from = target }
            } else {
                from = target; fade = nil
            }
            let pull = (target - from) * (1 - exp(-dt / Self.glideTau))
            to = from + l.slope * dt + max(-Self.glideBound * dt, min(Self.glideBound * dt, pull))
            from += nudge
        }

        let copied = serve(startTime, frameCount, offset + from, offset + to, channels, sampleRate, dst, base)
        var out = copied
        if let f = fade {
            let n = max(2, Int((Self.fadeSeconds * sampleRate).rounded()))
            let span = min(frameCount, n - f.done)
            var side = scratch; scratch = []   // out of `self` while `serve` uses it
            if side.count < span * channels { side = [Int32](repeating: 0, count: span * channels) }
            let old = side.withUnsafeMutableBufferPointer {
                serve(startTime, span, f.from, f.from, channels, sampleRate, $0.baseAddress!, base)
            }
            for i in 0..<span {
                let theta = Double.pi / 2 * (Double(f.done + i) + 0.5) / Double(n)
                let gOld = cos(theta), gNew = sin(theta)
                for c in 0..<channels {
                    let k = i * channels + c
                    let a = i < old ? Double(side[k]) : 0
                    let b = i < copied ? Double(dst[k]) : 0
                    dst[k] = Int32(clamping: Int64((a * gOld + b * gNew).rounded()))
                }
            }
            scratch = side
            fade = f.done + span >= n ? nil : (f.from, f.done + span)
            // The fade's frames are served even where only the old side existed.
            out = max(copied, min(old, span))
        }
        if line != nil {
            served = out > 0 ? (from + (to - from) * Double(out) / Double(frameCount), startTime + Double(out) / sampleRate) : nil
        }
        return out
    }

    /// The resampler's own table: 64 taps, its first branch an exact unit impulse.
    private static let filter = PolyphasePrototype()

    /// `n` frames for source time `t`, delayed by `d0` seconds at the first and moving evenly to `d1` just past the last.
    /// A whole-sample delay that stays put is a plain copy.
    private mutating func serve(_ t: Double, _ n: Int, _ d0: Double, _ d1: Double, _ ch: Int, _ rate: Double,
                                _ dst: UnsafeMutablePointer<Int32>,
                                _ base: (Double, Int, UnsafeMutablePointer<Int32>) -> Int) -> Int {
        guard line != nil else { return base(t - d0, n, dst) }
        let D = d0 * rate, step = 1 - (d1 - d0) * rate / Double(n)      // input frames per output frame
        if step == 1, abs(D - D.rounded()) < 1e-6 { return base(t - D.rounded() / rate, n, dst) }
        let f = Self.filter, m = f.taps, half = m / 2
        let first = Int((-D).rounded(.down)), last = Int((-D + Double(n - 1) * step).rounded(.down))
        let count = last - first + m, head = half - 1
        if window.count < count * ch { window = [Int32](repeating: 0, count: count * ch) }
        if plane.count < count * ch { plane = [Float](repeating: 0, count: count * ch) }
        if taps.count < m { taps = [Float](repeating: 0, count: m) }
        let have = window.withUnsafeMutableBufferPointer { base(t + Double(first - head) / rate, count, $0.baseAddress!) }
        guard have >= m else { return 0 }
        window.withUnsafeBufferPointer { w in
            plane.withUnsafeMutableBufferPointer { p in
                for c in 0..<ch {
                    vDSP_vflt32(w.baseAddress! + c, vDSP_Stride(ch), p.baseAddress! + c * count, 1, vDSP_Length(have))
                }
            }
        }
        var done = 0
        f.table.withUnsafeBufferPointer { table in
            f.delta.withUnsafeBufferPointer { delta in
                taps.withUnsafeMutableBufferPointer { h in
                    plane.withUnsafeBufferPointer { p in
                        while done < n {
                            let pos = -D + Double(done) * step - Double(first)
                            let k = max(0, Int(pos.rounded(.down)))
                            if k + m > have { break }
                            let phase = max(0, pos - Double(k)) * Double(f.branches)
                            let b = min(Int(phase), f.branches - 1)
                            var mu = Float(phase - Double(b))
                            vDSP_vsma(delta.baseAddress! + b * m, 1, &mu, table.baseAddress! + b * m, 1, h.baseAddress!, 1, vDSP_Length(m))
                            for c in 0..<ch {
                                var acc: Float = 0
                                vDSP_dotpr(p.baseAddress! + c * count + k, 1, h.baseAddress!, 1, &acc, vDSP_Length(m))
                                dst[done * ch + c] = Int32(clamping: Int64(acc.rounded()))
                            }
                            done += 1
                        }
                    }
                }
            }
        }
        return done
    }
}

/// How a web stream's next buffer joins the SDI ring, which counts samples and holds no gaps. A lost packet is a hole: closed up, the
/// sound on SDI would run early by its length for good, while the computer's sound fills it. So the hole is filled with silence and an
/// overlap (a packet out of order) is dropped, as the computer's stage does.
public enum LiveRingJoin {
    /// `gap`: frames from the ring's end to the buffer's first (+ = hole). → silence to write first, and frames to skip of the buffer.
    public static func join(gap: Int, frames: Int) -> (silence: Int, skip: Int) {
        gap >= 0 ? (gap, 0) : (0, min(-gap, frames))
    }
}

/// An Opus packet's length from its first byte (RFC 6716 §3.1–3.2), in frames at 48 kHz.
public enum OpusPacketLength {
    public static func frames(_ packet: UnsafeRawBufferPointer) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        let one: Int
        switch config {
        case 0..<12: one = [480, 960, 1920, 2880][config % 4]
        case 12..<16: one = [480, 960][config % 2]
        default: one = [120, 240, 480, 960][config % 4]
        }
        switch toc & 3 {
        case 0: return one
        case 1, 2: return 2 * one
        default: return packet.count > 1 ? Int(packet[1] & 0x3F) * one : nil
        }
    }
}
