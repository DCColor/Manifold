import XCTest
import ScopeCompute

/// The value scopes' row building (`ScopeTrace.rowWindow`, `ScopeTrace.displayRows`), docs/BUGS.md "scope combing"
/// (2026-12-11). Presentation only: the histogram a kernel produced goes in unchanged.
///
/// The case it exists for: the kernels bin the range-expanded picture on 1024 bins, so a 10-bit video-range source's 877
/// codes land 1.168 bins apart and 147 bins (148 measured, see below) can never be hit. Summed in pairs to 512 rows, each pair holding one of those
/// read as a dark line every 3–4 rows. Every display row must now be as bright as its neighbors at ANY plot height, while
/// an 8-bit source's real gaps (220 codes, 4.67 bins apart) stay visible.
final class ScopeTraceRowTests: XCTestCase {

    private let bins = 1024
    /// Plot heights in device pixels: the 1:1 control (512), the tray heights measured on the LG (561, 358, 258, 162),
    /// the bins themselves, and a tall plot on a 2× display.
    private let heights = [512, 561, 358, 258, 162, 1024, 1200, 2048]

    /// A one-column histogram with `count` in the bin each code of `codes` lands in, the way the kernel bins it: the
    /// renderer's normalized value (code − black) / span, times 1023, rounded. Row 0 is the top bin.
    private func histogram(codes: ClosedRange<Int>, black: Int, span: Int, count: UInt32) -> [UInt32] {
        var h = [UInt32](repeating: 0, count: bins)
        for c in codes {
            let bin = Int(Double(c - black) / Double(span) * 1023 + 0.5)
            h[bins - 1 - bin] &+= count
        }
        return h
    }

    // MARK: Windows

    func testWindowsAreAtLeastTwoBinsInsideTheHistogramAndCoverEveryBin() {
        for rows in heights + [1, 2, 3, 341, 513, 1023, 4096] {
            var covered = [Bool](repeating: false, count: bins)
            for d in 0..<rows {
                let w = ScopeTrace.rowWindow(d, displayRows: rows, bins: bins)
                XCTAssertGreaterThanOrEqual(w.count, ScopeTrace.minimumRowWindow, "rows \(rows) row \(d)")
                XCTAssertGreaterThanOrEqual(w.lowerBound, 0)
                XCTAssertLessThanOrEqual(w.upperBound, bins)
                for b in w { covered[b] = true }
            }
            XCTAssertTrue(covered.allSatisfy { $0 }, "every bin reaches some row at \(rows) rows")
        }
    }

    func testWindowsPartitionWhenRowsAreAtMostHalfTheBins() {
        // 512 rows of 1024 bins: exactly the old pairs, so a row moves no bin up or down.
        for d in 0..<512 { XCTAssertEqual(ScopeTrace.rowWindow(d, displayRows: 512, bins: bins), (2 * d)..<(2 * d + 2)) }
    }

    func testWindowsMoveDownTheHistogramInOrder() {
        for rows in heights {
            var last = -1
            for d in 0..<rows {
                let lo = ScopeTrace.rowWindow(d, displayRows: rows, bins: bins).lowerBound
                XCTAssertGreaterThanOrEqual(lo, last, "rows \(rows) row \(d)")
                last = lo
            }
        }
    }

    // MARK: The mean of the non-empty bins

    func testARowIsTheMeanOfItsNonEmptyBins() {
        // Two rows of two bins, three columns: [10, 0] → 10, [10, 20] → 15, [0, 0] → 0, [7, 8] → 8 (7.5 rounds up).
        let acc: [UInt32] = [10, 10, 0,
                             0, 20, 0,
                             7, 1, 0,
                             8, 2, 0]
        XCTAssertEqual(ScopeTrace.displayRows(acc, width: 3, bins: 4, displayRows: 2), [10, 15, 0, 8, 2, 0])
    }

    func testANonEmptyWindowNeverRoundsToZero() {
        let acc: [UInt32] = [1, 0, 0, 0]
        XCTAssertEqual(ScopeTrace.displayRows(acc, width: 1, bins: 4, displayRows: 2), [1, 0])
    }

    // MARK: The combing case

    /// 10-bit video range (64–940), the same count per code: every row in the populated band has the same value at every
    /// plot height — no dark rows. Under the old pair sum 148 of 512 rows held half the count.
    func testTenBitVideoRangeHasNoDarkRowsAtAnyHeight() {
        let h = histogram(codes: 64...940, black: 64, span: 876, count: 100)
        // 147 in exact arithmetic. The app measured 148 on a real 10-bit ramp: the rgba16Float offscreen also merges codes
        // 502 and 503 into bin 512 (docs/BUGS.md, "rgba16Float ±0.25 bin"), which empties one more bin.
        XCTAssertEqual(h.filter { $0 == 0 }.count, 147, "the fixture reproduces the unreachable bins")
        for rows in heights {
            let d = ScopeTrace.displayRows(h, width: 1, bins: bins, displayRows: rows)
            XCTAssertEqual(Set(d), [100], "rows \(rows): every row is one code's count")
        }
    }

    /// The same source summed the old way, for the record: half the count on every row holding an unreachable bin.
    func testTheOldPairSumHadDarkRows() {
        let h = histogram(codes: 64...940, black: 64, span: 876, count: 100)
        let pairs = (0..<512).map { h[2 * $0] + h[2 * $0 + 1] }
        XCTAssertEqual(pairs.filter { $0 == 100 }.count, 147)   // one code in the pair, next to an unreachable bin
    }

    /// 8-bit video range (16–235): 220 codes, 4.67 bins apart. Real gaps: at 512 rows most rows stay empty, as before.
    func testEightBitGapsStay() {
        let h = histogram(codes: 16...235, black: 16, span: 219, count: 100)
        let d = ScopeTrace.displayRows(h, width: 1, bins: bins, displayRows: 512)
        let old = (0..<512).map { h[2 * $0] + h[2 * $0 + 1] }
        XCTAssertEqual(d.map { $0 == 0 }, old.map { $0 == 0 }, "the same rows are empty as under the pair sum")
        XCTAssertEqual(d.filter { $0 == 0 }.count, 292)
    }

    /// Every code present (a full-range 10-bit source): every row has the same value at every height.
    func testFullRangeTenBitIsUniform() {
        let h = histogram(codes: 0...1023, black: 0, span: 1023, count: 100)
        for rows in heights {
            XCTAssertEqual(Set(ScopeTrace.displayRows(h, width: 1, bins: bins, displayRows: rows)), [100], "rows \(rows)")
        }
    }
}
