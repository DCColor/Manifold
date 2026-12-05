import XCTest
import OutputPacing

/// The audio-only virtual frame timeline (`VirtualTimeline`) and its 1 ms hysteresis at the half-frame edge (0.9.7; docs/BUGS.md, "an
/// audio-only file on SDI can repeat one virtual frame mid-Play at the half-frame edge").
final class VirtualTimelineTests: XCTestCase {
    let f = 1001.0 / 60000   // 59.94

    private struct Steps { var holds: [Int64] = []; var skips: [Int64] = []; var timedOffsets: [Double] = [] }

    /// Feed `pulls` to a timeline and classify each timed pull's step from the frame handed before it.
    private func replay(_ pulls: [(slot: Int64, host: Double, clock: Double)], band: Double,
                        target: ((Int, Double, Double) -> Double)? = nil) -> Steps {
        var t = VirtualTimeline(edgeBand: band)
        var s = Steps()
        for (k, p) in pulls.enumerated() {
            let before = t.handed
            let r = t.pull(index: p.slot, host: p.host, clock: p.clock, frame: f)
            guard r.timed, before.isFinite else { continue }
            let step = r.pts - before
            if abs(step) < 1e-9 { s.holds.append(p.slot) } else if step > 1.5 * f { s.skips.append(p.slot) }
            if let target { s.timedOffsets.append(r.pts - target(k, p.host, p.clock)) }
        }
        return s
    }

    /// The rc96-ao48-sdi-2 pulls as `noteDeckLinkVirtualPull` read them: `lag` seconds before the log line, on the host and on the
    /// clock while it runs (paused, the clock does not move, so the anchor is exact).
    private func rc96(lag: Double) -> [(slot: Int64, host: Double, clock: Double)] {
        var previous: Double?
        return RC96AO48SDI2.pulls.map { p in
            defer { previous = p.clock }
            let running = previous.map { p.clock - $0 > 1e-4 } ?? false
            return (p.slot, p.host - lag, running ? p.clock - lag : p.clock)
        }
    }

    // MARK: - The 0.9.6 soak's repeat, replayed

    /// Without the band the fixture reproduces the incident: one repeat, in that Play, within 10 slots of the slot that held. The logged
    /// margin there is 1.4–2.4 µs short of f/2, so it takes the log's read lag (any from 1.5 µs) to tip it; which slot tips first
    /// depends on that µs-level lag, so the slot is not pinned.
    func testReplayWithoutBandRepeatsAtTheEdge() {
        for lag in [2e-6, 3e-6] {
            let s = replay(rc96(lag: lag), band: 0)
            XCTAssertEqual(s.holds.count, 1, "lag \(lag)")
            XCTAssertTrue((RC96AO48SDI2.heldSlot - 10...RC96AO48SDI2.heldSlot).contains(s.holds.first ?? 0), "lag \(lag): \(s.holds)")
            XCTAssertEqual(s.skips, [])
        }
    }

    /// With the band the same pulls never repeat or skip mid-Play, for any read lag up to half a millisecond. (At 0.1 ms and more the
    /// Play's first timed pull starts past f/2 and re-grids there, on the plain rule; the band takes over from the next pull.)
    func testReplayWithBandNeverCrosses() {
        for lag in [0, 1e-6, 2e-6, 3e-6, 5e-6, 1e-5, 5e-5, 1e-4, 5e-4] {
            let s = replay(rc96(lag: lag), band: VirtualTimeline.edgeBand)
            XCTAssertEqual(s.holds.filter { $0 != RC96AO48SDI2.playFirstSlot }, [], "lag \(lag)")
            XCTAssertEqual(s.skips, [], "lag \(lag)")
            if lag <= 5e-5 { XCTAssertEqual(s.holds, [], "lag \(lag)") }
        }
    }

    // MARK: - A real drift is still corrected

    /// Card slots `ppm` fast (or slow) against a clock that runs with the host. Paused for 70 pulls, then playing.
    private func drift(ppm: Double, pulls n: Int) -> [(slot: Int64, host: Double, clock: Double)] {
        let period = f * (1 - ppm * 1e-6)
        let paused = 70, clockAtPause = 500.0
        return (0..<n).map { i in
            let host = 1000 + Double(i) * period
            let clock = i < paused ? clockAtPause : clockAtPause + (host - (1000 + Double(paused - 1) * period)) - f / 4
            return (Int64(10_000 + i), host, clock)
        }
    }

    /// A card 50 ppm fast hands content ahead of the clock: one repeat per frame of drift, as without the band; each when the frame
    /// would be more than f/2 + band ahead, never earlier; no skips; and the handed frame stays within f/2 + band of the clock.
    func testRealDriftStillRepeatsOncePerFrame() {
        let pulls = drift(ppm: 50, pulls: 200_000)   // 55.6 min: 0.167 s of drift, 10 frames
        let expected = Double(pulls.count) * f * 50e-6 / f
        let withBand = replay(pulls, band: VirtualTimeline.edgeBand, target: { _, _, clock in clock })
        let without = replay(pulls, band: 0)
        XCTAssertEqual(Double(withBand.holds.count), expected, accuracy: 1.0)
        XCTAssertEqual(Double(without.holds.count), expected, accuracy: 1.0)
        XCTAssertEqual(withBand.skips, [])
        XCTAssertTrue(zip(withBand.holds, without.holds).allSatisfy { $0 > $1 }, "each repeat comes later with the band")
        let offsets = withBand.timedOffsets
        XCTAssertLessThanOrEqual(offsets.max() ?? 0, f / 2 + VirtualTimeline.edgeBand + 1e-6)
        XCTAssertGreaterThanOrEqual(offsets.min() ?? 0, -f / 2 + VirtualTimeline.edgeBand - 1e-4)
    }

    /// A card 50 ppm slow: the skip side, which the band does not touch. The same frames with and without it.
    func testDriftTheOtherWayIsUnchanged() {
        let pulls = drift(ppm: -50, pulls: 120_000)
        var a = VirtualTimeline(edgeBand: VirtualTimeline.edgeBand), b = VirtualTimeline(edgeBand: 0)
        var skips = 0, previous = Double.nan
        for p in pulls {
            let x = a.pull(index: p.slot, host: p.host, clock: p.clock, frame: f)
            let y = b.pull(index: p.slot, host: p.host, clock: p.clock, frame: f)
            XCTAssertEqual(x, y)
            if x.timed, previous.isFinite, x.pts - previous > 1.5 * f { skips += 1 }
            previous = x.pts
        }
        XCTAssertGreaterThan(skips, 0, "the drift must reach the skip side for this to test anything")
    }

    // MARK: - A Play that starts on the edge

    /// Paused for 70 pulls, then a 25 s Play (the soak's), with the first timed pull's `next − target` at `eFirst`, the slot times
    /// jittering by up to 0.2 ms, and the card 25 ppm fast against the clock, as on the 0.9.6 night (so `next − target` climbs about
    /// 0.4 µs a slot). Returns the pulls and the first timed pull's slot.
    private func edgeStart(eFirst: Double) -> (pulls: [(slot: Int64, host: Double, clock: Double)], first: Int64) {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func jitter() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(UInt64(1) << 53) * 0.0002
        }
        let paused = 70, n = paused + 1500
        let period = f * (1 - 25e-6)
        let j = (0..<n).map { _ in jitter() }
        let hosts = (0..<n).map { i in 5 + Double(i) * period + j[i] }
        // With the clock running 1:1 with the host from the last paused pull, minus x, and o[i] = host[i] − i·f (the slot offsets):
        // e at the first timed pull is o[69] − min(o[7...70]) + x, and at a later pull o[69] − min(the last 64 o) + x.
        let o = hosts.indices.map { hosts[$0] - Double($0) * f }
        let x = eFirst - (o[paused - 1] - o[(paused - 63)...paused].min()!)
        let clockAtPause = 300.0
        let pulls: [(slot: Int64, host: Double, clock: Double)] = (0..<n).map { i in
            (Int64(i), hosts[i], i < paused ? clockAtPause : clockAtPause + hosts[i] - hosts[paused - 1] - x)
        }
        return (pulls, Int64(paused))
    }

    /// The first timed pull just under f/2 and the slot times jittering: without the band it repeats a few pulls in (the start flips
    /// of the 0.9.6 night, 0.06–0.09 s after a Play); with it, never.
    func testEdgeStartWithJitterNoLongerFlips() {
        let (pulls, _) = edgeStart(eFirst: f / 2 - 0.00005)
        XCTAssertGreaterThan(replay(pulls, band: 0).holds.count, 0)
        let s = replay(pulls, band: VirtualTimeline.edgeBand)
        XCTAssertEqual(s.holds, [])
        XCTAssertEqual(s.skips, [])
    }

    /// A run's first timed pull is decided at f/2, not f/2 + band: a Play that starts past the edge re-grids there, once (a step from
    /// an untimed pull, which the soak tools do not count), and then has the whole band as headroom. Banded from the first pull it
    /// would sit on the band's own edge instead (the 0.9.6 rewrite: a repeat 12 s into a Play).
    func testStartPastTheEdgeRegridsOnTheFirstPullOnly() {
        for eFirst in [f / 2 + 0.00005, f / 2 + 0.0009] {
            let (pulls, first) = edgeStart(eFirst: eFirst)
            let s = replay(pulls, band: VirtualTimeline.edgeBand)
            XCTAssertEqual(s.holds, [first], "e at the first pull \(eFirst)")
            XCTAssertEqual(s.skips, [])
        }
    }

    // MARK: - The decision and the untimed paths

    func testKeepsNextBoundaries() {
        let b = VirtualTimeline.edgeBand
        XCTAssertTrue(VirtualTimeline.keepsNext(f / 2, frame: f, band: 0))
        XCTAssertFalse(VirtualTimeline.keepsNext(f / 2 + 1e-6, frame: f, band: 0))
        XCTAssertTrue(VirtualTimeline.keepsNext(f / 2 + 1e-6, frame: f, band: b))
        XCTAssertTrue(VirtualTimeline.keepsNext(f / 2 + b, frame: f, band: b))
        XCTAssertFalse(VirtualTimeline.keepsNext(f / 2 + b + 1e-6, frame: f, band: b))
        // The other side is not banded.
        XCTAssertTrue(VirtualTimeline.keepsNext(-f / 2, frame: f, band: b))
        XCTAssertFalse(VirtualTimeline.keepsNext(-f / 2 - 1e-6, frame: f, band: b))
    }

    /// Paused (the clock still), the frame is the clock's own time, untimed, and the grid restarts there; after a reset the first pull
    /// is untimed too.
    func testUntimedPullsAnchorAtTheClock() {
        var t = VirtualTimeline()
        for i in 0..<5 {
            let r = t.pull(index: Int64(i), host: 10 + Double(i) * f, clock: 42.5, frame: f)
            XCTAssertEqual(r, .init(pts: 42.5, timed: false))
            XCTAssertEqual(t.anchor, 42.5)
        }
        let played = t.pull(index: 5, host: 10 + 5 * f, clock: 42.5 + f, frame: f)
        XCTAssertTrue(played.timed)
        XCTAssertEqual(played.pts, 42.5 + f, accuracy: 1e-9)
        XCTAssertEqual(t.timedRun, 1)
        t.reset()
        XCTAssertTrue(t.handed.isNaN)
        XCTAssertEqual(t.timedRun, 0)
        XCTAssertFalse(t.pull(index: 6, host: 10 + 6 * f, clock: 42.5 + 2 * f, frame: f).timed)
        t.invalidate()
        XCTAssertFalse(t.pull(index: 7, host: 10 + 7 * f, clock: 42.5 + 3 * f, frame: f).timed)
    }
}
