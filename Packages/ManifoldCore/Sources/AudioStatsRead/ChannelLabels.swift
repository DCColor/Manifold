//
//  ChannelLabels.swift — the CoreAudio labels of a decoded sample buffer's channels, in buffer order
//  (docs/AUDIO_STATS_PLAN.md §4; why it matters: `ChannelNaming`).
//
//  The same reading rule as `AudioChannelLayoutBridge.labels(fromLayout:size:)` in ManifoldCore, which this target cannot
//  link (no leaf target links ManifoldCore): channel descriptions first, whatever the tag says; otherwise the bitmap or
//  the tag expanded ONCE through AudioFormat. Labels only: role names stay the bridge's, in the app.
//

import Foundation
import CoreMedia
import AudioToolbox

enum ChannelLabels {

    static func of(_ sb: CMSampleBuffer) -> [UInt32]? {
        CMSampleBufferGetFormatDescription(sb).flatMap(of(_:))
    }

    /// A format description's layout: a track's declared one, or a decoded buffer's.
    static func of(_ fmt: CMFormatDescription) -> [UInt32]? {
        var size = 0
        guard let raw = CMAudioFormatDescriptionGetChannelLayout(fmt, sizeOut: &size) else { return nil }
        return labels(UnsafeRawPointer(raw), size: size, expand: true)
    }

    private static var header: Int { MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)! }

    private static func labels(_ raw: UnsafeRawPointer, size: Int, expand: Bool) -> [UInt32]? {
        guard size >= header else { return nil }
        let tag = raw.loadUnaligned(fromByteOffset: 0, as: AudioChannelLayoutTag.self)
        let bitmap = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
        let count = Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let stride = MemoryLayout<AudioChannelDescription>.stride
        if count > 0, size >= header + count * stride {
            return (0..<count).map { raw.advanced(by: header + $0 * stride).loadUnaligned(as: AudioChannelDescription.self).mChannelLabel }
        }
        guard expand else { return nil }
        if tag == kAudioChannelLayoutTag_UseChannelBitmap { return expanded(kAudioFormatProperty_ChannelLayoutForBitmap, bitmap) }
        guard tag != kAudioChannelLayoutTag_UseChannelDescriptions else { return nil }
        return expanded(kAudioFormatProperty_ChannelLayoutForTag, tag)
    }

    private static func expanded(_ property: AudioFormatPropertyID, _ input: UInt32) -> [UInt32]? {
        var value = input
        let inSize = UInt32(MemoryLayout<UInt32>.size)
        var outSize: UInt32 = 0
        guard AudioFormatGetPropertyInfo(property, inSize, &value, &outSize) == noErr, outSize >= UInt32(header) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(outSize))
        var got = outSize
        let status = bytes.withUnsafeMutableBytes { AudioFormatGetProperty(property, inSize, &value, &got, $0.baseAddress!) }
        guard status == noErr else { return nil }
        return bytes.withUnsafeBytes { labels($0.baseAddress!, size: Int(got), expand: false) }
    }
}
