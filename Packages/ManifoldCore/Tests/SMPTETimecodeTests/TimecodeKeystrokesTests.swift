import XCTest
@testable import SMPTETimecode

/// The TIMECODE overlay's keystrokes (App/TimecodeEntry.swift): digits fill from the right, "." enters "00".
final class TimecodeKeystrokesTests: XCTestCase {

    /// The digits after typing `keys` one character at a time.
    private func typed(_ keys: String) -> [Int] {
        keys.reduce(into: [Int]()) { digits, key in
            guard let next = TimecodeKeystrokes.type(String(key), onto: digits) else { return XCTFail("not an entry key: \(key)") }
            digits = next
        }
    }
    private func shown(_ keys: String, dropFrame: Bool = false) -> String {
        TimecodeKeystrokes.masked(digits: typed(keys), dropFrame: dropFrame)
    }

    func testDigitsFillFromTheRight() {
        XCTAssertEqual(shown(""), "__:__:__:__")
        XCTAssertEqual(shown("1"), "__:__:__:_1")
        XCTAssertEqual(shown("1215"), "__:__:12:15")
        XCTAssertEqual(shown("01020304"), "01:02:03:04")
    }

    func testAPeriodEntersTwoZeros() {
        XCTAssertEqual(shown("1."), "__:__:_1:00")
        XCTAssertEqual(shown("1.."), "__:_1:00:00")
        XCTAssertEqual(shown("1..."), "_1:00:00:00")
        XCTAssertEqual(SMPTETimecode.fillFromRight(digits: typed("1..."), nfr: 24).h, 1)
        let (h, m, s, f) = SMPTETimecode.fillFromRight(digits: typed("1.."), nfr: 24)
        XCTAssertEqual([h, m, s, f], [0, 1, 0, 0])
        XCTAssertEqual(shown("12.5"), "__:_1:20:05")
        XCTAssertEqual(shown("1.30"), "__:_1:00:30")
    }

    func testPeriodsAlone() {
        XCTAssertEqual(typed("..."), [0, 0, 0, 0, 0, 0])
        XCTAssertEqual(shown("..."), "__:00:00:00")
        XCTAssertEqual(shown("...."), "00:00:00:00")
        XCTAssertEqual(SMPTETimecode.fillFromRight(digits: typed("..."), nfr: 25).h, 0)
    }

    func testAPeriodAfterAFullEntryIsIgnored() {
        XCTAssertEqual(typed("01020304."), [0, 1, 0, 2, 0, 3, 0, 4])
        XCTAssertEqual(typed("1234...."), [1, 2, 3, 4, 0, 0, 0, 0])
        XCTAssertEqual(typed("1234....."), [1, 2, 3, 4, 0, 0, 0, 0])
        XCTAssertEqual(typed("010203049"), [0, 1, 0, 2, 0, 3, 0, 4], "a ninth digit is ignored, as before")
    }

    func testAPeriodWithRoomForOneDigitIsIgnored() {
        XCTAssertEqual(typed("1234567."), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(typed("1234567.8"), [1, 2, 3, 4, 5, 6, 7, 8], "a digit still fits after it")
    }

    func testDropFrameShowsTheSemicolon() {
        XCTAssertEqual(shown("1..", dropFrame: true), "__:_1:00;00")
        XCTAssertEqual(shown("1...", dropFrame: true), "_1:00:00;00")
        XCTAssertEqual(shown("...", dropFrame: true), "__:00:00;00")
        XCTAssertEqual(shown("10.02", dropFrame: true), "__:10:00;02")
    }

    func testOtherKeysAreNotEntryKeys() {
        for key in ["a", ",", ":", ";", "+", "-", " ", "٣", ".."] {
            XCTAssertNil(TimecodeKeystrokes.type(key, onto: []), key)
        }
    }
}
