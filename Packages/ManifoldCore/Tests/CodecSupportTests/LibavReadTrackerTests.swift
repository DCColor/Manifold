import XCTest
@testable import CodecSupport

/// How a libav read ended (docs/BUGS.md, "a file that stops decoding partway"). The sequences are the ones measured on damaged
/// ProRes and DNxHR MXF and a rerouted `.mov`, 2026-12-23.
final class LibavReadTrackerTests: XCTestCase {
    private let eof = VideoReadEnd.libavEOF
    private let invalid: Int32 = -1_094_995_529
    private let frame = 1.0 / 24

    private func tracker(declared: Double?, frames: Range<Int>, from start: Double = 0) -> LibavReadTracker {
        var t = LibavReadTracker(declaredEnd: declared, frameDuration: frame)
        t.begin(at: start)
        for i in frames { XCTAssertNil(t.frame(at: Double(i) * frame, duration: frame)) }
        return t
    }

    func testAWholeFileIsNoFailure() {
        var t = tracker(declared: 6, frames: 0..<144)
        t.ended(eof); t.ended(eof)
        XCTAssertNil(t.failure()); XCTAssertNil(t.endNote())
    }

    func testATruncatedFileIsAFailureThoughLibavSaysEndOfFile() throws {
        var t = tracker(declared: 6, frames: 0..<48)
        t.ended(eof)
        let f = try XCTUnwrap(t.failure())
        XCTAssertEqual(try XCTUnwrap(f.lastFrame), 47 * frame, accuracy: 1e-9)
        XCTAssertEqual(f.detail, "libav end of file at 2.000 s of a declared 6.000 s")
    }

    func testAFileThatDeclaresSlightlyTooMuchIsNoFailure() {
        for over in [frame, 3 * frame, 0.5] {
            var t = tracker(declared: 6 + over, frames: 0..<144)
            t.ended(eof)
            XCTAssertNil(t.failure(), "\(over)"); XCTAssertNil(t.endNote(), "\(over)")
        }
        // One frame a second: a frame short is a whole second.
        XCTAssertEqual(VideoReadEnd(libavCode: eof, reached: 9, declaredEnd: 10, frameDuration: 1), .endOfFile)
    }

    func testWithNoDeclaredEndOnlyAnErrorIsAFailure() {
        var t = tracker(declared: nil, frames: 0..<48)
        t.ended(eof)
        XCTAssertNil(t.failure())
        t = tracker(declared: nil, frames: 0..<48)
        t.ended(-5); t.ended(eof)
        XCTAssertEqual(t.failure()?.detail, "libav -5", "the drain's EOF doesn't hide the read error")
    }

    func testAReadErrorPartwayKeepsItsCode() {
        var t = tracker(declared: 6, frames: 0..<48)
        t.ended(-5); t.ended(eof)
        XCTAssertEqual(t.failure()?.detail, "libav -5 at 2.000 s of a declared 6.000 s")
    }

    func testABadPacketThatLibavRecoversFromIsOnlyALine() {
        var t = tracker(declared: 6, frames: 0..<48)
        t.packetFailed(invalid)
        XCTAssertEqual(t.frame(at: 49 * frame, duration: frame),
                       "1 packet could not be decoded after 1.958 s (libav -1094995529); reading goes on at 2.042 s")
        XCTAssertNil(t.frame(at: 50 * frame, duration: frame), "said once")
        for i in 51..<144 { _ = t.frame(at: Double(i) * frame, duration: frame) }
        t.ended(eof)
        XCTAssertNil(t.failure())
    }

    func testABadLastPacketIsANoteNotAFailure() {
        var t = tracker(declared: 6, frames: 0..<143)
        t.packetFailed(invalid); t.ended(eof)
        XCTAssertNil(t.failure())
        XCTAssertNotNil(t.endNote())
        t = tracker(declared: 6, frames: 0..<143)
        t.ended(eof); t.ended(invalid)
        XCTAssertNil(t.failure())
        XCTAssertEqual(t.endNote(), "libav -1094995529 at 5.958 s of a declared 6.000 s")
    }

    func testEveryPacketBadIsAFailureWithNoFrame() throws {
        var t = LibavReadTracker(declaredEnd: 6, frameDuration: frame)
        t.begin(at: 0)
        for _ in 0..<144 { t.packetFailed(invalid) }
        t.ended(eof)
        XCTAssertNil(try XCTUnwrap(t.failure()).lastFrame)
    }

    func testASeekStartsAFreshRead() {
        var t = tracker(declared: 6, frames: 0..<48)
        t.ended(eof)
        XCTAssertNotNil(t.failure())
        t.begin(at: 143 * frame)
        XCTAssertNil(t.failure(), "nothing has ended yet")
        _ = t.frame(at: 143 * frame, duration: frame)
        t.ended(eof)
        XCTAssertNil(t.failure())
        // A seek to the very end, or into sound that outlasts the picture, reads nothing and is no fault.
        t.begin(at: 6); t.ended(eof); XCTAssertNil(t.failure())
        t.begin(at: 8); t.ended(eof); XCTAssertNil(t.failure())
        // Into the missing part of a truncated file, it is.
        t.begin(at: 4); t.ended(eof); XCTAssertNotNil(t.failure())
    }

    func testALineForEveryRecoveryStopsAtTheLimit() {
        var t = LibavReadTracker(declaredEnd: 60, frameDuration: frame)
        t.begin(at: 0)
        let lines = (0..<100).filter { i in t.packetFailed(invalid); return t.frame(at: Double(i) * frame, duration: frame) != nil }
        XCTAssertEqual(lines.count, LibavReadTracker.recoveryLineLimit)
    }

    func testAnMXFThatHasItsEndIsNeverShort() {
        var t = LibavReadTracker(declaredEnd: 6, frameDuration: frame, wholeFile: true)
        // libav's bit-rate seek: the times run short of the declared end though every byte was read.
        t.begin(at: 3); _ = t.frame(at: 3, duration: frame); t.ended(eof)
        XCTAssertNil(t.failure())
        // Bad packets to the end, or a read error, still stop the picture.
        t.begin(at: 3); _ = t.frame(at: 3, duration: frame); t.packetFailed(invalid); t.ended(eof)
        XCTAssertNotNil(t.failure())
        t.begin(at: 3); _ = t.frame(at: 3, duration: frame); t.ended(-5)
        XCTAssertNotNil(t.failure())
    }

    // MARK: MXFWholeFile

    private func pack(_ kind: UInt8, footer: Int) -> [UInt8] {
        let be = (0..<8).map { UInt8(truncatingIfNeeded: footer >> (56 - 8 * $0)) }
        return MXFEssenceCoding.partitionPrefix + [kind, 4, 0, 88] + [UInt8](repeating: 0, count: 24) + be + [UInt8](repeating: 0, count: 56)
    }

    private func whole(_ b: [UInt8]) -> Bool {
        MXFWholeFile.isWhole(size: b.count) { o, n in o < 0 || o > b.count ? nil : Array(b[o..<min(o + n, b.count)]) }
    }

    func testAnMXFIsWholeWithItsFooterOrItsRandomIndexPack() {
        let body = [UInt8](repeating: 9, count: 500)
        let footerAt = pack(2, footer: 0).count + body.count
        let closed = pack(2, footer: footerAt) + body + pack(4, footer: footerAt)
        XCTAssertTrue(whole(closed))
        XCTAssertTrue(whole([1, 2, 3] + closed), "a run-in: the pack counts from itself")
        XCTAssertFalse(whole(Array(closed.prefix(footerAt - 100))), "truncated")
        XCTAssertFalse(whole(pack(2, footer: 0) + body), "never closed")
        let index: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0d, 0x01, 0x02, 0x01, 0x01, 0x11, 0x01, 0x00, 4, 0, 0, 0, 21]
        XCTAssertTrue(whole(pack(2, footer: 0) + body + index), "the header never updated, but the index pack is there")
        XCTAssertFalse(whole([])); XCTAssertFalse(whole([1, 2, 3]))
    }
}
