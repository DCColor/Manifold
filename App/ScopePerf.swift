//
//  ScopePerf.swift
//  Manifold
//
//  [SCOPE-PERF] (pre-ship list, docs/BUGS.md): DEBUG-only counters for the scope playback-cost item,
//  "while playing with the tray open, every scope publish re-runs the whole ContentView body".
//

#if DEBUG
import Foundation
import CoreGraphics

/// `MANIFOLD_SCOPE_PERF=1` (launch environment, never `defaults`): once a second, how many times each counted event
/// happened in that second — frames rendered, each scope's compute passes and publishes, and the body evaluations of the
/// window's main views. Unset, `count` is one Bool test and nothing else runs: no lock, no timer, no output.
///
/// Process-wide, not per window: the measurement runs one window. Thread-safe (renderer completion threads and main).
enum ScopePerf {
    static let enabled = ProcessInfo.processInfo.environment["MANIFOLD_SCOPE_PERF"] == "1"

    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var timer: DispatchSourceTimer?

    static func count(_ key: String) {
        guard enabled else { return }
        lock.lock()
        counts[key, default: 0] += 1
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { flush() }
            t.resume()
            timer = t
        }
        lock.unlock()
    }

    private static var gpuSeconds: [String: (sum: Double, n: Int)] = [:]

    /// One scope command buffer's GPU time (`gpuEndTime − gpuStartTime`), from its completion handler. With
    /// `MANIFOLD_SCOPE_PERF=1`, each second's line adds `gpu.<scope>=<mean ms>/<n>`: the mean GPU time per compute
    /// (0.9.5, docs/SCOPES_095_PLAN.md §1.5). Unset, nothing is recorded.
    ///
    /// One call per command buffer, and each scope commits one command buffer per sample, so the figure is a mean per
    /// update over that second, with `n` updates. It is a wall-clock span on the GPU, not exclusive GPU time: it covers
    /// the zero-fill and the kernels, and stretches while other work shares the GPU (the render, DeckLink, and the other
    /// scopes' buffers on the same scope queue). CPU work after completion (readback, trace build) is not in it.
    static func gpuTime(_ scope: String, seconds: Double) {
        guard enabled, seconds.isFinite, seconds >= 0 else { return }
        lock.lock()
        let t = gpuSeconds[scope] ?? (0, 0)
        gpuSeconds[scope] = (t.sum + seconds, t.n + 1)
        lock.unlock()
        count("gpu.n.\(scope)")
    }

    private static var values: [String: Int] = [:]

    /// The latest value of a setting a reading depends on (each scope's column count, `cols.<scope>`), printed with each
    /// second's line as `<key>=<value>`. Not a count: the last value stands until it changes. Unset, nothing is recorded.
    static func value(_ key: String, _ v: Int) {
        guard enabled else { return }
        lock.lock()
        values[key] = v
        lock.unlock()
    }

    /// `MANIFOLD_SCOPE_DUMP_DIR=<dir>` (launch environment): every scope image published is also written there,
    /// overwriting, as `<scope>.rgba` (the CGImage's bytes as drawn into an 8-bit RGBA premultiplied context) and
    /// `<scope>.json` (width, height, a publish sequence number). Lets a run compare a paused frame's scope pictures
    /// between two builds at the data level, with no screenshot.
    ///
    /// ⚠️ SINCE 0.9.5 THE ALPHA BYTE IS THE TRACE'S COVERAGE, NOT 255. Each pixel's alpha is its brightest channel
    /// (`ScopeTrace.coverage`, docs/SCOPES_095_PLAN.md §2.4 A); the R, G and B bytes the trace build writes are unchanged
    /// (ScopeComputeTests), and the image was already premultiplied, so drawing it into this cleared context is
    /// expected to leave them as they were (not yet confirmed against a dump from an earlier build). Comparing a dump with one from an earlier
    /// build: compare R, G and B only. Waveform and parade dumps from before 0.9.5 have alpha 255 everywhere; vectorscope
    /// and CIE dumps had 255 on every touched pixel and 0 elsewhere.
    static let dumpDir = ProcessInfo.processInfo.environment["MANIFOLD_SCOPE_DUMP_DIR"]
    private static var dumpSeq: [String: Int] = [:]

    /// Count a publish of `scope`'s trace image, and dump it when `MANIFOLD_SCOPE_DUMP_DIR` is set. Main thread.
    static func published(_ scope: String, _ image: CGImage) {
        count("pub.\(scope)")
        guard let dir = dumpDir else { return }
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return }
        let seq = (dumpSeq[scope] ?? 0) + 1
        dumpSeq[scope] = seq
        try? Data(bytes).write(to: URL(fileURLWithPath: "\(dir)/\(scope).rgba"))
        try? Data("{\"width\":\(w),\"height\":\(h),\"seq\":\(seq)}".utf8)
            .write(to: URL(fileURLWithPath: "\(dir)/\(scope).json"))
    }

    /// With `MANIFOLD_SCOPE_DUMP_DIR` set, also the raw histogram each GPU pass read back, overwriting, as `<name>.hist`
    /// (UInt32 little-endian, the kernel's layout: `[row*columns + column]`, row 0 the top bin; a parade's three regions
    /// R, G, B one after another) and `<name>.hist.json` (columns, bins, regions, a sequence number). For checking which
    /// bin a code lands in (docs/BUGS.md, "rounding-tie", 2026-12-11) without reading it back from the picture. Any thread.
    static func dumpHistogram(_ name: String, _ hist: [UInt32], columns: Int, bins: Int, regions: Int = 1) {
        guard let dir = dumpDir else { return }
        lock.lock()
        let seq = (histSeq[name] ?? 0) + 1
        histSeq[name] = seq
        lock.unlock()
        let data = hist.withUnsafeBufferPointer { Data(buffer: $0) }
        try? data.write(to: URL(fileURLWithPath: "\(dir)/\(name).hist"))
        try? Data("{\"columns\":\(columns),\"bins\":\(bins),\"regions\":\(regions),\"seq\":\(seq)}".utf8)
            .write(to: URL(fileURLWithPath: "\(dir)/\(name).hist.json"))
    }
    private static var histSeq: [String: Int] = [:]

    private static func flush() {
        lock.lock()
        let snapshot = counts
        counts = [:]
        let gpu = gpuSeconds
        gpuSeconds = [:]
        let latest = values
        lock.unlock()
        guard !snapshot.isEmpty else { return }
        let gpuPart = gpu.keys.sorted().map { k -> String in
            let t = gpu[k]!
            return String(format: "gpu.%@=%.2fms/%d", k, t.n > 0 ? t.sum / Double(t.n) * 1000 : 0, t.n)
        }
        let valuePart = latest.keys.sorted().map { "\($0)=\(latest[$0]!)" }
        let line = (snapshot.keys.sorted().filter { !$0.hasPrefix("gpu.n.") }.map { "\($0)=\(snapshot[$0]!)" }
                    + gpuPart + valuePart)
            .joined(separator: " ")
        print("[SCOPE-PERF] \(line)")
    }
}
/// `MANIFOLD_SCOPE_RING_CHECK=1` (launch environment): does a scope pass ever read an offscreen ring texture while a render
/// is rewriting it? (docs/BUGS.md, "scope flicker", 2026-12-11.) The ring has two textures (`offscreenRingCount`); a scope
/// pass is encoded against the readable one on its own queue, and the render after next writes that same texture. The
/// ring's comment assumes the pass is long finished by then. This records the GPU interval (`gpuStartTime` …
/// `gpuEndTime`) of every render command buffer that writes a ring texture and of every scope command buffer that reads
/// one, and reports:
///
/// - `overlaps`: a read and a write of the SAME texture whose GPU intervals intersect. Conservative: a render's interval
///   also covers its display stage, after the offscreen is written, so an overlap is a candidate to look at, and zero is
///   a clean result.
/// - `closest`: over reads followed by a write of the same texture, the smallest (write start − read end), in ms. The
///   margin the ring actually had.
///
/// One `[SCOPE-RING]` line every two seconds while scopes run, and one immediately for each overlap. Unset, each call is
/// one Bool test.
enum ScopeRingCheck {
    static let enabled = ProcessInfo.processInfo.environment["MANIFOLD_SCOPE_RING_CHECK"] == "1"

    private struct Span { let texture: ObjectIdentifier; let start: Double; let end: Double; let name: String }
    private static let lock = NSLock()
    private static var writes: [Span] = []
    private static var reads: [Span] = []
    private static var readCount = 0, writeCount = 0, overlaps = 0
    private static var closest = Double.infinity
    private static var lastLine = 0.0
    private static let keep = 128

    static func renderWrote(_ texture: AnyObject, start: Double, end: Double) {
        guard enabled, start > 0, end >= start else { return }
        record(Span(texture: ObjectIdentifier(texture), start: start, end: end, name: "render"), isWrite: true)
    }

    static func scopeRead(_ texture: AnyObject, start: Double, end: Double, scope: String) {
        guard enabled, start > 0, end >= start else { return }
        record(Span(texture: ObjectIdentifier(texture), start: start, end: end, name: scope), isWrite: false)
    }

    private static func record(_ s: Span, isWrite: Bool) {
        var line: String?
        lock.lock()
        for o in (isWrite ? reads : writes) where o.texture == s.texture {
            let (r, w) = isWrite ? (o, s) : (s, o)
            if r.start < w.end && w.start < r.end {
                overlaps += 1
                line = String(format: "[SCOPE-RING] OVERLAP %@ read %.3f–%.3f ms, render write %.3f–%.3f ms (same texture)",
                              r.name, r.start * 1000, r.end * 1000, w.start * 1000, w.end * 1000)
            } else if w.start >= r.end {
                closest = min(closest, w.start - r.end)
            }
        }
        if isWrite { writes.append(s); writeCount += 1; if writes.count > keep { writes.removeFirst() } }
        else { reads.append(s); readCount += 1; if reads.count > keep { reads.removeFirst() } }
        var summary: String?
        if s.end - lastLine >= 2 {
            lastLine = s.end
            summary = String(format: "[SCOPE-RING] reads %d writes %d overlaps %d closest next-write gap %.2f ms",
                             readCount, writeCount, overlaps, closest.isFinite ? closest * 1000 : -1)
        }
        lock.unlock()
        if let line { print(line) }
        if let summary { print(summary) }
    }
}

#endif
