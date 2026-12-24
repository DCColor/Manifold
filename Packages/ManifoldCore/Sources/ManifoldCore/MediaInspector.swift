import AVFoundation
import CoreMedia
import AudioToolbox
import AudioFileInfo      // BroadcastWaveReader — the Inspector's BWF rows (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §5.2)
import ColorimetryModel   // ColorimetryTable — the CICP names (colour S3)
import PictureGeometry    // the track matrix as one of eight (docs/BUGS.md, iPhone clips, 2026-10-29)
import Markers            // StartTimecodePrecedence — the start-timecode sources (CHAPTER_MARKERS_PLAN §13)

/// Engine-agnostic asset inspection: reads "what a file IS" (metadata, timecode,
/// display size) independent of how it's played. Shared by AVPlayerEngine and
/// FrameEngine so the extraction logic lives in one place.
public enum MediaInspector {

    /// Produce a fully-populated `VideoMetadata` for the given asset/URL.
    public static func metadata(for asset: AVURLAsset, url: URL) async -> VideoMetadata {
        var meta = VideoMetadata()
        meta.container = url.pathExtension.uppercased()
        meta.fileName = url.lastPathComponent
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
            meta.fileCreatedDate = attrs[.creationDate] as? Date
            meta.fileModifiedDate = attrs[.modificationDate] as? Date
        }

        // What AVFoundation does not report about a WAV. The scanner refuses anything that is not RIFF-family WAVE.
        if ["wav", "wave", "bwf", "rf64"].contains(url.pathExtension.lowercased()) {
            meta.broadcastWave = BroadcastWaveReader.read(url: url)
        }

        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            if let fps = try? await track.load(.nominalFrameRate), fps > 0 {
                meta.frameRate = Double(fps)
            }
            if let formats = try? await track.load(.formatDescriptions),
               let fmt = formats.first {
                // ⚠️ ENCODED DIMENSIONS, FROM THE FORMAT DESCRIPTION — deliberately NOT
                // `naturalSize`, which applies the clean aperture and not the pixel aspect ratio and
                // is therefore neither of the two numbers worth reporting. See `VideoMetadata.width`
                // for the measurement that settled it. No `naturalSize` fallback: a track with no
                // readable format description gives us no honest encoded number, and 0 → "—" says
                // that, where a clean-aperture size labelled "Resolution" would not.
                let dims = CMVideoFormatDescriptionGetDimensions(fmt)
                meta.width = Int(dims.width)
                meta.height = Int(dims.height)
                meta.pixelAspect = declaredPixelAspect(for: fmt)
                meta.cleanAperture = declaredCleanAperture(for: fmt)
                let transform = (try? await track.load(.preferredTransform)) ?? .identity
                meta.orientation = PictureOrientation.read(a: transform.a, b: transform.b,
                                                           c: transform.c, d: transform.d).applied
                meta.displaySize = presentationSize(for: fmt, transform: transform)
                meta.codecName = codecName(for: fmt)
                let c = colorTags(for: fmt)
                meta.colorPrimaries = c.primName
                meta.colorPrimariesCode = c.primCode
                meta.transferFunction = c.transName
                meta.transferFunctionCode = c.transCode
                meta.colorMatrix = c.matrixName
                meta.colorMatrixCode = c.matrixCode
                meta.colorRange = sourceColorRange(for: fmt).displayName
                meta.scan = FileScanProbe.resolve(url: url, formatDescription: fmt, mxf: false)
                meta.applyInterlacedRate()
            }
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                meta.videoDataRate = Double(rate)
            }
        }

        // HDR10 static metadata (MDCV + CLLI). AVFoundation surfaces no reliable API for
        // the mastering-display / content-light boxes, so this one fact comes from libav
        // even on the AVFoundation path — the same reader the libav/MXF path uses, so
        // both paths report HDR10 identically.
        (meta.hdr10, meta.dolbyVision) = HDR10MetadataReader.readWithDolbyVision(url: url)

        meta.audioTracks = await audioTracks(for: asset)
        meta.textTracks = await textTracks(for: asset)
        // Same line the libav/ANC reader emits, so an MXF and a .mov of one master agree.
        CaptionPresenceLog.emit(meta.textTracks, source: url.lastPathComponent)
        // The tmcd track's only. The Inspector's row shows the engine's timecode and its source instead
        // (`FrameEngine.tcInfo`, CHAPTER_MARKERS_PLAN §13), falling back to this string.
        let tc = TimecodeReader.readStartTimecode(url: url)
        meta.startTimecode = tc?.timecode

        if let createdItem = (try? await asset.load(.creationDate)) ?? nil,
           let dateValue = (try? await createdItem.load(.dateValue)) ?? nil {
            meta.creationDate = dateValue
        }
        let common = (try? await asset.load(.commonMetadata)) ?? []
        for item in common {
            guard let key = item.commonKey else { continue }
            if key == .commonKeyCreator || key == .commonKeyAuthor {
                if let s = (try? await item.load(.stringValue)) ?? nil, !s.isEmpty { meta.creator = s }
            }
            if key == .commonKeySoftware {
                if let s = (try? await item.load(.stringValue)) ?? nil, !s.isEmpty { meta.software = s }
            }
        }

        return meta
    }

    /// WHAT SHOULD BE DRAWN: the encoded raster with the clean aperture AND the pixel aspect ratio
    /// applied, then the preferred transform. nil when there is no video track.
    ///
    /// ── ⚠️ THIS WAS `naturalSize` AND `naturalSize` IS NOT THE DISPLAY SIZE ──────────────────
    ///
    /// `naturalSize` applies the clean aperture and NOT the pixel aspect ratio. MEASURED 2026-09-07
    /// on two ARRI open-gate ProRes files, both encoded 2944×2160 with a 2880×2160 `clap`:
    ///
    ///     A001C025_190913_R1HE.mov   pasp 2:1    naturalSize 2880×2160   presentation 5760×2160
    ///     M001C008_161207_R00H.mov   pasp 1:1    naturalSize 2880×2160   presentation 2880×2160
    ///
    /// `naturalSize` returns the SAME number for both, so an anamorphic file and a square-pixel one
    /// were indistinguishable downstream and both drew at 4:3. QuickLook shows the first at 2.667:1
    /// and is right. `GetPresentationDimensions` with both flags is the call that separates them.
    ///
    /// ── ⚠️ THE TRANSFORM THIS FEEDS IS A LAYER TRANSFORM AND MUST STAY ONE ─────────────────
    ///
    /// This value reaches exactly two places — `ContentView.videoAspect` (which shapes the video
    /// rect the Metal layer fills) and `WindowSizer.setGeometry` (which shapes the window). It must
    /// NEVER reach `MetalVideoRenderer.ensureOffscreenTexture` or anything sized from it. The
    /// scopes, the DeckLink v210 convert and the ⌃⌥E frame export all read that texture and all of
    /// them mean SOURCE pixels: a waveform must not change shape because a file declares
    /// anamorphic. The rule is stated at the offscreen (`setLayoutSize`) and again at the producer
    /// geometry rule (`presentImmediate`); this desqueeze leaves both true, and `[SCRUB-GEOM]`
    /// — which compares producer against playback, both encoded — stays silent.
    public static func displaySize(for asset: AVURLAsset) async -> CGSize? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let transform = try? await track.load(.preferredTransform)
        else { return nil }
        if let fmt = (try? await track.load(.formatDescriptions))?.first {
            return presentationSize(for: fmt, transform: transform)
        }
        // No format description. `naturalSize` is the only thing left and it is the pre-2026-09-07
        // answer: clean aperture applied, pixel aspect ignored. Kept as the fallback because a shape
        // that is wrong only for anamorphic files beats no shape at all (which is a 16:9 window
        // around whatever this is), but it cannot be reached by any file that decodes.
        guard let naturalSize = try? await track.load(.naturalSize) else { return nil }
        return turned(naturalSize, by: transform)
    }

    /// THE FILE'S ORIENTATION AS THE RENDERER APPLIES IT: the track matrix reduced to one of the eight
    /// (`PictureOrientation`). A matrix that is not one of them is logged and drawn as stored. Manifold applies the
    /// standard and guesses at nothing else; before 2026-10-29 no matrix was applied to the picture at all, only to the
    /// window's shape (docs/BUGS.md, iPhone clips).
    public static func orientation(for transform: CGAffineTransform, source: String) -> PictureOrientation {
        log(PictureOrientation.read(a: transform.a, b: transform.b, c: transform.c, d: transform.d), source: source)
    }

    /// The same, from libav's `AV_PKT_DATA_DISPLAYMATRIX` (the libav path: MXF, DNx `.mov`, a routed `.mov`). nil (no
    /// side data) is identity, as the AVFoundation path's absent matrix is.
    public static func orientation(libavDisplayMatrix m: [Int32]?, source: String) -> PictureOrientation {
        guard let m else { return .identity }
        return log(PictureOrientation.read(displayMatrix: m), source: source)
    }

    private static func log(_ reading: PictureOrientation.Reading, source: String) -> PictureOrientation {
        if case .notApplied(let why) = reading {
            print("[ORIENT] ⚠️ \(source): \(why) — the picture is drawn as stored")
        }
        return reading.applied
    }

    /// A size turned by a matrix as the renderer turns the picture: exchanged by a quarter turn, unchanged otherwise
    /// (including by a matrix that is not applied, so the window's shape and the picture always agree).
    private static func turned(_ size: CGSize, by transform: CGAffineTransform) -> CGSize {
        let o = PictureOrientation.read(a: transform.a, b: transform.b, c: transform.c, d: transform.d).applied
        return o.swapsAxes ? CGSize(width: size.height, height: size.width) : size
    }

    /// Presentation dimensions with BOTH transforms applied, then the preferred transform (rotation).
    /// The one place the two flags are set, so the metadata's `displaySize` and the engine's cannot
    /// disagree about what "display size" means.
    private static func presentationSize(for fmt: CMFormatDescription,
                                         transform: CGAffineTransform) -> CGSize {
        let pres = CMVideoFormatDescriptionGetPresentationDimensions(
            fmt, usePixelAspectRatio: true, useCleanAperture: true)
        return turned(pres, by: transform)
    }

    /// The `pasp` atom as three states. ABSENT IS NOT 1:1 — see `DeclaredPixelAspect`.
    ///
    /// PUBLIC for the same reason `cleanAperture(for:)` below is: the LOAD PATH reads it off the
    /// format description it already holds, well before this inspection task returns. The frame
    /// export writes the ratio into the PNG, and the renderer has no other route to it.
    public static func pixelAspect(for fmt: CMFormatDescription) -> DeclaredPixelAspect {
        declaredPixelAspect(for: fmt)
    }

    /// Read from the format description's extensions, which report absence as absence (measured).
    private static func declaredPixelAspect(for fmt: CMFormatDescription) -> DeclaredPixelAspect {
        guard let dict = CMFormatDescriptionGetExtension(
                fmt, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio) as? [CFString: Any],
              let h = (dict[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing] as? NSNumber)?.intValue,
              let v = (dict[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing] as? NSNumber)?.intValue,
              h > 0, v > 0
        else { return .undeclared }
        return .declared(horizontal: h, vertical: v)
    }

    /// The `clap` atom, or its absence.
    ///
    /// PUBLIC because the LOAD PATH needs it too, and needs it earlier than this inspection runs:
    /// `FrameEngine` hands the aperture to the renderer from the same format description it reads
    /// the colour codes from, before anything can produce a frame. One reader of the atom, two
    /// callers — the same arrangement as `colorCodes(for:)` directly below the load-path use.
    public static func cleanAperture(for fmt: CMFormatDescription) -> DeclaredCleanAperture {
        declaredCleanAperture(for: fmt)
    }

    private static func declaredCleanAperture(for fmt: CMFormatDescription) -> DeclaredCleanAperture {
        guard let dict = CMFormatDescriptionGetExtension(
                fmt, extensionKey: kCMFormatDescriptionExtension_CleanAperture) as? [CFString: Any],
              let w = (dict[kCMFormatDescriptionKey_CleanApertureWidth] as? NSNumber)?.doubleValue,
              let h = (dict[kCMFormatDescriptionKey_CleanApertureHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0
        else { return .undeclared }
        let hOff = (dict[kCMFormatDescriptionKey_CleanApertureHorizontalOffset] as? NSNumber)?.doubleValue ?? 0
        let vOff = (dict[kCMFormatDescriptionKey_CleanApertureVerticalOffset] as? NSNumber)?.doubleValue ?? 0
        return .declared(width: w, height: h, hOffset: hOff, vOffset: vOff)
    }

    /// The file's start timecode and its source, the per-file override aside: THE one precedence
    /// (docs/CHAPTER_MARKERS_PLAN.md §13, `StartTimecodePrecedence`) — a `tmcd` track, else the container's timecode
    /// (`containerTimecode`, libav's string, read at `fps`; the libav path passes it), else QuickTime user data, else XMP.
    /// Nil when the file has none. Every `FrameEngine` site that sets the timecode calls this.
    ///
    /// The AVFoundation path passes no container timecode: for a `.mov` / `.mp4`, libav's `timecode` metadata is the
    /// `tmcd` track's (measured 2026-11-18 on `w1/`: none for the Premiere MP4s, which carry only user data and XMP;
    /// the ProRes `.mov`'s equals its `tmcd`), so opening libav there would add nothing to source 1.
    ///
    /// Sources 3 and 4 are read only when 1 and 2 are absent (box headers and two small payloads; never for an MXF). One
    /// counts-only log line when either was present.
    public static func timecode(for url: URL, containerTimecode: String? = nil, fps: Double = 0) -> TimecodeReader.Result? {
        var c = StartTimecodePrecedence.Candidates()
        c.tmcd = TimecodeReader.readStartTimecode(url: url)?.startTimecode
        c.container = containerTimecode.flatMap { TimecodeReader.parse(timecode: $0, fps: fps)?.startTimecode }
        var metadata: StartTimecodeMetadata.Result?
        if c.needsMetadata {
            let m = StartTimecodeMetadata.read(url: url)
            c.userData = m.userData
            c.xmp = m.xmp
            metadata = m
        }
        let file = StartTimecodePrecedence.file(c)
        if let m = metadata, m.userDataPresent || m.xmpPresent {
            NSLog("%@", StartTimecodeLog.line(source: file?.source, metadata: m))
        }
        return file.map(TimecodeReader.Result.init)
    }

    /// Map the track's FourCC codec code to a friendly name (seeded from Flip's
    /// proven list; falls back to the raw code for anything unmapped).
    private static func codecName(for fmt: CMFormatDescription) -> String {
        codecName(fourCC: CMFormatDescriptionGetMediaSubType(fmt))
    }

    /// The same names by sample-entry fourCC, for a file whose format description AVFoundation could not
    /// build (`ContainerSlackRoute`: libav reads the fourCC from the `.mov` sample entry instead).
    static func codecName(fourCC code: FourCharCode) -> String {
        let map: [FourCharCode: String] = [
            fourCC("avc1"): "H.264", fourCC("avc3"): "H.264",
            fourCC("hvc1"): "H.265", fourCC("hev1"): "H.265",
            fourCC("apch"): "ProRes 422 HQ", fourCC("apcn"): "ProRes 422",
            fourCC("apcs"): "ProRes 422 LT", fourCC("apco"): "ProRes 422 Proxy",
            fourCC("ap4h"): "ProRes 4444", fourCC("ap4x"): "ProRes 4444 XQ",
            fourCC("ap4c"): "ProRes 4444",
            fourCC("AVdh"): "DNxHR", fourCC("AVdn"): "DNxHD",
            fourCC("dnxh"): "DNxHR", fourCC("dnxd"): "DNxHD",
            fourCC("v210"): "Uncompressed 10-bit 4:2:2",
            fourCC("2vuy"): "Uncompressed 8-bit 4:2:2",
            fourCC("UYVY"): "Uncompressed 8-bit 4:2:2",
            fourCC("raw "): "Uncompressed RGB",
            fourCC("R10k"): "Uncompressed 10-bit RGB",
            fourCC("R10g"): "Uncompressed 10-bit RGB",
            fourCC("jpeg"): "Motion JPEG",
            fourCC("mp4v"): "MPEG-4",
            fourCC("dvh1"): "Dolby Vision HEVC"
        ]
        if let name = map[code] { return name }
        return fourCCString(code)
    }

    /// Whether this video format needs the libav decode path (VideoToolbox can't
    /// decode it). Stage 2b: DNxHR/DNxHD (`AVdh`/`AVdn`) route to LibavFrameSource;
    /// Stage 3 can refine this (e.g. detect the actual VT failure) but the codec
    /// FourCC is an honest, cheap signal.
    public static func requiresLibavDecode(_ fmt: CMFormatDescription) -> Bool {
        let code = CMFormatDescriptionGetMediaSubType(fmt)
        let dnx: Set<FourCharCode> = [
            fourCC("AVdh"), fourCC("AVdn"), fourCC("dnxh"), fourCC("dnxd")
        ]
        return dnx.contains(code)
    }

    /// CICP numeric code → human-readable name, mirroring `colorTags`' name strings
    /// exactly. Used by the libav/MXF metadata path (which has the codes but no CV
    /// attachment strings) so its inspector rows match the .mov/AVFoundation path.
    /// From `ColorimetryTable` (colour S3), the table the picture is drawn with.
    public static func primariesName(forCode code: Int?) -> String {
        ColorimetryTable.primariesName(forCode: code)
    }
    public static func transferName(forCode code: Int?) -> String {
        ColorimetryTable.transferName(forCode: code)
    }
    public static func matrixName(forCode code: Int?) -> String {
        switch code {
        case 1:  return "Rec. 709"
        case 9:  return "Rec. 2020"
        case 7:  return "SMPTE 240M"
        case 6:  return "SMPTE-C / 170M"
        case 5:  return "BT.470BG / 601"   // the 625-line 601 matrix — same Kr/Kb as 6 (YCbCrMatrix)
        default: return "—"
        }
    }

    /// The source's CICP colour codes alone, from a format description that is ALREADY IN HAND.
    ///
    /// ── WHY THIS EXISTS SEPARATELY FROM `metadata(for:url:)` ───────────────────────────────
    ///
    /// `metadata` is the full inspection — its own track load, frame rate, data rate, a second
    /// open of the file through libav for HDR10, audio tracks, text tracks, timecode,
    /// common metadata — and it is `await`ed by nobody on the load path. The three numbers the
    /// DISPLAY needs are a pure read of one format description the loader has already loaded for
    /// its range determination, and they must be available BEFORE the first frame is presented,
    /// not whenever that inspection happens to finish. See `FrameEngine.onSourceColorTags`.
    ///
    /// ⚠️ IT DELEGATES TO `colorTags` RATHER THAN RE-READING THE EXTENSIONS. Two derivations of
    /// the same three codes is exactly how the early value and the inspector's value drift apart,
    /// and a display that disagrees with its own inspector panel is a worse bug than the one this
    /// closes. One function, two callers.
    public static func colorCodes(for fmt: CMFormatDescription)
        -> (primaries: Int?, transfer: Int?, matrix: Int?) {
        let c = colorTags(for: fmt)
        return (c.primCode, c.transCode, c.matrixCode)
    }

    private static func colorTags(for fmt: CMFormatDescription)
        -> (primName: String, primCode: Int?,
            transName: String, transCode: Int?,
            matrixName: String, matrixCode: Int?) {

        func ext(_ key: CFString) -> String? {
            CMFormatDescriptionGetExtension(fmt, extensionKey: key) as? String
        }

        // string constant -> (friendly name, nclc/CICP numeric code)
        let primMap: [String: (String, Int)] = [
            "ITU_R_709_2": ("Rec. 709", 1),
            "ITU_R_2020": ("Rec. 2020", 9),
            "SMPTE_C": ("SMPTE-C", 6),
            "EBU_3213": ("EBU 3213", 5),
            "P3_D65": ("P3 D65", 12),
            "DCI_P3": ("DCI-P3", 11),
            "SMPTE_ST_428_1": ("ST 428-1", 10)
        ]
        let transferMap: [String: (String, Int)] = [
            "ITU_R_709_2": ("Rec. 709", 1),
            "SMPTE_ST_2084_PQ": ("PQ (ST 2084)", 16),
            "ITU_R_2100_HLG": ("HLG", 18),
            "ARIB_STD_B67_HLG": ("HLG", 18),
            "sRGB": ("sRGB", 13),
            "Linear": ("Linear", 8),
            "SMPTE_ST_428_1": ("ST 428-1", 17),
            "SMPTE_240M_1995": ("SMPTE 240M", 7)
        ]
        // The matrix through `YCbCrMatrix.cicpCode(forCoreVideo:)`, the reading the shader's per-buffer
        // matrix uses too. ⚠️ This was its own map until 2026-10-12, keyed `SMPTE_C` (a PRIMARIES constant)
        // instead of `ITU_R_601_4`, and without CoreMedia's `YCbCrMatrix#5`: a 601 or BT.470BG file reached
        // the renderer with no matrix code, so its scopes, SDI and readout used 709 while the picture
        // decoded 601 (§6.11, the two 601 defects).

        let primRaw = ext(kCMFormatDescriptionExtension_ColorPrimaries)
        let transRaw = ext(kCMFormatDescriptionExtension_TransferFunction)
        let matrixRaw = ext(kCMFormatDescriptionExtension_YCbCrMatrix)

        let prim = primRaw.map { primMap[$0] ?? ($0, -1) }
        let trans = transRaw.map { transferMap[$0] ?? ($0, -1) }
        let matrix: (String, Int)? = matrixRaw.map { raw in
            YCbCrMatrix.cicpCode(forCoreVideo: raw).map { (matrixName(forCode: $0), $0) } ?? (raw, -1)
        }

        func name(_ t: (String, Int)?) -> String { t?.0 ?? "—" }
        func code(_ t: (String, Int)?) -> Int? {
            guard let c = t?.1, c >= 0 else { return nil }
            return c
        }
        return (name(prim), code(prim),
                name(trans), code(trans),
                name(matrix), code(matrix))
    }

    /// The SOURCE color range as signaled by the file's video format description.
    /// `.untagged` means the file did not signal range — reported honestly rather
    /// than assumed (common for some ProRes exports).
    public enum SourceColorRange: Sendable {
        case full          // tagged full range
        case videoLegal    // tagged video/legal range
        case untagged      // FullRangeVideo extension absent

        public var displayName: String {
            switch self {
            case .full:       return "Full"
            case .videoLegal: return "Video (Legal)"
            case .untagged:   return "Untagged"
            }
        }
    }

    /// Read the SOURCE color range from the file's video format description —
    /// specifically the `FullRangeVideo` extension (a CFBoolean), the file's
    /// ORIGINAL signaling. This is deliberately NOT read from the decoded pixel
    /// buffer: a buffer's range is the one the engine requested, not the file's.
    /// This is the single source of truth for range: the inspector display and the
    /// engine's Auto range read it.
    ///
    /// ONE CASE COMES BEFORE THE EXTENSION: an H.264 / HEVC stream whose own SPS says
    /// full range is `.full`, whatever the container says, because it is decoded to its
    /// stored full-range codes (`FileChromaResolver.decodesFullRange`: VideoToolbox goes by
    /// the SPS, the extension by the container's `colr`).
    ///
    /// - flag true  -> `.full`
    /// - flag false -> `.videoLegal`
    /// - flag absent (or unexpected type) -> `.untagged`
    public static func sourceColorRange(for fmt: CMFormatDescription) -> SourceColorRange {
        if FileChromaProbe.decodesFullRange(fmt) { return .full }
        guard let raw = CMFormatDescriptionGetExtension(
            fmt, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) else {
            return .untagged
        }
        guard let isFull = raw as? Bool else { return .untagged }
        return isFull ? .full : .videoLegal
    }

    private static func audioTracks(for asset: AVURLAsset) async -> [AudioTrackInfo] {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio) else { return [] }
        var result: [AudioTrackInfo] = []
        for track in tracks {
            var info = AudioTrackInfo()
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                info.dataRate = Double(rate)
            }
            if let formats = try? await track.load(.formatDescriptions), let fmt = formats.first {
                let sub = CMFormatDescriptionGetMediaSubType(fmt)
                info.codecName = audioCodecName(sub)
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
                    info.sampleRate = asbd.mSampleRate
                    info.channelCount = Int(asbd.mChannelsPerFrame)
                    if asbd.mBitsPerChannel > 0 {
                        info.bitDepth = Int(asbd.mBitsPerChannel)
                    }
                    info.isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
                }
                let layout = audioLayout(from: fmt, channelCount: info.channelCount)
                info.layoutName = layout.name
                info.layoutConfidence = layout.confidence
                // The per-channel roles the FILE declared, carried through rather than re-derived
                // downstream. Read independently of the layout NAME above: a track whose role
                // sequence matches no entry in the name table still has genuine per-channel roles,
                // and a consumer labelling individual channels wants those. See `AudioTrackInfo.roles`.
                info.roles = channelRoles(from: fmt) ?? []
            } else {
                info.layoutName = info.channelCount > 0 ? "\(info.channelCount) ch" : "—"
                info.layoutConfidence = .undeclared
            }
            result.append(info)
        }
        return result
    }

    /// ⚠️ THE SINGLE AUDIO-CODEC NAME LIST FOR THE WHOLE APP. Internal rather than private because
    /// the libav path names its codecs through it too — see `FrameEngine.applyLibavAudioTrack`.
    /// That path holds an `AVCodecID`, not a `FourCharCode`, so it translates its KEY into this
    /// one's (`LibavAudioSource.AudioInfo.audioFormatID`) and calls this. **Do not add a second
    /// list keyed on `AVCodecID`** — two lists drift, and the symptom is an MXF and a MOV of the
    /// same content naming the same codec differently in the same panel, which is the defect this
    /// arrangement exists to prevent.
    static func audioCodecName(_ code: FourCharCode) -> String {
        switch code {
        case kAudioFormatLinearPCM: return "PCM"
        case kAudioFormatMPEG4AAC: return "AAC"
        case kAudioFormatAppleLossless: return "ALAC"
        case kAudioFormatAC3: return "AC-3"
        case kAudioFormatEnhancedAC3: return "E-AC-3"
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatOpus: return "Opus"
        case kAudioFormatMPEGLayer3: return "MP3"
        default: return fourCCString(code)
        }
    }

    // MARK: - Audio channel layout derivation (ported interpretation from Flip)

    /// Short role names in channel order, derived from the format description's
    /// AudioChannelLayout. Returns nil if no usable layout/roles are present.
    ///
    /// ⚠️ THE READER AND THE VOCABULARY MOVED TO `AudioChannelLayoutBridge`, AND THIS IS NOW A
    /// FORWARD. They had to move because a LIVE source has no `AVAssetTrack` to inspect — its
    /// layout arrives on the CMSampleBuffer its decoder produces, and `AudioTapBuffer` reads it
    /// there. Two readers would have been two role tables, and a file and an SRT stream carrying
    /// the same 5.1 mix could then have printed different names for it.
    ///
    /// TWO CAMPS BECAME THREE, and the third is a widening rather than a guess: a BITMAP layout
    /// used to fall through to "no role info we trust", which was never true of a bitmap — it
    /// names the same WAVE positions a description does — and is doubly untrue now that this app
    /// BUILDS bitmap layouts. CoreAudio expands both tags and bitmaps itself; see the bridge.
    private static func channelRoles(from fmt: CMFormatDescription) -> [String]? {
        if let roles = AudioChannelLayoutBridge.roles(from: fmt) { return roles }
        // Fallback for a TAG CoreAudio declines to expand positionally: the hand-written sequences
        // below, which this file has always carried. Kept rather than deleted — losing a role a
        // previous build printed would be a regression visible on the meters. (Verified against
        // CoreAudio's own expansion for all five: the two agree exactly.)
        var size = 0
        guard let raw = CMAudioFormatDescriptionGetChannelLayout(fmt, sizeOut: &size),
              size >= MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)! else { return nil }
        return roleSequence(forTag: raw.pointee.mChannelLayoutTag)
    }

    /// For Camp A known tags, the canonical role sequence (so tag-based files name
    /// identically to description-based ones).
    private static func roleSequence(forTag tag: AudioChannelLayoutTag) -> [String]? {
        switch tag {
        case kAudioChannelLayoutTag_Mono:   return ["Mono"]
        case kAudioChannelLayoutTag_Stereo: return ["L", "R"]
        case kAudioChannelLayoutTag_MPEG_5_1_A: return ["L", "R", "C", "LFE", "Ls", "Rs"]   // 5.1 SMPTE
        case kAudioChannelLayoutTag_MPEG_5_1_C: return ["L", "C", "R", "Ls", "Rs", "LFE"]   // 5.1 Film
        case kAudioChannelLayoutTag_MPEG_7_1_C: return ["L", "R", "C", "LFE", "Ls", "Rs", "Lss", "Rss"] // 7.1
        default: return nil
        }
    }

    /// Map a role SEQUENCE to a layout name. This is the heart of the fix:
    /// the SEQUENCE determines the layout, distinguishing SMPTE vs Film, Quad vs LCRS.
    /// Returns nil if the sequence matches no known layout.
    private static func layoutName(forRoles roles: [String]) -> String? {
        let seq = roles.joined(separator: " ")
        let table: [String: String] = [
            "Mono": "Mono",
            "L R": "Stereo",
            "L C R": "3.0",
            "L R C": "3.0",
            "L C R Cs": "4.0 (LCRS)",
            "L R C Cs": "4.0 (LRCS)",
            "L R Ls Rs": "4.0 (Quad)",
            "L C R Ls Rs": "5.0 Film",
            "L R C Ls Rs": "5.0 SMPTE",
            "L R C LFE Ls Rs": "5.1 SMPTE",
            "L C R Ls Rs LFE": "5.1 Film",
            "L R C Ls Rs Lss Rss": "7.0 SMPTE",
            "L C R Ls Rs Lss Rss": "7.0 Film",
            "L R C LFE Ls Rs Lss Rss": "7.1 SMPTE",
            "L C R LFE Ls Rs Lss Rss": "7.1 Film",
            "L C R Ls Rs Lss Rss LFE": "7.1 Film"
        ]
        return table[seq]
    }

    /// Most-common layout for a channel count, used ONLY as a marked inference
    /// when no declaration is present. Returns nil for counts with no common layout.
    private static func inferredLayoutName(forChannels n: Int) -> String? {
        switch n {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return nil   // 3,4,5,7,etc. are ambiguous — don't guess
        }
    }

    /// Derive a layout name + confidence for an audio format description.
    static func audioLayout(from fmt: CMFormatDescription, channelCount: Int) -> (name: String, confidence: LayoutConfidence) {
        // Tier 1: real declaration via channel descriptions / known tag.
        if let roles = channelRoles(from: fmt) {
            let meaningful = roles.filter { $0 != "?" && !$0.hasPrefix("?(") && $0 != "—" }
            if !meaningful.isEmpty, let name = layoutName(forRoles: roles) ?? AudioChannelLayoutBridge.simpleName(from: fmt) {
                return (name, .declared)
            }
        }
        // Tier 2: inferred from channel count (marked).
        if let inferred = inferredLayoutName(forChannels: channelCount) {
            return ("\(inferred) (inferred)", .inferred)
        }
        // Tier 3: honest unknown.
        return (channelCount > 0 ? "\(channelCount) ch" : "—", .undeclared)
    }

    private static func textTracks(for asset: AVURLAsset) async -> [TextTrackInfo] {
        var result: [TextTrackInfo] = []
        let mediaTypes: [(AVMediaType, String)] = [
            (.closedCaption, "Closed Caption"),
            (.subtitle, "Subtitle"),
            (.text, "Timed Text")
        ]
        for (mediaType, kindName) in mediaTypes {
            guard let tracks = try? await asset.loadTracks(withMediaType: mediaType) else { continue }
            for track in tracks {
                var info = TextTrackInfo()
                info.kind = kindName
                if let formats = try? await track.load(.formatDescriptions), let fmt = formats.first {
                    info.format = textFormatName(CMFormatDescriptionGetMediaSubType(fmt))
                }
                if let lang = (try? await track.load(.languageCode)) ?? nil, !lang.isEmpty {
                    info.language = lang
                }
                // A `clcp` track's format description says "CEA-608" and stops there — it does not
                // say WHICH line-21 field, and it cannot say whether a single byte of the track is
                // anything but padding. Both of those live in the samples, and reading them is
                // cheap, so the row is upgraded from a declaration to a measurement where possible.
                // Any other track kind (and any clcp track we could not read) keeps exactly the row
                // this function has always produced, with `dataPresence` left `.unknown`.
                if mediaType == .closedCaption,
                   let measured = await captionServices(trackID: track.trackID,
                                                        url: asset.url,
                                                        language: info.language),
                   !measured.isEmpty {
                    result.append(contentsOf: measured)
                } else {
                    result.append(info)
                }
            }
        }
        return result
    }

    /// Caption presence for a `.mov`'s `clcp` track, measured from its samples.
    ///
    /// The AVFoundation sibling of `CaptionPresenceReader.services(inANCTrackOf:)`, and it
    /// feeds the SAME `CaptionCDPScanner` — the two containers wrap the identical payloads
    /// (measured: a `'cdat'` atom holds the very byte pair a CDP triplet carries), so one
    /// roster, one counter and one output shape serve both. Returns nil when nothing could be
    /// read, which the caller treats as "keep the declaration-only row" rather than as "no
    /// captions".
    ///
    /// ⚠️ A FRESH `AVURLAsset`, NOT THE ONE PASSED IN. The asset this inspector is handed is
    /// the one `FrameEngine` is simultaneously playing from; hanging a second `AVAssetReader`
    /// off it to count caption bytes is not a risk worth taking for a readout. The track is
    /// re-found by `trackID` on the private copy. Cost is one extra asset open — measured at
    /// ~164 ms for the 30 s fixture, and this already runs in the detached metadata Task.
    private static func captionServices(trackID: CMPersistentTrackID,
                                        url: URL,
                                        language: String) async -> [TextTrackInfo]? {
        let scanAsset = AVURLAsset(url: url)
        guard let tracks = try? await scanAsset.loadTracks(withMediaType: .closedCaption),
              let track = tracks.first(where: { $0.trackID == trackID }),
              let reader = try? AVAssetReader(asset: scanAsset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        var scanner = CaptionCDPScanner()
        var sawCaptionAtom = false
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                              totalLengthOut: &length,
                                              dataPointerOut: &pointer) == noErr,
                  let pointer, length > 0 else { continue }
            let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
            if ingestCaptionAtoms(UnsafeBufferPointer(start: bytes, count: length), into: &scanner) {
                sawCaptionAtom = true
            }
        }
        guard sawCaptionAtom else { return nil }
        return scanner.rows(defaultLanguage: language)
    }

    /// Walk one `clcp` sample's concatenated QuickTime atoms — 4-byte big-endian size, then a
    /// four-character type, then payload — and feed the caption ones to `scanner`. Returns
    /// true if any atom was one we understand, which is how the caller tells "an empty track"
    /// apart from "a track shaped in a way this does not read".
    ///
    /// Measured on `608 Captions.mov`: 389 samples, 385 `'cdat'` atoms, no `'cdt2'` at all.
    /// ⚠️ The `'ccdp'` case (a whole CDP in a `c708` track) is written from the format and is
    /// NOT exercised by any fixture on hand; it routes into the same CDP walk the MXF path
    /// uses, so if it is wrong it is wrong in one place rather than two.
    private static func ingestCaptionAtoms(_ b: UnsafeBufferPointer<UInt8>,
                                           into scanner: inout CaptionCDPScanner) -> Bool {
        var o = 0
        var sawKnownAtom = false
        while o + 8 <= b.count {
            let size = Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
            guard size >= 8, o + size <= b.count else { break }
            let type = UInt32(b[o + 4]) << 24 | UInt32(b[o + 5]) << 16
                     | UInt32(b[o + 6]) << 8  | UInt32(b[o + 7])
            let payload = o + 8
            let payloadEnd = o + size
            switch type {
            case 0x6364_6174:                       // 'cdat' — line 21 field 1
                sawKnownAtom = true
                var i = payload
                while i + 2 <= payloadEnd { scanner.ingest(pairField: 1, b[i], b[i + 1]); i += 2 }
            case 0x6364_7432:                       // 'cdt2' — line 21 field 2
                sawKnownAtom = true
                var i = payload
                while i + 2 <= payloadEnd { scanner.ingest(pairField: 2, b[i], b[i + 1]); i += 2 }
            case 0x6363_6470:                       // 'ccdp' — a whole SMPTE 334-1 CDP
                sawKnownAtom = true
                scanner.ingest(cdp: b, from: payload, count: size - 8)
            default:
                break
            }
            o += size
        }
        return sawKnownAtom
    }

    private static func textFormatName(_ code: FourCharCode) -> String {
        switch fourCCString(code).replacingOccurrences(of: "'", with: "") {
        case "c608": return "CEA-608"
        case "c708": return "CEA-708"
        case "wvtt": return "WebVTT"
        case "tx3g": return "Timed Text (tx3g)"
        case "stpp": return "TTML / IMSC"
        case "text": return "Text"
        default: return fourCCString(code)
        }
    }

    private static func fourCC(_ s: String) -> FourCharCode {
        var result: FourCharCode = 0
        for ch in s.utf16 { result = (result << 8) + FourCharCode(ch) }
        return result
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let chars = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        let s = String(bytes: chars, encoding: .macOSRoman) ?? "????"
        return "'\(s)'"
    }
}
