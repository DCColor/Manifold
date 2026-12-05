import XCTest
import CodecSupport

/// The camera-raw MXF banner (docs/BUGS.md, "a camera-raw MXF says 'an unrecognized codec' — name Sony X-OCN", 0.9.7). Every header
/// here is built byte by byte in the test: no footage, and no real file's header, is in the repository.
final class MXFEssenceCodingTests: XCTestCase {

    typealias M = MXFEssenceCoding
    let xocn = MXFEssenceCoding.sonyXOCN
    /// JPEG 2000's SMPTE label (ST 422), libav knows it: not camera raw.
    let jpeg2000: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x07, 0x04, 0x01, 0x02, 0x02, 0x03, 0x01, 0x01, 0x00]
    /// Sony's essence container label from the same clips: Sony-registered, but not in the raw coding family.
    let sonyContainer: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x06, 0x0e, 0x06, 0x0d, 0x03, 0x02, 0x02, 0x01, 0x00]

    // MARK: - Building a header

    private func ber(_ n: Int) -> [UInt8] {
        n < 0x80 ? [UInt8(n)] : [0x83, UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)]
    }
    private func be(_ v: UInt64, _ bytes: Int) -> [UInt8] { (0..<bytes).reversed().map { UInt8(v >> (8 * UInt64($0)) & 0xff) } }
    private func klv(_ key: [UInt8], _ value: [UInt8]) -> [UInt8] { key + ber(value.count) + value }

    private let headerPartitionKey: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0d, 0x01, 0x02, 0x01, 0x01, 0x02, 0x04, 0x00]
    private let bodyPartitionKey: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0d, 0x01, 0x02, 0x01, 0x01, 0x03, 0x04, 0x00]
    private let primerKey: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0d, 0x01, 0x02, 0x01, 0x01, 0x05, 0x01, 0x00]
    private let fillKey: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x01, 0x01, 0x01, 0x02, 0x03, 0x01, 0x02, 0x10, 0x01, 0x00, 0x00, 0x00]
    /// A CDCI picture descriptor (ST 377-1), a local set.
    private let cdciKey: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x53, 0x01, 0x01, 0x0d, 0x01, 0x01, 0x01, 0x01, 0x01, 0x28, 0x00]
    /// A picture essence element key (GC), where the essence starts.
    private let essenceKey: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x01, 0x02, 0x01, 0x01, 0x0d, 0x01, 0x03, 0x01, 0x15, 0x01, 0x05, 0x01]

    private func tag(_ t: UInt16, _ v: [UInt8]) -> [UInt8] { be(UInt64(t), 2) + be(UInt64(v.count), 2) + v }

    /// A descriptor carrying stored width and height and, if given, a Picture Essence Coding label.
    private func descriptor(coding: [UInt8]?) -> [UInt8] {
        var v = tag(0x3203, be(6080, 4)) + tag(0x3202, be(3224, 4))
        if let coding { v += tag(0x3201, coding) }
        v += tag(0x3301, be(10, 4))   // component depth
        return klv(cdciKey, v)
    }

    /// A file's first bytes: `runIn` bytes of run-in, the header partition pack, then the header metadata (a primer, KLV fill and
    /// `sets`), counted by HeaderByteCount (or `headerByteCount` when given), then the essence and `after`.
    private func file(runIn: Int = 0, sets: [[UInt8]], headerByteCount: UInt64? = nil, after: [UInt8] = []) -> [UInt8] {
        let metadata = klv(primerKey, be(0, 4) + be(18, 4)) + klv(fillKey, [UInt8](repeating: 0, count: 40)) + sets.flatMap { $0 }
        let pack = be(1, 2) + be(3, 2) + be(512, 4) + be(0, 8) + be(0, 8) + be(0, 8)
            + be(headerByteCount ?? UInt64(metadata.count), 8) + be(0, 8) + be(0, 4) + be(0, 8) + be(1, 4)
            + [UInt8](repeating: 0x0d, count: 16) + be(0, 4) + be(16, 4)
        return [UInt8](repeating: 0, count: runIn) + klv(headerPartitionKey, pack) + metadata
            + klv(essenceKey, [UInt8](repeating: 0xab, count: 64)) + after
    }

    /// Reads from `bytes`, recording every request.
    private final class Reader {
        let bytes: [UInt8]; var requests: [(Int, Int)] = []
        init(_ bytes: [UInt8]) { self.bytes = bytes }
        func read(_ offset: Int, _ count: Int) -> Data? {
            requests.append((offset, count))
            guard offset <= bytes.count else { return Data() }
            return Data(bytes[offset..<min(bytes.count, offset + count)])
        }
        var furthest: Int { requests.map { $0.0 + $0.1 }.max() ?? 0 }
    }

    private func codings(_ bytes: [UInt8]) -> [[UInt8]] {
        let r = Reader(bytes)
        return M.pictureEssenceCodings(read: r.read)
    }

    // MARK: - The label

    func testXOCNIsFoundAndNamed() {
        let found = codings(file(sets: [descriptor(coding: xocn)]))
        XCTAssertEqual(found, [xocn])
        XCTAssertEqual(M.recognize(any: found), .sonyXOCN)
        XCTAssertEqual(M.CameraRaw.sonyXOCN.message, "This file is Sony X-OCN (raw), which Manifold doesn’t play.")
        XCTAssertEqual(M.dotted(xocn), "06.0e.2b.34.04.01.01.06.0e.06.04.01.02.06.05.01")
    }

    /// SMPTE labels compare without their version byte (byte 8, index 7).
    func testVersionByteIsIgnored() {
        for version: UInt8 in [0x00, 0x01, 0x0d, 0xff] {
            var ul = xocn; ul[7] = version
            XCTAssertEqual(M.recognize(ul), .sonyXOCN, "version \(version)")
            XCTAssertEqual(M.recognize(any: codings(file(sets: [descriptor(coding: ul)]))), .sonyXOCN)
        }
    }

    /// Any other byte changes the label. In the Sony raw family it is "Sony camera raw" at most, never a guessed name; outside it,
    /// nothing, and the banner keeps libav's wording.
    func testOtherLabels() {
        var lastByte = xocn; lastByte[15] = 0x02
        var formatByte = xocn; formatByte[14] = 0x01
        XCTAssertEqual(M.recognize(lastByte), .sonyCameraRaw)
        XCTAssertEqual(M.recognize(formatByte), .sonyCameraRaw)
        XCTAssertEqual(M.CameraRaw.sonyCameraRaw.message, "This file is Sony camera raw, which Manifold doesn’t play.")
        var family = xocn; family[13] = 0x07     // 0e.06.04.01.02.07: another Sony family
        var registry = xocn; registry[9] = 0x07  // 0e.07: not Sony's
        var group = xocn; group[4] = 0x02        // not a label
        for ul in [family, registry, group, sonyContainer, jpeg2000] { XCTAssertNil(M.recognize(ul), M.dotted(ul)) }
        XCTAssertNil(M.recognize(Array(xocn.prefix(15))))
    }

    func testFirstRecognizedLabelWins() {
        XCTAssertEqual(M.recognize(any: [jpeg2000, xocn]), .sonyXOCN)
        XCTAssertNil(M.recognize(any: [jpeg2000, sonyContainer]))
        XCTAssertNil(M.recognize(any: []))
    }

    // MARK: - The header

    func testRunInBeforeThePartitionPack() {
        XCTAssertEqual(codings(file(runIn: 1000, sets: [descriptor(coding: xocn)])), [xocn])
    }

    func testSeveralDescriptorsInOrder() {
        XCTAssertEqual(codings(file(sets: [descriptor(coding: jpeg2000), descriptor(coding: nil), descriptor(coding: xocn)])),
                       [jpeg2000, xocn])
    }

    func testNoLabel() {
        XCTAssertEqual(codings(file(sets: [descriptor(coding: nil)])), [])
    }

    /// A label in the essence, or after a body partition, is not header metadata and is not read.
    func testScanStopsAtEssenceAndBodyPartition() {
        XCTAssertEqual(codings(file(sets: [descriptor(coding: nil)], headerByteCount: 4000, after: descriptor(coding: xocn))), [])
        let body = klv(bodyPartitionKey, [UInt8](repeating: 0, count: 88)) + descriptor(coding: xocn)
        XCTAssertEqual(codings(file(sets: [descriptor(coding: nil), body], headerByteCount: 4000)), [])
    }

    /// Only the header partition is read: on a file whose header metadata ends well inside the first read, nothing past it is asked
    /// for, however large the file. A header larger than the first read is read to HeaderByteCount plus the slack, no further.
    func testReadsOnlyTheHeader() {
        let small = Reader(file(sets: [descriptor(coding: xocn)], after: [UInt8](repeating: 0xee, count: 2_000_000)))
        XCTAssertEqual(M.pictureEssenceCodings(read: small.read), [xocn])
        XCTAssertEqual(small.requests.count, 1)
        XCTAssertLessThanOrEqual(small.furthest, 65_536 + 1024)

        let big = [descriptor(coding: nil)] + Array(repeating: klv(fillKey, [UInt8](repeating: 0, count: 10_000)), count: 20)
            + [descriptor(coding: xocn)]
        let bigFile = file(sets: big, after: [UInt8](repeating: 0xee, count: 2_000_000))
        let r = Reader(bigFile)
        XCTAssertEqual(M.pictureEssenceCodings(read: r.read), [xocn])
        XCTAssertLessThan(r.furthest, 300_000, "about 200 KB of header plus 64 KiB of slack, not the 2 MB of essence")
    }

    /// Damaged or foreign bytes never crash and find nothing.
    func testMalformedHeaders() {
        XCTAssertEqual(codings([]), [])
        XCTAssertEqual(codings([UInt8](repeating: 0x06, count: 100)), [])
        XCTAssertEqual(codings(Array("not an mxf at all".utf8)), [])
        let good = file(sets: [descriptor(coding: xocn)])
        for cut in stride(from: 0, to: good.count, by: 7) {
            let found = codings(Array(good.prefix(cut)))
            XCTAssertTrue(found.isEmpty || found == [xocn], "cut at \(cut)")
        }
        XCTAssertEqual(codings(file(sets: [descriptor(coding: xocn)], headerByteCount: UInt64(1) << 40)), [], "an absurd header size")
        XCTAssertEqual(codings(file(sets: [descriptor(coding: xocn)], headerByteCount: 0)), [])
        var badTag = descriptor(coding: xocn)
        badTag[badTag.count - 5] = 0xff   // the last tag's length now runs past the set: the label before it still counts
        XCTAssertEqual(codings(file(sets: [badTag])), [xocn])
        XCTAssertNil(M.recognize(any: codings(file(runIn: 70_000, sets: [descriptor(coding: xocn)]))), "run-in over the 64 KiB limit")
    }

    /// Through a real file on disk (a temporary one, built here).
    func testFromAFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mxf-essence-\(UUID().uuidString).mxf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(file(sets: [descriptor(coding: xocn)], after: [UInt8](repeating: 0, count: 100_000))).write(to: url)
        XCTAssertEqual(M.pictureEssenceCodings(url: url), [xocn])
        XCTAssertEqual(M.pictureEssenceCodings(url: url.appendingPathExtension("missing")), [])
    }
}
