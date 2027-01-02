//
//  ArrivalLineTests.swift
//  LiveAudioResampleTests
//
//  A session whose Sender Reports do not describe its timestamps keeps its sound in place from the packets' arrival; one
//  whose reports do is left exactly as it was. The sender is built from clocks, and reports and packets go in as the bridge
//  sends them: 32-bit timestamps with random origins that wrap, one report and one earliest packet per track per second.
//

import XCTest
@testable import LiveAudioResample

final class ArrivalLineTests: XCTestCase {

    /// At true time t the video timestamp is t + ramp·t + `stamps(t)`; audio is exact. The reports tell `told(t)` of that.
    struct Session {
        var ramp = 0.0
        var stamps: (Double) -> Double = { _ in 0 }          // jumps in the video timestamps
        var told: ((Double) -> Double)? = nil                 // the part of the timestamp error in the reports (nil: all)
        var delayV: (Double) -> Double = { _ in 0.040 }
        var delayA: (Double) -> Double = { _ in 0.015 }
        var jitter = 0.0005, reportNoise = 0.0
        var sends: (Double) -> Bool = { _ in true }
        var origin: UInt32 = 0xFFFF_0000                      // wraps within the first second of either clock
    }

    struct Result { var errors: [(t: Double, ms: Double)] = [], identical = true, engagedAt: Double?, rate = 0.0, jump = 0.0, log: [String] = []
        func worst(after t: Double = 0) -> Double { errors.filter { $0.t >= t }.map { abs($0.ms) }.max() ?? 0 } }

    /// The error is how far the sound sits from the picture, from where the first line put it: + = offset too high.
    private func run(_ s: Session, seconds: Int, seed: UInt64 = 1) -> Result {
        let sink = LogSink(); var rng = TestRNG(state: seed), r = Result()
        let fit = SenderReportLineFit.make(timeline: .rtpSenderReports, tag: "t", reportsWindows: false, log: { sink.append($0) })!
        let bare = SenderReportLineFit.make(timeline: .rtpSenderReports, tag: "b", reportsWindows: false, log: nil)!
        func ticks(_ pts: Double, _ clock: Double) -> UInt32 { s.origin &+ UInt32(truncatingIfNeeded: Int64((pts * clock).rounded())) }
        func ntp(_ t: Double) -> UInt64 { (3_900_000_000 << 32) + UInt64(t * 4_294_967_296) }
        let told = s.told ?? { s.ramp * $0 + s.stamps($0) }
        var last: (x: Double, o: Double)?, first: Double?
        for k in 0..<seconds {
            let t = Double(k) + 0.5
            guard s.sends(t) else { continue }
            let vpts = t + s.ramp * t + s.stamps(t)
            // A report says: this timestamp was at this instant. What it leaves out of the error goes into its instant.
            let noise = s.reportNoise * rng.gaussian()
            for f in [fit, bare] {
                f.noteSenderReport(.video, ntp: ntp(t + vpts - t - told(t) + 1 + noise), rtp: ticks(vpts, 90_000), audioOrigin: s.origin, videoOrigin: s.origin)
                f.noteSenderReport(.audio, ntp: ntp(t + 1), rtp: ticks(t, 48_000), audioOrigin: s.origin, videoOrigin: s.origin)
            }
            fit.noteArrival(.video, rtp: ticks(vpts, 90_000), host: 50 + t + s.delayV(t) - s.jitter * log(max(1e-9, rng.uniform())))
            fit.noteArrival(.audio, rtp: ticks(t, 48_000), host: 50 + t + s.delayA(t) - s.jitter * log(max(1e-9, rng.uniform())))
            for j in 0..<10 {
                let x = vpts - 0.3 + Double(j) * 0.1
                guard let e = fit.evaluate(atVideoTime: x), let b = bare.evaluate(atVideoTime: x) else { continue }
                if e != b { r.identical = false }
                if fit.followsArrival, r.engagedAt == nil { r.engagedAt = t }
                r.rate = max(r.rate, abs(e.slope))
                if let l = last, x > l.x { r.jump = max(r.jump, abs(e.offset - l.o) - 700e-6 * (x - l.x)) }
                last = fit.followsArrival ? (x, e.offset) : nil
                let truth = s.ramp * t + s.stamps(t), m = e.offset - truth
                if first == nil { first = m }
                if j == 3 { r.errors.append((t, (m - first!) * 1e3)) }
            }
        }
        r.log = sink.all
        return r
    }

    // MARK: - Reports that leave the slope out

    func testSlowVideoStampsWithFlatReportsStayWithinTenMillisecondsForThreeHours() {
        for seed in 1...4 as ClosedRange<UInt64> {
            let r = run(Session(ramp: -111e-6, told: { _ in 0 }), seconds: 10_800, seed: seed)
            XCTAssertNotNil(r.engagedAt); XCTAssertLessThan(r.engagedAt ?? .infinity, 80)
            XCTAssertLessThan(r.worst(), 10, "seed \(seed)")
            XCTAssertLessThan(r.worst(after: 400), 2, "seed \(seed)")
            XCTAssertLessThan(r.jump, 1e-4, "no step at the change-over or after"); XCTAssertLessThan(r.rate, 300e-6)
        }
    }

    func testFastVideoStampsWithFlatReports() {
        let r = run(Session(ramp: 66.6e-6, told: { _ in 0 }), seconds: 7200)
        XCTAssertLessThan(r.worst(), 10); XCTAssertLessThan(r.worst(after: 600), 2); XCTAssertLessThan(r.jump, 1e-4)
    }

    func testReportsThatStopFollowingHalfWay() {
        let r = run(Session(ramp: 66.6e-6, told: { 66.6e-6 * min($0, 1500) }), seconds: 5400)
        XCTAssertGreaterThan(r.engagedAt ?? 0, 1500)
        XCTAssertLessThan(r.worst(), 15); XCTAssertLessThan(r.worst(after: 2400), 4); XCTAssertLessThan(r.jump, 1e-4)
    }

    // MARK: - Reports that are right: nothing changes, to the bit

    func testCorrectReportsAreUntouched() {
        for (n, ramp) in [0, 66.6e-6, -111e-6, 20e-6].enumerated() {
            for seed in [1, 6, 8] as [UInt64] {
                let r = run(Session(ramp: ramp, jitter: 0.002, reportNoise: n % 2 == 0 ? 0 : 0.0095), seconds: 3600, seed: seed)
                XCTAssertNil(r.engagedAt, "ramp \(ramp) seed \(seed): \(r.log)"); XCTAssertTrue(r.identical)
            }
        }
    }

    func testChangesOfDelayAreNotASlide() {
        let steps: [(Double) -> Double] = [{ $0 < 600 ? 0.040 : 0.160 }, { $0 < 600 ? 0.160 : 0.040 }, { $0 < 600 ? 0.040 : 0.0447 },
                                           { ($0 / 300).truncatingRemainder(dividingBy: 2) < 1 ? 0.040 : 0.070 }]
        for (n, d) in steps.enumerated() {
            let r = run(Session(delayV: d), seconds: 2400)
            XCTAssertNil(r.engagedAt, "delay case \(n): \(r.log)"); XCTAssertTrue(r.identical)
        }
    }

    func testAJumpInTheStampsThatTheReportsTellIsUntouched() {
        let r = run(Session(stamps: { $0 < 600 ? 0 : 0.5 }), seconds: 1800)
        XCTAssertNil(r.engagedAt); XCTAssertTrue(r.identical)
    }

    // MARK: - A stumble, a pause, a jump, while following the packets

    func testAChangeOfDelayIsNotFollowed() {
        let r = run(Session(ramp: -111e-6, told: { _ in 0 }, delayV: { $0 < 1200 ? 0.040 : 0.120 }), seconds: 3600)
        XCTAssertLessThan(r.worst(), 10, "\(r.log)"); XCTAssertLessThan(r.worst(after: 1600), 3); XCTAssertLessThan(r.jump, 1e-4)
    }

    func testAStumbleThatHoldsBothTracksBack() {
        let late: (Double) -> Double = { t in t > 1200 && t < 1212 ? 1.5 - (t - 1200) * 0.12 : 0 }
        let r = run(Session(ramp: -111e-6, told: { _ in 0 }, delayV: { 0.04 + late($0) }, delayA: { 0.015 + late($0) * 0.9 }), seconds: 3600)
        XCTAssertLessThan(r.worst(), 10, "\(r.log)"); XCTAssertLessThan(r.worst(after: 1600), 3)
    }

    func testAPause() {
        for gap in [8.0, 40, 400] {
            let r = run(Session(ramp: -111e-6, told: { _ in 0 }, sends: { $0 < 1200 || $0 > 1200 + gap }), seconds: 3600)
            XCTAssertLessThan(r.worst(), 10, "gap \(gap) \(r.log)"); XCTAssertLessThan(r.worst(after: 2200), 3)
        }
    }

    func testAStepInReportsAlreadyKnownWrongIsNotFollowed() {
        let r = run(Session(ramp: -111e-6, told: { $0 < 1200 ? 0 : 0.160 }), seconds: 3600)
        XCTAssertLessThan(r.worst(), 10, "\(r.log)"); XCTAssertLessThan(r.jump, 1e-4)
    }

    func testAJumpInTheStampsIsFollowedWhenTheReportsTellIt() {
        let r = run(Session(ramp: -111e-6, stamps: { $0 < 1200 ? 0 : 0.5 }, told: { $0 < 1200 ? 0 : 0.5 }), seconds: 3600)
        XCTAssertLessThan(r.worst(after: 1300), 10, "\(r.log)")
        // As slow to see as three blocks; the reports' own line takes eight pairs.
        XCTAssertLessThan(r.errors.filter { $0.t > 1200 && abs($0.ms) > 20 }.count, 25)
    }

    // MARK: - Nothing to go on

    func testWithoutReportsThereIsNoLine() {
        let fit = SenderReportLineFit.make(timeline: .rtpSenderReports, tag: "t", reportsWindows: false, log: nil)!
        for k in 0..<300 { fit.noteArrival(.video, rtp: UInt32(k) * 90_000, host: Double(k)); fit.noteArrival(.audio, rtp: UInt32(k) * 48_000, host: Double(k)) }
        XCTAssertNil(fit.evaluate(atVideoTime: 10)); XCTAssertFalse(fit.followsArrival)
    }
}
