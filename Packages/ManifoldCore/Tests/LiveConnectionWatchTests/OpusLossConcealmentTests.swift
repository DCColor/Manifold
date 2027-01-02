import XCTest
@testable import LiveConnectionWatch

/// What plays in the place of a lost Opus packet (docs/BUGS.md, "a lost Opus packet plays as 20 ms of digital silence").
final class OpusLossConcealmentTests: XCTestCase {

    /// RFC 6716 table 2: frame size of each config, in frames at 48 kHz.
    private func frames(config: Int) -> Int {
        switch config {
        case 0..<12: return [480, 960, 1920, 2880][config % 4]
        case 12..<16: return [480, 960][config % 2]
        default: return [120, 240, 480, 960][config % 4]
        }
    }

    /// Every mode and bandwidth, one to three packets of every length: exactly the missing frames, same mode, same channels.
    func testTheFramesAreExactInEveryMode() {
        for config in 0..<32 {
            for stereo in [UInt8(0), 4] {
                let toc = UInt8(config) << 3 | stereo | 3            // code 3, as an encoder may send
                for lost in 1...3 {
                    let missing = lost * frames(config: config)
                    let plan = OpusLossConcealment.packets(toc: toc, frames: missing)
                    XCTAssertEqual(plan.covered, missing)
                    XCTAssertEqual(plan.packets.reduce(0) { $0 + $1.frames }, missing)
                    for p in plan.packets {
                        XCTAssertEqual(p.header & 3, 0, "one frame")
                        XCTAssertEqual(p.header & 4, stereo)
                        XCTAssertEqual(frames(config: Int(p.header >> 3)), p.frames, "the header says what it stands for")
                        XCTAssertEqual(mode(Int(p.header >> 3)), mode(config), "the same mode and bandwidth")
                    }
                }
            }
        }
    }
    private func mode(_ c: Int) -> Int { c < 12 ? c / 4 : c < 16 ? 10 + (c - 12) / 2 : 20 + (c - 16) / 4 }

    func testAGapThatIsNotWholeFramesLeavesLessThanOne() {
        XCTAssertEqual(OpusLossConcealment.packets(toc: 0xFC, frames: 1000).covered, 960)
        XCTAssertEqual(OpusLossConcealment.packets(toc: 0xFC, frames: 1090).covered, 1080)
        XCTAssertEqual(OpusLossConcealment.packets(toc: 0x08, frames: 479).covered, 0)
        XCTAssertTrue(OpusLossConcealment.packets(toc: 0xFC, frames: 0).packets.isEmpty)
        XCTAssertTrue(OpusLossConcealment.packets(toc: 0xFC, frames: -960).packets.isEmpty)
    }

    /// Up to 60 ms neither the made-up sound nor the sound after it is changed.
    func testAShortGapTouchesNothing() {
        for channels in [1, 2, 6, 8] {
            var level = OpusLossConcealment.Level()
            let sound = (0..<(960 * channels)).map { Int32($0 * 7919 + 1) }
            for _ in 0..<3 { var s = sound; level.applyHidden(&s, channels: channels); XCTAssertEqual(s, sound) }
            level.endGap()
            XCTAssertFalse(level.isReturning)
            for _ in 0..<3 { var s = sound; level.applyHidden(&s, channels: channels); XCTAssertEqual(s, sound, "a new gap") }
        }
    }

    /// A long gap fades to nothing with no step in it, and the real sound after it comes back with none; every channel alike.
    func testALongGapFadesOutAndBack() {
        let full = Int32(1_000_000_000)
        for channels in [1, 2, 6, 8] {
            var level = OpusLossConcealment.Level(), out: [Int32] = []
            for _ in 0..<8 { var s = [Int32](repeating: full, count: 960 * channels); level.applyHidden(&s, channels: channels); out += s }
            XCTAssertEqual(out[(2880 - 1) * channels], full)
            XCTAssertTrue(out[(4800 * channels)...].allSatisfy { $0 == 0 }, "silent by 100 ms")
            level.endGap()
            XCTAssertTrue(level.isReturning)
            var real = [Int32](repeating: full, count: 960 * channels)
            level.applyReal(&real, channels: channels)
            XCTAssertFalse(level.isReturning)
            XCTAssertTrue(real[(241 * channels)...].allSatisfy { $0 == full }, "5 ms")
            out += real
            for f in 1..<(out.count / channels) {
                for c in 0..<channels {
                    XCTAssertEqual(out[f * channels + c], out[f * channels], "the channels move together")
                }
                let step = abs(Double(out[f * channels]) - Double(out[(f - 1) * channels])) / Double(full)
                if step > 0.005 { XCTFail("a step of \(step) at frame \(f)"); return }
            }
        }
    }

    // MARK: - The answer

    private func answer(_ audio: [String], video: [String] = ["m=video 9 UDP/TLS/RTP/SAVPF 96", "a=rtpmap:96 H264/90000", "a=rtcp-fb:96 nack"]) -> String {
        (["v=0"] + video + audio + [""]).joined(separator: "\r\n")
    }
    private let opus = ["m=audio 9 UDP/TLS/RTP/SAVPF 111", "a=rtpmap:111 opus/48000/2"]

    func testWhetherTheServerWillResendSound() {
        XCTAssertTrue(WHEPAudioAnswer.acceptsNack(answer(opus + ["a=rtcp-fb:111 nack"])))
        XCTAssertTrue(WHEPAudioAnswer.acceptsNack(answer(opus + ["a=rtcp-fb:* nack"])))
        XCTAssertFalse(WHEPAudioAnswer.acceptsNack(answer(opus)), "only the picture's")
        XCTAssertFalse(WHEPAudioAnswer.acceptsNack(answer(opus + ["a=rtcp-fb:111 nack pli"])), "not the same thing")
        XCTAssertFalse(WHEPAudioAnswer.acceptsNack(answer(opus + ["a=rtcp-fb:111 transport-cc"])))
        XCTAssertFalse(WHEPAudioAnswer.acceptsNack(""))
    }
}
