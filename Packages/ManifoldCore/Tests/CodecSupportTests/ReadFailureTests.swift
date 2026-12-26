import XCTest
import AVFoundation
import ColorimetryModel
import SPSColor
@testable import CodecSupport

/// The banner for a video reader that failed: "this Mac can't decode it" or "couldn't read past". The Mac is injected.
final class ReadFailureTests: XCTestCase {

    private func format(_ codec: SPSFormat.Codec, _ chroma: Int, _ depth: Int) -> SPSFormat {
        SPSFormat(codec: codec, profileIdc: 0, profileName: "", chromaFormatIdc: chroma, bitDepthLuma: depth, bitDepthChroma: depth)
    }
    private func error(_ code: Int, under: Int? = nil, domain: String = AVFoundationErrorDomain) -> NSError {
        NSError(domain: domain, code: code, userInfo: under.map { [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: $0)] } ?? [:])
    }

    // MARK: The choice

    /// No frame, and the check says this Mac can't: H.264 4:2:2 without the hardware.
    func testNoDecoderHere() {
        for code in [-8969, -12909, -12137] {
            let f = ReadFailure.judge(readFrames: false, past: nil, error: error(-11821, under: code), format: format(.h264, 2, 10)) { .cannotDecode }
            XCTAssertEqual(f, .macCannotDecode(format: "H.264 4:2:2 10-bit"), "\(code)")
        }
    }

    /// The same codes from damaged data: −8969 alone never means "no decoder".
    func testTheSameCodesWhereTheMacCanDecodeAreDamage() {
        for code in [-8969, -12909, -12137] {
            for answer in [DecodeCapability.canDecode, .unknown] {
                let f = ReadFailure.judge(readFrames: false, past: nil, error: error(-11821, under: code), format: format(.h264, 2, 10)) { answer }
                XCTAssertEqual(f, .unreadable(past: nil), "\(code) \(answer)")
            }
        }
    }

    /// Frames were read, so this Mac decodes the file, and nothing is asked.
    func testAFileThatPlayedPartwayIsNeverUndecodable() {
        let f = ReadFailure.judge(readFrames: true, past: "00:00:04:21", error: error(-11821, under: -12906), format: format(.h264, 2, 10)) {
            XCTFail("not asked"); return .cannotDecode
        }
        XCTAssertEqual(f, .unreadable(past: "00:00:04:21"))
    }

    /// VideoToolbox's own "no decoder" codes, and AVFoundation's, need no check (`LiveDecodeFailure`).
    func testCodesThatNameAMissingDecoder() {
        for e in [error(-11821, under: -12906), error(-11821, under: -12910), error(-11821, under: -8970), error(-11833)] {
            let f = ReadFailure.judge(readFrames: false, past: nil, error: e, format: nil) { XCTFail("not asked"); return .unknown }
            XCTAssertEqual(f, .macCannotDecode(format: nil), "\(e)")
        }
        XCTAssertFalse(ReadFailure.namesMissingDecoder(error(-12906)), "the number means something else in AVFoundation's domain")
        XCTAssertFalse(ReadFailure.namesMissingDecoder(nil))
    }

    // MARK: The check, on an injected Mac

    private func check(_ f: SPSFormat?, decodes: @escaping (ReferencePicture) -> Bool) -> DecodeCapability {
        DecodeCapability.check(f, decode: decodes)
    }

    func testAMacWithoutTheHardware() {
        let noH264422: (ReferencePicture) -> Bool = { !($0.codec == .h264 && $0.chromaFormatIdc == 2) }
        XCTAssertEqual(check(format(.h264, 2, 10), decodes: noH264422), .cannotDecode)
        XCTAssertEqual(check(format(.h264, 1, 8), decodes: noH264422), .canDecode)
        XCTAssertEqual(check(format(.hevc, 2, 10), decodes: noH264422), .canDecode)
    }

    func testNothingIsClaimedWithoutEvidence() {
        XCTAssertEqual(check(format(.h264, 2, 10)) { _ in false }, .unknown, "the plain picture failed too")
        XCTAssertEqual(check(nil) { _ in false }, .unknown, "ProRes and the rest: no parameter sets")
        XCTAssertEqual(check(format(.hevc, 2, 12)) { $0.bitDepth == 8 }, .unknown, "no reference picture")
    }

    func testADecoderThatWasBusyIsTriedAgain() {
        var tries = 0
        XCTAssertEqual(check(format(.h264, 2, 10)) { p in
            guard p.chromaFormatIdc == 2 else { return true }
            tries += 1; return tries == 2
        }, .canDecode)
    }

    // MARK: The check, on this Mac's real decoders

    /// Every Mac that runs Manifold decodes 4:2:0, so the control must pass, with hardware and without.
    func testTheControlPicturesDecode() throws {
        for codec in [SPSFormat.Codec.h264, .hevc] {
            let p = try XCTUnwrap(ReferencePicture.of(codec, chromaFormatIdc: 1, bitDepth: 8))
            XCTAssertTrue(p.decodes(), "\(codec)")
            XCTAssertTrue(p.decodes(allowHardware: false), "\(codec) in software")
        }
    }

    /// Software alone stands in for a Mac without 4:2:2 hardware: H.264 4:2:2 is refused, HEVC 4:2:2 still decodes (§6.10).
    func testSoftwareAloneStandsInForAMacWithoutTheHardware() {
        XCTAssertEqual(check(format(.h264, 2, 10)) { $0.decodes(allowHardware: false) }, .cannotDecode)
        XCTAssertEqual(check(format(.hevc, 2, 10)) { $0.decodes(allowHardware: false) }, .canDecode)
    }

    /// Every reference picture is well formed: 12 of them, each with its parameter sets.
    func testReferencePicturesAreWellFormed() {
        XCTAssertEqual(ReferencePicture.all.count, 12)
        for p in ReferencePicture.all {
            XCTAssertEqual(p.parameterSets.count, p.codec == .h264 ? 2 : 3)
            XCTAssertNotNil(Data(base64Encoded: p.picture))
            print("[REFERENCE] \(p.codec.rawValue) idc \(p.chromaFormatIdc) \(p.bitDepth)-bit: any \(p.decodes()), software \(p.decodes(allowHardware: false))")
        }
    }

    // MARK: Wording

    func testWording() {
        XCTAssertEqual(ReadFailure.macCannotDecode(format: "H.264 4:2:2 10-bit").message, "This file uses H.264 4:2:2 10-bit, which this Mac can’t decode.")
        XCTAssertEqual(ReadFailure.macCannotDecode(format: nil).message, "This Mac can’t decode this file’s video.")
        XCTAssertEqual(ReadFailure.unreadable(past: "01:00:04:21").message,
                       "Manifold couldn’t read this file’s picture past 01:00:04:21. The file may be damaged or incomplete there. Later parts may still play.")
        XCTAssertEqual(ReadFailure.unreadable(past: nil).message, "Manifold couldn’t read this file’s picture. The file may be damaged or incomplete.")
        XCTAssertEqual(ReadFailure.formatName(format(.hevc, 2, 10)), "H.265 4:2:2 10-bit")
    }

    /// A profile 5 file that gives no picture has one message, its Dolby Vision banner. One that played up to a point, and a
    /// file with a base layer, keep the read failure's own.
    func testDolbyVisionWithoutABaseLayerHasOneMessage() {
        let p5 = DolbyVisionConfig(profile: 5, level: 6, compatibilityID: 0), p81 = DolbyVisionConfig(profile: 8, level: 6, compatibilityID: 1)
        XCTAssertNil(ReadFailure.macCannotDecode(format: nil).bannerMessage(dolbyVision: p5))
        XCTAssertNil(ReadFailure.unreadable(past: nil).bannerMessage(dolbyVision: p5))
        let partway = ReadFailure.unreadable(past: "01:00:04:21")
        XCTAssertEqual(partway.bannerMessage(dolbyVision: p5), partway.message)
        for dv in [p81, nil] {
            XCTAssertEqual(ReadFailure.macCannotDecode(format: nil).bannerMessage(dolbyVision: dv), "This Mac can’t decode this file’s video.")
        }
    }

    func testCodesForTheLogCarryNoDescription() {
        XCTAssertEqual(ReadFailure.codes(error(-11821, under: -12137)), "AVFoundationErrorDomain -11821 / NSOSStatusErrorDomain -12137")
        XCTAssertEqual(ReadFailure.codes(nil), "no error given")
    }

    // MARK: The sound, and one banner for both

    func testTheSoundsWords() {
        XCTAssertEqual(ReadFailure.soundMessage(past: "01:00:02:00"),
                       "Manifold couldn’t read this file’s sound past 01:00:02:00. The file may be damaged or incomplete there. Later parts may still play.")
        XCTAssertEqual(ReadFailure.soundMessage(past: nil), "Manifold couldn’t read this file’s sound. The file may be damaged or incomplete.")
    }

    func testOneFaultGetsOneMessageThePictures() {
        // A truncated file, in either order: the sound is read ahead of the picture, so it can fail first.
        XCTAssertNil(ReadFailure.banner(adding: "S", isPicture: false, stop: 2.0, otherStop: 1.96, showing: "P"))
        XCTAssertEqual(ReadFailure.banner(adding: "P", isPicture: true, stop: 1.96, otherStop: 2.0, showing: "S"), "P")
        XCTAssertNil(ReadFailure.banner(adding: "S", isPicture: false, stop: 2.0, otherStop: 1.96, showing: nil), "closed stays closed")
    }

    func testTwoFaultsAreBothSaid() {
        XCTAssertEqual(ReadFailure.banner(adding: "S", isPicture: false, stop: 50, otherStop: 10, showing: "P"), "P S")
        XCTAssertEqual(ReadFailure.banner(adding: "S", isPicture: false, stop: 50, otherStop: 10, showing: nil), "S")
        XCTAssertEqual(ReadFailure.banner(adding: "P", isPicture: true, stop: 10, otherStop: nil, showing: nil), "P")
    }
}
