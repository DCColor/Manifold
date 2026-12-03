//
//  OpenFailure.swift — what the window says when a file committed and then could not be opened for any reason other
//  than a missing decoder (that one is `UnsupportedCodec`). A standing error, never a silent black window (2026-12-03).
//
//  The sentence is always "Manifold couldn’t open this file.", then the reason in plain words when libav's error code
//  maps to one, then a next step when there is one. A code with no plain meaning gets the sentence and the diagnostics
//  step only: libav's own strings ("Invalid data found when processing input") are not words a person can act on.
//

import Foundation

public enum OpenFailure {

    public enum Reason: Equatable, Sendable {
        case missing            // ENOENT: the file is not where it was opened from
        case noPermission       // EACCES / EPERM
        case readError          // EIO
        case damaged            // AVERROR_INVALIDDATA, AVERROR_EOF: not a whole media file
        case noVideo            // opened, but no video stream
        case videoNotPrepared   // a decoder exists but would not start
        case unknown
    }

    // libav's codes, as `avformat_open_input` / `avformat_find_stream_info` return them. AVERROR(e) is -e; the two tags
    // are FFERRTAG values, read from the vendored n8.1 headers (2026-12-03): INVALIDDATA 'INDA', EOF 'EOF '.
    static let averrorInvalidData: Int32 = -1_094_995_529
    static let averrorEOF: Int32 = -541_478_725

    /// The reason for a libav open or stream-info failure code; `.unknown` for nil or a code with no plain meaning.
    public static func reason(libavCode code: Int32?) -> Reason {
        switch code {
        case -2: return .missing                         // AVERROR(ENOENT)
        case -13, -1: return .noPermission               // AVERROR(EACCES), AVERROR(EPERM)
        case -5: return .readError                       // AVERROR(EIO)
        case averrorInvalidData, averrorEOF: return .damaged
        default: return .unknown
        }
    }

    public static let opening = "Manifold couldn’t open this file."

    /// The banner: the sentence, the reason, the next step.
    public static func message(_ reason: Reason) -> String {
        let diagnostics = "If this keeps happening, choose Help ▸ Export Diagnostics… and send that file to support."
        switch reason {
        case .missing:
            return "\(opening) It isn’t where it was opened from. Check that its drive is connected, then open it again."
        case .noPermission:
            return "\(opening) Manifold isn’t allowed to read it. Check its permissions in the Finder’s Get Info window, then open it again."
        case .readError:
            return "\(opening) The drive reported a read error. Check the drive, then open the file again."
        case .damaged:
            return "\(opening) It looks damaged or incomplete. If it’s still being copied or rendered, open it again when that’s finished."
        case .noVideo:
            return "\(opening) It has no video Manifold can find."
        case .videoNotPrepared:
            return "\(opening) Its video couldn’t be prepared for playback. \(diagnostics)"
        case .unknown:
            return "\(opening) \(diagnostics)"
        }
    }
}
