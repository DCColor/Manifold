//
//  WHEPVideoAnswer.swift
//  Manifold — which video a WHEP server agreed to send, read from its own answer (docs/HEVC_WHEP_PLAN.md §3 F4, §4 Stage 4).
//
//  FROM THE RAW ANSWER, NEVER FROM libdatachannel. `rtcGetTrackDescription` returns the track's own description, which is
//  still our offer after the answer is applied, so until Stage 4 the payload type and the repair agreement were ours.
//
//  WHAT IT IS FOR: a payload type's codec, and whether the server agreed to resend lost packets of that codec. It does not
//  say which codec will arrive: a server was seen to give the same answer whichever it then sent (§3 F1). The first video
//  packet decides that.
//
//  No imports, so `swift test` reaches it.
//

public struct WHEPVideoAnswer: Equatable, Sendable {

    public enum Codec: String, Sendable {
        case h264 = "H264"
        case hevc = "H265"

        /// For the log and the banner.
        public var name: String { self == .h264 ? "H.264" : "HEVC" }
    }

    /// One payload type, and what was agreed for it.
    public struct Format: Equatable, Sendable {
        public let payloadType: Int
        public let codec: Codec
        /// `a=rtcp-fb:<pt> nack`: lost packets are resent on request.
        public let acceptsNack: Bool
        /// `a=rtcp-fb:<pt> nack pli`: a keyframe can be asked for. A different agreement from `nack`.
        public let acceptsPLI: Bool
        /// `sprop-max-don-diff` (RFC 7798 §7.1), HEVC only: above 0, every NAL unit carries a decoding order number.
        public let maxDONDiff: Int

        public init(payloadType: Int, codec: Codec, acceptsNack: Bool, acceptsPLI: Bool, maxDONDiff: Int = 0) {
            self.payloadType = payloadType; self.codec = codec
            self.acceptsNack = acceptsNack; self.acceptsPLI = acceptsPLI; self.maxDONDiff = maxDONDiff
        }
    }

    /// What the answer lists, in its order. Empty: the server is not going to send video Manifold plays.
    public let agreed: [Format]

    /// Every payload type whose codec is known: `agreed`, then our offer's numbers that the answer does not use for
    /// something else. A sender may keep the numbers it was offered (RFC 3264 §6.1) whatever numbers its answer lists. Each
    /// of those carries what the answer agreed for its codec.
    public let formats: [Format]

    /// The answer's video section as received, its ICE and DTLS secrets removed. For the log.
    public let section: [String]

    public init(answer: String, offer: String) {
        let section = Self.videoSection(of: answer)
        let offered = Self.media(Self.videoSection(of: offer), unnamed: [:])
        let offeredCodecs = Dictionary(offered.map { ($0.payloadType, $0.codec) }, uniquingKeysWith: { a, _ in a })

        // Port 0 declines the section (RFC 3264 §6), and an inactive one sends nothing.
        let mLine = section.first.map(Self.fields) ?? []
        let declined = mLine.count < 2 || mLine[1] == "0" || mLine[1].hasPrefix("0/") || section.contains("a=inactive")
        let agreed = declined ? [] : Self.media(section, unnamed: offeredCodecs)

        let named = Set(mLine.dropFirst(3).compactMap { Int($0) }).union(agreed.map(\.payloadType))
        let ours: [Format] = agreed.isEmpty ? [] : offered.filter { !named.contains($0.payloadType) }.map { format in
            let terms = agreed.first { $0.codec == format.codec }
            return Format(payloadType: format.payloadType, codec: format.codec,
                          acceptsNack: terms?.acceptsNack ?? false, acceptsPLI: terms?.acceptsPLI ?? false,
                          maxDONDiff: terms?.maxDONDiff ?? 0)
        }
        self.agreed = agreed
        self.formats = agreed + ours
        self.section = section.map { line in
            for secret in ["a=ice-ufrag", "a=ice-pwd", "a=fingerprint"] where line.hasPrefix(secret) {
                return secret + ":<redacted>"
            }
            return line
        }
    }

    /// One line for the log: "H265 pt 101 nack=yes pli=yes, H264 pt 96 …".
    public var summary: String {
        guard !agreed.isEmpty else { return "no H.264 or H.265" }
        return agreed.map { f in
            "\(f.codec.rawValue) pt \(f.payloadType) nack=\(f.acceptsNack ? "yes" : "NO") pli=\(f.acceptsPLI ? "yes" : "NO")"
                + (f.maxDONDiff > 0 ? " max-don-diff=\(f.maxDONDiff)" : "")
        }.joined(separator: ", ")
    }

    // MARK: - SDP

    /// The first `m=video` section.
    private static func videoSection(of sdp: String) -> [String] { section("video", of: sdp) }

    /// The first section of a media type. SDP ends its lines in CRLF, which is ONE Character in Swift: splitting on "\n" finds
    /// nothing. `isNewline` is true of it, and of a bare LF.
    fileprivate static func section(_ media: String, of sdp: String) -> [String] {
        var out: [String] = []
        for line in sdp.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("m=") {
                if !out.isEmpty { break }
                if line.hasPrefix("m=\(media) ") { out.append(String(line)) }
            } else if !out.isEmpty {
                out.append(String(line))
            }
        }
        return out.map { String($0.reversed().drop(while: \.isWhitespace).reversed()) }
    }

    fileprivate static func fields(_ s: some StringProtocol) -> [String] {
        s.split(whereSeparator: { $0 == " " }).map { String($0) }
    }

    /// The fields after `prefix` on each line that has it.
    fileprivate static func values(_ prefix: String, in section: [String]) -> [[String]] {
        section.filter { $0.hasPrefix(prefix) }.map { fields($0.dropFirst(prefix.count)) }
    }

    /// The H.264 and H.265 formats a section lists, in the order of its `m=` line. A number it lists without an `a=rtpmap`
    /// takes its codec from `unnamed`.
    private static func media(_ section: [String], unnamed: [Int: Codec]) -> [Format] {
        guard let mLine = section.first else { return [] }
        // "a=rtpmap:<pt> <encoding>/<clock>": compared whole, so an "rtx" line is never taken for the codec it repairs.
        var encoding: [Int: String] = [:]
        for f in values("a=rtpmap:", in: section) where f.count >= 2 {
            if let pt = Int(f[0]), encoding[pt] == nil {
                encoding[pt] = String(f[1].prefix(while: { $0 != "/" })).uppercased()
            }
        }
        let feedback = values("a=rtcp-fb:", in: section)
        let parameters = section.filter { $0.hasPrefix("a=fmtp:") }.map { $0.dropFirst("a=fmtp:".count) }

        var seen = Set<Int>()
        return fields(mLine).dropFirst(3).compactMap { text in
            guard let pt = Int(text), (0...127).contains(pt), seen.insert(pt).inserted,
                  let codec = encoding[pt].map({ Codec(rawValue: $0) }) ?? unnamed[pt] else { return nil }
            // `*` means every payload type in this section (RFC 4585 §4.2). Tokens, not substrings: "nack pli" is not "nack".
            let terms = feedback.filter { $0.first == String(pt) || $0.first == "*" }.map { Array($0.dropFirst()) }
            var don = 0
            for line in parameters where codec == .hevc && line.prefix(while: { $0 != " " }) == String(pt) {
                for parameter in line.drop(while: { $0 != " " }).split(separator: ";") {
                    let pair = parameter.split(separator: "=").map { fields($0).joined() }
                    if pair.count == 2, pair[0].lowercased() == "sprop-max-don-diff" { don = max(0, Int(pair[1]) ?? 0) }
                }
            }
            return Format(payloadType: pt, codec: codec, acceptsNack: terms.contains(["nack"]),
                          acceptsPLI: terms.contains(["nack", "pli"]), maxDONDiff: don)
        }
    }
}

/// What a WHEP server agreed for the sound, from the same raw answer and for the same reason as `WHEPVideoAnswer`.
public enum WHEPAudioAnswer {
    /// Whether lost Opus packets are resent on request: `a=rtcp-fb:<pt> nack`, or `*`, on a payload type that is Opus.
    /// "nack pli" is not it. False when the audio is declined.
    public static func acceptsNack(_ answer: String) -> Bool {
        let section = WHEPVideoAnswer.section("audio", of: answer)
        let mLine = section.first.map { WHEPVideoAnswer.fields($0) } ?? []
        guard mLine.count > 3, mLine[1] != "0", !section.contains("a=inactive") else { return false }
        let opus = Set(WHEPVideoAnswer.values("a=rtpmap:", in: section).filter {
            $0.count >= 2 && $0[1].prefix(while: { $0 != "/" }).lowercased() == "opus"
        }.map { $0[0] })
        return WHEPVideoAnswer.values("a=rtcp-fb:", in: section).contains {
            Array($0.dropFirst()).map { $0.lowercased() } == ["nack"] && ($0[0] == "*" ? !opus.isEmpty : opus.contains($0[0]))
        }
    }
}
