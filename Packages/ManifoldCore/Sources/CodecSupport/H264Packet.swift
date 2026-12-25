//
//  H264Packet.swift — one H.264 packet as an MXF holds it (Annex B: start codes, parameter sets with the frame), split for
//  VideoToolbox, which takes the parameter sets apart and each slice behind its length (docs/XAVC_MXF_PLAN.md §3.3).
//

import Foundation

public struct H264Packet {
    /// NAL units as ranges into the packet, start codes and trailing zeros excluded.
    public private(set) var sps: [Range<Int>] = []
    public private(set) var pps: [Range<Int>] = []
    /// Slices and SEI, in order: what the decoder is given. Delimiters and filler are dropped.
    public private(set) var payload: [Range<Int>] = []
    public private(set) var hasSlice = false

    public init(_ bytes: UnsafeRawBufferPointer) {
        var start: Int?
        func close(_ end: Int, _ me: inout H264Packet) {
            guard let s = start else { return }
            var e = end
            while e > s, bytes[e - 1] == 0 { e -= 1 }
            guard e > s else { return }
            switch bytes[s] & 0x9F {                    // forbidden_zero_bit and nal_unit_type
            case 1, 5: me.payload.append(s..<e); me.hasSlice = true
            case 6: me.payload.append(s..<e)
            case 7: me.sps.append(s..<e)
            case 8: me.pps.append(s..<e)
            default: break
            }
        }
        guard let base = bytes.baseAddress else { return }
        var i = 2
        while i < bytes.count, let hit = memchr(base + i, 1, bytes.count - i) {
            let at = base.distance(to: UnsafeRawPointer(hit))
            if bytes[at - 1] == 0, bytes[at - 2] == 0 {
                close(at - 2, &self)
                start = at + 1
                i = at + 3                              // the next start code needs two zeros first
            } else {
                i = at + 1
            }
        }
        close(bytes.count, &self)
    }

    /// The payload's size with a 4-byte length before each unit.
    public var lengthPrefixedCount: Int { payload.reduce(0) { $0 + 4 + $1.count } }

    /// Writes the payload, each unit behind its 4-byte length. `out` holds `lengthPrefixedCount` bytes.
    public func writeLengthPrefixed(from bytes: UnsafeRawBufferPointer, to out: UnsafeMutableRawPointer) {
        var o = 0
        for r in payload {
            out.storeBytes(of: UInt32(r.count).bigEndian, toByteOffset: o, as: UInt32.self)
            memcpy(out + o + 4, bytes.baseAddress! + r.lowerBound, r.count)
            o += 4 + r.count
        }
    }
}
