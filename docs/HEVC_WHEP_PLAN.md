# HEVC over WHEP: Stage 0 findings and plan

**Date:** 2026-12-21. **Tree:** `main` at `fb3bad1` plus the uncommitted Stage 0 probe
(`~/Code/_scratch/manifold-hevcprobe/hevc-probe.patch`). **Roadmap:** `ROADMAP_IDEAS.md`, "HEVC over WHEP".

**Why:** 10-bit (and HDR) over WebRTC. WHEP is H.264-only today, and OBS's H.264 is 8-bit,
so HDR bands (`COLOR_MANAGEMENT_FINDINGS.md` §6.9, *The OBS re-check*).

---

## 1. The Stage 0 probe

A DEBUG-only probe, behind `MANIFOLD_WHEP_PROBE_HEVC=1`. Without the variable the offer and the receive path are
byte-identical to `main`.

- **Offer:** H265 Main 10 (pt 100, `profile-id=2`), H265 Main (pt 101, `profile-id=1`), then today's H264 (pt 96), each
  with `level-id=180;tier-flag=0;tx-mode=SRST` (`DataChannelBridge.m`, `kManifoldWHEPVideoMSectionHEVCProbe`).
- **Receive:** RTP on a negotiated H265 payload type goes to a minimal RFC 7798 reassembler instead of the H.264
  depacketizer: single NAL unit packets, aggregation packets, fragmentation units, DONL only if the answer declares
  `sprop-max-don-diff`. It keeps the first VPS, SPS and PPS and counts everything else (`ManifoldHEVCProbeSubmit`). It
  sends its own PLI, because `-requestKeyframe` names the SSRC the H.264 depacketizer latched.
- **Report:** `WHEPHEVCProbeReport` (`WHEPClient.swift`) logs the SPS's profile_tier_level bytes (tier, level),
  `HEVCSPSColor.format` (profile, chroma, bit depths), `HEVCSPSColor.ordering` (new, below), `HEVCSPSColor.parse` and
  `timing` (VUI color and rate), and CoreMedia's format description from the same three sets as a cross-check. Nothing
  is decoded. Then it disconnects.
- **Dial:** `MANIFOLD_DEBUG_DIAL_BOOKMARK=<name>` (`ContentView.swift`, `DebugDial`) dials a saved stream by name,
  resolving its URL from the Keychain inside the app, so the URL never enters the environment or a log.
- **Parser:** `HEVCSPSColor.ordering(nal:)` → `HEVCSPSOrdering` (ManifoldCore, kept): `sps_temporal_id_nesting_flag` and
  the highest sub-layer's `max_dec_pic_buffering_minus1`, `max_num_reorder_pics`, `max_latency_increase_plus1`, read by
  the existing walk. Tested against FFmpeg's `trace_headers` reading of four encodes (`HEVCSPSColorTests`,
  `testOrderingMatchesFFmpegsReading`). Its first production caller is Stage 1 (§4).

**Known probe flaw:** it decides "H265 chosen" from the answer. Run A showed the answer cannot say that (F1), so with an
H.264 publisher the probe ran its 25 s parameter-set timeout instead of its 8 s fallback window. The result is still
readable from the H.264 path's own lines. Not fixed: the probe is not the product, and Stage 4 replaces the rule.

## 2. Runs

All against the same Cloudflare live input (bookmark "DC Color Live - WHEP"), OBS 32.2.2 publishing over WHIP. OBS
profiles: `OBS_TEST_PROFILES.md`. Each OBS encoder block was read from OBS's log before or after the run.

| Run | When | OBS profile | Sent | Keyframe | Result |
|---|---|---|---|---|---|
| 0 | 2026-12-21 00:04 (OBS stream from 2026-12-20 23:55) | **WHIP Cloudflare edited in place**: these settings are now the **WHIP Cloudflare HEVC** profile (`OBS_TEST_PROFILES.md`) | VT HEVC `main10`, P010, Rec. 709, Limited, CBR 6000, no B-frames | **2 s** (not stored; OBS default) | Parameter sets read 1.66 s after the probe started, 0.21 s after its first PLI |
| A | 2026-12-21 00:36 | WHIP Cloudflare (row 40, restored) | VT H.264 Main, NV12, Rec. 709, CBR 6000 | 1 s | H.264 arrived on pt 96 and decoded: 593 frames in 25.9 s, 26 keyframes, 0 loss, 0 errors |
| B | 2026-12-21 00:38 | WHIP Cloudflare HEVC PQ | VT HEVC `main10`, P010, Rec. 2100 PQ, Limited, CBR 6000 | 1 s | Parameter sets read 1.62 s after the probe started, 0.42 s after its first PLI |
| C | deferred to Stage 4 | MediaMTX | | | §4, Stage 4 |

### 2.1 What the SPS says (runs 0 and B)

| Field | Run 0 (SDR) | Run B (PQ) |
|---|---|---|
| general_profile_idc | **2 (Main 10)**; compatibility flags: only 2 | **2 (Main 10)**; only 2 |
| Tier, level | Main tier, general_level_idc 120 (**4.0**) | the same |
| Chroma, bit depth | **4:2:0, luma 10, chroma 10** | the same |
| Resolution | 1920x1080 (CoreMedia agrees) | the same |
| VUI primaries / transfer / matrix | 1 / 1 / 1 (BT.709) | **9 / 16 / 9** (BT.2020, PQ, BT.2020 NCL) |
| video_full_range_flag | 0 (limited) | 0 (limited) |
| CoreMedia's reading | ITU_R_709_2 ×3, FullRange 0, BitsPerComponent 10 | ITU_R_2020, SMPTE_ST_2084_PQ, ITU_R_2020, FullRange 0, BitsPerComponent 10 |
| Sub-layer ordering | not yet exposed at run 0 | nesting 1, one sub-layer, `max_dec_pic_buffering_minus1` 4, **`max_num_reorder_pics` 0**, `max_latency_increase_plus1` 0 |
| VUI / VPS timing | none declared | none declared |
| VPS / SPS / PPS bytes | 24 / 42 / 7 | 24 / 42 / 8 |

### 2.2 How it was packetized (runs 0 and B)

Fragmentation units carry almost everything: 130 of 133 packets (run 0), 288 of 291 (run B). VPS, SPS and PPS came as
three single NAL unit packets. No aggregation packets, no PACI, no DONL. The first NALs seen were TRAIL_R (type 1: 5 in run 0,
10 in run B), before the sets: the session joined mid-GOP. No sequence gaps.

## 3. Findings

**F1. Cloudflare's answer is the same whatever the publisher sends, so it cannot tell the receiver which codec will
arrive.** In all three runs the answer's video section was:

```
m=video 9 UDP/TLS/RTP/SAVPF 101 96
a=rtpmap:101 H265/90000
a=fmtp:101 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST
a=rtcp-fb:101 nack
a=rtcp-fb:101 nack pli
a=rtpmap:96 H264/90000
a=fmtp:96 profile-level-id=42e01f;packetization-mode=1;level-asymmetry-allowed=1
a=rtcp-fb:96 nack
a=rtcp-fb:96 nack pli
```

The Main 10 offer (pt 100, `profile-id=2`) was dropped every time. With OBS sending H.264 (run A) the media came on
pt 96; with HEVC (runs 0 and B) on pt 101. **The codec in use is known only from the payload type of the RTP that
arrives.** The H264 fmtp is our own offer echoed (`42e01f`, Constrained Baseline), while OBS sent Main: the answer's
H.264 fmtp says nothing about the stream either.

**F2. The SDP's `profile-id=1` (Main) is wrong for this stream.** The SPS is Main 10, 10-bit, with only the Main 10
compatibility flag set, in both SDR and PQ. Whether OBS's WHIP offer or Cloudflare writes the 1 is UNKNOWN (Cloudflare
answers the same for an H.264 publisher, so it may be Cloudflare's static capability line). CoreMedia built a 10-bit format description from
the sets regardless; decoding them is Stage 3.

**F3. Rule: decide from the SPS, never from the SDP's profile.**
- Offer `profile-id=1`. Offered only Main 10, Cloudflare would most likely drop H265 altogether: it dropped pt 100
  every time.
- Gate playback on the SPS, as the SRT path does (`SPSFormat.neutral.verdict`: chroma format and bit depth, not the
  profile name), plus `HEVCSPSOrdering.maxNumReorderPics` (Stage 1).
- Keep the answer's H265 line only as "the server can forward H265", never as "this stream is Main".

**F4. Defect in today's H.264 path: `rtcGetTrackDescription` after the answer returns OUR OFFER, not the answer.**
Logged evidence:
- The negotiated video description still lists pt 100, which the answer dropped.
- The negotiated audio description reads `a=recvonly`, our offer's direction; the answer says `a=sendonly`.

`-configureDepacketizerFromNegotiatedDescription` (`DataChannelBridge.m:1180-1210` at `main`) reads its H.264 payload
type and its `nack`/`nack pli` agreement from that description, so both come from our own offer:
- NACK is armed whatever the server answered, which defeats the "arm only if the server agreed" rule written above it.
- A server that answered H.264 on another payload type would have its video discarded.

Against Cloudflare both are right by coincidence: it answers pt 96 with `nack`. Recorded in `BUGS.md` ("WHEP reads
its own offer as the negotiated answer"). **Fixed in Stage 4** (2026-12-26), by parsing the raw answer.

**Cause (read in the v0.24.5 source, 2026-12-23):** libdatachannel never copies an answer into a track the application created. `processRemoteDescription`
(`src/impl/peerconnection.cpp:1113`) skips every media section whose `mid` already has a track (`:1120`), and
`rtcGetTrackDescription` (`src/capi.cpp:1154`) returns the track's own stored description, which is still our offer.
It is the library's design, not a timing problem.

**F5. The stream needs no reordering.** `max_num_reorder_pics` 0, no B-frames (OBS profile), decode order equals output
order. That is the assumption today's WHEP path makes for H.264 (`dts: .invalid`).

**F6. No timing in the VPS or SPS VUI.** The router's first frame-rate rung (`WHEPFrameRouter.noteParameterSets`,
H.264's `ManifoldH264ParseSPSTiming`) will find nothing; HEVC falls through to measurement, as Run A's H.264 SPS did
("SPS carries no VUI timing info — falling through to measurement").

**F7. PLI: no verdict.** The parameter sets arrived 209 ms (run 0) and 420 ms (run B) after the probe's first PLI. At
2 s and 1 s keyframe intervals a scheduled keyframe lands that soon often enough that time pairing cannot tell an
answered PLI from a scheduled IDR. `BUGS.md` "Keyframe requests (PLI) are not honored…" stands.

## 4. Plan

Five stages. Each ends with its gate met and a commit block; none changes the H.264 path's behavior except Stage 4's
F4 fix, which is deliberate. Every live gate runs on Cloudflare **and** a non-Cloudflare server (CLAUDE.md, *server
agnostic*).

### Stage 1 — The depacketizer: an RTP core and two payload formats. ~2 sessions

- **1a. Split `H264Depacketizer.c` (1,210 lines).** The codec-neutral half becomes the RTP core:
  - header geometry; payload type and SSRC latching
  - sequence and loss accounting, and the loss reconciliation identity
  - the NACK requester and its control arm
  - reception data for receiver reports
  - the access-unit boundary (marker bit, timestamp change)
  - the AU COMPLETENESS rule (`:150`, `:1012`)

  The H.264 half is the RFC 6184 payload format: STAP-A (`:716`), FU-A (`:728`), single NAL, into
  `H264AccessUnitBuilder`.
- **1b. RFC 7798 payload format** into `HEVCAccessUnitBuilder`:
  - single NAL unit packets, aggregation packets, fragmentation units
  - DONL/DOND when `sprop-max-don-diff` > 0
  - PACI counted and dropped
  - NAL header rebuilt for FUs; `nuh_layer_id` > 0 dropped, as the builder already does

  The probe's reassembler is the starting point.
- **The SPS gate**, a pure function in ManifoldCore: `HEVCSPSFormat` + `HEVCSPSOrdering` → play, or refuse with a
  reason. It is the first production caller of `HEVCSPSColor.ordering`. Until Stage 5 has measured a reordering sender,
  `max_num_reorder_pics` > 0 is refused with a banner, not played wrong.
- Sizing: a copy of the 1,200 lines for HEVC was rejected. Two loss implementations would drift, and the NACK
  measurements (`WHEP_LOADED_NETWORK_FINDINGS.md` §12) would no longer describe both codecs.
- **Gate:**
  - C harness (`scripts/ctest`) cases for both payload formats: fragments, aggregation, loss mid-fragment, DONL.
  - The H.264 counters unchanged on a recorded session replay (the same numbers before and after the split).
  - The SPS gate tested on the `HEVCSPSColorTests` fixtures and the four ordering encodes.

#### Stage 1 results (2026-12-23, on `f93dcfa`, uncommitted)

**Status: done, every gate met.** The app's H.264 path runs on the split code; nothing in the app creates the HEVC one.

**1a. The split.**
- `App/WebRTC/RTPReceiver.{h,c}` is the RTP core. A payload format plugs in through five functions
  (`ManifoldRTPPayloadFormat`): handle a payload, abandon a fragment, is an access unit open, mark it damaged, close it.
- `H264Depacketizer.c` (1,210 lines, now 280) is RFC 6184 only. Its functions keep their names. The transport counters
  moved into `stats.rtp`, so `DataChannelBridge.m` changed by renames only.
- **Replay.** No RTP recording existed, so one was made: 40 s of WHEP from the MediaMTX fixture on loopback, received
  through the vendored libdatachannel (x264 720p30, 30,284 packets with STAP-A, FU-A and multi-slice frames). It is a
  local session, not a Cloudflare one. The replay runs on a virtual clock, so latency counters repeat exactly.

| Replay | HEAD and split |
|---|---|
| As recorded | 1,200 access units, 0 lost: identical |
| Impaired, NACK answered (loss, bursts, reordering, duplicates, a 90-packet outage, a sequence wrap, no marker bits for 3,000 packets, foreign SSRC and PT, malformed packets) | 1,057 lost, 872 recovered, 858 skipped: identical |
| Impaired, no NACK | 1,057 lost, 149 recovered, 527 skipped: identical |

  "Identical" covers every counter at the end, a digest of all counters after every packet, the Receiver Report figures,
  and digests of every access unit's bytes and every NACK request.

**1b. RFC 7798** (`App/WebRTC/HEVCDepacketizer.{h,c}`). Differences from the probe's reassembler:
- The probe did not remove the DONL from a **single NAL unit packet** (RFC 7798 §4.4.1). Stage 0's results are not
  affected: no DONL was negotiated.
- **A NAL unit can be lost with no sequence gap:** a dropped PACI, a payload that does not parse, a fragment that never
  ends or is over 4 MB, a session joined mid-fragment. Each marks the access unit damaged. The H.264 format does not do
  this; its behavior was left alone.
- DONL and DOND are removed but NAL units are not reordered by them. `donOutOfOrder` counts when that was wrong.
- The builder gained one accessor, `ManifoldHEVCAccessUnitBuilderIsAccessUnitOpen`.
- **A damaged access unit is handed out marked `damaged`, not skipped.** The skip rule is Stage 2's, and it must be in
  place before Stage 3 wires a decoder. (Done: Stage 2 results.)

**Checked against a real encoder** (x265 Main 10, 720p30, four slices, no B-frames, through MediaMTX's WHEP; 10,369 packets):

| Session | Access units | Undamaged, byte-identical to the encoder's | Undamaged but wrong | Marked damaged |
|---|---|---|---|---|
| As recorded | 450 | 450 | 0 | 0 |
| The same with DONL and DOND inserted | 450 | 450 | 0 | 0 |
| 1% of packets removed, with and without DONL | 450 | 362 | 0 | 88 |

MediaMTX v1.21.1, offered only H265 pt 101 `profile-id=2`, answered with that same line, `nack` and `nack pli`. That is
part of Run C's question; its answer to the dual offer is still to be read.

**1c. The SPS gate** (`HEVCPlaybackGate.judge(format:ordering:)`, `Packages/ManifoldCore/Sources/SPSColor/`): play, or
refuse for bit depth over 10, for `max_num_reorder_pics` > 0, or because the SPS could not be read. Bit depth is named
first when both apply. Each refusal has its banner text (reworded and approved by Robbie, 2026-12-23; in the code since
Stage 2).

**Gates:**
- `scripts/ctest/run.sh`: the new `rtp_depacketizer_test` 232 checks, the builder's 265, 0 failed. `-Wall -Wextra -Werror`,
  ASan and UBSan clean. The three H.264 replays and the four HEVC ones are clean under both sanitizers too.
- `swift test`: 0 failures, with 5 new gate tests: every `HEVCSPSColorTests` fixture, the four ordering encodes,
  "Main 10 Intra" and 12-bit.
- Profile build succeeded, no warning in any file this stage touched. `check-us-spelling` and `check-log-gates` clean.
- No app launch and no live session in Stage 1. The live check ran on 2026-12-24 (Stage 2 results).

### Stage 2 — The HEVC builder's push path, with the skip-incomplete-AU rule. ~1 session

- `HEVCAccessUnitBuilder` has only the accessor path. Add the handler path the
  depacketizer needs: an access unit out at each boundary, with VPS, SPS, every PPS, the random-access type and the
  RASL flag.
- **The H.264 rule, unchanged:** an access unit whose packets are not one unbroken run is skipped, never submitted, and
  the tearing that follows is accepted (`WHEP_LOADED_NETWORK_FINDINGS.md` §13). The damage marking moves to the
  HEVC builder as it exists in the H.264 one (`MarkAccessUnitDamaged`).
- **The reference census for HEVC NAL types.** Sub-layer non-reference pictures are the even VCL types 0–14; all
  else is reference. Runs 0 and B showed only TRAIL_R, the same as H.264's "no disposable pictures", so the census is
  expected to confirm §13, not reopen it.
- The keyframe stamp for PLI pairing becomes "any IRAP" (16–23).
- **Gate:** C harness:
  - complete, interior-loss, head-loss and tail-loss AUs
  - a CRA with RASL (the existing `ManifoldHEVCRandomAccessGate` skips them)
  - census counts on a synthetic GOP

#### Stage 2 results (2026-12-24, on `652f5aa`, uncommitted)

**Status: done, every Stage 2 gate met.** Nothing in the app creates the HEVC depacketizer yet.

**Live check of Stage 1 (2026-12-24, H.264, OBS profile WHIP Cloudflare, target 0.300 s): Stage 1 is cleared.** A first
10-minute run of `652f5aa` did not look like the October sessions, so the build from before the receive-code split
(2026-12-21, `fb3bad1` plus the Stage 0 probe patch, run without its variable) was alternated with it, 5 minutes each, on
one unbroken OBS stream:

| | Oct 28, 2 sessions at 0.300 s | First run, `652f5aa` | 1: Dec 21 | 2: `652f5aa` | 3: Dec 21 | 4: `652f5aa` |
|---|---|---|---|---|---|---|
| Packets/s, average | 678 | 664 | 663 | 664 | 662 | 664 |
| Packets/s, standard deviation | 10–12 | 151 | 132 | 128 | 127 | 129 |
| Packets/s, peak | 712–713 | 1,794 | 1,223 | 1,215 | 1,101 | 1,193 |
| Seconds over 850 packets | 0 | 6.1% | 5.8% | 5.4% | 7.1% | 6.1% |
| Lowest buffer depth, s | 0.255–0.258 | 0.000 | 0.203 | 0.159 | 0.191 | 0.183 |
| Seconds more than 50 ms under target | 0 | 22 | 7 | 14 | 13 | 6 |
| Packets lost / never recovered | 7–9 / 5–6 | 968 / 660 | 12 / 1 | 7 / 0 | 2 / 0 | 6 / 0 |
| NACKs | 18–22 | 176 | 5 | 6 | 2 | 6 |
| Frames skipped | 7–10 | 28 | 6 | 2 | 2 | 5 |
| Audio sequence gaps | 1–2 | 7 | 1 | 1 | 0 | 0 |
| Decode errors | 0 | 0 | 0 | 0 | 0 | 0 |

- **Packet rate:** uneven to the same degree in both builds, so it comes from upstream of Manifold. **The sender's
  conditions differed from October's:** the same logged encoder settings and nearly the same average rate, but a rate
  that varies about ten times as much. **Likely reason, not proven: the picture.** OBS was sending real UHD footage scaled
  to fit the 1080 canvas, not the SYNC clip (Robbie, 2026-12-24); it had also been repositioned that day. Real footage
  varies more from frame to frame, which would explain the higher packet peaks. No run was made with the SYNC clip the same
  day to confirm it. The buffer runs lower on such a stream; it never ran empty in the four alternated runs.
- **Loss:** the same small amount in both builds. The first run's loss was one burst, 12:51:38 to 12:51:43, that hit audio
  and video together and emptied the buffer. It did not recur in the 20 minutes that followed. Its cause is UNKNOWN; loss
  on both streams at once points to the connection or the server.
- **OBS's log for the first run** (stream 12:39:39 to 12:53:12) shows no rendering lag and no disconnect: 19,478 frames,
  the full 23.976 fps. It cannot show dropped frames or congestion, because OBS's WHIP output reports neither (OBS source,
  `whip-output.cpp`, `master`, not the installed 33.0.3), and it has no line for encoder lag.
- **OBS's Stats window** (read by Robbie just after the last stream stopped): 0 of 55,555 frames skipped to encoding lag,
  0 of 93,377 missed to rendering lag. The first count matches the stream of the four alternated runs alone (12:54:11 to
  13:32:48, 55,552 frames in OBS's log), so encoder lag is ruled out for those runs and UNKNOWN for the first one.
- **Non-Cloudflare check, done 2026-12-24:** 10 minutes of H.264 over WHEP from a local MediaMTX (1.21.1), target 0.300 s, on
  `3026935` plus the full-range stream fix, which does not touch the receive code. Packets/s average 668, standard deviation
  8, peak 698; 0 seconds over 850; lowest buffer depth 0.273 s, 0 seconds more than 50 ms under target; 0 packets lost,
  0 NACKs, 0 frames skipped, 0 audio sequence gaps, 0 decode errors, 14,898 frames.
  - The sender was ffmpeg over WHIP, not OBS (VideoToolbox H.264 Main, 6 Mb/s, a keyframe every 23 frames, flash-and-beep
    clip). On this machine nothing is lost, so the run does **not** exercise loss recovery.
- **HEVC over SRT** plays after the split too (`SRTAccessUnitReader.c` changed): 8 known-code streams at the right levels,
  and 60 s of moving 1080p 10-bit.
- **The heavy seconds are not keyframes.** Every second carries a keyframe, heavy or not (one per 22.9 to 23.1 frames,
  the same as the Oct 28 sessions' 23.0). They repeat every 30 s, which fits looping content; the source was not
  identified.

**The builder's push path** (`HEVCAccessUnitBuilder`):
- A handler receives each finished access unit: VPS, SPS, every PPS, the random-access type, the RASL flag, the timestamp
  it opened on, and `keyframe`, which is **any IRAP** (16–23). Stage 3 stamps PLI pairing from it.
- **The skip rule is H.264's.** The transport marks an access unit damaged; it is counted by where the hole was
  (interior, head, tail) and never handed out, on the push or the accessor path. A parameter-set change that came with a
  skipped access unit is announced with the next one.
- SRT keeps the accessor path and never marks damage, so its output is unchanged.
- `ManifoldHEVCRTPAccessUnit`, the "marked damaged" type of Stage 1, is gone.

**The reference census:** even VCL types 0–14 count as disposable, everything else as reference. With temporal
sub-layers "disposable" is an upper bound, because a higher sub-layer may still reference such a picture. The x265
recording: 450 of 450 reference, as §13 expects of a sender with no B-frames.

**The Stage 1 recording with packets removed** (10,369 packets, 450 frames; 40 lossy runs, single losses and bursts up to 12). Judged from the
packets themselves and the encoder's bytes, not from Manifold's counters:

| Loss | Frames | Damaged | Damaged but submitted | Whole | Whole but skipped | Submitted but wrong |
|---|---|---|---|---|---|---|
| None | 450 | 0 | 0 | 450 | 0 | 0 |
| 0.2% single, 8 runs | 3,600 | 164 | 0 | 3,436 | 0 | 0 |
| 1% single, 8 runs | 3,600 | 739 | 0 | 2,861 | 0 | 0 |
| 5% single, 8 runs | 3,600 | 2,456 | 0 | 1,144 | 2 | 0 |
| Bursts, 0.2% start, 8 runs | 3,600 | 195 | 0 | 3,405 | 9 | 0 |
| Bursts, 1% start, 8 runs | 3,600 | 875 | 0 | 2,725 | 26 | 0 |

**Not every whole frame is submitted:** the 37 skipped all follow two or more lost packets just before them. The lost packets might have been that
frame's start, so `RTPReceiver.c` skips it too (AU COMPLETENESS, deliberate, and the same for H.264).

**A lost keyframe can go uncounted, on both codecs.** `randomAccessUnitsIncomplete` (H.264: `keyframesIncomplete`) needs a
surviving slice. A keyframe sent as **one** slice that loses a fragment leaves none, so it is never submitted, but the
bridge's "keyframe skipped, ask again" PLI does not fire. Stage 3 decides whether to read the type from the fragments
that did arrive.

**Gates:**
- `scripts/ctest/run.sh`: builder 376 checks, depacketizer 373, 0 failed; warnings as errors, ASan and UBSan clean. With
  the skip rule taken out, 37 and 72 of them fail.
- H.264 replay: identical to the pre-split baseline in all three modes, plain and under both sanitizers.
- `swift test`: 1,656 tests, 0 failed, 3 skipped (they need a file list in an environment variable).
- Profile build succeeded, with no warning that the Stage 1 build did not have. `check-us-spelling` and `check-log-gates`
  clean.

### Stage 3 — Wiring. ~1 session

- **First, keep native chroma in the WHEP router.** `WHEPFrameRouter.promoteIfNeeded` converts every decoded format except
  `x420`, `xf20` and `420v` to `x420`, which is 4:2:0. The SPS gate plays 4:2:2 and 4:4:4 up to 10-bit, as SRT does, so an
  HEVC 4:2:2 or 4:4:4 stream would be silently reduced. That breaks the native-chroma rule (CLAUDE.md). Pass through every
  format the renderer samples, as the SRT router does, **before** HEVC is connected.
- **Bridge:** an HEVC access-unit callback beside `onVideoAccessUnit`, carrying VPS, the PPS list, the random-access
  type and the RASL flag.
- **Decoder:** `LiveVideoDecoder(logTag:codec:)` with `.hevc`. Its HEVC path exists: format description from VPS, SPS
  and all PPS (`makeHEVCFormatDescription`); the random-access gate; SPS color to the router (`case .hevc`).
- **Router:** frame-rate rung 1 learns HEVC (`HEVCSPSColor.timing`, then `vpsTiming`); F6 says this stream falls
  through to measurement, which must be verified. HDR10 SEI (payloads 137, 144) is already read by the builder, log only.
- **Color:** picture and source codes reach the renderer through `setSourceColorSpace` as every transport's do
  (CLAUDE.md); native 4:2:0 10-bit to `x420`.
- **Gate:** Run B's stream plays:
  - correct scope headers (BT.2020, PQ, limited)
  - the SDR stream reads BT.709
  - `[WHEP-DECODE]` at the stream rate with 0 errors for 10 minutes
  - the PQ check on the LG, the byte checks on the ASUS (CLAUDE.md, *Displays*)

#### Stage 3 results (2026-12-24, on `4e28583`, uncommitted)

**Status: wired, every local check met, Run C (H.264 fallback) clean, Runs A and B played for 10 minutes each with short freezes from packet loss (14 and 8). Open: ~~the A/V sync run~~ (done 2026-12-26, after Stage 5) and the ASUS byte check.** Behind `MANIFOLD_WHEP_HEVC=1` (DEBUG) until Stage 4.
Moved here from Stage 4: the codec is picked from the first video packet's payload type, and the HEVC side reads the raw answer.

**Without the variable:** the offer is identical to `4e28583`'s, 43 lines, apart from its random ports, ICE and DTLS values. An
8-bit 4:2:0 H.264 stream gives byte-identical exports, v210, display readback and scopes. H.264 changes in two intended ways: 4:2:2 and
4:4:4 are no longer reduced, and a lost single-slice keyframe is replaced (below).

**With it:** H265 pt 101 `profile-id=1`, then H264 pt 96, and no VP8 or VP9 lines (Stage 4 decides on those).

**What was wired:**
- **Native chroma first**, both codecs: `WHEPFrameRouter` passes every format the renderer samples. The Chroma line and the fallback banner
  are SRT's.
- **The bridge** (`DataChannelBridge`) keeps a depacketizer for each codec until the first video packet decides. HEVC's counters are put in
  H.264's shape, so the loss lines, PLI triggers and diagnostics are the same code.
- **`WHEPClient`** gates each new SPS (`HEVCPlaybackGate`), then feeds `LiveVideoDecoder(codec: .hevc)`. A refused stream decodes nothing,
  shows its approved banner and disconnects.
- **Rate:** SPS timing, else VPS, else measured. **HDR10 SEI** is logged once per change and sent as the output's static metadata, as on SRT.

**Lost single-slice keyframes, both codecs.** The type is now read from the fragments that did arrive. In the HEVC loss replays 235
keyframes were lost with some slice data received: 227 were counted before, 235 now. The H.264 replay of the clean recording is
byte-identical. Under synthetic damage it emits 7 fewer frames in total, and all 7 were damaged. A keyframe of which no slice packet arrives is
still not counted.

**Known codes through a local MediaMTX 1.21.1** (720p24, lossless HEVC, expected values and tolerance written first: scopes ±0.1 pt, parade and
export ±0.3 pt, v210 and SDI ±1 code). Worst error over 16 patches:

| Streams | Waveform, parade | Export | v210 | Captured on SDI |
|---|---|---|---|---|
| HEVC 10-bit SDR, PQ and HLG, each 4:2:0 and 4:2:2, over WHEP and over SRT (12) | 0.05 pt | 0.003 pt | 0 | 0 |
| H.264 10-bit 4:2:2, WHEP and SRT (2) | 0.05 pt | 0.002 pt | 0 | 0 |

- **SRT and WHEP are byte-identical** for all 7 pairs: export, v210, display readback, waveform and parade.
- **Headers:** Rec. 709; Rec. 2020 · PQ (nits); Rec. 2020 · HLG (%·nits).
- **SDI signaling**, read at the loop's input: PQ is Rec. 2020, EOTF 2, with all 12 static values as sent (BT.2020 mastering primaries, 1000 /
  0.0001 cd/m², MaxCLL 1000, MaxFALL 400) and an ST 2108-1 packet on every frame. HLG is Rec. 2020, EOTF 3. SDR is Rec. 709 with no HDR flag.
- **Other streams:** HEVC 4:4:4 10-bit decodes to `x444`. 12-bit is refused with its banner. With no declared rate, 30.000 fps was measured. An
  H.264 publisher under the dual offer plays as H.264.
- **Not tested live: the B-frame refusal.** MediaMTX itself ends a WHEP session for HEVC with B-frames. Unit tests cover the gate.

**Loss** (local relay that drops chosen packets and every retransmission of them; about 0.5% in 5 s on, 5 s off; 1 s keyframes, 720p30). Every
distinct picture on SDI was hashed, and compared with a clean run of the same clip:

| | Pictures shown under loss | Damaged | Freezes over 3 frames | Longest |
|---|---|---|---|---|
| HEVC, 40 s | 396 | **0** | 19 | 59 frames |
| H.264, 40 s | 758 | **332** | 4 | 30 frames |

- **HEVC never showed a damaged frame.** VideoToolbox fails the first frame whose reference is missing (-12909), and the decoder waits for a
  keyframe. The longest freezes are two keyframe intervals: the next keyframe was hit as well. 15 loss replays through `LiveVideoDecoder`
  itself agree: 0 wrong frames shown.
- **H.264 shows damaged frames after a skipped one,** the behavior shipped on purpose (`WHEP_LOADED_NETWORK_FINDINGS.md` §13). Not changed.
- So the two codecs behave differently under the same loss: HEVC freezes where H.264 tears. This test disables NACK
  repair, but repair would not have saved these frames: see *Repaired packets do not save their frame* below.

**File playback is unchanged.** `b9d360c`, `4e28583` and Stage 3 are byte-identical over 396 captures: 11 files (limited and full-range H.264
and HEVC, ProRes 422 and 4444, DNxHR in MXF), Range Auto, Legal and Full, playback and scrub. Now a standing check: CLAUDE.md,
`scripts/file-identity/`.

**Decided (Robbie, 2026-12-24):** H.264's behavior under loss stays as it is, and §13 is not reopened. HEVC keeps the freeze for now;
Stage 5 compares it with tearing. *Replaced the same day: Stage 3b.*

**Run C, 2026-12-24 19:10:05–19:13:22: clean.** (Not Stage 4's Run C.) OBS profile WHIP Cloudflare (H.264), SYNC scene with the sync
clip, `MANIFOLD_WHEP_HEVC=1`. OBS's log matches the profile's row: VT H.264 hardware, Main, CBR 6000, keyint 1 s, NV12, Rec. 709
partial, 23.976, Opus 256.
- **Fallback:** the answer accepted both codecs (H265 pt 101, H264 pt 96). The first video packet was pt 96, and the session decoded H.264.
- **Decode:** 4,723 access units, 4,716 frames, 0 errors. The 7 not decoded came before the first keyframe. One PLI was sent and
  answered in 297 ms.
- **Loss:** 133,643 video packets, 0 lost, 0 NACKs, 0 frames skipped; audio 0 gaps, 0 failed.
- **Buffer:** 0.253 s minimum, 0.283 s median (target 0.300), 0 underruns, 0 re-anchors. The four H.264 runs that morning (Stage 2, real
  footage) had medians of 0.280 to 0.283 s and minimums of 0.159 to 0.203 s.
- **Audio clock against the video clock,** after the first 30 s: mean +1.0 ms, range −2.9 to +13.6 ms (that morning: means 0.0 to
  0.9 ms, largest +6.8 ms). This is the app's own steering error, not a flash-to-beep measurement.
- **Header:** Rec. 709, from the stream's SPS. Frame rate 23.974, measured.

**Run A, 2026-12-24 19:17:13–19:27:13: HEVC played for 10 minutes, with 14 short freezes from packet loss.** OBS profile WHIP Cloudflare
HEVC, SYNC scene. OBS's log matches the row: VT HEVC hardware, main10, CBR 6000, keyint 1 s, P010, Rec. 709 partial, 23.976, Opus 256.
Sync clip until 19:24:01, except DCC Live from 19:22:41 to 19:23:02; then real footage for 3 min 12 s, not the planned 5.
- **Decode:** the first video packet was pt 101. 14,387 access units, 14,174 frames, native `x420`. 14 decode errors, all −12909 (a missing
  reference); 181 frames were dropped waiting for a keyframe, and 18 came before the first one.
- **Loss:** 405,323 video packets, 60 lost, 56 recovered by NACK, 4 never. **21 frames were still skipped**, more than the 4 missing packets
  can explain, so some repairs did not save their frame (why: *Repaired packets do not save their frame*, below).
- **Freezes:** 14, each from the failed frame to the next keyframe: 0.15 to 0.95 s, 8.3 s in total. All 14 PLIs were followed by a keyframe
  (586 ms on average), which 1 s keyframes would bring anyway.
- **Buffer:** median 0.282 s (target 0.300), minimum 0: it ran empty at the freezes.
- **Audio:** 2 sequence gaps, 0 failed. Audio clock against the video clock after the first 30 s: mean 0.0 ms, −32.8 to +7.7 ms.
  **Flash to beep was not measured:** the SDI capture was refused (below).
- **Header:** Rec. 709, limited, from the stream's SPS. Frame rate 23.974, measured.
- **Found on the way, not from Stage 3:** stopping SDI output froze the window's picture (fixed since; `BUGS.md`, *Stopping DeckLink output during a live
  stream freezes the window's picture*). The window's picture was therefore not seen for most of this run. The figures above come from the
  log, not the screen.

**Run B, 2026-12-24 19:36:54–19:46:54: HEVC PQ played for 10 minutes on the LG in HDR, with 8 short freezes from packet loss.** OBS profile
WHIP Cloudflare HEVC PQ, SYNC scene with an HDR clip (ProRes 4444, UHD, Rec. 2020 PQ), no SDI. OBS's log matches the row: VT HEVC hardware,
main10, CBR 6000, keyint 1 s, P010, Rec. 2100 PQ partial, 23.976, Opus 256.
- **Headers:** waveform `luma Rec. 2020 · PQ (nits)`, parade `RGB · PQ (nits)`, from the stream's SPS (9/16/9, limited). Frame rate 23.974, measured.
- **By eye (Robbie, on the LG):** looks great. A sanity check, not a reference judgment. Three captures of the window early in the run all
  differed, so the picture was moving.
- **Levels:** the waveform peaked close to 10,000 nits, and so does the clip: its highest 10-bit code is 932 (about 9,170 nits), and all 34
  frames sampled from the file peak above 4,000. Robbie confirmed that is the clip's grade. Not a byte comparison.
- **Decode:** 14,382 access units, 14,290 frames, native `x420`. 8 decode errors, 78 frames dropped waiting for a keyframe, 6 before the first.
- **Loss:** 418,102 video packets, 62 lost, 58 recovered by NACK, 4 never; 20 frames skipped, again more than the 4 can explain.
- **Freezes:** 8, 0.11 to 0.90 s, 3.6 s in total.
- **Buffer:** median 0.282 s, minimum 0 (at the freezes). **Audio:** 1 sequence gap, 0 failed; audio clock against the video clock mean +0.2 ms,
  −14.9 to +4.9 ms after the first 30 s.
- **No HDR10 SEI** in the stream, so there is no mastering display or MaxCLL (§5).

**Repaired packets do not save their frame (read from both runs' logs and the code, 2026-12-24; not changed).** The repairs were on time and
were thrown away.

| | Lost | Asked for, arrived | Not asked, arrived | Arrival after the loss was seen: mean, longest | Frames skipped |
|---|---|---|---|---|---|
| Run A | 60 | 54 of 54 | 2 of 6 | 11.2 ms, 80.7 ms | 21 |
| Run B | 62 | 56 of 56 | 2 of 6 | 26.8 ms, 52.6 ms | 20 |

- **Not late:** every repair came well inside the 300 ms playout buffer.
- **Why they do not help:** `RTPReceiver.c` has no reorder queue. On a gap it drops the part-built NAL and marks the frame damaged at once,
  before a repair can arrive. The repaired packet is counted as recovered, but its frame is already lost.
- **The 4 that never arrived in each run were never asked for:** one missing packet in ten is deliberately not requested, as a control group
  (`MD_DEFAULT_CONTROL_PER_MILLE`).
- **H.264 is the same:** same receiver, same rule, same skipped frames. The difference comes after: H.264 decodes on and tears, HEVC waits
  for a keyframe. `WHEP_LOADED_NETWORK_FINDINGS.md` §13.7 already names the remedy.
- **Proposed here, built in Stage 3b:** a bounded reorder buffer that holds packets after a gap until the repair arrives or a deadline inside the playout
  buffer passes. In these two runs it could have saved most of the skipped frames, for both codecs. With it, the control group would cost
  real frames and should go.

**Still to do:**
- ~~**A/V sync for HEVC (open; skipped 2026-12-24 by decision):**~~ **Done 2026-12-26, *A/V sync run*, after Stage 5.** A separate short run with the sync clip, flash against beep measured from the SDI capture. OBS must first release the
  card's input: its "Decklink" source in the scene DCC Live holds it (`EnableVideoInput` returns 0x80000009).
- **On the ASUS (away):** the SDR byte check of the window's pixels, HEVC over WHEP, 4:2:0 and 4:2:2. The display readback above is the
  app's own output, not what the display is sent. The LG is not a substitute.
- **With the second display (away):** move the window between displays while SDI output starts, runs and stops, on a live stream
  (`BUGS.md`, *Stopping DeckLink output during a live stream freezes the window's picture*).

Evidence: `~/Code/_scratch/manifold-hevc-stage3` and `~/Code/_scratch/manifold-file-identity`.

### Stage 3b — Use the repairs, and match H.264 after a loss (H.264 and HEVC)

**Decided (Robbie, 2026-12-24).** After loss that cannot be repaired, HEVC should behave like H.264: skip the incomplete frame, keep
feeding the frames that follow, and show brief breakup rather than hold for the next keyframe. This replaces "HEVC keeps the freeze for now"
(Stage 3 results) and the freeze-or-tear comparison in Stage 5. If VideoToolbox refuses those frames, Manifold does not work around it: the
last good picture stays up and playback resumes at the first frame VideoToolbox accepts.

#### Design, part 1: hold packets so a repair can be used (written before the code, 2026-12-24)

Today `RTPReceiver.c` gives up on a frame the moment a packet is missing. A repair arrives 11 to 27 ms later on average, into a buffer with
about 280 ms in hand, and is thrown away. The change: when a packet is missing, the packets after it wait, in order, for the repair.

**Where.** Inside `RTPReceiver.c`, between the sequence accounting (unchanged, still on arrival, so requests go out at once) and the
access-unit code (unchanged, but now always fed in sequence order). One implementation for both codecs.

**With nothing missing, nothing waits.** A packet that is the next one expected goes straight through: no copy, no timer, no question asked of
the clock.

**What ends the wait,** whichever comes first:
1. **The repair arrives.** Everything held up to the next gap is released at once, in order.
2. **The frame is due.** The deadline is the moment the frame with the hole must be handed to the decoder to be on screen on time:
   its due time on the live clock, less the time a frame has recently taken to decode (measured, not assumed). The clock is asked
   again on every packet, so a clock that moves, or a target depth that is changed, moves the deadline with it.
   - The frame with the hole is the one still open. If the last one had closed, it is the first one held.
3. **Nothing is coming.** The gap is wider than `maxGapToRequest` (64), so it was never asked for; or the packets have been written
   off as lost (`recoveryWindowMs`, 400 ms, which already exists).
4. **There is no room.** 2,048 packets: about 3 s at 6 Mb/s, or 300 ms at 65 Mb/s.

**No due time, no wait.** Before the first frame has set the clock there is no deadline to keep, and waiting would push the clock's start
back and add latency for the whole session. That frame is treated as it is today.

**Latency does not grow.** The wait spends the buffer that is already there and never moves the clock. The buffer runs lower during a wait and is full
again as soon as the held frames are released. Target depth stays 0.300 s.

**When a repair never comes.** At the deadline the hole is given up: that frame is skipped, exactly as today, no more requests are sent for its
packets, and everything behind it is released. The skipped frame was the one due, so the frames behind it are still on time. A repair that arrives
after that is counted and dropped: it cannot be put back in order.

**What the wait costs.** A frame that is lost for good is known to be lost up to one buffer later, so the keyframe request for a lost
keyframe goes out later too. The frames behind it reach the decoder together. The bridge's limit on frames waiting to be decoded (8) must not mistake that
for a decoder that is falling behind, so the frames released from a wait are allowed on top of it.

**A stream that stops during a wait.** The deadline must not depend on another packet arriving. The bridge sets a one-shot timer, only while something
is waiting.

**The one-in-ten request that was never sent** (the NACK control group) goes from normal builds. It had answered its question (110 of 110 requested
repairs arrived; 4 of 12 unrequested ones did), and with the hold each one would cost a real frame. It stays available through an
environment variable, for servers where the question is still open.

#### Design, part 2: after a loss that was not repaired

H.264's rule, for HEVC over WHEP: the incomplete frame is skipped and every frame after it is still submitted. A refusal is counted, a
keyframe is asked for (at most one request a second, as now), and nothing is dropped while waiting. Two exceptions keep today's gate:
until the first picture of a session has decoded, and after the decoder is rebuilt. SRT is not changed.

#### Stage 3b results (2026-12-24, on `1681204`, uncommitted)

**In short:** repairs that come back in time now save their frame, for both codecs. HEVC cannot be made to show breakup: VideoToolbox refuses
every frame whose reference is missing, until the next keyframe. So a loss that is never repaired still freezes HEVC, for as long as before.

**No loss: nothing changed.** Replays of a recorded H.264 session (30,284 packets) and HEVC session (10,369 packets) give the same access
units at the same moments, and the same requests, as `1681204`. Nothing was held, and the clock was never asked.

**Simulated loss, both receivers on the same recordings and the same losses.** Eight seeds each, a virtual clock, the first 1.5 s whole.
Repairs take 15 to 40 ms unless stated. Frames after a loss are classed by what VideoToolbox was measured to do (below). "Lowest buffer" is the
1st percentile, before and after.

| | H.264: skipped | H.264: broken-up frames (longest) | HEVC: skipped | HEVC: frozen frames (longest) | Lowest buffer, HEVC, ms |
|---|---|---|---|---|---|
| Single packets, 0.2% | 838 → **0** | 3,561 (59) → **0** | 271 → **0** | 1,576 (60) → **0** | 166 → 236 |
| Bursts of 2 to 12 | 542 → **0** | 1,723 (44) → **0** | 184 → **0** | 871 (56) → **0** | 135 → 201 |
| Reordering only, 1 to 20 ms | 3,859 → **0** | 4,482 (111) → **0** | 1,278 → **0** | 2,887 (168) → **0** | −144 → 259 |
| Late repairs, 120 to 400 ms | 1,452 → 77 | 4,343 (84) → 912 (29) | 466 → 21 | 2,171 (89) → 297 (30) | 139 → 4 |
| 40% of repairs lost as well | 818 → 32 | 3,605 (60) → 335 (40) | 264 → 11 | 1,643 (88) → 146 (26) | 198 → 34 |
| Repairs never arrive | 450 → 450 | 3,674 (64) → same | 144 → 144 | 1,509 (59) → same | 232 → −3 |
| Bursts never repaired | 242 → 242 | 1,699 (30) → same | 80 → 80 | 806 (56) → same | 229 → −1 |
| A third of keyframes hit, repaired | 808 → **0** | 8,392 (1,049) → **0** | 200 → **0** | 3,040 (380) → **0** | 202 → 238 |
| The same, never repaired | 424 → 424 | 8,776 (1,097) → same | 104 → 104 | 3,040 (380) → same | 234 → 1 |

- **Latency:** the median buffer is the same before and after, within 1 ms for H.264 and 2 ms for HEVC, reordering aside (H.264 243 → 262, HEVC 258 → 270). The buffer empties
  only while waiting for a repair that does not come, and no frame reached the decoder too late to be shown on time.
- The keyframe rows are pessimistic: the simulation does not answer keyframe requests.

**What VideoToolbox does when a reference is missing** (hardware; VideoToolbox H.264, VideoToolbox HEVC Main 10 SDR and PQ, x265 SDR and PQ):

| | One frame missing, then every later frame submitted |
|---|---|
| H.264 | Decoded, damaged, until the next keyframe |
| HEVC, SDR and PQ, both encoders | **Refused (−12909), every frame, until the next keyframe.** Never a damaged picture |

The loss recordings through `LiveVideoDecoder` itself agree: 0 damaged HEVC pictures. Feeding on after a refusal gives the same freezes, to the
frame, as waiting at the gate. It would help only a stream with frames whose references are still intact (temporal layers); none was tested.
Step 7's second branch therefore applies: the last good picture stays up, and playback resumes at the first frame accepted.

**Live, local MediaMTX** (not Cloudflare), 720p30, through a relay that loses packets for 5 s in every 10. SDI output captured for 30 s and every picture
compared with a clean run. Before is `1681204`.

| | HEVC before | HEVC after | H.264 before | H.264 after |
|---|---|---|---|---|
| **Repairs arrive** (singles, bursts, reordering; +30 ms) | | | | |
| Frames skipped | 210 | **0** | 203 | **0** |
| Freezes (frames, longest) | 11 (427, 88) | **0** | 54 (291, 59) | **0** |
| Broken-up frames (longest) | 0 | 0 | 258 (109) | **0** |
| Buffer, median / lowest, s | 0.286 / 0 | 0.300 / 0.281 | 0.299 / 0 | 0.300 / 0.291 |
| **Repairs arrive late** (120 to 400 ms) | | | | |
| Frames skipped | 96 | **4** | 95 | **5** |
| Freezes (frames, longest) | 14 (427, 99) | 6 (14, 6) | 62 (161, 29) | 9 (9, 1) |
| Broken-up frames (longest) | 0 | 0 | 356 (79) | 59 (26) |
| Buffer, median / lowest, s | 0.297 / 0 | 0.300 / 0.081 | 0.301 / 0.066 | 0.300 / 0.128 |
| **Repairs never arrive** | | | | |
| Frames skipped | 53 | 50 | 55 | 54 |
| Freezes (frames, longest) | 13 (344, 56) | 14 (381, 53) | 35 (127, 29) | 44 (107, 29) |
| Broken-up frames (longest) | 0 | 0 | 278 (82) | 287 (36) |
| Buffer, median / lowest, s | 0.297 / 0.002 | 0.297 / 0 | 0.298 / 0.130 | 0.300 / 0.001 |

- **Repairs arriving:** 126 of 126 waits filled for HEVC and 122 of 123 for H.264, 17 ms on average, 40 ms at most. Every picture on SDI matched the clean run.
- **Arriving late:** 44 of 49 waits filled for HEVC and 47 of 52 for H.264, the longest after about 300 ms. There were a few more freezes than skipped
  frames (6 for 4, and 9 for 5), the extra ones probably repairs that arrived in the last milliseconds and were shown a frame late. Not traced.
- **Never arriving:** before and after differ by which frames were hit, not by rule. The relay picks its packets anew in each run.
- H.264 froze as well as broke up: VideoToolbox refused 3 or 4 H.264 frames per run (−12909), and H.264's existing rule then waits for a keyframe. Not changed.
- With no loss, both codecs: 0 waits, 0 frames held, median buffer 0.299 and 0.300 s.

**Decoder rule.** HEVC over WHEP now feeds on after a refusal (`feedsAfterFailure`), except before the first picture and after a rebuild. SRT and H.264 keep the gate.

**The control group is off.** `MANIFOLD_WHEP_NACK_CONTROL_PER_MILLE` turns it on in DEBUG builds (`TEST_HOOK_AUDIT.md` §5.3).

**Gates:** the C harness (376 and 1,015 checks, 341 of them new), the simulation under ASan and UBSan, `swift test`, the Profile build with no new source
warnings, the spelling and log-gate checks. The file-identity rule does not apply: `MetalVideoRenderer`, `PassthroughShader` and `ChromaFormat` are untouched.

**Still open:** ~~both codecs live over Cloudflare~~ (done 2026-12-25, below). A/V sync during a wait was not measured. A sender with temporal layers was not tested.

Evidence: `~/Code/_scratch/manifold-hevc-hold`.

#### Stage 3b live check over Cloudflare (2026-12-25)

**In short:** with about 570 packets lost on purpose in each run, Cloudflare's repairs all came back in time, for both codecs. No loss cost a frame, and
nothing froze.

Three 10-minute sessions at 1080p23.976, OBS on the profile named, its log matching the profile's row each time.

**HEVC PQ (WHIP Cloudflare HEVC PQ, no added loss, 18:09):** 418,732 video packets, 1 missing, which arrived in under 1 ms. 0 frames skipped, 0 freezes, 0 decode
errors; buffer median 0.283 s, lowest 0.257 s. Too little loss to judge repairs: it shows only that a clean link is unaffected.

**HEVC SDR (WHIP Cloudflare HEVC, 18:28) and H.264 (WHIP Cloudflare, 18:40), with loss added.** `MANIFOLD_WHEP_DROP_PLAN` (`TEST_HOOK_AUDIT.md` §5.3) loses packets inside
Manifold before SRTP, so the requests and repairs are real. Repairs are never dropped. Plan: `30:0,210:20,120:30x2-12,120:200x1-4`, then clean.
Each cell is HEVC, then H.264.

| | Clean, 30 s | Singles, 210 s | Bursts of 2 to 12, 120 s | Rough, 1 to 4, 120 s | Clean, 120 s |
|---|---|---|---|---|---|
| Dropped | 0, 0 | 29, 28 (0.02%) | 190, 196 (0.24%) | 345, 345 (0.43%) | 0, 0 |
| Came back | | 29, 28 | 190, 196 | 345, 345 | |
| Waits repaired in time (the network's own losses included) | 0, 0 | 30, 32 | 30, 28 | 136, 132 | 0, 2 |
| Waits given up on | 0, 0 | 0, 0 | 0, 0 | 0, 0 | 0, 0 |
| Back after the first request, median (longest), ms | | 44 (46), 46 (48) | 44 (46), 47 (53) | 44 (48), 46 (50) | |
| Frames skipped | 0, 1* | 0, 0 | 0, 0 | 0, 0 | 0, 0 |
| Freezes | 0, 0 | 0, 0 | 0, 0 | 0, 0 | 0, 0 |
| Buffer (`[WHEP-FLOW]`), median, s | 0.279, 0.288 | 0.283, 0.283 | 0.283, 0.282 | 0.285, 0.285 | 0.283, 0.283 |
| Buffer, lowest, s | 0.261, 0.262 | 0.164, 0.192 | 0.210, 0.171 | 0.134, 0.167 | 0.232, 0.203 |

\* In the session's first second, with nothing dropped or missing.

- **Before the fix,** Run A (the same HEVC profile) lost 60 packets, skipped 21 frames and froze 14 times, 8.3 s in total.
- **Decode errors:** 0 in all three. **Audio clock against the video clock** after 30 s: means +0.1, +0.1 and +0.3 ms, never beyond ±8.0 ms.
- **Not exercised:** a repair that never comes, or comes late. Cloudflare resent everything. H.264 breakup was judged from the counters (nothing skipped, nothing
  refused), not from the picture.

**Cloudflare ignored the first repair request and answered the second.** Manifold asks at once and again 40 ms later. Packets asked for at once came back 42 to
53 ms after that first request (1,048 packets, both runs), which is typically 4 to 6 ms after the second. Packets first asked for late, because the loss was not
visible until the next frame, show where the change is:

| First asked, after the packet was dropped | Back after that request |
|---|---|
| Up to 27.8 ms (HEVC), 23.3 ms (H.264) | 44 to 48 ms: only the second request was answered |
| From 30.9 ms (HEVC), 27.8 ms (H.264) | 3 to 11 ms: the first request was answered |

- So the round trip is about 5 to 7 ms, and most of the 44 ms is our own retry interval. The likely reason is that the server will not resend a packet it sent
  less than about 28 ms ago; that is read from the timings, not confirmed.
- **The retry timing is not changed** (Robbie, 2026-12-25). It is one server's behavior, and it cost nothing here. Stage 5 tests longer round trips first.

Evidence: `~/Code/_scratch/manifold-hevc-live4`.

### Stage 4 — Negotiation and H.264 fallback. ~1 session plus Run C

- **Fix F4 first:** take payload types and `rtcp-fb` from the raw answer, not from `rtcGetTrackDescription`. This
  changes today's H.264 path: NACK then arms only on a real agreement.
- **Offer:** H265 `profile-id=1`, H265 `profile-id=2`, then H264, keeping today's VP8 and VP9 lines.
- **Decide the codec from the first video RTP packet's payload type, not from the answer** (F1). The depacketizer and
  decoder for that codec are built then. A later change of payload type mid-session is logged and ends the session
  with a message to reconnect (v1); no live switch.
- **Fallback:** an H.264-only answer, or H.264 arriving under a dual answer, runs today's path unchanged (Run A).
- **Run C, the non-Cloudflare server:** MediaMTX (`fixtures/mediamtx`, v1.21.1, `scripts/soak/mediamtx-soak.yml`,
  WHEP at 127.0.0.1:8889). It needs an HEVC publisher; neither exists yet:
  1. **Preferred: a duplicated "MediaMTX Local HEVC" OBS profile** (from MediaMTX Local, VT HEVC `main10`, P010,
     1 s keyframes, no B-frames), with its row added to `OBS_TEST_PROFILES.md` before first use. It keeps WHIP ingest,
     so the server's WebRTC-to-WebRTC path is what is tested, as on Cloudflare.
  2. **Fallback: ffmpeg (present, no install)** sending HEVC Main 10 over RTSP or SRT to MediaMTX, read over WHEP. Ingest
     is then not WHIP, so MediaMTX repacketizes; a weaker test of the same receive path.

  Run the probe against it first (its answer's fmtp), then the full path. Also an H.264 publisher to MediaMTX for the
  fallback.
- **Gate:**
  - HEVC and H.264 publishers each play on Cloudflare and on MediaMTX.
  - NACK arming follows each server's actual answer (logged).
  - No server name appears in any branch.

#### Stage 4 results (2026-12-26, on `520851c`, uncommitted)

**Status: built, every local check met. HEVC over WHEP is on in every build, and `MANIFOLD_WHEP_HEVC` is gone. Cloudflare with the new
offer: passed 2026-12-26, below. Open: an OBS to MediaMTX HEVC run.**

**What changed**
- **F4:** payload types, `nack`, `nack pli` and `sprop-max-don-diff` come from the raw answer (`WHEPVideoAnswer`), per codec. Repairs are asked for only if the server agreed to them for the codec that arrives.
- **Offer:** one video line, in every build: H265 Main (101), H265 Main 10 (100), H264 (96). **VP8 and VP9 are no longer offered**, against the plan above: Manifold cannot decode them (`BUGS.md`).
- **Codec:** from the first video packet's payload type, as in Stage 3. 8 packets in a row of the other codec end the session with "The sender changed from …".
  The same codec under another number is followed.
- **Waits have words** (`WebStreamPictureWatch`): no video at all, waiting for the first keyframe, and waiting for the next one after a loss. **A long wait for a
  keyframe no longer ends the session:** the 15 s stop is now counted from the last frame to arrive, not the last one decoded.
- **"Part of the stream was lost…"** is raised after 5 s without a new picture while video still arrives (checked once a second), goes at the next decoded picture,
  and is raised at most once a minute.
- No branch names a server.

**Negotiation, through local MediaMTX with the offer rewritten on the way, and a local test server for what MediaMTX can't do.** Packets were lost on purpose where repairs are listed.

| Case | Result |
|---|---|
| Answers H.264 only | Plays. Repairs on for H.264 only |
| Answers H.265 only | Plays. Repairs on for H.265 only |
| Other numbers (H.265 on 45, H.264 on 126) | Both play. 28 of 28 lost packets repaired, each codec |
| Numbers swapped (H.265 on 96, H.264 on 101) | Both play. H.265: 28 of 28 repaired; H.264 ran without loss |
| No repair support | Both play. 19 packets lost, **0 repairs asked for** |
| Sender changes codec, either way, same SSRC or a named one | "The sender changed from …", session ends |
| The same, on an SSRC the answer didn't name | Not seen by Manifold: "The stream stopped sending video…" after 15 s (`BUGS.md`) |
| Same codec moves to another number | Followed; 435 of 435 frames decoded |
| First keyframe 9 s late, each codec | Waiting message, gone at the keyframe |
| Loss, then 20 s without a keyframe | HEVC: "Part of the stream was lost…", held, resumed at the keyframe. H.264: 867 of 867 decoded, no message |
| Connected, nothing sent, then video | "…no video is arriving…", gone when it came |
| Video line declined | "…the server isn’t sending video Manifold can play…" |

**Codes, local MediaMTX.** HEVC 4:2:0 and 4:2:2, each SDR, PQ and HLG, and H.264 10-bit 4:2:2 and 8-bit 4:2:0:
- **Byte-identical to `520851c`, 8 of 8:** PNG, v210, float export, display readback, and the waveform and parade histograms. `520851c` ran with its HEVC variable on.
- **Against the stored codes:** the seven 10-bit streams read 0 codes off in the v210 export and in an SDI capture, with the scopes within 0.05 points. The 8-bit stream is 2 ten-bit codes off,
  on both builds: half an 8-bit step, from rounding the test patches to 8 bits.

**Gates:** `swift test`, the C harness, Profile and Release builds with no new source warnings, the spelling and log-gate checks. The file-identity rule does not apply:
`MetalVideoRenderer`, `PassthroughShader` and `ChromaFormat` are untouched.

**Still open**
- ~~**Cloudflare with the new offer**, HEVC SDR, HEVC PQ and H.264.~~ Done 2026-12-26, below.
- **A codec change that reaches an open Cloudflare session.** Not seen in the live check: OBS was away longer than the 15 s stop.
- **OBS to MediaMTX over WHIP with HEVC** (Run C's preferred form). The runs here published with ffmpeg over SRT.

Evidence: `~/Code/_scratch/manifold-hevc-stage4`.

#### Stage 4 live check over Cloudflare (2026-12-26, `b93b748`)

**In short:** Cloudflare accepts the new offer, and HEVC PQ, HEVC SDR and H.264 all play in a normal launch with no environment variables. Nothing was lost, skipped
or frozen. Switching OBS from H.264 to HEVC ended the session with the "stopped sending" message, and connecting again played HEVC.

OBS at 1080p23.976 on the profile named, its log matching the profile's row each time. SDI output off.

| | HEVC PQ (WHIP Cloudflare HEVC PQ) | HEVC SDR (WHIP Cloudflare HEVC) | H.264 (WHIP Cloudflare) | HEVC SDR, after the codec change |
|---|---|---|---|---|
| Connected for | 4 min | 4 min | 24.5 min (the 4 min planned, then waiting for the change) | 1 min |
| Codecs the answer kept | H265 pt 101, H264 pt 96 | the same | the same | the same |
| Codec that arrived | HEVC, pt 101 | HEVC, pt 101 | H.264, pt 96 | HEVC, pt 101 |
| Repairs agreed (`nack`, `nack pli`) | yes, both codecs | yes, both | yes, both | yes, both |
| Packets, missing | 169,252, 0 | 166,593, 0 | 966,471, 0 | 40,937, 0 |
| Frames received, decoded | 5,832, 5,818 | 6,025, 6,008 | 34,882, 34,871 | 1,459, 1,454 |
| Decode errors, skipped, freezes | 0, 0, 0 | 0, 0, 0 | 0, 0, 0 | 0, 0, 0 |
| Buffer (`[WHEP-FLOW]`, every 10 s), median, lowest, s | 0.281, 0.267 | 0.285, 0.222 | 0.285, 0.228 | 0.282, 0.276 |
| Waveform header | luma Rec. 2020 · PQ (nits) | luma Rec. 709 (10-bit) | luma Rec. 709 (10-bit) | luma Rec. 709 (10-bit) |

- **Every frame not decoded came before the session's first keyframe.**
- **The answer keeps one H.265 line, pt 101, `profile-id=1`,** and drops the Main 10 line (pt 100). Main 10 arrives on it and decodes, as in F2.
- **No repair was needed,** so these runs show only that repairs were agreed. Repairs themselves: Stage 3b's live check.
- **Codec change.** OBS stopped at 12:56:01 and was back on HEVC at 12:56:33. At 12:56:17 the 15 s stop ended the session: "The stream stopped sending video (the broadcaster may have
  ended it). Connect again when the broadcast is back." Connecting again in the same launch played HEVC.
- **"The sender changed from H.264 to HEVC…" was not exercised.** The session had ended before HEVC started. Whether Cloudflare would pass a faster change to an open
  session is not known.
- **Start-up color:** the stream's codes reached the window 2 to 3 presents after the first picture, which drew PQ as Rec. 709 SDR for about 0.12 s. Already open in `BUGS.md`
  ("WHEP and HLS draw their first frames before…"), with the figures. **Fixed 2026-12-26, uncommitted:** each color change now travels with its first frame. Locally, 0 wrong frames
  over WHEP, SRT, HLS and NDI, and SDI switches to HDR once. Not repeated over Cloudflare.

Evidence: `~/Code/_scratch/manifold-hevc-live5`.

### Stage 5 — Loss and latency verification. ~1 session

- **Loss:** the Run C Wi-Fi method (`WHEP_LOADED_NETWORK_FINDINGS.md` §8), HEVC and H.264 at the same 6 Mbps, same
  path. Compare skipped AUs, repairs used in time, frames to screen. Fragment exposure per frame should
  be close to H.264's (both are FU-dominant).
- **Repairs over a longer round trip (added 2026-12-25):** repeat the live check's drop plan (`MANIFOLD_WHEP_DROP_PLAN=30:0,210:20,120:30x2-12,120:200x1-4`,
  Stage 3b's live check) on local MediaMTX with 50, 100 and 150 ms of added round-trip delay, for HEVC and H.264. The delay must cover the
  requests as well as the media. For each: repaired in time, given up on, resend time, frames skipped, freezes, buffer. **Report where repairs
  stop arriving in time.** Cloudflare's round trip was about 5 to 7 ms, so neither live run says anything about a distant server. The retry timing (40 ms, two
  retries) stays as it is until this has run.
  **Done 2026-12-26, below.**
- **Latency:** the §7 method against a browser, HEVC vs H.264 at the same cushion. Expected parity: no reordering (F5), the
  same 90 kHz timeline, 10-bit decodes straight to `x420` (no 8-bit promote).
- ~~Freeze or tear, for HEVC.~~ Decided 2026-12-24 without the comparison: Stage 3b.
- **A reordering sender** (`max_num_reorder_pics` > 0), to decide whether Stage 1's refusal can become play. Today's
  WHEP path assumes decode order is output order for H.264 too; Cloudflare broke on B-frames before (§13.4).
- **Gate:** written findings; the refusal kept or lifted by decision.

**Total: about 6 sessions plus attended runs.**

#### Stage 5 round-trip results (2026-12-26, local MediaMTX, the Stage 4 build)

**In short: with the 0.30 s buffer, every repair arrives in time up to a 200 ms round trip, for both codecs. At 250 ms the buffer runs dry for a moment. At 300 ms about a third
of repairs (H.264) or more (HEVC) are too late, and at 350 ms all are.** The limit is the size of the buffer, not the codec or the retry timing.

**Method.** The live check's drop plan, 480 s, at 0, 50, 100 and 150 ms of added round trip. One relay delays the media and the requests alike, half each way. 720p30 clips at about 6 Mb/s with
a keyframe a second, sent by ffmpeg. All runs side by side, and the Mac's load stayed at 3 to 7. Each cell is HEVC, then H.264.

| Added round trip, ms | 0 | 50 | 100 | 150 |
|---|---|---|---|---|
| Packets dropped, all of them resent | 580, 561 | 580, 561 | 580, 561 | 576, 561 |
| Waits repaired in time | 188, 186 | 187, 185 | 187, 184 | 186, 186 |
| Waits given up on | 0, 0 | 0, 0 | 0, 0 | 0, 0 |
| Back after the first request, longest, ms | 2, 2 | 69, 69 | 110, 111 | 163, 159 |
| Frames skipped | 0, 0 | 0, 0 | 0, 0 | 0, 0 |
| Freezes | 0, 0 | 0, 0 | 0, 0 | 0, 0 |
| Buffer (`[WHEP-FLOW]`), lowest, s | 0.254, 0.247 | 0.183, 0.196 | 0.150, 0.147 | 0.093, 0.093 |

The median buffer was 0.284 to 0.291 s in every part of every run. H.264 on `520851c` at 0 ms gave the same result (561 dropped, 186 waits repaired, 0 skipped).

**Past the plan, to find the limit:** the rough part only (0.2% losses of 1 to 4 packets), 60 s, about 76 losses each.

| Added round trip, ms | 200 | 250 | 300 | 350 |
|---|---|---|---|---|
| Waits repaired in time | 77, 75 (all) | 77, 75 (all) | 46 of 76, 51 of 75 | 0, 0 |
| Frames skipped | 0, 0 | 0, 0 | 38, 36 | 77, 82 |
| Freezes from refused frames | 0, 0 | 0, 0 | 25, 0 | 40, 5 |
| Times the buffer ran dry, longest | 0, 0 | 17, 22 (34 ms) | 63, 78 (1.08 s, 75 ms) | 39, 66 (1.88 s, 0.81 s) |

- **HEVC pays more past the limit:** a skipped frame freezes it until the next keyframe (up to 1.84 s here), where H.264 mostly shows damage.
- **A distant server needs a larger buffer.** Not changed; the target stays 0.300 s.
- **The retry timing is still 40 ms, twice.** It isn't what limits repairs. Its cost: from 100 ms every lost packet is asked for three times before the first answer can arrive (at 50 ms, about twice).
- **Not covered:** jitter or a varying round trip, a real distant server, 1080p, and a link that is also congested.

Evidence: `~/Code/_scratch/manifold-hevc-stage4` (`rtt.txt`, `rtt2.txt`).

### A/V sync run (2026-12-26, local MediaMTX, on `b45b9ec` with the start-up color fix)

**In short: HEVC keeps the same sync as H.264.** Over WHEP all six clips agree within 4 ms, and on SDI the codec makes no more than 0.7 ms of difference. The run also found two older faults
that have nothing to do with the codec: sound on SDI over WHEP misses a correction, and the computer's sound over SRT swings by about ±10 ms.

**Method.** The 24p sync clip as H.264 SDR and as HEVC (Main 10) SDR, PQ and HLG, with SDR white placed at 203 and at 300 nits as OBS would. ffmpeg sent them through MediaMTX with Opus (WHEP) or
AAC (SRT), SDI output on at 1080p24. Calibrate Sync was run from its own sheet, one connection per figure. The card's own input recorded SDI. Positive = sound late.

**Calibrate Sync over WHEP, ms** (computer's sound)

| Clip | Result | Against H.264 | Flash level, of full scale | Flashes, beeps |
|---|---|---|---|---|
| H.264 SDR | +58.2 | | 0.92 | 10, 10 |
| HEVC SDR | +58.8 | +0.6 | 0.92 | 10, 10 |
| HEVC PQ, 203 nits | +57.6 | −0.6 | 0.56 | 11, 10 |
| HEVC PQ, 300 nits | +57.6 | −0.6 | 0.60 | 10, 10 |
| HEVC HLG, 203 nits | +59.2 | +0.9 | 0.70 | 17, 17 |
| HEVC HLG, 300 nits | +61.9 | +3.7 | 0.76 | 10, 10 |

- **All within the 5 ms asked for.** The ~58 ms itself comes from the local server's clock reports, not from the clip, and is the same for every codec.
- **Every flash was found.** The detector's threshold is 0.50, so PQ at 203 nits passes with little to spare. Below about 103 nits it would not (`BUGS.md`).
- **Known offset, found.** In one HEVC connection the sound was moved 80 ms late partway through: +58.8 ms before, +138.3 after, a change of **79.4 ms**.
  A first try, with the offset on a separate connection, read +151.2, which is 92 to 93 ms over the baseline. The server's reported line differs between connections, so that try couldn't be exact.

**Flash to beep on SDI, ms** (sound to SDI)

| | H.264 SDR | HEVC SDR | HEVC PQ | HEVC HLG |
|---|---|---|---|---|
| SRT | +0.2 | +0.2 | +0.2 | not run |
| WHEP | −4.2 | +21.1 | +21.3 | −37.7 |
| WHEP, less what that connection's raw timestamps say | −2.9 | −2.4 | −2.3 | −2.2 |

- **The WHEP spread isn't the codec.** Each connection gets its own raw timestamps, and SDI didn't apply the sender's correction for them. **Fixed the same day:** SDI and the computer now agree within
  2.5 ms on 16 connections (`BUGS.md`, *WHEP: sound on SDI ignores the sender's clock reports*).

**The SRT cross-check did not meet 5 ms, for either codec.** H.264 read +7.9, +8.6 and +7.9. HEVC SDR read −6.2 and +9.0, and once gave no figure. HEVC PQ read +5.6 and −10.4. The stream itself is right
(flash and beep within 0.35 ms, and +0.2 ms on SDI). The computer's sound is what swings. New entry in `BUGS.md`.

**Not covered:** OBS as the sender, Cloudflare, and other frame rates.

Evidence: `~/Code/_scratch/manifold-colorstart` (`runs/cal_*`, `runs/sdi_*`, `split.py`, `wire.py`).

## 5. Not established

- **Who writes `profile-id=1`:** OBS's WHIP offer or Cloudflare (F2).
- ~~Whether OBS sends HDR10 SEI on the PQ stream.~~ Answered by Stage 3's Run B: none arrived. Whether OBS leaves it out or Cloudflare
  removes it was not checked.
- **Whether Cloudflare forwards PLI to OBS, or OBS acts on it** (F7). A long-keyframe run settles it, as in `BUGS.md`'s
  PLI entry.
- **Cloudflare with a reordering HEVC publisher.** B-frames broke its H.264 path in the past (§13.4).
- **Other servers' answers:** MediaMTX (Run C), others.
- **4:2:2 HEVC over WHEP:** VideoToolbox decodes it (`HEVC SRT 422`), but no WHIP publisher was tried.
- **The first probe ran at 2 s keyframes**, not the 1 s the profiles now use (`OBS_TEST_PROFILES.md`, keyframe history).
  Nothing in §2.1 depends on it.
