//
//  UnsupportedCodec.swift — what the window says when a file's video codec has no decoder in this build
//  (docs/J2K_IMF_DCP_AUDIT.md §1, Stage 0 "honest refusal").
//
//  Until 0.9.6 a JPEG 2000 MXF, or any file whose codec libav has no decoder for, opened to nothing: `beginLibavReading`
//  caught `LibavError.noDecoder` and only logged it. The window now shows this as a standing ERROR (it stays until closed
//  or another file is opened, naming decision D7), never a notice that hides on its own.
//
//  The name comes from libav's codec DESCRIPTOR table, which is compiled in whole even with `--disable-everything`
//  (`jpeg2000` is described though not decoded, audit §1), so every codec libav can demux has a name here.
//  A leaf target for the same linking reason as FileChroma: `swift test` cannot link ManifoldCore.
//

import Foundation

public enum UnsupportedCodec {

    /// libav's short name for JPEG 2000 (`avcodec_get_name(AV_CODEC_ID_JPEG2000)`).
    public static let jpeg2000 = "jpeg2000"

    /// Codecs Manifold plays in another container (AVFoundation decodes them in .mov and MP4), so the banner must not
    /// say Manifold doesn't play them: it names the container instead. Decoding them in MXF through VideoToolbox is
    /// planned (ROADMAP_IDEAS.md, Route B), hence "yet". An XAVC, AVC-Intra or AS-11 MXF lands here.
    public static let playedInOtherContainers: Set<String> = ["h264", "hevc"]

    /// The banner for a file whose video codec has no decoder. `name`: libav's short name (`jpeg2000`, `h264`);
    /// `longName`: its descriptor's long name (`JPEG 2000`, `H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10`), or nil;
    /// `container`: "MXF" for an MXF, else nil.
    ///
    /// THE WORDING RULE: name the codec as a person knows it; name the container too when Manifold plays that codec in
    /// another one; say "yet" only for what the roadmap plans (JPEG 2000, H.264/H.265 in MXF), never otherwise.
    public static func message(name: String, longName: String?, container: String? = nil) -> String {
        if name == jpeg2000 { return "This file uses JPEG 2000, which Manifold doesn’t play yet." }
        let codec = displayName(name: name, longName: longName)
        if container == "MXF", playedInOtherContainers.contains(name) {
            return "This file uses \(codec) in MXF, which Manifold doesn’t play yet."
        }
        return "This file uses \(codec), which Manifold doesn’t play."
    }

    /// A short name a person would recognize: the long name's first `/`-separated part without a trailing
    /// parenthetical ("H.264", "H.265", "MPEG-2 video"), else the short name in capitals, else "an unrecognized codec"
    /// (libav names an unknown id `none` or `unknown_codec`).
    public static func displayName(name: String, longName: String?) -> String {
        if var s = longName?.components(separatedBy: " / ").first?.trimmingCharacters(in: .whitespaces), !s.isEmpty {
            if s.hasSuffix(")"), let open = s.range(of: " (", options: .backwards) {
                s = String(s[..<open.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if !s.isEmpty { return s }
        }
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty || n == "none" || n == "unknown_codec" { return "an unrecognized codec" }
        return n.uppercased()
    }
}
