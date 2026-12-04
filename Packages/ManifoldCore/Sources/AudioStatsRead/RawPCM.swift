//
//  RawPCM.swift — Linear PCM as a file stores it, decoded to ±1.0 (docs/AUDIO_STATS_PLAN.md §2, §4).
//
//  For the AVFoundation route's PCM tracks, which are read with no output settings (the samples as stored), because
//  Apple's conversion maps channels by label (see `AVFoundationAudioStatsReader`). Integers: signed ÷ 2^(bits−1), the most
//  negative exactly −1.0; unsigned (8-bit WAV) (x − 2^(bits−1)) ÷ 2^(bits−1). Floats unscaled. Either endianness; a sample
//  narrower than its container (24 bits in 4 bytes), high- or low-aligned. The same scaling astats uses.
//

import Foundation
import CoreAudio

struct RawPCM {
    let bytes: Int            // container bytes per sample
    let bits: Int             // valid bits
    let isFloat: Bool
    let isSigned: Bool
    let bigEndian: Bool
    let alignedHigh: Bool
    let interleaved: Bool

    init?(_ a: AudioStreamBasicDescription) {
        guard a.mFormatID == kAudioFormatLinearPCM, a.mChannelsPerFrame > 0, a.mBytesPerFrame > 0 else { return nil }
        let f = a.mFormatFlags
        interleaved = f & kAudioFormatFlagIsNonInterleaved == 0
        let perFrame = Int(a.mBytesPerFrame)
        bytes = interleaved ? perFrame / Int(a.mChannelsPerFrame) : perFrame
        bits = Int(a.mBitsPerChannel)
        isFloat = f & kAudioFormatFlagIsFloat != 0
        isSigned = f & kAudioFormatFlagIsSignedInteger != 0
        bigEndian = f & kAudioFormatFlagIsBigEndian != 0
        alignedHigh = f & kAudioFormatFlagIsAlignedHigh != 0
        guard bytes >= 1, bytes <= 8, bits >= 1, bits <= bytes * 8 else { return nil }
        if isFloat { guard (bytes == 4 && bits == 32) || (bytes == 8 && bits == 64) else { return nil } }
    }

    /// Channel `channel` of `frames` frames, `channels` samples per frame, into `out[0..<frames]`.
    func decode(_ p: UnsafeRawPointer, frames: Int, channel: Int, channels: Int, into out: inout [Double]) {
        let stride = bytes * channels
        let shift = alignedHigh ? bytes * 8 - bits : 0
        let scale = 1.0 / Double(UInt64(1) << UInt64(bits - 1))
        for i in 0..<frames {
            let s = p + i * stride + channel * bytes
            var u: UInt64 = 0
            for k in 0..<bytes {
                let byte = UInt64(s.load(fromByteOffset: bigEndian ? k : bytes - 1 - k, as: UInt8.self))
                u = (u << 8) | byte
            }
            if isFloat {
                out[i] = bytes == 4 ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: u))) : Double(bitPattern: u)
                continue
            }
            u >>= UInt64(shift)
            let mask: UInt64 = bits == 64 ? .max : (UInt64(1) << UInt64(bits)) - 1
            u &= mask
            if isSigned {
                // Sign-extend from `bits`.
                let v = bits == 64 ? Int64(bitPattern: u) : Int64(bitPattern: u << UInt64(64 - bits)) >> Int64(64 - bits)
                out[i] = Double(v) * scale
            } else {
                out[i] = (Double(u) - Double(UInt64(1) << UInt64(bits - 1))) * scale
            }
        }
    }
}
