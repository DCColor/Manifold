//
//  LicenseManager.swift
//  Manifold — App-layer licensing subsystem (NOT ManifoldCore; licensing is not an engine concern).
//
//  Wires Manifold into the Graviton.tools license system (Cloudflare Worker at
//  license.graviton.tools) through `LicenseClient` (Packages/ManifoldCore/Sources/LicenseClient), a
//  port of the shared client every Electron app uses (Graviton-Releases shared/license.js). The
//  licensing POLICY is that client's, decided in Graviton-Releases CLAUDE.md § "Shared license client —
//  decisions"; this file is the app around it:
//
//   • `LicenseRecordStore` (LicenseRecord) is the client's storage: the Keychain activation record,
//     extended, and the stored key. The client is the only writer of licence state (adoption rule 5).
//   • The launch gather reads the key, the trial clock and — only when a key is stored — the licence
//     fields, in one hop off the main actor. The gate decides from those; the server check
//     (`checkIfDue`, at most every 7 days, every launch while pending or locked) runs after.
//   • Trial is 7 days, client-side, tamper-resistant: first-launch + last-seen live in the KEYCHAIN
//     so a reinstall can't reset it and a clock rollback can't extend it. It applies only while the
//     client says UNLICENSED: a locked licence is not a trial.
//   • The app is USABLE when the client says active (pending included), or in an active trial while
//     unlicensed, or when the Keychain refused or did not answer a read AND the Keychain-fault grace
//     is still running: up to 7 days after the last launch where the Keychain answered, never past a
//     trial's end (`KeychainFaultGrace`, docs/BUGS.md, "a Keychain fault keeps the app usable with no
//     end", 2026-12-05). After that a fault gates, with the Keychain gate and Try Again.
//
//  SECURITY: only the PUBLIC key is embedded (see `LicenseCrypto.embeddedPublicKeyBase64`). The
//  private key must NEVER appear in Manifold source or binary. NOTHING HERE LOGS the key, the email
//  or the machine ID — log outcome names and states only, never a client result wholesale.
//

import Foundation
import Security
import CryptoKit
import SwiftUI
import LicenseRecord
import LicenseClient

// MARK: - Trial (7-day, Keychain-backed, tamper-resistant)

struct TrialStatus {
    var active: Bool
    var daysRemaining: Int
    /// True when the trial period has ended OR was voided by a detected clock rollback.
    var expired: Bool
    /// True when the trial clock COULD NOT BE READ — the Keychain refused us, so we do not know
    /// whether a trial was ever started or how much of it is left.
    ///
    /// ⚠️ THIS IS NOT `expired`, AND IT IS NOT `active` EITHER. It is the third answer, and the
    /// caller must not fold it into either of the other two: folding it into `expired` locks out a
    /// user whose trial is fine, and folding it into `active` hands a fresh trial to anyone who can
    /// make a Keychain read fail. See `LicenseManager.bootstrap`, which holds instead of deciding.
    var unreadable: Bool = false
    /// The OSStatus of the read that failed, when `unreadable`. The state line and Export Diagnostics show it (e.g. -128,
    /// a denied prompt), not a stand-in (test-hook batch B item 6; it was always -25293, errSecAuthFailed).
    var unreadableStatus: OSStatus? = nil
    /// When the trial ends (epoch seconds): its start plus `trialDuration`. nil when unreadable. The Keychain-fault grace
    /// of an active trial ends here, so a fault never extends a trial (`KeychainFaultGrace`).
    var endsAt: Double? = nil

    static let unknown = TrialStatus(active: false, daysRemaining: 0, expired: false, unreadable: true)

    /// Unreadable, with the status of the read that failed.
    static func unknown(_ status: OSStatus) -> TrialStatus {
        var t = unknown
        t.unreadableStatus = status
        return t
    }
}

/// Evaluates the client-side trial. First-launch and last-seen timestamps live in the Keychain so
/// they survive app deletion/reinstall (a tester can't reset the trial by reinstalling), and a
/// system-clock rollback is treated as tamper (voids the trial) rather than a way to extend it.
enum TrialManager {
    static let trialDuration: TimeInterval = 7 * 24 * 60 * 60   // 7 days
    /// Small backward drift is normal (NTP corrections, DST). Only a rollback beyond this voids.
    private static let rollbackTolerance: TimeInterval = 5 * 60

    private static let kFirstLaunch = "trial.firstLaunch"
    private static let kLastSeen    = "trial.lastSeen"
    private static let kVoided      = "trial.voided"

    /// Records this launch (advancing last-seen, detecting rollback) and returns the trial status.
    /// Call once at launch, before computing usability.
    ///
    /// ── THE FIRST READ IS THE DANGEROUS ONE ─────────────────────────────────────────────────
    ///
    /// This function's "first ever launch" branch WRITES a new trial start. That is correct when
    /// the item is genuinely absent and catastrophic when it merely could not be read: a refused
    /// read would silently restart the 7-day clock, which is the exact tamper the Keychain
    /// placement was chosen to prevent, and it would do it on the honest user's machine rather
    /// than the dishonest one's. So `.failed` returns `.unknown` and writes NOTHING — no stamp, no
    /// advance, no void. The next launch tries again against a keychain that may well be unlocked
    /// by then.
    static func recordLaunchAndEvaluate(now: Date = Date()) -> TrialStatus {
        let nowT = now.timeIntervalSince1970

        let first = KeychainStore.license.read(kFirstLaunch)
        if let status = first.failureStatus {
            NSLog("[LICENSE] trial clock unreadable (%@) — holding, no trial stamped",
                  keychainStatusDescription(status))
            return .unknown(status)
        }

        // First ever launch: stamp the trial start. Reached ONLY on a confirmed `.absent` — see
        // above. Keychain persistence means a reinstall lands here only if the item was truly
        // removed (Keychain items outlive the app bundle).
        guard let firstStr = first.value, let firstT = Double(firstStr) else {
            KeychainStore.license.set(String(nowT), for: kFirstLaunch)
            KeychainStore.license.set(String(nowT), for: kLastSeen)
            return TrialStatus(active: true, daysRemaining: trialDays(elapsed: 0), expired: false,
                               endsAt: nowT + trialDuration)
        }

        // A refused read of the void flag must not be read as "not voided" — that would be a way
        // to un-void a trial by breaking a read. Unknown means hold, same as above.
        let voidedRead = KeychainStore.license.read(kVoided)
        if let status = voidedRead.failureStatus {
            NSLog("[LICENSE] trial void flag unreadable (%@) — holding", keychainStatusDescription(status))
            return .unknown(status)
        }
        var voided = (voidedRead.value == "1")

        // Rollback check: the wall clock reading BEFORE last-seen (beyond tolerance) means someone
        // set the clock back to stretch the trial. Void it rather than reward the rollback.
        let lastRead = KeychainStore.license.read(kLastSeen)
        if let status = lastRead.failureStatus {
            NSLog("[LICENSE] trial last-seen unreadable (%@) — holding", keychainStatusDescription(status))
            return .unknown(status)
        }
        if let lastStr = lastRead.value, let lastT = Double(lastStr) {
            if nowT < lastT - rollbackTolerance {
                voided = true
                KeychainStore.license.set("1", for: kVoided)
            }
            // Advance last-seen monotonically: never let it move backward.
            KeychainStore.license.set(String(max(nowT, lastT)), for: kLastSeen)
        } else {
            KeychainStore.license.set(String(nowT), for: kLastSeen)
        }

        let elapsed = max(0, nowT - firstT)
        let expired = voided || elapsed >= trialDuration
        return TrialStatus(active: !expired, daysRemaining: trialDays(elapsed: elapsed), expired: expired,
                           endsAt: firstT + trialDuration)
    }

    private static func trialDays(elapsed: TimeInterval) -> Int {
        let remaining = trialDuration - elapsed
        guard remaining > 0 else { return 0 }
        // Ceil so the final partial day reads "1 day left", not "0".
        return Int((remaining / (24 * 60 * 60)).rounded(.up))
    }

    /// Test/support hook — not wired to any UI. Clears trial state (a fresh install simulation).
    static func resetForTesting() {
        KeychainStore.license.delete(kFirstLaunch)
        KeychainStore.license.delete(kLastSeen)
        KeychainStore.license.delete(kVoided)
    }
}

// MARK: - Embedded public key

enum LicenseType: String {
    case standard, beta, nfr, unknown
    init(rawValue: String) {
        switch rawValue.lowercased() {
        case "standard": self = .standard
        case "beta":     self = .beta
        case "nfr":      self = .nfr
        default:         self = .unknown
        }
    }
    var display: String {
        switch self {
        case .standard: return "Standard"
        case .beta:     return "Beta"
        case .nfr:      return "NFR"
        case .unknown:  return "License"
        }
    }
}

enum LicenseCrypto {
    static let keyPrefix = "MNFL-"

    // ────────────────────────────────────────────────────────────────────────────────────────
    //  EMBEDDED Ed25519 PUBLIC KEY — RAW 32 bytes, base64.
    //
    //  CryptoKit's Curve25519.Signing.PublicKey wants the raw 32-byte key, NOT the PEM/DER that
    //  openssl emits. Convert the PEM to raw with:
    //
    //      openssl pkey -pubin -in keys/manifold-public.pem -outform DER | tail -c 32 | base64
    //
    //  (Ed25519 SPKI DER is a fixed 12-byte prefix + the 32-byte key; `tail -c 32` drops the prefix.)
    //  Paste the resulting base64 below. `runRoundTripSelfCheck()` confirms it re-encodes byte-for-byte.
    //
    //  ⚠️ PUBLIC KEY ONLY. Never embed the private key — a sibling product leaked its private key and
    //  had to rotate the whole keypair. Do not repeat that.
    //
    //  Real Manifold Ed25519 public key. Source PEM (SPKI):
    //      MCowBQYDK2VwAyEATqFHmOnArbNaeJc+kYeo5eHnuEabp/1SX6NihE76Hy4=
    //  Raw 32 bytes below verified to round-trip (Curve25519.Signing.PublicKey rebuilds + re-encodes
    //  byte-for-byte). See runRoundTripSelfCheck().
    // ────────────────────────────────────────────────────────────────────────────────────────
    static let embeddedPublicKeyBase64 = "TqFHmOnArbNaeJc+kYeo5eHnuEabp/1SX6NihE76Hy4="

    static var isKeyEmbedded: Bool { !embeddedPublicKeyBase64.isEmpty }

    /// The embedded key as the raw 32 bytes the license client verifies with (empty if malformed,
    /// which every verification then fails).
    static var publicKeyRaw: Data { Data(base64Encoded: embeddedPublicKeyBase64) ?? Data() }

    /// The key's signed payload when it verifies offline (signature and signed expiry), else nil.
    /// Used by the one-time conversion; everything else asks the client.
    @Sendable static func verifiedPayload(_ key: String) -> LicenseFields? {
        LicenseKey.verify(key, keyPrefix: keyPrefix, publicKey: publicKeyRaw,
                          nowMs: Date().timeIntervalSince1970 * 1000).payload
    }

    /// The embedded verifying key, or nil if none is compiled in (or the constant is malformed).
    static var publicKey: Curve25519.Signing.PublicKey? {
        guard let raw = Data(base64Encoded: embeddedPublicKeyBase64), raw.count == 32 else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }

    /// Confirms the embedded key round-trips: decodes to 32 bytes, builds a PublicKey, and the key's
    /// rawRepresentation re-encodes to the exact same base64 we embedded. Returns nil on success or a
    /// human-readable reason on failure. Called in DEBUG at launch (see LicenseManager.bootstrap).
    static func runRoundTripSelfCheck() -> String? {
        guard isKeyEmbedded else { return "no public key embedded (embeddedPublicKeyBase64 is empty)" }
        guard let raw = Data(base64Encoded: embeddedPublicKeyBase64) else { return "embedded base64 does not decode" }
        guard raw.count == 32 else { return "embedded key is \(raw.count) bytes, expected 32" }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return "CryptoKit rejected the 32-byte key" }
        guard key.rawRepresentation.base64EncodedString() == embeddedPublicKeyBase64 else { return "round-trip mismatch (re-encoded key ≠ embedded constant)" }
        return nil
    }

}

// MARK: - Licence state (the Keychain activation record, through the license client)

// The signed key has always been in the Keychain. `license.activated`, `license.validated` and
// `license.machineId` used to live in `~/Library/Preferences/com.graviton.manifold.plist`, so a lost
// plist hid a valid licence AND minted a new machine id, spending a second machine slot. 0.6.2 put the
// machine id in the Keychain `activationRecord` beside the key; privacy P1 made the Keychain its only
// home, and the email's. Since the license client port the record holds every field the client
// writes, beside the five 0.8.4 reads (`LicenseRecordStore`), and nothing writes licence state to the
// plist at all.

/// What the licence subsystem resolved to on this launch. ONE VALUE, LOGGED EVERY LAUNCH AND
/// EXPORTED IN DIAGNOSTICS, because the previous version's entire observable output on the subject
/// was a DEBUG print about the public key round-tripping — which says nothing about the user.
///
/// A tester who cannot tell whether they are licensed, on trial, or failed-to-read produces a bug
/// report that we cannot tell apart either. That is what made the 0.6.0 → 0.6.1 report take a
/// signature audit to answer.
enum LicenseState: Equatable {
    /// ⚠️ NOT AN ANSWER. `bootstrap` has not returned, so nothing has been read and nothing has
    /// been decided. THE INITIAL VALUE OF `LicenseManager.state`, and the only case here that is
    /// not a conclusion.
    ///
    /// ── WHY THIS CASE EXISTS ────────────────────────────────────────────────────────────────
    ///
    /// This is `KeychainRead`'s doctrine one layer up. That type exists because "there is no item"
    /// and "there is an item and I was refused it" are different answers that must not collapse
    /// into one `nil`. The same collapse was happening here, against TIME rather than outcome: the
    /// other five cases are all conclusions, so a manager that had not yet asked anything still had
    /// to publish one of them — and it published `.trialExpired`, by way of a `trial` property that
    /// initialised to `expired: true`.
    ///
    /// That made the first composed frame, for every user not already cached as licensed,
    /// `LicenseGateView`: "Your Manifold trial has ended." Nobody has ever seen it, because
    /// `bootstrap` blocks the main actor for the whole of launch and the run loop never turns to
    /// paint it (docs/BUGS.md, 2026-09-09).
    ///
    /// ⚠️ THAT IS PRECISELY WHY THIS LANDS BEFORE THE ASYNC WORK, NOT AFTER IT. Moving the Keychain
    /// reads off the main actor makes the window paint immediately, and what it would paint is that
    /// accusation — held on screen for exactly as long as the Keychain is slow, which means shown
    /// to the users the async fix exists for and to nobody else.
    ///
    /// NOT-YET-ANSWERED IS NOT AN ANSWER. Nothing renders a verdict while this is the state.
    case indeterminate
    /// The client says active. `pending`: accepted offline, not yet registered with the server.
    case licensed(type: String, pending: Bool)
    /// The client says locked: revoked, refused at the machine limit, expired, or a stored key that
    /// no longer verifies. `message` is the client's, shown as is.
    case locked(message: String)
    case trial(daysRemaining: Int)
    case trialExpired
    /// The licence exists as far as we know, and the Keychain would not let us read it, or did not
    /// answer in time. Usable only inside the Keychain-fault grace (`LicenseManager.faultGrace`).
    /// ⚠️ NEVER RENDERED AS "unlicensed" or "trial ended" — see `LicenseManager.userFacingKeychainFault`.
    case keychainUnreadable(KeychainFault)
    case unlicensed

    /// Whether this answer lets the user work. The Keychain-fault case is decided by the manager.
    var permitsUse: Bool {
        switch self {
        case .licensed, .trial: return true
        default: return false
        }
    }

    /// One-line rendering for the log and the diagnostics export. Deliberately terse and stable —
    /// it is meant to be greppable across testers' reports.
    var summary: String {
        switch self {
        case .indeterminate:            return "NOT YET DETERMINED (bootstrap has not answered)"
        case .licensed(let t, let p):   return "LICENSED (\(t)\(p ? ", registration pending" : ""))"
        case .locked:                   return "LOCKED"
        case .trial(let d):             return "TRIAL (\(d) day\(d == 1 ? "" : "s") remaining)"
        case .trialExpired:             return "TRIAL EXPIRED"
        case .keychainUnreadable(let f): return "KEYCHAIN UNREADABLE (\(f.description))"
        case .unlicensed:               return "UNLICENSED (no key stored)"
        }
    }
}

/// Why the launch could not read the license: the Keychain refused (a status), or did not answer within
/// `KeychainFaultGrace.launchReadTimeout` (a dialog left up; 0.9.6 item B, decision D5).
enum KeychainFault: Equatable {
    case refused(OSStatus)
    case timedOut

    /// For the log and diagnostics. Never shown in the UI (0.9.6 item 23).
    var description: String {
        switch self {
        case .refused(let status): return keychainStatusDescription(status)
        case .timedOut: return "no answer within \(Int(KeychainFaultGrace.launchReadTimeout)) s"
        }
    }

    var answer: KeychainFaultGrace.Answer {
        switch self {
        case .refused: return .refused
        case .timedOut: return .timedOut
        }
    }
}

/// What the gate should do RIGHT NOW. Three cases, because `isUsable` is a two-way answer and the
/// question has three answers.
///
/// ── WHY THIS IS NOT A FOURTH CLAUSE ON `isUsable` ───────────────────────────────────────────
///
/// The one-line version of this fix is `|| state == .indeterminate` inside `isUsable`, and it was
/// REJECTED. `isUsable` answers "is this user entitled to work?" — it is the licensing verdict, and
/// every one of its clauses is a REASON TO SAY YES. "We have not looked yet" is not a reason to say
/// yes; it is a refusal to answer. Making the verdict property return `true` for it would push the
/// exact collapse this change removes down one level, into the property every future caller reads,
/// where it would be inherited silently.
///
/// So `isUsable` KEEPS ITS TWO CASES and is simply not consulted until it can be answered. The
/// three-way choice lives here, at the one place that has to make it.
enum GateDecision {
    /// Determined, and the user may work.
    case open
    /// Determined, and the user may not. THE ONLY CASE THAT RENDERS `LicenseGateView`.
    case gated
    /// Not determined — `bootstrap` has not answered. Renders NOTHING and disables NOTHING.
    case undetermined
}

// MARK: - The launch path's off-actor Keychain facade

/// One batched, off-main-thread gather for `LicenseManager.bootstrap`, plus the two follow-up calls
/// its best-effort tail needs. THE ONLY CLIENT IS THE LAUNCH PATH.
///
/// ── WHY A WRAPPER, AND NOT AN `async` `KeychainStore` ────────────────────────────────────────
///
/// ⚠️ MARKING `KeychainStore.read` `async` WOULD HAVE DONE NOTHING. An `async` function with no
/// suspension inside it runs on its CALLER's executor, so `read` declared `async` and called from
/// `@MainActor bootstrap` would have gone on blocking the main thread exactly as before — while
/// looking, in the diff, exactly like the fix. What relocates work is an executor change and
/// nothing else.
///
/// Making `KeychainStore` itself `async`, or an `actor`, WOULD relocate the work — and would turn
/// roughly a dozen call sites in `Preferences.swift` and `StreamBookmarksSheet.swift` into
/// suspension points, several of which cannot `await` without themselves becoming `async`:
/// `StreamBookmarkStore.add`, `.update`, `.delete`, `migrateSecretsToKeychain`, and
/// `connectURL`, which is a plain `static func` on the dial path. A button handler that writes a
/// passphrase has no reason to be `async`. So `KeychainStore` stays exactly as it is — synchronous,
/// three-way, correct — and this wrapper carries the one path that has to leave the main actor.
///
/// ── WHY A `DispatchQueue`, AND NOT AN `actor` OR `Task.detached` ─────────────────────────────
///
/// All three leave the main actor. Only this one is honest about what it does with the thread it
/// lands on. `SecItemCopyMatching` is a SYNCHRONOUS, BLOCKING, CROSS-PROCESS call with no upper
/// bound on its latency — the entire reason this change exists is that it can sit for seconds
/// behind a keychain-unlock dialog. An `actor`'s executor and `Task.detached` both run on Swift's
/// COOPERATIVE THREAD POOL, which holds roughly one thread per core and is explicitly not to be
/// blocked; parking one of those on a modal dialog trades a main-thread stall for a pool-starvation
/// hazard, which is a worse bug in a harder place to see. A dedicated queue blocks a thread that
/// belongs to nobody else.
///
/// SERIAL rather than concurrent, because `securityd` serialises these requests anyway: a
/// concurrent queue would buy no parallelism, and it would let two launches race the trial clock's
/// read-modify-write.
enum LicenseKeychain {
    /// Everything one launch must read before it can decide anything — and NOTHING ELSE.
    ///
    /// ⚠️ THE LICENCE FIELDS ARE READ ONLY WHEN A KEY IS STORED. A trial or unlicensed launch makes
    /// no record round trip, as before. When a key is there the fields ARE part of the decision —
    /// they are what tells an active licence from a revoked, refused or pending one — so they come
    /// in this same hop rather than after the publish.
    struct LaunchRead: @unchecked Sendable {
        let key: KeychainRead
        let trial: TrialStatus
        /// nil when no key is stored, or the key read failed. `.failure` when a key is stored and
        /// the licence fields could not be read: the caller holds, exactly as for a refused key.
        let fields: Result<LicenseFields, LicenseStoreError>?
    }

    /// Also the license client's storage queue (`LicenseRecordStore`), so the store's reads and writes
    /// are serialised with the launch gather and the trial clock.
    static let queue = DispatchQueue(label: "tools.graviton.manifold.keychain",
                                             qos: .userInitiated)

    /// The one place a `KeychainStore` call is allowed to leave the calling actor.
    private static func offMainThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// ⚠️ ONE GATHER, NOT ONE `await` PER READ. Every suspension point is a main-actor re-entry, and
    /// SwiftUI can compose a frame at each one — so five of them would be five chances to render
    /// half-decided licensing state, which is the flicker class this change exists to remove.
    /// Everything the decision needs is read here, in a single hop, and `bootstrap` then runs its
    /// whole decision tree on the main actor with no I/O left in it.
    ///
    /// ⚠️ `recordLaunchAndEvaluate` IS NOT A PURE READ. It stamps `trial.firstLaunch` and
    /// `trial.lastSeen`, and it can set `trial.voided`. THE WHOLE FUNCTION MOVES HERE, WRITES
    /// INCLUDED — this is not a read-gathering exercise. It is safe to call from this queue because
    /// it is a nonisolated `enum` static that touches only `KeychainStore` and returns a value type.
    static func gatherAtLaunch(keyAccount: String, store: LicenseRecordStore) async -> LaunchRead {
        await offMainThread {
            let key = KeychainStore.licenseItems.read(keyAccount)
            // ⚠️ THE TRIAL IS NOT EVALUATED WHEN THE KEY READ WAS REFUSED. That is `bootstrap`'s
            // existing rule, moved here intact, and it is load-bearing rather than an optimisation:
            // the trial clock lives in the same keychain that just refused us, so evaluating it
            // could only produce a second unknown — and `recordLaunchAndEvaluate` WRITES. Asking it
            // to stamp a clock we were not allowed to read is precisely the tamper that putting the
            // clock in the Keychain exists to prevent.
            guard key.failureStatus == nil else {
                return LaunchRead(key: key, trial: .unknown, fields: nil)
            }
            let trial = TrialManager.recordLaunchAndEvaluate()
            guard key.value != nil else { return LaunchRead(key: key, trial: trial, fields: nil) }
            do {
                // An activation made by an earlier release gets the client's fields once, before
                // the first status is computed (LicenseRecordStore.convertLegacyActivationIfNeeded).
                try store.convertLegacyActivationIfNeeded(verify: LicenseCrypto.verifiedPayload)
                return LaunchRead(key: key, trial: trial, fields: .success(try store.readSync()))
            } catch let error as LicenseStoreError {
                return LaunchRead(key: key, trial: trial, fields: .failure(error))
            } catch {
                return LaunchRead(key: key, trial: trial,
                                  fields: .failure(LicenseStoreError(status: errSecInternalComponent, step: "read the license")))
            }
        }
    }

    /// `LicenseRecordSync.run` off the main thread: move `license.email` / `license.machineId` from
    /// the preferences plist into the activation record, read it back, and only then remove them
    /// (privacy P1). Makes no Keychain round trip when the plist holds neither.
    static func syncPlist(store: LicenseRecordStore) async -> LicenseRecordSync.Outcome {
        await offMainThread { LicenseRecordSync.run(defaults: UserDefaults.standard, store: store) }
    }
}

extension LicenseRecordSync.Outcome: @unchecked Sendable {}

// MARK: - LicenseManager (orchestrator + published state)

@MainActor
final class LicenseManager: ObservableObject {
    static let shared = LicenseManager()

    /// License startup runs once per launch. `bootstrap` hangs off a `.task` on the WindowGroup's content, which runs once per
    /// window; without this a second window ran it again, with a second Keychain read and prompt (docs/BUGS.md 0.9.6, part C).
    private let startupOnce = LaunchOnce()

    // ⚠️ NO LICENCE STATE IN THE PREFERENCES PLIST. `license.activated`, `license.validated` and
    // `license.type` were written here until the license client port, and are no longer written or
    // read. They are left where they are: adoption rule 2 deletes nothing a shipped release wrote, and
    // 0.8.4 does not need them (it reads the key first). `license.email` and `license.machineId` left
    // in privacy P1. Every licence field lives in the Keychain, written only by the client.
    //
    // ONE DELIBERATE EXCEPTION, and it is not licence state: `license.keychainFaultGraceUntil`, a time,
    // the end of the Keychain-fault grace (`KeychainFaultGrace`). It has to be outside the Keychain,
    // because it is read exactly when the Keychain will not answer. It is written by this file only
    // (`recordFaultGrace`), only after a read the Keychain answered, and it is neither a secret nor
    // personal data. The client is not involved.

    // Published from the client's status (`apply`).
    /// An activation is stored: active or locked.
    @Published private(set) var licenseActivated = false
    /// Active, pending included.
    @Published private(set) var licenseValidated = false
    /// Accepted while the server was unreachable; registered on a later launch.
    @Published private(set) var pending = false
    @Published private(set) var email = ""
    @Published private(set) var licenseType: LicenseType = .unknown
    /// ⚠️ INITIALISES TO `.unknown`, NOT TO `expired: true`. The old initial value asserted a
    /// conclusion the manager had not reached: it claimed the trial was OVER before a single
    /// Keychain item had been read, and both `isUsable` and `LicenseSettingsSection.statusRow`
    /// believed it. `TrialStatus.unknown` already exists for exactly this, and its own doc comment
    /// forbids folding it into either `active` or `expired` — this property only has to use it.
    @Published private(set) var trial = TrialStatus.unknown
    @Published var isWorking = false          // an activate/validate call is in flight (drives UI)
    @Published var lastMessage: String?       // last user-facing error/status (drives UI)

    /// What this launch resolved to — or `.indeterminate` until it has resolved to anything.
    /// Logged once at bootstrap and read by `DiagnosticsExport`.
    ///
    /// ⚠️ `.indeterminate` IS ALSO THE "HAS BOOTSTRAP ANSWERED?" FLAG, deliberately, rather than a
    /// second `Bool` sitting beside it. Every exit path in `bootstrap` assigns this before it
    /// returns, so the invariant is "not `.indeterminate` ⟺ bootstrap has answered" and there is
    /// ONE source of truth for it. A separate flag is a second one, and two facts about the same
    /// thing can disagree.
    ///
    /// ⚠️ IF A FUTURE EDIT ADDS AN EARLY RETURN TO `bootstrap`, IT MUST ASSIGN THIS FIRST. A return
    /// that leaves the state `.indeterminate` does not fail loudly — it leaves the app permanently
    /// ungated with no gate on screen to explain it.
    @Published private(set) var state: LicenseState = .indeterminate

    /// Set when the Keychain REFUSED a licence read, or did not answer it in time (never when it merely
    /// had nothing).
    ///
    /// ⚠️ THIS IS THE FLAG THAT MUST REACH THE USER: the person whose licence exists but cannot be read
    /// has to be told THAT, not told they are unlicensed or that their trial ended. Inside the grace
    /// (`faultGrace`) they keep working and the UI explains; after it, the Keychain gate explains and
    /// offers Try Again. See `userFacingKeychainFault`.
    @Published private(set) var keychainFault: KeychainFault?

    /// While `keychainFault` is set: the grace this fault found in the preferences plist. `.active` is
    /// usable; anything else gates. nil when there is no fault.
    @Published private(set) var faultGrace: KeychainFaultGrace.Stored?

    /// Re-reads the grace while a fault is in it, so a session that outlives its grace gates then.
    private var graceExpiryTask: Task<Void, Never>?

    /// The trial's launch notice, "3 days left in your trial." (docs/BUGS.md, 0.9.6 UI polish item 34; `TrialNotice`): set
    /// the first time this launch the state is a trial with 3 days or fewer left, and taken by the first window that shows
    /// it (`takeTrialNotice`), so one window shows it once per launch. Trial only: a licensed or beta key (`.licensed`) and
    /// every other state never set it.
    @Published private(set) var trialNotice: String?
    /// The notice has been offered this launch. A later re-evaluation (a validate, a deactivate) never offers it again.
    private var trialNoticeOffered = false

    /// Hands the trial notice to one window and clears it, so no other window shows it. nil when there is none to show.
    func takeTrialNotice() -> String? {
        guard let text = trialNotice else { return nil }
        trialNotice = nil
        return text
    }

    /// The license client's storage: `activationRecord` and `storedLicenseKey` in
    /// `KeychainStore.licenseItems`, and the pre-P1 plist machine id (never when redirected).
    let store: LicenseRecordStore
    /// The Graviton license client (Packages/ManifoldCore/Sources/LicenseClient).
    let client: LicenseClient

    /// Shown when an activation was accepted offline (Robbie, 2026-10-28, D10).
    static let pendingMessage =
        "Activated. Manifold will finish registering this Mac the next time it can reach the license server."

    private init() {
        store = LicenseRecordStore(items: KeychainStore.licenseItems.itemIO,
                                   legacy: KeychainStore.licenseItemsRedirected ? nil : UserDefaults.standard,
                                   queue: LicenseKeychain.queue)
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
        // Every argument is compiled in and non-empty, so this throws only for a build with no
        // embedded key — which must not run at all.
        client = try! LicenseClient(
            product: "manifold",
            keyPrefix: LicenseCrypto.keyPrefix,
            publicKey: LicenseCrypto.publicKeyRaw,
            appVersion: version.isEmpty ? "0" : version,
            storage: store,
            transport: { request in try await PrivateURLSession.shared.data(for: request) },
            // Not at construction: that would put Keychain reads ahead of the launch gather.
            // `bootstrap` starts it after the publish.
            prefetchMachineId: false)
    }

    /// The one gate the app reads. Licensed (the client says active, pending included) OR in an
    /// active trial while unlicensed OR the Keychain would not answer and the Keychain-fault grace is
    /// still running. A LOCKED licence is none of these: it gates, with its message.
    ///
    /// ⚠️ THE THIRD CLAUSE FAILS OPEN, BUT ONLY FOR SO LONG. A Keychain read can fail for reasons that
    /// are entirely the user's machine's business — a keychain not yet unlocked, a denied prompt, a
    /// login keychain in a bad state — and most of them are transient, so a paying user is not walled
    /// off on the first one. Until 2026-12-05 this clause had no end: canceling the dialog made an
    /// expired trial or a revoked licence usable on every launch, and skipped the server check. Now
    /// the grace is the one an answered launch wrote down: 7 days, never past a trial's end, none
    /// after a locked, expired or unlicensed verdict (`KeychainFaultGrace`, docs/BUGS.md).
    ///
    /// ⚠️ DO NOT CONSULT THIS BEFORE `bootstrap` HAS ANSWERED — use `gateDecision`, which is the
    /// three-way form and the only thing the gate reads. Every clause below is a reason to say YES,
    /// so `false` from this property means "we looked and the answer is no", NOT "we have not
    /// looked". Those were the same value once and that is the bug this file's fourth state fixes.
    var isUsable: Bool {
        (keychainFault != nil && faultGrace?.isActive == true) || state.permitsUse
    }

    /// What the gate does right now — the three-way form of `isUsable`, and the ONLY thing
    /// `LicenseGate` reads.
    ///
    /// ⚠️ `.undetermined` DELIBERATELY LEAVES THE APP CONTENT ENABLED. `LicenseGate` drives
    /// `.disabled()` from this too, so a launch is briefly interactive before any licensing verdict
    /// exists. THAT IS THE DECISION, NOT AN OVERSIGHT, and the reasoning is:
    ///
    ///   • It buys nothing. The window being enabled during an undetermined moment means an empty
    ///     deck with no file open is clickable. There is nothing there to misuse.
    ///   • It costs a real hazard to do the opposite. A `bootstrap` that never returns would leave
    ///     the app permanently DEAD — every control disabled, no gate on screen to say why, and no
    ///     way for the user to tell that from a crash.
    ///   • It is BOUNDED: the launch read gives up after `KeychainFaultGrace.launchReadTimeout` and
    ///     takes the fault path (`readAndDecide`). Before that timeout, a Keychain dialog left
    ///     unanswered kept the app undetermined, and so usable, for as long as it stayed up.
    var gateDecision: GateDecision {
        if case .indeterminate = state { return .undetermined }
        return isUsable ? .open : .gated
    }

    /// The days left in the Keychain-fault grace, or nil when there is no fault or no grace.
    var faultGraceDaysLeft: Int? {
        guard keychainFault != nil, case .active(let until)? = faultGrace else { return nil }
        return KeychainFaultGrace.daysLeft(until: until, now: Date().timeIntervalSince1970)
    }

    /// The user-facing explanation for a Keychain fault, or nil when there is nothing to say.
    ///
    /// Says, in order: what happened, that it is not their fault and nothing is lost, and then either
    /// how long they can keep working or what to do now. The OSStatus is in the log and in Export
    /// Diagnostics, not here (0.9.6 item 23).
    var userFacingKeychainFault: String? {
        guard let fault = keychainFault else { return nil }
        let what: String
        switch fault {
        case .refused:
            what = "Manifold couldn’t read your license from the Keychain."
        case .timedOut:
            what = "The Keychain didn’t answer when Manifold asked for your license. If macOS is showing a Keychain dialog, answer it."
        }
        let lost = "Your license isn’t lost: nothing was changed or removed."
        let report = "If this keeps happening, send a diagnostics report (Help ▸ Export Diagnostics…) rather than re-entering your key."
        if let days = faultGraceDaysLeft {
            return "\(what) \(lost) Manifold will keep working for \(days) more day\(days == 1 ? "" : "s"); after that it needs to read "
                + "your license again. Click Try Again in Settings ▸ License, or quit and reopen Manifold. \(report)"
        }
        return "\(what) \(lost) Unlock your login keychain, or allow Manifold’s access when macOS asks, then click Try Again. \(report)"
    }

    // MARK: - Launch

    /// Call once at launch. Evaluates the trial, reads the stored key and the licence fields,
    /// publishes what the license client says about them (offline: signature, expiry, stored
    /// verdicts), then moves any legacy plist values and runs the client's launch check, which asks
    /// the server only when it is due.
    ///
    /// ── THE ORDER OF THIS FUNCTION IS THE FIX, NOT AN INCIDENTAL DETAIL ─────────────────────
    ///
    /// It used to open with `if licenseActivated, let key = …` — a preferences boolean guarding
    /// the read of a signed artifact. It now reads the KEY FIRST and lets the signature decide,
    /// because the signature is the stronger evidence and always was. A licensed user who loses
    /// their preferences plist is now recovered silently and completely on the next launch
    /// instead of being shown the trial-expired gate.
    func bootstrap() async {
        // Once per launch, claimed before anything runs, so windows opening together can't both start it (`LaunchOnce`).
        guard startupOnce.claim() else {
            NSLog("[LICENSE] startup already ran this launch — skipped for this window")
            return
        }
        #if DEBUG
        if let reason = LicenseCrypto.runRoundTripSelfCheck() {
            print("[LICENSE] public-key self-check: \(reason)")
        } else {
            print("[LICENSE] public-key self-check: OK (embedded key round-trips)")
        }
        #endif
        if KeychainStore.licenseItemsRedirected {
            NSLog("[LICENSE] DEBUG: license items redirected to a harness Keychain service; "
                  + "the preferences plist's legacy values are not consulted; fault grace key %@", faultGraceKey)
        }
        await readAndDecide()
    }

    /// Try Again, from the Keychain gate and from Settings: the launch read and decision, once more.
    /// Not guarded by `startupOnce` (that guards startup alone); guarded by `isWorking`.
    func retryLicenseRead() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        NSLog("[LICENSE] Try Again: reading the license again")
        await readAndDecide()
    }

    /// ── 1. ONE GATHER, OFF THE MAIN ACTOR, AND NO LONGER THAN 20 s. ──
    ///
    /// ⚠️ THE GATHER IS THE ONLY I/O BEFORE THE PUBLISH, AND THAT IS THE POINT. It used to hold four to
    /// eight synchronous `securityd` round trips inline on the main actor, which meant the main run loop
    /// could not turn — so the first window never painted and the app looked hung rather than slow
    /// (docs/BUGS.md, 2026-09-09). Everything in `decide` up to the publish runs on the main actor
    /// against values already in hand: no second stall, and no moment in which a half-decided state can
    /// be composed into a frame.
    ///
    /// The key is read UNCONDITIONALLY — no plist boolean gates it.
    ///
    /// ⚠️ THE TIMEOUT (0.9.6 item B, decision D5). A Keychain call blocked on a dialog cannot be
    /// canceled, and while it waits the state is `.indeterminate`, which disables nothing. So after
    /// `launchReadTimeout` this takes the fault path, with its grace. The read runs on, and when it
    /// answers, its result goes through `decide` like any other — trial clock writes included, since
    /// they are what a normal launch writes for a read that was answered.
    private func readAndDecide() async {
        let store = self.store
        let outcome = await TimedRead.run(
            timeout: KeychainFaultGrace.launchReadTimeout,
            work: { await LicenseKeychain.gatherAtLaunch(keyAccount: LicenseRecordStore.keyAccount, store: store) },
            late: { [weak self] launch in await self?.decideLate(launch) })
        switch outcome {
        case .value(let launch):
            await decide(from: launch)
        case .timedOut:
            NSLog("[LICENSE] ⚠️ the license read had no answer in %d s — taking the fault path; a late answer will be applied",
                  Int(KeychainFaultGrace.launchReadTimeout))
            enterFault(.timedOut)
        }
    }

    private func decideLate(_ launch: LicenseKeychain.LaunchRead) async {
        NSLog("[LICENSE] the license read answered after the timeout — applying it")
        await decide(from: launch)
    }

    /// Steps 2 to 4 of a launch, and the best-effort tail, from one gather's result. Shared by the
    /// launch, a late answer and Try Again.
    private func decide(from launch: LicenseKeychain.LaunchRead) async {
        let keyRead = launch.key

        if let status = keyRead.failureStatus {
            // ── HOLD. Change nothing and write nothing; the grace decides whether this launch works. ──
            //
            // We do not know whether a licence is stored, so clearing activation would punish a
            // licensed user and starting a trial would reward a broken read. The trial is not even
            // evaluated — its clock lives in the same keychain that just refused us.
            NSLog("[LICENSE] ⚠️ license read refused — holding all state; nothing written, nothing cleared")
            enterFault(.refused(status))
            logLegacyValuesLeftInPlace(reason: "the license could not be read from the Keychain")
            return
        }

        // ── 2. Trial. Evaluated inside the gather, and only because the key read answered. ──
        trial = launch.trial
        if trial.unreadable {
            // The key read succeeded and the trial clock did not — a narrow window, but it means
            // the same thing and gets the same treatment. The read's own status, when it was kept.
            enterFault(.refused(trial.unreadableStatus ?? errSecAuthFailed))
            logLegacyValuesLeftInPlace(reason: "the trial clock could not be read from the Keychain")
            return
        }

        // ── 3. The licence fields, read in the gather only because a key is stored. ──
        var fields: LicenseFields = [:]
        switch launch.fields {
        case .failure(let error)?:
            // The key is there and the record behind it cannot be read: the same hold as a refused
            // key. Nothing is written over it (adoption rule 6).
            NSLog("[LICENSE] ⚠️ could not %@ — holding all state; nothing written, nothing cleared", error.step)
            enterFault(.refused(error.status))
            return
        case .success(let read)?:
            fields = read
        case nil:
            break
        }

        // ── 4. What the client says, decided offline: no network before the publish. ──
        // The Keychain answered: the fault (if a timeout or an earlier try left one) is over, and
        // `apply` records the grace this verdict earns.
        clearFault()
        apply(client.status(from: fields))
        if let key = keyRead.value, case .unlicensed = client.status(from: fields),
           LicenseCrypto.verifiedPayload(key) == nil {
            // A key the client never activated, and that does not verify: corrupt or tampered. Say
            // so rather than pretending the account is empty.
            NSLog("[LICENSE] ⚠️ a stored key is present but failed offline verification")
            lastMessage = "Your stored license key could not be verified. Please re-enter it, or contact support."
        }
        NSLog("[LICENSE] state: %@", state.summary)

        // ── PUBLISHED. `gateDecision` CAN ANSWER, AND THE WINDOW CAN PAINT. ──
        //
        // ⚠️ EVERYTHING BELOW IS BEST-EFFORT AND DELIBERATELY AFTER THE PUBLISH: the plist move is
        // bookkeeping, and the server check either confirms what was published or changes it.
        await syncPlist()
        client.prefetchMachineIdIfNeeded()
        // No key: the client has nothing to check, and reading the record would be a Keychain round
        // trip a trial launch has never made.
        guard keyRead.value != nil else { return }
        let result = await client.checkIfDue()
        if result.outcome == .error {
            NSLog("[LICENSE] launch check could not read the license — state left as published")
            return
        }
        if result.checked {
            NSLog("[LICENSE] launch check: %@", result.outcome?.rawValue ?? "none")
        }
        apply(result.status)
        if result.changed { NSLog("[LICENSE] state: %@", state.summary) }
    }

    // MARK: - The Keychain-fault grace

    /// The preferences key for this build: the real one, or the harness's own (decision D7).
    /// The grace's one reader and writer; a harness build's is its own key only (`KeychainFaultGraceStore`).
    private let faultGraceStore = KeychainFaultGraceStore(defaults: .standard, harnessName: KeychainStore.licenseHarnessName)
    private var faultGraceKey: String { faultGraceStore.key }

    private func storedFaultGrace() -> Double? { faultGraceStore.stored }

    private static func logTime(_ t: Double) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: t))
    }

    /// A read the Keychain did not answer. Writes nothing; the grace decides whether this launch works.
    private func enterFault(_ fault: KeychainFault) {
        let decision = faultGraceStore.decideFault(fault.answer, now: Date().timeIntervalSince1970)
        keychainFault = fault
        faultGrace = decision.grace
        state = .keychainUnreadable(fault)
        lastMessage = userFacingKeychainFault
        NSLog("[LICENSE] state: %@", state.summary)
        logFaultGrace()
        scheduleGraceRecheck()
    }

    private func clearFault() {
        // The fault's own text goes with it, or a successful Try Again would leave it on screen.
        if keychainFault != nil { lastMessage = nil }
        keychainFault = nil
        faultGrace = nil
        graceExpiryTask?.cancel()
        graceExpiryTask = nil
    }

    /// One line per fault, and ⚠️ THE "KEYCHAIN GATE:" PREFIX IS MATCHED BY THE SOAK AND TEST HARNESSES,
    /// which stop with that reason rather than run a night against a gated window. Keep it.
    private func logFaultGrace() {
        let now = Date().timeIntervalSince1970
        switch faultGrace {
        case .active(let until)?:
            NSLog("[LICENSE] keychain fault grace: %d day(s) left (until %@) — usable",
                  KeychainFaultGrace.daysLeft(until: until, now: now), Self.logTime(until))
        case .expired(let until)?:
            NSLog("[LICENSE] KEYCHAIN GATE: no grace (it ended %@) — gated until the license can be read", Self.logTime(until))
        case .implausible(let until)?:
            NSLog("[LICENSE] KEYCHAIN GATE: no grace (stored value %@ is further out than any this build writes; ignored) "
                  + "— gated until the license can be read", Self.logTime(until))
        case .none?, nil:
            NSLog("[LICENSE] KEYCHAIN GATE: no grace (none recorded) — gated until the license can be read")
        }
    }

    /// While a fault is inside its grace, re-reads it every 5 minutes, so a session left open past the
    /// grace's end gates then rather than at the next launch.
    private func scheduleGraceRecheck() {
        graceExpiryTask?.cancel()
        graceExpiryTask = nil
        guard keychainFault != nil, faultGrace?.isActive == true else { return }
        graceExpiryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.keychainFault != nil else { return }
                let grace = KeychainFaultGrace.check(stored: self.storedFaultGrace(), now: Date().timeIntervalSince1970)
                self.faultGrace = grace
                self.lastMessage = self.userFacingKeychainFault
                if !grace.isActive {
                    self.logFaultGrace()
                    return
                }
            }
        }
    }

    /// After a read the Keychain answered: the grace this verdict earns, written, or removed when it
    /// earns none. Called from `apply`, so a revocation found by the launch check, a deactivation and
    /// an activation all update it.
    private func recordFaultGrace() {
        guard keychainFault == nil else { return }
        let verdict: KeychainFaultGrace.Verdict
        switch state {
        case .licensed(_, let pending): verdict = .licensed(pending: pending)
        // A trial whose end is unknown earns nothing: a fault must never count a trial as active
        // without its recorded end.
        case .trial: verdict = trial.endsAt.map { .trial(endsAt: $0) } ?? .unlicensed
        case .locked: verdict = .locked
        case .trialExpired: verdict = .trialExpired
        case .unlicensed, .keychainUnreadable, .indeterminate: verdict = .unlicensed
        }
        // `apply` runs twice on a keyed launch (the offline status, then the check): the store writes once.
        switch faultGraceStore.record(verdict, now: Date().timeIntervalSince1970) {
        case .set(let until):
            NSLog("[LICENSE] keychain fault grace recorded: until %@ (%@)", Self.logTime(until), faultGraceKey)
        case .remove:
            NSLog("[LICENSE] keychain fault grace removed (%@; %@)", state.summary, faultGraceKey)
        case .leave:
            break
        }
    }

    /// For Export Diagnostics: the stored grace, as a time. Never anything else.
    var storedFaultGraceSummary: String {
        let now = Date().timeIntervalSince1970
        switch KeychainFaultGrace.check(stored: storedFaultGrace(), now: now) {
        case .none: return "none recorded"
        case .active(let until):
            return "until \(Self.logTime(until)) (\(KeychainFaultGrace.daysLeft(until: until, now: now)) day(s) left)"
        case .expired(let until): return "ended \(Self.logTime(until))"
        case .implausible(let until): return "IMPLAUSIBLE \(Self.logTime(until)) (ignored)"
        }
    }

    /// Publishes a client status. The only place the published licence properties are set.
    private func apply(_ status: LicenseStatus) {
        switch status {
        case .active(let active):
            licenseActivated = true
            licenseValidated = true
            pending = active.pending
            email = active.email ?? ""
            licenseType = LicenseType(rawValue: active.licenseType)
            state = .licensed(type: licenseType.display, pending: active.pending)
        case .locked(_, let message):
            licenseActivated = true
            licenseValidated = false
            pending = false
            email = ""
            licenseType = .unknown
            state = .locked(message: message)
            lastMessage = message
        case .unlicensed:
            licenseActivated = false
            licenseValidated = false
            pending = false
            email = ""
            licenseType = .unknown
            state = trial.active ? .trial(daysRemaining: trial.daysRemaining)
                                 : (trial.expired ? .trialExpired : .unlicensed)
            if case .trial(let days) = state, !trialNoticeOffered, let text = TrialNotice.text(daysRemaining: days) {
                trialNoticeOffered = true
                trialNotice = text
                NSLog("[LICENSE] trial notice offered: %d day(s) left", days)
            }
        }
        recordFaultGrace()
    }

    // MARK: - The preferences plist (privacy P1)

    /// One `LicenseRecordSync` pass on the Keychain queue. Logs by KEY NAME only — never the email,
    /// never the machine id. Skipped when the licence items are redirected: the plist belongs to the
    /// real install.
    private func syncPlist() async {
        guard !KeychainStore.licenseItemsRedirected else { return }
        let outcome = await LicenseKeychain.syncPlist(store: store)
        for line in outcome.log { NSLog("[LICENSE] %@", line) }
    }

    /// The hold paths in `bootstrap` return before any record work. Say so when that leaves legacy
    /// values in the plist, so a report can tell "not migrated yet" from "migration failed".
    private func logLegacyValuesLeftInPlace(reason: String) {
        let legacy = LicenseRecordSync.legacyValues(in: UserDefaults.standard)
        var keys: [String] = []
        if legacy.email != nil { keys.append(LicenseRecordSync.legacyEmailKey) }
        if legacy.machineId != nil { keys.append(LicenseRecordSync.legacyMachineIdKey) }
        guard !keys.isEmpty else { return }
        NSLog("[LICENSE] legacy license values left in place in the preferences plist (%@): %@",
              keys.joined(separator: ", "), reason)
    }

    // MARK: - Activation and deactivation

    /// Activate this Mac. The client verifies the key offline first, sends the machine ID it has
    /// on record (an existing install's own, or this Mac's hardware ID) after persisting it, and
    /// accepts the activation as pending when the server cannot be reached. The messages are the
    /// client's, which every Graviton app shows.
    func activate(key rawKey: String) async {
        isWorking = true; lastMessage = nil
        defer { isWorking = false }
        do {
            switch try await client.activate(rawKey) {
            case .activated(_, _, _, let accepted):
                clearFault()
                if let status = try? await client.status() { apply(status) }
                lastMessage = accepted ? Self.pendingMessage : "Activated. Welcome!"
                NSLog("[LICENSE] activation %@ — state: %@",
                      accepted ? "accepted offline (pending)" : "registered", state.summary)
            case .refused(let code, let message):
                lastMessage = message
                NSLog("[LICENSE] activation refused (%@)", code)
            }
        } catch let error as ActivationStorageError {
            let status = (error.underlying as? LicenseStoreError)?.status ?? errSecInternalComponent
            if error.afterRequest {
                NSLog("[LICENSE] ⚠️ the server answered but the license could not be stored (%@)",
                      keychainStatusDescription(status))
                lastMessage = """
                              Your license was accepted, but Manifold couldn't save it to the Keychain. \
                              This Mac keeps the same machine ID, \
                              so entering the key again uses no extra activation: quit, reopen, and enter \
                              it once more. If that fails, send a diagnostics report.
                              """
            } else {
                // Robbie D5: never send a machine ID that is not on record.
                NSLog("[LICENSE] ⚠️ the machine ID could not be recorded (%@) — nothing sent",
                      keychainStatusDescription(status))
                lastMessage = """
                              Manifold couldn't save this Mac's license record to the Keychain. \
                              Nothing was sent to the license \
                              server. Quit and reopen Manifold, then try again.
                              """
            }
        } catch {
            lastMessage = "Activation failed. Quit and reopen Manifold, then try again."
        }
    }

    /// Clears LOCAL activation only, through the client: the key goes, the licence fields are
    /// cleared, and the machine ID stays, so re-entering a key reuses this Mac's slot. The worker
    /// has no deactivate endpoint; the server still counts this machine until an admin frees it.
    /// The trial is not touched. A record that cannot be read is left exactly as it is.
    func deactivate() async {
        do {
            try await client.deactivate()
            clearFault()
            apply(.unlicensed)
            lastMessage = "Deactivated on this machine. Note: the server still counts this machine until an admin deregisters it."
        } catch {
            let storeError = error as? LicenseStoreError
            let status = storeError?.status ?? errSecInternalComponent
            // Say only what is true. The store deletes the key first: a refused delete changed
            // nothing; a failure after it has removed the key and kept the machine ID.
            if storeError?.step == LicenseRecordStore.deleteKeyStep {
                NSLog("[LICENSE] ⚠️ deactivation refused (%@) — nothing changed", keychainStatusDescription(status))
                lastMessage = "Manifold couldn't remove your license from the Keychain (\(keychainStatusDescription(status))). Nothing was changed."
            } else {
                NSLog("[LICENSE] ⚠️ deactivation incomplete (%@) — key removed, record not updated",
                      keychainStatusDescription(status))
                lastMessage = "Your license key was removed, but Manifold couldn't finish updating the Keychain (\(keychainStatusDescription(status))). This Mac keeps its machine ID, so entering a key again uses no extra activation."
            }
            if let status = try? await client.status() { apply(status) }
        }
    }
}

// MARK: - Views (Settings section + gate modal)

/// The License section for the Settings window (⌘,). Shows current state and hosts key entry,
/// activation, and local deactivation. Minimal by intent — polish later.
struct LicenseSettingsSection: View {
    @ObservedObject private var license = LicenseManager.shared
    @State private var keyField = ""

    var body: some View {
        Section("License") {
            // ⚠️ BEFORE the status row and before key entry. Someone whose licence could not be
            // read must be told that FIRST — otherwise the next thing they see is a key field,
            // which is the app telling them they are unlicensed when it does not know that.
            if let fault = license.userFacingKeychainFault {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Your license couldn’t be read", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(fault)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            statusRow
            // No key entry and no deactivation during a Keychain fault: Try Again only. A key field
            // would invite a re-activation that spends a second machine slot to fix a problem that is
            // not a licensing problem at all, and Deactivate would tear down a licence we could not
            // read — the undetermined branch's mistake, below.
            if license.keychainFault != nil {
                HStack(spacing: 8) {
                    Button("Try Again") { Task { await license.retryLicenseRead() } }
                        .disabled(license.isWorking)
                    if license.isWorking { ProgressView().controlSize(.small) }
                }
            } else if license.gateDecision == .undetermined {
                // ⚠️ NEITHER CONTROL, and this needed a third branch rather than a clause on the
                // first one. Falling into the `else` while undetermined was the worse half of the
                // bug: it offered "Deactivate on this machine" — tearing down a licence we have not
                // confirmed exists — to a user whose state had never been read. `keyEntry` is the
                // milder error in the same family, inviting a re-activation that spends a second
                // machine slot before anything has been established as wrong.
                EmptyView()
            } else if !(license.licenseActivated && license.licenseValidated) {
                keyEntry
                // Locked: a new key is the way out, and so is clearing the locked one.
                if license.licenseActivated { deactivateButton }
            } else {
                deactivateButton
            }
            // The fault's own text is already the block at the top.
            if let msg = license.lastMessage, msg != license.userFacingKeychainFault {
                Text(msg).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var deactivateButton: some View {
        Button("Deactivate on this machine", role: .destructive) { Task { await license.deactivate() } }
    }

    @ViewBuilder private var statusRow: some View {
        if license.gateDecision == .undetermined {
            // ⚠️ FIRST, AND AHEAD OF THE CACHED-LICENCE BRANCH. Every branch below states a
            // CONCLUSION — licensed, in trial, expired — and none of them has been reached yet. The
            // old final `else` meant an unbootstrapped manager rendered "Trial expired" HERE, in
            // Settings, for the same reason the gate did.
            //
            // A neutral line is right here and wrong in the gate, and the difference is not taste:
            // Settings is a window the user deliberately opened, and a `LabeledContent("Status")`
            // has to say something. The gate is on screen at every launch and would flash. This
            // branch is close to unreachable in practice — bootstrap resolves long before anyone
            // reaches ⌘, — and exists so that it cannot lie if it is ever reached.
            LabeledContent("Status") {
                Text("Checking…").foregroundStyle(.secondary)
            }
        } else if license.keychainFault != nil {
            LabeledContent("Status") {
                if let days = license.faultGraceDaysLeft {
                    Text("Couldn’t read the Keychain — \(days) day\(days == 1 ? "" : "s") left to fix it").foregroundStyle(.orange)
                } else {
                    Text("Couldn’t read the Keychain — Manifold is locked until it can").foregroundStyle(.orange)
                }
            }
        } else if case .locked = license.state {
            // The client's message is the `lastMessage` line under the controls.
            LabeledContent("Status") { Text("License locked").foregroundStyle(.orange) }
        } else if license.licenseActivated && license.licenseValidated {
            LabeledContent("Status") {
                Text("Licensed to \(license.email.isEmpty ? "you" : license.email) · \(license.licenseType.display)"
                     + (license.pending ? " · registration pending" : ""))
                    .foregroundStyle(.secondary)
            }
        } else if license.trial.active {
            LabeledContent("Status") {
                Text("Trial — \(license.trial.daysRemaining) day\(license.trial.daysRemaining == 1 ? "" : "s") left")
                    .foregroundStyle(.secondary)
            }
        } else {
            LabeledContent("Status") { Text("Trial expired").foregroundStyle(.orange) }
        }
    }

    @ViewBuilder private var keyEntry: some View {
        // Paste the COMPLETE key exactly as copied (MNFL-<payload>.<signature>). The 'MNFL-' is the
        // PREFIX, not a suffix — LicenseCrypto.verify parses it off itself, so the user never strips
        // it and the app never prepends it. The placeholder shows the full shape INSIDE the empty
        // field (via `prompt:` + labelsHidden so it can't render as a right-side label/suffix).
        VStack(alignment: .leading, spacing: 8) {
            TextField("License key", text: $keyField, prompt: Text("MNFL-…"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .accessibilityLabel("License Key")
                .autocorrectionDisabled()
                .onSubmit { Task { await license.activate(key: keyField) } }
            HStack(spacing: 8) {
                Button("Activate") { Task { await license.activate(key: keyField) } }
                    .disabled(license.isWorking || keyField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if license.isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Text("Paste your whole key, including “MNFL-”.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The blocking gate: shown over the app when it is NOT usable. Two screens, never mixed:
///
///   • the LICENSE gate — trial ended, or license locked — with key entry; the app's features stay
///     unreachable behind it until a key activates;
///   • the KEYCHAIN gate — the license could not be read and the Keychain-fault grace has run out
///     (`KeychainFaultGrace`). It says so, offers Try Again, and offers NO key field: activating
///     writes to the same Keychain, and would spend a machine slot on a problem that is not a
///     licensing problem. ⚠️ NEVER "trial ended" here — we do not know that.
struct LicenseGateView: View {
    @ObservedObject private var license = LicenseManager.shared

    var body: some View {
        ZStack {
            Color.black.opacity(0.92).ignoresSafeArea()
            Group {
                if license.keychainFault != nil {
                    KeychainGateContent(license: license)
                } else {
                    LicenseGateContent(license: license)
                }
            }
            .padding(40)
            .frame(maxWidth: 460)
        }
    }
}

private struct KeychainGateContent: View {
    @ObservedObject var license: LicenseManager

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.circle").font(.system(size: 46)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Manifold can’t read its license")
                .font(.title2).bold()
                .accessibilityAddTraits(.isHeader)
            if let fault = license.userFacingKeychainFault {
                Text(fault)
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Try Again") { Task { await license.retryLicenseRead() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(license.isWorking)
                if license.isWorking { ProgressView().controlSize(.small) }
            }
        }
    }
}

private struct LicenseGateContent: View {
    @ObservedObject var license: LicenseManager
    @State private var keyField = ""

    private var isLocked: Bool {
        if case .locked = license.state { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.circle").font(.system(size: 46)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            // Locked is not a trial that ended: say which, and the client's message says why.
            Text(isLocked ? "Your Manifold license is locked" : "Your Manifold trial has ended")
                .font(.title2).bold()
                .accessibilityAddTraits(.isHeader)
            Text("Enter a license key to continue using Manifold.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)

            HStack(spacing: 8) {
                TextField("MNFL-…", text: $keyField)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .frame(width: 300)
                    .accessibilityLabel("License Key")   // the placeholder is the key's shape, not a name
                    .onSubmit { Task { await license.activate(key: keyField) } }
                Button("Activate") { Task { await license.activate(key: keyField) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(license.isWorking || keyField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if license.isWorking { ProgressView().controlSize(.small) }
            if let msg = license.lastMessage {
                Text(msg).font(.callout).foregroundStyle(.orange)
                    .multilineTextAlignment(.center).frame(maxWidth: 380)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Need a key? Visit graviton.tools")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Gate modifier: overlays `LicenseGateView` (opaque, hit-capturing) whenever the app isn't usable,
/// so no Manifold feature is reachable until licensed. Offline users with a valid embedded-verified
/// key are `isUsable` and never see this — network is never the gate.
private struct LicenseGate: ViewModifier {
    @ObservedObject var license: LicenseManager
    func body(content: Content) -> some View {
        // ⚠️ ONE READ, USED TWICE. `gateDecision` must not be evaluated separately for the
        // `.disabled` and for the `if` — a single snapshot is what guarantees the veil and the
        // disabling can never disagree inside one frame.
        let decision = license.gateDecision
        return ZStack {
            // Disable the whole app subtree when gated so its controls AND hidden keyboard-shortcut
            // buttons stop responding — the gate isn't just a visual veil.
            //
            // `.undetermined` does NOT disable — see `LicenseManager.gateDecision` for why that is
            // a decision and not an omission.
            content.disabled(decision == .gated)
            // The gate is a ZStack SIBLING (not under the disabled subtree), so its own key field
            // and Activate button stay interactive — that's how the user gets out of the gate.
            //
            // ⚠️ `.gated` ONLY, NEVER `.undetermined`. `LicenseGateView` is opaque and
            // hit-capturing, so putting it up before `bootstrap` has answered IS the accusation —
            // there is no neutral way to show a black wall reading "your trial has ended".
            //
            // AND NOTHING ELSE GOES HERE EITHER: no spinner, no "Checking your license…" line. Most
            // launches resolve in milliseconds, so any such affordance would flash on every single
            // one of them to serve the rare slow case, and it would turn an ordinary launch into a
            // visible licensing interrogation. What renders before the answer is the app.
            if decision == .gated {
                LicenseGateView().transition(.opacity)
            }
        }
    }
}

extension View {
    func licenseGate(_ license: LicenseManager) -> some View { modifier(LicenseGate(license: license)) }
}
