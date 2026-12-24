//
//  ChromaFormat.swift
//  ColorimetryModel
//
//  Native chroma, end to end (CLAUDE.md; docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, Stage 3b). The
//  chroma resolution a decoded buffer carries, what its source declared, how the DeckLink v210
//  output reduces it, and the chain readout's Chroma line. In the package so `swift test` reaches it;
//  the renderer and the readout only read it.
//

import CoreVideo

/// Chroma resolution relative to luma. Ordered: a 4:4:4 source carried as 4:2:0 has LOST chroma,
/// which is what the readout's "converted" wording keys on.
public enum ChromaSubsampling: Int, Comparable, Sendable, CaseIterable {
    case c420 = 0
    case c422 = 1
    case c444 = 2

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var label: String {
        switch self {
        case .c420: return "4:2:0"
        case .c422: return "4:2:2"
        case .c444: return "4:4:4"
        }
    }

    /// The chroma a CoreVideo format carries. nil for anything the renderer does not sample (packed,
    /// single-plane and 16-bit formats). Only the 10-bit biplanar family is listed: those are the
    /// formats whose samples sit in the shader's MSB-aligned 10-bit domain.
    public init?(pixelFormat pf: OSType) {
        switch pf {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: self = .c420
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange: self = .c422
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: self = .c444
        default: return nil
        }
    }

    /// The 8-bit carrier an 8-bit 4:2:0 FILE decodes to (`420v`, video range). VideoToolbox's `x420` output filters an
    /// 8-bit decode's chroma vertically ([1 6 1]/8, measured on H.264 and HEVC); at `420v` it is the decoder's own
    /// (docs/BUGS.md, *8-bit H.264 files lose vertical chroma detail in the decode*). The shader takes it ×4 exactly.
    public static let eightBitCarrier420: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    /// The chroma of a buffer the RENDERER samples: the 10-bit carriers (`init?(pixelFormat:)`) and the 8-bit
    /// `420v` (`eightBitCarrier420`). Kept apart from `init?(pixelFormat:)`, on which the live promotes decide whether
    /// a buffer still needs promoting to a 10-bit carrier, so streams are unchanged by it.
    public init?(sampledFormat pf: OSType) {
        if let carried = ChromaSubsampling(pixelFormat: pf) { self = carried; return }
        guard pf == Self.eightBitCarrier420 else { return nil }
        self = .c420
    }

    /// The sample depth of a format `init?(rendererFormat:)` accepts: 8 for `420v` and `420f`, 10 for the rest.
    public static func sampledBitDepth(_ pf: OSType) -> Int { pf == eightBitCarrier420 || pf == eightBitFullCarrier420 ? 8 : 10 }

    // MARK: Full-range H.264 / HEVC files and streams
    //
    // VideoToolbox converts an H.264 / HEVC picture to the range of the format it is ASKED for: a stream whose SPS says
    // full range, asked for `x420` / `x422` / `420v`, is delivered as 64…940, not as its stored codes (10-bit 4:2:2 is
    // even wrong within that: 512 → 576). Asked for the full-range twin, it delivers the stored codes exactly, 8- and
    // 10-bit (measured 2026-12-23, docs/BUGS.md, *Full-range H.264 and HEVC files open with wrong levels*).

    /// `420f`: what an 8-bit 4:2:0 file or stream whose SPS says full range decodes to (`420v`'s full-range twin).
    public static let eightBitFullCarrier420: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

    /// The full-range twin of a 4:2:0 or 4:2:2 decode format. Any other format is returned as it is: `x444` too, because
    /// full-range 4:4:4 is measured and open, not fixed (docs/BUGS.md).
    public static func fullRangeTwin(of pf: OSType) -> OSType {
        switch pf {
        case eightBitCarrier420: return eightBitFullCarrier420
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: return kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        default: return pf
        }
    }

    /// Whether a buffer is one of those twins: `420f`, `xf20`, `xf22`.
    public static func isFullRangeTwin(_ pf: OSType) -> Bool {
        pf == eightBitFullCarrier420 || pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || pf == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
    }

    /// Whether a decoder DELIVERED full-range codes: the twins, plus the formats VideoToolbox picks by itself for a
    /// full-range stream when a request is refused (`422f`, packed `pf20` / `pf22`; measured 2026-12-24) and their kin.
    public static func isFullRangeDelivery(_ pf: OSType) -> Bool {
        switch pf {
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8PlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
             pf20, pf22, pf44:
            return true
        default:
            return isFullRangeTwin(pf)
        }
    }

    /// The format a live promote writes for a delivered one: the carrier of its own chroma, at its own range. nil chroma
    /// (a format the table does not know) is carried at 4:2:0, as it always was. `at420`: WHEP's promote, which carries
    /// 4:2:0 only (docs/HEVC_WHEP_PLAN.md, Stage 3). 4:4:4 has no full-range twin yet, so it is written at video range.
    public static func livePromoteFormat(delivered pf: OSType, at420: Bool = false) -> OSType {
        let carrier = (at420 ? .c420 : ChromaSubsampling(deliveredFormat: pf) ?? .c420).carrierPixelFormat
        return isFullRangeDelivery(pf) ? fullRangeTwin(of: carrier) : carrier
    }

    /// The chroma of ANY buffer the renderer draws: `init?(sampledFormat:)`'s formats and `420f`, which only a full-range
    /// 8-bit source decodes to.
    public init?(rendererFormat pf: OSType) {
        if pf == Self.eightBitFullCarrier420 { self = .c420; return }
        self.init(sampledFormat: pf)
    }

    /// The 10-bit biplanar video-range format that carries this chroma: `x420`, `x422`, `x444` — the renderer's sample
    /// domain. A limited-range stream's stored codes; NOT a full-range one's (above). The shader does any expansion.
    public var carrierPixelFormat: OSType {
        switch self {
        case .c420: return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case .c422: return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        case .c444: return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        }
    }

    /// An SPS's `chroma_format_idc` (H.264 and HEVC agree): 1 4:2:0, 2 4:2:2, 3 4:4:4. nil for 0
    /// (monochrome: no chroma planes, and no format of ours names it) and anything else.
    public init?(chromaFormatIdc idc: Int) {
        switch idc {
        case 1: self = .c420
        case 2: self = .c422
        case 3: self = .c444
        default: return nil
        }
    }

    /// The chroma ANY YCbCr format carries — 8-bit, 10-bit, biplanar, packed, either range — for the
    /// live promote, which keeps the chroma a decoder delivered and changes only the layout and depth
    /// (Stage 3b S3). nil for a format whose chroma this table does not know.
    public init?(deliveredFormat pf: OSType) {
        if let carried = ChromaSubsampling(pixelFormat: pf) { self = carried; return }
        switch pf {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,             // 420v
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,              // 420f
             kCVPixelFormatType_420YpCbCr8Planar,                         // y420
             kCVPixelFormatType_420YpCbCr8PlanarFullRange,                // f420
             Self.p420, Self.pf20:
            self = .c420
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,             // 422v
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,              // 422f
             kCVPixelFormatType_422YpCbCr8,                               // 2vuy
             kCVPixelFormatType_422YpCbCr8_yuvs,                          // yuvs
             kCVPixelFormatType_422YpCbCr10,                              // v210
             Self.p422, Self.pf22,                                        // VT's native 10-bit 4:2:2
             kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange:            // sv22
            self = .c422
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,             // 444v
             kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,              // 444f
             kCVPixelFormatType_444YpCbCr10,                              // v410
             Self.p444, Self.pf44,
             kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:            // sv44
            self = .c444
        default:
            return nil
        }
    }

    /// VideoToolbox's native 10-bit hardware output: PACKED biplanar 4:2:0 / 4:2:2 / 4:4:4, which Metal
    /// cannot sample as r16/rg16 (audit). CoreVideo's header names no constant for them.
    static let p420: OSType = 0x7034_3230   // 'p420'
    static let p422: OSType = 0x7034_3232   // 'p422'
    static let p444: OSType = 0x7034_3434   // 'p444'
    /// The same, for a full-range stream (`pf20` and `pf22` measured 2026-12-24; `pf44` by the pattern).
    static let pf20: OSType = 0x7066_3230   // 'pf20'
    static let pf22: OSType = 0x7066_3232   // 'pf22'
    static let pf44: OSType = 0x7066_3434   // 'pf44'

    /// What a live decoder asks VideoToolbox for (Stage 3b S3/S4): the SPS's own chroma, in its 10-bit
    /// biplanar carrier. `x420` when there is no SPS chroma to go by (none yet, unreadable, or 4:0:0) —
    /// which is what every live decode requested before S3. `force420` is the DEBUG switch
    /// (`MANIFOLD_FORCE_CHROMA_420`).
    ///
    /// `eightBit`: the SPS says 8 bits and the stream is one this rule covers (H.264; the decoder decides). An 8-bit
    /// 4:2:0 SPS asks for `420v` (`eightBitCarrier420`), as an 8-bit 4:2:0 file does: VideoToolbox's `x420` delivery
    /// filters 8-bit chroma vertically by [1 6 1]/8, and so does the promote's 420v → x420 transfer (measured;
    /// docs/BUGS.md, *8-bit H.264 / HEVC streams lose vertical chroma detail in the decode*). Forcing 4:2:0 changes
    /// nothing for a 4:2:0 stream, as for a file.
    ///
    /// `fullRange`: the SPS's `video_full_range_flag`. VideoToolbox converts to the range of the format asked for, so a
    /// full-range stream is asked for at full range (`fullRangeTwin(of:)`, as a file is) and arrives as its stored codes.
    /// The transport reads the range IN USE off what was delivered, so the request and the shader cannot disagree.
    public static func liveDecodeRequest(chromaFormatIdc idc: Int?, eightBit: Bool = false, fullRange: Bool = false,
                                         force420: Bool) -> OSType {
        let limited: OSType
        if eightBit, idc == 1 {
            limited = eightBitCarrier420
        } else if !force420, let idc, let chroma = ChromaSubsampling(chromaFormatIdc: idc) {
            limited = chroma.carrierPixelFormat
        } else {
            limited = ChromaSubsampling.c420.carrierPixelFormat
        }
        return fullRange ? fullRangeTwin(of: limited) : limited
    }

    /// What a live decoder asks for, in order, when the session will not start at `liveDecodeRequest`'s answer:
    /// `420v` falls back to `x420` (what every 8-bit stream got before), then VideoToolbox's native format (nil),
    /// which the transport's promote converts. Every other request goes straight to native, as it always did. The range
    /// never changes on the way down: `420f` falls back to `xf20`.
    public static func liveDecodeAttempts(_ preferred: OSType) -> [OSType?] {
        switch preferred {
        case eightBitCarrier420:     return [preferred, c420.carrierPixelFormat, nil]
        case eightBitFullCarrier420: return [preferred, fullRangeTwin(of: c420.carrierPixelFormat), nil]
        default:                     return [preferred, nil]
        }
    }

    /// The 8-bit fallback: the decoder asked for `420v` (or `420f`) and handed over something else, so the picture carries
    /// VideoToolbox's vertically filtered chroma. nil when nothing was lost. The words go in the stream's banner.
    public static func liveEightBitFallback(requested: OSType, delivered: OSType) -> String? {
        guard requested == eightBitCarrier420 || requested == eightBitFullCarrier420, delivered != requested else { return nil }
        let tenBit = requested == eightBitCarrier420 ? "x420" : "xf20"
        let reason = "VideoToolbox delivered \(ChromaReadout.fourCC(delivered)) instead of "
            + "\(ChromaReadout.fourCC(requested)); decoded at \(tenBit), which softens vertical color detail"
        return "This stream’s 8-bit color could not be decoded exactly (\(reason)). "
            + "The picture, scopes, SDI output and frame export carry slightly softer vertical color detail."
    }
}

/// What a source has said about its chroma. Three states, for the same reason colour has its
/// provenance tiers: "the source said nothing" and "we could not tell" are different statements,
/// and neither may be shown as a fact.
public enum SourceChroma: Equatable, Sendable {
    /// No source has stated its chroma (S1: files and SRT, until S2/S3 resolve it).
    case notStated
    /// The source was looked at and its chroma could not be determined (D8: unknown AVF codecs).
    case unknown
    /// The source's own chroma.
    case declared(ChromaSubsampling)
}

/// How the DeckLink v210 output (4:2:2) takes chroma from the offscreen. Raw values are the
/// `chromaMode` uniform of `rgbToV210` in PassthroughShader.metal.
///
/// ⚠️ THE MODE FOLLOWS THE BUFFER THAT WAS RENDERED, NOT THE FILE. The offscreen is RGB, so the
/// kernel cannot see how much chroma the picture had; the renderer records it per ring slot.
public enum V210ChromaMode: UInt32, Sendable {
    /// Today's pair average of pixels 2k and 2k+1. For 4:2:0, and for anything not 4:2:2 / 4:4:4,
    /// so the 4:2:0 wire is byte-for-byte what it was (the 4:2:0 siting stage is separate, D4).
    case pairAverage = 0
    /// 4:2:2 source: the even pixel's own chroma. With the shader's cosited upsample that pixel
    /// holds chroma sample k exactly, so nothing is reduced: the wire carries the source's chroma.
    case cosited = 1
    /// 4:4:4 source: the one reduction, with a proper filter. D3's 7-tap cosited halfband,
    /// [−1, 0, 9, 16, 9, 0, −1] / 32, centred on the even pixel.
    case halfband = 2

    public init(carrying chroma: ChromaSubsampling?) {
        switch chroma {
        case .c422?: self = .cosited
        case .c444?: self = .halfband
        default:     self = .pairAverage
        }
    }

    /// D3's taps, offset −3…+3. Restated in the kernel; the test pins the two properties that make
    /// it a halfband: unity DC gain, and zero response at Nyquist (a one-pixel chroma alternation
    /// reduces to its mean instead of aliasing onto the wire).
    public static let halfbandTaps: [Int] = [-1, 0, 9, 16, 9, 0, -1]
    public static let halfbandDivisor = 32
}

/// The chain readout's Chroma line.
public enum ChromaReadout {

    /// - Parameters:
    ///   - carried: the pixel format of the last buffer the renderer drew; nil before the first. Its depth is the
    ///     carrier's: an 8-bit source in `x420` reads 10-bit, in `420v` 8-bit.
    ///   - source: what the source declared.
    ///   - reason: why the carried chroma is lower than the source's, when a path said so.
    ///   - note: a fact about the decode that is not a chroma loss, appended as " · note" — today only
    ///     "software decode" (SRT, Stage 3b S3: VideoToolbox's session reports no hardware decoder).
    public static func text(carried: OSType?, source: SourceChroma, reason: String?,
                            note: String? = nil) -> String {
        guard let carried else { return "no picture" }
        guard let chroma = ChromaSubsampling(rendererFormat: carried) else {
            return "\(fourCC(carried)) — not a format the renderer samples" + (note.map { " · \($0)" } ?? "")
        }
        let head = "\(chroma.label) \(ChromaSubsampling.sampledBitDepth(carried))-bit (\(fourCC(carried)))"
        let tail = (chroma == .c444 ? " · SDI output: reduced once to 4:2:2, filtered (v210, halfband)" : "")
            + (note.map { " · \($0)" } ?? "")
        switch source {
        case .notStated:
            return head + " — source chroma not stated" + tail
        case .unknown:
            return head + " — source chroma unknown" + tail
        case .declared(let declared) where declared == chroma:
            return head + " — native" + tail
        case .declared(let declared) where declared > chroma:
            // NEVER SILENT: a loss is stated with its reason, or as a conversion with none given.
            return head + " — \(declared.label) source, " + (reason ?? "converted at decode") + tail
        case .declared(let declared):
            return head + " — from a \(declared.label) source (upsampled at decode)" + tail
        }
    }

    public static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(bytes: bytes.map { (32..<127).contains($0) ? $0 : UInt8(ascii: "?") },
                      encoding: .ascii) ?? "????"
    }
}
