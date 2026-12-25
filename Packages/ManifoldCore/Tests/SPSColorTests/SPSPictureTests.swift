import XCTest
@testable import SPSColor

/// The picture size and the intra rule (docs/XAVC_MXF_PLAN.md §4.1). SPS bytes from x264 and x265; the expected crop fields are FFmpeg's
/// `trace_headers` reading of the same bytes. No camera file's header is in the repository.
final class SPSPictureTests: XCTestCase {

    static func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { i in
            let a = hex.index(hex.startIndex, offsetBy: i)
            return UInt8(hex[a..<hex.index(a, offsetBy: 2)], radix: 16)!
        }
    }

    private func h264(_ hex: String) -> SPSPicture? { H264SPSColor.picture(nal: Self.bytes(hex)) }
    private func size(_ w: Int, _ h: Int, coded: (Int, Int)? = nil) -> SPSPicture {
        SPSPicture(width: w, height: h, codedWidth: coded?.0 ?? w, codedHeight: coded?.1 ?? h)
    }

    func testH264Sizes() {
        XCTAssertEqual(h264("677a1028b6cb80f0044fc4e0220000030002000003006408"), size(1920, 1080, coded: (1920, 1088)), "4:2:2: 8 lines")
        XCTAssertEqual(h264("67640028acd940780227e5c044000003000400000300c83c60c658"), size(1920, 1080, coded: (1920, 1088)),
                       "4:2:0: 4 pairs of lines")
        XCTAssertEqual(h264("677a1028b6cf01e0113f2c2000000300200000064280"), size(1920, 1080, coded: (1920, 1088)),
                       "interlaced 4:2:2: 34 map units of two rows, 4 pairs of lines")
        XCTAssertEqual(h264("677a103cb6cb80280021f42000000300200000060080"), size(5120, 2160))
        XCTAssertEqual(h264("676e101fa6cb80a00b742000000300200000060080"), size(1280, 720))
    }

    func testHEVCSizes() {
        let hd = Self.bytes("4201010408000003009d28000003000078b003c0801107c4b65ba4a4c2f0168080000003008000000c84")
        let eightK = Self.bytes("4201010408000003009d280000030000b4b00040020010e1365ba4a4c2f0168080000003008000000c84")
        XCTAssertEqual(HEVCSPSColor.picture(nal: hd), size(1920, 1080, coded: (1920, 1088)))
        XCTAssertEqual(HEVCSPSColor.picture(nal: eightK), size(8192, 4320))
    }

    func testIntraOnly() {
        XCTAssertEqual(H264SPSColor.isIntraOnly(nal: Self.bytes("677a1028b6cb80f0044fc4e0220000030002000003006408")), true)
        XCTAssertEqual(H264SPSColor.isIntraOnly(nal: Self.bytes("677a001fb6cd9405005ba1000003000100000300300f183196")), false, "long GOP")
        XCTAssertEqual(H264SPSColor.isIntraOnly(nal: Self.bytes("67640028acd940780227e5c044000003000400000300c83c60c658")), false)
        // The Intra profile flag cleared: no reference frames allowed still means intra.
        XCTAssertEqual(H264SPSColor.isIntraOnly(nal: Self.bytes("677a0028b6cb80f0044fc4e0220000030002000003006408")), true)
    }

    /// Cut short or not an SPS: nil, never a size.
    func testUnreadable() {
        let sps = Self.bytes("677a1028b6cb80f0044fc4e0220000030002000003006408")
        for n in 0..<10 { XCTAssertNil(H264SPSColor.picture(nal: Array(sps.prefix(n))), "\(n) bytes") }
        XCTAssertNil(H264SPSColor.picture(nal: Self.bytes("68ee0f2c8b")))
        XCTAssertNil(H264SPSColor.isIntraOnly(nal: Self.bytes("68ee0f2c8b")))
        XCTAssertNil(HEVCSPSColor.picture(nal: sps))
        XCTAssertNil(SPSPicture(codedWidth: 16, codedHeight: 16, crop: [8, 8, 0, 0], unitX: 1, unitY: 1), "nothing left")
        XCTAssertNil(SPSPicture(codedWidth: 16, codedHeight: 16, crop: [0, 0, 1 << 40, 0], unitX: 2, unitY: 2))
    }
}
