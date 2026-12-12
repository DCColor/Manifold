import XCTest
import ScopeCompute

/// The value scopes' brightness reference (docs/BUGS.md, "scope flicker", 2026-12-11). Each bin is taken against its
/// column's fair share (the column's sample count over the bin count), never against the frame's densest bin, so a
/// pixel depends on its own bin and nothing else. Until then a flat area's count moving with grain rescaled the whole
/// trace: measured in the app, rows whose data never changed swung 2.53× when only a 200-row strip changed.
final class ScopeTraceNormalizationTests: XCTestCase {

    private let bins = 1024, w = 16, rows = 512, gain: Float = 0.14

    /// Every column: a spread over all bins, plus `strip` samples somewhere, split between bins 500 and 502 by `split`
    /// (0 = all in 500). The column total is the same whatever `split` is: moving counts between bins is what grain does.
    private func histogram(strip: UInt32, split: UInt32) -> [UInt32] {
        var h = [UInt32](repeating: 0, count: bins * w)
        for row in 0..<bins { for x in 0..<w { h[row * w + x] = UInt32(10 + (row * 7 + x * 13) % 9) } }
        for x in 0..<w { h[500 * w + x] += strip - split; h[502 * w + x] += split }
        return h
    }

    private func wf(_ h: [UInt32]) -> [UInt8] {
        ScopeTrace.waveformPixels(histogram: h, scopeW: w, bins: bins, displayRows: rows, gain: gain,
                                  colorR: 1, colorG: 1, colorB: 1)
    }

    /// The alternating-strip fixture in miniature: only rows 250 and 251 (bins 500–503) may change.
    func testOtherRowsDoNotChangeWhenOneBinsCountMoves() {
        let a = wf(histogram(strip: 2000, split: 0)), b = wf(histogram(strip: 2000, split: 1000))
        for row in 0..<rows where row != 250 && row != 251 {
            let o = row * w * 4
            XCTAssertEqual(Array(a[o..<(o + w * 4)]), Array(b[o..<(o + w * 4)]), "row \(row)")
        }
        XCTAssertNotEqual(a, b, "the strip's own rows do change")
    }

    func testParadeOtherRowsDoNotChange() {
        let a = histogram(strip: 2000, split: 0), b = histogram(strip: 2000, split: 1000)
        let pa = ScopeTrace.paradePixels(r: a, g: a, b: a, colW: w, bins: bins, displayRows: rows, gain: gain,
                                         mono: false, monoR: 1, monoG: 1, monoB: 1)
        let pb = ScopeTrace.paradePixels(r: b, g: a, b: a, colW: w, bins: bins, displayRows: rows, gain: gain,
                                         mono: false, monoR: 1, monoG: 1, monoB: 1)
        let rowBytes = 3 * w * 4
        for row in 0..<rows where row != 250 && row != 251 {
            XCTAssertEqual(Array(pa[(row * rowBytes)..<((row + 1) * rowBytes)]),
                           Array(pb[(row * rowBytes)..<((row + 1) * rowBytes)]), "row \(row)")
        }
        // G and B were not touched: their columns are identical in every row, the strip's included.
        for row in 0..<rows {
            let o = (row * 3 * w + w) * 4
            XCTAssertEqual(Array(pa[o..<(o + 2 * w * 4)]), Array(pb[o..<(o + 2 * w * 4)]), "G/B row \(row)")
        }
    }

    /// The same picture at another resolution (every bin ×4, as from a source with four times the rows) draws the same,
    /// to within one level: a display row is its window's mean ROUNDED to a whole count (`displayRows`), so 10.5 → 11
    /// at one density and 42 at four times it, which lands one curve step apart. Within one frame the rounding is the
    /// same every time, so it cannot flicker.
    func testDensityNotCountSetsBrightness() {
        let h = histogram(strip: 2000, split: 700)
        let a = wf(h), b = wf(h.map { $0 * 4 })
        let worst = zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(worst, 1)
    }

    /// A flat field (a whole column in one bin) is full white at the value scopes' gain; a perfectly even column sits at
    /// the curve's value for 1 × gain.
    func testFlatFieldIsWhiteAndAnEvenColumnIsTheCurveAtGain() {
        var flat = [UInt32](repeating: 0, count: bins * w)
        for x in 0..<w { flat[300 * w + x] = 8100 }
        let px = wf(flat)
        XCTAssertEqual(px[(150 * w) * 4 + 3], 255)
        let even = [UInt32](repeating: 40, count: bins * w)
        let pe = wf(even)
        XCTAssertEqual(pe[3], ScopeTrace.brightness(relative: 1, gain: gain))
        XCTAssertTrue(stride(from: 3, to: pe.count, by: 4).allSatisfy { pe[$0] == pe[3] })
    }

    /// `brightness(relative:gain:)` and the builds' `curveByte` agree to within one level (they differ only in the order
    /// of a float product).
    func testCurveByteMatchesTheCurve() {
        let totals = ScopeTrace.columnTotals([UInt32](repeating: 7, count: bins * 3), width: 3, bins: bins)
        let f = ScopeTrace.curveFactors(totals: totals, bins: bins, gain: gain)
        for c: UInt32 in [1, 2, 3, 7, 20, 50, 100, 400] {
            let rel = Float(c) * Float(bins) / Float(totals[0])
            XCTAssertLessThanOrEqual(abs(Int(ScopeTrace.curveByte(c, f[0])) - Int(ScopeTrace.brightness(relative: rel, gain: gain))), 1)
        }
        XCTAssertEqual(ScopeTrace.curveByte(0, f[0]), 0)
        XCTAssertEqual(ScopeTrace.curveByte(5, 0), 0, "a column with no samples draws nothing")
    }
}
