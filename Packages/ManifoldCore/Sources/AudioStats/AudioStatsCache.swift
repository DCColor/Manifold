//
//  AudioStatsCache.swift — audio stats on disk (docs/AUDIO_STATS_PLAN.md §7).
//
//      ~/Library/Caches/com.graviton.manifold/AudioStats/v<scannerVersion>/<fingerprint>.json
//
//  Keyed by the file's content fingerprint (`FileFingerprint`, the markers' key), so a rename, move or copy keeps the
//  stats and a re-render does not. The version is in the path, as `MarkerThumbnailCache`'s is: a build that could change
//  a number bumps `AudioStats.scannerVersion`, and `purgeOtherVersions` removes the old folders, so a stale number is
//  never shown.
//
//  Holds numbers only: no file name, no path. Written atomically, and only for a complete scan (the caller never passes
//  a partial one: a canceled or failed scan has no result). A cache: macOS may purge it; a missing file means "scan".
//  Independent of the marker settings (Q4, decided 2026-12-04).
//

import Foundation

public struct AudioStatsCache: Sendable {
    /// AudioStats itself; this version's files are in `versionDirectory`.
    public let directory: URL
    public var versionDirectory: URL { directory.appendingPathComponent("v\(AudioStats.scannerVersion)", isDirectory: true) }

    public init(directory: URL) { self.directory = directory }

    public static func standard() -> AudioStatsCache {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return AudioStatsCache(directory: base.appendingPathComponent("com.graviton.manifold", isDirectory: true)
            .appendingPathComponent("AudioStats", isDirectory: true))
    }

    /// Lowercase hex only, as `MarkerThumbnailCache` requires, so a fingerprint can never name a path outside the folder.
    public func url(fingerprint: String) -> URL? {
        guard !fingerprint.isEmpty, fingerprint.allSatisfy({ $0.isHexDigit && ($0.isNumber || $0.isLowercase) }) else { return nil }
        return versionDirectory.appendingPathComponent("\(fingerprint).json")
    }

    public func read(fingerprint: String) -> AudioStatsResult? {
        guard let u = url(fingerprint: fingerprint), let data = try? Data(contentsOf: u),
              let r = try? Self.decoder.decode(AudioStatsResult.self, from: data),
              r.scannerVersion == AudioStats.scannerVersion else { return nil }
        return r
    }

    public func write(_ result: AudioStatsResult, fingerprint: String) {
        guard result.scannerVersion == AudioStats.scannerVersion, let u = url(fingerprint: fingerprint),
              let data = try? Self.encoder.encode(result) else { return }
        try? FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
        try? data.write(to: u, options: .atomic)
    }

    public func remove(fingerprint: String) {
        if let u = url(fingerprint: fingerprint) { try? FileManager.default.removeItem(at: u) }
    }

    /// Remove everything under `directory` that is not this version's folder: older builds' numbers.
    public func purgeOtherVersions() {
        let keep = "v\(AudioStats.scannerVersion)"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name != keep {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
