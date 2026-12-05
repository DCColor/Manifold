//
//  KeychainFaultGraceStoreTests.swift
//  LicenseRecordTests — where the Keychain-fault grace is kept, and what a harness build can do to it (docs/BUGS.md, "a
//  Keychain fault keeps the app usable with no end", 2026-12-05; Robbie's question of the same day).
//
//  ⚠️ THE HARNESS GUARANTEE: a `MANIFOLD_LICENSE_HARNESS` build can only be LESS usable than its own answered launches made
//  it. It never reads, writes or extends the real install's grace, and it never makes a locked, expired or unlicensed
//  verdict usable. Every test runs on a scratch defaults suite, never the app's domain.
//

import XCTest
@testable import LicenseRecord

final class KeychainFaultGraceStoreTests: XCTestCase {

    typealias G = KeychainFaultGrace
    let now: Double = 1_800_000_000
    let day: Double = 24 * 60 * 60
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suiteName = "tools.graviton.manifold.tests.grace.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private var real: KeychainFaultGraceStore { KeychainFaultGraceStore(defaults: defaults, harnessName: nil) }
    private var harness: KeychainFaultGraceStore { KeychainFaultGraceStore(defaults: defaults, harnessName: "grace") }
    private let every: [G.Verdict] = [.licensed(pending: false), .licensed(pending: true), .trial(endsAt: 1_800_000_000 + 3 * 86_400),
                                      .locked, .trialExpired, .unlicensed]

    // MARK: - The harness never touches the real grace

    /// Whatever a harness launch concludes, the real install's value is byte-for-byte what it was.
    func testHarnessNeverWritesOrRemovesTheRealGrace() {
        let realUntil = now + 2 * day
        defaults.set(realUntil, forKey: real.key)
        for verdict in every {
            harness.record(verdict, now: now)
            XCTAssertEqual(real.stored, realUntil, "after a harness \(verdict)")
        }
    }

    /// A harness fault reads only its own key: the real install's running grace does not make it usable.
    func testHarnessFaultCannotBorrowTheRealGrace() {
        defaults.set(now + 6 * day, forKey: real.key)
        for fault in [G.Answer.refused, .timedOut] {
            let d = harness.decideFault(fault, now: now)
            XCTAssertFalse(d.usable, "\(fault)")
            XCTAssertEqual(d.grace, G.Stored.none)
            XCTAssertEqual(d.write, .leave)
        }
        XCTAssertEqual(real.stored, now + 6 * day)
    }

    /// And the other way: the real install never reads a harness's value.
    func testRealFaultCannotBorrowAHarnessGrace() {
        defaults.set(now + 6 * day, forKey: harness.key)
        XCTAssertFalse(real.decideFault(.refused, now: now).usable)
    }

    // MARK: - A harness can't make an unusable verdict usable

    /// Locked, expired and unlicensed remove the harness's own grace, so the next harness fault gates, even after a
    /// usable harness launch had written one, and even with the real grace running.
    func testHarnessUnusableVerdictsLeaveNothingToFaultInto() {
        defaults.set(now + 6 * day, forKey: real.key)
        for verdict in [G.Verdict.locked, .trialExpired, .unlicensed] {
            harness.record(.licensed(pending: false), now: now)
            XCTAssertNotNil(harness.stored)
            XCTAssertEqual(harness.record(verdict, now: now + 60), .remove, "\(verdict)")
            XCTAssertNil(harness.stored, "\(verdict)")
            for fault in [G.Answer.refused, .timedOut] {
                XCTAssertFalse(harness.decideFault(fault, now: now + 120).usable, "\(verdict) then \(fault)")
            }
        }
    }

    /// A harness's grace is never longer than the rules give anyone: 7 days, or a trial's end.
    func testHarnessGraceIsNoLongerThanTheRules() {
        harness.record(.licensed(pending: false), now: now)
        XCTAssertEqual(harness.stored, now + 7 * day)
        harness.record(.trial(endsAt: now + 2 * day), now: now)
        XCTAssertEqual(harness.stored, now + 2 * day)
        XCTAssertFalse(harness.decideFault(.refused, now: now + 2 * day).usable)
    }

    // MARK: - The store itself

    func testRecordWritesOnceWithinAMinute() {
        XCTAssertEqual(real.record(.licensed(pending: false), now: now), .set(now + 7 * day))
        XCTAssertEqual(real.record(.licensed(pending: false), now: now + 30), .leave)
        XCTAssertEqual(real.stored, now + 7 * day)
        XCTAssertEqual(real.record(.licensed(pending: false), now: now + 3600), .set(now + 3600 + 7 * day))
    }

    func testRemoveWithNothingStoredDoesNothing() {
        XCTAssertEqual(real.record(.unlicensed, now: now), .leave)
        XCTAssertNil(real.stored)
    }

    func testFaultWritesNothing() {
        real.record(.licensed(pending: false), now: now)
        _ = real.decideFault(.refused, now: now + day)
        _ = real.decideFault(.timedOut, now: now + 8 * day)
        XCTAssertEqual(real.stored, now + 7 * day)
    }
}
