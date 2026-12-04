//
//  AudioStats.swift — per-channel peak, RMS and silence of a file's audio (docs/AUDIO_STATS_PLAN.md §2, decided 2026-12-04).
//
//  The definitions are FFmpeg astats' "Peak level dB" and "RMS level dB", so astats can check every number (§9):
//
//      sample x  = integer PCM ÷ 2^(bits−1) (the most negative integer is exactly −1.0); float PCM unscaled, never clipped
//      Peak dBFS = 20·log₁₀(max |x|)            over every sample of the channel; an all-zero channel is −∞
//      RMS dBFS  = 20·log₁₀(√(Σx² / N))         Double sums; a full-scale sine reads −3.01, not 0 (not AES17)
//      Silent    = Peak below −90.0 dBFS        (Q1: the PEAK rule. Flip uses RMS at or below −90: §3)
//
//  Stored LINEAR (peak, mean square), not in dB: JSON has no −∞, and dB is a display.
//
//  A leaf target, Foundation only, -O: the accumulator runs over every sample of every channel of a file.
//

import Foundation

public enum AudioStats {
    /// A channel whose peak is below this is Silent (Q1). One constant: the UI's footer and the manual quote it.
    public static let silenceThresholdDBFS: Double = -90.0

    /// Bump when any number could change: a reader, a definition, the threshold. The cache folder is named by it.
    public static let scannerVersion = 1

    public static func dbfs(linear v: Double) -> Double {
        v > 0 ? 20 * log10(v) : -.infinity
    }
}

// MARK: - The accumulator

/// One channel's running peak, Σx² and N. Double throughout: a float sum over an hour of 48 kHz audio loses digits.
public struct ChannelAccumulator: Sendable, Equatable {
    public private(set) var peak: Double = 0
    public private(set) var sumSquares: Double = 0
    public private(set) var count: Int = 0

    public init() {}

    @inline(__always) public mutating func add(_ x: Double) {
        let a = abs(x)
        if a > peak { peak = a }
        sumSquares += x * x
        count += 1
    }

    public var stats: ChannelStats {
        ChannelStats(peak: peak, meanSquare: count > 0 ? sumSquares / Double(count) : 0, sampleCount: count)
    }
}

/// A track's channels. Each `add` takes one buffer in one memory layout and the scale that maps it to ±1.0.
public struct TrackAccumulator: Sendable {
    public private(set) var channels: [ChannelAccumulator]

    public init(channelCount: Int) { channels = Array(repeating: ChannelAccumulator(), count: channelCount) }

    public var channelCount: Int { channels.count }

    /// `frames` samples of channel `ch`, `stride` apart (1 for planar, the channel count for interleaved).
    public mutating func add(channel ch: Int, _ p: UnsafePointer<Float>, frames: Int, stride: Int) {
        var acc = channels[ch]
        for i in 0..<frames { acc.add(Double(p[i * stride])) }
        channels[ch] = acc
    }

    public mutating func add(channel ch: Int, _ p: UnsafePointer<Double>, frames: Int, stride: Int) {
        var acc = channels[ch]
        for i in 0..<frames { acc.add(p[i * stride]) }
        channels[ch] = acc
    }

    /// Signed 16-bit: ÷ 32768.
    public mutating func add(channel ch: Int, _ p: UnsafePointer<Int16>, frames: Int, stride: Int) {
        var acc = channels[ch]
        let s = 1.0 / 32768.0
        for i in 0..<frames { acc.add(Double(p[i * stride]) * s) }
        channels[ch] = acc
    }

    /// Signed 32-bit, including 24-bit PCM, which libav delivers left-justified in 32 (low byte zero): ÷ 2^31 gives the
    /// same value as the 24-bit sample ÷ 2^23.
    public mutating func add(channel ch: Int, _ p: UnsafePointer<Int32>, frames: Int, stride: Int) {
        var acc = channels[ch]
        let s = 1.0 / 2147483648.0
        for i in 0..<frames { acc.add(Double(p[i * stride]) * s) }
        channels[ch] = acc
    }

    /// Unsigned 8-bit, offset 128: (x − 128) ÷ 128.
    public mutating func add(channel ch: Int, _ p: UnsafePointer<UInt8>, frames: Int, stride: Int) {
        var acc = channels[ch]
        for i in 0..<frames { acc.add((Double(p[i * stride]) - 128) / 128) }
        channels[ch] = acc
    }

    public var stats: [ChannelStats] { channels.map(\.stats) }
}

// MARK: - The result

public struct ChannelStats: Codable, Equatable, Sendable {
    /// max |x|, linear.
    public var peak: Double
    /// Σx² / N, linear.
    public var meanSquare: Double
    public var sampleCount: Int

    public init(peak: Double, meanSquare: Double, sampleCount: Int) {
        self.peak = peak
        self.meanSquare = meanSquare
        self.sampleCount = sampleCount
    }

    public var peakDBFS: Double { AudioStats.dbfs(linear: peak) }
    public var rmsDBFS: Double { AudioStats.dbfs(linear: meanSquare.squareRoot()) }
    public var isSilent: Bool { peakDBFS < AudioStats.silenceThresholdDBFS }
}

public struct TrackStats: Codable, Equatable, Sendable {
    public enum Unmeasurable: String, Codable, Sendable {
        /// The build has no decoder for this codec (the vendored libav decodes PCM and AAC only, §4).
        case noDecoder
        /// A decoder exists but could not be opened, or the reader refused the track.
        case decoderOpen
        /// The decoder produced a sample layout the accumulator does not take.
        case unsupportedSampleFormat
        /// The channel count changed part-way: per-channel numbers would mix channels.
        case channelCountChanged
    }

    /// The codec as the reader names it (libav's identifier, or the fourCC). For diagnostics only: the UI names the
    /// codec with the Inspector's own words for that track.
    public var codec: String
    /// Empty when `unmeasurable` is set.
    public var channels: [ChannelStats]
    public var unmeasurable: Unmeasurable?
    /// Packets the decoder rejected and the scan stepped over, as FFmpeg's command line does. Shown when not zero.
    public var decodeErrors: Int
    /// What each of `channels` IS, as the decoder that produced it named it. Nil when it named nothing.
    public var naming: ChannelNaming?

    public init(codec: String, channels: [ChannelStats], unmeasurable: Unmeasurable? = nil, decodeErrors: Int = 0,
                naming: ChannelNaming? = nil) {
        self.codec = codec
        self.channels = channels
        self.unmeasurable = unmeasurable
        self.decodeErrors = decodeErrors
        self.naming = naming
    }
}

/// The decoded channels' own names, one per channel, in decode order.
///
/// ⚠️ THE ORDER OF THE DECODED BUFFER, WHICH IS NOT ALWAYS THE ORDER FFmpeg PRINTS (S1, 2026-12-04). Apple decodes AAC
/// 5.1 in AAC's own order, C L R Ls Rs LFE; FFmpeg reorders the same stream to L R C LFE Ls Rs. Labelling channels by
/// POSITION would put the center's numbers under "L". So each reader records the names of what it decoded, and the
/// Inspector names a channel from these, never from its position or from the track's declared layout.
///
/// Two vocabularies, kept as the decoders gave them: the app turns both into role names through
/// `AudioChannelLayoutBridge` (its `positions` table for FFmpeg ids, `roleNames(for:)` for both), so there is one table.
public enum ChannelNaming: Codable, Equatable, Sendable {
    /// libav's `AVChannel` values (`AV_CHAN_FRONT_LEFT` = 0, …), from the decoded frame's `ch_layout`.
    case ffmpeg([Int32])
    /// CoreAudio `AudioChannelLabel`s, from the decoded sample buffer's channel layout.
    case coreAudio([UInt32])

    public var count: Int {
        switch self { case .ffmpeg(let a): return a.count; case .coreAudio(let a): return a.count }
    }
}

public struct AudioStatsResult: Codable, Equatable, Sendable {
    public enum Route: String, Codable, Sendable { case libav, avFoundation }

    public var scannerVersion: Int
    public var route: Route
    /// In the file's audio-track order: the order the Inspector lists them in.
    public var tracks: [TrackStats]
    public var scannedAt: Date

    public init(route: Route, tracks: [TrackStats], scannedAt: Date = Date(), scannerVersion: Int = AudioStats.scannerVersion) {
        self.scannerVersion = scannerVersion
        self.route = route
        self.tracks = tracks
        self.scannedAt = scannedAt
    }
}

/// How a scan is stopped and reported. Shared by both readers.
public enum AudioStatsScanError: Error, Equatable, Sendable {
    case canceled
    /// The file could not be opened or read as media. `code` is the reader's own (libav's AVERROR, or AVFoundation's).
    case open(code: Int)
    /// Reading stopped part-way.
    case read(code: Int)
    case noAudio
}
