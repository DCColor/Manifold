//
//  AVFoundationAudioStatsReader.swift — every audio track of a file AVFoundation plays (.mp4, .mov, .m4a, .wav, .aif,
//  .mp3, .aac), measured in one pass (docs/AUDIO_STATS_PLAN.md §4).
//
//  ⚠️ ITS OWN AVAssetReader, NEVER THE PLAYBACK ENGINE'S. One reader, one `AVAssetReaderTrackOutput` per audio track,
//  Linear PCM Float32 non-interleaved at the track's own rate and channel count: no resampling and no mixing, so each
//  buffer holds one AudioBuffer per channel. Integer sources reach float exactly (÷ 2^(bits−1)), as astats scales them.
//
//  ROUND-ROBIN READS. One reader with several outputs must be drained across all of them, not one to its end: an output
//  nobody reads stops the others. Each pass takes one buffer from every output still running.
//
//  ⚠️ PRIVACY: nothing here logs.
//

import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import AudioStats

public enum AVFoundationAudioStatsReader {

    public static func scan(url: URL,
                            progress: @escaping (Double) -> Void = { _ in },
                            isCancelled: @escaping () -> Bool = { false }) async throws -> AudioStatsResult {
        let asset = AVURLAsset(url: url)
        let audioTracks: [AVAssetTrack]
        let duration: CMTime
        do {
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
            duration = try await asset.load(.duration)
        } catch {
            throw AudioStatsScanError.open(code: (error as NSError).code)
        }
        guard !audioTracks.isEmpty else { throw AudioStatsScanError.noAudio }

        var codecs: [String] = []
        var pcm: [Bool] = []
        var declared: [[UInt32]?] = []
        for t in audioTracks {
            let fds = (try? await t.load(.formatDescriptions)) ?? []
            codecs.append(fds.first.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? "?")
            pcm.append(fds.count == 1 && CMFormatDescriptionGetMediaSubType(fds[0]) == kAudioFormatLinearPCM)
            declared.append(fds.first.flatMap(ChannelLabels.of(_:)))
        }
        return try read(asset: asset, tracks: audioTracks, codecs: codecs, pcm: pcm, declared: declared,
                        duration: duration.seconds, progress: progress, isCancelled: isCancelled)
    }

    private static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: true,
    ]

    // ⚠️ PCM IS READ AS STORED, NEVER CONVERTED (S3, 2026-12-04). Apple's conversion to float maps channels BY LABEL
    // whenever the source declares a layout, and a file that declares a label twice (a real 3-track `.mov`: track
    // 3 is BR+FR+BC+LFE+UNK+BR; fixture S11, FR+FC+FR) gets its first such channel COPIED into the second: channel 6
    // read −6.76 dBFS where astats reads −∞, with or without `AVChannelLayoutKey`. So a PCM track's output has no
    // settings (the samples as stored, in file order) and `RawPCM` decodes them; its channels are named by the track's
    // declared layout, which is file order by definition. Compressed tracks (AAC, MP3, AC-3) are decoded to float in the
    // decoder's own order (AAC 5.1 is center-first) and named by the decoded buffer's layout; their layouts never repeat
    // a label.

    private static func read(asset: AVURLAsset, tracks: [AVAssetTrack], codecs: [String], pcm: [Bool], declared: [[UInt32]?],
                             duration: Double,
                             progress: (Double) -> Void, isCancelled: () -> Bool) throws -> AudioStatsResult {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw AudioStatsScanError.open(code: (error as NSError).code) }

        // nil output: the reader refused the track (no decoder for it on this Mac).
        var outputs: [AVAssetReaderTrackOutput?] = []
        for (i, t) in tracks.enumerated() {
            let o = AVAssetReaderTrackOutput(track: t, outputSettings: pcm[i] ? nil : settings)
            o.alwaysCopiesSampleData = false
            if reader.canAdd(o) { reader.add(o); outputs.append(o) } else { outputs.append(nil) }
        }
        guard outputs.contains(where: { $0 != nil }) else {
            return AudioStatsResult(route: .avFoundation, tracks: codecs.map {
                TrackStats(codec: $0, channels: [], unmeasurable: .noDecoder)
            })
        }
        guard reader.startReading() else {
            throw AudioStatsScanError.open(code: (reader.error as NSError?)?.code ?? -1)
        }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var accs: [TrackAccumulator?] = Array(repeating: nil, count: tracks.count)
        var namings: [[UInt32]?] = Array(repeating: nil, count: tracks.count)
        var unmeasurable: [TrackStats.Unmeasurable?] = outputs.map { $0 == nil ? .noDecoder : nil }
        var running = outputs.map { $0 != nil }
        var reported = 0.0

        while running.contains(true) {
            for i in outputs.indices where running[i] {
                if isCancelled() { reader.cancelReading(); throw AudioStatsScanError.canceled }
                guard let sb = outputs[i]!.copyNextSampleBuffer() else {
                    running[i] = false
                    continue
                }
                if unmeasurable[i] == nil {
                    if accs[i] == nil { namings[i] = pcm[i] ? declared[i] : ChannelLabels.of(sb) }
                    accumulate(sb, into: &accs[i], unmeasurable: &unmeasurable[i])
                }
                if duration > 0 {
                    let end = CMTimeAdd(CMSampleBufferGetPresentationTimeStamp(sb), CMSampleBufferGetDuration(sb)).seconds
                    let f = min(max(end / duration, 0), 1)
                    if f.isFinite, f - reported >= 0.005 { reported = f; progress(f) }
                }
            }
        }
        if reader.status == .failed {
            throw AudioStatsScanError.read(code: (reader.error as NSError?)?.code ?? -1)
        }
        progress(1)

        let results = tracks.indices.map { i -> TrackStats in
            if let u = unmeasurable[i] { return TrackStats(codec: codecs[i], channels: [], unmeasurable: u) }
            let stats = accs[i]?.stats ?? []
            // Names only when there is one per channel: a layout that disagrees with the buffer names nothing.
            let naming = namings[i].flatMap { $0.count == stats.count ? ChannelNaming.coreAudio($0) : nil }
            return TrackStats(codec: codecs[i], channels: stats, naming: naming)
        }
        return AudioStatsResult(route: .avFoundation, tracks: results)
    }

    private static func accumulate(_ sb: CMSampleBuffer, into acc: inout TrackAccumulator?,
                                   unmeasurable: inout TrackStats.Unmeasurable?) {
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return }
        var block: CMBlockBuffer?
        var sizeNeeded = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil) == noErr else {
            unmeasurable = .unsupportedSampleFormat; return
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: sizeNeeded,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr else {
            unmeasurable = .unsupportedSampleFormat; return
        }
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              let raw = RawPCM(asbd) else { unmeasurable = .unsupportedSampleFormat; return }
        let channels = Int(asbd.mChannelsPerFrame)
        if acc == nil { acc = TrackAccumulator(channelCount: channels) }
        guard acc!.channelCount == channels else { unmeasurable = .channelCountChanged; return }
        // Interleaved: one buffer holding every channel. Non-interleaved: one buffer per channel.
        let perBuffer = raw.interleaved ? channels : 1
        guard buffers.count * perBuffer == channels else { unmeasurable = .unsupportedSampleFormat; return }
        var values = [Double](repeating: 0, count: frames)
        for (bi, b) in buffers.enumerated() {
            guard let data = b.mData else { continue }
            let n = min(frames, Int(b.mDataByteSize) / (raw.bytes * perBuffer))
            for c in 0..<perBuffer {
                raw.decode(UnsafeRawPointer(data), frames: n, channel: c, channels: perBuffer, into: &values)
                values.withUnsafeBufferPointer { acc!.add(channel: bi * perBuffer + c, $0.baseAddress!, frames: n, stride: 1) }
            }
        }
    }

    private static func fourCC(_ v: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) { return String(decoding: bytes, as: UTF8.self) }
        return String(format: "0x%08x", v)
    }
}
