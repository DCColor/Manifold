//
//  VideoReadEnd.swift — why an `AVAssetReader` stopped giving frames (docs/BUGS.md, "a file that stops decoding partway").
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
}
