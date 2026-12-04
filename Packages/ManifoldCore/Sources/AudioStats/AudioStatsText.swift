//
//  AudioStatsText.swift — the words and numbers the Inspector shows for audio stats (docs/AUDIO_STATS_PLAN.md §8).
//

import Foundation

public enum AudioStatsText {
    /// One decimal, a real minus sign (U+2212), "−∞" for an all-zero channel, and a "+" on anything above full scale
    /// (S8: a float file peaking over 0 dBFS). A value that rounds to zero from below reads "0.0", never "−0.0".
    public static func dbfs(_ v: Double) -> String {
        if v == -.infinity { return "\u{2212}\u{221E}" }
        if v.isNaN { return "\u{2014}" }
        let rounded = (v * 10).rounded() / 10
        if v > 0 { return "+" + String(format: "%.1f", max(rounded, 0)) }
        if rounded == 0 { return "0.0" }
        return "\u{2212}" + String(format: "%.1f", -rounded)
    }

    /// The footer's statement of the rule, every time results are shown (§8).
    public static let silenceRule = "Silent = peak below \u{2212}90 dBFS"

    public static let peakHelp = "Peak: the largest sample in the channel, in dBFS. Above 0 means over full scale (float audio)."
    public static let rmsHelp = "RMS: the root mean square of every sample in the channel, in dBFS. A full-scale sine reads \u{2212}3.0."

    /// Why a scan did not finish, for the footer.
    public static func scanFailure(_ error: Error) -> String {
        switch error as? AudioStatsScanError {
        case .open?: return "Couldn\u{2019}t finish the scan: the file couldn\u{2019}t be opened for reading."
        case .read?: return "Couldn\u{2019}t finish the scan: reading the file stopped part-way."
        case .noAudio?: return "Couldn\u{2019}t finish the scan: no audio was found to measure."
        default: return "Couldn\u{2019}t finish the scan."
        }
    }

    public static func unmeasurable(_ reason: TrackStats.Unmeasurable, codecName: String) -> String {
        switch reason {
        case .noDecoder: return "Can\u{2019}t measure: no decoder for \(codecName)"
        case .decoderOpen: return "Can\u{2019}t measure: the \(codecName) decoder didn\u{2019}t open"
        case .unsupportedSampleFormat: return "Can\u{2019}t measure: \(codecName) decodes to a format this scan doesn\u{2019}t read"
        case .channelCountChanged: return "Can\u{2019}t measure: the channel count changes part-way"
        }
    }
}
