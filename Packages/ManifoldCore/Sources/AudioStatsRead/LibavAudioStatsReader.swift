//
//  LibavAudioStatsReader.swift — every audio track of an MXF, or a libav-routed .mov, measured in one pass
//  (docs/AUDIO_STATS_PLAN.md §4).
//
//  ⚠️ ITS OWN AVFormatContext, NEVER THE PLAYBACK ENGINE'S. Opened, read to the end and closed here, as `ChapterReader`
//  does: no `FrameEngine`, no `LibavAudioSource`, no renderer, tap or pump queue. Call it off the main thread.
//
//  ONE PASS FOR ALL TRACKS. Every audio stream gets its own decoder and every packet goes to its stream's, so a 16-track
//  MXF is read once, not 16 times. Video and data streams are discarded at the demuxer (`AVDISCARD_ALL`): their packets
//  are still on the disk between the audio, but are never handed out.
//
//  NO swresample. Stats need no resampling or interleaving: each decoded `AVFrame` is read in its own sample format
//  (u8, s16, s32, flt, dbl, packed or planar) and scaled to ±1.0 by `TrackAccumulator`.
//
//  What FFmpeg's command line does, this does, so astats agrees: `pkt_timebase` set (the decoder needs it to apply AAC
//  priming and edit-list skips, which libav does itself unless told not to), packets the decoder rejects are counted and
//  stepped over, and each decoder is drained at the end.
//
//  ⚠️ PRIVACY: nothing here logs. The caller logs counts, never a name or path.
//

import Foundation
import CFFmpeg
import AudioStats

public enum LibavAudioStatsReader {

    /// Progress is `fraction` in 0…1: the furthest audio timestamp decoded ÷ the file's duration. Called at most once per
    /// 0.5 % of progress, on the calling thread. `isCancelled` is asked after every packet.
    public static func scan(url: URL,
                            progress: (Double) -> Void = { _ in },
                            isCancelled: () -> Bool = { false }) throws -> AudioStatsResult {
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        let openRC = avformat_open_input(&ctx, url.path, nil, nil)
        guard openRC == 0, let fmt = ctx else { throw AudioStatsScanError.open(code: Int(openRC)) }
        defer { avformat_close_input(&ctx) }
        let infoRC = avformat_find_stream_info(fmt, nil)
        guard infoRC >= 0 else { throw AudioStatsScanError.open(code: Int(infoRC)) }

        // One decoder per audio stream, in stream order (the Inspector's track order).
        var tracks: [Track] = []
        var byStream: [Int32: Int] = [:]
        defer { for t in tracks { t.free() } }
        for i in 0..<Int(fmt.pointee.nb_streams) {
            guard let st = fmt.pointee.streams[i] else { continue }
            let par = st.pointee.codecpar!
            guard par.pointee.codec_type == AVMEDIA_TYPE_AUDIO else {
                st.pointee.discard = AVDISCARD_ALL
                continue
            }
            let t = Track(stream: st)
            byStream[Int32(i)] = tracks.count
            tracks.append(t)
        }
        guard !tracks.isEmpty else { throw AudioStatsScanError.noAudio }

        guard let pkt = av_packet_alloc() else { throw AudioStatsScanError.read(code: -12) }
        var pktOpt: UnsafeMutablePointer<AVPacket>? = pkt
        defer { av_packet_free(&pktOpt) }
        guard let frame = av_frame_alloc() else { throw AudioStatsScanError.read(code: -12) }
        var frameOpt: UnsafeMutablePointer<AVFrame>? = frame
        defer { av_frame_free(&frameOpt) }

        let duration = fmt.pointee.duration > 0 ? Double(fmt.pointee.duration) / Double(AV_TIME_BASE) : 0
        var reported = 0.0

        while true {
            if isCancelled() { throw AudioStatsScanError.canceled }
            let rc = av_read_frame(fmt, pkt)
            if rc == errEOF { break }
            if rc < 0 { throw AudioStatsScanError.read(code: Int(rc)) }
            defer { av_packet_unref(pkt) }
            guard let index = byStream[pkt.pointee.stream_index] else { continue }
            let t = tracks[index]
            guard t.codecCtx != nil else { continue }
            t.send(pkt, frame: frame)

            if duration > 0, pkt.pointee.pts != Int64.min {
                let tb = t.stream.pointee.time_base
                let start = t.stream.pointee.start_time == Int64.min ? 0 : t.stream.pointee.start_time
                let sec = Double(pkt.pointee.pts - start) * Double(tb.num) / Double(tb.den)
                let f = min(max(sec / duration, 0), 1)
                if f - reported >= 0.005 { reported = f; progress(f) }
            }
        }
        for t in tracks where t.codecCtx != nil { t.send(nil, frame: frame) }   // drain
        progress(1)

        return AudioStatsResult(route: .libav, tracks: tracks.map(\.result))
    }

    // AVERROR codes are macros that do not import: AVERROR(EAGAIN) = −EAGAIN, AVERROR_EOF = −FFERRTAG('E','O','F',' ')
    // (as `LibavFrameSource`).
    static let errEAGAIN: Int32 = -Int32(EAGAIN)
    static let errEOF: Int32 = {
        let tag = UInt32(UInt8(ascii: "E")) | (UInt32(UInt8(ascii: "O")) << 8)
            | (UInt32(UInt8(ascii: "F")) << 16) | (UInt32(UInt8(ascii: " ")) << 24)
        return -Int32(bitPattern: tag)
    }()

    /// One audio stream: its decoder, its accumulator, or why it cannot be measured.
    private final class Track {
        let stream: UnsafeMutablePointer<AVStream>
        let codec: String
        var codecCtx: UnsafeMutablePointer<AVCodecContext>?
        var acc: TrackAccumulator?
        var unmeasurable: TrackStats.Unmeasurable?
        var decodeErrors = 0
        var naming: [Int32]?

        init(stream: UnsafeMutablePointer<AVStream>) {
            self.stream = stream
            let par = stream.pointee.codecpar!
            codec = String(cString: avcodec_get_name(par.pointee.codec_id))
            guard let dec = avcodec_find_decoder(par.pointee.codec_id) else {
                unmeasurable = .noDecoder
                stream.pointee.discard = AVDISCARD_ALL
                return
            }
            var c = avcodec_alloc_context3(dec)
            guard let ctx = c, avcodec_parameters_to_context(ctx, par) >= 0 else {
                avcodec_free_context(&c)
                unmeasurable = .decoderOpen
                stream.pointee.discard = AVDISCARD_ALL
                return
            }
            ctx.pointee.pkt_timebase = stream.pointee.time_base
            guard avcodec_open2(ctx, dec, nil) >= 0 else {
                avcodec_free_context(&c)
                unmeasurable = .decoderOpen
                stream.pointee.discard = AVDISCARD_ALL
                return
            }
            codecCtx = ctx
        }

        func free() {
            if codecCtx != nil { avcodec_free_context(&codecCtx) }
        }

        /// One packet in (nil drains), every frame it releases out to the accumulator.
        func send(_ pkt: UnsafeMutablePointer<AVPacket>?, frame: UnsafeMutablePointer<AVFrame>) {
            guard let ctx = codecCtx, unmeasurable == nil else { return }
            let s = avcodec_send_packet(ctx, pkt)
            if s < 0, s != LibavAudioStatsReader.errEAGAIN, s != LibavAudioStatsReader.errEOF { decodeErrors += 1; return }
            while true {
                let r = avcodec_receive_frame(ctx, frame)
                if r == LibavAudioStatsReader.errEAGAIN || r == LibavAudioStatsReader.errEOF { return }
                if r < 0 { decodeErrors += 1; return }
                accumulate(frame)
                av_frame_unref(frame)
                if unmeasurable != nil { return }
            }
        }

        private func accumulate(_ frame: UnsafeMutablePointer<AVFrame>) {
            let channels = Int(frame.pointee.ch_layout.nb_channels)
            let n = Int(frame.pointee.nb_samples)
            guard channels > 0 else { return }
            if acc == nil {
                acc = TrackAccumulator(channelCount: channels)
                // The decoded frame's own layout, index by index (native and custom order alike), as LibavAudioSource reads it.
                // An MXF declares no layout (UNSPEC order: every channel AV_CHAN_NONE); FFmpeg's command line then GUESSES one
                // ("Guessed Channel Layout: 7.1"). A guess is not a name: unless every channel is named, none is.
                let ids = withUnsafePointer(to: &frame.pointee.ch_layout) { l in
                    (0..<channels).map { av_channel_layout_channel_from_index(l, UInt32($0)).rawValue }
                }
                naming = ids.allSatisfy { $0 >= 0 } ? ids : nil
            }
            guard acc!.channelCount == channels else { unmeasurable = .channelCountChanged; return }
            guard n > 0 else { return }

            let fmt = AVSampleFormat(rawValue: frame.pointee.format)
            let planar = av_sample_fmt_is_planar(fmt) != 0
            let stride = planar ? 1 : channels
            for ch in 0..<channels {
                // Planar: channel ch is plane ch (extended_data past 8 channels). Packed: plane 0, offset ch.
                guard let base = planar ? frame.pointee.extended_data[ch] : frame.pointee.extended_data[0] else { continue }
                let off = planar ? 0 : ch
                switch fmt {
                case AV_SAMPLE_FMT_U8, AV_SAMPLE_FMT_U8P:
                    acc!.add(channel: ch, UnsafePointer(base) + off, frames: n, stride: stride)
                case AV_SAMPLE_FMT_S16, AV_SAMPLE_FMT_S16P:
                    base.withMemoryRebound(to: Int16.self, capacity: n * stride) {
                        acc!.add(channel: ch, UnsafePointer($0) + off, frames: n, stride: stride)
                    }
                case AV_SAMPLE_FMT_S32, AV_SAMPLE_FMT_S32P:
                    base.withMemoryRebound(to: Int32.self, capacity: n * stride) {
                        acc!.add(channel: ch, UnsafePointer($0) + off, frames: n, stride: stride)
                    }
                case AV_SAMPLE_FMT_FLT, AV_SAMPLE_FMT_FLTP:
                    base.withMemoryRebound(to: Float.self, capacity: n * stride) {
                        acc!.add(channel: ch, UnsafePointer($0) + off, frames: n, stride: stride)
                    }
                case AV_SAMPLE_FMT_DBL, AV_SAMPLE_FMT_DBLP:
                    base.withMemoryRebound(to: Double.self, capacity: n * stride) {
                        acc!.add(channel: ch, UnsafePointer($0) + off, frames: n, stride: stride)
                    }
                default:
                    unmeasurable = .unsupportedSampleFormat
                    return
                }
            }
        }

        var result: TrackStats {
            if let u = unmeasurable { return TrackStats(codec: codec, channels: [], unmeasurable: u, decodeErrors: decodeErrors) }
            // A track that decoded nothing: its declared channels, each with no samples (−∞).
            let stats = acc?.stats
                ?? Array(repeating: ChannelStats(peak: 0, meanSquare: 0, sampleCount: 0),
                         count: Int(stream.pointee.codecpar.pointee.ch_layout.nb_channels))
            return TrackStats(codec: codec, channels: stats, decodeErrors: decodeErrors, naming: naming.map { .ffmpeg($0) })
        }
    }
}
