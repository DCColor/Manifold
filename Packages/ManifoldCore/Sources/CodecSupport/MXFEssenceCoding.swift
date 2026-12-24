//
//  MXFEssenceCoding.swift — the Picture Essence Coding label of an MXF that libav could not name, read from the file's header
//  (docs/BUGS.md, "a camera-raw MXF says 'an unrecognized codec' — name Sony X-OCN", 0.9.7).
//
//  libav n8.1 has no Sony entry in its MXF codec table, so a Sony Venice X-OCN clip opens with codec id NONE, and the window said
//  "an unrecognized codec". libav prints the essence coding UL only to its log, never to the stream's metadata, so Manifold reads it
//  itself, and only after libav has refused the file (`FrameEngine`, the failed open).
//
//  WHAT IS READ. The header partition only: the partition pack (SMPTE ST 377-1 §7.1), then its header metadata, at most
//  HeaderByteCount bytes plus a KAG's slack, capped at `maxHeaderBytes`. The scan stops at the first body partition or essence
//  element. In each local set (key byte 6 = 0x53: 2-byte tags, 2-byte lengths) it takes the static tag 0x3201, Picture Essence
//  Coding, when it is 16 bytes. Never the essence, never the whole file.
//
//  WHAT IS NAMED. Only labels seen in a real file. Sony's X-OCN label from three Venice clips (Robbie's lens tests, 2026-12-04),
//  compared as SMPTE labels compare, without the version byte (byte 8): "Sony X-OCN". Another label in the same Sony family
//  (0e.06.04.01.02.06.…): "Sony camera raw", never a guessed format. Anything else: nil, and the banner keeps libav's wording.
//  Stdlib and Foundation only: a leaf target, so `swift test` runs it without ManifoldCore.
//

import Foundation

public enum MXFEssenceCoding {

    /// What a recognized label is.
    public enum CameraRaw: Equatable, Sendable {
        /// Sony X-OCN, the label seen in Venice clips.
        case sonyXOCN
        /// Another label in Sony's X-OCN family: Sony camera raw, format not named.
        case sonyCameraRaw

        public var name: String {
            switch self {
            case .sonyXOCN: return "Sony X-OCN"
            case .sonyCameraRaw: return "Sony camera raw"
            }
        }

        /// The window's banner. No "yet": camera raw is not on the roadmap (the wording rule in `UnsupportedCodec.message`).
        public var message: String {
            switch self {
            case .sonyXOCN: return "This file is Sony X-OCN (raw), which Manifold doesn’t play."
            case .sonyCameraRaw: return "This file is Sony camera raw, which Manifold doesn’t play."
            }
        }
    }

    /// Sony X-OCN's Picture Essence Coding label, as the three Venice clips carry it (byte 8, the version, is 0x06 there and ignored).
    public static let sonyXOCN: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x04, 0x01, 0x01, 0x06,
                                           0x0e, 0x06, 0x04, 0x01, 0x02, 0x06, 0x05, 0x01]
    /// The bytes after the version that every label in that Sony family shares (Sony's registration 0e.06, then 04.01.02.06).
    static let sonyRawFamily: [UInt8] = [0x0e, 0x06, 0x04, 0x01, 0x02, 0x06]

    /// The most header this reads: the Venice clips' header metadata is 16,896 bytes; 8 MiB is any real header with room.
    public static let maxHeaderBytes = 8 << 20
    /// SMPTE ST 377-1 allows a run-in of under 64 KiB before the header partition pack.
    static let maxRunIn = 65_536
    /// Read after HeaderByteCount for KLV fill a writer counted outside it.
    static let kagSlack = 65_536

    // MARK: - Recognizing a label

    /// The camera-raw format a Picture Essence Coding label names, or nil.
    public static func recognize(_ ul: [UInt8]) -> CameraRaw? {
        guard ul.count == 16, ul[0..<4] == [0x06, 0x0e, 0x2b, 0x34], ul[4] == 0x04 else { return nil }
        if equalIgnoringVersion(ul, sonyXOCN) { return .sonyXOCN }
        if Array(ul[8..<14]) == sonyRawFamily { return .sonyCameraRaw }
        return nil
    }

    /// The first recognized label among `uls`.
    public static func recognize(any uls: [[UInt8]]) -> CameraRaw? {
        uls.lazy.compactMap { recognize($0) }.first
    }

    /// SMPTE ST 336: two labels are the same label when every byte but the version (byte 8, index 7) matches.
    public static func equalIgnoringVersion(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        a.count == 16 && b.count == 16 && a.indices.allSatisfy { $0 == 7 || a[$0] == b[$0] }
    }

    /// A label as the log writes it: `06.0e.2b.34.…`.
    public static func dotted(_ ul: [UInt8]) -> String {
        ul.map { String(format: "%02x", $0) }.joined(separator: ".")
    }

    // MARK: - Reading the header

    /// The Picture Essence Coding labels in an MXF's header metadata, in file order. `read(offset, count)` returns up to `count` bytes
    /// from `offset` (fewer at the end of the file, nil on an error). Reads the first 64 KiB, then at most the header partition.
    /// Empty when there is no header partition pack or no label.
    public static func pictureEssenceCodings(read: (Int, Int) -> Data?) -> [[UInt8]] {
        guard let first = read(0, maxRunIn + 1024).map({ [UInt8]($0) }),
              let pack = headerPartitionPack(in: first) else { return [] }
        let end = pack.metadataStart + pack.headerByteCount + kagSlack
        guard pack.headerByteCount > 0 else { return [] }   // HeaderByteCount is at most maxHeaderBytes (headerPartitionPack)
        let bytes: [UInt8]
        if end <= first.count {
            bytes = first
        } else {
            guard let rest = read(first.count, end - first.count) else { return [] }
            bytes = first + [UInt8](rest)
        }
        return labels(in: bytes, from: pack.metadataStart, to: min(end, bytes.count))
    }

    /// The labels in a file on disk, read through a `FileHandle` (never more than the header partition). Empty if it can't be read.
    public static func pictureEssenceCodings(url: URL) -> [[UInt8]] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        return pictureEssenceCodings { offset, count in
            do {
                try h.seek(toOffset: UInt64(offset))
                return try h.read(upToCount: count) ?? Data()
            } catch { return nil }
        }
    }

    // MARK: - KLV

    static let partitionPrefix: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0d, 0x01, 0x02, 0x01, 0x01]
    private static let essencePrefix: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x01, 0x02, 0x01, 0x01, 0x0d, 0x01, 0x03, 0x01]

    /// The header partition pack: the first partition pack key (byte 14 = 0x02, header) within the run-in limit. Returns where its
    /// header metadata starts (the byte after the pack) and its HeaderByteCount.
    static func headerPartitionPack(in b: [UInt8]) -> (metadataStart: Int, headerByteCount: Int)? {
        let limit = min(b.count - 16, maxRunIn)
        guard limit >= 0 else { return nil }
        for i in 0...limit where b[i] == 0x06 && Array(b[i..<i + 13]) == partitionPrefix && b[i + 13] == 0x02 {
            guard let (len, lenSize) = berLength(b, at: i + 16) else { return nil }
            let value = i + 16 + lenSize
            // MajorVersion 2, MinorVersion 2, KAGSize 4, ThisPartition 8, PreviousPartition 8, FooterPartition 8, HeaderByteCount 8.
            guard len >= 40, value + 40 <= b.count else { return nil }
            let hbc = b[(value + 32)..<(value + 40)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard hbc <= UInt64(maxHeaderBytes) else { return nil }
            return (value + len, Int(hbc))
        }
        return nil
    }

    /// The header partition pack's FooterPartition as an offset into the file (the pack counts from itself, after any run-in);
    /// 0 when the writer never filled it in, nil when there is no header partition pack.
    static func footerPartition(in b: [UInt8]) -> Int? {
        let limit = min(b.count - 16, maxRunIn)
        guard limit >= 0, let i = (0...limit).first(where: { b[$0] == 0x06 && Array(b[$0..<$0 + 13]) == partitionPrefix && b[$0 + 13] == 0x02 }),
              let (len, lenSize) = berLength(b, at: i + 16) else { return nil }
        let at = i + 16 + lenSize + 24
        guard len >= 32, at + 8 <= b.count else { return nil }
        let footer = b[at..<at + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard footer > 0 else { return 0 }
        return footer < UInt64(Int.max / 2) ? i + Int(footer) : nil
    }

    /// Every 16-byte static tag 0x3201 in the local sets between `start` and `end`, stopping at a later partition pack or an
    /// essence element.
    static func labels(in b: [UInt8], from start: Int, to end: Int) -> [[UInt8]] {
        var out: [[UInt8]] = []
        var i = start
        while i + 17 <= end {
            guard b[i..<i + 4] == [0x06, 0x0e, 0x2b, 0x34] else { break }   // not a KLV key: the header is not where it was said to be
            // A partition pack (byte 14: 0x02 header, 0x03 body, 0x04 footer; the primer pack shares the prefix with 0x05) or essence.
            if Array(b[i..<i + 13]) == partitionPrefix && (0x02...0x04).contains(b[i + 13]) { break }
            if Array(b[i..<i + 12]) == essencePrefix { break }
            guard let (len, lenSize) = berLength(b, at: i + 16) else { break }
            let value = i + 16 + lenSize
            guard len >= 0, value + len <= end else { break }
            if b[i + 4] == 0x02 && b[i + 5] == 0x53 {   // a local set: 2-byte tag, 2-byte length
                var j = value
                while j + 4 <= value + len {
                    let tag = Int(b[j]) << 8 | Int(b[j + 1]), n = Int(b[j + 2]) << 8 | Int(b[j + 3])
                    guard j + 4 + n <= value + len else { break }
                    if tag == 0x3201, n == 16 { out.append(Array(b[(j + 4)..<(j + 20)])) }
                    j += 4 + n
                }
            }
            i = value + len
        }
        return out
    }

    /// A BER length at `at`: (length, bytes it took). Short form, or long form of up to 8 bytes.
    static func berLength(_ b: [UInt8], at: Int) -> (Int, Int)? {
        guard at < b.count else { return nil }
        let first = b[at]
        if first < 0x80 { return (Int(first), 1) }
        let n = Int(first & 0x7f)
        guard n >= 1, n <= 8, at + n < b.count else { return nil }
        let v = b[(at + 1)...(at + n)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard v <= UInt64(Int32.max) else { return nil }
        return (Int(v), 1 + n)
    }
}
