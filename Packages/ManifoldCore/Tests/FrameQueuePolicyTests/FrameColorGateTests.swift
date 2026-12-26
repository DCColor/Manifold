import XCTest
@testable import FrameQueuePolicy

/// A stream's color change stays with its frame (`FrameColorGate`). The simulation below is the renderer's loop: a tick selects,
/// the main thread prepares a change some ticks after it is asked for, and the state in force is the last one installed.
final class FrameColorGateTests: XCTestCase {
    private struct Frame { let pts: Double; let edge: UInt64 }

    /// Runs `ticks` at 120 Hz. `clock` maps host time to stream time. Returns (pts, frame's change, change in force) per drawn frame.
    private func run(_ frames: [(arrives: Double, frame: Frame)], ticks: Int, mainTakes: Double,
                     clock: (Double) -> Double) -> [(host: Double, pts: Double, edge: UInt64, inForce: UInt64)] {
        var gate = FrameColorGate(), queue: [Frame] = [], incoming = frames, prepared: [(at: Double, edge: UInt64)] = []
        var inForce: UInt64 = 0, drawn: [(Double, Double, UInt64, UInt64)] = []
        func ask(_ host: Double) {
            if let head = queue.first, gate.request(head.edge) { prepared.append((host + mainTakes, head.edge)) }
        }
        for n in 0..<ticks {
            let host = Double(n) / 120
            while let f = incoming.first, f.arrives <= host {
                incoming.removeFirst()
                if !gate.isStale(f.frame.edge) { queue.append(f.frame); ask(host) }
            }
            while let p = prepared.first, p.at <= host { prepared.removeFirst(); gate.markReady(p.edge) }
            if let i = gate.selection(count: queue.count, limit: clock(host), pts: { queue[$0].pts }, edge: { queue[$0].edge }) {
                let f = queue[i]
                queue.removeFirst(i + 1)
                if f.edge > gate.drawn { inForce = f.edge }
                gate.markDrawn(f.edge)
                drawn.append((host, f.pts, f.edge, inForce))
                ask(host)
            }
        }
        return drawn
    }

    private func stream(_ n: Int, edge: (Int) -> UInt64) -> [(arrives: Double, frame: Frame)] {
        (0..<n).map { (Double($0) / 24, Frame(pts: Double($0) / 24, edge: edge($0))) }
    }

    /// The measured fault: the clock starts 0.38 s behind, then a realign brings the first frame 81 ms nearer.
    func testAStartupRealignCannotDrawTheFirstFramesUnderTheAssumedColor() {
        let drawn = run(stream(48) { _ in 1 }, ticks: 240, mainTakes: 0.002) { host in host - (host < 0.2 ? 0.381 : 0.300) }
        XCTAssertGreaterThan(drawn.count, 30)
        XCTAssertTrue(drawn.allSatisfy { $0.edge == $0.inForce })
        // And the first picture is not late: it is drawn on the tick it is due.
        XCTAssertEqual(drawn[0].host, 0.300, accuracy: 1.0 / 120 + 1e-9)
        XCTAssertEqual(drawn[0].pts, 0)
    }

    /// Mid-stream, with the clock jumping forward (a snap) and backward (a realign) around the change.
    func testAMidStreamChangeStaysWithItsFrameWhenTheClockJumps() {
        for jump in [-0.1, -0.03, 0.03, 0.1] {
            for at in stride(from: 0.8, to: 1.4, by: 0.05) {
                let drawn = run(stream(60) { $0 < 24 ? 1 : 2 }, ticks: 360, mainTakes: 0.003) { host in
                    host - 0.3 + (host >= at ? jump : 0)
                }
                XCTAssertTrue(drawn.allSatisfy { $0.edge == $0.inForce }, "jump \(jump) at \(at)")
                XCTAssertEqual(drawn.last?.edge, 2)
            }
        }
    }

    /// The change is asked for one frame ahead, so it costs the stream no frame.
    func testAMidStreamChangeCostsNoFrame() {
        let drawn = run(stream(48) { $0 < 24 ? 1 : 2 }, ticks: 300, mainTakes: 0.003) { $0 - 0.3 }
        XCTAssertEqual(drawn.map(\.pts), (0..<48).map { Double($0) / 24 })
    }

    /// A slow main thread holds the picture before the change. It never draws ahead of it.
    func testASlowMainThreadHoldsThePictureRatherThanDrawingItWrong() {
        let drawn = run(stream(60) { $0 < 24 ? 1 : 2 }, ticks: 400, mainTakes: 0.25) { $0 - 0.3 }
        XCTAssertTrue(drawn.allSatisfy { $0.edge == $0.inForce })
        XCTAssertTrue(drawn.contains { $0.edge == 2 })
        XCTAssertEqual(drawn.map(\.pts), drawn.map(\.pts).sorted())
    }

    /// Every frame carries its change, so losing the first one to a full queue loses nothing.
    func testTheChangeSurvivesItsFirstFrameBeingDropped() {
        var frames = stream(48) { $0 < 24 ? 1 : 2 }
        frames.removeSubrange(24..<27)
        let drawn = run(frames, ticks: 300, mainTakes: 0.003) { $0 - 0.3 }
        XCTAssertTrue(drawn.allSatisfy { $0.edge == $0.inForce })
        XCTAssertTrue(drawn.contains { $0.edge == 2 })
    }

    func testAFileFrameIsNeverHeld() {
        let gate = FrameColorGate()
        XCTAssertTrue(gate.admits(0))
        XCTAssertFalse(gate.isStale(0))
        XCTAssertEqual(gate.selection(count: 3, limit: 1, pts: { [0, 1, 2][$0] }, edge: { _ in 0 }), 1)
    }

    func testAFrameOfAReplacedChangeIsStale() {
        var gate = FrameColorGate()
        XCTAssertTrue(gate.request(3)); XCTAssertFalse(gate.request(3)); XCTAssertFalse(gate.request(2))
        gate.markReady(3); gate.markDrawn(3)
        XCTAssertTrue(gate.isStale(2)); XCTAssertFalse(gate.isStale(3)); XCTAssertFalse(gate.isStale(4))
    }
}
