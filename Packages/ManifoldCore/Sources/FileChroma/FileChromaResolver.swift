//
//  FileChromaResolver.swift
//  FileChroma
//
//  Native chroma for FILES (CLAUDE.md; docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, Stage 3b S2): what a
//  file's chroma is, and the CoreVideo format that carries it. ONE answer per file, computed once at
//  load and handed to the scrub producer AND the playback source, so the two decode the same format
//  by construction (the "scrub frame = playback frame" property; docs/BUGS.md, the x420 TWO LOSSES
//  note). A leaf target so `swift test` reaches the tables and the box walks; ManifoldCore does the
//  CoreMedia and libav reads and calls in here.
//

import CoreVideo
import ColorimetryModel
import SPSColor

/// The resolver's answer for one file.
public struct ResolvedChroma: Equatable, Sendable {
    /// What both decoders are asked for: `x420`, `x422` or `x444` (10-bit biplanar, video range), or `420v` for an
    /// 8-bit 4:2:0 file (`ChromaSubsampling.eightBitCarrier420`: VideoToolbox's `x420` filters its chroma). An H.264 or
    /// HEVC file whose STREAM says full range gets the full-range twin instead (`xf20`, `xf22`, `420f`;
    /// `FileChromaResolver.decodesFullRange`). Either way the decoder then hands over the stored codes, unclipped, and
    /// the shader does any range expansion. ⚠️ A video-range request alone does NOT mean stored codes: VideoToolbox
    /// converts a full-range H.264 / HEVC stream to 64…940 for it. ProRes is delivered as stored whatever it is flagged.
    public let pixelFormat: OSType
    /// What the file is. `.unknown` for a codec with no table (D8), never a guess.
    public let source: SourceChroma
    /// Why `pixelFormat` carries less than `source`, when it does. nil when native.
    public let reason: String?
    /// What the answer was read from, for the log: "ProRes apch", "avcC SPS chroma_format_idc 2",
    /// "libav yuv422p10le".
    public let basis: String
    /// The file's SPS says 8 bits on both planes, so its AVFoundation frames are flagged for the shader's
    /// exact ×4 (`SourceBitDepth`). False for every file whose bit depth is not KNOWN to be 8, and for
    /// libav files, whose widening (sws) is already ×4.
    public let eightBitSource: Bool

    public init(pixelFormat: OSType, source: SourceChroma, reason: String?, basis: String,
                eightBitSource: Bool = false) {
        self.pixelFormat = pixelFormat
        self.source = source
        self.reason = reason
        self.basis = basis
        self.eightBitSource = eightBitSource
    }

    /// Before any file, and for a file whose format could not be read at all.
    public static let undetermined = ResolvedChroma(
        pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, source: .notStated,
        reason: nil, basis: "no file")

    /// The `[CHROMA-FILE]` log line.
    public var logLine: String {
        let carried = ChromaSubsampling(rendererFormat: pixelFormat)?.label ?? "?"
        let src: String
        switch source {
        case .notStated: src = "not stated"
        case .unknown: src = "unknown"
        case .declared(let c): src = c.label
        }
        return "[CHROMA-FILE] source \(src) (\(basis)) → \(ChromaReadout.fourCC(pixelFormat)) \(carried)"
            + (reason.map { " — \($0)" } ?? "")
            + (ChromaSubsampling.isFullRangeTwin(pixelFormat) ? " · full-range stream" : "")
            + (eightBitSource ? " · 8-bit source (exact ×4)" : "")
    }

    // MARK: The fallback

    /// The last format to try for this file: 10-bit 4:2:0 in the range it is decoded at. `xf20`, never `x420`, for a
    /// full-range stream: at `x420` VideoToolbox would convert it to 64…940 and the shader would still read it as full.
    public var fallbackPixelFormat: OSType {
        ChromaSubsampling.isFullRangeTwin(pixelFormat) ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                                                       : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }

    /// Whether there is anything left to fall back to: a reader that fails at the last format failed for another reason.
    public var canFallBack: Bool { pixelFormat != fallbackPixelFormat }

    /// What this file is carried as once the decoder has not delivered `requested` (`delivered` nil: it would not start).
    /// nil when `requested` is not this answer's format (another fallback already ran) or there is nothing left to try.
    public func fallback(requested: OSType, delivered: OSType?) -> ResolvedChroma? {
        guard pixelFormat == requested, canFallBack else { return nil }
        let eightBit420 = requested == ChromaSubsampling.eightBitCarrier420
            || requested == ChromaSubsampling.eightBitFullCarrier420
        let outcome = eightBit420
            ? "decoded at \(ChromaReadout.fourCC(fallbackPixelFormat)), which softens vertical color detail"
            : "converted to 4:2:0"
        let why = delivered.map {
            "the decoder delivered \(ChromaReadout.fourCC($0)) instead of \(ChromaReadout.fourCC(requested)); " + outcome
        } ?? "the decoder would not start at \(ChromaReadout.fourCC(requested)); \(outcome)"
        return ResolvedChroma(pixelFormat: fallbackPixelFormat, source: source, reason: why,
                              basis: basis + ", fallback", eightBitSource: eightBitSource)
    }
}

public enum FileChromaResolver {

    /// The 10-bit biplanar video-range format for a chroma resolution.
    public static func pixelFormat(for chroma: ChromaSubsampling) -> OSType {
        switch chroma {
        case .c420: return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case .c422: return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        case .c444: return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        }
    }

    /// The decision, from what the file is. Unknown carries 4:2:0 (D8): it is what every file got
    /// before S2, so a codec with no table behaves exactly as it did. `force420` is the DEBUG switch
    /// (`MANIFOLD_FORCE_CHROMA_420`), pushed in from the app with its reason. `fullRange`: `decodesFullRange`'s answer.
    public static func resolve(_ source: SourceChroma, basis: String,
                               force420: Bool, forceReason: String,
                               eightBitSource: Bool = false, fullRange: Bool = false) -> ResolvedChroma {
        func ranged(_ pf: OSType) -> OSType { fullRange ? ChromaSubsampling.fullRangeTwin(of: pf) : pf }
        guard case .declared(let chroma) = source else {
            return ResolvedChroma(pixelFormat: ranged(pixelFormat(for: .c420)), source: source,
                                  reason: nil, basis: basis, eightBitSource: eightBitSource)
        }
        if force420, chroma > .c420 {
            return ResolvedChroma(pixelFormat: ranged(pixelFormat(for: .c420)), source: source,
                                  reason: forceReason, basis: basis, eightBitSource: eightBitSource)
        }
        return ResolvedChroma(pixelFormat: ranged(carrier(for: chroma, eightBitSource: eightBitSource)), source: source,
                              reason: nil, basis: basis, eightBitSource: eightBitSource)
    }

    /// Whether a file is decoded at full range: H.264 or HEVC, its SPS says `video_full_range_flag` 1, and it is not
    /// 4:4:4 (measured to need `xf44`, left open: docs/BUGS.md).
    ///
    /// ⚠️ THE STREAM'S FLAG, NOT THE CONTAINER'S. VideoToolbox converts by the SPS and ignores the `colr` box (measured with
    /// the two set against each other, both ways). CoreMedia's `FullRangeVideo` prefers the box, so asking by it would ask
    /// for `xf22` on a limited stream in a box that says full, and get codes that are neither. So when this is true the
    /// file's range IS full whatever the box says (`MediaInspector.sourceColorRange`), and the picture, the Inspector and
    /// the request agree; when it is false, nothing changes from before.
    public static func decodesFullRange(codecType: FourCharCode, atoms: [String: [UInt8]]) -> Bool {
        let sps: SPSColor?
        switch fourCCName(codecType) {
        case "avc1", "avc3": sps = atoms["avcC"].flatMap { h264SPS(avcC: $0) }.map { H264SPSColor.parse(nal: $0) }
        case "hvc1", "hev1": sps = atoms["hvcC"].flatMap { BitstreamColorCheck.hevcSPS(hvcC: $0) }
                                                .map { HEVCSPSColor.parse(nal: $0) }
        default:             sps = nil
        }
        return sps?.videoFullRangeFlag == true
            && declared(codecType: codecType, atoms: atoms).source != .declared(.c444)
    }

    /// The format a file of KNOWN chroma is decoded to. An 8-bit 4:2:0 file (its SPS says 8 bits) is decoded to
    /// `420v`: VideoToolbox's `x420` delivery of an 8-bit decode filters chroma vertically by [1 6 1]/8, and `420v`
    /// is the decoder's chroma exactly (measured on H.264 and HEVC, playback reader and scrub output alike; docs/BUGS.md,
    /// *8-bit H.264 files lose vertical chroma detail in the decode*). Every other file keeps its 10-bit carrier.
    public static func carrier(for chroma: ChromaSubsampling, eightBitSource: Bool) -> OSType {
        chroma == .c420 && eightBitSource ? ChromaSubsampling.eightBitCarrier420 : pixelFormat(for: chroma)
    }

    // MARK: - AVFoundation files: the codec type, and the SPS in avcC / hvcC

    /// What a file's codec type says, with the parameter-set atoms where the codec keeps its chroma
    /// in them. `atoms` is the format description's `SampleDescriptionExtensionAtoms`.
    public static func declared(codecType: FourCharCode, atoms: [String: [UInt8]])
        -> (source: SourceChroma, basis: String) {
        let name = fourCCName(codecType)
        if let proRes = proResChroma[name] {
            return (proRes.map { .declared($0) } ?? .unknown, "ProRes \(name)")
        }
        switch name {
        case "avc1", "avc3":
            guard let avcC = atoms["avcC"], let idc = h264ChromaFormatIdc(avcC: avcC) else {
                return (.unknown, "\(name), no readable SPS in avcC")
            }
            return (chroma(idc: idc), "avcC SPS chroma_format_idc \(idc)")
        case "hvc1", "hev1":
            guard let hvcC = atoms["hvcC"], let idc = hevcChromaFormatIdc(hvcC: hvcC) else {
                return (.unknown, "\(name), no readable SPS in hvcC")
            }
            return (chroma(idc: idc), "hvcC SPS chroma_format_idc \(idc)")
        default:
            // D8: AVC-Intra, XDCAM HD422, DVCPRO HD, MPEG-4 Part 2… no table, so no claim.
            return (.unknown, "no chroma table for \(name)")
        }
    }

    /// ProRes by fourCC. The 422 family is 4:2:2 and the 4444 family 4:4:4 by definition of the codec;
    /// ProRes RAW is Bayer (no chroma planes at all), so it is unknown rather than a guess.
    static let proResChroma: [String: ChromaSubsampling?] = [
        "apco": .c422, "apcs": .c422, "apcn": .c422, "apch": .c422,
        "ap4h": .c444, "ap4x": .c444,
        "aprn": nil, "aprh": nil,
    ]

    /// `chroma_format_idc` → chroma. 0 is monochrome: no chroma to keep, and no format of ours that
    /// names it, so it is unknown (carried as 4:2:0, which is what it always was).
    static func chroma(idc: Int) -> SourceChroma {
        switch idc {
        case 1: return .declared(.c420)
        case 2: return .declared(.c422)
        case 3: return .declared(.c444)
        default: return .unknown
        }
    }

    // MARK: - AVFoundation files: the bit depth, from the same SPS

    /// Whether the file's SPS (in `avcC` / `hvcC`) says 8 bits on both planes. False for every other
    /// codec, and for an SPS that cannot be read that far: the flag is never a guess (`SourceBitDepth`).
    public static func eightBitSource(codecType: FourCharCode, atoms: [String: [UInt8]]) -> Bool {
        switch fourCCName(codecType) {
        case "avc1", "avc3":
            guard let avcC = atoms["avcC"], let format = h264Format(avcC: avcC) else { return false }
            return SourceBitDepth.isEightBit(luma: format.bitDepthLuma, chroma: format.bitDepthChroma)
        case "hvc1", "hev1":
            guard let hvcC = atoms["hvcC"], let format = hevcFormat(hvcC: hvcC) else { return false }
            return SourceBitDepth.isEightBit(luma: format.bitDepthLuma, chroma: format.bitDepthChroma)
        default:
            return false
        }
    }

    /// The first SPS in an `avcC` (ISO/IEC 14496-15 §5.3.3.1): version, profile, compatibility,
    /// level, lengthSizeMinusOne, then `numOfSequenceParameterSets` (low 5 bits), each a 16-bit
    /// length and the NAL.
    static func h264SPS(avcC: [UInt8]) -> ArraySlice<UInt8>? {
        guard avcC.count >= 8, avcC[0] == 1 else { return nil }
        let count = Int(avcC[5] & 0x1F)
        guard count > 0 else { return nil }
        let length = Int(avcC[6]) << 8 | Int(avcC[7])
        guard length > 0, 8 + length <= avcC.count else { return nil }
        return avcC[8..<(8 + length)]
    }

    public static func h264ChromaFormatIdc(avcC: [UInt8]) -> Int? {
        h264SPS(avcC: avcC).flatMap { H264SPSColor.chromaFormatIdc(nal: $0) }
    }

    public static func h264Format(avcC: [UInt8]) -> SPSFormat? {
        h264SPS(avcC: avcC).flatMap { H264SPSColor.format(nal: $0) }
    }

    public static func hevcChromaFormatIdc(hvcC: [UInt8]) -> Int? {
        hevcFormat(hvcC: hvcC)?.chromaFormatIdc
    }

    /// The first SPS (NAL type 33) in an `hvcC` (ISO/IEC 14496-15 §8.3.3.1): 22 bytes of
    /// configuration, `numOfArrays`, then per array a type byte, a 16-bit count, and per NAL a 16-bit
    /// length and the NAL.
    public static func hevcFormat(hvcC: [UInt8]) -> HEVCSPSFormat? {
        guard hvcC.count >= 23 else { return nil }
        var at = 23
        for _ in 0..<Int(hvcC[22]) {
            guard at + 3 <= hvcC.count else { return nil }
            let type = hvcC[at] & 0x3F
            let nalus = Int(hvcC[at + 1]) << 8 | Int(hvcC[at + 2])
            at += 3
            for _ in 0..<nalus {
                guard at + 2 <= hvcC.count else { return nil }
                let length = Int(hvcC[at]) << 8 | Int(hvcC[at + 1])
                at += 2
                guard at + length <= hvcC.count else { return nil }
                if type == 33, let format = HEVCSPSColor.format(nal: hvcC[at..<(at + length)]) {
                    return format
                }
                at += length
            }
        }
        return nil
    }

    // MARK: - libav files: the stream's pix_fmt

    /// From a libav pixel format's descriptor (`AVPixFmtDescriptor`): its chroma shifts and whether it
    /// is RGB. RGB (DNxHR 444's `gbrp1x`) has full-resolution colour: 4:4:4. A YUV format with fewer
    /// than three components (gray) is monochrome: unknown, like H.264's idc 0.
    public static func declared(pixFmtName name: String, log2ChromaW: Int, log2ChromaH: Int,
                                isRGB: Bool, components: Int) -> (source: SourceChroma, basis: String) {
        let basis = "libav \(name)"
        if isRGB { return (.declared(.c444), basis) }
        guard components >= 3 else { return (.unknown, basis) }
        switch (log2ChromaW, log2ChromaH) {
        case (0, 0): return (.declared(.c444), basis)
        case (1, 0): return (.declared(.c422), basis)
        case (1, 1): return (.declared(.c420), basis)
        default:     return (.unknown, basis)          // 4:1:1, 4:1:0: no format of ours names them
        }
    }

    static func fourCCName(_ code: FourCharCode) -> String {
        ChromaReadout.fourCC(code)
    }
}
