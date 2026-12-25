//
//  MXFCameraColor.swift — what a Sony camera wrote in an MXF about its color: the picture descriptor's private labels, and the
//  camera metadata's own words (docs/XAVC_MXF_PLAN.md §4.2 and §5.4).
//
//  WHAT IS READ. The KLV items before the first essence element: 0x3210 (transfer) and 0x3219 (primaries) in the header's local
//  sets, and Sony's `NonRealTimeMeta` XML. The XML sits under a different key in HD and 4K BURANO clips, so any item may hold it.
//  Large items are stepped over, so this reads tens of KB, never the essence.
//
//  WHAT IS NAMED. Only what real files showed: S-Log3 and S-Gamut3.Cine. Another label of Sony's is "Sony private label".
//

import Foundation

public struct MXFCameraColor: Equatable, Sendable {
    /// The descriptor's labels, 16 bytes each.
    public var transferLabel: [UInt8]?
    public var primariesLabel: [UInt8]?
    /// The metadata's `CaptureGammaEquation` and `CaptureColorPrimaries`: "s-log3-cine", "s-gamut3-cine".
    public var gamma: String?
    public var gamut: String?

    public init(transferLabel: [UInt8]? = nil, primariesLabel: [UInt8]? = nil, gamma: String? = nil, gamut: String? = nil) {
        self.transferLabel = transferLabel; self.primariesLabel = primariesLabel; self.gamma = gamma; self.gamut = gamut
    }

    public static let sLog3: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x06, 0x0e, 0x06, 0x04, 0x01, 0x01, 0x01, 0x06, 0x05]
    public static let sGamut3Cine: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x06, 0x0e, 0x06, 0x04, 0x01, 0x01, 0x03, 0x01, 0x05]

    /// Whether the label or the metadata says S-Log (any of them): the one case where the stream's full-range flag is believed over
    /// the MXF's limited one (`MXFRange`).
    public var isSLog: Bool {
        Self.same(transferLabel, Self.sLog3) || gamma?.lowercased().hasPrefix("s-log") == true
    }

    /// For the Inspector; nil when Sony said nothing.
    public var transferName: String? {
        if Self.same(transferLabel, Self.sLog3) || ["s-log3", "s-log3-cine"].contains(gamma?.lowercased()) { return "S-Log3" }
        return Self.isSony(transferLabel) ? "Sony private label" : nil
    }
    public var primariesName: String? {
        if Self.same(primariesLabel, Self.sGamut3Cine) || gamut?.lowercased() == "s-gamut3-cine" { return "S-Gamut3.Cine" }
        return Self.isSony(primariesLabel) ? "Sony private label" : nil
    }

    private static func same(_ a: [UInt8]?, _ b: [UInt8]) -> Bool { a.map { MXFEssenceCoding.equalIgnoringVersion($0, b) } ?? false }
    /// Sony's own registration, 0e.06.
    private static func isSony(_ ul: [UInt8]?) -> Bool { ul.map { $0.count == 16 && $0[8] == 0x0e && $0[9] == 0x06 } ?? false }

    // MARK: - Reading

    /// An item larger than this is stepped over: an index table, or fill. The XML is about 3.5 KB.
    static let maxItem = 256 << 10
    static let maxItems = 4096

    /// `read(offset, count)` returns up to `count` bytes from `offset`, as `MXFEssenceCoding.pictureEssenceCodings` takes it.
    public static func read(read: (Int, Int) -> Data?) -> MXFCameraColor {
        var out = MXFCameraColor()
        guard var chunk = read(0, MXFEssenceCoding.maxRunIn + 1024).map({ [UInt8]($0) }),
              let pack = MXFEssenceCoding.headerPartitionPack(in: chunk) else { return out }
        var base = 0
        /// Up to `count` bytes at `at`, from the chunk in hand when it holds them all.
        func bytes(_ at: Int, _ count: Int) -> ArraySlice<UInt8> {
            if at < base || at + count > base + chunk.count {
                chunk = read(at, max(count, 65_536)).map { [UInt8]($0) } ?? []; base = at
            }
            return chunk[(at - base)..<min(at - base + count, chunk.count)]
        }
        var at = pack.metadataStart
        for _ in 0..<maxItems {
            let head = Array(bytes(at, 25))
            guard head.count >= 17, head[0..<4] == [0x06, 0x0e, 0x2b, 0x34],
                  Array(head[0..<12]) != MXFEssenceCoding.essencePrefix,
                  let (length, lengthSize) = MXFEssenceCoding.berLength(head, at: 16) else { break }
            let value = at + 16 + lengthSize
            let isFill = head[4..<7] == [0x01, 0x01, 0x01] && head[8..<12] == [0x03, 0x01, 0x02, 0x10]
            if !isFill, length <= maxItem {
                let v = Array(bytes(value, length))
                if head[4] == 0x02, head[5] == 0x53 { labels(v, into: &out) }
                metadata(v, into: &out)
            }
            at = value + length
        }
        return out
    }

    public static func read(url: URL) -> MXFCameraColor {
        guard let h = try? FileHandle(forReadingFrom: url) else { return MXFCameraColor() }
        defer { try? h.close() }
        return read { offset, count in
            guard (try? h.seek(toOffset: UInt64(offset))) != nil else { return nil }
            return (try? h.read(upToCount: count)) ?? nil
        }
    }

    /// The first picture descriptor's labels: a local set of 2-byte tags and lengths.
    private static func labels(_ v: [UInt8], into out: inout MXFCameraColor) {
        var j = 0
        while j + 4 <= v.count {
            let tag = Int(v[j]) << 8 | Int(v[j + 1]), n = Int(v[j + 2]) << 8 | Int(v[j + 3])
            guard j + 4 + n <= v.count else { return }
            if n == 16 {
                let ul = Array(v[(j + 4)..<(j + 20)])
                if tag == 0x3210, out.transferLabel == nil { out.transferLabel = ul }
                if tag == 0x3219, out.primariesLabel == nil { out.primariesLabel = ul }
            }
            j += 4 + n
        }
    }

    private static func metadata(_ v: [UInt8], into out: inout MXFCameraColor) {
        let d = Data(v)
        guard d.range(of: Data("NonRealTimeMeta".utf8)) != nil else { return }
        func value(_ name: String) -> String? {
            guard let key = d.range(of: Data("\"\(name)\"".utf8)),
                  let open = d.range(of: Data("value=\"".utf8), in: key.upperBound..<min(key.upperBound + 64, d.count)),
                  let close = d.range(of: Data("\"".utf8), in: open.upperBound..<min(open.upperBound + 64, d.count)) else { return nil }
            return String(data: d[open.upperBound..<close.lowerBound], encoding: .utf8)
        }
        out.gamma = out.gamma ?? value("CaptureGammaEquation")
        out.gamut = out.gamut ?? value("CaptureColorPrimaries")
    }
}

/// Which range an H.264 MXF's picture is in (decided 2026-12-25; evidence in docs/XAVC_MXF_PLAN.md §4.2). The MXF's tag, except that a
/// full-range stream is believed over a limited MXF when the footage is S-Log. With no MXF tag, the stream's flag.
///
/// ⚠️ NOT THE PIXEL FORMAT'S QUESTION. VideoToolbox converts by the stream's flag alone, so the format follows that
/// (`MXFH264.decoderFullRange`) and the buffer holds the file's own codes whatever this answers.
public struct MXFRange: Equatable, Sendable {
    /// nil: neither says.
    public let fullRange: Bool?
    /// For the readout's Tags line when the two disagree.
    public let note: String?

    /// `container` and `stream`: true full, false limited, nil not stated.
    public static func resolve(container: Bool?, stream: Bool?, sLog: Bool) -> MXFRange {
        guard let container else { return MXFRange(fullRange: stream, note: nil) }
        guard let stream, stream != container else { return MXFRange(fullRange: container, note: nil) }
        func word(_ full: Bool) -> String { full ? "full" : "limited" }
        let said = "the MXF says \(word(container)) range, the stream says \(word(stream))"
        return stream && sLog ? MXFRange(fullRange: true, note: said + "; the footage is S-Log, so full is used")
                              : MXFRange(fullRange: container, note: said + "; the MXF is used")
    }
}
