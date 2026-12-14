//
//  VirtualTimeline.swift
//  OutputPacing
//
//  B5 (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §5.3, 0.9.3): an audio-only file on the DeckLink output has no video pts. Each card slot is
//  handed a pts on a virtual frame timeline: the frame a matched-rate file would show there. `MetalVideoRenderer.noteDeckLinkVirtualPull`
//  feeds this one pull at a time, under its lock, and hands the card what it answers.
//
//  While the clock runs at 1×, each slot gets the frame after the last one handed (`next`), unless the slot's target time has moved
//  too far from it: then the grid frame at the target. Paused, a seek, a shuttle or the first pull of a Play: the clock's own time,
//  untimed, and the grid restarts there.
//
//  ⚠️ THE HALF-FRAME EDGE HAS A HYSTERESIS BAND (0.9.7; docs/BUGS.md, "an audio-only file on SDI can repeat one virtual frame
//  mid-Play at the half-frame edge"). The grid rounds down, so the only flip is on one side: `next − target > f/2` re-grids to the
//  frame already handed, a repeat. A Play that settled near +f/2 could tip over on a 0.01 ms move of the slot-time estimate (the
//  0.9.6 soak, rc96-ao48-sdi-2, 7.683 s into a Play). `next` is now kept until `next − target > f/2 + edgeBand`:
//    • NOT ON A RUN'S FIRST TIMED PULL. That one is decided at f/2, as before, so every run starts within half a frame and has the
//      whole band as headroom. Banded from the first pull, a Play that started inside (f/2, f/2 + band] sat on the new edge instead
//      and tipped there 12 s in (the offline rewrite of the 0.9.6 logs, 2026-12-05). A re-grid on the first pull follows an untimed
//      pull, which neither `ao48flip.py` nor `rc-soak-report.py` counts.
//    • Within a continuous run, `next − target` moved at most 0.27 ms (169 runs over 5 s, the 0.9.6 ao48 blocks), so 1 ms holds.
//    • It changes one region only, f/2 < e ≤ f/2 + band after a run's first pull, from a repeat to the next frame. It never turns a
//      one-frame step into a repeat or a skip; the skip side (e ≤ −f) and every untimed path are as before.
//    • A real drift is still corrected, one repeat per frame of drift, each `edgeBand` later. After it, e is about −(f/2 − band),
//      and moving back would take a skip at −f, so it cannot oscillate.
//
//  ⚠️ A RUN NEVER STARTS BEFORE ITS ANCHOR (1.0; docs/BUGS.md, "an audio-only file on SDI can start a Play one virtual frame behind").
//  The slot of a run's first timed pull can come a little before the clock left the anchor (45 of 1,890 run starts in the 18 ao48
//  logs since 2026-11-14, most within 1.4 ms). The grid rounded that down to anchor − f: the Play stepped back one frame and sat at
//  e ≈ −f, the skip edge, where the slot-time estimate's drift could take it into a two-frame step (rc100-ao48-sdi-1, Play 41). Now
//  such a pull hands the anchor, the paused frame, and is not the run's first: the run, and its band, start at the first slot whose
//  target reaches the anchor. A clamp on the first pull alone is not enough: after a 60 ms stall, three callbacks for slots 40, 24 and
//  7 ms before the anchor (one Play on 2026-11-14) stepped back two frames on the second and ran the whole Play at e ≈ −9.5 ms, off
//  the keep path. Rounding to the nearest frame would have handed anchor − 2f there. A target at or after the anchor is as before.
//

import Foundation

public struct VirtualTimeline: Sendable {
    /// The hysteresis past f/2 before a timed pull re-grids (seconds). Approved by Robbie, 2026-12-05.
    public static let edgeBand = 0.001
    /// The slot-time estimate's history: the minimum of the last this many paced pulls' offsets.
    public static let offsetHistory = 64

    public struct Pull: Sendable, Equatable {
        /// The frame handed for this slot.
        public var pts: Double
        /// True when the clock was running at 1× and the frame was chosen on the timeline.
        public var timed: Bool

        public init(pts: Double, timed: Bool) {
            self.pts = pts
            self.timed = timed
        }
    }

    public let edgeBand: Double
    /// The content time the frames are counted from: the clock wherever the timeline last restarted (a park, a seek, a step, a wrap).
    public private(set) var anchor: Double = 0
    public private(set) var handed: Double = .nan
    private var slotOffsets: [Double] = []
    private var lastPull: (host: Double, clock: Double)?
    /// Timed pulls since the last untimed one, not counting those held at the anchor: the band applies from the second.
    public private(set) var timedRun = 0

    public init(edgeBand: Double = VirtualTimeline.edgeBand) {
        self.edgeBand = edgeBand
    }

    /// Nothing handed, no pull history (output start, a mode change). The next pull is untimed and anchors the grid.
    public mutating func reset() {
        slotOffsets.removeAll(keepingCapacity: true)
        lastPull = nil
        handed = .nan
        timedRun = 0
    }

    /// A pull with no usable clock or frame duration: nothing is handed, and the next pull starts the history again.
    public mutating func invalidate() {
        handed = .nan
        lastPull = nil
        timedRun = 0
    }

    /// The frame for card slot `index`, its pull taken at `host` with the content clock at `clock`; `f` is the card's frame duration.
    /// The slot's time is the slot grid (`index × f`) plus the smallest offset of the recent paced pulls, as the video pull does.
    public mutating func pull(index: Int64, host: Double, clock: Double, frame f: Double) -> Pull {
        let anchor = self.anchor
        func grid(_ t: Double) -> Double { anchor + ((t - anchor) / f + 1e-6).rounded(.down) * f }
        let slotBase = Double(index) * f
        let paced = lastPull.map { host - $0.host > f / 2 } ?? false
        if paced {
            slotOffsets.append(host - slotBase)
            if slotOffsets.count > Self.offsetHistory { slotOffsets.removeFirst() }
        }
        let slotHost = slotBase + (slotOffsets.min() ?? (host - slotBase))
        let last = lastPull
        lastPull = (host, clock)
        var pts = clock   // not timed: the frame IS the clock's time, and the grid restarts there
        var timed = false
        var heldAtAnchor = false
        if let last {
            let dc = clock - last.clock, dh = host - last.host
            if dc > 1e-4, dc <= dh + 0.002 {   // the clock runs, no faster than real time: Play
                let target = clock - (host - slotHost)
                let next = handed.isFinite ? anchor + ((handed + f - anchor) / f).rounded() * f : .nan
                let band = timedRun > 0 ? edgeBand : 0
                pts = next.isFinite && Self.keepsNext(next - target, frame: f, band: band) ? next : grid(target)
                if timedRun == 0, pts < anchor {   // the slot is before the run's start: the paused frame, never one before it
                    pts = anchor
                    heldAtAnchor = true
                }
                timed = true
            }
        }
        if timed { if !heldAtAnchor { timedRun += 1 } } else { self.anchor = pts; timedRun = 0 }
        handed = pts
        return Pull(pts: pts, timed: timed)
    }

    /// Whether a timed pull keeps the frame after the last one handed, given `e = next − target`. Within half a frame either way, as
    /// before; and on the repeat side (e > f/2) until the band is passed. (On the other side, e < −f/2, the grid at the target is
    /// still `next` until e ≤ −f, which is a skip.)
    public static func keepsNext(_ e: Double, frame f: Double, band: Double) -> Bool {
        e >= -f / 2 && e <= f / 2 + band
    }
}
