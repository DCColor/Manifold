//
//  LiveReadLineTests.swift
//
//  SDI's sound on a web stream follows the sender's line (docs/BUGS.md, "sound on SDI ignores the sender's clock reports").
//  The source here is a tone whose value says where it was read from, so a wrong delay, a skip or a repeat all show.
//

import XCTest
@testable import LiveAudioResample

final class LiveReadLineTests: XCTestCase {
    private let rate = 48_000.0, ch = 2, amp = 1e9, hz = 1000.0
    /// The tap: a 1 kHz tone on source time (right channel inverted), held from t = 0 to `end`.
    private func tap(end: Double = 1e6) -> (Double, Int, UnsafeMutablePointer<Int32>) -> Int {
        { [rate, ch, amp, hz] t, n, dst in
            let k = Int((t * rate).rounded()); guard k >= 0 else { return 0 }
            let have = max(0, min(n, Int(end * rate) - k))
            for i in 0..<have {
                let v = Int32((amp * sin(2 * .pi * hz * Double(k + i) / rate)).rounded())
                dst[i * ch] = v; dst[i * ch + 1] = -v
            }
            return have
        }
    }
    /// The card's callback: contiguous reads of 960 frames from `start`. → left, right.
    private func play(_ f: inout LiveReadOffsetFader, from start: Double, seconds: Double, tap: (Double, Int, UnsafeMutablePointer<Int32>) -> Int,
                      each: (inout LiveReadOffsetFader, Double) -> Void = { _, _ in }) -> [Double] {
        var out: [Double] = [], t = start, buf = [Int32](repeating: 0, count: 960 * ch)
        for _ in 0..<Int((seconds * rate / 960).rounded()) {
            each(&f, t)
            let n = buf.withUnsafeMutableBufferPointer { f.read(startTime: t, frameCount: 960, channels: ch, sampleRate: rate, into: $0.baseAddress!, base: tap) }
            XCTAssertEqual(n, 960)
            for i in 0..<960 { out.append(Double(buf[i * ch])); XCTAssertEqual(buf[i * ch + 1], -buf[i * ch], accuracy: 64) }
            t += 960 / rate
        }
        return out
    }
    /// The delay of a stretch of the output against the tone, seconds, near `about` (the tone repeats each 1 ms).
    private func delay(_ x: ArraySlice<Double>, start: Double, about: Double) -> Double {
        var s = 0.0, c = 0.0
        for i in x.indices { let p = 2 * .pi * hz * (start + Double(i) / rate); s += x[i] * sin(p); c += x[i] * cos(p) }
        let d = -atan2(c, s) / (2 * .pi * hz)
        return d + ((about - d) * hz).rounded() / hz
    }
    /// A tone sample is 2·cos(ω)·x₋₁ − x₋₂: what is left over is a click, a skip or a repeat.
    private func worstClick(_ x: [Double]) -> Double {
        let k = 2 * cos(2 * .pi * hz / rate); return (2..<x.count).map { abs(x[$0] - k * x[$0 - 1] + x[$0 - 2]) }.max()! / amp
    }

    func testSDIPlaysTheSendersOffsetFromTheFirstSample() {
        for d in [0.0600037, -0.0400512, 0.0] {
            var f = LiveReadOffsetFader(); f.awaitLine()
            XCTAssertTrue(f.isAwaitingLine)
            f.setLine(offset: d, slope: 0, atTime: 10)
            XCTAssertFalse(f.isAwaitingLine)
            let x = play(&f, from: 10, seconds: 1, tap: tap())
            XCTAssertEqual(delay(x[0..<4800], start: 10, about: d), d, accuracy: 2e-6)
            XCTAssertEqual(delay(x[43200..<48000], start: 10, about: d), d, accuracy: 2e-6)
            XCTAssertLessThan(worstClick(x), 1e-4)
        }
    }

    func testTheUsersOffsetAddsToTheLine() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0.0332, slope: 0, atTime: 0); f.set(-0.050)
        let x = play(&f, from: 20, seconds: 0.5, tap: tap())
        XCTAssertEqual(delay(x[4800..<24000], start: 20, about: -0.0168), -0.0168, accuracy: 2e-6)
    }

    func testAMovedLineGlidesWithoutAClickAndArrives() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0.060, slope: 0, atTime: 0)
        let x = play(&f, from: 10, seconds: 60, tap: tap()) { f, t in if t > 11 { f.setLine(offset: 0.070, slope: 0, atTime: t) } }
        XCTAssertLessThan(worstClick(x), 1e-3, "no skip, repeat or fade: one skipped sample reads about 0.13")
        XCTAssertEqual(f.servedLine!, 0.070, accuracy: 1e-4)
        XCTAssertEqual(delay(x[(x.count - 4800)..<x.count], start: 10, about: 0.070), 0.070, accuracy: 1e-4)
        XCTAssertLessThan(delay(x[96000..<96480], start: 10, about: 0.0615), 0.0625, "a glide, not a jump")
    }

    func testASlopeIsFollowedForHalfAnHourWithoutLag() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0.010, slope: 70e-6, atTime: 0)
        var buf = [Int32](repeating: 0, count: 960 * ch), t = 5.0; let src: (Double, Int, UnsafeMutablePointer<Int32>) -> Int = { _, n, _ in n }
        for _ in 0..<90_000 { _ = buf.withUnsafeMutableBufferPointer { f.read(startTime: t, frameCount: 960, channels: ch, sampleRate: rate, into: $0.baseAddress!, base: src) }; t += 0.02 }
        XCTAssertEqual(f.servedLine!, 0.010 + 70e-6 * t, accuracy: 1e-6)
        XCTAssertGreaterThan(f.servedLine!, 0.13)
    }

    func testAStepCrossfadesAndIsWholeAtOnce() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0, slope: 0, atTime: 0)
        let x = play(&f, from: 10, seconds: 2, tap: tap()) { f, t in if t > 10.99 { f.setLine(offset: 0.0952, slope: 0, atTime: t) } }
        XCTAssertEqual(delay(x[43200..<48000], start: 10, about: 0), 0, accuracy: 2e-6)
        XCTAssertEqual(delay(x[48480..<53280], start: 10, about: 0.0952), 0.0952, accuracy: 2e-6)
        XCTAssertLessThan(worstClick(x), 0.05, "a 10 ms crossfade")
    }

    func testTheCardsCatchUpStepsAreSpreadNotSkipped() {
        for step in [2, -2] {
            var f = LiveReadOffsetFader(); f.setLine(offset: 0.0301, slope: 0, atTime: 0)
            var out: [Double] = [], t = 10.0, buf = [Int32](repeating: 0, count: 960 * ch)
            for k in 0..<200 {
                if k >= 50, k < 150 { t += Double(step) / rate }   // DeckLinkBridge's anchor loop, 100 calls
                _ = buf.withUnsafeMutableBufferPointer { f.read(startTime: t, frameCount: 960, channels: ch, sampleRate: rate, into: $0.baseAddress!, base: tap()) }
                for i in 0..<960 { out.append(Double(buf[i * ch])) }
                t += 960 / rate
            }
            XCTAssertLessThan(worstClick(out), 1e-3)
            let moved = 0.0301 - Double(100 * step) / rate         // it did move, by exactly what the loop asked
            XCTAssertEqual(delay(out[(out.count - 4800)..<out.count], start: 10, about: moved), moved, accuracy: 1e-5)
        }
    }

    /// NDI and HLS: the card's one settling step moves its read by up to a frame. It crossfades, and the new place is exact.
    func testTheSettlingStepCrossfades() {
        for jump in [1546.0 / 48_000, -1546.0 / 48_000] {   // whole samples, as the card's loop steps
            var f = LiveReadOffsetFader(); f.setLine(offset: 0, slope: 0, atTime: 0)
            let a = play(&f, from: 10, seconds: 0.2, tap: tap())
            let b = play(&f, from: 10.2 + jump, seconds: 0.2, tap: tap())
            XCTAssertLessThan(worstClick(a + b), 0.02, "a hard jump of 32.2 ms reads about 0.12")
            XCTAssertEqual(delay(b[4800..<9600], start: 10.2 + jump, about: 0), 0, accuracy: 2e-6)
        }
    }

    /// The picture slips on SDI and the sound goes with it, one or two frames at any rate, both ways (PictureSlipFollower.h).
    func testAStepWithASlippedPictureCrossfades() {
        for frames in [2002, -2002, 2000, 1920, 1602, -1602, 801, -801, 4004, -4004] {
            let jump = Double(frames) / rate
            var f = LiveReadOffsetFader(); f.setLine(offset: 0, slope: 0, atTime: 0)
            let a = play(&f, from: 10, seconds: 0.2, tap: tap()), b = play(&f, from: 10.2 + jump, seconds: 0.2, tap: tap())
            XCTAssertLessThan(worstClick(a + b), 0.02, "\(frames) samples")
            XCTAssertEqual(delay(b[480..<5280], start: 10.2 + jump, about: 0), 0, accuracy: 2e-6, "whole after 10 ms")
        }
    }

    /// SRT's flat line: until the card steps, the read is the tap's own samples, bit for bit.
    func testAFlatLineIsThePlainRead() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0, slope: 0, atTime: 0)
        var got = [Int32](repeating: 0, count: 960 * ch), want = got, t = 10.0
        for _ in 0..<50 {
            _ = got.withUnsafeMutableBufferPointer { f.read(startTime: t, frameCount: 960, channels: ch, sampleRate: rate, into: $0.baseAddress!, base: tap()) }
            _ = want.withUnsafeMutableBufferPointer { tap()(t, 960, $0.baseAddress!) }
            XCTAssertEqual(got, want); t += 960 / rate
        }
    }

    func testStartingOutputAgainStartsOnTheLine() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0.020, slope: 0, atTime: 0)
        _ = play(&f, from: 10, seconds: 1, tap: tap())
        f.setLine(offset: 0.045, slope: 0, atTime: 30)
        let x = play(&f, from: 30, seconds: 0.2, tap: tap())
        XCTAssertEqual(delay(x[0..<4800], start: 30, about: 0.045), 0.045, accuracy: 2e-6)
    }

    func testAShortTapServesWhatItHasAndCarriesOn() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0.0101, slope: 0, atTime: 0)
        var buf = [Int32](repeating: 0, count: 960 * ch)
        func read(_ t: Double, _ end: Double) -> Int { buf.withUnsafeMutableBufferPointer { f.read(startTime: t, frameCount: 960, channels: ch, sampleRate: rate, into: $0.baseAddress!, base: tap(end: end)) } }
        let n = read(10, 10)
        XCTAssertTrue((440...490).contains(n), "\(n)")
        let last = Double(buf[(n - 1) * ch]), before = Double(buf[(n - 2) * ch])
        XCTAssertEqual(read(10 + Double(n) / rate, 20), 960)
        XCTAssertEqual(Double(buf[0]), 2 * cos(2 * .pi * hz / rate) * last - before, accuracy: 1e-4 * amp, "joins on")
        XCTAssertEqual(read(-5, 20), 0)
    }

    func testWithNoLineTheReadIsUntouched() {
        var f = LiveReadOffsetFader(); f.setLine(offset: 0.02, slope: 1e-5, atTime: 0); f.clear()
        XCTAssertTrue(f.isIdentity); XCTAssertFalse(f.isAwaitingLine); XCTAssertNil(f.servedLine)
        var a = [Int32](repeating: 0, count: 960 * ch), b = a
        XCTAssertEqual(a.withUnsafeMutableBufferPointer { f.read(startTime: 3.3, frameCount: 960, channels: ch, sampleRate: rate, into: $0.baseAddress!, base: tap()) }, 960)
        _ = b.withUnsafeMutableBufferPointer { tap()(3.3, 960, $0.baseAddress!) }
        XCTAssertEqual(a, b)
    }

    func testALostPacketKeepsItsTimeInTheRing() {
        XCTAssertTrue(LiveRingJoin.join(gap: 0, frames: 960) == (0, 0))
        XCTAssertTrue(LiveRingJoin.join(gap: 960, frames: 960) == (960, 0))      // one lost
        XCTAssertTrue(LiveRingJoin.join(gap: -1920, frames: 960) == (0, 960))    // it came late: already filled
        XCTAssertTrue(LiveRingJoin.join(gap: -5, frames: 960) == (0, 5))
    }

    func testOpusPacketLength() {
        func n(_ b: [UInt8]) -> Int? { b.withUnsafeBytes { OpusPacketLength.frames($0) } }
        XCTAssertEqual(n([0xFC, 0]), 960)      // CELT fullband 20 ms, one frame: what WebRTC sends
        XCTAssertEqual(n([0xF0]), 480)         // CELT fullband 10 ms
        XCTAssertEqual(n([0x78]), 960)         // hybrid 20 ms
        XCTAssertEqual(n([0x08]), 960)         // SILK 20 ms
        XCTAssertEqual(n([0xFD]), 1920)        // two frames
        XCTAssertEqual(n([0xFF, 0x03]), 2880)  // three frames
        XCTAssertNil(n([])); XCTAssertNil(n([0xFF]))
    }
}
