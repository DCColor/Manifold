//
//  AudioStatsModel.swift — a window's audio stats, wired to its engine (docs/AUDIO_STATS_PLAN.md §6, §7).
//
//  The model and the shared scans are `AudioStatsModel` / `AudioStatsScans` in the AudioStats package target
//  (AudioStatsSession.swift), where they are unit-tested; read that header for how windows share a scan (S4). This file
//  only supplies what the package cannot link: the window's engine, `FileFingerprint` (the markers' key) and the readers.
//
//  Follows the window's file as MarkerModel does (`engine.$currentURL`). Files only: a live stream never has a URL here.
//  A window's close unloads its engine (currentURL nil), which stops it watching (§6; S3 check 3).
//
//  ⚠️ THE ROUTE IS THE ENGINE'S (`FrameEngine.readsThroughLibav`), READ WHEN SCAN IS PRESSED, by which time the file is
//  open. No second routing rule. The readers open their own context on the file; the engine's are never touched.
//

import Foundation
import Combine
import ManifoldCore
import Markers          // FileFingerprint, the markers' key
import AudioStats
import AudioStatsRead

extension AudioStatsModel {
    private static var purged = false

    /// One per window (WindowDeck), sharing `AudioStatsScans.shared` and the standard cache.
    static func forWindow() -> AudioStatsModel {
        AudioStatsModel(scans: .shared, cache: .standard(),
                        fingerprintOf: { FileFingerprint.compute(url: $0) },
                        makeScanner: { AudioStatsScanner.scanner(url: $0, libav: $1) })
    }

    func observe(_ engine: FrameEngine) {
        readsThroughLibav = { [weak engine] in engine?.readsThroughLibav ?? false }
        subscriptions = []
        engine.$currentURL
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] url in MainActor.assumeIsolated { _ = self?.show(url) } }
            .store(in: &subscriptions)
        if !Self.purged {
            Self.purged = true
            DispatchQueue.global(qos: .utility).async { AudioStatsCache.standard().purgeOtherVersions() }
        }
    }
}
