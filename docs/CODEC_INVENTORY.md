# Codec inventory — what Manifold demuxes, decodes, parses and encodes

For: licensing counsel. Read from the code at `1999f2a` (2026-12-03). Facts only, with file:line for each; anything
the code does not settle is marked **UNKNOWN**. "Apple" means a macOS framework (AVFoundation, VideoToolbox,
AudioToolbox, ImageIO, Core Image), which ships with the OS and is not bundled in Manifold.

## 1. Summary, one line per codec

| Codec | Who decodes / encodes it | Does Manifold ship a decoder/encoder for it? |
|---|---|---|
| H.264 | Apple (VideoToolbox), in files and in SRT and WHEP streams | **No decoder.** Ships a **parser** (libav `h264` parser + Manifold's own NAL/SPS code) |
| HEVC / H.265 | Apple (VideoToolbox), in files and in SRT streams | **No decoder.** Ships a **parser** (libav `hevc` parser + Manifold's own NAL/SPS code) |
| ProRes | Apple in .mov/.mp4; in MXF, Apple first, **bundled libav `prores` decoder as fallback** | **Yes, a decoder** (libav, LGPL) |
| DNxHD / DNxHR | **Bundled libav `dnxhd` decoder** (primary). DNxHR 4:4:4 only: Apple's optional Pro Video Formats plug-in when it is installed | **Yes, a decoder** (libav, LGPL) |
| JPEG 2000, MPEG-2, H.264/HEVC inside MXF, any other video in MXF | Nobody. The file is refused with a message | No |
| VP8 / VP9 | Nobody. Offered in the WHEP SDP but never depacketized or decoded | No (see open question 4) |
| AAC | Apple (AudioToolbox / AVFoundation) in .mov/.mp4 and SRT; **bundled libav `aac` decoder** for files read through libav (MXF, the "container route") | **Yes, a decoder** (libav `aac`, `aac_latm`) |
| Opus | Apple (AudioToolbox), WHEP only | No |
| PCM (16/24/32-bit int, 32-bit float, LE/BE) | Apple on the AVFoundation path; bundled libav `pcm_*` on the libav path | Yes (libav), trivial |
| MP3, ALAC, AC-3, E-AC-3, FLAC in local files | Apple, if macOS decodes them; Manifold neither restricts nor enumerates. **UNKNOWN** which ones play | No |
| MP2, AAC-LATM, any non-AAC audio over SRT | Refused (no audio, logged) | No |
| NDI (SpeedHQ, NDI HX) | The NDI runtime, which the user installs; Manifold receives uncompressed frames. Which codec the runtime used: **UNKNOWN** | No |
| Stills (PNG, JPEG, HEIC, TIFF, …) | Apple ImageIO. DPX refused | No |
| PNG, JPEG (encode) | Apple ImageIO / Core Image | **No encoder.** Manifold encodes no audio or video at all |

## 2. Per-path table

Primary decoder first; "→" marks a fallback. libav = the bundled FFmpeg n8.1.1 dylibs (§4).

| Path | Unpacked (demuxed) by | Video: decoded by | Audio: decoded by | Parsed without decoding |
|---|---|---|---|---|
| **.mov / .mp4 / .m4v** (normal) | AVFoundation (`FrameEngine.swift:2943-2948`). libav's `mov` demuxer also opens every such file for metadata only: HDR10/Dolby Vision side data (`HDR10Metadata.swift:319-337`, called `FrameEngine.swift:3048`), chapters (`ChapterReader.swift:40`), scan (`FileScanProbe.swift:81`) | Apple VideoToolbox via `AVAssetReaderTrackOutput` (`FileFrameSource.swift:86-89`, `FrameEngine.swift:5830`) and `AVPlayer` for scrub (`AVPlayerScrubProducer.swift:90-98`). Any codec macOS decodes; Manifold has no allow-list. **No libav fallback** on this path. **Exception: DNx** → whole file goes to libav, below (`MediaInspector.swift:286-291`, `FrameEngine.swift:3163`) | Apple, via `AVAssetReader` LPCM output (`FrameEngine.swift:5607-5611`) | H.264/HEVC SPS colour and scan read by Manifold's own code (`BitstreamColorCheck`, `FrameEngine.swift:3141-3143`; `SPSColor/`); caption 608/708 counted, not decoded (`CaptionPresence.swift:8-20`); Dolby Vision config record read, not applied (`DolbyVision.swift:5-7`) |
| **.mov with DNxHD/DNxHR** | libav `mov` (`FrameEngine.swift:3827`, `LibavFrameSource.swift:264`) | **libav `dnxhd`** (`LibavFrameSource.swift:295-312`). DNxHR 4:4:4: Apple Pro Video Formats plug-in if installed (`LibavFrameSource.swift:333-349`, `DNxHRVideoToolboxDecoder.swift:52-59`, `ProVideoWorkflow.swift:78,101`) → libav `dnxhd` | **libav** (`pcm_*`, `aac`) (`LibavAudioSource.swift:227`, `FrameEngine.swift:3992`); resampled by libswresample | — |
| **.mov/.mp4/.m4v/.qt AVFoundation can't see the video of** ("container route", malformed `stsd`) | libav `mov` (`ContainerSlackRoute.swift:26,104`; `FrameEngine.swift:2950-2956`) | ProRes: Apple VideoToolbox (`ProResVideoToolboxDecoder.swift:7-26`, `LibavFrameSource.swift:355-360`) → **libav `prores`**. Other codecs: libav if it has a decoder, else refused (`ContainerSlackRoute.swift:110`) | **libav** (`LibavAudioSource.swift:227`) | — |
| **.mxf** | libav `mxf` (routed by extension, `FrameEngine.swift:2905, 3053-3058`) | ProRes: Apple VideoToolbox → **libav `prores`** (`FrameEngine.swift:623-630`, `LibavFrameSource.swift:352-360`). DNx: **libav `dnxhd`** (DNxHR 4:4:4 as above). H.264, HEVC, JPEG 2000, anything else: **refused**, no decoder (`UnsupportedCodec.swift:1-35`, `LibavFrameSource.swift:295-299`) | **libav** (`pcm_*`, `aac`) (`LibavAudioSource.swift:227, 384`) | SMPTE 436M ANC caption packets counted (`CaptionPresence.swift:402-408`); ProRes frame header colour bytes read (`ProResFrameHeader.swift:3-11`) |
| **Other containers** (.mkv, .avi, .mts/.ts, .r3d, …) | AVFoundation is tried; if it exposes no video track and the file is a movie type, it is **refused** (`FrameEngine.swift:2973-2983`). Whether AVFoundation opens any of them on a given macOS: **UNKNOWN** | Apple, only if AVFoundation opened it | Apple | — |
| **Audio-only** (.wav, .aif, .mp3, .m4a, …) | AVFoundation (`FrameEngine.swift:2962-2987, 3041, 3215`) | — | Apple, via `AVAssetReader` (`FrameEngine.swift:5607-5611`) | BWF metadata read (`AudioFileInfo/BroadcastWave.swift`). Audio-only MXF: **UNKNOWN** (`FrameEngine.swift:2932`) |
| **Stills** | Apple ImageIO (`StillImageReader.swift:10-13, 52`) | Apple ImageIO (any type ImageIO reads); DPX refused (`StillImageReader.swift:40-46`) | — | — |
| **SRT** | Transport: libsrt (`ThirdParty/libsrt/README.md:18-23`). Demux: libav `mpegts` via a custom AVIOContext, no libav network code (`SRTSession.m:790-837`) | H.264, HEVC: Apple VideoToolbox (`SRTFrameRouter.swift:933`, `LiveVideoDecoder.swift:5-7, 722`). Anything else unsupported (`SRTSession.m:418-423`) | AAC (ADTS): Apple AudioToolbox (`SRTAudioDecoder.swift:5-27, 183`). LATM and every other codec refused (`SRTFrameRouter.swift:1733-1745`). libav's AAC decoder is **not** used here (`SRTAudioDecoder.swift:7-27`) | **Yes.** libav `h264`/`hevc` parsers split the PES into access units (`build_ffmpeg.sh:226-233`); Manifold's own Annex-B scanner and H.264/HEVC access-unit builders (`SRTAccessUnitReader.c:52-76`, `App/H264/`); SPS parsed for colour/chroma (`LiveVideoDecoder.swift:426-439`, `SPSColor/`); ADTS headers walked (`ADTSWalk.swift:5-14`); libav `aac_latm` parser compiled in (`build_ffmpeg.sh:286`) |
| **WHEP (WebRTC)** | Transport: libdatachannel + libjuice + libsrtp2 + usrsctp + Mbed TLS (`ThirdParty/libdatachannel/README.md:9-22`). RTP depacketizing: **Manifold's own** RFC 6184 code, libdatachannel does none (`H264Depacketizer.h:5-20`) | H.264: Apple VideoToolbox (`WHEPClient.swift:209`). VP8/VP9 offered (`DataChannelBridge.m:326-342`) but not handled (`DataChannelBridge.m:1252-1254`) | Opus: Apple AudioToolbox (`WHEPAudioDecoder.swift:102-126`); RTP payload stripped by Manifold (`DataChannelBridge.m:1739`) | H.264 NAL/SPS, as SRT (`H264AccessUnitBuilder`) |
| **HLS** | Apple `AVPlayer` (`HLSClient.swift:97-98`) | Apple | Apple; Manifold taps decoded PCM (`HLSAudioTap.swift:5`) | — |
| **NDI** | NDI runtime `libndi.dylib`, **dlopen'd from the user's install, not bundled** (`NDIBridge.mm:50-74`) | NDI runtime; Manifold asks for uncompressed UYVY (`NDIBridge.mm:317, 522`) | NDI runtime; delivers float PCM (`NDIBridge.mm:718-719`) | — |
| **DeckLink (output only)** | — | — (Manifold packs frames into v210, a pixel layout, not a codec: `DeckLinkService.swift:383`). No DeckLink input exists (no `IDeckLinkInput` in `DeckLinkBridge.mm`) | PCM out | — |

## 3. What Manifold encodes

| Output | Format | Encoded by | Evidence |
|---|---|---|---|
| Export Frame, Export Frame for Support | 16-bit PNG | Apple ImageIO | `MetalVideoRenderer.swift:6694-6699` |
| Live still export (SRT/WHEP) | PNG | Apple ImageIO | `LiveVideoDecoder.swift:894-895` |
| Share Frame | 8-bit sRGB JPEG, q 0.9 | Apple ImageIO | `ShareJPEG.swift:51`, `MetalVideoRenderer.swift:6484-6486`, `FrameShare.swift:9-12` |
| Marker thumbnails | JPEG, q 0.8 | Apple Core Image | `MarkerThumbnailer.swift:242-243` |
| Live audio capture (debug) | WAV, uncompressed PCM | Manifold writes the bytes | `LiveAudioWAVCapture.swift:5-7, 51`. Behind `#if DEBUG`, which the shipping Profile configuration sets (`project.yml:82`), so it is in shipped builds |
| Marker/chapter exports | Text (EDL, XML, ffmetadata, YouTube text) | Manifold | `Markers/MarkerChapterExport.swift:2-3` |

No audio or video encoder exists anywhere: no `AVAssetWriter`, `VTCompressionSession` or `AVAssetExportSession` in `App/` or
`Packages/` (grep, and `AudioChannelLayoutBridge.swift:314-315`). The bundled libav has **no encoders and no muxers**,
asserted at build time (`build_ffmpeg.sh:1124-1135`).

## 4. Bundled third-party code

### FFmpeg n8.1.1 (commit `239f2c733de4`), LGPL-2.1-or-later, shared dylibs in `Contents/Frameworks`

Configure line, read back from the shipped `ThirdParty/ffmpeg/lib/libavcodec.62.dylib` (`strings`), matching
`build_ffmpeg.sh:252-270`:

```
--enable-shared --disable-static --install-name-dir='@rpath' --disable-programs --disable-doc
--disable-autodetect --disable-network --disable-everything
--enable-decoder=dnxhd --enable-decoder=prores
--enable-decoder='pcm_s16le,pcm_s24le,pcm_s32le,pcm_s16be,pcm_s24be,pcm_f32le,aac,aac_latm'
--enable-demuxer=mov --enable-demuxer=mxf --enable-demuxer=mpegts
--enable-parser=h264 --enable-parser=hevc --enable-protocol=file --enable-swscale --disable-x86asm
--extra-cflags='-mmacosx-version-min=15.0' --extra-ldflags='-mmacosx-version-min=15.0'
```

| Kind | Enabled (`build_ffmpeg.sh:284-290`, asserted against config.h and the runtime dylibs) |
|---|---|
| Decoders | `aac`, `aac_latm`, `dnxhd`, `prores`, `pcm_f32le`, `pcm_s16be`, `pcm_s16le`, `pcm_s24be`, `pcm_s24le`, `pcm_s32le` |
| Parsers | `h264`, `hevc`, `aac_latm` (pulled in by the `aac_latm` decoder) |
| Demuxers | `mov` (mov, mp4, m4a, 3gp, 3g2, mj2), `mxf`, `mpegts` |
| Protocols | `file` only; no network |
| Encoders, muxers, bitstream filters | **none** (`build_ffmpeg.sh:1124-1135`) |
| Libraries shipped | libavcodec, libavformat, libavutil, libswscale, libswresample (`build_ffmpeg.sh:144`). libavdevice/libavfilter built, not shipped |
| GPL / nonfree / version3 | all off (`CONFIG_GPL 0`, `CONFIG_NONFREE 0`, `CONFIG_VERSION3 0`; `THIRD_PARTY_NOTICES.md:38-47`) |

The component list above is from the configure line and the script's own assertions. I did not re-run the script's
runtime enumeration (`--verify-only` LAYER 3) for this document, because it compiles a probe outside the repo. libav's
codec *name* table is compiled in whole, so it can name codecs it cannot decode (`UnsupportedCodec.swift:9-10`).

### Other bundled libraries (all static, in the app binary)

| Component | Version | License | Codec content | Evidence |
|---|---|---|---|---|
| libsrt | 1.5.6 | MPL-2.0 | None: transport and AES encryption | `ThirdParty/libsrt/README.md:10-23` |
| libdatachannel | 0.24.5, **one local patch** | MPL-2.0 | None: transport; no inbound depacketizing; no FFmpeg | `ThirdParty/libdatachannel/README.md:9-30, 74-78` |
| libjuice | 1.7.2 | MPL-2.0 | None (ICE) | `THIRD_PARTY_NOTICES.md:20` |
| libsrtp2 | 2.8.0 | BSD-3-Clause | None (SRTP) | `THIRD_PARTY_NOTICES.md:22` |
| usrsctp | no version in tree | BSD-3-Clause | None (SCTP) | `THIRD_PARTY_NOTICES.md:21` |
| plog | with libdatachannel | MIT per `THIRD_PARTY_NOTICES.md:23`; MPL-2.0 per `ThirdParty/libdatachannel/README.md:127` | None (logging) | see open question 6 |
| Mbed TLS | 3.6.7 | Apache-2.0 (dual) | None (DTLS, SRT crypto) | `THIRD_PARTY_NOTICES.md:24` |
| Blackmagic DeckLink SDK dispatch glue | 16.0 | Blackmagic per-file notice / SDK EULA | None | `project.yml:142-145`, `THIRD_PARTY_NOTICES.md:26` |

### Used but NOT bundled

| Component | How Manifold reaches it | Evidence |
|---|---|---|
| NDI runtime (`libndi.dylib`), NDI SDK License | dlopen at runtime from the user's install; NDI features absent without it. Its license file lists Opus among NDI's components (`App/Licenses/NDI-libndi_licenses.txt:168`) | `NDIBridge.mm:50-74`, `THIRD_PARTY_NOTICES.md:25` |
| Blackmagic Desktop Video driver | The installed driver is the runtime; no dylib linked | `project.yml:142-144` |
| Apple Pro Video Formats (DNxHR 4:4:4 decode) | Loaded by VideoToolbox from `/Library/Video/Professional Video Workflow Plug-Ins` if installed | `ProVideoWorkflow.swift:76-78, 101` |
| macOS frameworks | AVFoundation, VideoToolbox, AudioToolbox, CoreMedia, ImageIO, Core Image | §2, §3 |

## 5. For the attorney

**Codecs Manifold itself ships code for** (all inside the LGPL FFmpeg dylibs unless noted):

1. **ProRes** decoder (libav `prores`). Fallback only: used when VideoToolbox will not open a ProRes stream read from MXF or a malformed .mov.
2. **DNxHD / DNxHR** decoder (libav `dnxhd`). The primary and usually only decoder for DNx files.
3. **AAC** decoders (libav `aac`, `aac_latm`). Used for AAC audio in files read through libav (MXF, DNx .mov, container route). Not used for SRT.
4. **PCM** decoders (libav `pcm_*`).
5. **Parsers, no decoder:** H.264 and HEVC (libav parsers, and Manifold's own NAL, access-unit and SPS code in `App/H264/`, `App/WebRTC/H264Depacketizer.c`, `Packages/ManifoldCore/Sources/SPSColor/`); AAC-LATM (libav parser) and ADTS framing (Manifold, `ADTSWalk.swift`); ProRes frame header (`ProResFrameHeader.swift`); Dolby Vision configuration record (via libav, `DolbyVision.swift`); CEA-608/708 caption data counted (`CaptionPresence.swift`).
6. **Encoders: none.** PNG and JPEG are written by macOS.

**Open questions**

1. Does shipping H.264/HEVC **parsers** (bitstream splitting and SPS reading, no decode) carry any patent-pool exposure, given every decode is by Apple's licensed decoder?
2. Do the bundled **AAC** decoders need a license of their own, given they are only reached for libav-routed files? Could they be removed and AAC sent to AudioToolbox, as SRT already does?
3. **ProRes** and **DNx**: any Apple or Avid licensing position on shipping third-party (FFmpeg) decoders for them?
4. The WHEP offer **advertises VP8 and VP9** (`DataChannelBridge.m:326-342`) that Manifold cannot depacketize or decode. Is advertising a codec that is not implemented a licensing concern? (It is also a functional defect: a server that picks VP8 gets no picture.)
5. **libdatachannel is patched** (`scripts/patches/libdatachannel-recvonly-rtcp.patch`), but its README says "We modify none" of the MPL files (`ThirdParty/libdatachannel/README.md:20-30` vs `:134`). MPL-2.0 requires modified source files to be made available. Is that obligation met? **UNKNOWN** from the repo.
6. **plog's license** is stated two ways (MIT vs MPL-2.0, §4). Which is correct is **UNKNOWN** from the repo.
7. **libdatachannel has no provenance chain**: the shipped archives came from a hand-driven build, so what is in them is not established by the repo (`ThirdParty/libdatachannel/README.md:67-71`).
8. Which codecs macOS decodes on the AVFoundation path (MP3, AC-3, E-AC-3, FLAC, MPEG-2, AV1, …) is up to macOS and not restricted by Manifold. Does relying on the OS decoder for these need anything from Manifold?
