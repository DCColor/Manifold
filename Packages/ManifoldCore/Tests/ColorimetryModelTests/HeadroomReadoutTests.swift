//
//  HeadroomReadoutTests.swift
//  ColorimetryModelTests
//
//  Colour S4 (COLOR_MANAGEMENT_FINDINGS.md §6.11): the Headroom line's wording and the change test the
//  `[EDR] headroom` log and the readout share.
//

import XCTest
@testable import ColorimetryModel

final class HeadroomReadoutTests: XCTestCase {

    /// HDR off: potential 1.0, whatever current says. The S0 / S3 runs read exactly this on both displays.
    func testPotentialOneIsSDRMode() {
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 1.0, potential: 1.0)), "Display is in SDR mode")
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 1.0, potential: 1.00005)), "Display is in SDR mode")
    }

    /// HDR on, all of it in use: one figure, from `current` (Robbie, 2026-11-28).
    func testInUseReadsHighlightsUpTo() {
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 8.965394, potential: 8.965394)),
                       "Highlights up to 9.0× SDR white")
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 4.48, potential: 4.52)),
                       "Highlights up to 4.5× SDR white")
    }

    /// Less in use than the display offers: the offer follows in brackets. The §6.7 "nothing granted" state reads 1.0 in
    /// use, never as an SDR display.
    func testLessInUseNamesWhatIsAvailable() {
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 4.4827, potential: 8.9654)),
                       "Highlights up to 4.5× SDR white (9.0× available)")
        let none = HeadroomReadout.text(EDRHeadroom(current: 1.0, potential: 8.965394))
        XCTAssertEqual(none, "Highlights up to 1.0× SDR white (9.0× available)")
        XCTAssertNotEqual(none, HeadroomReadout.sdrModeText)
    }

    /// A reference mode: the peak in nits, assuming a 100-nit SDR white, rounded to the nearest 10.
    func testReferenceModeReadsPeakInNits() {
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 10, potential: 10, reference: 10)),
                       "HDR peak about 1000 nits (10.0× SDR white)")
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 4, potential: 16, reference: 4.87)),
                       "HDR peak about 490 nits (4.9× SDR white)")
        // reference 0 (not a reference mode) or 1 is not a peak.
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 2, potential: 2, reference: 1)),
                       "Highlights up to 2.0× SDR white")
    }

    /// HDR off for the display wins over everything, reference included.
    func testSDRModeWinsOverReference() {
        XCTAssertEqual(HeadroomReadout.text(EDRHeadroom(current: 1, potential: 1, reference: 10)), "Display is in SDR mode")
    }

    func testNoScreen() {
        XCTAssertEqual(HeadroomReadout.text(nil), "no screen")
    }

    func testFormatIsOneDecimal() {
        XCTAssertEqual(HeadroomReadout.format(1.0), "1.0")
        XCTAssertEqual(HeadroomReadout.format(4.48), "4.5")
        XCTAssertEqual(HeadroomReadout.format(16.049), "16.0")
        XCTAssertEqual(HeadroomReadout.format(8.965394), "9.0")
    }

    /// The log fires on a visible change only, so it cannot spam on sub-display jitter and cannot miss a
    /// change the readout shows. `reference` counts since 0.9.6, because it is shown as the peak.
    func testChangeIsJudgedAtTheReadoutsPrecision() {
        let a = EDRHeadroom(current: 1.0, potential: 8.965394)
        XCTAssertFalse(a.differsVisibly(from: EDRHeadroom(current: 1.001, potential: 8.9681)))
        XCTAssertTrue(a.differsVisibly(from: EDRHeadroom(current: 1.0, potential: 1.0)))     // HDR switched off
        XCTAssertTrue(a.differsVisibly(from: EDRHeadroom(current: 1.0, potential: 6.2)))     // brightness
        XCTAssertTrue(a.differsVisibly(from: EDRHeadroom(current: 8.97, potential: 8.965394))) // a grant
        XCTAssertTrue(a.differsVisibly(from: EDRHeadroom(current: 1.0, potential: 8.965394, reference: 10))) // a reference mode
    }
}
