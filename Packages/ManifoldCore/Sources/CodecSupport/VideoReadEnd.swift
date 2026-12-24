//
//  VideoReadEnd.swift — why a file's reader stopped giving frames or sound (docs/BUGS.md, "a file that stops decoding
//  partway"): an `AVAssetReader`, picture or sound, or a libav pump.
//
//  `copyNextSampleBuffer()` returns nil at the end of the file, after a cancel, and when the reader fails. Until this
//  existed the video pump took all three as the end of the file, so a damaged file froze with no banner and no log line.
//

import AVFoundation

public enum VideoReadEnd: Equatable, Sendable {
    /// Every frame was read. Also the answer for a status that states nothing (`.reading`, `.unknown`): never a failure.
    case endOfFile
    /// A seek, a new file or a close cancelled the reader. Not a fault.
    case cancelled
    /// The reader gave up: `reader.error` says why.
    case failed

    public init(_ status: AVAssetReader.Status) {
        switch status {
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        default: self = .endOfFile
        }
    }

    /// AVERROR_EOF (a macro Swift doesn't import).
    public static let libavEOF: Int32 = -541_478_725

    /// How far short of its declared end a file may stop and still count as read to the end. Some files declare slightly
    /// more than they hold, and a healthy file must never be called damaged. Two frames, for very low frame rates.
    public static func tolerance(frameDuration: Double) -> Double { max(0.5, 2 * frameDuration) }

    /// A libav read that ended with `libavCode` having reached `reached` seconds. libav reports a truncated file as a clean
    /// end of file, so the position decides when the file declares its end; the code decides only when it doesn't.
    public init(libavCode: Int32, reached: Double, declaredEnd: Double?, frameDuration: Double) {
        if let declaredEnd {
            self = declaredEnd - reached > Self.tolerance(frameDuration: frameDuration) ? .failed : .endOfFile
        } else {
            self = libavCode == Self.libavEOF ? .endOfFile : .failed
        }
    }
}
