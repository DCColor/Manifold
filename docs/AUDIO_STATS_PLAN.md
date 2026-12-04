# Audio stats in the Inspector: plan

Status: **APPROVED by Robbie 2026-12-04, all six recommendations (§12). Building.** Written 2026-12-04 for 0.9.7.
Cut line: if it isn't solid by **Wednesday 2026-12-09**, it moves to 1.1 (§11).

## 1. Scope

**In:** for a loaded **file**, per audio track and per channel:

| Value | Meaning (exact definitions in §2) |
|---|---|
| Present / Silent | whether the channel has any sample at or above −90 dBFS |
| Peak | the largest absolute sample value, in dBFS |
| RMS | the root mean square over the whole channel, in dBFS |

An Audio section in the Inspector gets a **Scan Audio** button. The scan runs in the background, shows progress, can be
canceled, and its result is cached per file under the file's content fingerprint, so a file you open again shows its
stats with no new scan.

**Out, recorded in `ROADMAP_IDEAS.md` for 1.1 (§10):** loudness (integrated LUFS, true peak, loudness range), coloring
values against thresholds, and exporting a report. Also out: live streams (NDI, SRT, WHEP, HLS), an In/Out range (the
scan always covers the whole track), and any new dependency.

## 2. Definitions

These are the numbers shown and the numbers tested. They follow FFmpeg's `astats` so that astats can check them (§9).

- **Sample values.** Each decoded sample is taken as a float on a full scale of ±1.0: integer PCM is divided by 2^(bits−1)
  (so the most negative integer is exactly −1.0), and float PCM is used unscaled. Nothing is clipped: a float file
  with samples above 1.0 reports a peak above 0 dBFS, with a `+` sign.
- **Peak (dBFS)** = 20·log₁₀(max |x|) over every sample of the channel. A channel that is all zeros reads **−∞**.
- **RMS (dBFS)** = 20·log₁₀(√(Σx² / N)) over every sample of the channel. Sums are kept in Double. This is astats'
  "RMS level", not an AES17 sine-referenced value: a full-scale sine reads **−3.0 dBFS RMS**, not 0. The UI calls it
  "RMS". Flip calls the same quantity "Avg" (§3); Decided: "RMS" (Q2).
- **Silent** = peak **below −90.0 dBFS**, i.e. every sample satisfies |x| < 10^(−90/20) ≈ 3.16 × 10⁻⁵. Otherwise
  **Present**. Consequences, stated in the manual:
  - digital silence (all zeros) is Silent;
  - 16-bit ±1 LSB dither (1/32768 = −90.3 dBFS) is Silent; ±2 LSB (−84.3 dBFS) is Present;
  - one click or 2-pop anywhere in an otherwise empty channel makes it Present. "Present" means *something is
    there*, which is what a deliverables check needs to know.
  The threshold is one constant, written in the UI's help text (§8) and the manual. Flip decides silence differently
  (§3); Decided: the peak rule (Q1). The difference from Flip is stated in the manual too.
- **What is scanned:** every decoded sample of the track, from its first presented sample to its last, as the
  container's timeline presents it. AAC encoder priming and edit lists are honored the way each decoder honors them,
  which is one reason lossy tolerances are wider (§9.3). The scan covers the whole track whatever In/Out is set.

## 3. Matching Flip

Flip's Audio Stats (`~/Code/Flip/Flip/src/player.jsx:247-305`, `electron/ffmpeg.js:356-362`, `:695-706`; read only) runs
`channelsplit` then **`volumedetect`** per channel and shows, per channel: its label, **Audio Present / Silent**, and,
only when present, **Peak** (`max_volume`) and **Avg** (`mean_volume`) to 0.1 dBFS. Manifold matches that shape: per
track, per channel, the same three facts, one decimal place.

It does not match Flip in three ways, on purpose, and each decided in §12:

1. **Precision.** volumedetect measures a 16-bit histogram, so its readings stop at about −91 dB and are
   quantized to 16-bit steps. Manifold measures the decoded samples (24-bit, float), like astats. On ordinary
   material the two agree to the displayed 0.1 dB. They differ below roughly −85 dBFS.
2. **The silence test.** Flip: `hasSignal = mean > -90` (`electron/ffmpeg.js:705`), i.e. **RMS** above −90.
   Proposed here: **peak** below −90 is silent. With Flip's rule, a channel that is empty except for one 2-pop
   can read Silent over a long file. With the peak rule it cannot.
3. **Silent channels show their numbers.** Flip hides Peak and Avg on a silent channel. Proposed: show "Silent" with
   the peak dimmed beside it (e.g. "Silent · −∞" or "Silent · −96.3"). Then digital zero and low noise can be told
   apart without a threshold-coloring feature.

## 4. Decode paths

The scanner opens **its own reader** on the file. It never uses `FrameEngine`, `LibavAudioSource`, the audio renderer,
the tap or the playback queues. The scanner's route is the one the engine already chose for the file. The engine
exposes that choice as a read-only flag, and no second routing rule is written:

| Engine route | Files | Scanner decodes with |
|---|---|---|
| libav (`useLibav`, `FrameEngine.swift:617`, set at `:3163`, `:3495`, `:3539`) | MXF; a `.mov` whose video needs libav (DNx, `MediaInspector.requiresLibavDecode`, `MediaInspector.swift:286`); the container-slack route | the vendored libav: `avformat` demux, `avcodec` decode of every audio stream at once, video discarded (`AVDISCARD_ALL`) |
| AVFoundation | `.mp4`, `.mov` (ProRes, H.264, HEVC), `.m4a`, `.wav`, `.aif`, `.mp3`, `.aac` | one `AVAssetReader` with one `AVAssetReaderTrackOutput` per audio track, Linear PCM, Float32, non-interleaved |

- **Every track in one pass.** On a 16-track MXF the file is read once, not 16 times. Each packet goes to its stream's
  decoder.
- **No swresample.** Stats need no resampling or interleaving. The scanner reads each decoded `AVFrame`'s native
  sample format (s16, s32, flt and their planar forms) and converts to Double in the accumulator.
- **What the vendored libav cannot decode.** It has `pcm_s16le, pcm_s24le, pcm_s32le, pcm_s16be, pcm_s24be, pcm_f32le,
  aac, aac_latm` (`scripts/build_ffmpeg.sh:262`). A track in any other codec (e.g. AES3 / SMPTE 302M, Dolby E,
  `pcm_s32be`) gets "Can't measure: no decoder for <codec name>" on that track only. The other tracks are measured.
  No decoder is added (no new dependency).
- **Channels are named by what each decoder decoded, never by position** (`ChannelNaming`, S1). Apple decodes AAC 5.1
  center-first (C L R Ls Rs LFE) where FFmpeg reorders it to L R C LFE Ls Rs, so position would put the center's
  numbers under "L". The libav reader records the decoded frame's channel ids, named only when every channel is (an MXF
  declares none). The AVFoundation reader asks for the track's own declared layout (`AVChannelLayoutKey`), so the names
  are the ones the track row already shows, and records the output buffer's labels. The app maps both through
  `AudioChannelLayoutBridge`. Unnamed channels read "Ch n".

## 5. Code layout

| Where | What |
|---|---|
| New leaf target **`AudioStats`** (Foundation only, `-O` like `AudioResample`: it runs over every sample) | `ChannelAccumulator` (peak, Σx², N), the result model (`AudioStatsResult`: tracks → channels → peak, RMS, silent, or a per-track "can't measure" reason), `silenceThresholdDBFS = -90`, the text formatting ("−18.1", "−∞", "+0.4"), and `AudioStatsCache` (§7). Tested directly by `swift test`. |
| New target **`AudioStatsRead`** (depends on `CFFmpeg`, `AudioStats`; AVFoundation) | `LibavAudioStatsReader` and `AVFoundationAudioStatsReader`, the same interface: `scan(url:progress:isCancelled:) throws -> AudioStatsResult`. Same shape as `ChapterRead` (`Package.swift:667`): headers from `ThirdParty/ffmpeg/include`, the app supplies the dylibs. |
| New test target **`AudioStatsTests`** | links the vendored shared libav exactly as `ChapterReaderTests` does (`Package.swift:678`) |
| `App/Inspector/AudioStatsModel.swift` (new) | per-window `@MainActor` model: state (idle, scanning p%, done, failed, canceled), Scan and Cancel, cache read when a file opens |
| `App/InspectorPanel.swift` | the section and rows (§8) |
| `project.yml` | link `AudioStats`, `AudioStatsRead` |

The core targets are leaves for the same reason as the others: a test bundle cannot link `ManifoldCore`
(`Package.swift`, the AudioResample note).

## 6. The scan

- **Off the main thread, and below playback.** A detached task at `.utility` priority, cooperative: it checks for
  cancellation after every packet (libav) or sample buffer (AVFoundation). No playback queue is involved, but the scan
  and playback share the disk, so §9.5 checks playback while a scan runs.
- **Progress** = the latest decoded timestamp ÷ the longest track's duration, published to the main thread at most
  10 times a second. It shows as a bar with a percentage and a Cancel button.
- **Cancel** stops reading at once, frees everything, caches nothing and returns the section to its Scan Audio state.
  A partial result is never shown or stored.
- **Lifetime.** A scan belongs to the window's file. Opening another file in that window, a reload by
  `SourceFileWatcher`, or closing the window cancels it. Two windows on the same file share one scan (keyed by
  fingerprint), and both show its progress.
- **Errors.** A file that fails to open or read mid-scan gives "Couldn't finish the scan" with the reason in plain words
  (the `OpenFailure` wording where it applies). Nothing is cached.
- **Logging.** One line per scan: route, track and channel counts, seconds taken, outcome. **No file name, path or
  fingerprint** (`docs/PRIVACY_AUDIT.md`).

## 7. The cache

Following `MarkerThumbnailCache` (`Packages/ManifoldCore/Sources/Markers/MarkerThumbnailCache.swift:1-24`):

```
~/Library/Caches/com.graviton.manifold/AudioStats/v<version>/<fingerprint>.json
```

- **Key:** `FileFingerprint.compute` (`Sources/Markers/FileFingerprint.swift`): SHA-256 of size + first and last 4 MB. A
  rename, move or copy keeps the stats. A re-render does not. Known limit, shared with markers: an in-place edit in the
  middle of a file that keeps its size and both ends would show stale stats. "Scan Again" (§8) is the way out.
- **Version in the path**, bumped whenever a number could change (decoder, definition, threshold). Other versions'
  folders are purged at launch, as `MarkerThumbnailer` does (`App/Markers/MarkerThumbnailer.swift:71`).
- **Contents:** the numbers, the track and channel counts, the scanner version, the route, the date. No file name or
  path. Written atomically, and only for a complete scan.
- It is a cache: macOS may purge it, and a missing file only means the button shows again.
- **Not gated by "Remember markers between sessions"**. It is not marker data. Decided (Q4).
- `PRIVACY_AUDIT.md` § Files and caches gets an entry (it currently states there is no other cache).

## 8. The UI

The Inspector already has an **Audio** section listing each track (`App/InspectorPanel.swift:255-282`, `AudioTrackRow`
`:530`). The stats go **into that section**, not a second one, so each track's measurements sit under its own row.

```
AUDIO (2)                               [Scan Audio]
Track 1                    Linear PCM · Stereo
                        48 kHz · 24-bit · 2.3 Mb/s
   L    Present    Peak −18.1   RMS −21.1
   R    Silent     Peak −∞
Track 2                    Linear PCM · Mono
   Ch 1 Present    Peak  −0.2   RMS −14.6
Scanned 4 Dec 12:41 · Silent = peak below −90 dBFS   [Scan Again]
```

- **Before a scan:** a **Scan Audio** button in the section header. Nothing else changes.
- **During:** the button becomes a thin progress bar, "Scanning… 42%", and **Cancel**.
- **After:** a channel line under each track row. A single-channel track gets one line. The footer states the silence
  rule in words, every time, with **Scan Again**. Help text on Peak and RMS gives the §2 definitions in one line each.
- **A track that can't be measured:** "Can't measure: no decoder for …" in orange, as the existing caveats are.
- Monospaced numbers, one decimal, a real minus sign, right-aligned so columns line up. No threshold colors
  (out of scope). Present and Silent differ only in opacity, as Flip's do.
- **Live streams:** the button is not shown. The section is unchanged.
- **Audio-only files:** the same section, under the audio-only rows (`InspectorPanel.swift:228`).

**Height (needs a decision, Q3).** The Inspector is a fixed 280-pt panel with **no ScrollView**
(`InspectorPanel.swift:197`). A 16-track MXF already lists 16 track rows. Stats add 16 lines and can run past the
bottom of a small window. Proposed: wrap the panel's content in a `ScrollView` capped at the window's height. That
touches the whole Inspector, so it gets its own commit, before the stats. The alternative is to show stats for the
monitored track only. That fails the "per track" scope.

## 9. Verification

### 9.1 Reference

The reference is the FFmpeg on PATH, `/opt/homebrew/bin/ffmpeg` (8.1.1, Martin Riedl build; there is no `ffprobe`
beside it), one run per track:

```
ffmpeg -hide_banner -nostats -i <file> -map 0:a:<n> \
  -af aformat=sample_fmts=dblp,astats=measure_perchannel=Peak_level+RMS_level:measure_overall=none \
  -f null -
```

`aformat=dblp` pins astats to double precision. Measured today, it changed nothing (a −118 dBFS 24-bit tone read
−117.65 / −120.88 dB either way: astats receives the decoder's own format and the null muxer's s16 conversion comes
after it). It is pinned so the reference can never silently become 16-bit, which would put its floor at the
silence threshold. Results are matched by **channel number**: astats prints `Channel: n` before each block.
Positional parsing is what reversed Flip's channels (`electron/ffmpeg.js:664-676`).

### 9.2 Fixtures

The existing `~/Code/Manifold/fixtures/audio/` (17 files: WAV mono, stereo, 5.1, 7.1 at 44.1/48/96 kHz; AIFF; BWF; MP3;
AAC; M4A; PCM `.mov`) covers the AVFoundation route. **There is no multichannel MXF fixture anywhere**. So new ones are
generated, synthetic, into `~/Code/Manifold/fixtures/audio-stats/`, with a README of the exact commands, as
`fixtures/chapters/README.txt` does. The generator is checked in at `scripts/audio-stats/generate.sh`. Generation of the
two MXF layouts was tried today in the scratchpad and works with this ffmpeg (16 mono `pcm_s24le` streams, and one 8-channel stream).

| # | File | Route | Tests |
|---|---|---|---|
| S1 | MXF, DNxHR LB small, **1 mono** track | libav | the "mono" end |
| S2 | MXF, **16 mono** tracks, each a different level: −0.1, −6, −18, −30, −60, −89 (Present), −91 (Silent), −120 (Silent), all-zero, a full-scale square (both rails, peak exactly 0.0), a lone −20 dBFS click in zeros | libav | per-track attribution, the threshold on both sides, −∞ |
| S3 | MXF, **one 8-channel** track, channels at distinct levels, two silent | libav | per-channel attribution inside a track |
| S4 | MXF, 4 stereo tracks | libav | mixed tracks |
| S5 | DNxHR `.mov`, 2 tracks, PCM | libav (via `requiresLibavDecode`) | the `.mov` libav route |
| S6 | ProRes `.mov`, 16-bit PCM with ±1 and ±2 LSB dither channels | AVFoundation | the 16-bit dither statement in §2 |
| S7 | H.264 `.mp4`, AAC 5.1 | AVFoundation | lossy, multichannel |
| S8 | float WAV peaking at +3 dBFS | AVFoundation | no clipping, `+` sign |
| S9 | a 20 ms file | both | shorter than one buffer |
| S10 | an MXF with one `pcm_s32be` or 302M track beside PCM tracks, if this ffmpeg can write one | libav | "Can't measure" on one track, the others measured |

Signals are `sine`, `anoisesrc` and `aevalsrc` (exact values, e.g. the click and the square), so every expected
number is also known in closed form.

### 9.3 Tests and tolerances

`AudioStatsTests` runs each reader on every fixture, runs the §9.1 command on the same file, and compares every channel:

| Case | Peak | RMS | Silent/Present | −∞ |
|---|---|---|---|---|
| PCM (any route), same samples both sides | ±0.01 dB | ±0.01 dB | must match | must match |
| AAC via vendored libav (same FFmpeg 8.1.1 decoder as the reference, `ThirdParty/ffmpeg/README.md:24`) | ±0.01 dB | ±0.01 dB | must match | — |
| AAC, MP3 and AC-3 via AVFoundation (Apple's decoder vs FFmpeg's) | **±0.01 dB** (measured worst 0.0036; was proposed ±0.5) | **±0.025 dB** (measured worst 0.0116; was proposed ±0.1) | must match | — |

- The lossy tolerances are **measured first** (S0, §11) over every lossy fixture. Each is set at about twice the
  largest difference seen, and the measured differences are written here. A tolerance is never widened to pass a
  failing test without a written reason.
- Also unit-tested in `AudioStats`: the closed-form values (full-scale square → 0.0 dBFS peak and RMS, sine → −3.01 RMS,
  zeros → −∞), the threshold at −90.0 exactly (−89.99 Present, −90.01 Silent), the integer scaling of each width, and
  the cache (write, read, version purge, refuse a partial).
- **ffmpeg missing → the comparison tests FAIL with a message naming the path, they do not skip.** A skipped check would
  read as a pass. Fixtures missing → skip with a printed reason, as `StillImageInfoTests` does (`:166`), because
  fixtures live outside the repo.
- The ffmpeg version found is printed at the top of every run.

### 9.4 Real files

Read-only, in place: at least one real multichannel MXF and one camera `.mov` from `/Volumes/DCCOLOR/TEST FLIP`,
compared with §9.1 by a script into the scratchpad. The numbers go in §13 with the file named by its tags, not its
name. Where the volume has no multichannel MXF, UNKNOWN is recorded, not inferred.

### 9.5 In the app

Attended, with Robbie told before each launch (CLAUDE.md test environment): guard, launch by binary, open S2, Scan, check
the numbers against §9.1, Cancel at about 50%, Scan again, close, reopen and see the stats from the cache with no scan.
Then scan a long ProRes MXF while it plays, and compare the playback counters with an unscanned run (no new drops). A
screenshot of the window only, by window ID, deleted once described.

## 10. Docs

- **Manual:** there is no Inspector chapter. The Inspector is a subsection of *Opening files*
  (`docs/manual/02-opening-files.md:57`). A new subsection, **"Measure a file's audio"**, goes after it, at line 73:
  what Scan Audio does, the three values, the silence rule in words, that it covers the whole file, that results
  are remembered, live streams excluded. One screenshot, added to `SCREENSHOTS.md`. Placement decided (Q5). It also states the difference from Flip's silence rule (Q1).
- **`ROADMAP_IDEAS.md`:** a new entry, "Audio stats: loudness, thresholds and report export". Status idea, Version 1.1.
  It lists integrated LUFS (BS.1770 / EBU R128), true peak, loudness range, threshold coloring, and a report export
  (CSV/PDF).
- **`PRIVACY_AUDIT.md`:** the cache (§7). **`release-notes/next.md`:** one entry. **Manual PDF** regenerated with the
  release.

## 11. Stages and the cut line

Each stage is a commit or a few. Each is runnable and verified before the next.

| Stage | Done by | Contents | Done when |
|---|---|---|---|
| S0 | Fri 4 Dec | fixtures and generator, reference script, measured lossy differences → tolerances in §9.3 | reference numbers for every fixture recorded |
| S1 | Sat 5 Dec | `AudioStats` + both readers + `AudioStatsTests` | `swift test` green on every fixture |
| S2 | Mon 7 Dec | Inspector ScrollView (if Q3 yes), the model, the section, progress, cancel, the cache | §9.5 first half passes |
| S3 | Tue 8 Dec | real files (§9.4), playback-while-scanning (§9.5), manual, roadmap, privacy audit, release note | everything in §9 recorded |
| — | **Wed 9 Dec** | **cut line** | |

**Cut rule.** Robbie decides on the 9th. If S1 is green but S2 or S3 isn't, the feature stays out of 0.9.7. The tests and
targets can still land, unlinked by the app, and the UI moves to 1.1. Nothing half-built is reachable in the shipped
app.

## 12. Decisions (Robbie, 2026-12-04: approved as proposed)

| # | Question | Decided |
|---|---|---|
| Q1 | Silent = **peak** below −90 dBFS (as in the brief), or Flip's **RMS** at or below −90? | Peak. Flip could adopt it later. Recorded as a known difference meanwhile. |
| Q2 | Label the RMS value "RMS" or Flip's "Avg"? | "RMS", since "Avg" invites reading it as loudness. |
| Q3 | Make the Inspector scroll (its own commit, before the stats)? | Yes. Without it a 16-track MXF's stats can run off a small window. |
| Q4 | Keep the cache independent of "Remember markers between sessions" and "Delete All Stored Markers…"? | Independent. It holds numbers only. |
| Q5 | The manual's section goes in *Opening files* after "See details about a file" (there is no Inspector chapter)? | Yes |
| Q6 | Silent channels show their peak, dimmed (§3.3), instead of hiding it as Flip does? | Show it |

## 13. Results

### S0 (2026-12-04): fixtures and reference

`scripts/audio-stats/generate.sh` wrote S1–S10 (S9 as a `.wav` and an `.mxf`) into
`~/Code/Manifold/fixtures/audio-stats/` (outside the repo, like every fixture; `README.txt` there has the ffmpeg version
and every command). `scripts/audio-stats/reference.py` is §9.1: one astats run per track, channels matched by number.
Reference numbers, peak / RMS dBFS, `/opt/homebrew/bin/ffmpeg` 8.1.1:

| Fixture | Track: channels |
|---|---|
| S1 | 1: −12.000 / −15.010 |
| S2 | 1 −0.100/−3.110 · 2 −6.000/−9.010 · 3 −18.000/−21.010 · 4 −30.000/−33.010 · 5 −60.000/−63.010 · 6 **−88.989**/−92.011 · 7 **−90.979**/−94.009 · 8 −119.389/−122.834 · 9 −∞/−∞ · 10 0.000/−0.000 · 11 −20.000/−71.584 · 12 −6.021/−10.793 · 13 −21.284/−34.155 · 14 −40.000/−43.010 · 15 −12.041/−12.041 · 16 −3.000/−6.010 |
| S3 | 1: −6.000/−9.010, −12.000/−15.010, −∞/−∞, −24.000/−27.010, −90.979/−94.009, −36.000/−39.010, −6.021/−57.604, −1.000/−4.010 |
| S4 | 1: −10.000/−13.010, −20.000/−23.010 · 2: −∞/−∞, −30.000/−33.010 · 3: −50.000/−53.010, −∞/−∞ · 4: −90.979/−94.009, −79.999/−83.009 |
| S5 | 1 (s24): −6.000/−9.010, −18.000/−21.010 · 2 (s16): −23.998/−27.010 · 3 (AAC): −10.237/−15.022, −19.270/−23.026 |
| S6 | 1 (s16): −90.309/−90.309, −84.288/−84.288, −19.999/−23.010 |
| S7 | 1 (AAC 5.1): −5.810/−9.030, −11.772/−15.026, −12.253/−21.014, −23.938/−27.028, −∞/−∞, −29.633/−33.029 |
| S8 | 1 (f32): **+3.000**/−0.010, −6.000/−9.010 |
| S9 `.wav` | 1: −6.000/−9.010, −12.000/−15.010 |
| S9 `.mxf` | 1: −6.000/**−12.021**, −12.000/**−18.021** |
| S10 | 1 (s24): −6.000/−9.010, −12.000/−15.010 · 2 (AC-3): −9.981/−13.014, −19.982/−23.014 · 3 (s32be): −18.000/−21.010 |

Findings:

- **The threshold fixtures land on both sides as intended:** S2 track 6 (−88.989) is Present, track 7 (−90.979) Silent;
  S6's ±1 LSB channel reads −90.309 (Silent) and ±2 LSB −84.288 (Present), the §2 statements exactly.
- **An MXF pads its audio to a whole video frame.** S9's MXF decodes as 40 ms (one 25 fps frame): the 20 ms tone plus
  20 ms of zeros, so its RMS is 3.01 dB below the WAV's. That is the file's content, and both FFmpeg and the vendored
  libav read it. The scanner must report it, not trim it.
- **AAC overshoots at the onset.** Peaks read up to 5.7 dB over the tone's level (S7 C: −12.25 against a −18 tone) while
  RMS stays within 0.03 dB. Peak on lossy audio is the decoder's output, so it is compared decoder to decoder, never
  with the tone's level.
- S10's AC-3 and `pcm_s32be` tracks have reference numbers because Homebrew's FFmpeg decodes them. The vendored libav
  does not, so the test expects "Can't measure" on those two and the numbers on track 1.
- The Apple-decoder (AVFoundation) tolerance for AAC is measured in S1 from the reader itself, not estimated here.

### S1 (2026-12-04): readers and tests

Targets `AudioStats` (accumulator, model, words, cache), `AudioStatsRead` (both readers, `ChannelLabels`) and
`AudioStatsTests` (22 tests). `swift test`: all 42 bundles pass. Every channel of every fixture in `fixtures/audio-stats`
and `fixtures/audio` was compared with astats, matched by channel name (§4):

| Route, class | Worst \|Δ\| peak | Worst \|Δ\| RMS |
|---|---|---|
| libav, PCM | 0.0000 dB | 0.0000 dB |
| libav, AAC | 0.0000 dB | 0.0000 dB |
| AVFoundation, PCM | 0.0000 dB | 0.0000 dB |
| AVFoundation, AAC | 0.0034 dB | 0.0116 dB |
| AVFoundation, MP3 | 0.0036 dB | 0.0001 dB |
| AVFoundation, AC-3 | 0.0008 dB | 0.0039 dB |

Findings:

- **Channel order differs by decoder, and positional labels would have been wrong.** The first AVFoundation run failed on
  S7 by up to 12 dB per channel, with every number present but in another order: Apple decodes AAC 5.1 as
  C L R Ls Rs LFE. Hence `ChannelNaming` and matching by name; `testAVFoundationNamesAACFiveOneInDecodeOrder` pins it.
- **Apple names WAVE's back pair two ways.** Its reader labels a WAVE 5.1's back pair Rear Surround (33/34) unless asked
  for the track's declared layout (Left/Right Surround, 5/6). In a WAVE 7.1 it uses both: 33/34 for back, 5/6 for side.
  The reader asks for the declared layout, so the stats and the track row use one set of names.
- **An MXF names no channels.** libav reports every channel as AV_CHAN_NONE. The reference's names there are the FFmpeg
  CLI's guess, so the reader records none, and channels are matched by position, which the test allows only for PCM.
- **The vendored libav and the reference's FFmpeg agree to the last digit, AAC included,** as expected from the same
  8.1.1 source. S10's AC-3 and `pcm_s32be` tracks are "Can't measure" on libav (no decoder), and measured by Apple's.

### S2 (2026-12-04): the model, the cache and the Inspector

- `App/Inspector/AudioStatsModel.swift`: the per-window model (follows `engine.$currentURL` as MarkerModel does; files
  only; fingerprint and cache read off the main thread) and `AudioStatsScans`, one scan per fingerprint shared by every
  window, ten progress updates a second at most, cache written only for a finished scan, one log line with counts only.
- `FrameEngine.readsThroughLibav`: the engine's own route, read when Scan is pressed. No second routing rule.
- `App/InspectorPanel.swift`: Scan Audio / progress / Cancel in the Audio header; a line per channel under each track
  row (name from `ChannelNaming` through `AudioChannelLayoutBridge`, Present/Silent, Peak, RMS; Silent dims its peak and
  drops RMS, Q6); the footer with the date, the silence rule and Scan Again; "Can't measure" and decode-error lines in
  orange; a track-count mismatch shown, never lined up. Each piece observes the model alone, as the Chapters row does.
- `project.yml` links `AudioStats` and `AudioStatsRead`. Profile build succeeds.
- The in-app check first did not run: `manifold-proc.sh guard` found `/Applications/Manifold.app` running (PID 40231) at
  13:12, so nothing was launched. Robbie quit it.

**In-app check (§9.5 first half), 13:13–13:17, Profile build 0.9.6 (29) from this tree, PID 85265, launched by binary
after a passing guard, driven by accessibility only, quit by PID; guard passed after.** Licensed, no keychain prompt, no
update alert.

| Check | Result |
|---|---|
| Inspector scroll (ebd77ff) | S2's 16 tracks with the scopes open: the panel stops at the picture's edge and scrolls (one window screenshot, deleted) |
| S2, 16 mono tracks | every track matches §13 S0 at 0.1 dB: −89.0 Present, −91.0 Silent, −119.4 and −∞ Silent with peak dimmed and no RMS, square 0.0 / 0.0; 0.01 s |
| Progress | shown in the header (20 %, 49 %, 74 % read on a cold 16 GB MXF) |
| Cancel | at 33 % on cold `decl_51F_single.mxf`: back to Scan Audio, no lines shown, "scan canceled after 2.19 s", nothing cached (3 entries before, 3 after) |
| Cache on reopen | S2 opened again in a new window: results at once, dated 1:13 PM, no new scan or log line |
| Channel names, AAC 5.1 (S7, AVFoundation) | C L R Ls Rs LFE, C first, its numbers C's (−12.3 / −21.0 = FFmpeg FC) |
| Channel names, MXF 5.1 | `decl_51_single.mxf` L R C LFE Ls Rs ("5.1 SMPTE"); `decl_51F_single.mxf` L C R Ls Rs LFE ("5.1 Film"), the same samples relabeled by its declaration |
| Log | counts, route, seconds, outcome; no line in the app's log named a path |

Speeds: the libav route reads the whole file (16 GB MXF cold in 6.2 s, warm in 0.11 s); AVFoundation reads only the
audio samples (7.5 GB ProRes `.mov` with 8 mono tracks cold in 0.86 s). On these volumes a scan is seconds, so Cancel
had to be tested on a cold file.

**Real files against astats (§9.4), read-only in place, `/Volumes/DCCOLOR/TEST FLIP`:** `decl_51_single.mxf`
(DNxHR HQX, one 5.1(side) pcm_s24le track) and `decl_51F_single.mxf` (custom layout FL+FC+FR+SL+SR+LFE) match the app
channel for channel at 0.1 dB, by name; `8 MONO ProRes.mov`: astats −∞ on all 8 tracks. No multichannel MXF with
several tracks was looked for on the volume yet: UNKNOWN. `reference.py` now also names a custom layout's channels.

Not checked in the app: two windows sharing one running scan, and a window closing mid-scan (§6). Both need a scan long
enough to act during, which these volumes don't give except on a cold file. The playback-while-scanning check (§9.5
second half) is S3.
