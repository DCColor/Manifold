//
//  SPSPicture.swift
//  SPSColor
//
//  The size of the picture one SPS describes, its crop applied, and whether an H.264 SPS says every picture stands alone
//  (docs/XAVC_MXF_PLAN.md §4.1). For H.264 and HEVC in MXF, where FFmpeg's own size can be the coded one: it gives a
//  Sony HD clip 1088 lines, and the SPS crops them to 1080.
//

public struct SPSPicture: Equatable, Sendable {
    /// What a viewer sees: the coded size less the SPS's crop.
    public let width: Int
    public let height: Int
    /// The coded size, in whole macroblocks for H.264.
    public let codedWidth: Int
    public let codedHeight: Int

    public init(width: Int, height: Int, codedWidth: Int, codedHeight: Int) {
        self.width = width; self.height = height; self.codedWidth = codedWidth; self.codedHeight = codedHeight
    }

    /// `crop`: left, right, top, bottom, in units of `unitX` and `unitY` samples. nil when nothing would be left, or the
    /// size is past anything a file holds.
    init?(codedWidth: Int, codedHeight: Int, crop: [Int], unitX: Int, unitY: Int) {
        guard (1...65_536).contains(codedWidth), (1...65_536).contains(codedHeight),
              crop.count == 4, crop.allSatisfy({ (0...65_536).contains($0) }) else { return nil }
        let w = codedWidth - (crop[0] + crop[1]) * unitX, h = codedHeight - (crop[2] + crop[3]) * unitY
        guard w > 0, h > 0 else { return nil }
        self.init(width: w, height: h, codedWidth: codedWidth, codedHeight: codedHeight)
    }
}

extension H264SPSColor {

    /// One H.264 SPS NAL's picture size (same framing as `parse`); nil when it cannot be read through its crop.
    public static func picture<Bytes: Collection>(nal: Bytes) -> SPSPicture? where Bytes.Element == UInt8 {
        guard let s = shape(nal: nal) else { return nil }
        // §7.4.2.1.1: a frame of a stream that may code fields has two map units per macroblock row, and its crop counts
        // in pairs of lines. Separate colour planes, and monochrome, crop in single samples.
        let fields = s.frameMbsOnly ? 1 : 2
        let subsampled = s.separateColourPlane ? 0 : s.chromaFormatIdc
        return SPSPicture(codedWidth: s.widthInMbs * 16, codedHeight: s.heightInMapUnits * 16 * fields, crop: s.crop,
                          unitX: subsampled == 1 || subsampled == 2 ? 2 : 1, unitY: (subsampled == 1 ? 2 : 1) * fields)
    }

    /// Whether the SPS says every picture is intra coded: one of Annex A's Intra profiles, or no reference frames allowed.
    /// False means the stream may use other pictures. nil when it cannot be read.
    public static func isIntraOnly<Bytes: Collection>(nal: Bytes) -> Bool? where Bytes.Element == UInt8 {
        guard let s = shape(nal: nal) else { return nil }
        return s.profileIdc == 44 || (s.constraintSet3 && [110, 122, 244].contains(s.profileIdc)) || s.maxNumRefFrames == 0
    }

    /// Whether the SPS allows field coding (`frame_mbs_only_flag` 0), whatever each picture then is. nil when it cannot be read.
    public static func allowsFields<Bytes: Collection>(nal: Bytes) -> Bool? where Bytes.Element == UInt8 {
        shape(nal: nal).map { !$0.frameMbsOnly }
    }

    private static func shape<Bytes: Collection>(nal: Bytes) -> Shape? where Bytes.Element == UInt8 {
        guard nal.count >= 5, let header = nal.first, header & 0x80 == 0, header & 0x1F == 7,
              nal.count <= SPSColor.maximumSPSBytes else { return nil }
        var r = BitReader(rbsp: SPSColor.unescape(nal.dropFirst()))
        var s = Shape()
        let reach = readSPS(&r, &s).reach
        guard reach != .malformed, reach != .notAnSPS, s.widthInMbs <= 4096, s.heightInMapUnits <= 4096 else { return nil }
        return s
    }
}

extension HEVCSPSColor {

    /// One HEVC SPS NAL's picture size, its conformance window applied; nil when it cannot be read that far.
    public static func picture<Bytes: Collection>(nal: Bytes) -> SPSPicture? where Bytes.Element == UInt8 {
        guard format(nal: nal) != nil else { return nil }
        let w = walk(nal: nal).walk
        return SPSPicture(codedWidth: w.width, codedHeight: w.height, crop: w.confWin,
                          unitX: w.chromaFormatIdc == 1 || w.chromaFormatIdc == 2 ? 2 : 1,
                          unitY: w.chromaFormatIdc == 1 ? 2 : 1)
    }
}
