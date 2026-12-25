import XCTest
@testable import CodecSupport

/// Sony's labels and metadata, in an MXF header built here: no camera file's bytes are in the repository.
final class MXFCameraColorTests: XCTestCase {

    private func ber(_ n: Int) -> [UInt8] { [0x83, UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)] }
    private func klv(_ key: [UInt8], _ value: [UInt8]) -> [UInt8] { key + ber(value.count) + value }
    private let partition: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0d, 0x01, 0x02, 0x01, 0x01, 0x02, 0x04, 0x00]
    private let fill: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x01, 0x01, 0x01, 0x02, 0x03, 0x01, 0x02, 0x10, 0x01, 0, 0, 0]
    private let localSet: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x53, 0x01, 0x01, 0x0d, 0x01, 0x01, 0x01, 0x01, 0x01, 0x28, 0x00]
    private let dark: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0e, 0x06, 0x0d, 0x03, 0x01, 0x01, 0x01, 0x00]
    private let essence: [UInt8] = MXFEssenceCoding.essencePrefix + [0x15, 0x01, 0x05, 0x01]

    private func tag(_ t: Int, _ v: [UInt8]) -> [UInt8] { [UInt8(t >> 8), UInt8(t & 255), UInt8(v.count >> 8), UInt8(v.count & 255)] + v }
    private func xml(_ gamma: String, _ gamut: String) -> [UInt8] {
        Array("<NonRealTimeMeta><Item name=\"CaptureGammaEquation\" value=\"\(gamma)\"/><Item name=\"CaptureColorPrimaries\" value=\"\(gamut)\"/>".utf8)
    }
    private func read(_ items: [UInt8]) -> MXFCameraColor {
        let file = klv(partition, [UInt8](repeating: 0, count: 88)) + items
        return MXFCameraColor.read { at, n in at < file.count ? Data(file[at..<min(at + n, file.count)]) : nil }
    }

    func testLabelsInTheDescriptor() {
        let c = read(klv(localSet, tag(0x3203, [0, 0, 7, 128]) + tag(0x3210, MXFCameraColor.sLog3) + tag(0x3219, MXFCameraColor.sGamut3Cine)))
        XCTAssertTrue(c.isSLog)
        XCTAssertEqual([c.transferName, c.primariesName], ["S-Log3", "S-Gamut3.Cine"])
    }

    /// BURANO HD writes the XML under its own key, after a large index and fill.
    func testMetadataAfterLargeItems() {
        let c = read(klv(fill, [UInt8](repeating: 0, count: 200_000)) + klv(dark, [UInt8](repeating: 1, count: MXFCameraColor.maxItem + 1))
                     + klv(dark, xml("s-log3-cine", "s-gamut3-cine")) + klv(essence, [1, 2, 3]))
        XCTAssertTrue(c.isSLog)
        XCTAssertEqual([c.transferName, c.primariesName], ["S-Log3", "S-Gamut3.Cine"])
    }

    func testNothingAfterTheFirstEssenceIsRead() {
        XCTAssertEqual(read(klv(essence, [1, 2, 3]) + klv(dark, xml("s-log3-cine", "s-gamut3-cine"))), MXFCameraColor())
    }

    /// Other cameras' labels and standard ones are not S-Log and are not named; another of Sony's says whose it is, and no more.
    func testOnlySLogIsSLog() {
        var canon = MXFCameraColor.sLog3; canon[9] = 0x15
        var sony = MXFCameraColor.sLog3; sony[15] = 0x77
        let bt709: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x01, 0x04, 0x01, 0x01, 0x01, 0x01, 0x02, 0x00, 0x00]
        for ul in [canon, bt709] {
            let c = MXFCameraColor(transferLabel: ul)
            XCTAssertFalse(c.isSLog); XCTAssertNil(c.transferName)
        }
        XCTAssertFalse(MXFCameraColor(transferLabel: sony).isSLog)
        XCTAssertEqual(MXFCameraColor(transferLabel: sony).transferName, "Sony private label")
        XCTAssertFalse(MXFCameraColor(gamma: "rec709").isSLog)
        XCTAssertTrue(MXFCameraColor(gamma: "s-log2").isSLog)
        XCTAssertNil(MXFCameraColor(gamma: "s-log2").transferName)
    }

    func testDamagedHeadersEnd() {
        XCTAssertEqual(MXFCameraColor.read { _, _ in nil }, MXFCameraColor())
        XCTAssertEqual(read([]), MXFCameraColor())
        XCTAssertEqual(read(localSet + [0x88, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]), MXFCameraColor())
        XCTAssertEqual(read(klv(localSet, [0x32, 0x10, 0xFF, 0xFF, 1])), MXFCameraColor())
    }
}

/// Every row of docs/XAVC_MXF_PLAN.md §4.2.
final class MXFRangeTests: XCTestCase {

    private func full(_ container: Bool?, _ stream: Bool?, _ sLog: Bool = false) -> Bool? {
        MXFRange.resolve(container: container, stream: stream, sLog: sLog).fullRange
    }

    func testTheMXFTagIsUsed() {
        for s in [nil, false, true] as [Bool?] { XCTAssertEqual(full(true, s), true) }
        for s in [nil, false, true] as [Bool?] { XCTAssertEqual(full(false, s), false) }
        XCTAssertEqual(full(true, false, true), true)
        XCTAssertEqual(full(false, nil, true), false, "S-Log alone doesn't make a file full range")
        XCTAssertEqual(full(false, false, true), false)
    }
    func testNoTagUsesTheStream() {
        for log in [false, true] {
            XCTAssertEqual(full(nil, true, log), true); XCTAssertEqual(full(nil, false, log), false); XCTAssertNil(full(nil, nil, log))
        }
    }
    /// BURANO and FX6: limited MXF, full stream, S-Log3.
    func testSLogBelievesTheStream() { XCTAssertEqual(full(false, true, true), true) }
    /// The interlaced AS-11 file, which doesn't play: limited MXF, full stream, Rec. 709 label. Resolve's Auto is Video for it.
    func testAS11StaysLimited() {
        let bt709: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x01, 0x04, 0x01, 0x01, 0x01, 0x01, 0x02, 0x00, 0x00]
        XCTAssertEqual(full(false, true, MXFCameraColor(transferLabel: bt709).isSLog), false)
    }
    func testANoteOnlyWhenTheyDisagree() {
        XCTAssertNil(MXFRange.resolve(container: true, stream: true, sLog: true).note)
        XCTAssertNil(MXFRange.resolve(container: nil, stream: true, sLog: false).note)
        XCTAssertEqual(MXFRange.resolve(container: false, stream: true, sLog: true).note,
                       "the MXF says limited range, the stream says full; the footage is S-Log, so full is used")
        XCTAssertEqual(MXFRange.resolve(container: false, stream: true, sLog: false).note,
                       "the MXF says limited range, the stream says full; the MXF is used")
    }
}
