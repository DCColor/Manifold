//
//  KeychainFaultGraceTests.swift
//  LicenseRecordTests — the bounded fail-open on a Keychain fault (docs/BUGS.md, "a Keychain fault keeps the app usable
//  with no end", decided 2026-12-05). Every case the entry names: licensed, pending, trial, locked, unlicensed (and an
//  expired trial) × answered, refused, timed out; a first launch with no value; grace expiry; an implausible value.
//

import XCTest
@testable import LicenseRecord

final class KeychainFaultGraceTests: XCTestCase {

    typealias G = KeychainFaultGrace
    let now: Double = 1_800_000_000
    let day: Double = 24 * 60 * 60

    // MARK: - Answered: the verdict decides, and writes the grace

    func testAnsweredLicensedIsUsableAndWritesSevenDays() {
        let d = G.decide(.answered(.licensed(pending: false)), stored: nil, now: now)
        XCTAssertTrue(d.usable)
        XCTAssertEqual(d.write, .set(now + 7 * day))
        XCTAssertNil(d.grace)
    }

    func testAnsweredPendingIsUsableAndWritesSevenDays() {
        let d = G.decide(.answered(.licensed(pending: true)), stored: nil, now: now)
        XCTAssertTrue(d.usable)
        XCTAssertEqual(d.write, .set(now + 7 * day))
    }

    /// A trial's grace ends with the trial: a fault never extends one.
    func testAnsweredTrialWritesTheTrialsEnd() {
        let ends = now + 2 * day
        let d = G.decide(.answered(.trial(endsAt: ends)), stored: nil, now: now)
        XCTAssertTrue(d.usable)
        XCTAssertEqual(d.write, .set(ends))
    }

    /// A first-launch trial ends 7 days out, the same as the window: never later than now + 7 days.
    func testAnsweredTrialIsCappedAtTheWindow() {
        let d = G.decide(.answered(.trial(endsAt: now + 30 * day)), stored: nil, now: now)
        XCTAssertEqual(d.write, .set(now + 7 * day))
    }

    func testAnsweredLockedGatesAndRemovesTheGrace() {
        let d = G.decide(.answered(.locked), stored: now + 5 * day, now: now)
        XCTAssertFalse(d.usable)
        XCTAssertEqual(d.write, .remove)
    }

    func testAnsweredTrialExpiredGatesAndRemovesTheGrace() {
        let d = G.decide(.answered(.trialExpired), stored: now + 5 * day, now: now)
        XCTAssertFalse(d.usable)
        XCTAssertEqual(d.write, .remove)
    }

    func testAnsweredUnlicensedGatesAndRemovesTheGrace() {
        let d = G.decide(.answered(.unlicensed), stored: now + 5 * day, now: now)
        XCTAssertFalse(d.usable)
        XCTAssertEqual(d.write, .remove)
    }

    // MARK: - Refused and timed out: the stored grace decides, and nothing is written

    /// Every verdict a previous answered launch could have left, then a refused and a timed-out launch inside its grace.
    func testFaultInsideAGraceWrittenByEachUsableVerdictIsUsable() {
        let verdicts: [G.Verdict] = [.licensed(pending: false), .licensed(pending: true), .trial(endsAt: now + 3 * day)]
        for verdict in verdicts {
            guard case .set(let stored) = G.decide(.answered(verdict), stored: nil, now: now).write else {
                return XCTFail("\(verdict) wrote no grace")
            }
            for fault in [G.Answer.refused, .timedOut] {
                let d = G.decide(fault, stored: stored, now: now + day)
                XCTAssertTrue(d.usable, "\(verdict) then \(fault)")
                XCTAssertEqual(d.write, .leave, "\(verdict) then \(fault)")
                XCTAssertEqual(d.grace, .active(until: stored), "\(verdict) then \(fault)")
            }
        }
    }

    /// Locked, expired and unlicensed leave no grace, so the next fault gates: canceling the dialog no longer unlocks.
    func testFaultAfterEachUnusableVerdictGates() {
        for verdict in [G.Verdict.locked, .trialExpired, .unlicensed] {
            let write = G.decide(.answered(verdict), stored: now + 5 * day, now: now).write
            XCTAssertEqual(write, .remove)
            for fault in [G.Answer.refused, .timedOut] {
                let d = G.decide(fault, stored: nil, now: now + 60)
                XCTAssertFalse(d.usable, "\(verdict) then \(fault)")
                XCTAssertEqual(d.grace, G.Stored.none)
            }
        }
    }

    /// Decision Q2: the first launch of this build with a fault has nothing stored, and gates at once.
    func testFirstLaunchWithNoValueGates() {
        for fault in [G.Answer.refused, .timedOut] {
            let d = G.decide(fault, stored: nil, now: now)
            XCTAssertFalse(d.usable)
            XCTAssertEqual(d.write, .leave)
            XCTAssertEqual(d.grace, G.Stored.none)
        }
    }

    func testGraceExpires() {
        let stored = now + 7 * day
        XCTAssertTrue(G.decide(.refused, stored: stored, now: now + 7 * day - 1).usable)
        let atEnd = G.decide(.refused, stored: stored, now: now + 7 * day)
        XCTAssertFalse(atEnd.usable)
        XCTAssertEqual(atEnd.grace, .expired(until: stored))
        XCTAssertFalse(G.decide(.timedOut, stored: stored, now: now + 30 * day).usable)
    }

    /// A trial's grace ends at the trial's end, not 7 days after the last launch.
    func testTrialGraceEndsWithTheTrial() {
        let ends = now + 2 * day
        guard case .set(let stored) = G.decide(.answered(.trial(endsAt: ends)), stored: nil, now: now).write else {
            return XCTFail("no grace written")
        }
        XCTAssertTrue(G.decide(.refused, stored: stored, now: ends - 1).usable)
        XCTAssertFalse(G.decide(.refused, stored: stored, now: ends).usable)
    }

    /// Further out than anything this code writes: edited, or the clock went back. No grace.
    func testImplausibleValueGates() {
        let stored = now + 30 * day
        let d = G.decide(.refused, stored: stored, now: now)
        XCTAssertFalse(d.usable)
        XCTAssertEqual(d.grace, .implausible(until: stored))
    }

    /// Up to five minutes past the window is clock drift between the write and the read, not tampering.
    func testClockToleranceBoundary() {
        XCTAssertEqual(G.check(stored: now + 7 * day + 5 * 60, now: now), .active(until: now + 7 * day + 5 * 60))
        XCTAssertEqual(G.check(stored: now + 7 * day + 5 * 60 + 1, now: now), .implausible(until: now + 7 * day + 5 * 60 + 1))
    }

    func testNonFiniteValueIsNone() {
        XCTAssertEqual(G.check(stored: .nan, now: now), G.Stored.none)
        XCTAssertEqual(G.check(stored: .infinity, now: now), G.Stored.none)
    }

    // MARK: - Keys and days

    func testHarnessHasItsOwnKey() {
        XCTAssertEqual(G.defaultsKey(harnessName: nil), "license.keychainFaultGraceUntil")
        XCTAssertEqual(G.defaultsKey(harnessName: ""), "license.keychainFaultGraceUntil")
        XCTAssertEqual(G.defaultsKey(harnessName: "soak"), "license.keychainFaultGraceUntil.harness.soak")
    }

    func testDaysLeftRoundsUp() {
        XCTAssertEqual(G.daysLeft(until: now + 7 * day, now: now), 7)
        XCTAssertEqual(G.daysLeft(until: now + 60, now: now), 1)
        XCTAssertEqual(G.daysLeft(until: now, now: now), 0)
        XCTAssertEqual(G.daysLeft(until: now - day, now: now), 0)
    }

    // MARK: - The timeout

    func testTimedReadReturnsAValueThatComesInTime() async {
        let outcome = await TimedRead.run(timeout: 5, work: { 42 }, late: { _ in XCTFail("not late") })
        guard case .value(let v) = outcome else { return XCTFail("timed out") }
        XCTAssertEqual(v, 42)
    }

    /// The read that outlives the timeout: the caller gets `.timedOut`, and the value still arrives, through `late`.
    func testTimedReadTimesOutAndDeliversTheLateValue() async {
        let lateValue = expectation(description: "late value")
        let outcome = await TimedRead.run(timeout: 0.05, work: { () async -> Int in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return 7
        }, late: { value in
            XCTAssertEqual(value, 7)
            lateValue.fulfill()
        })
        guard case .timedOut = outcome else { return XCTFail("expected a timeout") }
        await fulfillment(of: [lateValue], timeout: 5)
    }
}
