//
//  HeadroomReadout.swift
//  ColorimetryModel
//
//  Colour S4 (COLOR_MANAGEMENT_FINDINGS.md §6.11, Phase 5): the chain readout's Headroom line and the
//  `[EDR] headroom` log's change test. A readout only — no headroom cap (decision 8); the 2026-08-28
//  no-tone-map decision stands.
//

/// One reading of a screen's EDR values, as `NSScreen` reports them. A plain value so the wording and the
/// change test can be unit-tested without a display.
public struct EDRHeadroom: Equatable, Sendable {
    /// `maximumExtendedDynamicRangeColorComponentValue` — what has been GRANTED on that screen right now.
    public var current: Double
    /// `maximumPotentialExtendedDynamicRangeColorComponentValue` — what the display could offer. 1.0 is
    /// the macOS HDR switch off for that display.
    public var potential: Double
    /// `maximumReferenceExtendedDynamicRangeColorComponentValue` — logged, not shown.
    public var reference: Double

    public init(current: Double, potential: Double, reference: Double = 0) {
        self.current = current
        self.potential = potential
        self.reference = reference
    }

    /// `potential` at or below this is a display in SDR mode. The same tolerance the `[EDR]` log uses.
    public static let sdrThreshold = 1.0001

    public var isSDRMode: Bool { potential <= Self.sdrThreshold }
    public var isGranted: Bool { current > Self.sdrThreshold }

    /// True when the two readings would SHOW differently (one decimal place, the readout's precision; `reference` too,
    /// since 0.9.6 shows it as a peak). The log and the readout move together on this test, so a log line always means
    /// the line moved.
    public func differsVisibly(from other: EDRHeadroom) -> Bool {
        Self.tenths(current) != Self.tenths(other.current)
            || Self.tenths(potential) != Self.tenths(other.potential)
            || Self.tenths(reference) != Self.tenths(other.reference)
    }

    private static func tenths(_ v: Double) -> Int { Int((v * 10).rounded()) }
}

/// The chain readout's Headroom line.
///
/// ⚠️ **`potential` IS READ FIRST, AND THE TWO ARE NEVER COLLAPSED.** The `[EDR]` log once called a
/// display "inert" from `current` alone while `potential` read 8.97 (§6.7). So the SDR-mode wording keys
/// on `potential` only, and a display offering headroom that nothing has been granted says exactly that
/// rather than reading as an SDR display.
public enum HeadroomReadout {

    public static let sdrModeText = "Display is in SDR mode"

    /// SDR white's luminance assumed for a reference mode's peak in nits: the reference-preset convention. macOS states
    /// no luminance for any display (batch 5 probe, docs/BUGS.md item 19), so a nits figure is always this assumption.
    public static let assumedSDRWhiteNits = 100.0

    /// The Headroom line, in a user's words (Robbie, 2026-11-28; docs/BUGS.md, 0.9.6 UI polish item 19):
    ///
    ///   • a reference mode (`reference` > 1): "HDR peak about 1000 nits (10.0× SDR white)", nits = reference × 100,
    ///     rounded to the nearest 10 (`assumedSDRWhiteNits`)
    ///   • otherwise: "Highlights up to 4.5× SDR white" from `current`, what is in use now, plus " (9.0× available)"
    ///     when the display offers more than is in use
    ///   • HDR off for the display (`potential` 1.0): "Display is in SDR mode" (capitalized 2026-11-28, Robbie)
    ///
    /// One decimal throughout. Replaces 0.9.6 batch 4's "HDR headroom 8.97× (all of it)" / "… of …" wording.
    public static func text(_ h: EDRHeadroom?) -> String {
        guard let h else { return "no screen" }
        if h.isSDRMode { return sdrModeText }
        if h.reference > EDRHeadroom.sdrThreshold {
            let nits = Int((h.reference * assumedSDRWhiteNits / 10).rounded()) * 10
            return "HDR peak about \(nits) nits (\(format(h.reference))× SDR white)"
        }
        let inUse = format(h.current)
        let available = format(h.potential)
        let base = "Highlights up to \(inUse)× SDR white"
        return inUse == available || h.current > h.potential ? base : base + " (\(available)× available)"
    }

    /// One decimal place, without Foundation (this target has no Foundation dependency in its API).
    static func format(_ v: Double) -> String {
        let n = Int((v * 10).rounded())
        return "\(n / 10).\(n % 10)"
    }
}
