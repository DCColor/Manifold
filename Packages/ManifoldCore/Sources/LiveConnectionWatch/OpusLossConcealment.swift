//
//  OpusLossConcealment.swift
//  LiveConnectionWatch
//
//  What plays in the place of an Opus packet that never came (docs/BUGS.md, "a lost Opus packet plays as 20 ms of digital
//  silence"). The sound itself is the decoder's: an Opus packet with a header and no data means "nothing was received for
//  this long" (RFC 6716 §4.4, and §3.2.1's zero-length frame), and Apple's decoder answers it by carrying on the sound before
//  it, and joins the next real packet to that. Measured 2027-01-01 through `AudioConverter`: exactly the frames asked
//  for, every time. An EMPTY packet (no header) is not the same thing: it returns nothing.
//
//  Here rather than in the app so `swift test` reaches it. No Core Audio: bytes and samples only.
//

public enum OpusLossConcealment {

    /// The packets to decode in place of `frames` missing ones (at 48 kHz): each one a header with no data, in the mode,
    /// bandwidth and channels of `toc`, the last packet's first byte. `covered` is how much they stand for: all of it, or up
    /// to one shortest frame less when the gap is not a whole number of frames.
    public static func packets(toc: UInt8, frames: Int) -> (packets: [(header: UInt8, frames: Int)], covered: Int) {
        let config = toc >> 3
        // RFC 6716 table 2: (the mode's first config at this bandwidth, its frame sizes). 40 and 60 ms are left out: two or
        // three 20 ms ones are the same sound.
        let base: UInt8, sizes: [Int]
        switch config {
        case 0..<12: base = config & ~3; sizes = [480, 960]
        case 12..<16: base = config & ~1; sizes = [480, 960]
        default: base = config & ~3; sizes = [120, 240, 480, 960]
        }
        var out: [(header: UInt8, frames: Int)] = [], left = max(0, frames)
        while let k = sizes.lastIndex(where: { $0 <= left }) {
            out.append(((base + UInt8(k)) << 3 | toc & 0x04, sizes[k]))   // code 0: one frame
            left -= sizes[k]
        }
        return (out, max(0, frames) - left)
    }

    /// The level of made-up sound over a gap, and of the real sound that follows it.
    ///
    /// Up to `holdFrames` it is the decoder's own, which already falls away. Then it fades out: past about 100 ms the decoder turns to
    /// noise, which sounds worse than nothing. Real sound after a fade comes back over `returnFrames`, so a long gap has no
    /// hard edge at either end. A gap of up to 60 ms touches no real sample.
    public struct Level: Sendable {
        public static let holdFrames = 2_880      // 60 ms at 48 kHz
        public static let fadeFrames = 1_920      // 40 ms
        public static let returnFrames = 240      // 5 ms

        private var hidden = 0
        private var gain: Float = 1

        public init() {}

        /// Whether the next real sound needs `applyReal`. False for all but the first after a long gap.
        public var isReturning: Bool { gain < 1 }

        public mutating func applyHidden(_ samples: inout [Int32], channels: Int) {
            guard channels > 0 else { return }
            for f in 0..<(samples.count / channels) {
                let past = hidden + f - Self.holdFrames
                gain = past < 0 ? 1 : max(0, 1 - Float(past + 1) / Float(Self.fadeFrames))
                if gain < 1 { Self.scale(&samples, frame: f, channels: channels, by: gain) }
            }
            hidden += samples.count / channels
        }

        public mutating func applyReal(_ samples: inout [Int32], channels: Int) {
            guard channels > 0 else { return }
            for f in 0..<(samples.count / channels) where gain < 1 {
                gain = min(1, gain + 1 / Float(Self.returnFrames))
                Self.scale(&samples, frame: f, channels: channels, by: gain)
            }
        }

        /// A real packet arrived: the next gap is a new one.
        public mutating func endGap() { hidden = 0 }

        private static func scale(_ s: inout [Int32], frame: Int, channels: Int, by gain: Float) {
            guard gain < 1 else { return }
            for c in 0..<channels { s[frame * channels + c] = Int32(Double(s[frame * channels + c]) * Double(gain)) }
        }
    }
}
