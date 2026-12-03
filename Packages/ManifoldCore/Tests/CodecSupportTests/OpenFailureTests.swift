import XCTest
@testable import CodecSupport

/// A failed open other than a missing decoder (2026-12-03): "Manifold couldn't open this file.", the reason in plain words,
/// a next step. Codes are libav n8.1's, as returned by avformat_open_input / avformat_find_stream_info.
final class OpenFailureTests: XCTestCase {

    func testLibavCodesMapToReasons() {
        XCTAssertEqual(OpenFailure.reason(libavCode: -2), .missing)
        XCTAssertEqual(OpenFailure.reason(libavCode: -13), .noPermission)
        XCTAssertEqual(OpenFailure.reason(libavCode: -1), .noPermission)
        XCTAssertEqual(OpenFailure.reason(libavCode: -5), .readError)
        XCTAssertEqual(OpenFailure.reason(libavCode: -1_094_995_529), .damaged, "AVERROR_INVALIDDATA")
        XCTAssertEqual(OpenFailure.reason(libavCode: -541_478_725), .damaged, "AVERROR_EOF")
        XCTAssertEqual(OpenFailure.reason(libavCode: -12), .unknown, "ENOMEM has no plain reason")
        XCTAssertEqual(OpenFailure.reason(libavCode: nil), .unknown)
    }

    func testEveryMessageStartsWithTheSentenceAndIsNeverEmptyAfterIt() {
        let all: [OpenFailure.Reason] = [.missing, .noPermission, .readError, .damaged, .noVideo, .videoNotPrepared, .unknown]
        for reason in all {
            let m = OpenFailure.message(reason)
            XCTAssertTrue(m.hasPrefix("Manifold couldn’t open this file. "), "\(reason)")
            XCTAssertGreaterThan(m.count, OpenFailure.opening.count + 10, "\(reason) says something after the sentence")
        }
    }

    func testWording() {
        XCTAssertEqual(OpenFailure.message(.damaged),
                       "Manifold couldn’t open this file. It looks damaged or incomplete. If it’s still being copied or rendered, open it again when that’s finished.")
        XCTAssertEqual(OpenFailure.message(.unknown),
                       "Manifold couldn’t open this file. If this keeps happening, choose Help ▸ Export Diagnostics… and send that file to support.")
    }
}
