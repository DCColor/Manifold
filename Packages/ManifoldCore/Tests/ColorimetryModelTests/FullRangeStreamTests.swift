//
//  FullRangeStreamTests.swift
//  ColorimetryModelTests
//
//  Full-range SRT and WHEP streams (docs/BUGS.md, *SRT and WHEP: a full-range stream has wrong levels*):
//  the request, the fallback and the promote all keep the stream's range, and each frame carries its own.
//

import XCTest
import CoreVideo
@testable import ColorimetryModel

final class FullRangeStreamTests: XCTestCase {

    private func cc(_ s: String) -> OSType { s.utf8.reduce(0) { ($0 << 8) | OSType($1) } }
    private func name(_ pf: OSType) -> String { ChromaReadout.fourCC(pf) }
    private func request(_ idc: Int?, eight: Bool = false, full: Bool, force: Bool = false) -> String {
        name(ChromaSubsampling.liveDecodeRequest(chromaFormatIdc: idc, eightBit: eight, fullRange: full, force420: force))
    }

    func testAFullRangeStreamIsAskedForAtFullRange() {
        XCTAssertEqual(request(1, eight: true, full: true), "420f")
        XCTAssertEqual(request(1, full: true), "xf20")
        XCTAssertEqual(request(2, full: true), "xf22")
        XCTAssertEqual(request(2, eight: true, full: true), "xf22")
        XCTAssertEqual(request(0, full: true), "xf20", "monochrome")
    }

    /// The debug switch lowers the chroma, never the range.
    func testForcedFourTwoZeroKeepsTheRange() {
        XCTAssertEqual(request(2, full: true, force: true), "xf20")
        XCTAssertEqual(request(1, eight: true, full: true, force: true), "420f")
    }

    /// A range change alone changes the request, which is what makes the decoder build a new session.
    func testARangeChangeAsksForANewFormat() {
        for (idc, eight) in [(1, true), (1, false), (2, true), (2, false)] {
            XCTAssertNotEqual(request(idc, eight: eight, full: false), request(idc, eight: eight, full: true))
        }
    }

    func testTheFallbackNeverLeavesFullRange() {
        XCTAssertEqual(ChromaSubsampling.liveDecodeAttempts(cc("420f")), [cc("420f"), cc("xf20"), nil])
        XCTAssertEqual(ChromaSubsampling.liveDecodeAttempts(cc("xf22")), [cc("xf22"), nil])
        XCTAssertNil(ChromaSubsampling.liveEightBitFallback(requested: cc("420f"), delivered: cc("420f")))
        XCTAssertEqual(ChromaSubsampling.liveEightBitFallback(requested: cc("420f"), delivered: cc("xf20"))?
            .contains("delivered xf20 instead of 420f; decoded at xf20"), true)
    }

    /// What VideoToolbox hands over by itself for a full-range stream (measured: pf20, pf22, 420f, 422f) is promoted to a
    /// full-range carrier, never through a video-range one.
    func testThePromoteKeepsTheRange() {
        for (delivered, srt, whep) in [("pf20", "xf20", "xf20"), ("pf22", "xf22", "xf20"), ("422f", "xf22", "xf20"),
                                       ("420f", "xf20", "xf20"), ("xf22", "xf22", "xf20")] {
            XCTAssertTrue(ChromaSubsampling.isFullRangeDelivery(cc(delivered)), delivered)
            XCTAssertEqual(name(ChromaSubsampling.livePromoteFormat(delivered: cc(delivered))), srt, delivered)
            XCTAssertEqual(name(ChromaSubsampling.livePromoteFormat(delivered: cc(delivered), at420: true)), whep, delivered)
        }
    }

    /// Controls: these hold before the fix too.
    func testLimitedRangeIsAskedForAndPromotedAsBefore() {
        XCTAssertEqual(request(1, eight: true, full: false), "420v")
        XCTAssertEqual(request(1, full: false), "x420")
        XCTAssertEqual(request(2, full: false), "x422")
        XCTAssertEqual(request(3, full: false), "x444")
        XCTAssertEqual(request(3, full: true), "x444", "full-range 4:4:4 is open (docs/BUGS.md)")
        for (delivered, srt) in [("420v", "x420"), ("p420", "x420"), ("422v", "x422"), ("2vuy", "x422"), ("p422", "x422"),
                                 ("p444", "x444"), ("BGRA", "x420")] {
            XCTAssertFalse(ChromaSubsampling.isFullRangeDelivery(cc(delivered)), delivered)
            XCTAssertEqual(name(ChromaSubsampling.livePromoteFormat(delivered: cc(delivered))), srt, delivered)
            XCTAssertEqual(name(ChromaSubsampling.livePromoteFormat(delivered: cc(delivered), at420: true)), "x420", delivered)
        }
    }

    /// Unmarked (a file, NDI, HLS) is not "limited": the renderer asks its provider, where the Range override lives.
    func testAFrameCarriesItsOwnRange() {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, cc("xf20"), nil, &made)
        let buffer = made!
        XCTAssertNil(StreamRange.isFullRange(buffer))
        StreamRange.mark(buffer, fullRange: true)
        XCTAssertEqual(StreamRange.isFullRange(buffer), true)
        StreamRange.mark(buffer, fullRange: false)
        XCTAssertEqual(StreamRange.isFullRange(buffer), false, "a recycled buffer states the new answer")
    }
}
