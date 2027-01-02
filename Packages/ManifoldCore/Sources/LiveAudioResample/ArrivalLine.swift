//
//  ArrivalLine.swift
//  LiveAudioResample
//
//  The WHEP audio↔video line measured from when the packets ARRIVE, for a session whose Sender Reports do not
//  describe its timestamps (docs/BUGS.md, "sound slides from the picture over WHEP when the reports miss the slope").
//
//  A Sender Report says which instant a timestamp belongs to. If a track's timestamps run slow or fast, correct reports
//  say so and `SenderReportLineFit` follows them. A server that writes its own reports can leave it out. The packets
//  cannot: a track stamped 111 ppm slow arrives 111 ppm "later and later" against its own timestamps.
//
//      per track, per block:  floor = min(arrival − timestamp)        the least-delayed packet; queueing only adds
//      A = floor_audio − floor_video      moves with the timestamps, as Δ does. Delay common to both tracks cancels.
//      E = A − Δ                          constant while the reports describe the timestamps
//
//  The reports decide, and this changes nothing at all, until E WALKS: a straight, sustained slope, far outside its own
//  noise. A rate error between two clocks walks. A change of delay (an encoder, a path, a stumble) steps, and is not read
//  as one: E is re-based on a step, and the walk has to show in every third of the window. Once it walks:
//
//      offset(x) = A's line at x + K,   K = −E at the start of the session
//
//  so the sound keeps the place the reports gave it at the start. A later step in A is followed only if the reports stepped
//  with it; a step in the reports alone is not followed, because they are already known not to describe this session.
//  The change-over and every later refinement is a slope of at most `catchUp`, never a jump.
//
//  WHAT IT CANNOT DO: a slide from before this session began is part of E at its start, and cannot be told from a sender
//  whose picture takes longer to encode than its sound. It is left as it is.
//

import Foundation

struct ArrivalLine {

    struct Parameters: Sendable {
        var block = 5.0                 // s. The floor of 5 s of packets repeats to 0.5 ms or better on a quiet path
        var spans = [9, 12, 18, 24, 36, 60, 120]   // blocks looked at for a walk: 45 s … 10 min
        var walk = 0.004                // s. Under this a walk is not worth acting on
        var sigmas = 6.0                // the slope against its own standard error
        var beyond = 3.5                // and the distance walked against how far the session has strayed before
        var third = 0.15                // each third of the span carries at least this share of the walk
        var stepBlocks = 3              // that many blocks together off the line, and agreeing, are a step
        var stepFloor = 0.005           // s, as `SenderReportLineFit.Parameters.rejectFloor`
        var lineBlocks = 60             // the line in use: the last 5 min
        var slopeLimit = 500e-6         // more is not a rate error this may correct
        var catchUp = 150e-6            // the change-over's extra rate: a quarter of a cent of pitch
        static let adopted = Parameters()
    }

    private struct Track { var last: UInt32?; var ticks: Int64 = 0; var floors: [Int: Double] = [:]; var newest = -1; var xs: [Int: Double] = [:] }
    private struct Block { var x: Double; var a: Double; var d: Double? }

    private let p: Parameters
    private var audio = Track(), video = Track()
    private var host0: Double?
    private var blocks: [Block] = []
    private var pairs: [(x: Double, d: Double)] = []
    private var closed = -1
    /// E at the session's start, steps taken out.
    private var base: Double?
    private var early: [Double] = []

    /// In use: A's line, K, and what is left of the change-over (`gap`, worked off at `catchUp`).
    private(set) var engaged = false
    private var level = 0.0, center = 0.0, slope = 0.0, k = 0.0
    private var gap = 0.0, lastX: Double?

    init(_ p: Parameters = .adopted) { self.p = p }

    // MARK: - Input

    /// The least-delayed packet of about a second: its timestamp, and when it came on any one steady clock.
    /// `origin` is the track's first timestamp, where video content time is zero. Returns what to log.
    mutating func noteArrival(audio isAudio: Bool, rtp: UInt32, origin: UInt32, clock: Double, host: Double) -> [String] {
        if host0 == nil { host0 = host }
        let key = Int(((host - host0!) / p.block).rounded(.down))
        if isAudio { Self.add(&audio, rtp, origin, clock, host - host0!, key) } else { Self.add(&video, rtp, origin, clock, host - host0!, key) }
        var out: [String] = []
        // A block is over once both tracks have moved past it; one track alone closes nothing.
        let done = min(audio.newest, video.newest) - 1
        guard done > closed else { return out }
        for key in Set(audio.floors.keys).intersection(video.floors.keys).filter({ $0 <= done }).sorted() {
            close(x: video.xs[key]!, a: audio.floors[key]! - video.floors[key]!, &out)
        }
        closed = done
        for key in audio.floors.keys where key <= done { audio.floors[key] = nil; audio.xs[key] = nil }
        for key in video.floors.keys where key <= done { video.floors[key] = nil; video.xs[key] = nil }
        return out
    }

    /// One Sender Report pair, as the fit reads it.
    mutating func notePair(x: Double, delta: Double) {
        pairs.append((x, delta))
        if pairs.count > 64 { pairs.removeFirst(pairs.count - 64) }
    }

    private static func add(_ t: inout Track, _ rtp: UInt32, _ origin: UInt32, _ clock: Double, _ host: Double, _ key: Int) {
        t.ticks += Int64(Int32(bitPattern: rtp &- (t.last ?? origin))); t.last = rtp
        let pts = Double(t.ticks) / clock, late = host - pts
        t.newest = max(t.newest, key)
        if t.floors[key].map({ late < $0 }) ?? true { t.floors[key] = late; t.xs[key] = pts }
    }

    // MARK: - A block

    private mutating func close(x: Double, a: Double, _ out: inout [String]) {
        // Each report counts in one block only, so that one block's noise says nothing about the next one's.
        let near = pairs.map(\.d)
        pairs.removeAll()
        blocks.append(Block(x: x, a: a, d: near.isEmpty ? nil : SenderReportLineFit.median(near)))
        if blocks.count > p.spans.last! { blocks.removeFirst(blocks.count - p.spans.last!) }
        rebaseOnStep(&out)
        if engaged { refine(at: x) } else { lookForWalk(&out) }
    }

    /// The last `stepBlocks` blocks sit together, off the line of those before them.
    private func step(_ v: [(x: Double, y: Double)]) -> Double {
        guard v.count >= p.stepBlocks + 4 else { return 0 }
        let tail = v.suffix(p.stepBlocks), past = Array(v.dropLast(p.stepBlocks).suffix(12)), l = Self.line(past)
        let off = tail.map { $0.y - l.at($0.x) }, m = SenderReportLineFit.median(off)
        let bound = max(p.stepFloor, 5 * max(l.sd, Self.noise(v)))
        return abs(m) > bound && off.allSatisfy { abs($0 - m) <= bound / 2 } ? m : 0
    }

    private mutating func rebaseOnStep(_ out: inout [String]) {
        let n = p.stepBlocks
        let sa = step(blocks.map { ($0.x, $0.a) }), sd = step(blocks.compactMap { b in b.d.map { (b.x, $0) } })
        guard sa != 0 || sd != 0 else { return }
        // History moves to the new level, so a step leaves the slopes as they were.
        for i in blocks.indices.dropLast(n) { blocks[i].a += sa; blocks[i].d = blocks[i].d.map { $0 + sd } }
        if base != nil { base! += sa - sd }
        early = early.map { $0 + sa - sd }
        guard engaged else { return }
        let together = sa != 0 && abs(sd - sa) <= abs(sa) / 2
        level += sa
        if !together { k -= sa }
        out.append(String(format: "STEP — arrival %+.1f ms, reports %+.1f ms: %@", sa * 1e3, sd * 1e3,
                          together ? "both moved, followed" : "not followed"))
    }

    private mutating func lookForWalk(_ out: inout [String]) {
        let e = blocks.compactMap { b in b.d.map { (x: b.x, y: b.a - $0) } }
        if early.count < 6, let last = e.last {
            early.append(last.y)
            if early.count >= 3 { base = SenderReportLineFit.median(early) }
        }
        guard base != nil else { return }
        // Nine noisy blocks can look quieter than they are, and there is a look every block for hours. So the noise is never
        // taken as less than the session's own, from block to block, which a walk or a step hardly touches.
        let usual = Self.noise(e)
        for n in p.spans where e.count >= n {
            let v = Array(e.suffix(n)), l = Self.line(v), span = v[n - 1].x - v[0].x, rise = l.slope * span
            let se = l.sd > 0 ? l.slopeSE * max(1, usual / l.sd) : usual > 0 ? .infinity : 0
            guard abs(rise) >= p.walk, abs(l.slope) <= p.slopeLimit, abs(l.slope) >= p.sigmas * se else { continue }
            let t = n / 3, m = [v[0..<t], v[t..<(n - t)], v[(n - t)...]].map { Self.line(Array($0)).slope * ($0.last!.x - $0.first!.x) / rise }
            guard m.allSatisfy({ $0 >= p.third }) else { continue }
            // It leads away from where the session started, and out of the range the session kept to before this window.
            let past = e.dropLast(n).map { $0.y - base! }, kept = past.count >= 12 ? (past.reduce(0) { $0 + $1 * $1 } / Double(past.count)).squareRoot() : 0
            let away = l.at(v[n - 1].x) - base!
            guard away * rise > 0, abs(away) >= max(p.walk, p.beyond * kept) else { continue }
            // The start of the walk, when this window holds the session's start; else the level the session had before it.
            let start = blocks.count == e.count && e.count == n && n <= 24 ? l.at(v[0].x) : base!
            engaged = true; k = -start; refine(at: v[n - 1].x)
            gap = .nan   // set at the next evaluation, where the two lines meet
            out.append(String(format: "ENGAGED at video t=%.0f s — the packets' own timing walks %+.1f ppm (SE %.1f) from the Sender Reports', "
                + "%+.1f ms so far over %.0f s: the reports do not describe this session. The sound now follows the packets (%+.1f ppm)",
                v[n - 1].x, l.slope * 1e6, se * 1e6, (l.at(v[n - 1].x) - start) * 1e3, span, slope * 1e6))
            return
        }
    }

    private mutating func refine(at x: Double) {
        let l = Self.line(blocks.suffix(p.lineBlocks).map { ($0.x, $0.a) })
        let was = level + slope * (x - center)
        level = l.level; center = l.center; slope = min(p.slopeLimit, max(-p.slopeLimit, l.slope))
        if !gap.isNaN { gap += was - (level + slope * (x - center)) }
    }

    // MARK: - Output

    /// The offset and slope to use at `x` in place of the reports' line, or nil while the reports decide.
    mutating func evaluate(atVideoTime x: Double, reports: SenderReportLineFit.Line) -> (offset: Double, slope: Double)? {
        guard engaged else { return nil }
        let line = level + slope * (x - center) + k
        if gap.isNaN { gap = reports.offset(at: x) - line; lastX = x }
        let room = p.catchUp * max(0, min(1, x - (lastX ?? x)))
        lastX = max(x, lastX ?? x)
        let move = min(room, abs(gap)) * (gap > 0 ? -1 : 1)
        gap += move
        return (line + gap, slope + (abs(gap) > 1e-5 ? (gap > 0 ? -p.catchUp : p.catchUp) : 0))
    }

    /// What one value differs from the next by, as a standard deviation of one value.
    private static func noise(_ v: [(x: Double, y: Double)]) -> Double {
        1.4826 * SenderReportLineFit.median(zip(v, v.dropFirst()).map { abs($1.y - $0.y) }) / 2.0.squareRoot()
    }

    // MARK: - Theil–Sen line

    struct Fit { var level, center, slope, sd, slopeSE: Double; func at(_ x: Double) -> Double { level + slope * (x - center) } }

    static func line(_ v: [(x: Double, y: Double)]) -> Fit {
        guard v.count > 1 else { return Fit(level: v.first?.y ?? 0, center: v.first?.x ?? 0, slope: 0, sd: 0, slopeSE: .infinity) }
        var s: [Double] = []; s.reserveCapacity(v.count * (v.count - 1) / 2)
        for i in v.indices { for j in v.indices where j > i && v[j].x > v[i].x { s.append((v[j].y - v[i].y) / (v[j].x - v[i].x)) } }
        let b = SenderReportLineFit.median(s), c = v.map(\.x).reduce(0, +) / Double(v.count)
        let level = SenderReportLineFit.median(v.map { $0.y - b * ($0.x - c) })
        let r = v.map { $0.y - level - b * ($0.x - c) }
        // Neighbors that share their error (a slow wander) count for less than their number: lag-1 correlation.
        let ss = r.reduce(0) { $0 + $1 * $1 }, n = Double(v.count), sd = (ss / max(1, n - 2)).squareRoot()
        let rho = ss > 0 ? max(0, min(0.9, zip(r, r.dropFirst()).reduce(0) { $0 + $1.0 * $1.1 } / ss)) : 0
        let sxx = v.reduce(0) { $0 + ($1.x - c) * ($1.x - c) }
        return Fit(level: level, center: c, slope: b, sd: sd, slopeSE: sxx > 0 ? sd / sxx.squareRoot() * ((1 + rho) / (1 - rho)).squareRoot() : .infinity)
    }
}
