# OBS test profiles

What each OBS profile on the test Mac sends. Read 2026-10-09 ~21:50 and **re-verified ~22:00, after
Robbie's changes**, read-only, from
`~/Library/Application Support/obs-studio/basic/profiles/*/` (`basic.ini`, `streamEncoder.json`,
`recordEncoder.json`, and only the service type from `service.json`). The effective values are
cross-checked against OBS's own logs (`…/obs-studio/logs/`) wherever a session logged them. OBS 32.2.2.

**No server URLs, stream keys, bearer tokens or passphrases appear here. Keep it that way.** A
destination is described by what it is, never by its address.

## The rule

**Never modify a tested profile for an experiment. Duplicate it** (Profile ▸ Duplicate), give the copy a
name that says what it is for, and add a row here before the first session that uses it. A profile
changed for one test and not changed back makes every later session on it measure something else.
This happened on 2026-10-09: the HEVC-to-Cloudflare attempt was made in *SRT Cloudflare* itself, and
that profile was left on Apple VT HEVC.

**Before an attended OBS session:** check the profile against its row here, and after the session
compare OBS's log for that stream (encoder block, `format:`, `YUV mode:`, audio block) with the row.
Record any difference in the session's findings.

## Profiles

Shared by every profile below unless stated otherwise:
- Canvas and output: **1920×1080, 23.976 (24000/1001)**.
- Video color: **NV12 / Rec. 709 / Limited ("Partial")**, except HEVC SRT, HEVC SRT 422 and the two WHIP Cloudflare HEVC profiles. SDR white level 300 and HDR
  nominal peak 1000 are stored, but unused at Rec. 709.
- Audio: **48 kHz stereo**.
- Output mode: Advanced.

| Profile | Purpose | Service / output | Video encoder and settings | Color (format / space / range) | FPS | Audio encoder, bitrate, rate | Scene for tests |
|---|---|---|---|---|---|---|---|
| **SRT Local** | The local SRT path. Manifold's "Local SRT" bookmark dials OBS; the saved-advance sessions (§6.10, 0b-2a and v2) | Custom; SRT **listener** on all interfaces, passphrase set | Apple VT H.264 Hardware; CBR **6000**; keyframe **1 s**; profile **Main**; **B-frames off** | NV12 / 709 / Limited | 23.976 | CoreAudio AAC, **320** kb/s, 48 kHz stereo | SYNC |
| **SRT Local 2** | SRT publish to the local MediaMTX (§6.9 OBS color re-check) | Custom; SRT **caller** to local MediaMTX (`publish` stream id) | Apple VT H.264 Hardware; CBR **6000**; keyframe **1 s**; **Main**; **B-frames off** | NV12 / 709 / Limited | 23.976 | CoreAudio AAC, **320**, 48 kHz | SYNC |
| **SRT Local 2 24**, **25**, **29.97**, **59.94** (four profiles) | Repeats and skips on SDI at each rate. Created 2026-12-29 00:27 as copies of *SRT Local 2*, whose settings are unchanged (OBS itself added an empty `[Hotkeys]` entry to its `basic.ini` when it was selected) | Same as *SRT Local 2*: `service.json` byte-identical (the same path, so never stream two at once) | Same as *SRT Local 2*: `streamEncoder.json` byte-identical | NV12 / 709 / Limited | As named: 24, 25, 30000/1001, 60000/1001 (OBS's fractional setting) | CoreAudio AAC, **320**, 48 kHz | Collection **TEST**, scene *Scene*: one media source, a clip with a number on every picture |
| **SRT Cloudflare** | Cloudflare Stream Live over SRT. **Unified with the others from 2026-10-09** (below) | Custom; SRT **caller** to Cloudflare, passphrase set | **Apple VT H.264 Hardware; keyframe 1 s; Main; B-frames off** (verified ~22:00). Rate control and bitrate **not stored**, so OBS's defaults apply: CBR, and 6000 by the evidence below. ⚠️ Flag 2 | NV12 / 709 / Limited | 23.976 | CoreAudio AAC, **160**, 48 kHz | SYNC |
| **HEVC SRT** | HDR over SRT: Stage 6 and any HDR session. Created 2026-10-09 21:53 | Custom; SRT **caller** to local MediaMTX, `publish` stream id (**the same path as SRT Local 2**: never stream both at once) | **Apple VT HEVC Hardware; Main 10; bitrate 10000** (was 12000 until 2026-10-11, below; rate control not stored: CBR by default); keyframe **1 s**; **B-frames off** | **P010 / Rec. 2100 (PQ) / Limited**; SDR white **203**, HDR peak **1000** | 23.976 | CoreAudio AAC, **320**, 48 kHz | SYNC |
| **HEVC SRT 422** | §6.10 Stage 3b **S5** (the OBS 4:2:2 customer pass). Created 2026-10-11 17:01:50 as a duplicate of HEVC SRT; added here 2026-10-11 ~17:40, before its first session | Custom; SRT **caller** to local MediaMTX, `publish` stream id: `service.json` **byte-identical to HEVC SRT's** (the same path as HEVC SRT and SRT Local 2: never stream two at once) | **Apple VT HEVC Hardware; profile `main42210` (Main 4:2:2 10); bitrate 10000** (rate control not stored: CBR by default); keyframe **1 s**; **B-frames off** | **P216 / Rec. 2100 (PQ) / Limited**; SDR white **203**, HDR peak **1000** | 23.976 | CoreAudio AAC, **320**, 48 kHz | SYNC; **HDR wedge**; **Lines 422** (below) |
| **WHIP Cloudflare** | Cloudflare over WHIP (WHEP tests) | WHIP to Cloudflare | Apple VT H.264 Hardware; keyframe **1 s**; Main; **B-frames off**; bitrate not stored (logged **CBR 6000** on 2026-10-06) | NV12 / 709 / Limited | 23.976 | **FFmpeg Opus, 256**, 48 kHz | SYNC |
| **MediaMTX Local** | WHIP to the local MediaMTX (WHEP tests) | WHIP to local MediaMTX | **Apple VT H.264 Hardware**; keyframe **1 s**; Main; **B-frames off**; bitrate not stored. ⚠️ Flag 3 | NV12 / 709 / Limited | 23.976 | **FFmpeg Opus, 160**, 48 kHz | SYNC |
| **MediaMTX Local 24**, **25**, **29.97**, **59.94** (four profiles) | Repeats and skips on SDI at each rate. Created 2026-12-29 00:27 as copies of *MediaMTX Local*, which stays as it was | Same as *MediaMTX Local*: `service.json` byte-identical (the same path, so never stream two at once) | Same as *MediaMTX Local*: `streamEncoder.json` byte-identical | NV12 / 709 / Limited | As named: 24, 25, 30000/1001, 60000/1001 (OBS's fractional setting) | **FFmpeg Opus, 160**, 48 kHz | Collection **TEST**, scene *Scene*: one media source, a clip with a number on every picture |
| **WHIP Cloudflare HEVC** | HEVC over WHEP, Stage 0 probe (`docs/HEVC_WHEP_PLAN.md`). **The first probe (2026-12-21 00:04, in the OBS stream started 2026-12-20 23:55:00) ran on these settings while they were in WHIP Cloudflare itself**; this copy was made 2026-12-21 00:17 to hold them | WHIP to Cloudflare (a separate live input from WHIP Cloudflare: UNKNOWN, `service.json` not read) | **Apple VT HEVC Hardware; `main10`; B-frames off; keyframe 1 s** (`keyint_sec 1` stored **2026-12-21 00:47:51**; before that it was not stored, and every stream on these settings logged OBS's default **keyint 2 s**, CBR 6000: 2026-12-20 23:47 and 23:55, **the 23:55 stream, which carried the first probe at 00:04, included**); bitrate not stored | **P010 / 709 / Limited** | 23.976 | **FFmpeg Opus, 256**, 48 kHz | SYNC |
| **WHIP Cloudflare HEVC PQ** | HEVC over WHEP, Stage 0 Run B: HDR (PQ) over WHEP. Created 2026-12-21 00:18 | WHIP to Cloudflare (as WHIP Cloudflare HEVC) | **Apple VT HEVC Hardware; `main10`; B-frames off; keyframe 1 s** (`keyint_sec 1` stored 2026-12-21 00:31; logged keyint 1 s, CBR 6000 at 00:37:51, Run B); bitrate not stored | **P010 / Rec. 2100 (PQ) / Limited**; SDR white **300**, HDR peak **1000** (OBS defaults; HEVC SRT uses 203) | 23.976 | **FFmpeg Opus, 256**, 48 kHz | SYNC |
| **NDI Bars (P2)** | §6.10 Stage 3b S1, P2: NDI chroma siting (attended 2026-10-10 21:44–21:47). **Sends NDI, not a stream.** Added 2026-10-10 after the session; verified ~22:10 (below) | **Nothing streamed:** the WHIP service it inherited (type `whip_custom`) was not started. The test path is DistroAV's **NDI Main Output "OBS PGM"**, which is global to OBS (`user.ini [NDIPlugin]`), not part of the profile | Inherited, unused: Apple VT H.264 Hardware; keyframe 1 s; Main; B-frames off; bitrate not stored | NV12 / 709 / Limited (the NDI output's own conversion is not established; Manifold received UYVY, 4:2:2) | 23.976 | Inherited, unused: FFmpeg Opus 256 | **Bars** (one Image source "Image": `build/chroma-fixtures/p2-bars.png`) |
| **Recorder** | The Audio Hijack / device-measurement recorder instance (CLAUDE.md, *Test environment*; AV_SYNC_FINDINGS.md §1.2) | **Simple** mode, recording only | x264 veryfast, 6000 (Simple mode, recording quality "same as stream"), output **1280×720** | NV12 / 709 / Limited | 23.976 (⚠️ the profile file reads **60**, `FPSCommon=60`, read 2026-11-02; §1.2 requires 60. This cell is stale or the file was changed: UNKNOWN which) | AAC 160, 48 kHz | **AV Capture** (collection "AV Capture") |

**Scenes.** Every streaming profile uses the scene collection **"Untitled"**.
- **SYNC**, the scene of every attended session in §6.10, holds one media source, "Media": the bundled
  `manifold-sync-23.976p-h264.mov`, looping.
  **It held real footage (a UHD 23.976 clip scaled to fit the canvas) from 2026-12-20 23:54 to 2026-12-24 19:08**, by OBS's
  logs. Every live session in between sent that footage, not the sync clip: the HEVC over WHEP Stage 0 probes
  (2026-12-20 23:55 and 2026-12-21) and the Stage 2 runs of 2026-12-24. The flash-and-beep clip is back from 2026-12-24
  19:08:32, before HEVC over WHEP Stage 3's Run C; real footage went back in at 19:24:01, during Run A,
  and an HDR (PQ) clip at 19:35:46, for Run B. The scene's name does not say what it holds: check the "Media" input in
  OBS's log for each session.
- In the same collection, **BLIPS_NOISE** has a source "BEEPS" pointing at `manifold-sync-23.976p.mp4`,
  which no longer exists. OBS logs `Failed to open media` for it at every launch. It is not in SYNC.

**Scene collection "Manifold Demo": PLANNED, not yet created** (added 2026-12-06, before first use, for the guide
screenshots: `docs/manual/SHOT_PLAN.md` § 9). Not a test path, and no measurement is taken with it.

| Collection | Made from | Scene and source | Used with | Restore after |
|---|---|---|---|---|
| **Manifold Demo** | Scene Collection ▸ Duplicate of "Untitled". "Untitled" and its SYNC scene are not changed | One scene with the media source "Media": `/Users/Shared/Manifold Demo/` + the bundled 23.976 sync clip (saved from A/V ▸ Save Sync Clip…), **Loop** and **Restart playback when source becomes active** on | Profile **SRT Local**, unchanged; NDI Main Output renamed **Manifold Demo** for the NDI shots | Switch back to "Untitled"; NDI Main Output back to **OBS PGM** |

When it is made, check it against this row, replace PLANNED with the date it was made, and record any difference.

**Two recording settings that are not test paths.** SRT Local and SRT Local 2 record with Apple VT HEVC
(`main42210`, 7000). WHIP and MediaMTX Local have a Simple-mode Opus fallback. Neither is used by any test.

**Evidence for the defaults.** No VT profile stores a rate-control mode, and every VT session in the logs
shows `rate_control: CBR`. WHIP Cloudflare stored no bitrate and logged `bitrate: 6000 (kbps)` on
2026-10-06. Confirm both in the encoder block of the first log of any session that relies on them.

## Flags: differences from what the §6.10 sessions used

1. **SRT Cloudflare is not what any §6.10 Cloudflare session sent, by decision.** Every Cloudflare SRT session up to
   2026-10-08 (§6.10 Stage 0 item 6; 0b-2a; 0b-2b) streamed with **x264 veryfast, CBR 6000, keyframe 1 s,
   no x264 options**. That is x264's default of **3 B-frames with a pyramid**. Manifold received H.264
   **High**, reordering up to **208 ms** (Cloudflare's output, measured: pts − dts takes 0 / 41 / 83 / 125
   / 166 / 208 ms, B-slices present, `max_num_reorder_frames` 2). On 2026-10-09 the profile was used for
   the HEVC attempt (Apple VT HEVC Main 10, P010, Rec. 2100 PQ) and left on Apple VT HEVC. It now reads
   Apple VT **H.264**, Main, B-frames off, keyframe 1 s: the change of plan below, **verified ~22:00**. No
   HEVC remains in it.
2. **SRT Cloudflare does not store its bitrate.** The plan says CBR 6000. Today that relies on OBS's
   default (above). To make it explicit and match SRT Local, set Bitrate 6000 in Settings ▸ Output ▸
   Streaming, then check the first session's log.
3. **MediaMTX Local changed encoder.** Its last logged stream (2026-10-06 19:49, WHIP to MediaMTX) used
   **x264 veryfast, CBR 6000** with Opus 160. Its encoder settings were rewritten on 2026-10-09 21:10, and
   it now reads Apple VT H.264, Main, B-frames off. No §6.10 session used it (§6.10's WHEP runs published
   with ffmpeg), but WHEP figures in `AUDIO_RESAMPLER_DESIGN.md` §18–§19 taken with this profile were
   x264.
4. **SRT Local, SRT Local 2, WHIP Cloudflare and Recorder match their logged sessions** (re-verified
   ~22:00). Their encoder
   settings files are unchanged since 2026-09-25, 2026-10-07, 2026-09-27 and 2026-10-06. Past slip, now
   gone: SRT Local 2 was left at P010 / Rec. 2100 PQ after the §6.9 re-check (2026-10-07 12:50) until
   2026-10-08 18:21, when OBS refused to start it with the H.264 encoder and it was set back. No session
   streamed with it in that state.

## HEVC over WHEP probe: WHIP Cloudflare edited in place, then split (2026-12-20 → 12-21)

**Keyframe intervals as OBS actually logged them** (all 10 retained logs, 2026-12-01 → 12-21; older ones are rotated out):
WHIP Cloudflare sent **1 s** H.264 Main on 2026-12-09 16:37, then **2 s** on every stream from 2026-12-20 23:36 to
2026-12-21 00:23 (the in-place edit left no `keyint_sec`, and OBS's VT default is 2 s), then 1 s again from 00:36. SRT
Local sent 1 s on 2026-12-09 (profile inferred: OBS logs no startup profile; its last switch was to SRT Local). No other
profile streamed in the retained logs.

**The rule was broken again, the same way as on 2026-10-09.** The first HEVC-over-WHEP probe (2026-12-21 00:04, in the OBS stream started 2026-12-20 23:55,
`docs/HEVC_WHEP_PLAN.md` §2) ran on **WHIP Cloudflare** switched in place to Apple VT HEVC `main10`, P010, 709, Limited.
On 2026-12-21 Robbie duplicated those settings as **WHIP Cloudflare HEVC** and **WHIP Cloudflare HEVC PQ** (rows above)
and set WHIP Cloudflare back. Read-only at ~00:25 (`basic.ini`, `streamEncoder.json`, `recordEncoder.json`; no
`service.json`):

| Profile | Files saved | Against its row |
|---|---|---|
| **WHIP Cloudflare** | `basic.ini` 00:19:55, `streamEncoder.json` 00:19:29, then **00:24:10** (12-21) | At 00:19 it held only `{"bframes":false}`, and the restored profile streamed **H.264 High, keyint 2 s** (OBS log 00:22:16, 00:23:03: OBS's defaults). Robbie set Main and 1 s at 00:24: `{"bframes":false,"profile":"main","keyint_sec":1}`, logged **Main, keyint 1 s, CBR 6000** at 00:36:11 (Run A). **Matches its row again from 00:24.** |
| **WHIP Cloudflare HEVC** | 00:17:46–00:20:20 | Differs from WHIP Cloudflare only in name, encoder (`ave.hevc`), `ColorFormat=P010` and `FFExtension=mp4` (unused). Its `streamEncoder.json.bak` reads `main42210`: the profile was set to `main10` at its last save. ⚠️ **Keyframe interval not stored** (read again 00:40): it streamed at OBS's 2 s, unlike its two siblings. **2026-12-21 00:47:51: `keyint_sec 1` stored** (`{"bframes":false,"profile":"main10","keyint_sec":1}`), re-read and matching. Robbie corrected a misspelling in its name (2026-12-21); OBS renamed its folder too (`WHIP_Cloudflare_HEVC`, files resaved 00:50:51, settings unchanged). |
| **WHIP Cloudflare HEVC PQ** | 00:18:23–00:20:09; `streamEncoder.json` 00:31:44 | Differs from WHIP Cloudflare HEVC in name, `ColorSpace=2100PQ` and `keyint_sec 1` (set 00:31). SDR white 300 / peak 1000. Run B's log block matched its row. |
| **HEVC SRT** | `basic.ini` **2026-12-20 23:34:27**; `streamEncoder.json` 2026-10-11 | **Match** (Apple VT HEVC, `main10`, 10000, keyframe 1 s, B-frames off; P010 / 2100PQ / Partial; 203 / 1000; CoreAudio AAC 320). What the 23:34 save changed cannot be told from the files: there is no `basic.ini.bak`. |
| **SRT Cloudflare** | `streamEncoder.json` **2026-12-20 23:34:46**, `basic.ini` **23:36:01** | ⚠️ **Does NOT match.** Encoder is **Apple VT HEVC** (`ave.hevc`); the row says H.264. `streamEncoder.json` is **empty** (`{}`); its `.bak` (2026-10-09) holds the row's `main`, B-frames off, keyframe 1 s. Color NV12 / 709 / Partial and CoreAudio AAC 160 match. This is Flag 1's failure again. Do not use SRT Cloudflare for a session until it is set back to its row and re-read. **Still so at 00:40 (read again):** encoder `ave.hevc`, `streamEncoder.json` `{}` unchanged since 23:34:46. **2026-12-21 00:46:47: set back to its row** (`basic.ini` 00:47:19): Apple VT H.264 (`ave.avc`), `{"profile":"main","keyint_sec":1,"bframes":false}`, NV12 / 709 / Partial, CoreAudio AAC 160. Re-read; **matches its row.** |

## Change of plan: SRT Cloudflare unified with the other profiles (Robbie, 2026-10-09)

**SRT Cloudflare is Apple VT H.264 Hardware, CBR 6000, keyframe 1 s, Main, B-frames off, AAC**, like SRT
Local. **Verified in OBS's files at ~22:00**, except the bitrate, which is not stored (flag 2).

- **Cloudflare SRT sessions before 2026-10-09 used x264 veryfast with B-frames** (up to 208 ms of
  reordering). Cloudflare figures from now on are **not directly comparable** with them. In particular:
  - the reorder term and the 259 ms cushion;
  - the "reorder 0.208 s" margins in §6.10's buffer review;
  - Cloudflare calibrations taken inside the first minute.
- **B-frame coverage now comes from the ffmpeg fixtures:** `x265_*`, `h264b_160`, `hevc_160` and `b*pyr`
  (§6.10).

## HEVC SRT: created, against its proposal

Proposed here as "HEVC Local", a duplicate of SRT Local re-pointed at the local MediaMTX. **Created by
Robbie on 2026-10-09 as "HEVC SRT"** and verified ~22:00 against the proposal:

| Setting | Proposed | In OBS |
|---|---|---|
| Destination | SRT caller, publish to local MediaMTX | ✅ SRT caller, `publish` to local MediaMTX (same path as SRT Local 2) |
| Encoder | Apple VT HEVC Hardware, Main 10, keyframe 1 s, B-frames off | ✅ |
| Bitrate | 6000 (from SRT Local) | **12000** (Robbie's "higher bitrate"); rate control not stored, CBR by default. **Lowered to 10000 on 2026-10-11** (next paragraph) |
| Color Format / Space / Range | P010 / Rec. 2100 (PQ) / Limited | ✅ |
| SDR white / HDR peak | 203 / 1000 | ✅ |
| FPS, output | 23.976, 1920×1080 | ✅ |
| Audio | CoreAudio AAC 320, 48 kHz | ✅ |
| Scene | SYNC | ✅ (scenes are global to the collection) |

**Not yet run.** Expected at Manifold in its first session, to be checked:
- `hevc Main 10`, 4:2:0, `[SPS-COLOR]` 9-16-9.
- MDCV and CLL SEI present (§6.10, Stage 5 and Stage 6).
- Declared timing: predicted none, like ffmpeg's `hevc_videotoolbox`. If so, the frame rate is measured
  from presentation timestamps.

Changing its name, destination or any value is a new row, not an edit to this one.


**Bitrate 12000 → 10000, 2026-10-11 (Robbie).** Changed in OBS by Robbie and verified read-only in the profile's
`streamEncoder.json` (saved 12:30): `bitrate 10000`, `keyint_sec 1`, `profile main10`, `bframes false`; rate
control still not stored (CBR by default). **Why:** the local MediaMTX (1.21.1, `mediamtx-soak-abs.yml`) sent an
SRT reader nothing at all above roughly 10–13 Mb/s in Stage 3b S3/S4 (lossless checkers at 12 and 64 Mb/s and
H.264 4:4:4 at 12.9 and 17 Mb/s gave 0 bytes to ffmpeg as well as to Manifold; 10.4 Mb/s and below passed;
`COLOR_MANAGEMENT_FINDINGS.md` §6.10, *Stage 3b, S3 and S4 — results*, P9). 12000 sat inside that band; 10000 is
at the highest rate measured to pass. The limit is MediaMTX's and was measured on ffmpeg-made streams, not on
this OBS profile: the first session at 10000 should confirm it plays through MediaMTX.

## NDI Bars (P2): verified after its session

Created by Robbie on 2026-10-10 at 21:41:41 (OBS log: `Created profile 'NDI Bars (P2)' (duplicate,
NDI_Bars_P2)`) for §6.10's Stage 3b S1 P2, and used once, 21:44–21:52. Its row was added afterwards,
not before the session as the rule above asks. Read ~22:10, read-only, from the profile's files and that
session's log (`2026-10-10 21-41-16.txt`):
- **A duplicate of WHIP Cloudflare.** `basic.ini` (secrets excluded from the read) and
  `streamEncoder.json` are identical to WHIP Cloudflare's except `Name`; `service.json` is
  `whip_custom`. The log shows **no stream output** in the session, so none of those settings were used.
- **What was sent:** DistroAV (NDI runtime 6.0.1) **Main Output "OBS PGM"**, started 21:44:16, stopped
  21:52:37, 12 014 frames. Canvas 1920×1080, 24000/1001, `format: NV12`, `YUV mode: Rec. 709/Partial`.
  The NDI output is set in `user.ini`, not in the profile, so **any** profile sends it while it is on.
- **Scene:** "Bars", added 21:41:58 to the collection "Untitled", holding one Image source "Image" with
  `p2-bars.png` (two Media sources were added and removed first). It is not SYNC.
- **Matches §6.10.** S1's results name the profile "NDI Bars (P2)" and the Image source `p2-bars.png`;
  both are right.

**Used again 2026-10-19 01:07–01:12** for privacy P1's P8 (NDI sources appear and connect). Checked
before the session against the row and, afterwards, against OBS's log (`2026-10-19 01-06-59.txt`):
- OBS started on another profile (canvas P216 / Rec. 2100 PQ) and was switched to NDI Bars (P2) at
  01:07:05: NV12 / Rec. 709/Partial, 1920×1080, 24000/1001, matching the row.
- Scene "Bars", with the Image source. DistroAV **6.1.1** on NDI runtime 6.0.1; Main Output "OBS PGM"
  started 01:07:22. Nothing streamed.
- Manifold received UYVY 4:2:2, 1920×1080, 48 kHz stereo, as the row says. OBS logs nothing when a
  receiver connects.

## HEVC SRT and HEVC SRT 422: verified before the S5 / Stage 6 session (2026-10-11 ~17:40)

Read-only, from both profiles' `basic.ini` (secret lines excluded), `streamEncoder.json`, `recordEncoder.json`
and the service type only, and from OBS's log `2026-10-11 17-01-32.txt`.

| Setting | HEVC SRT | HEVC SRT 422 |
|---|---|---|
| `basic.ini` | saved 17:01:50 (when the duplicate was made); contents match its row | saved 17:02:35. Differs from HEVC SRT's **only** in `Name`, `ColorFormat` (`P216`) and a missing `FFExtension=mp4` (the FFmpeg-output recording extension, unused) |
| Encoder | `com.apple.videotoolbox.videoencoder.ave.hevc` | the same |
| `streamEncoder.json` | `keyint_sec 1`, `bframes false`, `profile main10`, `bitrate 10000` (saved 12:30, unchanged) | `keyint_sec 1`, `bframes false`, `profile main42210`, `bitrate 10000` (saved 17:02:35) |
| Color | `P010`, `2100PQ`, `Partial`, SDR white 203, HDR peak 1000 | `P216`, `2100PQ`, `Partial`, 203, 1000 |
| Canvas / output / FPS | 1920×1080 / 1920×1080, `24 NTSC` | the same |
| Audio | CoreAudio AAC, track 1 320, 48 kHz stereo | the same |
| Service | `rtmp_custom` (OBS's type for a custom server, SRT included); `service.json` byte-identical between the two | — |
| Recording encoder (not a test path) | VT HEVC `main42210`, 7000 | the same |

**OBS's log agrees:** `Created profile 'HEVC SRT 422' (duplicate, HEVC_SRT_422)` at 17:01:50; the video reset at
17:02:35 reads `format: P216`, `YUV mode: Rec. 2100 (PQ)/Partial`, 1920×1080, 24000/1001, and **`P010 texture
support not available`** (with P010 it reads `enabled`): at P216 OBS hands frames to the encoder through its CPU
copy path, not as a texture. Neither profile has streamed yet.

**Scenes for the session** (collection "Untitled", global to every profile):
- **SYNC**: as above.
- **HDR wedge**: one Media source, `docs/color-fixtures/wedge-pq-24track.mov` (ProRes 422 HQ, 1920×1080, **24.000**
  fps, 4 s, PQ / BT.2020 / limited, tagged), looping. A synthetic gray wedge, not camera footage; it peaks at exactly
  PQ 1.0 (10 000 nits).
- **Lines 422**: one Media source, `build/chroma-fixtures/lines-422-prores422hq.mov` (ProRes 422 HQ, 1920×1080, 25
  fps, 10 s, untagged; Y 512, rows alternating Cb/Cr 724/300 and 300/724), looping, transform reset (1920×1080 at
  0,0, no scaling).

## HEVC SRT and HEVC SRT 422: first sessions, 2026-10-11 20:41–21:00 (Robbie, attended)

Compared with each row after the session, using OBS's log `2026-10-11 17-01-32.txt`. **Both match.**
- **Encoder block:** VT HEVC in hardware, `CBR`, `bitrate 10000`, `keyint 1 (s)`, `profile main10` / `main42210`.
  OBS printed `rc_max_bitrate 6000` with `limit_bitrate off`, so that cap is not applied.
- **Video reset:** `format: P010` / `P216`; `YUV mode: Rec. 2100 (PQ)/Partial`; 24000/1001.
- **Audio:** AAC 320, 48 kHz.
- **Muxer:** `hevc, p010le` / `p216le (tv, bt2020nc/bt2020/smpte2084)`.

Session results:
- **10000 plays through MediaMTX** (the open point above). Mean 11.0 Mb/s, 0 % retransmitted, 0 % dropped, over
  250 s and 902 s.
- **No HDR10 SEI in the bitstream.** OBS logs mastering display P3, 0–1000 nits and MaxCLL / MaxFALL 1000 / 1000
  only as muxer side data, which MPEG-TS does not carry.
- **The sync clip arrives with its flash ~78 ms after its beep** in OBS's own timestamps, on both profiles. Cause on
  the OBS side not established.
- **Profiles left unchanged.** Results: `COLOR_MANAGEMENT_FINDINGS.md` §6.10, *Stage 3b S5 and Stage 6 — results*.

## SRT Local 2 and MediaMTX Local: stream 8-bit chroma session, 2026-10-28 16:31–16:58 (Robbie, attended)

Checked before the session against both rows (read-only: `basic.ini` without secret lines, `streamEncoder.json`, the
service type only; both unchanged since 2026-10-09) and afterwards against OBS's log `2026-10-28 15-21-55.txt`.
**Both match.** Neither profile was changed.
- **SRT Local 2:** VT H.264 in hardware, `CBR`, `bitrate 6000`, `keyint 1 (s)`, `profile main`; NV12, Rec. 709/Partial,
  24000/1001; CoreAudio AAC 320, 48 kHz.
- **MediaMTX Local:** the same video block; its unstored bitrate came out as **CBR 6000** (flag 3, for this session);
  FFmpeg libopus 160, stereo.
- **New scene "Chroma 8"** in the collection "Untitled" (scenes are global; no profile touched): one Media source,
  "Media 4", `build/stream-chroma/chroma8-1080p2997.mov` (8-bit H.264 4:2:0, 1920×1080, 29.97, 60 s, BT.709 limited,
  tagged: SMPTE HD bars, red/blue stripes at 4 / 8 / 16-row periods, fine colored text, a frame counter; made by
  `build/stream-chroma/gen-clip.sh`), looping, transform reset. Played in the 23.976 canvas, so the counter skips.
- The SRT push serves SRT readers only: MediaMTX 1.21.1 refuses a WebRTC (WHEP) reader of an AAC publish
  (`codecs not supported by client`). WHEP tests use MediaMTX Local (Opus).
- Results: `BUGS.md`, *FIXED for 8-bit H.264 streams (SRT, WHEP) 2026-10-28*.
