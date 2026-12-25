import Foundation
import CoreMedia
import CFFmpeg
import ColorimetryModel
import FileChroma
import SPSColor

/// The app's DEBUG chroma switch, pushed in at launch.
///
/// ⚠️ **PUSHED IN FROM THE APP LAYER, BECAUSE CORE CANNOT GATE IT.** `MANIFOLD_FORCE_CHROMA_420` is
/// DEBUG-only, and this package cannot see the app's DEBUG under Profile (the note on
/// `.define("MANIFOLD_TELEMETRY")` in Package.swift). So the app, which can, sets it once at launch
/// from `MetalVideoRenderer.forceChroma420`, always false in Release. Same shape as
/// `ProVideoDecoderAvailability`.
public enum FileChromaPolicy {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var force = false
    nonisolated(unsafe) private static var reason = ""

    public static func set(force420: Bool, reason: String) {
        lock.lock(); force = force420; self.reason = reason; lock.unlock()
    }
    static var current: (force420: Bool, reason: String) {
        lock.lock(); defer { lock.unlock() }; return (force, reason)
    }
}

/// THE one place a file's chroma is decided (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, Stage 3b S2).
/// `FrameEngine` calls it once per load, before either decoder exists, and hands the answer to the
/// scrub producer and the playback source alike, so they decode the same format by construction.
enum FileChromaProbe {

    /// AVFoundation files: the codec type, and for H.264 / HEVC the SPS in `avcC` / `hvcC`.
    static func resolve(formatDescription fmt: CMFormatDescription) -> ResolvedChroma {
        let atoms = Self.atoms(of: fmt)
        let declared = FileChromaResolver.declared(codecType: CMFormatDescriptionGetMediaSubType(fmt),
                                                   atoms: atoms)
        let policy = FileChromaPolicy.current
        return FileChromaResolver.resolve(declared.source, basis: declared.basis,
                                          force420: policy.force420, forceReason: policy.reason,
                                          eightBitSource: FileChromaResolver.eightBitSource(
                                            codecType: CMFormatDescriptionGetMediaSubType(fmt), atoms: atoms),
                                          fullRange: decodesFullRange(fmt))
    }

    /// Whether the file is decoded at full range (`FileChromaResolver.decodesFullRange`). Asked by `resolve` above and by
    /// `MediaInspector.sourceColorRange`, so the format requested and the range the shader applies cannot disagree.
    static func decodesFullRange(_ fmt: CMFormatDescription) -> Bool {
        FileChromaResolver.decodesFullRange(codecType: CMFormatDescriptionGetMediaSubType(fmt), atoms: atoms(of: fmt))
    }

    /// The chroma and bit depths in an H.264 or HEVC file's SPS; nil for every other codec, and when it cannot be read.
    static func spsFormat(of fmt: CMFormatDescription) -> SPSFormat? {
        let atoms = Self.atoms(of: fmt)
        if let avcC = atoms["avcC"] { return FileChromaResolver.h264Format(avcC: avcC) }
        return atoms["hvcC"].flatMap { FileChromaResolver.hevcFormat(hvcC: $0)?.neutral }
    }

    /// libav files (DNx in `.mov`, every MXF): the first video stream's `pix_fmt`, through
    /// `LibavPixelConversion.declaredChroma`, the same rule the conversion applies to each frame.
    ///
    /// Opens the container once, on the caller's thread, and closes it. `avformat_find_stream_info`
    /// is what fills `pix_fmt` for DNx (the demuxer alone does not know it); it is the cost the scrub
    /// producer and the playback source each already pay, paid once more here so that both are told
    /// the answer instead of each working it out.
    ///
    /// `videoStream` gets the open file and the first video stream's index before the chroma is read, so an MXF is opened
    /// once for both questions (`MXFEssenceProbe`).
    static func resolveLibav(url: URL, videoStream: ((UnsafeMutablePointer<AVFormatContext>, Int) -> Void)? = nil) -> ResolvedChroma {
        // Timed, because it runs on the caller's (main) actor like `LibavFrameSource.open()` does:
        // the load cost S2 adds, stated per file rather than assumed small.
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { print(String(format: "[CHROMA-FILE] libav probe %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000)) }
        var ctx: UnsafeMutablePointer<AVFormatContext>? = nil
        guard avformat_open_input(&ctx, url.path, nil, nil) == 0, ctx != nil else {
            return failed("libav could not open the file")
        }
        defer { avformat_close_input(&ctx) }
        guard avformat_find_stream_info(ctx, nil) >= 0 else { return failed("libav found no stream info") }
        for i in 0..<Int(ctx!.pointee.nb_streams) {
            guard let par = ctx!.pointee.streams[i]?.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_VIDEO else { continue }
            videoStream?(ctx!, i)
            let pixFmt = AVPixelFormat(par.pointee.format)
            guard pixFmt != AV_PIX_FMT_NONE else { return failed("libav stated no pix_fmt") }
            let declared = LibavPixelConversion.declaredChroma(pixFmt: pixFmt)
            let policy = FileChromaPolicy.current
            return FileChromaResolver.resolve(declared.source, basis: declared.basis,
                                              force420: policy.force420, forceReason: policy.reason)
        }
        return failed("libav found no video stream")
    }

    /// The format description's `SampleDescriptionExtensionAtoms`, as bytes.
    static func atoms(of fmt: CMFormatDescription) -> [String: [UInt8]] {
        var atoms: [String: [UInt8]] = [:]
        if let dict = CMFormatDescriptionGetExtension(
                fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                as? [String: Any] {
            for (key, value) in dict {
                if let data = value as? Data { atoms[key] = [UInt8](data) }
            }
        }
        return atoms
    }

    private static func failed(_ basis: String) -> ResolvedChroma {
        FileChromaResolver.resolve(.unknown, basis: basis, force420: false, forceReason: "")
    }
}

/// The 8-bit flag's answer for a format description that is not a file's: an HLS item's video track
/// (§6.10, *8-bit sources mapped exactly ×4*). The SAME reader the file resolver uses — the SPS in
/// `avcC` / `hvcC`, 8 bits on both planes — so a stream and a file of the same encode get the same
/// answer. False for anything it cannot read: the flag is never a guess (`SourceBitDepth`).
public enum SourceBitDepthProbe {
    public static func isEightBit(_ fmt: CMFormatDescription) -> Bool {
        FileChromaResolver.eightBitSource(codecType: CMFormatDescriptionGetMediaSubType(fmt),
                                          atoms: FileChromaProbe.atoms(of: fmt))
    }
}
