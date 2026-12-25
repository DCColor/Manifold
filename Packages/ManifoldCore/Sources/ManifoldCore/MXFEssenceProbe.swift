import CFFmpeg
import CodecSupport
import FileScan
import Foundation

/// The libav reads behind `MXFVideoEssence` (docs/XAVC_MXF_PLAN.md §3.1), on the context `FileChromaProbe.resolveLibav` has
/// open. Any codec but H.264, HEVC and one libav can't name returns at once, with nothing read from the file.
enum MXFEssenceProbe {

    static func read(_ ctx: UnsafeMutablePointer<AVFormatContext>, videoIndex: Int, url: URL) -> MXFVideoEssence? {
        guard let par = ctx.pointee.streams[videoIndex]?.pointee.codecpar else { return nil }
        let id = par.pointee.codec_id
        guard id == AV_CODEC_ID_H264 || id == AV_CODEC_ID_HEVC || id == AV_CODEC_ID_NONE else { return nil }
        let t0 = CFAbsoluteTimeGetCurrent()
        let extradata = par.pointee.extradata.map {
            Array(UnsafeBufferPointer(start: $0, count: Int(par.pointee.extradata_size)))
        } ?? []
        let essence = MXFVideoEssence.read(
            codecName: String(cString: avcodec_get_name(id)),
            codings: { MXFEssenceCoding.pictureEssenceCodings(url: url) },
            extradata: extradata,
            packet: { firstPacket(ctx, videoIndex: videoIndex) },
            containerInterlaced: { FileScanProbe.mxfHeader(url: url).flatMap { ContainerScan.mxf(header: $0) }?.interlaced })
        print("[MXF-ESSENCE] " + (essence?.logText ?? "not read as H.264 or HEVC")
            + String(format: " (%.1f ms)", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        return essence
    }

    /// Bounded, so a file whose video starts late cannot turn this into a scan.
    private static func firstPacket(_ ctx: UnsafeMutablePointer<AVFormatContext>, videoIndex: Int) -> [UInt8]? {
        guard let packet = av_packet_alloc() else { return nil }
        defer { var p: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&p) }
        for _ in 0..<64 {
            guard av_read_frame(ctx, packet) >= 0 else { return nil }
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == Int32(videoIndex), let data = packet.pointee.data, packet.pointee.size > 0
            else { continue }
            return Array(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
        }
        return nil
    }
}
