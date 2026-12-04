//
//  AudioStatsScanner.swift — the real scan of a file for `AudioStatsScans` (docs/AUDIO_STATS_PLAN.md §4): libav when the
//  engine reads the file through libav, AVFoundation otherwise. The route is the engine's, passed in; no second rule.
//

import Foundation
import AudioStats

public enum AudioStatsScanner {
    public static func scanner(url: URL, libav: Bool) -> AudioStatsScans.Scanner {
        { progress, isCancelled in
            libav
                ? try LibavAudioStatsReader.scan(url: url, progress: progress, isCancelled: isCancelled)
                : try await AVFoundationAudioStatsReader.scan(url: url, progress: progress, isCancelled: isCancelled)
        }
    }
}
