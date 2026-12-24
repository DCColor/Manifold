//
//  MXFWholeFile.swift — whether an MXF still has its end (docs/BUGS.md, "a file that stops decoding partway").
//
//  WHY POSITION ALONE CAN'T SAY. libav reports a truncated file as a clean end of file, so `LibavReadTracker` compares the last
//  frame's time with the declared end. In an MXF with no usable index table libav seeks by bit rate and labels what it lands
//  on with the time it was asked for: measured 2026-12-23, a seek to 4 s of a truncated file gave its early frames, labeled from
//  4 s. A whole file read after such a seek could seem to stop short. An MXF's writer closes it with a footer partition or a
//  Random Index Pack (SMPTE ST 377-1 §7.4, §12), the last things in the file, so finding either proves nothing is missing.
//
//  Foundation only: a leaf target, as `MXFEssenceCoding`.
//

import Foundation

public enum MXFWholeFile {
    private static let randomIndexKey: [UInt8] = [0x06, 0x0e, 0x2b, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0d, 0x01, 0x02, 0x01, 0x01, 0x11, 0x01, 0x00]

    /// True when the footer partition is where the header says, or the file ends in a Random Index Pack. False when neither
    /// is there: truncated, still being written, or never closed. `read(offset, count)` gives up to `count` bytes.
    public static func isWhole(size: Int, read: (Int, Int) -> [UInt8]?) -> Bool {
        if let tail = read(size - 4, 4), tail.count == 4 {
            let length = tail.reduce(0) { $0 << 8 | Int($1) }
            if length >= 20, length <= size, let key = read(size - length, 16), MXFEssenceCoding.equalIgnoringVersion(key, randomIndexKey) {
                return true
            }
        }
        guard let head = read(0, MXFEssenceCoding.maxRunIn + 1024), let footer = MXFEssenceCoding.footerPartition(in: head),
              footer > 0, footer <= size - 16, let key = read(footer, 16), key.count == 16 else { return false }
        return Array(key[0..<13]) == MXFEssenceCoding.partitionPrefix && key[13] == 0x04
    }

    public static func isWhole(url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url), let size = try? h.seekToEnd() else { return false }
        defer { try? h.close() }
        return isWhole(size: Int(size)) { offset, count in
            guard offset >= 0, (try? h.seek(toOffset: UInt64(offset))) != nil else { return nil }
            return (try? h.read(upToCount: count)).map { [UInt8]($0) }
        }
    }
}
