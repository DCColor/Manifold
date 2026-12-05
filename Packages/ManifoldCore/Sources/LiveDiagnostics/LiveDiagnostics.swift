//
//  LiveDiagnostics.swift
//  LiveDiagnostics — the two launch switches for live-session diagnostics (docs/TEST_HOOK_AUDIT.md §11, batch B, 0.9.7).
//
//  1.0 ships one build (Profile, DEBUG defined), so `#if DEBUG` hides nothing (§1). Before batch B every live session
//  wrote a dozen 1 Hz lines and ran a beep detector on every audio buffer, in every tester's build. Those now need a
//  variable set at launch:
//
//    • `MANIFOLD_LIVE_VERBOSE=1` — the per-second lines ([LIVECLOCK] depth, [SRT-AU] +Ns, [WHEP-DECODE], [WHEP-AUDIO] chain
//      and rtp, [WHEP-RTP] +Ns, [WHEP-SR] per pair, [NDI-AUDIO] renderer). [SRT-FLOW] and [WHEP-FLOW] stay on as a 10 s
//      rollup, and go to 1 Hz with the variable (B1: Export Diagnostics keeps a whole session's flow history).
//    • `MANIFOLD_LIVE_PROBES=1` — the live audio renderer and paired probes, the [AV-CONTENT] beep and flash detectors,
//      and [AV-LAG]. Off, none of them exists: no detector, no per-buffer scan, no per-frame luma.
//
//  Every once-per-event line (connect, disconnect, errors, state changes, first RTP, starvation …) and every rollup
//  (depth ledger 5 s, steering and [WHEP-SRFIT] 10 s, publication gaps) is untouched by both.
//
//  Only the exact value "1" turns a switch on. Set once at launch by the app (`configure`), before any live source can
//  connect; read-only afterwards. Harnesses that read a gated line set its variable (scripts/check-log-gates.py).
//

import Foundation

public enum LiveDiagnostics {

    public static let verboseVariable = "MANIFOLD_LIVE_VERBOSE"
    public static let probesVariable = "MANIFOLD_LIVE_PROBES"

    /// The cadence of the [SRT-FLOW] / [WHEP-FLOW] rollup when verbose is off (B1).
    public static let rollupInterval: Double = 10

    public struct Flags: Equatable, Sendable {
        public var verbose: Bool
        public var probes: Bool
        public init(verbose: Bool, probes: Bool) { self.verbose = verbose; self.probes = probes }
        public static let off = Flags(verbose: false, probes: false)
    }

    /// The switches a launch environment asks for. Only "1" is on.
    public static func flags(environment: [String: String]) -> Flags {
        Flags(verbose: environment[verboseVariable] == "1", probes: environment[probesVariable] == "1")
    }

    /// What a live line is, for `writes`.
    public enum LineKind: Sendable {
        /// A heartbeat, once a second or more often.
        case perSecond
        /// A summary over a window of several seconds.
        case rollup
        /// Once per thing that happened.
        case event
    }

    /// Whether a line of this kind is written. Only per-second lines depend on the switch.
    public static func writes(_ kind: LineKind, verbose: Bool) -> Bool {
        kind != .perSecond || verbose
    }

    /// The FLOW lines' interval: 1 s when verbose, else the rollup.
    public static func flowInterval(verbose: Bool) -> Double { verbose ? 1 : rollupInterval }

    // MARK: - The process's switches

    private static let lock = NSLock()
    private static var applied = Flags.off
    private static var configured = false

    /// Sets the switches. The first call wins and returns true; later calls change nothing and return false, so
    /// nothing can turn a probe on mid-session.
    @discardableResult
    public static func configure(_ flags: Flags) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !configured else { return false }
        applied = flags
        configured = true
        return true
    }

    public static var current: Flags {
        lock.lock(); defer { lock.unlock() }
        return applied
    }

    public static var verbose: Bool { current.verbose }
    public static var probes: Bool { current.probes }

    /// Tests only: forget `configure`.
    static func resetForTests() {
        lock.lock(); applied = .off; configured = false; lock.unlock()
    }
}
