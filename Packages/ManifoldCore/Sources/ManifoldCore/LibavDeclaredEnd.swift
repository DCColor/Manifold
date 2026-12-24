import CFFmpeg
import CodecSupport
import Foundation

/// What a libav pump needs from the open file to know how its read ended: where the file says its stream ends, for
/// `LibavReadTracker`. libav reports a truncated file as a clean end of file, so only this tells the two apart (docs/BUGS.md,
/// "a file that stops decoding partway"). And, for a `.mov`, that the pump reads no stream but its own.
enum LibavDeclaredEnd {
    /// Seconds from the stream's start; nil when the file states none, or when libav estimated it from the file's size and
    /// bit rate (an MXF never closed by its recorder), which says nothing about what is missing.
    static func seconds(_ ctx: UnsafeMutablePointer<AVFormatContext>, _ stream: UnsafeMutablePointer<AVStream>) -> Double? {
        let duration = stream.pointee.duration, base = stream.pointee.time_base
        guard ctx.pointee.duration_estimation_method != AVFMT_DURATION_FROM_BITRATE,
              duration > 0, duration != Int64.min, base.num > 0, base.den > 0 else { return nil }
        var ticks = duration
        // A `.mov` / `.mp4` lists every sample, whole or truncated. The last one listed caps a header duration that runs on
        // past it: that file is long on paper, not missing anything.
        if isMOV(ctx),
           case let count = avformat_index_get_entries_count(stream), count > 0,
           let last = avformat_index_get_entry(stream, count - 1) {
            let first = stream.pointee.start_time == Int64.min ? 0 : stream.pointee.start_time
            ticks = min(ticks, max(last.pointee.timestamp - first, 0))
        }
        return Double(ticks) * Double(base.num) / Double(base.den)
    }

    /// A tracker for one stream of a file libav has open.
    static func tracker(_ ctx: UnsafeMutablePointer<AVFormatContext>, _ stream: UnsafeMutablePointer<AVStream>, url: URL,
                        frameDuration: Double = 0) -> LibavReadTracker {
        let mxf = ctx.pointee.iformat?.pointee.name.map { String(cString: $0).hasPrefix("mxf") } ?? false
        return LibavReadTracker(declaredEnd: seconds(ctx, stream), frameDuration: frameDuration,
                                wholeFile: mxf && MXFWholeFile.isWhole(url: url))
    }

    /// `.mov` / `.mp4`: a pump reads its own stream only. libav's demuxer otherwise reads every stream in turn and ends at the
    /// first sample it can't, so sound cut off at the end of a file stopped the picture as well (measured 2026-12-23: 73 of
    /// 144 frames, all 144 with this). Other containers are left alone. Call again when the stream changes, before the seek.
    static func readOnly(_ index: Int32, of ctx: UnsafeMutablePointer<AVFormatContext>) {
        guard isMOV(ctx) else { return }
        for i in 0..<Int(ctx.pointee.nb_streams) {
            ctx.pointee.streams[i]?.pointee.discard = i == Int(index) ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
    }

    private static func isMOV(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        ctx.pointee.iformat?.pointee.name.map { String(cString: $0).hasPrefix("mov") } ?? false
    }
}
