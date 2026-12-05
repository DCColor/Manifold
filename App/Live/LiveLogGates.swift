//
//  LiveLogGates.swift
//  Manifold — the live-diagnostics switches as the app's emit sites read them (docs/TEST_HOOK_AUDIT.md §11, batch B).
//
//  `LiveDiagnostics` (ManifoldCore) is set once in `ManifoldApp.init` from MANIFOLD_LIVE_VERBOSE / MANIFOLD_LIVE_PROBES.
//  These are `static let`: read once, lazily and thread-safely, on first use — always a live session, so always after
//  launch set them — and free afterwards, so a per-frame path pays no lock.
//

import ManifoldCore

enum LiveLogGates {
    /// Per-second lines ([SRT-AU] +Ns, [WHEP-DECODE], [WHEP-AUDIO] chain, [NDI-AUDIO] renderer, …).
    static let verbose = LiveDiagnostics.verbose
    /// The [AV-LAG] / [AV-CONTENT] renderer hook.
    static let probes = LiveDiagnostics.probes
    /// [SRT-FLOW] / [WHEP-FLOW]: a 10 s rollup by default, 1 Hz when verbose (B1).
    static let flowInterval = LiveDiagnostics.flowInterval(verbose: verbose)
}
