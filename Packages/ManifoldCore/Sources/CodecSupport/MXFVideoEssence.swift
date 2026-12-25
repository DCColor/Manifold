//
//  MXFVideoEssence.swift — H.264 and H.265 in MXF: what the file holds, decided once at open, and the banner for each kind
//  Manifold doesn't play (docs/XAVC_MXF_PLAN.md §3.1 and §6).
//
//  The vendored FFmpeg has no H.264 or HEVC decoder, so it names the codec and no more. The rest is in the first video
//  packet's parameter sets. FFmpeg's extradata is used only when the packet has none: for a file without an H.264 header
//  FFmpeg supplies a stock one, which says nothing about the file.
//
//  ProRes, DNx and every other codec get nil here, and keep the code they had.
//

import FileScan
import Foundation
import SPSColor

public enum MXFVideoEssence: Equatable, Sendable {

    /// Progressive, intra-only H.264, 4:2:2 10-bit, up to 4096×2160: played through VideoToolbox (`H264PacketDecoder`).
    case decodable(MXFH264)
    case refused(Refusal)

    public enum Refusal: Equatable, Sendable {
        case hevc8K
        case hevc
        case longGOP
        /// Not 4:2:2 10-bit.
        case format(SPSFormat)
        /// 4:2:2 10-bit, but larger than 4096×2160.
        case size(SPSPicture)
        /// The SPS allows fields. VideoToolbox refuses all of a 4:2:2 10-bit stream that does (−8969), progressive frames included
        /// (measured 2026-12-25), so the SPS decides, not each picture or the MXF.
        case interlaced

        /// The window's banner. All say "yet": H.264 and H.265 in MXF are planned (the wording rule in `UnsupportedCodec.message`).
        public var message: String {
            switch self {
            case .hevc8K: return "This file is 8K H.265 in MXF, which Manifold doesn’t play yet."
            case .hevc: return "This file uses H.265 in MXF, which Manifold doesn’t play yet."
            case .longGOP: return "This file uses long-GOP H.264 in MXF, which Manifold doesn’t play yet."
            case .format(let f): return "This file uses \(ReadFailure.formatName(f)) in MXF, which Manifold doesn’t play yet."
            case .size(let p): return "This file uses H.264 at \(p.width)×\(p.height) in MXF, which Manifold doesn’t play yet."
            case .interlaced: return "This file uses interlaced H.264 in MXF, which Manifold doesn’t play yet."
            }
        }
    }

    public static let maximumWidth = 4096, maximumHeight = 2160

    /// Sony's 8K XAVC Picture Essence Coding label (BURANO), which FFmpeg n8.1 does not name: its codec reads `none`.
    /// Compared without the version byte, as `MXFEssenceCoding` compares.
    public static let hevcLabel: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x0d,
                                            0x04, 0x01, 0x02, 0x02, 0x01, 0x45, 0x20, 0x01]

    /// `codecName` is FFmpeg's short name. `codings` (the header's labels) is asked only for a codec FFmpeg can't name,
    /// `packet` (the first video packet) only for H.264 and HEVC, and `camera` (Sony's labels and metadata) only for a file that
    /// plays. nil: not H.264 or HEVC, or its parameter sets can't be read, and nothing changes.
    public static func read(codecName: String, codings: () -> [[UInt8]], extradata: [UInt8], packet: () -> [UInt8]?,
                            camera: () -> MXFCameraColor) -> MXFVideoEssence? {
        switch codecName {
        case "h264":
            return packet().flatMap { h264(packet: $0, extradata: extradata, camera: camera) }
        case "hevc":
            return packet().flatMap { hevc(packet: $0, extradata: extradata) } ?? .refused(.hevc)
        case "none":
            guard codings().contains(where: { MXFEssenceCoding.equalIgnoringVersion($0, hevcLabel) }) else { return nil }
            // The label alone is not enough: the packet must hold an HEVC SPS.
            return packet().flatMap { hevc(packet: $0, extradata: []) }
        default:
            return nil
        }
    }

    /// In the plan's order; the first match wins.
    private static func h264(packet: [UInt8], extradata: [UInt8], camera: () -> MXFCameraColor) -> MXFVideoEssence? {
        // The packet's own sets, or FFmpeg's header when it has none.
        let own = MXFH264.Sets(annexB: packet), sets = own.sps.isEmpty ? MXFH264.Sets(annexB: extradata) : own
        guard let sps = sets.sps.first, let format = H264SPSColor.format(nal: sps), let picture = H264SPSColor.picture(nal: sps),
              let intra = H264SPSColor.isIntraOnly(nal: sps), let fields = H264SPSColor.allowsFields(nal: sps) else { return nil }
        guard intra else { return .refused(.longGOP) }
        guard format.chromaFormatIdc == 2, format.bitDepthLuma == 10, format.bitDepthChroma == 10 else { return .refused(.format(format)) }
        guard picture.width <= maximumWidth, picture.height <= maximumHeight else { return .refused(.size(picture)) }
        guard !fields else { return .refused(.interlaced) }
        guard !sets.pps.isEmpty else { return nil }
        return .decodable(MXFH264(sets: sets, setsAreTheStreams: !own.sps.isEmpty, format: format, picture: picture,
                                  color: H264SPSColor.parse(nal: sps), camera: camera()))
    }

    private static func hevc(packet: [UInt8], extradata: [UInt8]) -> MXFVideoEssence? {
        let units = BitstreamScan.annexBUnits(packet) + BitstreamScan.annexBUnits(extradata)
        guard let picture = units.lazy.filter({ $0.count >= 2 && ($0.first! >> 1) & 0x3F == 33 })
            .compactMap({ HEVCSPSColor.picture(nal: $0) }).first else { return nil }
        return .refused(picture.width >= 7680 ? .hevc8K : .hevc)
    }

    /// For the `[MXF-ESSENCE]` log line.
    public var logText: String {
        switch self {
        case .decodable(let h):
            let p = h.picture
            return "\(h.format.codec.rawValue) \(h.format.described), \(p.width)x\(p.height) (coded \(p.codedWidth)x\(p.codedHeight)), progressive, "
                + "stream range \(h.streamFullRange.map { $0 ? "full" : "limited" } ?? "not stated")"
                + (h.setsAreTheStreams ? "" : ", parameter sets from FFmpeg's stock header")
                + ", S-Log \(h.camera.isSLog ? "yes" : "no")"
        case .refused(.format(let f)): return "refused: \(f.codec.rawValue) \(f.described)"
        case .refused(.size(let p)): return "refused: H.264 \(p.width)x\(p.height)"
        case .refused(let r): return "refused: \(r)"
        }
    }
}

/// An H.264 MXF that plays: what the decoder is given, and what the file says about its picture.
public struct MXFH264: Equatable, Sendable {

    /// Parameter sets as NAL units, no start codes.
    public struct Sets: Equatable, Sendable {
        public var sps: [[UInt8]]
        public var pps: [[UInt8]]
        public init(sps: [[UInt8]], pps: [[UInt8]]) { self.sps = sps; self.pps = pps }
        init(annexB b: [UInt8]) {
            self = b.withUnsafeBytes { raw in Sets(H264Packet(raw), in: raw) }
        }
        public init(_ p: H264Packet, in bytes: UnsafeRawBufferPointer) {
            self.init(sps: p.sps.map { Array(bytes[$0]) }, pps: p.pps.map { Array(bytes[$0]) })
        }
    }

    public let sets: Sets
    /// False when the stream carries none and FFmpeg's stock header stands in: it decodes the picture, and says nothing about this file.
    public let setsAreTheStreams: Bool
    public let format: SPSFormat
    public let picture: SPSPicture
    let color: SPSColor
    public let camera: MXFCameraColor

    /// The flag in the SPS VideoToolbox is given, which is what it converts by: `xf22` when true, else `x422`, returns the stored codes.
    public var decoderFullRange: Bool { color.videoFullRangeFlag == true }
    /// What the stream says about its range; nil when it doesn't.
    public var streamFullRange: Bool? { setsAreTheStreams ? color.videoFullRangeFlag : nil }
    /// CICP from the stream, 2 (unspecified) where it says nothing.
    public var streamCodes: (primaries: Int, transfer: Int, matrix: Int) {
        guard setsAreTheStreams else { return (2, 2, 2) }
        return (color.primaries ?? 2, color.transfer ?? 2, color.matrix ?? 2)
    }

    /// Whether a later packet's SPS keeps the picture as it was opened. The decoder may then be rebuilt with it.
    public func accepts(sps: [UInt8]) -> Bool {
        H264SPSColor.format(nal: sps) == format && H264SPSColor.picture(nal: sps) == picture
            && H264SPSColor.allowsFields(nal: sps) == false
            && (H264SPSColor.parse(nal: sps).videoFullRangeFlag == true) == decoderFullRange
    }
}

extension DecodeCapability {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [(format: SPSFormat, answer: DecodeCapability)] = []

    /// `check`, asked once per format in a run of the app: a Mac's decoders don't change while it runs. `unknown` is not
    /// kept, so the next file asks again. Blocks for a decode: not for the main thread.
    public static func remembered(_ format: SPSFormat,
                                  check: (SPSFormat) -> DecodeCapability = { DecodeCapability.check($0) }) -> DecodeCapability {
        lock.lock()
        let known = answers.first { $0.format == format }?.answer
        lock.unlock()
        if let known { return known }
        let answer = check(format)
        if answer != .unknown { lock.lock(); answers.append((format, answer)); lock.unlock() }
        return answer
    }
}
