//
//  AudioStatsReferenceTests.swift — every number both readers give, against FFmpeg's astats on the same file
//  (docs/AUDIO_STATS_PLAN.md §9.3).
//
//  The reference is `scripts/audio-stats/reference.py`, which runs the ffmpeg on PATH (§9.1). Channels are matched by
//  astats' own channel numbers there, and by position here only after the channel counts are checked equal.
//
//  ⚠️ NO ffmpeg ON PATH IS A FAILURE, NOT A SKIP. A skipped comparison reads as a pass. Missing FIXTURES skip, as
//  StillImageInfoTests does: they live outside the repo (~/Code/Manifold/fixtures).
//

import XCTest
import AudioStats
import AudioStatsRead
import CFFmpeg
import CoreAudio

final class AudioStatsReferenceTests: XCTestCase {

    // MARK: tolerances (§9.3)

    /// The same samples on both sides: PCM on either route, and AAC through the vendored libav, which is the same FFmpeg
    /// 8.1.1 decoder as the reference.
    static let exact = Tolerance(peak: 0.01, rms: 0.01)
    /// Apple's decoders against FFmpeg's, lossy codecs only. Set from the measured differences (§13, S1: worst AAC/MP3/AC-3
    /// peak 0.0036 dB, RMS 0.0116 dB, 2026-12-04), about twice the largest. Never widened to pass a failure without a
    /// written reason there.
    static let appleLossy = Tolerance(peak: 0.01, rms: 0.025)

    struct Tolerance { let peak: Double; let rms: Double }

    // MARK: fixtures

    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Code/Manifold/fixtures")
    static let stats = root.appendingPathComponent("audio-stats")
    static let audio = root.appendingPathComponent("audio")
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()   // Tests/AudioStatsTests → ManifoldCore
        .deletingLastPathComponent().deletingLastPathComponent()                               // → Packages → repo

    /// Files the libav route reads: MXF, and the .mov and .mp4 the mov demuxer takes. The PCM-only ones are exact; S5
    /// and S7 have AAC, which is exact here too (same decoder as the reference).
    static let libavFiles = ["s1-mxf-mono.mxf", "s2-mxf-16mono.mxf", "s3-mxf-8ch.mxf", "s4-mxf-4stereo.mxf", "s9-short.mxf",
                             "s5-dnx-mov.mov", "s6-prores-dither16.mov", "s7-h264-aac51.mp4", "s10-dnx-undecodable.mov"]
    /// Files the AVFoundation route reads, from both fixture folders.
    static let avfStatsFiles = ["s5-dnx-mov.mov", "s6-prores-dither16.mov", "s7-h264-aac51.mp4", "s8-float-over.wav",
                                "s9-short.wav", "s10-dnx-undecodable.mov"]
    static let lossy: Set<String> = ["aac", "mp3", "ac3"]

    // MARK: the reference

    struct RefChannel { let peak: Double; let rms: Double; let name: String? }
    struct RefTrack { let codec: String; let channels: [RefChannel]?; let error: String? }

    private static var printedVersion = false

    private func ffmpegOnPath() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in path.split(separator: ":") + ["/opt/homebrew/bin", "/usr/local/bin"] {
            let p = "\(dir)/ffmpeg"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    private func reference(_ file: URL) throws -> [RefTrack] {
        guard let ff = ffmpegOnPath() else {
            XCTFail("no ffmpeg on PATH: the reference (docs/AUDIO_STATS_PLAN.md §9.1) cannot run, so nothing is verified")
            throw XCTSkip("no ffmpeg")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", Self.repo.appendingPathComponent("scripts/audio-stats/reference.py").path, file.path]
        p.environment = ["FFMPEG": ff, "PATH": "/usr/bin:/bin"]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTFail("reference.py failed on \(file.lastPathComponent): \(e)")
            throw XCTSkip("reference failed")
        }
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        if !Self.printedVersion {
            Self.printedVersion = true
            print("AudioStatsReferenceTests: reference \(json["ffmpeg"] ?? "?") — \(json["version"] ?? "?")")
        }
        return (json["tracks"] as! [[String: Any]]).map { t in
            let chans = (t["channels"] as? [[String: Any]])?.map {
                RefChannel(peak: ($0["peak_db"] as? Double) ?? -.infinity, rms: ($0["rms_db"] as? Double) ?? -.infinity,
                           name: $0["name"] as? String)
            }
            return RefTrack(codec: t["codec"] as! String, channels: chans, error: t["error"] as? String)
        }
    }

    private func fixture(_ dir: URL, _ name: String) throws -> URL {
        let u = dir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: u.path) else {
            throw XCTSkip("fixture absent: \(u.path) (scripts/audio-stats/generate.sh, scripts/make_audio_fixtures.sh)")
        }
        return u
    }

    /// The largest differences seen per route and class, printed at the end of each test: the numbers §13 records.
    private var worst: [String: (peak: Double, rms: Double)] = [:]

    private func compare(_ got: AudioStatsResult, _ ref: [RefTrack], file: String, lossyTolerance: Tolerance,
                         line: UInt = #line) {
        XCTAssertEqual(got.tracks.count, ref.count, "\(file): track count", line: line)
        for (i, (g, r)) in zip(got.tracks, ref).enumerated() {
            let where_ = "\(file) track \(i + 1) (\(r.codec))"
            if let u = g.unmeasurable {
                XCTFail("\(where_): unmeasurable (\(u)) but the reference measured it", line: line)
                continue
            }
            guard let rc = r.channels else { XCTFail("\(where_): reference error \(r.error ?? "?")", line: line); continue }
            XCTAssertEqual(g.channels.count, rc.count, "\(where_): channel count", line: line)
            guard let order = Self.match(g, rc, where_, line: line) else { continue }
            let isLossy = Self.lossy.contains(r.codec)
            let tol = isLossy ? lossyTolerance : Self.exact
            let key = "\(got.route.rawValue) \(isLossy ? r.codec : "pcm")"
            for (c, gc) in g.channels.enumerated() {
                let rcc = rc[order[c]]
                let w = "\(where_) ch \(c + 1) (ref \(rcc.name ?? "#\(order[c] + 1)"))"
                let refSilent = rcc.peak < AudioStats.silenceThresholdDBFS
                XCTAssertEqual(gc.isSilent, refSilent, "\(w): Silent/Present (got \(gc.peakDBFS), ref \(rcc.peak))", line: line)
                XCTAssertEqual(gc.peakDBFS == -.infinity, rcc.peak == -.infinity, "\(w): −∞ peak", line: line)
                XCTAssertEqual(gc.rmsDBFS == -.infinity, rcc.rms == -.infinity, "\(w): −∞ RMS", line: line)
                guard gc.peakDBFS.isFinite, rcc.peak.isFinite else { continue }
                let dp = abs(gc.peakDBFS - rcc.peak), dr = abs(gc.rmsDBFS - rcc.rms)
                XCTAssertLessThanOrEqual(dp, tol.peak, "\(w): peak \(gc.peakDBFS) vs \(rcc.peak)", line: line)
                XCTAssertLessThanOrEqual(dr, tol.rms, "\(w): RMS \(gc.rmsDBFS) vs \(rcc.rms)", line: line)
                let old = worst[key] ?? (0, 0)
                worst[key] = (max(old.peak, dp), max(old.rms, dr))
            }
        }
    }

    // MARK: matching channels by name (ChannelNaming)

    /// For each channel the reader decoded, the index of the reference channel that is the SAME channel: by name where
    /// both sides name them, else by position, which is allowed only where order cannot differ (one channel, or both
    /// sides unnamed). Asserts the reader named every channel of a named multichannel layout.
    static func match(_ g: TrackStats, _ rc: [RefChannel], _ where_: String, line: UInt) -> [Int]? {
        let positional = Array(0..<g.channels.count)
        guard g.channels.count == rc.count else { return nil }
        if rc.count == 1 { return positional }
        let refIDs = rc.map { $0.name.map { av_channel_from_string($0).rawValue } }
        guard refIDs.allSatisfy({ $0 != nil && $0! >= 0 }) else {
            XCTAssertNil(g.naming, "\(where_): the reader named channels the reference cannot", line: line)
            return positional
        }
        guard let naming = g.naming else {
            // Unnamed by the reader (an MXF declares no layout; the reference's names are FFmpeg's guess): position is
            // safe only for PCM, which no decoder reorders. A lossy track must be named, or it cannot be attributed.
            XCTAssertTrue(g.codec.hasPrefix("pcm_") || ["lpcm", "in24", "in32", "sowt", "twos", "fl32", "fl64"].contains(g.codec),
                          "\(where_): an unnamed \(g.codec) track: its channels cannot be matched", line: line)
            return positional
        }
        // One vocabulary: FFmpeg ids. CoreAudio labels come back through the WAVE positions (AV_CHAN n ↔ label n + 1 for
        // n in 0…17, AudioChannelLayoutBridge.positions in ManifoldCore, which no test target can link).
        let got: [Int32?]
        switch naming {
        case .ffmpeg(let ids): got = ids
        case .coreAudio(let labels):
            // Apple names WAVE's back pair two ways. Alone, it is Left/Right Surround (5/6, the positions table). Beside
            // a Rear Surround pair (33/34), as in a WAVE 7.1, 33/34 is the back pair and 5/6 the SIDE pair (FFmpeg SL/SR)
            // — the same context rule as AudioChannelLayoutBridge.roleNames.
            let hasRear = labels.contains(kAudioChannelLabel_RearSurroundLeft) || labels.contains(kAudioChannelLabel_RearSurroundRight)
            got = labels.map { l in
                switch l {
                case kAudioChannelLabel_RearSurroundLeft: return AV_CHAN_BACK_LEFT.rawValue
                case kAudioChannelLabel_RearSurroundRight: return AV_CHAN_BACK_RIGHT.rawValue
                case kAudioChannelLabel_LeftSurround where hasRear: return AV_CHAN_SIDE_LEFT.rawValue
                case kAudioChannelLabel_RightSurround where hasRear: return AV_CHAN_SIDE_RIGHT.rawValue
                default: return (1...18).contains(l) ? Int32(l) - 1 : nil
                }
            }
        }
        var order: [Int] = []
        for (c, id) in got.enumerated() {
            guard let id, let k = refIDs.firstIndex(of: id) else {
                XCTFail("\(where_) ch \(c + 1): decoded channel \(naming) has no counterpart in the reference", line: line)
                return nil
            }
            order.append(k)
        }
        XCTAssertEqual(Set(order).count, order.count, "\(where_): two channels matched one", line: line)
        return order
    }

    override func tearDown() {
        for (k, v) in worst.sorted(by: { $0.key < $1.key }) {
            print(String(format: "AudioStatsReferenceTests: %@ worst |Δ| peak %.4f dB, RMS %.4f dB", k, v.peak, v.rms))
        }
        worst = [:]
        super.tearDown()
    }

    // MARK: libav

    func testLibavAgainstAstats() throws {
        for name in Self.libavFiles {
            let url = try fixture(Self.stats, name)
            let got = try LibavAudioStatsReader.scan(url: url)
            var ref = try reference(url)
            if name == "s10-dnx-undecodable.mov" {
                // AC-3 and pcm_s32be: Homebrew's FFmpeg decodes them, the vendored libav has no decoder (§4).
                XCTAssertEqual(got.tracks.map(\.unmeasurable), [nil, .noDecoder, .noDecoder], name)
                XCTAssertEqual(got.tracks.count, 3)
                ref = [ref[0]]
                compare(AudioStatsResult(route: got.route, tracks: [got.tracks[0]]), ref, file: name, lossyTolerance: Self.exact)
                continue
            }
            compare(got, ref, file: name, lossyTolerance: Self.exact)
        }
    }

    func testLibavReportsProgressAndCancels() throws {
        let url = try fixture(Self.stats, "s2-mxf-16mono.mxf")
        var seen: [Double] = []
        _ = try LibavAudioStatsReader.scan(url: url, progress: { seen.append($0) })
        XCTAssertEqual(seen.last, 1)
        XCTAssertGreaterThan(seen.count, 5)
        XCTAssertEqual(seen, seen.sorted(), "progress only goes forward")

        var calls = 0
        XCTAssertThrowsError(try LibavAudioStatsReader.scan(url: url, isCancelled: { calls += 1; return calls > 20 })) {
            XCTAssertEqual($0 as? AudioStatsScanError, .canceled)
        }
    }

    func testLibavRefusesNonMedia() throws {
        let url = try fixture(Self.root.appendingPathComponent("openfail"), "not-media.mxf")
        XCTAssertThrowsError(try LibavAudioStatsReader.scan(url: url)) {
            guard case .open = $0 as? AudioStatsScanError else { return XCTFail("\($0)") }
        }
    }

    // MARK: AVFoundation

    func testAVFoundationAgainstAstats() async throws {
        var files = try Self.avfStatsFiles.map { try fixture(Self.stats, $0) }
        let audioNames = (try? FileManager.default.contentsOfDirectory(atPath: Self.audio.path))?.sorted() ?? []
        files += audioNames.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".txt") }.map { Self.audio.appendingPathComponent($0) }
        for url in files {
            let name = url.lastPathComponent
            let got = try await AVFoundationAudioStatsReader.scan(url: url)
            let ref = try reference(url)
            if name == "s10-dnx-undecodable.mov" {
                // Apple decodes AC-3 and big-endian 32-bit PCM; all three tracks are measured on this route.
                XCTAssertEqual(got.tracks.compactMap(\.unmeasurable), [], name)
            }
            compare(got, ref, file: name, lossyTolerance: Self.appleLossy)
        }
    }

    /// The S1 finding as a regression: Apple decodes AAC 5.1 center-first, and the reader says so, so the center's numbers
    /// can never be shown under "L".
    func testAVFoundationNamesAACFiveOneInDecodeOrder() async throws {
        let got = try await AVFoundationAudioStatsReader.scan(url: try fixture(Self.stats, "s7-h264-aac51.mp4"))
        guard case .coreAudio(let labels)? = got.tracks.first?.naming else { return XCTFail("no names: \(got)") }
        XCTAssertEqual(labels.first, kAudioChannelLabel_Center)
        XCTAssertEqual(got.tracks[0].channels[0].rmsDBFS, -21.01, accuracy: 0.03, "channel 1 is the −18 dBFS center tone")
    }

    func testAVFoundationCancels() async throws {
        let url = try fixture(Self.stats, "s7-h264-aac51.mp4")
        let counter = Counter()
        do {
            _ = try await AVFoundationAudioStatsReader.scan(url: url, isCancelled: { counter.bump() > 3 })
            XCTFail("not canceled")
        } catch {
            XCTAssertEqual(error as? AudioStatsScanError, .canceled)
        }
    }

    final class Counter: @unchecked Sendable {
        private var n = 0
        private let lock = NSLock()
        func bump() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
    }
}
