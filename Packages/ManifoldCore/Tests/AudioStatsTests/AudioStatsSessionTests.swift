//
//  AudioStatsSessionTests.swift — windows sharing one scan per file (docs/AUDIO_STATS_PLAN.md §6, S4).
//
//  Two `AudioStatsModel`s on one fingerprint stand for two windows on one file. The scan is a fake the test holds open,
//  then releases, fails or watches being canceled; the cache is a temporary folder. No file is read.
//

import XCTest
import AudioStats

@MainActor
final class AudioStatsSessionTests: XCTestCase {

    /// The fake scan: reports 0.25, then waits until released, failed or canceled.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var _released = false, _failure: AudioStatsScanError?, _runs = 0, _canceled = 0
        private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
        func release() { locked { _released = true } }
        func fail(_ e: AudioStatsScanError) { locked { _failure = e } }
        var runs: Int { locked { _runs } }
        var canceled: Int { locked { _canceled } }

        func scanner(_ result: AudioStatsResult) -> AudioStatsScans.Scanner {
            { progress, isCancelled in
                self.locked { self._runs += 1 }
                progress(0.25)
                while true {
                    if isCancelled() { self.locked { self._canceled += 1 }; throw AudioStatsScanError.canceled }
                    if let e = self.locked({ self._failure }) { throw e }
                    if self.locked({ self._released }) { break }
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                progress(1)
                return result
            }
        }
    }

    private let fp = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    private let file = URL(fileURLWithPath: "/nonexistent/one.mxf")
    private var dir: URL!
    private var cache: AudioStatsCache!
    private var scans: AudioStatsScans!
    private var gate: Gate!
    private var next: AudioStatsResult!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AudioStatsSessionTests-\(UUID().uuidString)")
        cache = AudioStatsCache(directory: dir)
        scans = AudioStatsScans(progressInterval: 0)
        gate = Gate()
        next = Self.result(peak: 0.5)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private static func result(peak: Double) -> AudioStatsResult {
        AudioStatsResult(route: .libav,
                         tracks: [TrackStats(codec: "pcm_s24le",
                                             channels: [ChannelStats(peak: peak, meanSquare: peak * peak / 2, sampleCount: 48000)])],
                         scannedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// A window showing the file, settled.
    private func window() async -> AudioStatsModel {
        let fp = self.fp, gate = self.gate!, next = self.next!
        let m = AudioStatsModel(scans: scans, cache: cache, fingerprintOf: { _ in fp },
                                makeScanner: { _, _ in gate.scanner(next) })
        await m.show(file).value
        return m
    }

    private func until(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timed out waiting for: \(what)"); return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func isScanning(_ m: AudioStatsModel) -> Bool { if case .scanning = m.state { return true }; return false }

    // MARK: -

    func testAnOpenWindowJoinsAScanAnotherWindowStarts() async {
        let a = await window(), b = await window()
        XCTAssertEqual(a.state, .idle)
        XCTAssertEqual(b.state, .idle)
        a.scan()
        XCTAssertTrue(isScanning(b), "the other window shows the scan at once")
        await until("both at 25 %") { a.state == .scanning(0.25) && b.state == .scanning(0.25) }
        gate.release()
        await until("both done") { a.state == .done(next) && b.state == .done(next) }
        XCTAssertEqual(gate.runs, 1)
        XCTAssertEqual(cache.read(fingerprint: fp), next)
    }

    func testAStaleResultIsClearedWhenItsScanRestarts() async {
        let old = Self.result(peak: 0.25)
        cache.write(old, fingerprint: fp)
        let a = await window(), b = await window()
        XCTAssertEqual(a.state, .done(old))
        XCTAssertEqual(b.state, .done(old))
        b.scan()                                           // Scan Again in the second window
        XCTAssertTrue(isScanning(a), "the old result is gone from the first window")
        XCTAssertTrue(isScanning(b))
        XCTAssertNil(cache.read(fingerprint: fp), "Scan Again forgets the cached result")
        gate.release()
        await until("both show the new result") { a.state == .done(next) && b.state == .done(next) }
        XCTAssertEqual(cache.read(fingerprint: fp), next)
    }

    func testScanInTheSecondWindowJoinsRatherThanStartingAnother() async {
        let a = await window(), b = await window()
        a.scan()
        b.scan()
        await until("running") { gate.runs == 1 }
        gate.release()
        await until("both done") { a.state == .done(next) && b.state == .done(next) }
        XCTAssertEqual(gate.runs, 1)
    }

    func testAWindowOpeningTheFileMidScanJoins() async {
        let a = await window()
        a.scan()
        await until("at 25 %") { a.state == .scanning(0.25) }
        let b = await window()
        XCTAssertEqual(b.state, .scanning(0.25))
        gate.release()
        await until("both done") { a.state == .done(next) && b.state == .done(next) }
    }

    func testCancelInEitherWindowReturnsBothToScanAudio() async {
        let a = await window(), b = await window()
        a.scan()
        await until("running") { gate.runs == 1 }
        b.cancel()
        await until("both idle") { a.state == .idle && b.state == .idle }
        XCTAssertEqual(gate.canceled, 1)
        XCTAssertNil(cache.read(fingerprint: fp), "a canceled scan caches nothing")
    }

    func testClosingTheStarterLeavesTheScanToTheOther() async {
        let a = await window(), b = await window()
        a.scan()
        await until("running") { gate.runs == 1 }
        await a.show(nil).value                            // window A closes
        XCTAssertEqual(a.state, .unavailable)
        XCTAssertTrue(isScanning(b))
        XCTAssertNil(cache.read(fingerprint: fp), "nothing cached mid-scan")
        gate.release()
        await until("B done") { b.state == .done(next) }
        XCTAssertEqual(a.state, .unavailable, "a closed window gets nothing")
        XCTAssertEqual(gate.canceled, 0)
        XCTAssertEqual(cache.read(fingerprint: fp), next)
    }

    func testClosingTheOtherWindowLeavesTheScanRunning() async {
        let a = await window(), b = await window()
        a.scan()
        await until("running") { gate.runs == 1 }
        await b.show(nil).value
        gate.release()
        await until("A done") { a.state == .done(next) }
        XCTAssertEqual(gate.canceled, 0)
    }

    func testClosingEveryWindowCancelsAndCachesNothing() async {
        let a = await window(), b = await window()
        a.scan()
        await until("running") { gate.runs == 1 }
        await a.show(nil).value
        await b.show(nil).value
        await until("canceled") { gate.canceled == 1 }
        await until("job gone") { !scans.isScanning(fingerprint: fp) }
        XCTAssertNil(cache.read(fingerprint: fp))
    }

    func testAFailureReachesEveryWindowAndCachesNothing() async {
        let a = await window(), b = await window()
        a.scan()
        await until("running") { gate.runs == 1 }
        gate.fail(.read(code: -5))
        let words = AudioStatsText.scanFailure(AudioStatsScanError.read(code: -5))
        await until("both failed") { a.state == .failed(words) && b.state == .failed(words) }
        XCTAssertNil(cache.read(fingerprint: fp))
    }

    func testAWindowOnAnotherFileIsNotTouched() async {
        let a = await window()
        let gate = self.gate!, next = self.next!
        let other = AudioStatsModel(scans: scans, cache: cache,
                                    fingerprintOf: { _ in String(repeating: "f", count: 64) },
                                    makeScanner: { _, _ in gate.scanner(next) })
        await other.show(URL(fileURLWithPath: "/nonexistent/two.mxf")).value
        a.scan()
        XCTAssertEqual(other.state, .idle)
        gate.release()
        await until("A done") { a.state == .done(next) }
        XCTAssertEqual(other.state, .idle)
    }
}
