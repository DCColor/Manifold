# XAVC-I in MXF: plan for 1.0.1

Written 2026-12-24 against `1681204`. Plan only: nothing in the repo was changed, built or launched. Line numbers are from that commit.

**Scope for 1.0.1:** intra-only H.264, 4:2:2 10-bit, in MXF, HD to 4K (up to 4096×2160).
**Planned separately:** Long GOP (§8) and 8K HEVC intra (§9).

## Status, 2026-12-25

The plan below is as written, except where this section says otherwise.

**Decided (Robbie, 2026-12-24)**

- **Interlaced is out of 1.0.1** unless he says otherwise (question 2). Stage 3 is not built; the file gets a banner.
- **The range rule was under review.** Decided 2026-12-25: §4.2 has the new rule.

**Decided (Robbie, 2026-12-25)**

- **Range:** the MXF's tag, with one exception for S-Log (§4.2). Question 1 is closed.
- **AVC-Intra 100 and AS-11 play too**, progressive only (question 3).
- **Inspector:** "S-Log3" and "S-Gamut3.Cine" by name; the picture stays as it is (question 4).
- **All five new banners** approved as written.

**Stage 0: done.**

- `scripts/file-identity` has four more files, all MXF: ProRes 422, ProRes 4444, DNxHR 444 and DNxHD 1080i. The first 11 are unchanged.
- Baseline `13143c6-mxf`: 540 captures from unchanged `13143c6`.
- `scripts/xavc/make-fixtures.sh` makes the synthetic and damaged files in `~/Code/Manifold/fixtures/xavc/`. The three camera clips there are whole copies.
- FFmpeg can write H.264 MXF at 59.94 without re-encoding (`uhd5994.mxf`). It can't write H.265 MXF, so H.265 below 8K is covered by unit tests only.

**Stage 1: built.** Nothing new plays.

- The rules are in `CodecSupport/MXFVideoEssence.swift`, and the libav reads in `ManifoldCore/MXFEssenceProbe.swift`. The probe uses the one open the
  chroma probe already makes. ProRes and DNx leave it before anything is read.
- Banner order: H.265 8K, H.265, long GOP, not 4:2:2 10-bit, larger than 4096×2160, interlaced. A file Stage 2 will play keeps "This file uses H.264 in MXF …",
  or says this Mac can't decode it.
- An SPS that allows no reference frames counts as intra-only, as well as the profile's flag (§4.1).
- `scripts/xavc/banners.py <build>` checks every banner in a running build.
- Not checked live: "this Mac can't decode", which needs a Mac without the hardware.

**Stage 2: built 2026-12-25.** Progressive H.264 4:2:2 10-bit intra in MXF plays, up to 4096×2160: playback, scrub, marker thumbnails, Export Frame,
Share Frame and SDI.

- **Code:** `ManifoldCore/H264PacketDecoder.swift` is the one decode path. `CodecSupport/H264Packet.swift` splits a packet, `CodecSupport/MXFCameraColor.swift`
  reads Sony's labels and metadata, and holds the range rule (`MXFRange`).
- **Any stream whose SPS allows fields is refused as interlaced**, even if each frame is progressive. VideoToolbox refused every frame of such a 4:2:2
  10-bit stream (−8969, measured 2026-12-25). So the SPS decides, and the MXF's own scan is no longer asked. A progressive file coded that way (PsF) gets
  the interlaced banner.
- **Checks:** `scripts/xavc/`. `codes.sh` and `transport.sh` run the real engine without the app, `levels.py`, `app.py` and `banners.py` run the app.

| Check | Result |
|---|---|
| Codes against FFmpeg's decode | every frame identical, luma and chroma: BURANO HD, UHD and 4K, Sony FX6 UHD 29.97, two Canon-labeled groups, one with standard labels, AVC-Intra 100, and nine synthetic range files. First, middle and last frame identical again from scrub and thumbnails |
| Seek, step, play, reverse, loop | every frame handed over is the right one, on the three BURANO clips |
| Scopes, float export, PNG, v210 | 240 readings at Auto, Legal and Full within ±0.1 point and ±1 code. One expected value was wrong and was corrected: v210 has always clipped luma to 64–940 |
| SDI, 1080p25 and 2160p24 on the loop | every received frame equals the one sent; HD luma within 1 code of FFmpeg's; 0 late, 0 dropped on the card |
| Real time | 4K24 locally, 4K24 from the DCCOLOR volume (43 s), UHD 59.94, 4K24 with thumbnails, two 4K/UHD windows: 0 dropped and 0 late, except at a loop's wrap (1 to 2 late, once 1 dropped at 59.94), where ProRes does the same |
| Damage | as §5.5, and a seek past it plays |
| A lost decoder session | rebuilt; every frame still identical |
| `scripts/file-identity` against `13143c6-mxf` | 540 of 540 byte-identical |

- **The AVC-Intra 100 file is synthetic** (`avci100.mxf`, made with x264). No progressive AVC-Intra or AS-11 file was found on the DCCOLOR volume.
- **Not checked:** 4K beside a live SRT or WHEP stream; any Mac but the M4 Max; a Mac without the hardware (test hook only).
- **Known limits:** some damage decodes with no error, so it can show as a broken picture with no banner. Sony's metadata is read only from the MXF's
  header, not after the picture data or from a sidecar file. Canon's private labels are not named. A 1088-line stream with no crop would show 1088 lines.

`scripts/decode-test/` builds a folder that tests H.264 4:2:2 decoding on another Mac (question 6).

## 1. Summary

- **Progressive XAVC-I is straightforward.** The packets, seeking and hardware decode all work on the camera originals. The work is in opening a file that has no FFmpeg decoder, and sharing one decode path.
- **Interlaced can't use the normal decoder.** VideoToolbox refused every interlaced 4:2:2 or 10-bit H.264 frame tried on this M4 Max. Apple's AVC-Intra plug-in (part of Pro Video Formats) decodes them exactly. So interlaced is its own stage, and it works only where that package is installed (§5.1).
- **The first range rule had a counterexample.** An Adobe AS-11 MXF says full range in its stream, but its picture is limited. The rule was replaced on 2026-12-25 (§4.2).
- **`scripts/file-identity` doesn't cover ProRes in MXF yet.** Its ProRes files are `.mov`. It needs MXF fixtures, and a baseline taken before the first code change (§7, stage 0).

## 2. What is known

Measured on one Mac only: M4 Max, macOS 26.7.1. Other chips are UNKNOWN.

### 2.1 The Sony clips

28 BURANO XAVC clips: 22 H.264 and 6 HEVC. Headers and first frame read for all 28; they fall into four identical groups.

| | HD (8 clips) | UHD (4) | 4K (10) | 8K (6) |
|---|---|---|---|---|
| Codec | H.264 High 4:2:2 Intra | same | same | HEVC 4:2:2 10-bit intra |
| Size in the stream | 1920×1088, cropped to 1080 | 3840×2160 | 4096×2160 | 8192×4320 |
| FFmpeg's size and header | **1088, stock header** | right, no header | right, no header | right, codec `none` |
| Frame rate | 25p | 25p | 24p | 24p |
| Frame size | 0.57 MB | 1.2 MB | 1.2 MB | 4.8 MB |
| Range: stream / MXF | full / limited | full / limited | full / limited | full / limited |
| Color in the stream | unspecified | unspecified | unspecified | not read |

- All 28: progressive, 8 mono 24-bit tracks, a start timecode, and one ancillary data track.
- In the four clips measured in full, every frame carries its own parameter sets, and they never change within a clip.
- **No camera clip here is interlaced, Rec. 709, fractional-rate or above 25 fps.** The "120p" clips play as 24p.

### 2.2 Decoding

| Clip | Needs | Hardware, one frame at a time | Hardware, 8 queued | Software |
|---|---|---|---|---|
| HD | 25 fps | 285 | 988 | fails, −8969 |
| UHD | 25 fps | 122 | 275 | fails, −8969 |
| 4K | 24 fps | 100 | 258 | fails, −8969 |
| 8K HEVC | 24 fps | **26** | 71 | 14 |

One frame at a time is how the ProRes route works today. It is enough for HD to 4K, including 59.94 on paper (about 2.0× at UHD, 1.7× at 4K). Those speeds were measured at `x422`, over 4 to 5 s.

### 2.3 Pixel format against the stream's flag

| Stream says | Ask for | Result |
|---|---|---|
| Full | `xf22` | the stored codes, exactly |
| Full | `x422` | **luma 64 codes too high** |
| Limited or nothing | `x422` | the stored codes (same rule as the file fix) |
| Limited or nothing | `xf22` | luma 64 codes too low |

The request must follow the stream's flag alone. The MXF tag must never choose the format.

### 2.4 Interlaced and damaged frames (new, single-frame probes)

| Frame | Normal VideoToolbox decode |
|---|---|
| Adobe AS-11, 1080i25 4:2:2 10-bit | refused, −8969 |
| x264, 1080i: 4:2:2 10-bit, 4:2:2 8-bit, 4:2:0 10-bit, AVC-Intra 100 | all refused, −8969 |
| x264, 1080i 4:2:0 8-bit | decodes |
| x264, progressive 4:2:2 10-bit and AVC-Intra 100 | decode |
| Sony HD with a slice missing, half zeroed, or all garbage | −12909, no picture; the next good frame decodes |

**Apple's AVC-Intra plug-in**, codec type `aivx`, given the packet exactly as it is in the MXF:

- Luma identical to FFmpeg's on both the AS-11 (interlaced) and the Sony HD clip. Chroma was not compared.
- About 7 ms a frame at HD after the first, which took up to 90 ms.
- It **ignores the range flag**: always ask it for `x422`, which returns the stored codes. `xf22` comes back 64 codes low.
- Given data in the wrong framing, it returned a **black picture and no error**. Don't trust it to report damage.

## 3. Opening and decoding

### 3.1 One decision per file

Add one resolver, run once per load, before either decoder exists. Working name `MXFVideoEssence`.

1. libav opens the file and names the codec. **ProRes, DNx and everything else but H.264 and HEVC leave here, on today's code.**
2. For H.264, read the first video packet's parameter sets and the MXF's picture coding label.
3. Return one of:
   - **decode**: parameter sets, visible size, chroma, bit depth, range, pixel format, scan, and which decoder (normal or plug-in);
   - **refuse**: a reason, which maps to one banner (§6).

It replaces `FileChromaProbe.resolveLibav` for these files only. That probe reads FFmpeg's pixel format, which is absent here, so today they come out as "unknown" and 4:2:0 (`FileChromaProbe.swift:81`).

The rules go in a leaf target so `swift test` reaches them. The libav reads stay in ManifoldCore.

### 3.2 A file with no FFmpeg decoder

These places assume a decoder exists:

| Where | Today | Change |
|---|---|---|
| `LibavFrameSource.swift:302` | throws `noDecoder` | if the resolver said *decode*, continue without one |
| `LibavFrameSource.swift:606`, `:618` | seek and `nextFrame` return early without a decoder context | the new route needs only the file and packet |
| `LibavScrubProducer.swift:182` | fails to open | same |
| `FrameEngine.swift:3981`, `:3994` | builds the banner from `noDecoder` | use the resolver's reason first |

**There is no fallback decoder.** ProRes and DNx hand a failed packet to FFmpeg. Here a failed packet is counted and skipped (§5.5).

### 3.3 One decode path

Add one class, `H264PacketDecoder`: MXF packet in, picture out. It turns start codes into lengths, drops the parameter sets, and owns the VideoToolbox session. It is a third branch beside the ProRes and DNxHR decoders, whose code is not touched.

| Use | How it reaches the class |
|---|---|
| Playback | `LibavFrameSource` |
| Scrub | `LibavScrubProducer` |
| Marker thumbnails | `makeFrameProducer()` (`FrameEngine.swift:2744`) already builds a `LibavScrubProducer` |
| Export, Share Frame | capture the frame the renderer holds, so nothing to add |

Both sources get the same resolver answer, so scrub and playback request the same format. Each keeps its own session, as today.

- **Session loss:** on an invalid-session or decoder-malfunction error, rebuild once and retry the same packet.
- **Changed parameter sets mid-file:** rebuild if the size, chroma, depth and range are the same. Otherwise stop with the "couldn't read past" banner.

## 4. What comes from the stream

### 4.1 Parameter sets, size, chroma

- **Parameter sets:** from the first packet, never FFmpeg's extradata. FFmpeg invents an H.264 header when the MXF has none, for the HD clips and the AS-11.
- **Exception, only if a file has none in-stream** (some AVC-Intra may): use FFmpeg's stock header to decode, log it, and take range and color from the MXF. The stock headers carry a full-range flag that says nothing about the file.
- **Size:** the SPS size minus its crop. The SPS reader stops before the crop today, so this is new parsing. It feeds `StreamInfo.width/height`, and from there the display size, the Inspector and the renderer's geometry (`FrameEngine.swift:3952`).
- **Check:** the first decoded frame must match that size and the requested format.
- **Chroma and depth:** `H264SPSColor.format`, already written.
- **Intra-only:** the profile's intra flag in the SPS. It separates all 22 Sony clips and the AS-11 (set) from Adobe's Long GOP file (not set).
- **Codec name in the Inspector:** "H.264 High 4:2:2 Intra", from the SPS. Not "XAVC-I", which the file doesn't state.

### 4.2 Range

**Decided 2026-12-25. Replaces the first rule, which always believed the stream.**

| MXF | Stream | Camera says S-Log | Picture is |
|---|---|---|---|
| full | anything | either | full |
| limited | limited or silent | either | limited |
| limited | full | yes | full |
| limited | full | no | limited |
| silent | full or limited | either | what the stream says |
| silent | silent | either | untagged, as today |

- **"Camera says S-Log"** means Sony's transfer label in the MXF, or `CaptureGammaEquation` in its camera metadata (§5.4).
- **The Range menu still overrides.**
- **The pixel format is a separate question.** VideoToolbox converts by the stream's flag alone. So `xf22` is asked for when the stream says full, else `x422`,
  which returns the file's own codes. The rule then sets only how the shader reads them.
- **A disagreement is shown** in the log and the Tags line, for example "the MXF says limited range, the stream says full; the footage is S-Log, so full is used".

**Evidence: four checks in DaVinci Resolve (Robbie).** In all four the stream says full and the MXF says limited.

| Date | File | Resolve |
|---|---|---|
| 2026-12-23 | BURANO H.264 4K, S-Log3 | Data Levels Auto picks Full, and matches the X-OCN of the same take at Full |
| 2026-12-23 | BURANO HEVC 8K, S-Log3 | the same |
| 2026-12-25 | Premiere AS-11, Rec. 709 | Auto matches Video, black at 0. Full lifts black and lowers white |
| 2026-12-26 | `H001C011`, BURANO H.264 4K, S-Log3, as Manifold plays it | Data Levels Auto matches Manifold exactly, on the waveform and the RGB parade |

**Outside MXF (Robbie, 2026-12-26):** `25p.mp4` (*CS Validation Manifold*), until then undecided, is correctly full range, as Manifold shows it. It is camera footage rendered to
H.265, which follows the stream's own flag. `C0581_S006.MP4` has no result yet.

The AS-11's own codes agree: its color bars put black at 64 and 75 % white near 720, which is limited range.

**H.264 MXF files on the DCCOLOR volume** (787, headers only, 2026-12-25):

- 30 Sony clips say limited in the MXF and full in the stream: the 22 BURANO clips and 8 from an FX6. All are S-Log3 / S-Gamut3.Cine.
- 756 others, progressive, from cameras that use Canon's or standard labels: the MXF and the stream agree in every one, so the rule changes nothing.
- One interlaced AS-11, above. It doesn't play, so a unit test covers its range.

**UNTESTED: Rec. 709 from a Sony camera.** None was found. If a camera writes full-range Rec. 709 with a limited MXF tag, this rule shows it as limited, which
would be wrong. Range = Full is the workaround.

## 5. The rest of the file

### 5.1 Interlaced

- **Decoder:** the plug-in, when Pro Video Formats is installed (`AppleAVCIntraCodec.bundle`). Manifold already registers these plug-ins at launch and checks for the DNx one the same way (`ProVideoWorkflow.swift`).
- **Not installed:** a banner that says what to install (§6).
- **Ask for `x422` always**, and give the shader the range from §4.2.
- **Scan and field order already work.** The existing H.264 reader takes them from the packet. The AS-11 is coded as whole frames (MBAFF) at 25 fps, while its MXF says separate fields.
- **Size:** the MXF states 540 lines per field and FFmpeg gives 1088. §4.1's rule gives 1080.
- **`DecodeCapability` would mislead here.** Its test picture is progressive, so it would say "can decode", and the file would then be called damaged. Check for interlaced first.
- **UNKNOWN:** how a Sony camera codes 1080i, since no clip exists. If it uses separate field pictures, both fields must go to the decoder together and come back as one frame.

### 5.2 Timecode

FFmpeg gives the MXF start timecode for these files (`00:15:31:20` on the HD clip), and the current path uses it. No change expected.

UNKNOWN: how Sony numbers timecode at 50 and 59.94, where some cameras count at half rate. Check when a clip exists.

### 5.3 The 8 mono tracks

No change. The current path lists all 8, plays the first, and lets the user pick another, one at a time. Meters and SDI follow the selected track. Verify the list, switching, and audio stats on all 8.

### 5.4 Sony's color labels

The MXF states a Rec. 709 matrix, plus Sony private labels that FFmpeg reports as "unspecified". The camera metadata names them:

| Axis | Label (version byte ignored) | Camera metadata |
|---|---|---|
| Transfer | `060e2b34.040101xx.0e060401.01010605` | `s-log3-cine` |
| Primaries | `060e2b34.040101xx.0e060401.01030105` | `s-gamut3-cine` |

**Proposed:**

- **The picture doesn't change.** It is drawn as Rec. 709, like any file with no transfer or primaries, so it looks flat, as log should. No automatic conversion. A user loads an Interpretation LUT for that.
- **Inspector:** Primaries "S-Gamut3.Cine", Transfer "S-Log3", in place of "—". No number after them, because no standard code exists.
- **Source line:** keeps "partly assumed", and says the footage is S-Log3 / S-Gamut3.Cine shown as Rec. 709.
- **Only these two labels get names.** Another Sony label reads "Sony private label", following the X-OCN rule of naming only what has been seen.
- **Buffer tags:** VideoToolbox stamps guessed Rec. 709 tags on every frame. Replace them with the resolved ones through `stampResolvedColor`, as the ProRes route does.

### 5.5 Damaged files

| Fault | Behavior |
|---|---|
| One bad frame | the last picture holds, the next good frame plays, one log line, no banner (as ProRes today) |
| Truncated file | the existing "couldn't read this file's picture past …" banner |
| Nothing decodes | stop after 48 frames in a row with none decoded, then ask `DecodeCapability`: "this Mac can't decode" or "may be damaged" |

- `LibavReadTracker` works as it is: a VideoToolbox failure is reported as a failed packet.
- `libavVideoReadFailed` (`FrameEngine.swift:5793`) skips the capability check, because FFmpeg always had a decoder. That is no longer true, so this route must ask.
- The 48-frame stop matters: without it, a hopeless file is read to its end at disk speed before anything is said.
- The skip loop must also check that its session is still current, or a seek waits for the next good frame.
- With the plug-in, damage may show as a black or broken picture with no error. State this as a known limit unless stage 3 finds a signal.

## 6. Banners

Decided at open, in this order. The first match wins.

| Case | Text |
|---|---|
| HEVC, 8K | This file is 8K H.265 in MXF, which Manifold doesn't play yet. |
| HEVC, any other size | This file uses H.265 in MXF, which Manifold doesn't play yet. *(existing)* |
| H.264 Long GOP | This file uses long-GOP H.264 in MXF, which Manifold doesn't play yet. |
| H.264 intra, not 4:2:2 10-bit, or above 4096×2160 | This file uses H.264 4:2:0 10-bit in MXF, which Manifold doesn't play yet. *(its own format)* |
| Interlaced, plug-in missing | This file uses interlaced H.264 4:2:2 10-bit, which needs Apple's Pro Video Formats. Install it, then relaunch Manifold. |
| No hardware decode | This file uses H.264 4:2:2 10-bit, which this Mac can't decode. *(existing)* |

- **The HEVC label.** FFmpeg calls the 8K clips `none`, so today's banner says "an unrecognized codec". Match the picture coding label `060e2b34.040101xx.04010202.01452001`, then confirm HEVC parameter sets in the first packet. If only the label matches, log it and keep today's banner. X-OCN is still checked first.
- **No hardware:** ask `DecodeCapability` at open. It has a 4:2:2 10-bit H.264 test picture. Keep the answer for the app's run, except "unknown", which lets the file try.
- **AVC-Intra 50** (1440×1080, 4:2:0) is refused in 1.0.1. The MXF path doesn't read pixel aspect (open in BUGS.md), so it would draw squeezed.

## 7. Stages

Sizes: XS is a few lines plus tests, S one contained change, M several files and an attended check.

| Stage | What | Size | Gate |
|---|---|---|---|
| **0** | Fixtures, file-identity additions, baseline, question 1 | S | Baseline captured from unchanged code |
| **1** | Resolver, SPS crop, HEVC label, all banners. Nothing new plays | S | Unit tests; every refusal shows its banner; file-identity unchanged |
| **2** | Decoder class, playback, scrub, thumbnails, range, color names, damage | M | All checks below |
| **3** | Interlaced through the plug-in | S–M | Checks below on the AS-11 and a synthetic 1080i clip |
| **4** | Docs, Help, release notes, BUGS and roadmap entries | XS | Your read |

Stages 0 to 2 and 4 can ship without 3. In that case interlaced files get a "doesn't play yet" banner.

### Stage 0

1. **file-identity:** add ProRes 422 and 4444 in MXF, DNxHD 1080i in MXF, and DNxHR 444 in MXF. Capture the baseline **before** any other change. The standing 11 files stay as they are.
2. **Fixtures** in `~/Code/Manifold/fixtures/xavc/`:

| Fixture | For |
|---|---|
| `H001C009` HD, `H001C008` UHD, `H001C011` 4K, whole files (already copied to the scratch folder) | the main cases |
| `J001C014`, 4K, 55 s, read in place | sustained play |
| Adobe AS-11 1080i25, read in place | interlaced, range conflict |
| Adobe XAVC Long GOP, read in place | the Long GOP banner |
| One 8K HEVC clip, read in place | the HEVC banner |
| Synthetic known-code MXFs: stream full, limited and silent, against MXF full and limited | the range table, exact codes |
| Synthetic 1080i TFF and BFF | field order |
| UHD re-wrapped at 59.94 without re-encoding | speed (check first that ffmpeg can write it) |
| Damaged: truncated, 1 bad frame, 24 bad frames, all bad | §5.5 |

The whole-file rule is relaxed for the camera clips: they are Sony test footage, and trimming would rewrite the MXF. Say so if you'd rather not keep about 770 MB there.

### Stage 2 checks

- **ProRes and DNxHR in MXF:** file-identity against the baseline, byte-identical.
- **Codes:** playback and scrub against FFmpeg's decode of the same frame, first, middle and last. Exact match, luma and chroma.
- **Range:** every row of the synthetic table, at Auto, Legal and Full.
- **Levels in the app:** scopes, float export and v210 on the synthetic files, to the 2026-12-23 tolerances (10-bit: ±0.1 point, ±1 code).
- **Resolve:** the 4K clip at Auto, waveform side by side. **Met 2026-12-26** (`H001C011`, waveform and RGB parade; §4.2).
- **Size:** HD exports are 1920×1080 with no extra lines.
- **Frame accuracy:** typed timecode, steps and marker thumbnails land on the same frame.
- **Speed:** 0 dropped and 0 late on `J001C014` and the 59.94 clip, also while thumbnails are made and with two windows playing.
- **Load time:** compare with a DNxHR MXF. FFmpeg's own open took about 15 ms on these files.
- **Damage:** each damaged fixture behaves as in §5.5, and a seek past the damage plays.
- **No hardware:** a DEBUG switch refuses the session, like the ProRes one. A real Mac without the hardware is still wanted.

### Stage 3 checks

The stage 2 codes, size and damage checks, plus field order on the scopes and SDI, the missing-plug-in banner, and speed at 1080i59.94. Compare chroma too, which the probe did not.

## 8. Long GOP (separate; added if a camera original arrives in time)

Size: M to L. It reuses the resolver, the decoder class and the banners. New work:

- **Order.** B-frames arrive in decode order. Frames must be held and sorted by display time, and the depth comes from the SPS.
- **Seek and scrub.** Decode forward from the previous keyframe, for every scrub position. Scrub speed is the main risk.
- **Open GOPs.** Drop the leading frames after a seek that refer to frames before it.
- **Timestamps.** Confirm that FFmpeg gives correct display times and keyframe flags from Sony's index table.
- **Damage.** One bad frame spoils every frame up to the next keyframe.
- **Formats.** Sony Long GOP may be 8-bit 4:2:0 as well as 4:2:2 10-bit, so the format gate widens.

The Adobe Long GOP file is enough to start on ordering, not to ship. **Needed:** a camera original with B-frames, ideally one HD 4:2:2 and one UHD. If it hasn't arrived when stage 2 passes, ship without it.

## 9. 8K HEVC intra (later)

Size: M. Decoding isn't the obstacle: the hardware reaches 71 fps with 8 frames queued, against 26 one at a time.

- **Queued decoding** for playback, about 8 frames deep. That changes how seeks, errors and session changes are handled.
- **Read-ahead** of about 1 to 1.5 s. The clip needs 117 MB/s, and the first uncached read from the volume dropped to 69–83 MB/s.
- **Memory.** One decoded frame is about 142 MB. Today's pool of 20 would take 2.8 GB, so the pool and the display queue need their own limits at this size.
- **Keyframes.** FFmpeg flags none of these packets, so they must be read from the stream.
- **Renderer, scopes, export and SDI at 8192×4320** are untested.
- **Macs without the hardware:** software gives 14 fps and rescales the levels at `x422`. Refuse, or test `xf22` first.

HEVC in MXF at 4K or below is probably easier, but there is no clip of it.

## 10. Questions for you

1. **Range on Rec. 709 files.** What does Resolve pick at Data Levels Auto for the Premiere AS-11 file?
   - If it picks **Full**, the rule stands and Range = Legal is the answer for such files.
   - If it picks **Video**, I recommend one narrow exception: when the stream says full with Rec. 709 tags and the MXF says limited, use the MXF. The Sony clips state no color in the stream, so they would be unaffected.
   - A Rec. 709 XAVC-I clip straight from a camera would be better evidence than either.
2. **Interlaced: is needing Pro Video Formats acceptable for 1.0.1?** I recommend yes, as stage 3. The alternative is a "doesn't play yet" banner.
3. **AVC-Intra 100 and AS-11 files** come in through the same door. I recommend allowing them, because they are the same format. The catch is question 1, since these are the files most likely to be mis-flagged.
4. **Color names:** is "S-Log3" and "S-Gamut3.Cine" in the Inspector, with the picture still drawn as Rec. 709, what you want?
5. **Can you get any of these clips?** In order of value: Rec. 709 XAVC-I, 1080i XAVC-I, 50 or 59.94p, Long GOP.
6. **Is there a Mac without 4:2:2 H.264 hardware** you can test on, or an M1 to M3 you can run `vt422probe` on?

## 11. Risks

| Risk | Answer |
|---|---|
| Rec. 709 files shown at the wrong levels | question 1, before stage 2 |
| A change reaches ProRes or DNx | they leave the resolver at step 1; the baseline proves it |
| Another chip behaves differently | the open-time check refuses cleanly; measured on M4 Max only |
| The hardware decoder is shared with SRT and WHEP | check 4K XAVC-I beside a live stream in stage 2 |

## 12. Evidence

- **2026-12-23 measurements:** the tools are in this folder. Their results were never written to a file here, so I took the numbers in §2.2 and §2.3 from that session's log.
- **Resolve, 2026-12-23:** your confirmation, as stated in the request.
- **2026-12-24 probes:** `plan-probes/`.
  - `mxf.py`: MXF descriptor and first-frame reader. `sony.txt` is its output for the 28 clips.
  - `vt.m`: normal decode, interlaced and damaged frames. `gen.sh` made the synthetic clips.
  - `plug.m`: the plug-in. Output in `plugin-as11.txt` and `plugin-sony-hd.txt`.
