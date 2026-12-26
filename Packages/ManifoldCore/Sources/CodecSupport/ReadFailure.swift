//
//  ReadFailure.swift — what the window says when a file's video reader fails (docs/BUGS.md, "a file that stops decoding
//  partway"). Two answers: this Mac can't decode the format, or the file couldn't be read past a point. The sound has the
//  second one only (`soundMessage`).
//
//  ── THE CODE ALONE NEVER SAYS "THIS MAC CAN'T" ─────────────────────────────────────────
//  The rule is `LiveDecodeFailure`'s: only VideoToolbox's own "no decoder for this format" codes mean that. −8969, which
//  H.264 4:2:2 gives where there is no hardware for it, is also the code for damaged data, and AVFoundation wraps either in
//  a general decode error (measured on damaged files: −11821 over −12137, for H.264, HEVC and ProRes alike). So for every
//  other code the question goes to `DecodeCapability.check`, which decodes a known-good picture of the same format.
//

import AVFoundation
import ColorimetryModel
import SPSColor

public enum ReadFailure: Equatable, Sendable {
    /// `format` is the file's, "H.264 4:2:2 10-bit", or nil when its parameter sets don't say.
    case macCannotDecode(format: String?)
    /// Damage, or a drive that stopped answering. `past` is the last good frame's position as the transport shows it, or nil
    /// when no frame was read.
    case unreadable(past: String?)

    /// `readFrames`: this reader gave at least one frame, which settles that this Mac can decode the file. `capability` is
    /// asked only when neither that nor the error does.
    public static func judge(readFrames: Bool, past: String?, error: Error?, format: SPSFormat?,
                             capability: () -> DecodeCapability) -> ReadFailure {
        if readFrames { return .unreadable(past: past) }
        if namesMissingDecoder(error) || capability() == .cannotDecode {
            return .macCannotDecode(format: format.map(formatName))
        }
        return .unreadable(past: past)
    }

    /// The error, or one under it, is a "no decoder for this format" code.
    static func namesMissingDecoder(_ error: Error?) -> Bool {
        chain(error).contains { e in
            if e.domain == AVFoundationErrorDomain { return e.code == AVError.Code.decoderNotFound.rawValue }
            return e.domain == NSOSStatusErrorDomain
                && LiveDecodeFailure(status: Int32(truncatingIfNeeded: e.code)) == .unsupportedFormat
        }
    }

    /// "AVFoundationErrorDomain -11821 / NSOSStatusErrorDomain -12137", for the log: codes only, since an error's own
    /// description can carry the file's path.
    public static func codes(_ error: Error?) -> String {
        let all = chain(error).map { "\($0.domain) \($0.code)" }
        return all.isEmpty ? "no error given" : all.joined(separator: " / ")
    }

    private static func chain(_ error: Error?) -> [NSError] {
        var out: [NSError] = []
        var next = error as NSError?
        while let e = next, out.count < 5 { out.append(e); next = e.userInfo[NSUnderlyingErrorKey] as? NSError }
        return out
    }

    /// The codec as `UnsupportedCodec`'s banners name it, then chroma and bit depth: "H.265 4:2:2 10-bit".
    public static func formatName(_ f: SPSFormat) -> String {
        "\(f.codec == .h264 ? "H.264" : "H.265") \(f.chromaName) \(max(f.bitDepthLuma, f.bitDepthChroma))-bit"
    }

    public var message: String {
        switch self {
        case .macCannotDecode(let format?): return "This file uses \(format), which this Mac can’t decode."
        case .macCannotDecode(nil): return "This Mac can’t decode this file’s video."
        case .unreadable(let past?):
            return "Manifold couldn’t read this file’s picture past \(past). The file may be damaged or incomplete there. "
                + "Later parts may still play."
        case .unreadable(nil):
            return "Manifold couldn’t read this file’s picture. The file may be damaged or incomplete."
        }
    }

    /// `message`, or nil when the file's Dolby Vision banner already gives the reason (`DolbyVisionConfig.bannerText`): no
    /// picture was read from a file whose base layer no standard decoder can show. A file that played up to a point and then
    /// stopped is damaged whatever its profile, and still says so.
    public func bannerMessage(dolbyVision: DolbyVisionConfig?) -> String? {
        if case .unreadable(past: _?) = self { return message }
        return dolbyVision?.bannerText == nil ? message : nil
    }

    /// The sound's reader stopped before the end; the picture carries on. `past`: where the sound ends, nil when none was read.
    public static func soundMessage(past: String?) -> String {
        guard let past else { return "Manifold couldn’t read this file’s sound. The file may be damaged or incomplete." }
        return "Manifold couldn’t read this file’s sound past \(past). The file may be damaged or incomplete there. "
            + "Later parts may still play."
    }

    /// The one banner slot, when the picture and the sound of a file both fail. Stopping within a second of each other is one
    /// fault (a truncated file), and the picture's message stands for both. Apart, both are said. nil: leave it as it is.
    /// `showing` is what the banner says now, nil once closed; `stop` and `otherStop` are where the two reads stopped.
    public static func banner(adding message: String, isPicture: Bool, stop: Double, otherStop: Double?, showing: String?) -> String? {
        if let otherStop, abs(stop - otherStop) < 1 { return isPicture ? message : nil }
        return showing.map { $0 + " " + message } ?? message
    }
}
