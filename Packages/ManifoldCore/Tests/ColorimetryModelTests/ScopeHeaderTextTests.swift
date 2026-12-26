import XCTest
@testable import ColorimetryModel

final class ScopeHeaderTextTests: XCTestCase {
    /// Nothing connected or open: "no source", and no matrix, ruler or graticule named.
    func testNoSourceReplacesTheWholeDescription() {
        XCTAssertEqual(ScopeHeaderText.suffix(sourcePresent: false, described: " · luma Rec. 709 (10-bit)"), " · no source")
    }

    func testASourceKeepsItsDescription() {
        XCTAssertEqual(ScopeHeaderText.suffix(sourcePresent: true, described: " · RGB · PQ (nits)"), " · RGB · PQ (nits)")
    }
}
