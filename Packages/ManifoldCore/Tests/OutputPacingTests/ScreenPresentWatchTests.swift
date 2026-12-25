import XCTest
@testable import OutputPacing

/// The on-screen count (docs/BUGS.md, 2026-12-24): presents that never reach the screen are a stop, and nothing else is.
final class ScreenPresentWatchTests: XCTestCase {
    private let f = 1001.0 / 24000

    /// Presents at the source rate from `t`, each shown or not; returns the events.
    private func run(_ w: inout ScreenPresentWatch, from t: Double, count: Int, shown: Bool, step: Double? = nil) -> [ScreenPresentWatch.Event] {
        var out: [ScreenPresentWatch.Event] = []
        for i in 0..<count {
            let at = t + Double(i) * (step ?? f)
            if let e = w.notePresent(at: at) { out.append(e) }
            if shown, let e = w.noteShown(at: at + 0.02) { out.append(e) }
        }
        return out
    }

    func testNormalPlaybackSaysNothingAndCountsBoth() {
        var w = ScreenPresentWatch()
        XCTAssertEqual(run(&w, from: 0, count: 2400, shown: true), [])
        XCTAssertEqual(w.presented, 2400); XCTAssertEqual(w.shown, 2400)
    }

    func testAFreezeIsReportedOnceAndSoIsTheReturn() {
        var w = ScreenPresentWatch()
        _ = run(&w, from: 0, count: 240, shown: true)
        let stop = run(&w, from: 10.01, count: 2400, shown: false)
        XCTAssertEqual(stop.count, 1)
        guard case .stopped(let n, let s)? = stop.first else { return XCTFail() }
        XCTAssertEqual(s, 2, accuracy: 0.05); XCTAssertEqual(n, 49, accuracy: 1)
        XCTAssertEqual(w.shown, 240)
        let back = run(&w, from: 200, count: 100, shown: true)
        XCTAssertEqual(back.count, 1)
        guard case .resumed(let gap)? = back.first else { return XCTFail() }
        XCTAssertGreaterThan(gap, 180)
    }

    func testAHiddenWindowIsNotJudged() {
        var w = ScreenPresentWatch()
        w.setVisible(false)
        XCTAssertEqual(run(&w, from: 0, count: 2400, shown: false), [])
        w.setVisible(true)
        XCTAssertEqual(run(&w, from: 101, count: 40, shown: false), [], "the count starts again when the window is seen")
        XCTAssertEqual(run(&w, from: 101 + 40 * f, count: 40, shown: false).count, 1)
    }

    func testAPausedWindowsOccasionalRepaintsAreNotAStop() {
        var w = ScreenPresentWatch()
        XCTAssertEqual(run(&w, from: 0, count: 50, shown: false, step: 3), [])
    }

    func testAFewUnshownPresentsOfASlowSourceAreNotAStop() {
        var w = ScreenPresentWatch()
        XCTAssertEqual(run(&w, from: 0, count: 6, shown: false, step: 0.5), [])
    }

    func testAStallShorterThanTheLimitSaysNothing() {
        var w = ScreenPresentWatch()
        _ = run(&w, from: 0, count: 100, shown: true)
        XCTAssertEqual(run(&w, from: 5, count: 40, shown: false), [])
        XCTAssertEqual(run(&w, from: 5 + 40 * f, count: 10, shown: true), [])
    }
}
