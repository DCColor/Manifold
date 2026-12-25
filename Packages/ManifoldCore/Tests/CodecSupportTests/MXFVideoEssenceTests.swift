import XCTest
import SPSColor
@testable import CodecSupport

/// H.264 and H.265 in MXF: what the first packet says, and the banner (docs/XAVC_MXF_PLAN.md §6). Packets are the parameter sets and the
/// first bytes of a slice from x264 and x265; no camera file's bytes are in the repository.
final class MXFVideoEssenceTests: XCTestCase {

    typealias E = MXFVideoEssence

    private func packet(_ units: String...) -> [UInt8] {
        units.flatMap { hex -> [UInt8] in
            [0, 0, 0, 1] + stride(from: 0, to: hex.count, by: 2).map { i in
                let a = hex.index(hex.startIndex, offsetBy: i)
                return UInt8(hex[a..<hex.index(a, offsetBy: 2)], radix: 16)!
            }
        }
    }
    private var hd: [UInt8] { packet("677a1028b6cb80f0044fc4e0220000030002000003006408", "68ee0f2c8b",
                                     "65888437d4d446411a4c3e88c52551303a006d0242a77970") }
    private var topFirst: [UInt8] { packet("677a1028b6cf01e0113f2c2000000300200000064280", "68fe008b2c8b", "0601013280",
                                           "658882083af6f7d4b7ccb2fb2a1ed881493e0a3e0d8b3deb") }
    private var bottomFirst: [UInt8] { packet("677a1028b6cf01e0113f2c2000000300200000064280", "68fe008b2c8b", "0601014280",
                                              "6588822c3af6f7d4b7ccb2fb2a1ed881493e0a3e0d8b3deb") }
    private var longGOP: [UInt8] { packet("677a001fb6cd9405005ba1000003000100000300300f183196", "68eae022cb22c0",
                                          "65888400ebfef7d4b7ccb2fb2a1ecb60ba8f7a29e265ce6a") }
    private var c420: [UInt8] { packet("676e101fa6cb80a00b742000000300200000060080", "68ee008b2c8b", "6588843afef7d4b7") }
    private var eightBit: [UInt8] { packet("677a101fbcb80a00b7420000030002000003006008", "68ee016cb22c", "6588843afef7d33f") }
    private var wide: [UInt8] { packet("677a103cb6cb80280021f42000000300200000060080", "68ee008b2c8b", "6588843afef7d4b7") }
    private var hevc8K: [UInt8] { packet("4201010408000003009d280000030000b4b00040020010e1365ba4a4c2f0168080000003008000000c84") }
    private var hevcHD: [UInt8] { packet("4201010408000003009d28000003000078b003c0801107c4b65ba4a4c2f0168080000003008000000c84") }

    private func read(_ name: String, _ packet: [UInt8]?, extradata: [UInt8] = [], codings: [[UInt8]] = [],
                      camera: MXFCameraColor = MXFCameraColor()) -> E? {
        E.read(codecName: name, codings: { codings }, extradata: extradata, packet: { packet }, camera: { camera })
    }
    private func h264(_ e: E?) -> MXFH264? { if case .decodable(let h)? = e { return h }; return nil }
    private func message(_ e: E?) -> String? { if case .refused(let r)? = e { return r.message }; return nil }

    func testProgressive422TenBitIntraIsDecodable() {
        guard let h = h264(read("h264", hd)) else { return XCTFail("not decodable") }
        XCTAssertEqual(ReadFailure.formatName(h.format), "H.264 4:2:2 10-bit")
        XCTAssertEqual([h.picture.width, h.picture.height], [1920, 1080])
        XCTAssertEqual([h.sets.sps.count, h.sets.pps.count], [1, 1])
        XCTAssertTrue(h.setsAreTheStreams)
    }

    func testEveryRefusalHasItsBanner() {
        XCTAssertEqual(message(read("h264", longGOP)), "This file uses long-GOP H.264 in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(message(read("h264", c420)), "This file uses H.264 4:2:0 10-bit in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(message(read("h264", eightBit)), "This file uses H.264 4:2:2 8-bit in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(message(read("h264", wide)), "This file uses H.264 at 5120×2160 in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(message(read("h264", topFirst)), "This file uses interlaced H.264 in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(read("h264", bottomFirst), .refused(.interlaced))
        XCTAssertEqual(message(read("hevc", hevc8K)), "This file is 8K H.265 in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(message(read("hevc", hevcHD)), UnsupportedCodec.message(
            name: "hevc", longName: "H.265 / HEVC (High Efficiency Video Coding)", container: "MXF"), "today's sentence")
    }

    /// Sony's 8K label gives FFmpeg's codec `none`. The label and an HEVC SPS together name it; either alone changes nothing.
    func testHEVCLabelNeedsTheStreamToAgree() {
        var otherVersion = E.hevcLabel; otherVersion[7] = 0x01
        XCTAssertEqual(read("none", hevc8K, codings: [E.hevcLabel]), .refused(.hevc8K))
        XCTAssertEqual(read("none", hevc8K, codings: [otherVersion]), .refused(.hevc8K))
        XCTAssertEqual(read("none", hevcHD, codings: [E.hevcLabel]), .refused(.hevc))
        XCTAssertNil(read("none", hd, codings: [E.hevcLabel]))
        XCTAssertNil(read("none", nil, codings: [E.hevcLabel]))
        XCTAssertNil(read("none", hevc8K, codings: [MXFEssenceCoding.sonyXOCN]))
        XCTAssertNil(MXFEssenceCoding.recognize(E.hevcLabel), "not camera raw")
    }

    /// VideoToolbox refuses every frame of a 4:2:2 10-bit stream whose SPS allows fields, so the SPS settles it with no slice read.
    func testAnSPSThatAllowsFieldsIsInterlaced() {
        XCTAssertEqual(read("h264", packet("677a1028b6cf01e0113f2c2000000300200000064280")), .refused(.interlaced))
    }

    /// FFmpeg's stock header decodes the picture and says nothing about the file.
    func testAStockHeaderSaysNothing() {
        guard let h = h264(read("h264", packet("6588843afef7d4b7"), extradata: hd)) else { return XCTFail("not decodable") }
        XCTAssertFalse(h.setsAreTheStreams)
        XCTAssertNil(h.streamFullRange)
        XCTAssertEqual([h.streamCodes.primaries, h.streamCodes.transfer, h.streamCodes.matrix], [2, 2, 2])
    }

    /// The camera's color is read only for a file that plays.
    func testCameraIsReadOnlyForAFileThatPlays() {
        for p in [topFirst, longGOP, c420, wide] {
            _ = E.read(codecName: "h264", codings: { [] }, extradata: [], packet: { p }, camera: { XCTFail("read"); return MXFCameraColor() })
        }
        XCTAssertEqual(h264(read("h264", hd, camera: MXFCameraColor(gamma: "s-log3-cine")))?.camera.isSLog, true)
    }

    func testOnlyTheSamePictureIsAcceptedLater() {
        guard let h = h264(read("h264", hd)) else { return XCTFail("not decodable") }
        func sps(_ p: [UInt8]) -> [UInt8] { p.withUnsafeBytes { b in Array(b[H264Packet(b).sps[0]]) } }
        XCTAssertTrue(h.accepts(sps: sps(hd)))
        for other in [topFirst, longGOP, c420, eightBit, wide] { XCTAssertFalse(h.accepts(sps: sps(other))) }
    }

    /// The packet's own parameter sets come before FFmpeg's stock ones, which are used only when it has none.
    func testParameterSetsComeFromThePacket() {
        XCTAssertEqual(read("h264", c420, extradata: hd), read("h264", c420))
        XCTAssertEqual(read("h264", packet("6588843afef7d4b7"), extradata: c420), read("h264", c420))
        XCTAssertNil(read("h264", packet("6588843afef7d4b7")))
        XCTAssertNil(read("h264", nil, extradata: hd))
        XCTAssertNil(read("h264", []))
        XCTAssertEqual(read("hevc", nil), .refused(.hevc))
    }

    /// ProRes, DNx and the rest leave at once: no label, packet or header is read.
    func testOtherCodecsReadNothing() {
        for name in ["prores", "dnxhd", "jpeg2000", "mpeg2video"] {
            XCTAssertNil(E.read(codecName: name, codings: { XCTFail(name); return [] }, extradata: [], packet: { XCTFail(name); return nil },
                                camera: { XCTFail(name); return MXFCameraColor() }))
        }
        // A camera-raw MXF: its label is read, its first frame is not.
        XCTAssertNil(E.read(codecName: "none", codings: { [MXFEssenceCoding.sonyXOCN] }, extradata: [],
                            packet: { XCTFail("read a raw frame"); return nil }, camera: { MXFCameraColor() }))
    }

    func testCapabilityIsAskedOncePerFormat() {
        // Formats nothing else asks about: the answers are kept for the whole run.
        func format(_ profile: Int) -> SPSFormat {
            SPSFormat(codec: .h264, profileIdc: profile, profileName: "test", chromaFormatIdc: 2, bitDepthLuma: 10, bitDepthChroma: 10)
        }
        var asked = 0
        func ask(_ p: Int, _ a: DecodeCapability) -> DecodeCapability { DecodeCapability.remembered(format(p)) { _ in asked += 1; return a } }
        XCTAssertEqual(ask(9001, .cannotDecode), .cannotDecode)
        XCTAssertEqual(ask(9001, .canDecode), .cannotDecode)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(ask(9002, .unknown), .unknown)
        XCTAssertEqual(ask(9002, .canDecode), .canDecode, "unknown is not kept")
        XCTAssertEqual(asked, 3)
        XCTAssertEqual(ReadFailure.macCannotDecode(format: ReadFailure.formatName(format(122))).message,
                       "This file uses H.264 4:2:2 10-bit, which this Mac can’t decode.")
    }
}
