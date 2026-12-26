/// Keeps a stream's color change with the frame it belongs to (docs/BUGS.md, "WHEP and HLS draw their first frames before…").
///
/// Each stream frame carries the number of the color change it was decoded under; 0 is a frame that carries none (every file, and
/// a stream frame drawn under the color its route was activated with). A numbered frame may be drawn only once the main thread has
/// prepared that change, and the renderer installs the prepared color in the same tick that draws the frame. Nothing here is a time,
/// so a clock that moves (a start-up realign, a snap) cannot separate the two. Until 2026-12-26 the change was scheduled for when its
/// frame was due, and a realign then drew up to three frames under the previous color.
///
/// Numbers only grow, across every stream a renderer shows. The caller guards this value with its frame-queue lock.
public struct FrameColorGate: Equatable, Sendable {
    /// The newest change asked for, prepared, and drawn.
    public private(set) var requested: UInt64 = 0
    public private(set) var ready: UInt64 = 0
    public private(set) var drawn: UInt64 = 0

    public init() {}

    /// `edge` is at the head of the queue: true, once, if the main thread should prepare it now. The head's change is asked for as
    /// soon as the last frame before it leaves the queue, never earlier: only one change is prepared at a time.
    public mutating func request(_ edge: UInt64) -> Bool {
        guard edge > requested else { return false }
        requested = edge
        return true
    }

    /// The main thread has prepared `edge`.
    public mutating func markReady(_ edge: UInt64) { ready = max(ready, edge) }

    /// A frame of `edge` is about to be drawn.
    public mutating func markDrawn(_ edge: UInt64) { drawn = max(drawn, edge) }

    public func admits(_ edge: UInt64) -> Bool { edge <= ready }

    /// A frame of a change that has already been replaced on screen. It could only be drawn under the wrong color, so it is not queued.
    public func isStale(_ edge: UInt64) -> Bool { edge != 0 && edge < drawn }

    /// The newest due frame that may be drawn, in a queue ordered by time; nil when none may. A due frame whose color is not ready
    /// stops the search: the picture before it stays up, and nothing later is drawn ahead of it.
    public func selection(count: Int, limit: Double, pts: (Int) -> Double, edge: (Int) -> UInt64) -> Int? {
        var chosen: Int?
        for i in 0..<count {
            guard pts(i) <= limit, admits(edge(i)) else { break }
            chosen = i
        }
        return chosen
    }
}
