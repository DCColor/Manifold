import Foundation

/// Keeps a live source's pictures off the edge of a display tick while SDI is on.
///
/// A picture is drawn on the first tick at or after it is due. NDI stamps its pictures on the tick itself, so when its hold comes to a
/// whole number of ticks every picture is due within microseconds of one: some are drawn on it and some on the next, two come due
/// together, and the newer replaces the other. That lasts as long as the hold does (59.94: 231 pictures lost in 5 minutes).
///
/// So when pictures are seen due that close to a tick, the selection's clock runs `step` ahead, or back at zero if it already was.
/// It never runs behind, so no picture is ever later for it. Tick thread only. Pure arithmetic.
public struct TickEdgeNudge {
    public static let step = 0.0025          // seconds: past `near` on both sides, and the ~0.7 ms NDI's stamps spread over (the conversion's time)
    static let near = 0.0008          // this close to a tick is on its edge
    static let look = 16, enough = 4  // pictures looked at, and how many of them on the edge make it move

    public private(set) var ahead = 0.0
    public init() {}
    private var previous = Double.nan, seen = 0, onEdge = 0

    /// One tick's selection time → the time to select by.
    public func limit(_ now: Double) -> Double { now + ahead }

    /// After the selection: the tick's own selection time and the picture it drew, if any.
    public mutating func note(now: Double, drew pts: Double?) {
        defer { previous = now }
        let tick = now - previous
        guard let pts, tick > 0.002, tick < 0.1 else { return }
        let past = (pts - ahead - previous).remainder(dividingBy: tick)   // how far after (+) or before (−) a tick it came due
        seen += 1
        if abs(past) < Self.near { onEdge += 1 }
        if onEdge >= Self.enough { ahead = ahead > 0 ? 0 : Self.step; seen = 0; onEdge = 0 } else if seen >= Self.look { seen = 0; onEdge = 0 }
    }

    public mutating func reset() { self = TickEdgeNudge() }
}
