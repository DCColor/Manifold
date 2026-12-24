//
//  HEVCPlaybackGateTests.swift
//  SPSColorTests
//
//  The HEVC over WHEP gate (docs/HEVC_WHEP_PLAN.md §4, Stage 1c) on SPS bytes from real encoders. The
//  bytes and the reorder counts are HEVCSPSColorTests' and SPSFormatTests', checked there against
//  FFmpeg's `trace_headers`.
//

import XCTest
@testable import SPSColor

final class HEVCPlaybackGateTests: XCTestCase {

    private func judge(_ hex: String) -> HEVCPlaybackGate {
        var sps: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            sps.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return HEVCPlaybackGate.judge(format: HEVCSPSColor.format(nal: sps), ordering: HEVCSPSColor.ordering(nal: sps))
    }

    /// The four ordering encodes.
    func testOrderingEncodes() {
        XCTAssertEqual(judge("420101022000000300b0000003000003003ca00a080c1f2b6202fb916452ffcb9fc4feb016a040404010"),
                       .play, "VideoToolbox Main 10")
        XCTAssertEqual(judge("42010101600000030090000003000003003ca00a080b96592a4932bc05a02000000300200000030321"),
                       .play, "x265 Main, bframes=0")
        XCTAssertEqual(judge("42010101600000030090000003000003003ca00a080b965959a4932bc05a020000030002000003003210"),
                       .refuse(.reordering(pictures: 2)), "x265 Main, its default 4 B-frames")
        XCTAssertEqual(judge("42010401600000030090000003000003003c0000a00a080b9659594aca565924caf0168080000003008000000c84"),
                       .refuse(.reordering(pictures: 2)), "x265 temporal-layers=3: the highest sub-layer decides")
    }

    /// Chroma format and bit depth, never the profile: "Main 10 Intra" is Range Extensions, and plays.
    func testFormatIsJudgedByDepthNotProfile() {
        XCTAssertEqual(judge("4201010408000003009da8000003000078a003c08010e4d96ea4932bc05a020000030002000003003210"),
                       .play, "x265 keyint=1, 4:2:0 10-bit")
        XCTAssertEqual(judge("420101040800000300990800000300003cb00a080f114a5959a4932bc05a020000030002000003003210"),
                       .refuse(.bitDepth(luma: 12, chroma: 12)), "x265 4:2:2 12-bit, which also reorders: depth is named")
    }

    func testEveryCombination() {
        func format(_ luma: Int, _ chroma: Int, idc: Int = 1) -> HEVCSPSFormat {
            HEVCSPSFormat(generalProfileIdc: 2, generalProfileCompatibility: 1 << 29, chromaFormatIdc: idc,
                          bitDepthLuma: luma, bitDepthChroma: chroma)
        }
        func ordering(_ reorder: Int) -> HEVCSPSOrdering {
            HEVCSPSOrdering(maxSubLayersMinus1: 0, temporalIdNesting: true, orderingInfoPresent: true,
                            maxDecPicBufferingMinus1: 4, maxNumReorderPics: reorder, maxLatencyIncreasePlus1: 0)
        }
        for idc in 0...3 {
            XCTAssertEqual(HEVCPlaybackGate.judge(format: format(8, 8, idc: idc), ordering: ordering(0)), .play)
            XCTAssertEqual(HEVCPlaybackGate.judge(format: format(10, 10, idc: idc), ordering: ordering(0)), .play)
        }
        XCTAssertEqual(HEVCPlaybackGate.judge(format: format(10, 12), ordering: ordering(0)),
                       .refuse(.bitDepth(luma: 10, chroma: 12)))
        XCTAssertEqual(HEVCPlaybackGate.judge(format: format(10, 10), ordering: ordering(1)),
                       .refuse(.reordering(pictures: 1)))
        XCTAssertEqual(HEVCPlaybackGate.judge(format: nil, ordering: ordering(0)), .refuse(.unreadableSPS))
        XCTAssertEqual(HEVCPlaybackGate.judge(format: format(10, 10), ordering: nil), .refuse(.unreadableSPS))
    }

    func testMessages() {
        XCTAssertEqual(HEVCPlaybackGate.Refusal.unreadableSPS.message,
                       "That stream's HEVC format can't be read. Restart the stream in the encoder, then connect again.")
        XCTAssertEqual(HEVCPlaybackGate.Refusal.bitDepth(luma: 12, chroma: 12).message,
                       "That stream is 12-bit HEVC — Manifold plays up to 10-bit. Set the sender to 10-bit or less, then connect again.")
        XCTAssertEqual(HEVCPlaybackGate.Refusal.bitDepth(luma: 10, chroma: 12).message,
                       "That stream is 10/12-bit HEVC — Manifold plays up to 10-bit. Set the sender to 10-bit or less, then connect again.")
        XCTAssertEqual(HEVCPlaybackGate.Refusal.reordering(pictures: 2).message,
                       "That stream uses B-frames — Manifold can't play HEVC with B-frames over WHEP. "
                       + "Turn off B-frames in the encoder, then connect again.")
    }
}
