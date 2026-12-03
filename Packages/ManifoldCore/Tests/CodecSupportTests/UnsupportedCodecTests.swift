import XCTest
import CodecSupport

/// docs/J2K_IMF_DCP_AUDIT.md Stage 0: the no-decoder banner's wording. Long names are libav n8.1's descriptor strings.
final class UnsupportedCodecTests: XCTestCase {

    func testJPEG2000() {
        XCTAssertEqual(UnsupportedCodec.message(name: "jpeg2000", longName: "JPEG 2000"),
                       "This file uses JPEG 2000, which Manifold doesn’t play yet.")
        XCTAssertEqual(UnsupportedCodec.message(name: "jpeg2000", longName: nil),
                       "This file uses JPEG 2000, which Manifold doesn’t play yet.", "J2K by its short name alone")
    }

    /// An XAVC / AVC-Intra / AS-11 MXF: Manifold plays H.264 and H.265 in .mov and MP4, so the banner names the container
    /// and says "yet" (Route B). J2K's sentence does not change with the container.
    func testH264AndHEVCInMXFNameTheContainer() {
        XCTAssertEqual(UnsupportedCodec.message(name: "h264", longName: "H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10",
                                                container: "MXF"),
                       "This file uses H.264 in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(UnsupportedCodec.message(name: "hevc", longName: "H.265 / HEVC (High Efficiency Video Coding)",
                                                container: "MXF"),
                       "This file uses H.265 in MXF, which Manifold doesn’t play yet.")
        XCTAssertEqual(UnsupportedCodec.message(name: "jpeg2000", longName: "JPEG 2000", container: "MXF"),
                       "This file uses JPEG 2000, which Manifold doesn’t play yet.")
        XCTAssertEqual(UnsupportedCodec.message(name: "mpeg2video", longName: "MPEG-2 video", container: "MXF"),
                       "This file uses MPEG-2 video, which Manifold doesn’t play.", "no 'yet' for what is not planned")
    }

    func testOtherCodecsUseAShortReadableName() {
        XCTAssertEqual(UnsupportedCodec.message(name: "h264", longName: "H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10"),
                       "This file uses H.264, which Manifold doesn’t play.")
        XCTAssertEqual(UnsupportedCodec.message(name: "hevc", longName: "H.265 / HEVC (High Efficiency Video Coding)"),
                       "This file uses H.265, which Manifold doesn’t play.")
        XCTAssertEqual(UnsupportedCodec.displayName(name: "mpeg2video", longName: "MPEG-2 video"), "MPEG-2 video")
        XCTAssertEqual(UnsupportedCodec.displayName(name: "cfhd", longName: "GoPro CineForm HD"), "GoPro CineForm HD")
        XCTAssertEqual(UnsupportedCodec.displayName(name: "ffv1", longName: "FFmpeg video codec #1"), "FFmpeg video codec #1")
        XCTAssertEqual(UnsupportedCodec.displayName(name: "x", longName: "Only (parenthetical)"), "Only")
    }

    func testFallbacks() {
        XCTAssertEqual(UnsupportedCodec.displayName(name: "vp9", longName: nil), "VP9")
        XCTAssertEqual(UnsupportedCodec.displayName(name: "vp9", longName: "  "), "VP9")
        XCTAssertEqual(UnsupportedCodec.displayName(name: "none", longName: nil), "an unrecognized codec")
        XCTAssertEqual(UnsupportedCodec.displayName(name: "unknown_codec", longName: ""), "an unrecognized codec")
        XCTAssertEqual(UnsupportedCodec.message(name: "", longName: nil),
                       "This file uses an unrecognized codec, which Manifold doesn’t play.")
    }
}
