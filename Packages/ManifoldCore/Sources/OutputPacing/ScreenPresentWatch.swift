import Foundation

/// Counts the pictures that REACH THE SCREEN, beside the ones handed to Core Animation, and says when they stop (docs/BUGS.md, *Stopping
/// DeckLink output during a live stream freezes the window's picture*, 2026-12-24). A present the app made is not a picture shown: in that
/// bug every present succeeded, `nextDrawable()` never blocked, and nothing reached the window for minutes while the log read 24 fps.
///
/// Pure: times in, a verdict out. The renderer owns one under a lock; `shown` is a drawable's presented handler with a non-zero
/// `presentedTime` (zero means Core Animation dropped the picture, or did not show it).
public struct ScreenPresentWatch: Sendable {
    /// Presents have been made for this long with none shown: stopped.
    public static let stoppedAfter = 2.0
    /// And at least this many of them, so a slow source or a few repaints of a paused picture never read as a stop.
    public static let minimumPresents = 10

    public enum Event: Equatable, Sendable {
        /// `presents` were made over `seconds` and none reached the screen.
        case stopped(presents: Int, seconds: Double)
        /// Pictures reach the screen again, `seconds` after the last one that did.
        case resumed(seconds: Double)
    }

    public private(set) var presented = 0
    public private(set) var shown = 0
    /// Presents since the last one shown, and when the first of them was made.
    private var unshown = 0
    private var unshownSince: Double?
    private var lastPresentAt: Double?
    private var lastShownAt: Double?
    private var isStopped = false
    private var visible = true

    public init() {}

    /// A present was handed to Core Animation. A pause between presents longer than `stoppedAfter` starts the count again: the time a
    /// paused window spent presenting nothing is not time spent failing to show.
    public mutating func notePresent(at t: Double) -> Event? {
        presented += 1
        guard visible else { return nil }
        if let last = lastPresentAt, t - last > Self.stoppedAfter { unshown = 0; unshownSince = nil }
        lastPresentAt = t
        unshown += 1
        let since = unshownSince ?? t
        unshownSince = since
        guard !isStopped, unshown >= Self.minimumPresents, t - since >= Self.stoppedAfter else { return nil }
        isStopped = true
        return .stopped(presents: unshown, seconds: t - since)
    }

    /// A present reached the screen.
    public mutating func noteShown(at t: Double) -> Event? {
        shown += 1
        defer { unshown = 0; unshownSince = nil; lastShownAt = t; isStopped = false }
        guard isStopped else { return nil }
        return .resumed(seconds: t - (lastShownAt ?? unshownSince ?? t))
    }

    /// The window can be seen, or it cannot (covered, minimized, on another Space). Core Animation need not show a hidden window's
    /// pictures, so nothing is judged while hidden, and becoming visible starts the count again.
    public mutating func setVisible(_ v: Bool) {
        guard v != visible else { return }
        visible = v
        unshown = 0; unshownSince = nil; lastPresentAt = nil
        isStopped = false
    }
}
