import XCTest
@testable import OutputPacing

final class TickEdgeNudgeTests: XCTestCase {
    /// NDI at 59.94: pictures arrive every 2 ticks (or 1 and 3, near the arrival edge), are stamped on the tick, and are held `hold`.
    private func lost(hold: Double, tick: Double, every: Int, nudged: Bool, pictures: Int = 20_000) -> (lost: Int, late: Double) {
        var g = SystemRandomNumberGenerator(), queue: [Double] = [], n = TickEdgeNudge(), lost = 0, late = 0.0, next = 0
        for k in 0..<(pictures * every) {
            let now = Double(k) * tick + Double.random(in: -2e-5...2e-5, using: &g)
            if k >= next { queue.append(now + (Int.random(in: 0..<5, using: &g) == 0 ? 4e-5 : 6e-4) + Double.random(in: -4e-5...4e-5, using: &g) + hold)
                next = (k / every + 1) * every + (Bool.random(using: &g) ? 0 : 1) }
            let limit = nudged ? n.limit(now) : now, due = queue.filter { $0 <= limit }
            if let p = due.last { if k > 2000 { lost += due.count - 1 }; late = max(late, now - p); queue.removeFirst(due.count) }
            n.note(now: now, drew: due.last)
            XCTAssertTrue(n.ahead == 0 || n.ahead == TickEdgeNudge.step)
        }
        return (lost, late)
    }

    func testAHoldOfWholeTicksLosesNothing() {
        for (tick, every) in [(1001.0 / 120_000, 2), (1001.0 / 72_000, 3)] {
            let hold = 6 * tick - 6e-4
            XCTAssertGreaterThan(lost(hold: hold, tick: tick, every: every, nudged: false).lost, every == 2 ? 100 : -1)
            XCTAssertEqual(lost(hold: hold, tick: tick, every: every, nudged: true).lost, 0)
        }
    }

    func testAnyHoldLosesNothingAndIsNeverLater() {
        let tick = 1001.0 / 120_000
        for k in 0..<84 {
            let r = lost(hold: 0.04 + Double(k) * 1e-4, tick: tick, every: 2, nudged: true, pictures: 3000)
            XCTAssertEqual(r.lost, 0, "hold step \(k)"); XCTAssertLessThan(r.late, tick + 1e-3)   // the stamp's own spread, never the nudge
        }
    }

    func testOffTheEdgeItDoesNothing() {
        let tick = 1001.0 / 120_000; var n = TickEdgeNudge()
        for k in 1..<5000 { n.note(now: Double(k) * tick, drew: k % 2 == 0 ? Double(k) * tick - 0.004 : nil); XCTAssertEqual(n.ahead, 0) }
    }
}
