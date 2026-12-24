//
//  StreamRange.swift
//  ColorimetryModel
//
//  The range of ONE live stream frame's codes, carried on its buffer (docs/BUGS.md, *SRT and WHEP: a full-range
//  stream has wrong levels*). A stream can change range mid-stream, and the frames queued ahead of the
//  change were decoded at the old one, so the shader takes the range from the frame, as it takes the matrix from the
//  frame's tags. The renderer's range provider follows when the first new frame is due, for the readout.
//
//  ⚠️ STREAMS ONLY (SRT, WHEP). A FILE's buffer is never marked: its range is the engine's answer, which folds in the
//  user's Range override. Absent therefore means "ask the provider", and every route that does not mark is untouched.
//
//  A marked full-range frame uses H.273's chroma scale, not the app's Resolve default (`FullRangeChromaConvention`):
//  that default describes files Resolve wrote, and a live encoder writes what the standard says.
//

import CoreVideo

public enum StreamRange {

    /// The attachment's key. Not propagated, as `SourceBitDepth`'s is not: whoever makes a buffer states its range.
    public static let attachmentKey = "ManifoldStreamFullRange" as CFString

    /// State `buffer`'s range, both ways: a pooled buffer can carry a previous frame's answer.
    public static func mark(_ buffer: CVBuffer, fullRange: Bool) {
        CVBufferSetAttachment(buffer, attachmentKey, fullRange ? kCFBooleanTrue : kCFBooleanFalse, .shouldNotPropagate)
    }

    /// A stream frame's range; nil for a buffer no stream marked.
    public static func isFullRange(_ buffer: CVBuffer) -> Bool? {
        CVBufferCopyAttachment(buffer, attachmentKey, nil) as? Bool
    }
}
