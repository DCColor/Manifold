import XCTest
@testable import CodecSupport

final class H264PacketTests: XCTestCase {

    private func split(_ b: [UInt8]) -> (sps: [[UInt8]], pps: [[UInt8]], payload: [[UInt8]], slice: Bool, prefixed: [UInt8]) {
        b.withUnsafeBytes { raw in
            let p = H264Packet(raw)
            var out = [UInt8](repeating: 0xEE, count: p.lengthPrefixedCount)
            out.withUnsafeMutableBytes { if let o = $0.baseAddress { p.writeLengthPrefixed(from: raw, to: o) } }
            return (p.sps.map { Array(raw[$0]) }, p.pps.map { Array(raw[$0]) }, p.payload.map { Array(raw[$0]) }, p.hasSlice, out)
        }
    }

    /// Three- and four-byte start codes, a delimiter, filler and trailing zeros, as cameras write them.
    func testSplitsAPacket() {
        let r = split([0, 0, 0, 1, 0x09, 0x10,  0, 0, 1, 0x67, 1, 2,  0, 0, 0, 1, 0x68, 3,  0, 0, 1, 0x06, 4, 0x80,
                       0, 0, 1, 0x65, 5, 0, 0, 3, 1, 6,  0, 0, 1, 0x65, 7, 0, 0, 0, 0,  0, 0, 1, 0x0C, 0xFF, 0x80, 0, 0])
        XCTAssertEqual(r.sps, [[0x67, 1, 2]])
        XCTAssertEqual(r.pps, [[0x68, 3]])
        XCTAssertEqual(r.payload, [[0x06, 4, 0x80], [0x65, 5, 0, 0, 3, 1, 6], [0x65, 7]])
        XCTAssertTrue(r.slice)
        XCTAssertEqual(r.prefixed, [0, 0, 0, 3, 0x06, 4, 0x80, 0, 0, 0, 7, 0x65, 5, 0, 0, 3, 1, 6, 0, 0, 0, 2, 0x65, 7])
    }

    func testDamagedPacketsHaveNoSlice() {
        for b: [UInt8] in [[], [0], [0, 0, 1], [0, 0, 0, 1], [UInt8](repeating: 0, count: 64), [9, 8, 7, 6, 5],
                           [0, 0, 1, 0x67, 1], [0, 0, 1, 0xE5, 1]] {
            XCTAssertFalse(split(b).slice, "\(b)")
        }
    }

    func testAStartCodeAtTheVeryEnd() {
        XCTAssertEqual(split([0, 0, 1, 0x65, 9, 0, 0, 1]).payload, [[0x65, 9]])
    }
}
