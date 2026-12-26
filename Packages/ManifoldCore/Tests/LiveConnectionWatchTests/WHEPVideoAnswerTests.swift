import XCTest
@testable import LiveConnectionWatch

/// What a WHEP server agreed to, from its raw answer (docs/HEVC_WHEP_PLAN.md §4, Stage 4).
final class WHEPVideoAnswerTests: XCTestCase {

    /// The offer's video section, `DataChannelBridge.m`'s, as libdatachannel writes it out.
    private let offer = """
        v=0
        m=video 9 UDP/TLS/RTP/SAVPF 101 100 96
        a=mid:0
        a=recvonly
        a=rtpmap:101 H265/90000
        a=fmtp:101 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST
        a=rtcp-fb:101 nack
        a=rtcp-fb:101 nack pli
        a=rtpmap:100 H265/90000
        a=rtcp-fb:100 nack
        a=rtpmap:96 H264/90000
        a=rtcp-fb:96 nack
        a=rtcp-fb:96 nack pli
        m=audio 9 UDP/TLS/RTP/SAVPF 111
        a=rtpmap:111 opus/48000/2
        """

    private func read(_ lines: [String], newline: String = "\r\n") -> WHEPVideoAnswer {
        let audio = ["m=audio 9 UDP/TLS/RTP/SAVPF 111", "a=rtpmap:111 opus/48000/2", "a=rtcp-fb:* nack"]
        return WHEPVideoAnswer(answer: (["v=0", "a=ice-pwd:session"] + lines + audio + [""]).joined(separator: newline),
                               offer: offer)
    }

    private func codecs(_ a: WHEPVideoAnswer) -> [Int: WHEPVideoAnswer.Codec] {
        Dictionary(uniqueKeysWithValues: a.formats.map { ($0.payloadType, $0.codec) })
    }

    /// The answer recorded from Cloudflare (docs/HEVC_WHEP_PLAN.md §3 F1).
    func testBothCodecs() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 101 96", "a=rtpmap:101 H265/90000",
                      "a=fmtp:101 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST",
                      "a=rtcp-fb:101 nack", "a=rtcp-fb:101 nack pli",
                      "a=rtpmap:96 H264/90000", "a=fmtp:96 profile-level-id=42e01f;packetization-mode=1",
                      "a=rtcp-fb:96 nack", "a=rtcp-fb:96 nack pli"])
        XCTAssertEqual(a.agreed, [
            .init(payloadType: 101, codec: .hevc, acceptsNack: true, acceptsPLI: true),
            .init(payloadType: 96, codec: .h264, acceptsNack: true, acceptsPLI: true)])
        XCTAssertEqual(codecs(a), [101: .hevc, 96: .h264, 100: .hevc])
    }

    func testH264Only() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 96", "a=rtpmap:96 H264/90000", "a=rtcp-fb:96 nack"])
        XCTAssertEqual(a.agreed, [.init(payloadType: 96, codec: .h264, acceptsNack: true, acceptsPLI: false)])
        XCTAssertEqual(a.formats.first { $0.payloadType == 101 }?.acceptsNack, false)
    }

    func testH265Only() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 100", "a=rtpmap:100 H265/90000", "a=rtcp-fb:100 nack pli"])
        XCTAssertEqual(a.agreed, [.init(payloadType: 100, codec: .hevc, acceptsNack: false, acceptsPLI: true)])
    }

    /// The server's own numbers, and ours, which it may still send on. Ours carry its terms for that codec.
    func testOtherPayloadNumbers() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 45 126", "a=rtpmap:45 h265/90000", "a=rtcp-fb:45 nack",
                      "a=rtpmap:126 H264/90000"])
        XCTAssertEqual(codecs(a), [45: .hevc, 126: .h264, 101: .hevc, 100: .hevc, 96: .h264])
        XCTAssertEqual(a.formats.filter(\.acceptsNack).map(\.payloadType).sorted(), [45, 100, 101])
    }

    /// Our two numbers the other way round: the answer's meaning wins.
    func testSwappedPayloadNumbers() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 96 101", "a=rtpmap:96 H265/90000", "a=rtpmap:101 H264/90000"])
        XCTAssertEqual(codecs(a), [96: .hevc, 101: .h264, 100: .hevc])
    }

    /// One of our numbers given to a codec Manifold does not play means that codec, not ours.
    func testOurNumberReusedForAnotherCodec() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 96 101", "a=rtpmap:96 H264/90000", "a=rtpmap:101 rtx/90000",
                      "a=fmtp:101 apt=96"])
        XCTAssertEqual(codecs(a), [96: .h264, 100: .hevc])
    }

    func testNoRepairSupport() {
        // `nack pli` contains the word but not the agreement, and the audio section's wildcard is not about video.
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 101 96", "a=rtpmap:101 H265/90000", "a=rtcp-fb:101 nack pli",
                      "a=rtpmap:96 H264/90000", "a=rtcp-fb:96 goog-remb"])
        XCTAssertTrue(a.formats.allSatisfy { !$0.acceptsNack })
        XCTAssertEqual(a.agreed.map(\.acceptsPLI), [true, false])
    }

    func testFeedbackWildcard() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 101 96", "a=rtpmap:101 H265/90000", "a=rtpmap:96 H264/90000",
                      "a=rtcp-fb:* nack", "a=rtcp-fb:96  nack  pli"])
        XCTAssertEqual(a.agreed.map(\.acceptsNack), [true, true])
        XCTAssertEqual(a.agreed.map(\.acceptsPLI), [false, true])
    }

    func testDecodingOrderNumbers() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 101 96", "a=rtpmap:101 H265/90000",
                      "a=fmtp:101 profile-id=1; sprop-max-don-diff=3", "a=rtpmap:96 H264/90000",
                      "a=fmtp:96 sprop-max-don-diff=9"])
        XCTAssertEqual(a.agreed.map(\.maxDONDiff), [3, 0])
    }

    /// Declined, inactive, absent, or only codecs Manifold does not play.
    func testNoVideoToPlay() {
        for lines in [["m=video 0 UDP/TLS/RTP/SAVPF 101", "a=rtpmap:101 H265/90000"],
                      ["m=video 9 UDP/TLS/RTP/SAVPF 101", "a=rtpmap:101 H265/90000", "a=inactive"],
                      ["m=video 9 UDP/TLS/RTP/SAVPF 97", "a=rtpmap:97 VP8/90000"],
                      []] {
            let a = read(lines)
            XCTAssertEqual(a.agreed, [], "\(lines)")
            XCTAssertEqual(a.formats, [], "\(lines)")
        }
        XCTAssertEqual(WHEPVideoAnswer(answer: "", offer: "").formats, [])
        XCTAssertEqual(WHEPVideoAnswer(answer: "m=video", offer: offer).formats, [])
    }

    /// A number listed with no rtpmap can only mean what we offered it as.
    func testNumberWithoutRtpmap() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 96"])
        XCTAssertEqual(a.agreed.map(\.codec), [.h264])
    }

    func testLineEndings() {
        let lines = ["m=video 9 UDP/TLS/RTP/SAVPF 96 ", "a=rtpmap:96 H264/90000 ", "a=rtcp-fb:96 nack "]
        XCTAssertEqual(read(lines, newline: "\n").agreed, read(lines).agreed)
        XCTAssertEqual(read(lines).agreed.first?.acceptsNack, true)
    }

    func testSectionKeepsNoSecrets() {
        let a = read(["m=video 9 UDP/TLS/RTP/SAVPF 96", "a=ice-ufrag:abc", "a=ice-pwd:def", "a=fingerprint:sha-256 AA",
                      "a=rtpmap:96 H264/90000"])
        XCTAssertEqual(a.section, ["m=video 9 UDP/TLS/RTP/SAVPF 96", "a=ice-ufrag:<redacted>", "a=ice-pwd:<redacted>",
                                   "a=fingerprint:<redacted>", "a=rtpmap:96 H264/90000"])
    }
}

/// Why a connected web stream shows no moving picture.
final class WebStreamPictureWatchTests: XCTestCase {

    /// One reading a second; returns the state at each.
    private func run(_ readings: [(arrivals: Int, pictures: Int)]) -> [WebStreamPictureWatch.State] {
        var watch = WebStreamPictureWatch()
        return readings.enumerated().map { watch.observe(arrivals: $1.arrivals, pictures: $1.pictures, now: Double($0)) }
    }

    func testPlaying() {
        XCTAssertTrue(run((0..<60).map { ($0 * 24, $0 * 24) }).allSatisfy { $0 == .fine })
    }

    func testNothingArrives() {
        let s = run(Array(repeating: (0, 0), count: 40))
        XCTAssertEqual(s[11], .fine)
        XCTAssertTrue(s[12...].allSatisfy { $0 == .noVideoYet })   // never `.stopped`: nothing had started
    }

    func testWaitingForTheFirstKeyframeEndsWithAPicture() {
        let s = run((0..<10).map { ($0 * 24, 0) } + [(240, 1), (264, 24)])
        XCTAssertEqual(s[4], .fine)
        XCTAssertEqual(s[5], .waitingForFirstPicture)
        XCTAssertEqual(s[9], .waitingForFirstPicture)
        XCTAssertEqual(s[10], .fine)
    }

    /// Video still arriving behind a missing keyframe is never the sender having stopped, however long it lasts.
    func testWaitingMidStreamIsNotStopped() {
        let s = run((0..<10).map { ($0 * 24, $0 * 24) } + (10..<50).map { ($0 * 24, 9 * 24) })
        XCTAssertEqual(s[13], .fine)
        XCTAssertTrue(s[14...].allSatisfy { $0 == .waitingForNextPicture })
    }

    func testStopped() {
        let s = run((0..<10).map { ($0 * 24, $0 * 24) } + Array(repeating: (9 * 24, 9 * 24), count: 20))
        XCTAssertTrue(s[..<24].allSatisfy { $0 == .fine })
        XCTAssertEqual(s[24], .stopped)
    }

    /// Lost while waiting: the wait's message goes, then the stop is reported.
    func testStoppedWhileWaiting() {
        let s = run((0..<5).map { ($0 * 24, $0 * 24) } + (5..<15).map { ($0 * 24, 96) } + Array(repeating: (14 * 24, 96), count: 20))
        XCTAssertEqual(s[14], .waitingForNextPicture)
        XCTAssertEqual(s[20], .fine)
        XCTAssertEqual(s[29], .stopped)
    }

    /// A few frames arrive before any keyframe, then nothing: no picture ever showed, so it is not "stopped".
    func testArrivedThenSilentBeforeAnyPicture() {
        let s = run((0..<3).map { ($0 * 24, 0) } + Array(repeating: (48, 0), count: 20))
        XCTAssertEqual(s[13], .fine)
        XCTAssertTrue(s[14...].allSatisfy { $0 == .noVideoYet })
    }

    /// 24 frames a second arriving; the picture is held in each of `holds`, as seconds.
    private func held(_ holds: [Range<Int>], for seconds: Int) -> [WebStreamPictureWatch.State] {
        var pictures = 0
        return run((0..<seconds).map { t in
            if !holds.contains(where: { $0.contains(t) }) { pictures = t * 24 + 1 }
            return (t * 24 + 1, pictures)
        })
    }

    /// Losses that hold the picture for up to 4 seconds, over and over, say nothing.
    func testShortHoldsAreSilent() {
        let s = held(stride(from: 5, to: 300, by: 6).map { $0..<($0 + 4) }, for: 300)
        XCTAssertTrue(s.allSatisfy { $0 == .fine })
    }

    /// Long holds one after another: raised at 14 s, not again until a minute later.
    func testNextPictureIsRaisedOnceAMinute() {
        let s = held([10..<20, 25..<40, 60..<72, 80..<95], for: 100)
        XCTAssertEqual(s.indices.filter { s[$0] == .waitingForNextPicture }, Array(14..<20) + Array(84..<95))
    }

    /// A hold that starts inside the minute and outlasts it is raised when the minute is up.
    func testLongHoldIsRaisedWhenTheMinuteIsUp() {
        let s = held([10..<20, 30..<90], for: 100)
        XCTAssertEqual(s.indices.filter { s[$0] == .waitingForNextPicture }, Array(14..<20) + Array(74..<90))
    }

    func testFirstPictureWordsMatchSRT() {
        XCTAssertEqual(WebStreamPictureWatch.State.waitingForFirstPicture.message,
                       "Connected, but waiting for the sender’s first full picture. If this takes long every time, set the sender’s keyframe interval to 1 second.")
    }

    func testEveryWaitHasWords() {
        XCTAssertNil(WebStreamPictureWatch.State.fine.message)
        for s in [WebStreamPictureWatch.State.noVideoYet, .waitingForFirstPicture, .waitingForNextPicture, .stopped] {
            XCTAssertNotNil(s.message)
        }
    }
}
