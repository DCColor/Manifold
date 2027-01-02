import XCTest
@testable import LiveAudioResample

/// How long a lost packet can be waited for: SDI's reading, and the computer's queue.
final class LiveReadFrontTests: XCTestCase {

    func testItCountsDownAtNormalSpeed() {
        var f = LiveReadFront()
        XCTAssertNil(f.seconds(until: 10, host: 0), "nothing is reading")
        f.note(end: 9.7, host: 100)
        XCTAssertEqual(f.seconds(until: 10, host: 100)!, 0.3, accuracy: 1e-9)
        XCTAssertEqual(f.seconds(until: 10, host: 100.1)!, 0.2, accuracy: 1e-9)
        XCTAssertNil(f.seconds(until: 10, host: 100.3), "output stopped")
    }

    /// Reading again what was just scheduled must not look like more time.
    func testARewriteDoesNotMoveItBack() {
        var f = LiveReadFront()
        f.note(end: 9.7, host: 100)
        f.note(end: 9.5, host: 100.01)
        XCTAssertEqual(f.seconds(until: 10, host: 100.01)!, 0.29, accuracy: 1e-9)
        f.note(end: 9.72, host: 100.02)
        XCTAssertEqual(f.seconds(until: 10, host: 100.02)!, 0.28, accuracy: 1e-9)
    }

    /// Reads that are each a little later than the first, as real ones are: SDI must be known to be reading at every moment, or a
    /// wait is as long as if there were no SDI. (It was not, for up to 20 ms in every 250: 12.5 ms holes after 3 lost packets.)
    func testJitterNeverHidesTheReading() {
        var f = LiveReadFront()
        for k in 0..<200 {
            let host = 100 + Double(k) * 0.02, jitter = k == 0 ? 0 : 0.0005 * Double(k % 3 + 1)
            f.note(end: 9 + Double(k) * 0.02, host: host + jitter)
            if k % 10 == 5 { f.note(end: 9 + Double(k - 8) * 0.02, host: host + 0.003) }      // a rewrite
            for late in [0.004, 0.010, 0.019] {
                let left = f.seconds(until: 9.3 + Double(k) * 0.02, host: host + late)
                XCTAssertNotNil(left)
                XCTAssertEqual(left ?? 9, 0.3 - late, accuracy: 0.0021)
            }
        }
    }

    func testAJumpBackIsFollowedOnceItLasts() {
        var f = LiveReadFront()
        f.note(end: 9.7, host: 100)
        for k in 1...20 { f.note(end: 5 + Double(k) * 0.02, host: 100 + Double(k) * 0.02) }
        XCTAssertEqual(f.seconds(until: 10, host: 100.4)!, 4.6, accuracy: 1e-9)
    }

    func testTheComputersQueue() {
        let p = QueuePlant()
        let s = LiveAudioResampleSteering(tag: "[T]", mode: .loop, clock: p, gains: .adopted, thresholds: .adopted,
                                          reportsWindows: false, readTimebase: { p.timebase }, hostNow: { p.host },
                                          write: { m, h, _ in p.pending = (m, h, 1, h + p.writeLatency) }, log: nil)
        XCTAssertNil(s.queuedSeconds(), "nothing is playing")
        p.deliver(upTo: 0.3)
        s.sample(enqueuedFrontier: p.frontier)
        s.anchor(media: 0, host: 0)
        XCTAssertEqual(s.queuedSeconds(), 0, "a write is settling")
        p.host = 2
        p.deliver(upTo: 2.25)
        s.sample(enqueuedFrontier: p.frontier)
        XCTAssertEqual(s.queuedSeconds()!, 0.25, accuracy: 0.02)
        s.retire()
        XCTAssertNil(s.queuedSeconds())
    }

    /// A queue that is low because packets were kept back on purpose does not lower the advance a user may set.
    func testAWaitDoesNotLowerTheAdvance() {
        func advance(_ afterWait: Bool) -> Double {
            let p = QueuePlant()
            let s = LiveAudioResampleSteering(tag: "[T]", mode: .loop, clock: p, gains: .adopted, thresholds: .adopted,
                                              reportsWindows: false, readTimebase: { p.timebase }, hostNow: { p.host },
                                              write: { m, h, _ in p.pending = (m, h, 1, h + p.writeLatency) }, log: nil)
            p.deliver(upTo: 0.3); s.sample(enqueuedFrontier: p.frontier); s.anchor(media: 0, host: 0)
            for k in 1...200 {
                p.host = Double(k) * 0.02
                if k >= 150 && k < 158 { continue }          // eight packets kept back, then all at once
                p.deliver(upTo: 0.3 + p.host)
                s.sample(enqueuedFrontier: p.frontier, afterWait: afterWait && k == 158)
            }
            return s.availableAdvanceSeconds()!
        }
        XCTAssertGreaterThan(advance(true), advance(false) + 0.1)
    }
}
