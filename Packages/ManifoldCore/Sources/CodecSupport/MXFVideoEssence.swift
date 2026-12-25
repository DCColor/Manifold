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

    /// Progressive, intra-only H.264, 4:2:2 10-bit, up to 4096×2160: what the plan's Stage 2 will play.
    case decodable(SPSFormat, SPSPicture)
    case refused(Refusal)

    public enum Refusal: Equatable, Sendable {
        case hevc8K
        case hevc
        case longGOP
        /// Not 4:2:2 10-bit.
        case format(SPSFormat)
        /// 4:2:2 10-bit, but larger than 4096×2160.
        case size(SPSPicture)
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
    /// `packet` (the first video packet) only for H.264 and HEVC, and `containerInterlaced` (the MXF's own statement) only
    /// when the stream doesn't settle it. nil: not H.264 or HEVC, or its parameter sets can't be read, and nothing changes.
    public static func read(codecName: String, codings: () -> [[UInt8]], extradata: [UInt8], packet: () -> [UInt8]?,
                            containerInterlaced: () -> Bool?) -> MXFVideoEssence? {
        switch codecName {
        case "h264":
            return packet().flatMap { h264(packet: $0, extradata: extradata, containerInterlaced: containerInterlaced) }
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
    private static func h264(packet: [UInt8], extradata: [UInt8], containerInterlaced: () -> Bool?) -> MXFVideoEssence? {
        func firstSPS(_ b: [UInt8]) -> ArraySlice<UInt8>? {
            BitstreamScan.annexBUnits(b).first { ($0.first ?? 0) & 0x9F == 7 }
        }
        let inStream = firstSPS(packet)
        guard let sps = inStream ?? firstSPS(extradata), let format = H264SPSColor.format(nal: sps),
              let picture = H264SPSColor.picture(nal: sps), let intra = H264SPSColor.isIntraOnly(nal: sps) else { return nil }
        guard intra else { return .refused(.longGOP) }
        guard format.chromaFormatIdc == 2, format.bitDepthLuma == 10, format.bitDepthChroma == 10 else { return .refused(.format(format)) }
        guard picture.width <= maximumWidth, picture.height <= maximumHeight else { return .refused(.size(picture)) }
        let scan = BitstreamScan.read(codec: .h264, configuration: [], packet: inStream == nil ? extradata + packet : packet)
        if scan?.interlaced ?? containerInterlaced() ?? false { return .refused(.interlaced) }
        return .decodable(format, picture)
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
        case .decodable(let f, let p):
            return "\(f.codec.rawValue) \(f.described), \(p.width)x\(p.height) (coded \(p.codedWidth)x\(p.codedHeight)), progressive"
        case .refused(.format(let f)): return "refused: \(f.codec.rawValue) \(f.described)"
        case .refused(.size(let p)): return "refused: H.264 \(p.width)x\(p.height)"
        case .refused(let r): return "refused: \(r)"
        }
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
