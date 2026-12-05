//
//  KeychainFaultGrace.swift
//  LicenseRecord — the bounded fail-open on a Keychain fault (docs/BUGS.md, "a Keychain fault keeps the app usable with no
//  end", decided 2026-12-05).
//
//  Before this, a license read the Keychain refused made the app usable on that launch, every launch, with no limit: the
//  fault clause of `LicenseManager.isUsable` won over a locked license and an expired trial, and the hold paths returned
//  before the server check, so revocation never ran. Canceling one Keychain dialog was enough.
//
//  Now a fault is usable only inside a grace window that a launch where the Keychain ANSWERED wrote down, outside the
//  Keychain (the preferences plist):
//
//    • licensed (active or pending): now + 7 days;
//    • trial: the trial's own end, never later, so a fault cannot extend a trial or start one;
//    • locked, trial expired, unlicensed: removed, so there is no grace.
//
//  A fault with no value, an expired value, or a value further out than any this code writes gates, with the Keychain gate
//  ("Manifold can't read its license", Try Again), never "trial ended".
//
//  ⚠️ THE ANCHOR IS THE LAST ANSWERED KEYCHAIN READ, NOT `licenseLastValidatedAt` (decision D2). That field moves only on a
//  server verdict, and anchoring on it would lock out a licensed user who is offline, which Graviton-Releases CLAUDE.md
//  § "Shared license client — decisions" ("No offline lockout") rules out. Offline never gates anyone; a Keychain fault
//  gates after 7 days.
//
//  Manifold's own policy, not the shared client's: `LicenseClient` and `license.js` are not touched (the Electron apps store
//  licenses in files, not the Keychain). The plist value can be edited by hand; this bounds canceling the dialog and
//  locking the keychain, not someone who edits the plist, who could as well patch the binary.
//

import Foundation

public enum KeychainFaultGrace {

    /// How long a launch where the Keychain answered keeps a later fault usable.
    public static let window: Double = 7 * 24 * 60 * 60
    /// A stored value up to this far beyond `now + window` is clock drift, not tampering.
    public static let clockTolerance: Double = 5 * 60
    /// The launch license read gives up waiting after this long and takes the fault path (0.9.6 item B, decision D5).
    /// A late answer is still applied.
    public static let launchReadTimeout: Double = 20

    /// The preferences key. A harness build (`MANIFOLD_LICENSE_HARNESS=<name>`) has its own, so a harness license never
    /// extends the real install's grace (decision D7).
    public static let defaultsKey = "license.keychainFaultGraceUntil"
    public static func defaultsKey(harnessName: String?) -> String {
        guard let name = harnessName, !name.isEmpty else { return defaultsKey }
        return "\(defaultsKey).harness.\(name)"
    }

    /// What a launch where the Keychain answered concluded.
    public enum Verdict: Equatable, Sendable {
        case licensed(pending: Bool)
        /// An active trial, ending at `endsAt` (epoch seconds).
        case trial(endsAt: Double)
        case locked
        case trialExpired
        case unlicensed
    }

    /// How the Keychain answered this read.
    public enum Answer: Equatable, Sendable {
        case answered(Verdict)
        /// The read failed: denied, canceled, locked, unreadable.
        case refused
        /// No answer within `launchReadTimeout`.
        case timedOut
    }

    /// The stored value, as a fault reads it.
    public enum Stored: Equatable, Sendable {
        /// Nothing stored: no grace. This is also what a first launch of this build sees.
        case none
        case active(until: Double)
        case expired(until: Double)
        /// Further out than any value this code writes: edited, or a clock that ran backward. No grace.
        case implausible(until: Double)

        public var isActive: Bool {
            if case .active = self { return true }
            return false
        }
    }

    /// What to do to the stored value.
    public enum Write: Equatable, Sendable {
        case set(Double)
        case remove
        /// A fault writes nothing: it does not know the verdict.
        case leave
    }

    public struct Decision: Equatable, Sendable {
        /// The user may work.
        public let usable: Bool
        public let write: Write
        /// On a fault, the grace it found; nil when the Keychain answered.
        public let grace: Stored?
    }

    /// The value an answered read leaves behind, or nil for none (remove).
    public static func value(after verdict: Verdict, now: Double) -> Double? {
        switch verdict {
        case .licensed:
            return now + window
        case .trial(let endsAt):
            guard endsAt.isFinite, endsAt > now else { return nil }
            return min(endsAt, now + window)
        case .locked, .trialExpired, .unlicensed:
            return nil
        }
    }

    /// Reads a stored value at `now`.
    public static func check(stored: Double?, now: Double) -> Stored {
        guard let until = stored, until.isFinite else { return .none }
        if until > now + window + clockTolerance { return .implausible(until: until) }
        if until <= now { return .expired(until: until) }
        return .active(until: until)
    }

    /// The one decision: whether this launch is usable, and what it writes.
    public static func decide(_ answer: Answer, stored: Double?, now: Double) -> Decision {
        switch answer {
        case .answered(let verdict):
            let usable: Bool
            switch verdict {
            case .licensed, .trial: usable = true
            case .locked, .trialExpired, .unlicensed: usable = false
            }
            let write: Write = value(after: verdict, now: now).map { .set($0) } ?? .remove
            return Decision(usable: usable, write: write, grace: nil)
        case .refused, .timedOut:
            let grace = check(stored: stored, now: now)
            return Decision(usable: grace.isActive, write: .leave, grace: grace)
        }
    }

    /// Whole days left, rounded up, so the last partial day reads "1 day".
    public static func daysLeft(until: Double, now: Double) -> Int {
        let remaining = until - now
        guard remaining > 0 else { return 0 }
        return Int((remaining / (24 * 60 * 60)).rounded(.up))
    }
}

// MARK: - The launch read's timeout

/// Runs `work`, and returns its value or `.timedOut` after `timeout` seconds, whichever comes first. `work` cannot be
/// canceled (a Keychain call blocked on a dialog cannot be), so it runs on: when it ends after the timeout, its value goes
/// to `late` instead (decision D5: a late answer is applied, trial clock included).
public enum TimedRead {

    public enum Outcome<T> {
        case value(T)
        case timedOut
    }

    public static func run<T: Sendable>(timeout: Double,
                                        work: @escaping @Sendable () async -> T,
                                        late: @escaping @Sendable (T) async -> Void) async -> Outcome<T> {
        let gate = FirstOnly()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Outcome<T>, Never>) in
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: .timedOut) }
            }
            Task {
                let value = await work()
                if gate.claim() {
                    timer.cancel()
                    continuation.resume(returning: .value(value))
                } else {
                    await late(value)
                }
            }
        }
    }

    /// One claim, from either side.
    private final class FirstOnly: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

// MARK: - Where the grace is kept

/// The grace's one reader and writer: a single key in a `UserDefaults`, the real one or a harness's own.
///
/// ⚠️ A HARNESS BUILD (`MANIFOLD_LICENSE_HARNESS=<name>`) GETS ITS OWN KEY AND ONLY THAT KEY. It never reads, writes or
/// extends the real install's grace, so it can only be as usable as its own answered launches made it, never more:
/// a harness launch that answered locked, expired or unlicensed removes its key, and a harness fault with no key of
/// its own gates even when the real install's grace is running. Pinned by `KeychainFaultGraceStoreTests`.
public struct KeychainFaultGraceStore {
    public let key: String
    private let defaults: UserDefaults

    public init(defaults: UserDefaults, harnessName: String?) {
        self.defaults = defaults
        self.key = KeychainFaultGrace.defaultsKey(harnessName: harnessName)
    }

    public var stored: Double? {
        (defaults.object(forKey: key) as? NSNumber)?.doubleValue
    }

    /// After a read the Keychain answered: writes the grace this verdict earns, or removes it. Returns what it did:
    /// `.leave` when the value is already within a minute of it, or there was nothing to remove.
    @discardableResult
    public func record(_ verdict: KeychainFaultGrace.Verdict, now: Double) -> KeychainFaultGrace.Write {
        switch KeychainFaultGrace.decide(.answered(verdict), stored: nil, now: now).write {
        case .set(let until):
            if let s = stored, abs(s - until) < 60 { return .leave }
            defaults.set(until, forKey: key)
            return .set(until)
        case .remove:
            guard stored != nil else { return .leave }
            defaults.removeObject(forKey: key)
            return .remove
        case .leave:
            return .leave
        }
    }

    /// A read the Keychain refused or did not answer: reads this key only, and writes nothing.
    public func decideFault(_ answer: KeychainFaultGrace.Answer, now: Double) -> KeychainFaultGrace.Decision {
        KeychainFaultGrace.decide(answer, stored: stored, now: now)
    }
}
