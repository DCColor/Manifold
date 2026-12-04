//
//  AudioStatsUnitTests.swift — the definitions in closed form, the threshold, the words and the cache
//  (docs/AUDIO_STATS_PLAN.md §2, §7, §9.3).
//

import XCTest
import AudioStats

final class AudioStatsUnitTests: XCTestCase {

    private func stats(_ samples: [Double]) -> ChannelStats {
        var t = TrackAccumulator(channelCount: 1)
        samples.withUnsafeBufferPointer { t.add(channel: 0, $0.baseAddress!, frames: samples.count, stride: 1) }
        return t.stats[0]
    }

    // MARK: closed form

    func testFullScaleSquareIsZeroPeakAndZeroRMS() {
        let s = stats((0..<4800).map { $0 % 48 < 24 ? 1.0 : -1.0 })
        XCTAssertEqual(s.peakDBFS, 0, accuracy: 1e-12)
        XCTAssertEqual(s.rmsDBFS, 0, accuracy: 1e-12)
        XCTAssertFalse(s.isSilent)
    }

    func testFullScaleSineReadsMinus3RMS() {
        let s = stats((0..<48000).map { sin(2 * .pi * 1000 * Double($0) / 48000) })
        XCTAssertEqual(s.peakDBFS, 0, accuracy: 1e-9)
        XCTAssertEqual(s.rmsDBFS, -3.0103, accuracy: 1e-4)
    }

    func testZerosAreMinusInfinityAndSilent() {
        let s = stats(Array(repeating: 0, count: 1000))
        XCTAssertEqual(s.peakDBFS, -.infinity)
        XCTAssertEqual(s.rmsDBFS, -.infinity)
        XCTAssertTrue(s.isSilent)
    }

    func testNoSamplesIsMinusInfinityNotNaN() {
        let s = TrackAccumulator(channelCount: 2).stats
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s[0].rmsDBFS, -.infinity)
        XCTAssertTrue(s[0].isSilent)
    }

    func testDCIsItsOwnPeakAndRMS() {
        let s = stats(Array(repeating: 0.25, count: 100))
        XCTAssertEqual(s.peakDBFS, 20 * log10(0.25), accuracy: 1e-12)
        XCTAssertEqual(s.rmsDBFS, 20 * log10(0.25), accuracy: 1e-12)
    }

    func testOneClickInZerosIsPresent() {
        var x = Array(repeating: 0.0, count: 144_000)
        x[72_000] = 0.1
        let s = stats(x)
        XCTAssertEqual(s.peakDBFS, -20, accuracy: 1e-9)
        XCTAssertFalse(s.isSilent)
    }

    func testOverFullScaleIsNotClipped() {
        XCTAssertEqual(stats([1.4125, -0.5]).peakDBFS, 3.0, accuracy: 1e-3)
    }

    // MARK: the threshold (Q1: peak below −90.0 is Silent)

    func testThresholdBothSides() {
        func amp(_ db: Double) -> Double { pow(10, db / 20) }
        XCTAssertFalse(stats([amp(-89.99)]).isSilent)
        XCTAssertTrue(stats([amp(-90.01)]).isSilent)
        XCTAssertFalse(stats([amp(-90.0) * (1 + 1e-12)]).isSilent, "exactly −90.0 is not BELOW −90")
        XCTAssertEqual(AudioStats.silenceThresholdDBFS, -90.0)
    }

    func test16BitDitherEdge() {
        // ±1 LSB: 1/32768 = −90.31 dBFS → Silent. ±2 LSB: −84.29 → Present (§2).
        var t = TrackAccumulator(channelCount: 2)
        let one: [Int16] = [1, -1, 1, -1], two: [Int16] = [2, -2, 2, -2]
        one.withUnsafeBufferPointer { t.add(channel: 0, $0.baseAddress!, frames: 4, stride: 1) }
        two.withUnsafeBufferPointer { t.add(channel: 1, $0.baseAddress!, frames: 4, stride: 1) }
        XCTAssertEqual(t.stats[0].peakDBFS, -90.309, accuracy: 1e-3)
        XCTAssertTrue(t.stats[0].isSilent)
        XCTAssertEqual(t.stats[1].peakDBFS, -84.288, accuracy: 1e-3)
        XCTAssertFalse(t.stats[1].isSilent)
    }

    // MARK: integer scaling

    func testIntegerScaling() {
        var t = TrackAccumulator(channelCount: 4)
        let s16: [Int16] = [.min], s32: [Int32] = [.min], u8: [UInt8] = [0]
        let s24: [Int32] = [Int32(-8_388_608) << 8]     // a 24-bit sample, left-justified as libav delivers it
        s16.withUnsafeBufferPointer { t.add(channel: 0, $0.baseAddress!, frames: 1, stride: 1) }
        s32.withUnsafeBufferPointer { t.add(channel: 1, $0.baseAddress!, frames: 1, stride: 1) }
        u8.withUnsafeBufferPointer { t.add(channel: 2, $0.baseAddress!, frames: 1, stride: 1) }
        s24.withUnsafeBufferPointer { t.add(channel: 3, $0.baseAddress!, frames: 1, stride: 1) }
        for c in 0..<4 { XCTAssertEqual(t.stats[c].peak, 1.0, "channel \(c): the most negative integer is −1.0") }
    }

    func testInterleavedStride() {
        var t = TrackAccumulator(channelCount: 2)
        let x: [Float] = [0.5, 0, -0.5, 0, 0.25, 0]   // L R L R L R
        x.withUnsafeBufferPointer {
            t.add(channel: 0, $0.baseAddress!, frames: 3, stride: 2)
            t.add(channel: 1, $0.baseAddress! + 1, frames: 3, stride: 2)
        }
        XCTAssertEqual(t.stats[0].peak, 0.5)
        XCTAssertEqual(t.stats[0].sampleCount, 3)
        XCTAssertEqual(t.stats[1].peakDBFS, -.infinity)
    }

    // MARK: words

    func testDBFSText() {
        XCTAssertEqual(AudioStatsText.dbfs(-18.06), "\u{2212}18.1")
        XCTAssertEqual(AudioStatsText.dbfs(-.infinity), "\u{2212}\u{221E}")
        XCTAssertEqual(AudioStatsText.dbfs(3.0), "+3.0")
        XCTAssertEqual(AudioStatsText.dbfs(0), "0.0")
        XCTAssertEqual(AudioStatsText.dbfs(-0.04), "0.0")
        XCTAssertEqual(AudioStatsText.dbfs(0.01), "+0.0")
        XCTAssertEqual(AudioStatsText.dbfs(-90.979), "\u{2212}91.0")
    }

    // MARK: cache

    private func tempCache() -> AudioStatsCache {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("AudioStatsCacheTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return AudioStatsCache(directory: d)
    }

    private let sample = AudioStatsResult(route: .libav, tracks: [
        TrackStats(codec: "pcm_s24le", channels: [ChannelStats(peak: 0.5, meanSquare: 0.125, sampleCount: 48000)]),
        TrackStats(codec: "ac3", channels: [], unmeasurable: .noDecoder),
    ], scannedAt: Date(timeIntervalSince1970: 1_796_000_000))

    func testCacheRoundTrip() {
        let c = tempCache()
        let fp = String(repeating: "ab", count: 32)
        XCTAssertNil(c.read(fingerprint: fp))
        c.write(sample, fingerprint: fp)
        XCTAssertEqual(c.read(fingerprint: fp), sample)
        c.remove(fingerprint: fp)
        XCTAssertNil(c.read(fingerprint: fp))
    }

    func testCacheRefusesABadFingerprint() {
        let c = tempCache()
        for bad in ["", "../x", "ABCDEF", "ab/cd"] {
            XCTAssertNil(c.url(fingerprint: bad), bad)
            c.write(sample, fingerprint: bad)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.directory.path))
    }

    func testCacheIgnoresAnotherVersionAndPurgesIt() throws {
        let c = tempCache()
        let fp = String(repeating: "cd", count: 32)
        var old = sample
        old.scannerVersion = AudioStats.scannerVersion - 1
        c.write(old, fingerprint: fp)                  // refused: not this version's
        XCTAssertNil(c.read(fingerprint: fp))
        let oldDir = c.directory.appendingPathComponent("v0")
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        c.write(sample, fingerprint: fp)
        c.purgeOtherVersions()
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDir.path))
        XCTAssertEqual(c.read(fingerprint: fp), sample)
    }

    func testCacheHoldsNoNameOrPath() throws {
        let c = tempCache()
        let fp = String(repeating: "ef", count: 32)
        c.write(sample, fingerprint: fp)
        let text = try String(contentsOf: c.url(fingerprint: fp)!, encoding: .utf8)
        XCTAssertFalse(text.contains("/"), "no path in the cached JSON: \(text)")
    }
}
