//
//  LiveDiagnosticsTests.swift
//  LiveDiagnosticsTests — the two live-diagnostics switches (docs/TEST_HOOK_AUDIT.md §11, batch B).
//

import XCTest
@testable import LiveDiagnostics

final class LiveDiagnosticsTests: XCTestCase {

    override func setUp() { LiveDiagnostics.resetForTests() }
    override func tearDown() { LiveDiagnostics.resetForTests() }

    func testOnlyOneTurnsASwitchOn() {
        XCTAssertEqual(LiveDiagnostics.flags(environment: [:]), .off)
        for v in ["0", "true", "yes", "", " 1", "1 ", "2"] {
            XCTAssertEqual(LiveDiagnostics.flags(environment: ["MANIFOLD_LIVE_VERBOSE": v, "MANIFOLD_LIVE_PROBES": v]), .off, "'\(v)'")
        }
        XCTAssertEqual(LiveDiagnostics.flags(environment: ["MANIFOLD_LIVE_VERBOSE": "1"]), .init(verbose: true, probes: false))
        XCTAssertEqual(LiveDiagnostics.flags(environment: ["MANIFOLD_LIVE_PROBES": "1"]), .init(verbose: false, probes: true))
        XCTAssertEqual(LiveDiagnostics.flags(environment: ["MANIFOLD_LIVE_VERBOSE": "1", "MANIFOLD_LIVE_PROBES": "1"]),
                       .init(verbose: true, probes: true))
    }

    /// A normal launch: both off.
    func testDefaultIsOff() {
        XCTAssertFalse(LiveDiagnostics.verbose)
        XCTAssertFalse(LiveDiagnostics.probes)
    }

    /// Set once at launch; nothing can switch a probe on later.
    func testFirstConfigureWins() {
        XCTAssertTrue(LiveDiagnostics.configure(.off))
        XCTAssertFalse(LiveDiagnostics.configure(.init(verbose: true, probes: true)))
        XCTAssertEqual(LiveDiagnostics.current, .off)
    }

    /// Per-second lines need verbose; rollups and events never depend on it.
    func testOnlyPerSecondLinesDependOnVerbose() {
        XCTAssertFalse(LiveDiagnostics.writes(.perSecond, verbose: false))
        XCTAssertTrue(LiveDiagnostics.writes(.perSecond, verbose: true))
        for v in [false, true] {
            XCTAssertTrue(LiveDiagnostics.writes(.rollup, verbose: v))
            XCTAssertTrue(LiveDiagnostics.writes(.event, verbose: v))
        }
    }

    /// B1: the FLOW lines stay on as a 10 s rollup, 1 Hz with verbose.
    func testFlowInterval() {
        XCTAssertEqual(LiveDiagnostics.flowInterval(verbose: false), 10)
        XCTAssertEqual(LiveDiagnostics.flowInterval(verbose: true), 1)
    }
}
