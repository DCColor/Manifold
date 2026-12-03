# JPEG 2000, IMF and DCP playback: scoping audit

Status: read-only scoping audit, 2026-11-28. No app code changed, no Manifold build, nothing installed.
Requested scope: JPEG 2000 MXF files, IMF packages and unencrypted DCPs.

**Marking.** Every claim is marked **CONFIRMED** with its source (file:line, a command run here, or a URL), or
**UNKNOWN**. Measurements were made on this Mac (Apple M4 Max, 16 cores = 12 P + 4 E, `sysctl`) with
`/opt/homebrew/bin/ffmpeg` (8.1.1, martin-riedl.de static build), run read-only. Test media was opened in place,
read-only. The two short derived clips in §2 were made in `~/Code/_scratch/manifold-j2k` and deleted once measured.

**Samples used.**

| Label | What it is | Source |
|---|---|---|
| **DCP-4K** | Client SMPTE OV DCP on `/Volumes/DCCOLOR` (name withheld), one reel. Picture MXF: JPEG 2000 "digital cinema 4K", `xyz12le`, 4096×1716, 24 fps, 166.7 Mb/s average, 8673 frames. Separate sound MXF: `pcm_s24le`, 48 kHz, 2 ch. CPL namespace `429-7/2006`, no `KeyId` (unencrypted), `MainSoundConfiguration` "Wild Track Format" | CONFIRMED: `ffmpeg -i` on both MXFs, CPL read with titles redacted |
| **HD-J2K** | `TEST FLIP/MXF TEST/The_Righteous_Gemstones_404.mxf`, 32.8 GB OP1a. JPEG 2000, `yuv422p10le`, BT.709, 1920×1080, 23.98 fps, 108 Mb/s, 6 stereo PCM tracks, one SMPTE 436M ANC track | CONFIRMED: `ffmpeg -i` |
| **2K-cin** | 96 frames of DCP-4K decoded at `-lowres 1` and re-encoded with `libopenjpeg -profile:v cinema2k`: 2048×858 `xyz12le`, 108 Mb/s. Deleted after measuring | CONFIRMED: made and measured here |
| **4K-cin** | 48 frames of DCP-4K re-encoded with `libopenjpeg -profile:v cinema4k`: 4096×1716 `xyz12le`, 215 Mb/s, close to the 250 Mb/s DCI cap. Deleted after measuring | CONFIRMED: made and measured here |
| **Feature DCP** | Client SMPTE OV feature on a NAS volume (name and path withheld), one reel, 3996×2160 `xyz12le` at 199.8 Mb/s, 5.1 at 48 kHz, burned-in subtitles, no subtitle asset. Details in §8b | CONFIRMED: §8b |

No IMF package and no HTJ2K sample exists on this Mac or the share: the only `ASSETMAP`/`CPL` found belong to DCP-4K
(CONFIRMED: `find` over `TEST FLIP`, listing of the DCP folder; a Spotlight search of the SMB volume hung and was stopped).

---

## 1. Today: what the vendored libav contains

| Claim | Status |
|---|---|
| The configure line is `--disable-everything` followed by explicit enables: decoders `dnxhd`, `prores`, `pcm_s16le,pcm_s24le,pcm_s32le,pcm_s16be,pcm_s24be,pcm_f32le,aac,aac_latm`; demuxers `mov`, `mxf`, `mpegts`; parsers `h264`, `hevc`; protocol `file`; `--disable-autodetect`, `--disable-network` | CONFIRMED: `scripts/build_ffmpeg.sh:250-273` |
| The build asserts these exact sets, so any other component fails the build: `EXPECTED_DECODERS` (11 names), `EXPECTED_DEMUXERS=(mov mpegts mxf)` | CONFIRMED: `scripts/build_ffmpeg.sh:285-291` |
| **The shipped dylib** (`ThirdParty/ffmpeg/lib/libavcodec.62.dylib`), queried at runtime: `jpeg2000` decoder **absent**; `libopenjpeg` decoder **absent**; `imf` demuxer **absent**; `mxf` demuxer **present**; `prores`, `dnxhd`, `pcm_s24le` present. `avcodec_configuration()` returns the configure line above | CONFIRMED: ctypes probe of the staged dylibs, this session |
| The old static build tree agrees: `CONFIG_JPEG2000_DECODER 0`, `CONFIG_LIBOPENJPEG 0`, `CONFIG_IMF_DEMUXER 0`, `CONFIG_MXF_DEMUXER 1` | CONFIRMED: `~/Code/Manifold/manifold-ffmpeg-srt/FFmpeg-n8.1.1/config_components.h:164,1835,1890`, `config.h:563` |
| The `mxf` demuxer maps J2K essence to `AV_CODEC_ID_JPEG2000` (picture essence UL `…0d01030102 0c…`, J2K wrapping, and the "JPEG 2000 code stream" coding UL), and sets `xyz12` for DCI 2K/4K Rsiz profiles | CONFIRMED: n8.1.1 `libavformat/mxfdec.c:1450-1454,1630,1660`; `libavformat/mxf.c:48` |
| MXF **demux** of J2K therefore works in the shipped build; only the **decoder** is missing | CONFIRMED by the two rows above |
| The shared-build work folder named in the script (`~/Code/Manifold/manifold-ffmpeg-build`) no longer exists. The shipped dylib's recorded `--prefix` is `/Users/robbiecarman/manifold-ffmpeg-build/prefix`, which is in the home folder (it predates the `~/Code` layout rule) | CONFIRMED: `build_ffmpeg.sh:131`, `ls ~/Code/Manifold`, `avcodec_configuration()` output |

**Route a J2K MXF takes today, and what happens.**

1. `loadAsset` sees the `.mxf` extension and skips AVFoundation entirely. CONFIRMED: `FrameEngine.swift:2889,2925`.
2. `loadMXF` sets `hasMedia = true` and `useLibav = true`, probes chroma through libav, installs the libav scrub
   producer and calls `beginReading`. CONFIRMED: `FrameEngine.swift:3476-3493`.
3. `LibavFrameSource.open` gets through `avformat_open_input` and `avformat_find_stream_info` (the MXF demuxer is
   present), then `avcodec_find_decoder(AV_CODEC_ID_JPEG2000)` returns NULL and it throws `LibavError.noDecoder`.
   CONFIRMED: `LibavFrameSource.swift:260,271,289`. The same failure was recorded by hand for HD-J2K in
   `docs/BUGS.md:11387` and `docs/scrub-fixtures/README.md:384-389`.
4. `beginLibavReading` catches the error, prints `libav open failed … noDecoder` and returns. It sets no
   `playbackNotice` and no banner. CONFIRMED: `FrameEngine.swift:3895-3897`.
5. What the window then shows (black, the previous state, or a partial inspector) is **UNKNOWN**: it was not run,
   per the no-build rule. The code path says the user gets no message.

ProRes in MXF (the RDD 44 mapping used by IMF Application ProRes) **already plays**: every `.mxf` ProRes stream
decodes through VideoToolbox, with libav's software ProRes behind it. CONFIRMED: `FrameEngine.swift:607-613`;
`mxfdec.c:1638` (ProRes UL). So a single ProRes IMF track file opens today as a plain MXF. Whether real IMF ProRes
track files (RDD 44 descriptors, IMF audio track files) open cleanly is **UNKNOWN**: there is no sample.

---

## 2. Decode speed

Method: `ffmpeg -benchmark -threads N -i <file> -frames:v 240 -f null -`, which decodes only (no conversion, no
output). fps = frames ÷ `rtime`. "Core-s/frame" = `utime` ÷ frames: the CPU cost of one frame, whatever the thread
count. Manifold's libav decoder uses **cores − 1 = 15 threads** on this Mac (`LibavFrameSource.swift:300-302`).
All rows CONFIRMED, measured this session.

| Sample | 1 thr | 4 thr | 8 thr | 12 thr | **15 thr** | 16 thr | Core-s/frame (15 thr) | Cores busy at 24 fps |
|---|---|---|---|---|---|---|---|---|
| **DCP-4K** 4096×1716 XYZ 12-bit, 167 Mb/s | 2.7 | 10.4 | 17.0 | 21.7 | **24.2** | 24.7 | 0.535 | **≈12.8 of 16** |
| **4K-cin** 4096×1716, 215 Mb/s (near the cap) | — | — | 16.5 | — | **21.3** | 23.9 | 0.508 | **≈12.2, and still short of 24** |
| **Feature DCP** 3996×2160 XYZ 12-bit, 199.8 Mb/s (§8b), six 240-frame windows across the film | — | — | — | — | **43.7–47.0** (slowest window 43.7) | 46.8 (slowest window) | 0.268–0.282 | **≈6.6–6.8** |
| DCP-4K at `-lowres 1` (2048×858 out) | 11.7 | — | 75.0 | — | **110.8** | — | 0.113 | ≈2.7 |
| **2K-cin** 2048×858 XYZ 12-bit, 108 Mb/s | 6.4 | — | 44.1 | — | **63.5** | — | 0.184 | ≈4.4 |
| **HD-J2K** 1080p 4:2:2 10-bit YCbCr, 108 Mb/s | 7.6 | 27.5 | 50.6 | — | **77.0** | — | 0.167 | ≈4.0 |

Peak memory reported by `-benchmark` at 15 threads: 2.8 GB (DCP-4K), 1.6 GB (lowres), 1.3 GB (HD-J2K). CONFIRMED
as printed; ffmpeg labels the value KiB, but the numbers only make sense as bytes (macOS `ru_maxrss` is bytes).
Frame threading holds one frame per thread.

The DCP-4K and feature DCP rows above were measured reading the MXFs directly from SMB shares on the NAS. The
controlled comparison below replaces them as the 4K reference numbers.

### 2.0 Controlled 4K comparison (2026-11-28)

**Setup.** All the DCPs here live on the same NAS (10.25.2.125), mounted over SMB (`smbfs`): DCP-4K on the DCCOLOR
share, the feature and the episode DCP (§2.0.1) on another share. From each, a 240-frame window was copied with `ffmpeg -ss <t> -i <picture MXF> -map 0:v
-c copy -frames:v 240` into a Matroska file in `~/Code/_scratch` on the internal SSD. Each file was then decoded 3
times, alternating, with `ffmpeg -benchmark -threads 15 -i <copy> -f null -`. Nothing else heavy was running:
load average 3.7–4.4 before the runs, from WindowServer, a browser, Camera Hub and VS Code. The copies were deleted
afterwards. CONFIRMED: run this session.

- DCP-4K window: t = 120 s. It is the window behind the first table row, and it sits at that file's rate cap.
- Feature window: t = 1200 s, the slowest of the six windows in §8b.

**DCP-4K, the first 4K DCP measured.** CONFIRMED unless marked:

| Field | Value |
|---|---|
| Read from (first run) | Network: NAS SMB share (`/Volumes/DCCOLOR`, `smbfs`), not local |
| Package | SMPTE OV, 2 MXF + 4 XML, 7.33 GB on disk; picture MXF 7,528,850,048 bytes |
| Bitrate | 166.7 Mb/s average over 8673 frames (6:01). Rate-capped near 1.09 MB/frame: 6526 frames (75%) are ≥1.08 MB. Minutes 1–4 average 1.092 MB per frame; the last ~1.5 minutes are near-empty (minute 6: 16 KB per frame, presumably black; that is an inference, not a measurement) |
| Bytes/frame, whole file | mean 868,018, max 1,092,768, min 16,457 (`-c copy -f framecrc` over every frame) |
| Bytes/frame, measured window | mean 1,092,076, max 1,092,768 |
| Codestream | Rsiz 0x0004 (DCI 4K), 4096×1716, 3 × 12-bit, one tile, **1 quality layer**, CPRL with POC (resolutions 0–5, then 6), TLM, 6 tile-parts/frame, 6 levels, **32×32 code-blocks**, precincts 128×128 (LL) then 256×256, **9/7 irreversible**, MCT on, no SOP/EPH, no PLT/PLM/PPM |
| Encoder | Kakadu v8.4 (COM marker) |
| Other load during the first run | **UNKNOWN** beyond this session's own commands. The first sweep (20:56–20:59 UTC) overlapped a directory listing and probe of the same DCP folder, which was stopped at 20:58 |

**Controlled runs** (15 threads, internal SSD; CPU = (user + sys) ÷ rtime):

| Window | Run | fps | Bytes/frame (mean) | CPU | Core-s/frame |
|---|---|---|---|---|---|
| DCP-4K | 1 | 25.6 | 1,092,076 | 1289% (12.9 cores) | 0.493 |
| DCP-4K | 2 | 25.1 | 1,092,076 | 1277% (12.8 cores) | 0.497 |
| DCP-4K | 3 | 25.2 | 1,092,076 | 1286% (12.9 cores) | 0.498 |
| Feature | 1 | 47.3 | 1,040,732 | 1307% (13.1 cores) | 0.267 |
| Feature | 2 | 47.1 | 1,040,732 | 1306% (13.1 cores) | 0.267 |
| Feature | 3 | 47.2 | 1,040,732 | 1315% (13.1 cores) | 0.269 |

**Result: the gap stays.** 25.3 fps against 47.2 fps, a ratio of 1.87×, with run-to-run spread under 2%. Compared
with the first readings over the network, the local copies decode a little faster: DCP-4K by 4% (24.2 → 25.3) and
the feature's window by 8% (43.7 → 47.2). The network or the setup cost a few per cent, not the 2×. The share is
not the bottleneck: a later `-c copy` pass read DCP-4K's whole 7.5 GB picture MXF in 5.3 s, while real time needs
about 26 MB/s. CONFIRMED.

**What differs in the codestreams.** Parsed from all 240 frames of each window:

| | DCP-4K | Feature | Same? |
|---|---|---|---|
| Rsiz, depth, tiles, tile-parts | 0x0004, 12-bit ×3, 1 tile, 6 tile-parts | same | yes |
| Quality layers | 1 | 1 | yes |
| Code-block size, style | 32×32, style byte 0x00 (no bypass, reset, termall, vertical causal, predictable termination or segmentation symbols), no COC | same | yes |
| Precincts | 128×128 (LL), 256×256 ×6 | same | yes |
| Progression, POC, TLM | CPRL, POC 0–5 then 6, TLM | same | yes |
| Wavelet, MCT | 9/7, on | same | yes |
| Quantisation (QCD, all 19 step sizes, 2 guard bits) | byte-identical | byte-identical | yes |
| Encoder | Kakadu v8.4 | Kakadu v8.4 | yes |
| Picture | 4096×1716 = 7.03 Mpx | 3996×2160 = 8.63 Mpx | no |
| Bytes/frame | 1,092,076 (0.155 B/px) | 1,040,732 (0.121 B/px) | 5% more for DCP-4K, 28% more per pixel |
| Bytes in resolutions 0–5 (the 2K image), tile-parts 1–3 | 350,948 (32%) | 694,956 (67%) | no |
| Bytes in resolution 6 (the 4K level), tile-parts 4–6 | 740,934 (**68%**) | 345,583 (**33%**) | no: 2.1× |
| Decode at `-lowres 1` (drops resolution 6) | 0.105 core-s/frame, 115 fps | 0.135 core-s/frame, 94 fps | the feature is *dearer* at 2K |

The 4K level costs DCP-4K ≈0.39 core-s per frame (0.495 − 0.105) and the feature ≈0.13 (0.268 − 0.135), which is
3×. CONFIRMED: byte split and lowres timings above. With two DCPs, the first reading was that DCP-4K's extra fine
detail or grain pulls bytes into the 4K level, and that those bytes make it slow. The episode DCP below tests that
reading, and it does not hold as stated.

### 2.0.1 A third DCP: an episode DCP

Client material on the same NAS, on the same share as the feature, read in place, never copied into the repo, and
not named here. Same method as above: three 240-frame windows (dark, mid and bright), picked from a low-resolution
brightness scan (mean grey level of one frame per minute, then every 2 s around the candidates). CONFIRMED unless
marked.

| Field | Value |
|---|---|
| Package | **SMPTE** (CPL `429-7/2006` with `429-16/2014` metadata), signed CPL (`xmldsig`), unencrypted (no `KeyId`). **One reel**, 79,408 frames at 24 fps (55:08.67). Files: one picture MXF (82,569,306,121 bytes), one sound MXF, CPL, PKL, ASSETMAP, VOLINDEX; 85.3 GB on disk. No subtitle or closed-caption asset |
| Markers | `MainMarkers`: FFOC 0, FFEC 78716, LFEC 79407, LFOC 79407. The marker asset's `IntrinsicDuration` is 79407, one frame shorter than the picture and sound (79408), so the LFOC/LFEC offset of 79407 falls just past the marker asset's own range. A finding to handle leniently, not a defect for Manifold to fix |
| Picture | JPEG 2000 "digital cinema 4K", `xyz12le`, ST 428-1, **3996×2160** (flat), 199.6 Mb/s |
| Bytes/frame, whole file | mean 1,039,777, max 1,040,736, min 1,636. **99.9%** of frames (79,335) are within 1% of the cap. Every 5-minute block from 5 to 55 min averages 1,040,7xx (`-c copy -f framecrc` over every frame) |
| Sound | `pcm_s24le`, 48 kHz, **5.1**, `MainSoundConfiguration` "Wild Track Format" |
| Track-file timecode | Picture 01:00:00:00, sound 01:02:30:00: the same mismatch as the feature DCP (§8b) |
| Codestream | **Identical to the other two**: Rsiz 0x0004, one tile, 1 layer, CPRL + POC (0–5, then 6), TLM, 6 tile-parts, 6 levels, 32×32 code-blocks, the same precincts, 9/7, MCT on, and a byte-identical QCD |
| Encoder | Kakadu v8.4 (COM marker) |

**Controlled runs** (15 threads, internal SSD, 3 runs each, alternating; load average 2.7–3.6 before the runs):

| Window (mean grey, 0–255) | fps, runs 1/2/3 | CPU | Core-s/frame | Bytes/frame | Bytes in res. 6 (4K level) | `-lowres 1` core-s/frame |
|---|---|---|---|---|---|---|
| Dark, t = 2032 s (14–32) | 46.8 / 46.1 / 46.9 | 12.9–13.1 cores | 0.269–0.270 | 1,040,732 | 285,804 (**27.5%**) | 0.140 |
| Mid, t = 300 s (≈100) | 42.9 / 44.2 / 45.2 | 12.6–13.1 cores | 0.280–0.283 | 1,040,733 | 219,487 (**21.1%**) | 0.158 |
| Bright, t = 1200 s (161–185) | 43.3 / 41.8 / 42.2 | 12.0–12.7 cores | 0.275–0.282 | 1,040,733 | 135,331 (**13.0%**) | 0.172 |

**All three DCPs side by side** (controlled, 15 threads; per-byte cost = core-s/frame ÷ bytes/frame):

| Window | fps | Core-s/frame | Bytes/frame | Res. 6 share | Cost per MB |
|---|---|---|---|---|---|
| DCP-4K, t = 120 s | 25.3 | 0.496 | 1,092,076 | 68% | **0.45 core-s** |
| Feature, t = 1200 s | 47.2 | 0.268 | 1,040,732 | 33% | 0.26 |
| Episode, dark | 46.6 | 0.270 | 1,040,732 | 27.5% | 0.26 |
| Episode, mid | 44.1 | 0.281 | 1,040,733 | 21.1% | 0.27 |
| Episode, bright | 42.4 | 0.278 | 1,040,733 | 13.0% | 0.27 |

**Does the episode support the grain/fine-detail explanation?** Only in part. CONFIRMED readings from the tables:

- **Against it.** Inside the episode, the 4K-level share runs from 13% to 27.5%, and the window with the most
  4K-level bytes (dark) is the *fastest*. Every episode window costs 0.27–0.28 core-s/frame, the same as the feature
  at 33%. So between 13% and 33% of bytes in the 4K level, the split does not set the speed.
- **Where the cost does follow bytes.** At these fixed frame sizes, the 2K part's cost rises with its bytes
  (0.140 → 0.158 → 0.172 core-s for 755 → 821 → 905 KB). The 4K level's cost (full minus lowres) falls with its
  bytes (0.130 → 0.123 → 0.106 for 286 → 219 → 135 KB). The two cancel out. At the cap, a frame costs about the same
  wherever its bytes sit.
- **What makes DCP-4K different.** Not only where its bytes sit: each byte costs 1.75× more, at every level. Its 2K
  part costs 0.30 core-s per MB against 0.19 for the other two DCPs. Its 4K level costs 0.53 per MB, while a straight
  line through the episode's three points predicts ≈0.20 core-s for its 741 KB. In fact it costs 0.39.
- **Reading (inference, not measured).** Decode time in JPEG 2000 Part 1 follows the number of coding passes and the
  samples each pass visits, more than the bytes. A picture full of grain or noise makes many coefficients
  significant in many bit-planes, so the decoder does more work per byte. That fits DCP-4K, and it fits the 4K-level
  share being high. But the share alone does not predict speed: the dark episode window has a high share and is fast.
  Confirming the mechanism needs the code-block pass counts, from decoding the packet headers or from an
  instrumented decoder. Not done here; **UNKNOWN**.
- **Code-block style ruled out.** The code-block style byte (SPcod/SPcoc bits: selective arithmetic-coding bypass,
  context reset, terminate every pass, vertically causal context, predictable termination, segmentation symbols) is
  **0x00, no options set**, in every DCP here. That covers DCP-4K (t = 120 s), the feature (t = 1200 s), the episode
  (t = 2032 s and t = 1200 s) and the Interop 2K (t = 517 s). None of these frames carries a COC marker, in the main
  header or in any tile-part header, so no component overrides the style. The coding-mode options are identical, so
  they do not explain DCP-4K's 1.75× per-byte cost. CONFIRMED: 24 frames per window, parsed from
  `ffmpeg -c copy -f data`, 2026-11-28.
- **Which picture traits cost more** (grain, noise, or the source and its grade): **UNKNOWN**. Among three DCPs,
  one is the outlier. The other two, a feature and an episode from the same facility and encoder, both cost
  ≈0.27 core-s/frame at about 1.04 MB per frame, about 46 fps at 15 threads.

### 2.0.2 A fourth DCP: a 2K scope Interop DCP

Client material on the NAS, read in place, not named; package details in §3.2. Same method: two 240-frame windows
picked from a low-resolution brightness scan, copied to the internal SSD and decoded 3 times each at 15 threads,
alternating (load average 4.2–5.0 before the runs). CONFIRMED unless marked.

- **Picture:** Rsiz 0x0003 (DCI 2K), 2048×858, 12-bit ×3. Kakadu v8.4.
- **Codestream:** the 2K form of the same settings: one tile, 1 layer, CPRL, TLM, no POC, 3 tile-parts (one per
  component), **5 levels**, 32×32 code-blocks, the same precincts, 9/7, MCT on. Its QCD carries the same step sizes
  as the 4K DCPs' table without the finest level (2 → 1 guard bit).
- **Bitrate:** 163.9 Mb/s average, capped at 910,599 bytes per frame. 14,028 of 15,041 frames (93.3%) are within 1%
  of the cap; minutes 1–8 average 910,58x; whole file mean 853,647, min 549.
- **Pixel count:** 2048×858 is exactly the picture DCP-4K yields at `-lowres 1`, so its cost is directly comparable
  with DCP-4K's 2K part.

| Window (mean grey, 0–255) | fps, runs 1/2/3 | CPU | Core-s/frame | Bytes/frame | Core-s per MB |
|---|---|---|---|---|---|
| Dark, t = 517 s (36–38) | 65.6 / 65.3 / 65.5 | 13.0–13.1 cores | 0.196–0.197 | 910,587 | **0.216** |
| Brighter, t = 79 s (75–80) | 62.8 / 63.8 / 64.8 | 12.6–13.0 cores | 0.197 | 910,588 | **0.217** |

**2K against 2K-equivalent** (core-s per MB of the 2K image; for the 4K DCPs, the `-lowres 1` decode and the bytes in
resolutions 0–5, §2.0 and §2.0.1):

| Source | Core-s/frame | Bytes | Core-s per MB |
|---|---|---|---|
| DCP-4K (scope short), 2K part | 0.105 | 350,948 | **0.30** |
| Feature (flat), 2K part | 0.135 | 694,956 | 0.19 |
| Episode (flat), 2K part, three windows | 0.140–0.172 | 754,734–905,208 | 0.19 |
| **Interop 2K (scope short), whole frame** | 0.197 | 910,588 | **0.22** |

**Verdict: in line with the feature and episode, not high like DCP-4K.** 0.22 is about 15% above 0.19 and well
under 0.30. CONFIRMED arithmetic from the measurements above. Two caveats:
- A native 2K frame and a lowres-1 decode of a 4K frame are close but not identical work. The lowres decode still
  parses the 4K level's packets and skips them, and its 2K part is a sub-image of a 4K encode.
- Bytes per frame differ (0.35 MB vs 0.91 MB), and per-MB cost need not be linear. **UNKNOWN** how much of the 15%
  comes from either.

**Does "scope" explain DCP-4K's cost? No.** CONFIRMED in what it measures:
- This sample is scope 2.39, a short, from the same facility and encoder, with the same quantisation, and it costs
  ≈0.22 core-s/MB, the flat DCPs' level.
- Scope only changes the frame's height, and per-MB cost scales with content, not frame shape.
- DCP-4K stays the single outlier.

It also shows "short vs feature" and Interop vs SMPTE are not the factor. What in DCP-4K's picture makes it dearer per
byte stays **UNKNOWN**, with dense grain or noise as the leading inference (§2.0.1).

Reading the table:

- **2K DCP, HD and 2K J2K: the native FFmpeg decoder is enough.** 63 to 77 fps at Manifold's thread count, about
  4 cores at 24 fps; a native 2K Interop DCP from your facility decodes at 63–66 fps (§2.0.2). CONFIRMED above. Headroom for 48/60 fps HFR at 2K looks adequate but is **UNKNOWN**: no HFR
  sample.
- **4K DCP: whether it is real time depends on content, by 2×.** Under controlled conditions (§2.0 below) the
  feature DCP's slowest window decodes at 47.2 fps (≈6.4 cores at 24 fps) and DCP-4K's heaviest window at 25.3 fps
  (≈11.9 cores); the 4K-cin re-encode ran at 21.3 fps. An episode DCP's three windows ran at 42–47 fps (§2.0.1).
  CONFIRMED. All three DCPs have **identical codestream headers** and the same encoder, with bytes per frame within 5%.
  DCP-4K is the outlier: each byte costs 1.75× more to decode. The likely cause is denser picture content, such as
  grain or noise, but that is not proven, and the share of bytes in the 4K level does not predict speed (§2.0.1).
  The gap is the picture, not the network read, the load, the container or the encoder. Manifold also needs CPU for the per-frame
  swscale into a 4:4:4 buffer, the renderer, scopes and audio, and it deliberately leaves a core free because
  saturating them starved the scope completion callbacks (`LibavFrameSource.swift:292-300`). So: **light 4K content
  is plausibly real time in the app; heavy 4K content is not.** The in-app rate for either is **UNKNOWN** until
  measured.
- **4K options**, from cheapest:
  1. **Half-resolution decode** (`lowres = 1`) for window playback when 4K can't keep up: 111 fps (CONFIRMED above).
     This discards the top DWT level, the same thing a 2K projector does with a 4K DCP. Paused, stepped and exported
     frames would decode at full resolution. It would need a banner saying so, under the "never silently" rule
     (CLAUDE.md, chroma rule). Not acceptable for 4K SDI reference output.
  2. **Kakadu**: commercial and generally the fastest Part-1 decoder. Licence cost, see §2.1. Speed on this Mac
     **UNKNOWN**.
  3. **OpenJPEG**: BSD-2. Not expected to be faster than FFmpeg's native decoder (§2.1); **UNKNOWN** here.
  4. **OpenJPH** decodes **HTJ2K only** (ISO 15444-15), not Part-1 J2K, so it cannot decode a DCP (see §2.1). It is
     relevant to HTJ2K IMF only, and FFmpeg's native decoder already decodes HTJ2K (CONFIRMED: n8.1.1
     `libavcodec/jpeg2000htdec.c`, 1512 lines; CAP/HT parsing at `jpeg2000dec.c:444-504`). HTJ2K speed is
     **UNKNOWN**: no sample here, and no HTJ2K encoder is installed (CONFIRMED: no `ojph_*`, `kdu_*`, `opj_*`,
     `grk_*` on PATH).
  5. **frames-sg/j2k** (Rust, MIT/Apache-2.0): Part 1 + HTJ2K on CPU, with experimental Metal. Its Metal path does
     not help single Part-1 frames, so a DCP would run on its CPU route. See §2.2.
  6. **Hardware decode**: none available. There is no JPEG 2000 bundle in `/System/Library/Video/Plug-Ins`
     (CONFIRMED: listing). Whether any built-in VideoToolbox decoder accepts `mjp2` is **UNKNOWN**. ImageIO reads
     JPEG 2000 stills (`docs/STILLS_AND_AUDIO_ONLY_PLAN.md:318`), but that is a still-image path whose speed is
     **UNKNOWN**.

### 2.1 Licences

| Library | Licence | Fit for Manifold | Status |
|---|---|---|---|
| FFmpeg native `jpeg2000` decoder (Part 1 + HTJ2K) | LGPL 2.1+ | ✔ same terms as today's build | CONFIRMED: header of `libavcodec/jpeg2000dec.c` (https://github.com/FFmpeg/FFmpeg/blob/master/libavcodec/jpeg2000dec.c); n8.1.1 local tree |
| FFmpeg `libopenjpeg` **decoder** | removed: commit 60ccb3fe78 "Remove libopenjpeg decoder", 2023-03-30. Only the encoder remains | n/a | CONFIRMED: https://ffmpeg.org/pipermail/ffmpeg-cvslog/2023-April/136656.html; local n8.1.1 `configure:3801` has only `libopenjpeg_encoder_deps` |
| OpenJPEG (libopenjp2) | BSD-2 | ✔ licence. Speed: ASWF calls OpenJPEG 2.5's HT decode "not suitable for playback"; C2RMF measured it 10–15× slower than Kakadu (IIIF workloads, not video) | CONFIRMED: https://github.com/uclouvain/openjpeg/blob/master/LICENSE; https://academysoftwarefoundation.github.io/EncodingGuidelines/EncodeHTJ2K.html; https://merovingio.c2rmf.cnrs.fr/HTJ2K |
| OpenJPH | BSD-2 (© Aous Naman, Kakadu Software, UNSW) | ✔ licence; **HTJ2K only** (Part 15), so useless for DCP. ASWF says FFmpeg's HT decoder "does not have the throughput that OpenJPH has" | CONFIRMED: https://github.com/aous72/OpenJPH/blob/master/LICENSE; ASWF page above |
| Grok | **AGPL v3**; no public commercial terms | ✘ out | CONFIRMED: https://github.com/GrokImageCompression/grok/blob/master/LICENSE |
| Kakadu | proprietary, annual licences, eight types (evaluation up to 6 months, HT-only, …); **no public price list**, quotes from sales. The March 2026 terms add a ban on uploading the software to AI tools | cost + per-seat/terms negotiation; fastest published numbers (Kakadu 8.2.1 `kdu_vex_fast`: 4K HTJ2K Meridian ≈ 130 fps to memory on a 2018 i9 MacBook Pro). Part-1 (DCP) speed on Apple Silicon: **UNKNOWN** | CONFIRMED: https://kakadusoftware.com/licenses/; https://www.frontiersin.org/articles/10.3389/frsip.2022.885644 |
| libxml2 (only for FFmpeg's `imf` demuxer) | MIT-style | ✔ licence; not needed if Manifold parses XML itself (§3.3) | CONFIRMED: https://gitlab.gnome.org/GNOME/libxml2/-/blob/master/Copyright |

HTJ2K in FFmpeg: block decoding landed in commit b9c42cdf8d (2023-04-22, GSoC 2022). Conformance fixes followed:
trac #10905 (lossless), the CAP/CPF placeholder passes (2024-06), and Lcup/Lref/pLSB checks in 8.0.2 and ROI fixes
in 8.0.3. CONFIRMED: https://code.ffmpeg.org/Traneptora/FFmpeg/commit/b9c42cdf8d9c38c9975c7fe5616a7f984a789de8,
https://trac.ffmpeg.org/ticket/10905, https://raw.githubusercontent.com/FFmpeg/FFmpeg/release/8.0/Changelog.
Whether every 8.0.x fix is in the n8.1.1 pin: **UNKNOWN** (likely, since 8.1 branched later, but not checked
commit by commit). A like-for-like fps comparison of FFmpeg vs OpenJPEG vs OpenJPH vs Kakadu at 2K/4K: **UNKNOWN**
(none published; a 2022 ffmpeg-devel figure of ≈826 ms vs ≈90 ms per 4K HT frame could not be verified).

### 2.2 Candidate: frames-sg/j2k

Read from its repository at `main` 9e578dc (2026-11-28; shallow clone in scratch, since deleted), its book and C-API
docs, its v0.14.0 release assets, and the GitHub API. Nothing was built.

| Question | Finding | Status |
|---|---|---|
| What it is | Pure-Rust JPEG 2000 Part 1 + HTJ2K (Part 15) codec. CPU on macOS/Linux/Windows, optional CUDA and Metal crates, C ABI (`j2k-c`), Python, CLI (`j2k`, `opj_decompress`-compatible). Part 2 / JPX not supported | CONFIRMED: `README.md`, `book/format-support.md` |
| Licence | MIT OR Apache-2.0 (workspace `Cargo.toml`); third-party code listed in `NOTICES.md`. GitHub's licence detector reports `NOASSERTION` because of the dual licence | CONFIRMED: `Cargo.toml`; `gh api repos/frames-sg/j2k` |
| Conformance | Claims all 160 T.803 cases (90 classic, 70 HTJ2K) pass on CPU, CUDA and Metal builds | CONFIRMED as claimed: `README.md` "Correctness"; v0.14.0 `metal-macos-aarch64.md` "Final status: pass" |
| **12-bit, 4K, DCI X'Y'Z' codestreams** | Up to 38-bit components; tiles, all progression orders, POC, TLM, tile-parts. Those are the Part-1 features a DCI codestream uses (§2: CPRL + POC + TLM, 6 tile-parts). **No page mentions DCI, digital cinema, Rsiz cinema profiles, X'Y'Z' or MXF**, and the conformance claim is "Profile-1 Cclass-1", not the cinema profiles. It would hand back three 12-bit components, and X'Y'Z' colour stays Manifold's job (§4.1) | Feature list CONFIRMED (`book/format-support.md:12-17`). **DCI codestreams decoding correctly: UNKNOWN**, not tested by the project or here |
| **Metal path at cinema sizes** | Full-image Metal decode writes `Rgb16` for 9–16-bit RGB, so 3 × 12-bit fits the output format. But (a) `Auto` routes only measured **8-bit** gray/RGB cases to Metal; (b) the project measured **classic single images 1.7–25× slower on Metal than CPU**, and no half-res decode qualified; (c) the Metal conformance run: **0/160 device-native, 81 hybrid, 79 CPU-routed** (Apple M4); (d) Metal crates are tier "Experimental". So a DCP frame on Metal is neither faster nor proven | CONFIRMED: `book/gpu.md` (Metal section, routing), `book/performance.md:286-303`, v0.14.0 `metal-macos-aarch64.md` header, `book/stability.md` |
| **HTJ2K at cinema sizes** | HTJ2K decode on CPU and Metal. The project measured single HTJ2K images routing to Metal from 640×480. Its largest benchmark image is 4096×2048 8-bit; the C API notes 8-bit HTJ2K full decodes up to 8192×8192 succeed. No 12-bit 4K HTJ2K video figure | CONFIRMED: `book/performance.md:296-301`, `crates/j2k-c/docs/supported.md:43-55`. 12-bit 4K HTJ2K fps: **UNKNOWN** |
| Speed claims (the project's own, Apple Silicon) | "Fastest decoder we measured in every full-image workload" on Apple Silicon. Classic 4096×2048 at 2 bpp, CLI with 18 threads on an M5 Max: 21.4 ms (Kakadu 36.4 ms), process start and a 25 MB PPM write included. **FFmpeg's native decoder is not in any comparison** | CONFIRMED as the project's claim: `book/performance.md:12-30,172-189`. Independent check: **UNKNOWN** (not run here) |
| C API | `j2k.h` / header-only `j2k.hpp`; decoder reused across codestreams (`j2k_decoder_feed`); decode into caller buffers in native `uint16`; region/reduced-resolution (lowres) decodes; thread control; cancellation; `J2K_ABI_VERSION` at runtime. Metal decode needs a source build with `--features metal` (no CPU fallback). Default output cap 512 MiB | CONFIRMED: `crates/j2k-c/README.md`, `crates/j2k-c/docs/api.md:20-31`, `supported.md:43-60` |
| Support policy | Pre-1.0. Patch releases don't break APIs; minor releases may, with notes. `j2k` core is "Stable"; Metal/CUDA "Experimental". **The C library has no Rust-API promise, only its own ABI version.** Releases v0.11.2 → v0.14.0 in Sep–Nov 2026 (6 releases in 7 weeks) | CONFIRMED: `book/stability.md`; `gh api …/releases` |
| Maturity | Repo created 2026-04-29 (7 months old), 9 stars, 5 forks, 7 contributors, 5 open issues, pushed today | CONFIRMED: `gh api repos/frames-sg/j2k` (2026-11-28) |
| Prebuilt packages | README says a macOS arm64 C package is "attached to each GitHub release", but **v0.14.0 carries only conformance reports** (`*-macos-aarch64.json/.md`, etc.), no library archive | CONFIRMED: `gh api repos/frames-sg/j2k/releases/latest` |
| **Cost: Rust toolchain** | The workspace pins Rust **1.99.0** (`rust-toolchain.toml`) and needs ≥ 1.97. This Mac has **1.95.0** stable only, so building means a rustup toolchain install (refused here). Manifold's release pipeline (Graviton-Releases `docs/stacks/swift.md`) has no Rust step; only the Tauri stack uses Rust. Integration = a new pinned toolchain on the build Mac, a `build_j2k.sh` like the other vendored builds, a static `libj2k.a` linked through a module map, and `NOTICES.md` added to `THIRD_PARTY_NOTICES.md` | Toolchain facts CONFIRMED (`rust-toolchain.toml`, `Cargo.toml`, `rustc --version`, `rustup toolchain list`); stack fact CONFIRMED (`grep -w` over `docs/stacks/*.md`); the integration steps are design |
| **Cost: binary size** | No package to measure and nothing built | **UNKNOWN** |
| **Benchmark here** | **Not run.** `cargo` is present but would auto-install the pinned 1.99.0 toolchain, and no prebuilt `j2k` CLI or C package exists locally or on the latest release | CONFIRMED (`command -v`, release assets) |

**What a benchmark needs:** (1) your OK to install Rust 1.99.0 through rustup (user-level, `~/.rustup`); or (2) a
prebuilt macOS arm64 `j2k-c` package or `j2k` binary, if a future release attaches one. Then `cargo build --release
-p j2k-cli` in `~/Code/_scratch` with `CARGO_HOME` and `CARGO_TARGET_DIR` inside it, plus raw `.j2c` frames cut from
DCP-4K's heavy window and the feature DCP's slowest window (`ffmpeg -c copy -f image2 %05d.j2c`, 240 frames each,
deleted afterwards), and timing with `j2k decode` at 15/16 threads against the FFmpeg rows in §2. Output should
also be checked against FFmpeg's decode (12-bit components, max difference).

---

## 3. Packages: IMF and DCP

### 3.1 FFmpeg's `imf` demuxer (n8.1.1)

| Claim | Status |
|---|---|
| Depends on **libxml2** (`imf_demuxer_deps="libxml2"`) and selects the mxf demuxer. Manifold builds with `--disable-autodetect` and no libxml2, so enabling it means linking libxml2. The macOS SDK ships it (`usr/include/libxml2`, `libxml2.tbd` → `/usr/lib/libxml2.2.dylib`). Whether FFmpeg's configure finds the SDK copy without pkg-config is **UNKNOWN** | CONFIRMED: n8.1.1 `configure:3892-3893`; SDK listing |
| The input is **one CPL**. Assets resolve through ASSETMAP files: by default `ASSETMAP.xml` beside the CPL, or a comma-separated `-assetmaps` list. That list is how a **supplemental package** (VF referring to OV assets) is reached | CONFIRMED: `libavformat/imfdec.c:177,296,660-680,994-998` |
| **Multiple CPLs** in one package: no selection. The caller opens the CPL it wants, so choosing between them is the app's job | CONFIRMED: `imfdec.c` takes `s->url` as the CPL (`:640-666`) |
| **PKL** and hashes are not read | CONFIRMED: no PKL reference in `imfdec.c` or `imf_cpl.c` (grep) |
| **OPL** is not read | CONFIRMED: grep, no OPL handling |
| Virtual tracks handled: **MainImageSequence** (one), **MainAudioSequence** (several) and **MarkerSequence** (parsed). Any other sequence (subtitles, IAB, ISXD, …) is logged "not supported and is ignored" | CONFIRMED: `imf_cpl.c:716-728`; `imfdec.c:602-622` |
| CPL **markers are parsed but not exported**: `FFIMFMarker` holds label, scope and offset, but nothing in `imfdec.c` turns them into chapters or metadata | CONFIRMED: `imf.h:84-98`; no chapter/marker use in `imfdec.c` (grep) |
| Stereoscopic image tracks are refused | CONFIRMED: `imf_cpl.c:623` |
| EntryPoint, SourceDuration and RepeatCount are honoured. Packets crossing a resource boundary are trimmed, and PCM audio is shrunk to the edit unit. **Only `pcm_s24le` audio** is accepted | CONFIRMED: `imf_cpl.c:337-367`; `imfdec.c:767-842,849-857` |
| Each resource is opened through a nested `avformat_open_input` with `format_whitelist=mxf`, so any essence the mxf demuxer and the enabled decoders can handle plays: J2K, HTJ2K or ProRes | CONFIRMED: `imfdec.c:389-400` |
| Seeking is by timestamp only (no byte or frame seek) | CONFIRMED: `imfdec.c` `imf_seek`, `AVFMT_NO_BYTE_SEEK` |
| The demuxer exposes CPL `CompositionTimecode` as the `timecode` metadata | CONFIRMED: `imfdec.c:651-656` |
| **It refuses DCP CPLs on purpose**: the probe requires `ContentTitle>` without `ContentTitleText`, which DCP CPLs use | CONFIRMED: `imfdec.c:911-922`; tested on DCP-4K's CPL, auto and forced `-f imf`: both "Invalid data found when processing input" |
| No check of the IMF Application (App 2/2E, ProRes): essence constraints are not validated | CONFIRMED: no `ApplicationIdentification` handling in `imf_cpl.c` (grep) |
| App 2E colour or codec constraints in detail, RDD 44 vs RDD 45 | see §3.4 |

### 3.2 DCP

| Claim | Status |
|---|---|
| FFmpeg has **no DCP demuxer**. Its `imf` demuxer rejects DCP CPLs (above). The mxf demuxer opens each DCP track file on its own | CONFIRMED: §3.1 test; DCP-4K's picture and sound MXFs each open with `ffmpeg -i` |
| A SMPTE DCP stores picture and sound as **separate MXFs**, joined only by the CPL's reels (`ReelList/Reel/AssetList/MainPicture,MainSound` with `EditRate`, `EntryPoint`, `Duration`, `Hash`) | CONFIRMED: DCP-4K's CPL |
| ffmpeg reports DCP-4K's picture MXF as OP-Atom with 2 essence containers and treats it as OP1a | CONFIRMED: `ffmpeg -i` warning "OPAtom with 2 ECs - assuming OP1a" |
| Interop vs SMPTE differences (namespaces, MXF wrapping, subtitle formats, 96 kHz, MCA) | see §3.4, and the local Interop sample below |

**Interop sample: a 2K scope Interop DCP.** Client material on the NAS, read in place, never copied into the repo, not
named here. Compared with the episode DCP (§2.0.1), a SMPTE package from the same facility and encoder. CONFIRMED,
read this session: XML parsed with titles, ids and hashes left out; MXF partition packs and random index pack read
directly; `ffmpeg -i` on both MXFs.

| | Interop sample | SMPTE (episode DCP) |
|---|---|---|
| ASSETMAP namespace, file name | `http://www.digicine.com/PROTO-ASDCP-AM-20040311#`, file **`ASSETMAP`** (no extension) | `http://www.smpte-ra.org/schemas/429-9/2007/AM`, `ASSETMAP.xml` |
| VOLINDEX | `…PROTO-ASDCP-VL-20040311#`, file **`VOLINDEX`** | `429-9/2007/AM` namespace, `VOLINDEX.xml` |
| CPL namespace | `http://www.digicine.com/PROTO-ASDCP-CPL-20040511#` only | `429-7/2006/CPL`, plus `429-16/2014/CPL-Metadata` and `xmldsig` |
| CPL signed | **no** (no `Signature`) | yes |
| CPL metadata | none: no `CompositionMetadataAsset`, so no stored or active area, sound configuration or luminance | `CompositionMetadataAsset` (ST 429-16) with `MainSoundConfiguration`, `MainPictureStoredArea`/`ActiveArea`, luminance |
| `ScreenAspectRatio` | **`2.39`** (a decimal) | **`3996 2160`** (two integers) |
| Markers | none (no `MainMarkers`) | `MainMarkers` |
| PKL namespace, signed | `…PROTO-ASDCP-PKL-20040311#`, unsigned | `429-8/2007/PKL`, signed |
| PKL `Type` | **`application/x-smpte-mxf;asdcpKind=Picture`**, `…;asdcpKind=Sound`, `text/xml;asdcpKind=CPL` | `application/mxf`, `text/xml` |
| Reels and assets | one reel: `MainPicture` + `MainSound`, 15,041 frames, `EditRate`/`FrameRate` 24 1, unencrypted | one reel: `MainMarkers` + `MainPicture` + `MainSound`, 24 1, unencrypted |
| Subtitles | **none** (no subtitle asset, no XML/PNG/font in the folder) | none |
| MXF partitions (RIP) | **2**: header (essence, BodySID 1) and footer | **3**: header, body (essence, BodySID 1) and footer |
| MXF operational pattern UL | OP-Atom, `060e2b34.04010101.0d010201.10000000` (version byte **01**) | OP-Atom, `…04010102.0d010201.10000000` (version byte **02**) |
| Essence container ULs, descriptor sets | JPEG 2000 frame-wrapped (`…0d010301.020c0100`), AES3/BWF (`…0d010301.02060100`), generic `…027f0100`; RGBA descriptor + JPEG 2000 sub-descriptor; wave audio descriptor | **identical** labels and set types |
| Picture | J2K "digital cinema **2K**" (Rsiz 0x0003), 2048×858, `xyz12le`, ST 428-1, 163.9 Mb/s | DCI 4K, 3996×2160 |
| Sound | `pcm_s24le`, 48 kHz, **stereo** | `pcm_s24le`, 48 kHz, 5.1 |
| Track-file timecode | picture 01:00:00:00, sound 01:02:30:00 | the same mismatch |
| ffmpeg | opens both MXFs; same "OPAtom with 2 ECs - assuming OP1a" warning as SMPTE | same |

What this means for a package reader:
- Namespaces, file names (with or without `.xml`), the `ScreenAspectRatio` format and the PKL MIME types all
  differ, so the reader needs both dialects. Missing metadata and markers must be treated as normal for Interop.
- Picture and sound decode through the same mxf demuxer path with no change: the essence labels match.

Not covered by this sample (UNKNOWN locally): Interop subtitles (CineCanvas XML/PNG), Interop multi-reel, and an
Interop 5.1 channel map.

### 3.3 What Manifold would read itself

**Recommendation: parse every package in Swift and use libav only per track file.** That means `Foundation.XMLParser`,
already in the SDK, for ASSETMAP, PKL, CPL and (for IMF) OPL. Do not adopt the `imf` demuxer. Reasons, all CONFIRMED
above:

- DCP needs a Manifold reader anyway, because no FFmpeg component reads a DCP CPL. One reader for both formats
  beats two code paths.
- The `imf` demuxer adds libxml2 to the build, and it drops exactly what Manifold would want: subtitles, markers,
  CPL choice and PKL hashes.
- Picture and sound in a DCP are separate files. Manifold's libav path already opens video and audio through
  **independent** demuxers armed on one synchronizer (`FrameEngine.swift:570-571`; `LibavAudioSource(url:)` at
  `FrameEngine.swift:3914` takes its own URL). Pointing the audio source at a different file is a small change.
  Concatenating segments across files is the large one (§6).

What the reader needs (design, not a claim):

| Item | IMF | DCP |
|---|---|---|
| ASSETMAP → UUID→path | ✔ (SMPTE ST 429-9 / 2067-2) | ✔ (`ASSETMAP` Interop, `ASSETMAP.xml` SMPTE) |
| PKL (hashes, sizes, types) | read; **hash check optional, read-only** | same |
| CPL list and choice | several CPLs per package; offer a picker | several CPLs (OV, VF, versions); picker |
| Supplemental / VF | resolve assets across several ASSETMAPs (user adds the OV folder) | VF → OV: same mechanism |
| Timeline | Segments → Sequences → Resources (EntryPoint, SourceDuration, RepeatCount) | Reels → MainPicture/MainSound (EntryPoint, Duration) |
| Edit rate | per CPL / per resource | per reel asset |
| Timecode | `CompositionTimecode` | no CPL timecode in SMPTE CPL (DCP-4K has none); track-file TC exists (DCP-4K picture MXF reports `01:00:00:00`, `ffmpeg -i`) |
| Markers | `MarkerSequence` (FFOA, LFOA, FFEC, …) → read-only marker layer | SMPTE CPL `MainMarkers` asset: absent in DCP-4K, **present in the feature DCP** (FFOC, FFEC, LFEC, LFOC; §8b) → same read-only layer |
| Encryption | n/a here | detect `KeyId` and refuse with a banner (§5) |
| Writes | **none, ever**: open read-only | same |

The roadmap entry's requirement "Hash must not be modified" (`docs/ROADMAP_IDEAS.md:398-407`) is met by never
writing: markers are stored by Manifold under a content fingerprint, not in the media (`Markers/FileFingerprint.swift:1-9`,
CONFIRMED). A package needs its own key, for example the CPL `Id` UUID, instead of a file fingerprint (design).

### 3.4 Standards notes (external)

| Topic | What the standard says | Status |
|---|---|---|
| **ST 2067-21:2023 (App 2E)** | up to 4096×3112; 8/10/12/16-bit; 4:2:2 or 4:4:4; Y′CbCr or R′G′B′; up to 120 fps; stereoscopic allowed. Colorimetry COLOR.1–8: BT.601 (625/525), BT.709, xvYCC709, BT.2020, P3-D65 + ST 2084, BT.2020 + PQ, BT.2020 + HLG; narrow range, plus full range for RGB; no constant-luminance BT.2020. **Allows HTJ2K** (APP2.HT.REV / APP2.HT.IRV, Annex I) as well as J2K Broadcast and IMF profiles | CONFIRMED: https://pub.smpte.org/doc/st2067-21/20221124-pub/. A 2026-07 edition exists, not read: **UNKNOWN** changes |
| **RDD 44 / RDD 45** | RDD 44 = ProRes **mapping into MXF**; RDD 45 = **IMF Application ProRes** (follows 2067-21 where possible, references RDD 44 and RDD 36) | CONFIRMED: https://pub.smpte.org/latest/rdd44/rdd44-2022.pdf, https://pub.smpte.org/latest/rdd45/rdd45-2022.pdf |
| **ST 2067-40 (App 4, Cinema Mezzanine)** | reel-based compositions, App 2 constraints, J2K | CONFIRMED: https://pub.smpte.org/doc/st2067-40/. Lossless requirement: **UNKNOWN** |
| **IMF subtitles** | timed-text track files wrapped per ST 429-5, holding one IMSC1 Text or Image Profile document (ST 2067-2:2016 §5.4) | CONFIRMED: https://pub.smpte.org/doc/st2067-2/20160518-pub/st2067-2-2016.pdf |
| **IMF IAB** | ST 2067-201 plug-in | CONFIRMED: https://pub.smpte.org/doc/st2067-201/20201109-pub/st2067-201-2021.pdf |
| **Interop vs SMPTE DCP** | Interop MXF: 2 partitions and unregistered ULs; SMPTE: ST 429-3, 3 partitions. The files are not cross-compatible. CPL namespaces: DIGICINE.COM (Interop) vs SMPTE-RA.ORG (SMPTE). Interop subtitles = CineCanvas XML (+ PNG/fonts); SMPTE = ST 428-7 in MXF per ST 429-5 (encryptable). Interop sound is a single fixed 6-channel mapping | CONFIRMED: https://files.isdcf.com/papers/InteropDCVvsSMPTE-Summary-20090608.pdf; https://cinepedia.com/packaging/interop-smpte-dcp/; https://cinepedia.com/accessibility/timed-text/ |
| **DCP picture/sound limits** | 2048×1080 / 4096×2160 containers, 12-bit X′Y′Z′, 250 Mb/s max. SMPTE frame rates: 2K at 24/25/30/48/50/60, 4K at 24/25/30. Audio 24-bit, 48 or 96 kHz, up to 16 channels | CONFIRMED (secondary source): https://en.wikipedia.org/wiki/Digital_Cinema_Package. Which SMPTE document defines DCP MCA labelling: **UNKNOWN** |
| **X′Y′Z′ decoding (ST 428-1:2019)** | encode CV = INT(4095·(L·X/52.37)^(1/2.6)) with L = 48 cd/m²; decode **X = (52.37/48)·X′^2.6** (per component, normalised). RP 431-2 calibration white x 0.314, y 0.351 at 48 cd/m² (X 42.94, Y 48.00, Z 45.82) | CONFIRMED: https://pub.smpte.org/doc/st428-1/20190212-pub/st428-1-2019.pdf; decode form also at https://search.r-project.org/CRAN/refmans/spacesRGB/html/DCDM.html |
| FFmpeg `imf` demuxer history and tickets | added in 5.0 as "experimental". Tickets: #9842 CPL start TC (fixed), #9623 too many open files at ≈2000 assets, #9611 PTS/DTS, #9648 seeking | CONFIRMED: https://trac.ffmpeg.org/ticket/9842, /9623, /9611, /9648 |

---

## 4. Colour, audio, subtitles

### 4.1 DCP X'Y'Z'

| Claim | Status |
|---|---|
| A DCI-profile J2K decodes to `xyz12le` (12-bit X'Y'Z'), and the MXF descriptor tags primaries and transfer **SMPTE ST 428-1** (CICP 10 / 17). ffmpeg also prints matrix "bt709", which is meaningless for XYZ | CONFIRMED: `jpeg2000dec.c:351-354`; `ffmpeg -i` DCP-4K: `xyz12le(bt709/smpte428/smpte428)` |
| Manifold **names** ST 428-1 (primaries 10, transfer 17) in the inspector, but **draws neither**: `ColorPrimaries` has no case for 10 and `TransferCurve` none for 17, so both resolve to Rec.709 primaries and the 709 curve | CONFIRMED: `ColorimetryTable.swift:127-140` (primaries 10 → nil), `:233-246` (17 → nil → `.bt709`), `:343,358` (names) |
| **The libav path would mis-render X'Y'Z' if the decoder were simply enabled.** `xyz12le` has no chroma subsampling, so `FileChromaResolver` declares 4:4:4 and the frame is swscaled to `P410` (`LibavPixelConversion.swift:32-37`; `FileChromaResolver.swift:218-228`). swscale's XYZ input path linearises with **γ2.6**, applies a **fixed XYZ→sRGB/Rec.709 D65 matrix** with **no DCI normalising constant and no white adaptation**, **clips** to 16-bit (losing P3 colours outside 709), and re-encodes with **γ2.2** | CONFIRMED: n8.1.1 `libswscale/swscale_internal.h:554-555` (`XYZ_GAMMA 2.6`, `RGB_GAMMA 2.2`), `libswscale/utils.c:736-750` (matrix ≈ 3.240/−1.537/−0.498 …), `libswscale/swscale.c:746-795` (clip at :783-785) |
| So X'Y'Z' must **bypass swscale's colour path** and be converted in Manifold's shader: X'Y'Z' 12-bit → linear (γ2.6, ×52.37/48 normalisation) → XYZ → target RGB, with an explicit choice for DCI white (keep it, or adapt to D65) | Design. The constants are SMPTE ST 428-1 / RP 431-2 facts, see §3.4. The current renderer has no such stage (no XYZ handling in `App/PassthroughShader.metal`; its `xyz` hits are Metal swizzles, grep) |
| Where it fits: **source codes** = ST 428-1 (10/17), what the file is. **Picture codes** = the chosen output space after the XYZ stage (e.g. P3-D65 / γ2.6, DCI-P3, Rec.2020, Rec.709). That is the same split the Interpretation LUT already uses: the LUT's stated output space becomes the picture codes (CLAUDE.md colour rule; `MetalVideoRenderer.setInterpretationLUT` / `resolvePictureCodes`, `MetalVideoRenderer.swift:2254`). An XYZ source could be served by **a built-in "DCI X'Y'Z' → target" interpretation** feeding that seam, so layer, EDR, scopes, SDI tag, v210 matrix and export all follow the picture codes unchanged | Design; the seam is CONFIRMED by CLAUDE.md and `MetalVideoRenderer.swift:2254,2389` |
| Missing table entries this needs: transfer **γ2.6** (CICP 17's curve, also used by DCI-P3 masters) and primaries **10** for the scopes and readout. A fixture tagged 2-17-2 already exists (`csdcip3_g26.mxf`, `docs/COLOR_MANAGEMENT_FINDINGS.md:6185`) | CONFIRMED that the entries are absent (row above) and that the fixture exists |
| DCI-P3 primaries (11) are drawn **Bradford-adapted to D65** today (CoreVideo's own construction) | CONFIRMED: `ColorimetryTable.swift:181-202`; `COLOR_MANAGEMENT_FINDINGS.md:5682-5683` |
| SDI: P3 sources go out converted to Rec.2020 primaries in the v210 convert (D4) | CONFIRMED: `COLOR_MANAGEMENT_FINDINGS.md:7222-7224`. A converted XYZ picture with P3 picture codes would take this existing route (design) |
| SDI output is 10-bit YCbCr only (`bmdFormat10BitYUV` / `8BitYUV`), so 12-bit X'Y'Z' reaches SDI as 10-bit 4:2:2 Y'CbCr of the picture space, never as X'Y'Z'. 4:4:4 / 12-bit RGB SDI is a roadmap idea | CONFIRMED: `App/DeckLink/DeckLinkBridge.mm` (only those two formats); CLAUDE.md chroma rule |
| SDI raster: DCI 2K and 4K modes exist, and a 4096×1716 or 2048×858 picture is placed in the smallest mode that holds it unscaled (4K DCI / 2K DCI, letterboxed) when the DCI set is enabled in Settings | CONFIRMED: `DeckLinkService.swift:852-860` (selector comment); DCI `bmdMode*` list in `App/DeckLink`. Measured placement of 1716-line pictures: **UNKNOWN** |
| Display: the LG is the only by-eye/HDR check display, and true reference is SDI (CLAUDE.md, test environment) | CONFIRMED: CLAUDE.md |

### 4.2 IMF colour

| Claim | Status |
|---|---|
| HD-J2K decodes as ordinary 4:2:2 10-bit Y'CbCr BT.709, which the existing libav path handles natively (`yuv422p10le` → `P210` / `x422`) | CONFIRMED: `ffmpeg -i` HD-J2K; `LibavPixelConversion.swift:32-37`; CLAUDE.md chroma rule |
| IMF App 2E pictures are RGB or Y'CbCr in Rec.709 / Rec.2020 / P3-D65, SDR or PQ/HLG, all of which Manifold's table already draws (1, 9, 12; 709/PQ/HLG) | Table entries CONFIRMED: `ColorimetryTable.swift:120-140,226-246`. App 2E's colour list: see §3.4 |
| An RGB J2K (`colour_space 16` → `rgb48`/`gbrp12`) would be declared 4:4:4 and swscaled RGB→Y'CbCr into P410 with Manifold's matrix choice. Whether that round trip is exact enough for 12-bit RGB masters is **UNKNOWN** (the same open question as any RGB libav source) | CONFIRMED: `jpeg2000dec.c:355-359`; `FileChromaResolver.swift:221` |
| HDR metadata from the MXF descriptor (mastering display) is read by libav's mxf demuxer. Manifold's HDR10 reader on the libav path reads the file separately (`HDR10MetadataReader.readWithDolbyVision(url:)`), and whether it reads MXF descriptors is **UNKNOWN** | CONFIRMED: `mxfdec.c:1456-1462`; `FrameEngine.swift` `applyLibavMetadata` |

### 4.3 Multichannel audio

| Claim | Status |
|---|---|
| Libav audio decodes any PCM stream to float, one stream bound at a time, with a per-stream picker on MXF | CONFIRMED: `FrameEngine.swift:400-419,492-529` |
| **Mac output: channels go out in file order with no downmix.** A 5.1 or 7.1 track on a stereo device plays its first two channels | CONFIRMED: `docs/AUDIO_PATH_FINDINGS.md:131-189` and the banked BUGS.md item it cites ("no stereo downmix for multichannel tracks, on either destination") |
| **SDI: 48 kHz only** (a non-48k source gets video-only SDI). Channel count padded to 2/8/16/32/64, 32-bit int | CONFIRMED: `DeckLinkService.swift:1476-1488`; `DeckLinkBridge.mm:2900-2935` |
| DCP-4K is 48 kHz stereo. DCPs and IMF can be **96 kHz** (DCP) and 16+ channels, labelled by MCA. A 96 kHz package would get no SDI audio today (above). The mxf demuxer parses MCA sub-descriptors | CONFIRMED: DCP-4K probe; DeckLink row above; `mxfdec.c:235-245,360-362`. Standards limits: §3.4 |
| IMF audio is one MXF per audio virtual track (often one per language/config) and only `pcm_s24le` in FFmpeg's demuxer | CONFIRMED: `imfdec.c:849-850` |
| Channel **roles** (MCA labels) are not mapped to meters or outputs on the libav path today; the meters label roles from the track layout | Partly CONFIRMED: `FrameEngine.swift:492-494` (roles from `metadata.audioTracks[selected].roles`). MCA→role mapping on the libav path: **UNKNOWN** / not found |

### 4.4 Subtitles

| Claim | Status |
|---|---|
| Manifold's caption support is a text-only `.srt` sidecar overlay, outside FrameEngine | CONFIRMED: `App/Captions/CaptionController.swift:1-25`; `ContentView.swift:2513` |
| DCP subtitles (Interop CineCanvas XML with fonts/PNGs; SMPTE ST 428-7 timed text in MXF) and IMF IMSC1 (TTML text and image profiles) need a positioned, styled, image-capable renderer. Nothing in the app does that today | CONFIRMED: no TTML/IMSC parser in `App/Captions` (grep) |
| **Recommendation: later, as its own stage.** Not needed to review picture and sound; large; and FFmpeg drops subtitle sequences anyway (`imf_cpl.c:728`) | Design |
| No local sample carries a subtitle track. The feature DCP's subtitles are burned into the picture and need nothing from Manifold | CONFIRMED: §8b |

---

## 5. Out of scope

| Item | Why | Status |
|---|---|---|
| **Encrypted DCPs (KDM)** | as instructed. The reader detects `KeyId` in the CPL or encrypted MXF and refuses with a banner | Instruction; detection is design |
| **Encrypted IMF** | same mechanism as DCP; same refusal | Design |
| **Stereoscopic 3D** DCP/IMF | FFmpeg refuses IMF stereo (`imf_cpl.c:623`); 3D DCP = two eyes interleaved in one MXF, no display path in Manifold | CONFIRMED for FFmpeg; Manifold having no 3D path: CONFIRMED by absence (no stereo handling found) |
| **Immersive audio** (Dolby Atmos/IAB, ST 2098-2) | needs a renderer; FFmpeg ignores IAB sequences | CONFIRMED that it is ignored (`imf_cpl.c:716-728`) |
| **Package validation / QC** (Photon-style, hash verification as a gate) | Manifold is a viewer. An optional "verify hashes" action is possible later | Design |
| **Authoring or rewriting packages** | never write | Design (roadmap requirement) |
| **Writing XML, sidecars or caches into the package folder** | would change the package | Design |
| **Dolby Vision metadata in IMF (ISXD)** | separate roadmap item (`ROADMAP_IDEAS.md`, "Dolby Vision - Mezzanine + DV XML") | CONFIRMED that the item exists |
| **JPEG XS, HEVC/H.264 IMF apps** | different codecs; not requested | Design |

Anything else that must be out: **nothing further required**. One open decision is whether **4K real-time** is a
Stage-1 requirement; see §2 and §7.

---

## 6. Architecture fit

| Area | What changes | What does not | Status |
|---|---|---|---|
| **Vendored FFmpeg** | `--enable-decoder=jpeg2000` (plus the `jpeg2000` parser only if needed). Changes the asserted sets (`build_ffmpeg.sh:285-291`), the README, the About panel's configure text (`AboutWindow.swift:230-250`) and BUILD.txt, which "change all three together" (`build_ffmpeg.sh:226-235`). The soname majors do not move (same pin, as with CHANGE 5) | `--disable-network`, LGPL-only, shared dylibs | CONFIRMED (paths); the soname claim follows the CHANGE 5 precedent (`build_ffmpeg.sh:229-231`) |
| **Decode route** | J2K MXF follows the existing MXF→libav path unchanged (`loadMXF`). X'Y'Z' needs a branch in the pixel fill: keep 12-bit XYZ into a 16-bit RGB-ish buffer (no swscale colour) and tag it for the shader | DNx/ProRes routes untouched; the route decision stays in `LibavFrameSource.open` (`:303-330`) | Route CONFIRMED (§1); the XYZ buffer format is design |
| **FrameEngine: packages** | New: a **composition source**, a list of (file, entry point, duration, edit rate) segments presenting one timeline. `LibavFrameSource`, `LibavAudioSource` and `LibavScrubProducer` each open one URL (`FrameEngine.swift:3768,3914`; `LibavScrubProducer.swift:70`), so either they learn segments or a segment-switching wrapper sits above them. Frame grid, duration, seek, step and typed TC all key off one file today (`FrameEngine.swift:206-221`, `makeLibavFrameGrid`) | One window = one engine (`WindowDeck.swift:5`) | CONFIRMED (one-URL design); the wrapper is design |
| **Open UI** | The open panel accepts files only, of movie/image/audio type (`WindowDeck.swift:1022-1030`). Packages need folder choice or a CPL pick, folder drag-and-drop, and a CPL picker when there are several. A CPL `.xml` conforms to none of the allowed types | Single-file opening | CONFIRMED |
| **Card path (SDI)** | Nothing new for J2K Y'CbCr. XYZ goes out as the picture space via the existing v210 convert and D4 rule. Audio: 96 kHz packages need a resampler to 48 kHz for SDI (none exists, `DeckLinkService.swift:1481-1486`) | Pacing, card clock, v210 | CONFIRMED |
| **Scopes** | Fed from picture codes via `ScopeColorFeed` (CLAUDE.md). An XYZ source with a chosen target needs no scope change beyond the table entries in §4.1. A "show X'Y'Z' code values" scope mode would be extra | `ScopeColorFeed` single-writer rule | CONFIRMED (rule) |
| **Markers** | Keyed by a content fingerprint of one file (`FileFingerprint.swift:1-9`). A package needs a package key (CPL UUID). IMF CPL markers become a read-only layer like embedded chapters (`ChapterRead/ChapterReader.swift:1-8`) | Marker store, export | CONFIRMED (fingerprint basis); design for the key |
| **Timecode** | Standalone MXF: libav's material-package TC already feeds the transport (`FrameEngine.swift:3548-3560`). IMF: `CompositionTimecode`. DCP: no CPL TC; use reel-relative or track-file TC | `TimecodeReader` | CONFIRMED (MXF TC path) |
| **Inspector** | Package rows: CPL title, kind, edit rate, reels/segments, encrypted flag, which assets came from which ASSETMAP | — | Design |

**Regression risk to existing file playback**

- **Stage 1 (decoder only): low.** It adds one decoder to a build whose other components are asserted as exact
  sets, so nothing else can change unnoticed (`build_ffmpeg.sh:280-291`, LAYER 2/3). No Swift path changes for
  Y'CbCr J2K. The risk is a dylib rebuild: re-run the byte-identity fixtures used for earlier rebuilds
  (`docs/BUGS.md:5505`, "Untouched routes, tree vs HEAD … byte-identical"). CONFIRMED that the mechanism exists.
- **XYZ handling: low to medium.** It is a new branch keyed on `pix_fmt == xyz12`. Existing sources never take it.
- **Composition source: medium to high.** It touches seek, frame grid, scrub, audio arm and timecode, which are the
  most heavily fixed areas in `docs/BUGS.md`. Mitigation: a separate source type used only for packages, so the
  single-file path keeps its code path line for line.
- **Thread pressure:** a 4K J2K file saturates cores (§2). Other open windows and scopes will feel it. The existing
  one-core-free rule (`LibavFrameSource.swift:292-300`) still applies.

---

## 7. Staged plan

Sizes: S ≈ days, M ≈ 1–2 weeks, L ≈ 3+ weeks of focused work, including verification. These are estimates, not
measurements.

| Stage | Users get | Work | Risk | Depends on |
|---|---|---|---|---|
| **0. Honest refusal (now, tiny)** | A J2K MXF shows "JPEG 2000 isn't supported yet" instead of nothing; a package folder or CPL says the same | Set `playbackNotice` on `LibavError.noDecoder` (`FrameEngine.swift:3895`). **Built 2026-12-02 (0.9.6)** as a standing error, `FrameEngine.playbackError`, worded by `CodecSupport/UnsupportedCodec.swift`; fixture `~/Code/Manifold/fixtures/j2k/j2k-test-1080p.mxf`. Package folders and CPLs are not covered (a folder never reaches the decoder) | Very low | — |
| **1a. Standalone J2K MXF, Y'CbCr/RGB (IMF App 2/2E track files, broadcast J2K like HD-J2K)** | Open, play, scrub, step, scopes and SDI for HD/2K J2K MXF at full speed (§2: 63–77 fps) | Enable `jpeg2000` decoder (build script, asserts, About, BUILD.txt, README, THIRD_PARTY_NOTICES); verify chroma, range, TC, audio on HD-J2K | Low | Rebuild of vendored FFmpeg |
| **1b. Standalone DCP picture MXF (X'Y'Z')** | A DCP picture reel opens with correct colour, target space chosen by the user (P3-D65 / DCI-P3 / Rec.709 / Rec.2020); 2K real time; 4K at whatever the Mac manages, with half-res window decode and a banner when it can't keep up | XYZ pixel path bypassing swscale colour; shader stage; γ2.6 and ST 428 table entries; scope/readout labels; picker | Medium (colour correctness must be measured against a reference) | 1a |
| **1c. Single IMF ProRes track file** | Already works as a plain ProRes MXF (§1); confirm on a real IMF ProRes sample | Verification only | Low | Sample |
| **2. IMF packages (J2K, HTJ2K, ProRes)** | Open a package folder: CPL picker, one timeline across segments, audio virtual-track picker, CPL markers, supplemental packages (add OV folder) | Swift ASSETMAP/PKL/CPL reader; composition source; package open UI; package marker key | Medium–high (composition source) | 1a; samples |
| **3. Unencrypted DCP (SMPTE + Interop)** | Open a DCP folder: CPL picker (OV/VF), reels joined, separate picture/sound, encrypted DCPs refused with a banner | Reuse Stage 2 reader with DCP schema; reel model; Interop differences | Medium (Stage 2 did the hard part) | 1b, 2 |
| **4. Audio follow-ups** | Downmix choice for stereo rooms; 96 kHz → 48 kHz for SDI; MCA roles on meters | Already-banked audio items, now needed by packages | Medium | independent |
| **5. Subtitles (later)** | IMSC1 text/image, DCP Interop XML/PNG and SMPTE ST 428-7 overlays | Positioned, styled, image-capable caption renderer | Medium–high | 2/3 |
| **Option: faster 4K decode** | Real-time 4K DCP with headroom | Evaluate Kakadu (cost) or alternatives (§2.1) | Licence and integration | Decision |

---

## 8. Samples

### 8.1 Public packages

| Sample | Contents | Size | Status |
|---|---|---|---|
| **Netflix Photon `TestIMP`** | 92 MXFs: Meridian J2K IMF 4K excerpt (79.5 MB), J2K 1080p with IMSC1 text and image timed text (16.7 MB), IAB IMP (56.6 MB), PHDR 4K (4.1 MB), ISXD (Dolby Vision) and ADM samples | ≈414 MB total (under the 1 GB ask threshold) | CONFIRMED: https://github.com/Netflix/photon/tree/master/src/test/resources/TestIMP |
| Netflix Open Content: **Sol Levante IMF** | J2K Part 1, IMF 4K lossy profile, 12-bit, PQ P3-D65, Dolby Vision, UHD 24 fps | 18.8 GB | CONFIRMED: https://opencontent.netflix.com/ (sizes from the S3 listing) |
| Netflix Open Content: **Sparks IMF** | 4K P3 PQ, Dolby Vision; codec not checked | 46.3 GB | CONFIRMED size; codec **UNKNOWN** |
| Netflix Open Content: **Meridian IMF** | J2K broadcast lossless, 3840×2160 12-bit | 769 GB (a second variant is 107.6 GB) | CONFIRMED; impractical |
| **ISDCF framing-chart DCPs** (SMPTE OV) | 2K scope 2D, 2K flat 3D, 4K flat 2D, + 3 variants | 2.48 / 4.19 / 3.73 GB | CONFIRMED: https://www.isdcf.com/resources/test-content/framing-charts/. Encryption not stated: **UNKNOWN** |
| ISDCF TST-B1/B2 (5.1 / 7.1) | **encrypted** (KDM through Deluxe) | 1.04 GB | CONFIRMED: https://www.isdcf.com/resources/test-content/archived/. Out of scope (§5) |
| JPEG committee HTJ2K codestreams | raw codestreams (not MXF), conformance set | — | CONFIRMED: https://gitlab.com/wg1/htj2k-codestreams |
| HTJ2K IMF plugfest content | IMF UG members only | — | CONFIRMED: https://imfug.com/?p=2133 |
| Public HTJ2K-in-MXF, ProRes IMF, Interop DCP, multi-reel unencrypted SMPTE DCP | not found | — | **UNKNOWN** |

Next download, under the 1 GB limit: Photon `TestIMP` (≈414 MB). Each ISDCF DCP and Sol Levante is over 1 GB,
so I'll ask before downloading any of them.

### 8.2 What I'd ask you to provide

1. **One IMF App 2E package with J2K** (any length), ideally with **two CPLs** and a **supplemental package**
   (VF + OV), and a `MarkerSequence`.
2. **One IMF ProRes package** (RDD 44/45), to close 1c.
3. **One HTJ2K IMF track file** (HTJ2K speed is the biggest unknown left in §2).
4. **One multi-reel DCP** (SMPTE or Interop) and, if possible, one at **96 kHz**. Covered locally:
   - DCP-4K: single-reel SMPTE, stereo.
   - The feature DCP (§8b) and the episode DCP (§2.0.1): single-reel SMPTE, 5.1 at 48 kHz.
   - A 2K Interop DCP (§3.2): single-reel, stereo.

   Still uncovered: multi-reel, 96 kHz, and Interop 5.1.
5. ~~A 2K DCP made with the same tool as your deliveries~~: covered by the 2K Interop DCP (§2.0.2, Kakadu v8.4).
6. Optional: a DCP with a real subtitle **track** (Interop XML and SMPTE MXF) for Stage 5 scoping. The feature DCP
   doesn't count: its subtitles are burned in (§8b).
7. Permission to use DCP-4K (client deliverable) as a local, read-only fixture, or a non-client equivalent.

Anything over 1 GB from the public list: I'll ask before downloading.

---

## 8a. What Screen does

`/Applications/Screen.app` (Video Village), inspected read-only. Not launched, not modified, not disassembled.
Evidence came from `PlistBuddy`/`plutil`, `otool -L`, `strings`, `textutil` (to stdout) and `tar -t`/`-xO` on its
bundled source archive. Its two JPEG 2000 release-note entries came from the vendor's website.

**Version.** 1.9.1 (build 3485), `co.videovillage.Screen`, minimum macOS 12.4, universal (x86_64 + arm64).
CONFIRMED: `Contents/Info.plist`; `otool -L` lists both architectures. The vendor page shows 1.9.5 as the latest
version, so this install is four point releases behind (CONFIRMED: https://videovillage.com/screen/).

**Bundled (`Contents/Frameworks`).** ArriImage-SDK, ArriImageSDKRuntime, ArriMetadata-SDK, BlackmagicRawAPI,
CrmSdk (Canon), Sentry, Sparkle (frameworks); `REDMetal.dylib`, `REDR3D.dylib`, `libArriImageSdk.9.2.1`,
`libavcodec.62`, `libavdevice.62`, `libavfilter.11`, `libavformat.62`, `libavutil.60`, `libswresample.6`,
`libswscale.9`, `libcodexhdedecoder.4`, `libdav1d.7`, `libswiftCompatibilitySpan`. CONFIRMED: `ls`.

**Main binary links** (non-system, `otool -L Contents/MacOS/Screen`): all seven FFmpeg libraries (libavcodec
62.28.103, libavformat 62.12.103, libavutil 60.26.103, …), dav1d, codexhdedecoder, the three ARRI SDKs and
libArriImageSdk, CrmSdk, BlackmagicRawAPI, REDMetal, REDR3D, Sparkle. System side: VideoToolbox, Metal, CoreMedia,
AVFoundation, ColorSync, ImageIO and others. Sentry is bundled but not in the main binary's load list. CONFIRMED: `otool -L`.

### JPEG 2000 / HTJ2K code in Screen

| Library | Where | Evidence | Status |
|---|---|---|---|
| **FFmpeg native `jpeg2000` decoder** (LGPL), including its HTJ2K path | `libavcodec.62.dylib` | Its configure line has **no `--disable-everything`**, so every native decoder is built: `--enable-shared --disable-gpl --disable-nonfree --disable-version3 --disable-autodetect --enable-libdav1d --enable-videotoolbox --enable-audiotoolbox …` (string in the dylib, and `corresponding-source/ffmpeg-arm64-config.txt` in the bundled `cinema-ffmpeg-8.1.3-source.tar.gz`). The dylib contains the decoder's own messages "This codestream uses the HT block coder." and "MULTIHT set is not supported." (n8.1.1 `jpeg2000dec.c:465,484`). **Control:** Manifold's libavcodec has the `jpeg2000` descriptor name but neither message | CONFIRMED |
| libopenjpeg via FFmpeg | — | not linked: `otool -L libavcodec.62.dylib` shows only libav siblings, dav1d, zlib, iconv and system frameworks; no `--enable-libopenjpeg` | CONFIRMED absent |
| FFmpeg **`imf` demuxer** | — | not built: it needs libxml2 (`configure:3892`), the line has `--disable-autodetect` and no `--enable-libxml2`, and libavformat has none of its strings ("Interoperable Master Format", "Unable to parse asset map"). The `mxf` demuxer is present ("MXF (Material eXchange Format)") | CONFIRMED |
| **OpenJPEG 2.5.4** (BSD-2) | statically in the main binary, via **OpenImageIO 3.2.2.0** | `opj_*` error strings in `MacOS/Screen`; OIIO's dependency string "…OpenJPEG 2.5.4;openjph 0.32.0…"; OIIO's `jpeg2000:Cinema2K` / `jpeg2000:Cinema4K` attribute names; build paths name `OpenImageIO-3.2.2.0` | CONFIRMED |
| **OpenJPH 0.32.0** (BSD-2) | statically, via **OpenEXR 3.5.3** | "htj2k32: High-Throughput JPEG 2000, lossless (32 lines)" and "lj2k: …lossy (256 lines)" are EXR compression names; "HTJ2K chunk header…" messages. Release note 1.9.0: "Added OpenEXR support for HTJ2K, LJ2K, and Zstandard compression" | CONFIRMED (EXR stills compression, not video) |
| **Kakadu** | inside `REDR3D.dylib` and `REDMetal.dylib` only | strings `kdu_codestream`, `kdu_params`, `kdu_thread_entity`, "…Kakadu will refuse to generate…". It is part of RED's SDK; nothing in the main binary or libavcodec | CONFIRMED present in the RED SDK. Whether Screen uses it for anything but REDCODE: **UNKNOWN** (not inferable without disassembly) |
| Grok | — | no strings | CONFIRMED absent (by `strings`) |

**Which decoder Screen uses for a J2K MXF** (FFmpeg native through libavformat's mxf demuxer, or OpenJPEG through
OIIO) is **UNKNOWN**. Both are present, and telling them apart needs running or disassembly, which were excluded.

### Third-party notices about JPEG 2000

- `Contents/Resources/Acknowledgments.rtf` names iVersion, PFMoveApplication, Little CMS, DDMathParser,
  JFImageSavePanel, UAObfuscatedString, **FFmpeg 8.1.3 (LGPL 2.1+, source archive bundled)**, dav1d 1.5.4,
  yt-dlp/Deno and Acknowledge. **It says nothing about JPEG 2000**, OpenJPEG, OpenJPH, OpenImageIO or Kakadu.
  CONFIRMED: `textutil` + `grep`.
- `oiiococoa_oiiococoa.bundle/Contents/Resources/ThirdPartyNotices.txt` (2351 lines; identical copies in the
  QuickLook and Thumbnail extensions) lists **OpenImageIO 3.2.2.0** (line 3), **OpenEXR 3.5.3** (208), **OpenJPH
  0.32.0, BSD-2, © Aous Naman, Kakadu Software Pty Ltd, UNSW** (486-492) and **OpenJPEG 2.5.4, BSD-2** (1367). It
  also carries libjpeg-turbo's note that it "does not support" JPEG 2000 (1104). CONFIRMED.
- No notice for the **Kakadu** code inside the RED SDK in either file. CONFIRMED by grep; RED SDK licence terms
  are **UNKNOWN**.
- Minor: the notices and source archive say FFmpeg **8.1.3**; the libavcodec version (62.28.103) is consistent with
  8.1.x. CONFIRMED (strings, `otool`).

### Documentation and release notes

- **None bundled**: the only release-notes file is Sparkle's CSS. CONFIRMED: `find`.
- **Document types**: MXF Viewer (`org.smpte.mxf`), Folder Viewer (`public.folder`), movie, image sequence, R3D,
  BRAW, Matroska, Canon RAW, playlist. Nothing for a CPL, DCP or IMF package. What "Folder Viewer" opens is
  **UNKNOWN** (likely image sequences; not confirmed). CONFIRMED: `Info.plist` `CFBundleDocumentTypes`.
- **No IMF, DCP or package strings** in the main binary (no `ASSETMAP`, `CompositionPlaylist`, `KDM`). The
  "Non-IMF codestream will be generated" hits are OpenJPEG encoder messages. CONFIRMED: `strings`.
- **Vendor website**: the release notes mention JPEG 2000 twice, both in **1.9.1** (2026-11-15): "Fixed stretched or
  misframed playback in JPEG 2000 MXF files with a display window smaller than the stored image" and "Fixed the
  Info inspector showing 12-bit JPEG 2000 footage as 16-bit." **No page claims IMF or DCP support**, and none makes
  a 2K/4K or real-time claim for JPEG 2000. The format list on the product page does not list JPEG 2000. CONFIRMED:
  https://videovillage.com/screen/releasenotes, https://videovillage.com/screen/ (fetched 2026-11-28;
  `docs.videovillage.com` does not resolve).

**What it means for Manifold:** Screen plays **standalone J2K MXF** with no package support and no stated speed. Its
LGPL FFmpeg build contains the same native decoder Stage 1a would enable. That puts Stage 1a level with it, and
Stages 2–3 beyond it. Whether its J2K playback is real time at 4K is **UNKNOWN**: it was not run.

---

## 8b. A feature DCP (local sample)

Client material on a NAS volume, opened read-only in place and never copied into the repo. Called "a feature DCP"
here; no name or path is recorded. Facts came from `ls`, the package XML read with titles redacted, `ffmpeg -i`,
packet sizes (`-c copy -f framecrc`) and one frame's codestream header parsed from a pipe. To check for
subtitles, a contact sheet of 12 low-res crops of the frame bottom was made in scratch, viewed, and deleted.

| Item | Finding | Status |
|---|---|---|
| Standard | **SMPTE** (CPL namespace `smpte-ra.org/schemas/429-7/2006/CPL`), `ContentKind` feature, OV | CONFIRMED: CPL |
| Package files | `ASSETMAP.xml`, `VOLINDEX.xml`, one CPL, one PKL, one picture MXF (125.4 GB), one sound MXF (4.35 GB). The PKL lists 2 × `application/mxf` + 1 × `text/xml`. The CPL is **signed** (`Signer` / `ds:Signature` present). A validation-report HTML and a zip of the package sit beside the folder, outside it | CONFIRMED: `ls`, PKL, CPL |
| Reels | **1 reel**, 120,764 frames at 24/1 (01:23:51.83), EntryPoint 0 | CONFIRMED: CPL |
| Markers | CPL `MainMarkers` asset: FFOC 0, FFEC 119392, LFEC 120526, LFOC 120763 | CONFIRMED: CPL |
| Picture | JPEG 2000 "digital cinema 4K", `xyz12le`, **3996×2160** (4K flat 1.85), 24 fps, **199.8 Mb/s**. Frame sizes near-constant at ≈1.04 MB (rate-capped; every one of 24 sampled windows measured 199.8 Mb/s). Codestream: Rsiz 0x0004, one tile, CPRL + POC + TLM, 6 levels, 32×32 code-blocks, 9/7, MCT on, 1 layer; COM "Kakadu-v8.4" | CONFIRMED: `ffmpeg -i`, framecrc sampling, header parse |
| Sound | `pcm_s24le`, **48 kHz, 5.1** (6 ch), one MXF; CPL metadata `MainSoundConfiguration` "Wild Track Format" | CONFIRMED: `ffmpeg -i`, CPL |
| Track-file timecode | Picture MXF `01:00:00:00`, sound MXF `01:02:30:00`: the two files of one reel disagree. **A reader must take timing from the CPL, never from track-file TC** | CONFIRMED: `ffmpeg -i` |
| **Subtitles** | **No subtitle asset**: no `MainSubtitle` / `ClosedCaption` in the CPL, no third MXF or XML subtitle in the PKL or folder. The subtitles are **burned into the picture**: English text in the lower third in 7 of 12 sampled frames. **This is not a subtitle-track test** | CONFIRMED: CPL/PKL/listing; burn-in seen on the contact sheet (deleted) |
| Decode speed, native FFmpeg | 15 threads, six 240-frame windows (t = 300…4800 s): **43.7–47.0 fps**, 0.268–0.282 core-s/frame; slowest window at 16 threads 46.8 fps. Read over SMB. From a local copy of the slowest window: **47.1–47.3 fps** over 3 runs, 0.267–0.269 core-s/frame. The film is single-reel, so "heaviest reel" = the slowest sampled window | CONFIRMED: measured (§2 table, §2.0) |

---

## 9. Recommendation

- **Before 1.0: Stage 0 only**, a small, safe fix that stops a J2K MXF failing silently. Everything else is a new
  format family. It would reopen the most-fixed areas (seek, scrub, audio arming) or the vendored FFmpeg build, which
  is a release-critical, assertion-guarded artifact.
- **First stage after 1.0: Stage 1a + 1b together**, i.e. standalone J2K MXF including the DCP picture reel. It is
  the best value: one build flag delivers HD/2K J2K at full speed (CONFIRMED §2), it touches no Swift playback code
  for Y'CbCr J2K, and the X'Y'Z' work is a contained colour feature that fits the existing source/picture-codes seam.
  It also settles the one hard question, 4K real time, on real material before any package work is committed.
- **Then Stage 2 (IMF) before Stage 3 (DCP)**: IMF is the larger client need for mastering review (UNKNOWN; your
  call), and the composition source and Swift reader built for it make DCP mostly a schema exercise.
- **Defer** subtitles and any commercial decoder until there is demand and a measured 4K shortfall inside the app.

---

## 10. Decoder watchlist

Recheck this when the J2K work starts. ✔ meets, ✘ fails, **?** UNKNOWN. Each cell's source is in §2, §2.1, §2.2
or §8b.

**Criteria a decoder must meet**

1. **Licence**: BSD, MIT, Apache or LGPL. Never AGPL. Commercial only by explicit decision.
2. **Platform**: native Apple silicon; Metal is a bonus only if it is measured faster.
3. **API**: C or Swift-callable, decoding into caller buffers at native 12/16-bit.
4. **Cinema profiles**: 4K, 12-bit DCI X'Y'Z' codestreams (Rsiz 3/4, CPRL + POC), and HTJ2K.
5. **Speed**: real time at 4K 24 inside Manifold, with headroom, on heavy content (DCP-4K's 0.50 core-s/frame, §2.0,
   not the feature DCP's 0.27).
6. **Maturity**: maintained, versioned, a stable ABI, and used in production.

| Decoder | 1 Licence | 2 Apple silicon / Metal | 3 API | 4a DCI 4K 12-bit | 4b HTJ2K | 5 4K 24 real time | 6 Maturity |
|---|---|---|---|---|---|---|---|
| **FFmpeg native** (n8.1.1) | ✔ LGPL 2.1+ | ✔ CPU / ✘ no Metal | ✔ already linked | ✔ decoded both DCPs here | ✔ in source; speed **?** | ½: light 4K 47 fps, heavy 25 fps (local copies, §2.0; 4K-cin 21 fps; 15 thr, decode only) | ✔ long-lived; HT fixes through 8.0.3 |
| **OpenJPEG** 2.5.x | ✔ BSD-2 | ✔ CPU / ✘ | ✔ C | **?** not tested here | ✔ but "not suitable for playback" (ASWF) | **?**; slower than j2k on classic per j2k's own benchmark | ✔ long-lived |
| **OpenJPH** 0.33 | ✔ BSD-2 | ½ no NEON code (generic C++ on Macs), one thread per image / ✘ | ½ C++ only | ✘ HTJ2K only, cannot decode a DCP | ✔ | **?** | ✔ active |
| **Kakadu** 8.4 | ✘ commercial, quote-only | ✔ native arm64 binary / ✘ | ½ C++ SDK | ✔ encoder of both local DCPs (COM marker); decode not tested here | ✔ (≈130 fps 4K HTJ2K, 2018 i9, vendor/paper) | **?** on this Mac | ✔ industry reference |
| **frames-sg/j2k** 0.14 | ✔ MIT/Apache-2.0 | ✔ CPU / ½ Metal experimental, slower for classic single images | ✔ C ABI (no prebuilt package on the latest release) | **?** no DCI coverage in docs or conformance claim | ✔ CPU + Metal | **?** not built (needs Rust 1.99) | ✘ for now: 7 months old, pre-1.0, 9 stars, 6 releases in 7 weeks |

**Today's reading:** FFmpeg native is the only candidate that meets 1–4 and is already in the build, so Stage 1
uses it. The open question is 5 on heavy content. A faster decoder is worth adding only if heavy 4K misses real
time inside the app (measured, not inferred). Recheck frames-sg/j2k when it ships a prebuilt macOS package and
reaches 1.0, and test DCI codestreams against FFmpeg's output.
