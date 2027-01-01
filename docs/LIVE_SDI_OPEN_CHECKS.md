# SDI and live-stream checks still owed

**Collected 2026-12-27** from every doc in the repo: each SDI or live-stream check marked deferred, never run, or never
re-measured. **Run on 2026-12-28 where one Mac could do it;** the results come first. Dates are when the check was recorded; "(git)" means the text gives no date
and it comes from the commit. "Resolve workstation": no doc records any of its SDI checks as run. Line numbers are as of 2026-12-27.

**Why the list exists:** NDI sound on SDI was silent from 0.9.3 to 1.0 while `docs/BUGS.md` said to re-measure it first.
*#NDI-AUDIO*, the check that would have caught it, is closed (`docs/BUGS.md`) and is not listed. `scripts/live-sync/run.py` now
covers sync and silence for a file, NDI, HLS, SRT and WHEP on local senders. It does not cover real networks, third-party
senders, offsets moved by hand, or anything by ear.

## Run 2026-12-28 (20)

Unattended, on `f2f9134`, on this Mac with the card's output cabled to its own input. Every limit was written down before its run. "Where" is the line that asked for the check, as of 2026-12-27.
What still needs Robbie is in `LIVE_SDI_ATTENDED_CHECKLIST.md`, grouped by equipment.

**WHEP and SRT delay against 1.0** (sender to picture, medians in ms, about 120 of it the test's own link to the server; connections per build in brackets):

| | SRT, window: 1.0 → now | SRT, SDI | WHEP, window | WHEP, SDI |
|---|---|---|---|---|
| 23.976 | 655 → 657 (7) | 833 → 833 (7) | 498 → 501 (10) | **684 → 692** (10) |
| 24 | 654 → 654 (2) | 830 → 834 (2) | 501 → 501 (2) | 659 → 680 (2) |
| 25 | 657 → 660 (18) | 827 → 829 (12) | **495 → 500** (15) | 660 → 656 (3) |
| 29.97 | 631 → 625 (2) | 776 → 761 (2) | **487 → 491** (10) | 631 → 632 (10) |
| 59.94 | 574 → 576 (3) | 640 → 640 (3) | 473 → 473 (3) | 532 → 534 (3) |

No SRT difference is proven: the closest look, 18 connections a build at 25p, gave +2.1 ms to the window (p = 0.11), so a difference of about 2 ms can't be ruled out. WHEP is a few ms slower at the rates in bold, which breaks the rule (`BUGS.md`). WHEP to SDI moves by up to a frame from one connection to the next on both builds, so two connections at 24p prove nothing.
WHEP HEVC, which 1.0 could not play, is as quick as H.264: 493 to the window and 660 to SDI at 25p, 472 and 536 at 59.94.

| Asked | Check | Result | Measured | Where |
|---|---|---|---|---|
| 2026-10-05 | Whether clicking the timeline puts a wrong picture on SDI briefly, or only a wrong timestamp. Marked CHECK BEFORE RELEASE. | **FAIL** | A wrong picture, not only a wrong timestamp. H.264 only: 24 of 80 clicks at 23.976 playing, 14 of 80 paused; 7 of 80 at 59.94 playing, 0 of 80 paused. ProRes and DNxHR MXF clean. `BUGS.md` | docs/BUGS.md:9230 |
| 2026-12-26 | How often a live picture slips a frame on SDI in normal use (no input capture), moving the sound for about 20 s. | **FAIL** | Numbered pictures at 59.94, 10.5 minutes each: repeats and skips SRT 1,421 / 1,418, WHEP 1,205 / 1,204, NDI 3,666 / 3,661, a file 1 / 0. 1.0 does it too. `BUGS.md` | docs/BUGS.md:8683 |
| 2026-10-26 | SDI frame cadence of a live source with the window hidden, covered or minimized; and picking live frames by time. | **PASS** | Hidden and covered: 0 repeats, 0 skips. Minimized: no worse than visible (0 and 3 repeats a minute against 8 and 18). The first minimized run had 55, which is the picture fault above, not the window. A file, minimized: 0 repeats, 0 skips | docs/SDI_OUTPUT_TIMING.md:85 |
| 2026-10-09 | SRT with a pulldown stream (23.976 coded, 29.97 declared): is the detected rate, and so the SDI mode, right? | **FAIL** | 29.97 declared, 23.976 measured: SDI stays 1080p29.97. 23.976 declared: right. `BUGS.md` | docs/BUGS.md:7951 |
| 2026-12-26 | Calibrate Sync on a PQ stream with white below about 103 nits: it should miss the flash. | **FAIL** | As predicted: no flash found at 100 or 80 nits. 203 nits works, PQ and HLG. `BUGS.md` | docs/BUGS.md:8709 |
| 2026-10-10 | SRT start-up with bframes 16 at a low bit rate (`b16at15`), which may reach the 5 s cap. | **FAIL** | Starts in under 5 s, but SDI sound stays 100 ms early. The stream reorders 1.2 s of pictures and the buffer stops at 1.0 s; the log says so, the user is not told. MediaMTX refuses this stream, so it was sent straight from ffmpeg. `BUGS.md` | docs/BUGS.md:8064 |
| 2026-11-10 | Extra SDI delay when the source is slower than the output (24p or 30p on 59.94): inferred from the code. | **MARGINAL** | SRT on 1080p59.94: 24p −5.1, −4.8, −4.4 ms, 29.97p −5.3, 25p +3.1. The limit was ±5. Sound a third of a frame early at most | docs/CARD_CLOCK_FINDINGS.md:1240 |
| 2026-10-01 | A sound-offset change made while a stream is stalled or recovering, live; and the offset with the resampler pinned. | **PASS, but NDI** | Inside a 2 s stall: SRT within 4.3 ms of the new offset; WHEP 0.1 and 0.5, after one 8.2; NDI 8.2 and 6.2 ms short (limit 5), and its own estimate of the sender wanders by that much. With the resampler pinned, all three refuse the change and say so | docs/AUDIO_RESAMPLER_DESIGN.md:4441 |
| 2026-09-30 | MediaMTX with `useAbsoluteTimestamp: true` on a session whose received timestamps are already right. | **PASS** | SDI and computer 3 ms apart; SDI moved 0.1 ms in 5 minutes | docs/AUDIO_RESAMPLER_DESIGN.md:8773 |
| 2026-10-05 | 2b: at a large offset (about +200 ms), SDI sound moves by the same amount as the computer's. | **PASS** | +200 ms asked: SDI moved 198 to 201 on all three, the computer 192 to 200 | docs/AUDIO_RESAMPLER_DESIGN.md:5631 |
| 2026-10-05 | 2c: move live sound earlier until SDI runs short (past about -30 ms on NDI), and listen. Measured on 2026-12-26 for WHEP (clean) and SRT (breaks up at 59.94); not for NDI, and no listening check. | **PASS** | NDI at 59.94 and 25: every step to −30 ms is right with no short read; −40 is refused | docs/AUDIO_RESAMPLER_DESIGN.md:5645 |
| 2026-10-05 | 2d: after a live session with an offset, a file on SDI plays with no leftover offset. Log clean; no verdict. | **PASS** | File at +0.3 ms, no offset line | docs/AUDIO_RESAMPLER_DESIGN.md:5677 |
| 2026-10-09 | DeckLink Follow source with an HEVC stream over SRT: one attended click. | **PASS** | Right mode at 23.976, 25 and 59.94 | docs/BUGS.md:61 |
| 2026-12-26 | HEVC HLG over SRT: flash to beep on SDI. | **PASS** | +0.3 ms | docs/HEVC_WHEP_PLAN.md:859 |
| 2026-09-26 | Whether the picture shows before the sound when a stream connects: record the first flash and beep at the device. | **PASS** | On SDI: sound starts 0.20 s after the picture on SRT, 0.15 on WHEP, 0.14 on NDI (three runs). Not recorded on the computer | docs/AUDIO_RESAMPLER_DESIGN.md:2169 |
| 2026-11-01 | Display-link fix with two windows, one feeding SDI while the other is scrubbed; and window fix (a) on MediaMTX WHEP. | **PASS** | A file on SDI while another window was scrubbed 129 times: 0 repeats, 0 skips. MediaMTX WHEP at 59.94: 60 pictures a second in the window, none held or refused | docs/DISPLAY_LINK_PER_WINDOW_PLAN.md:530 |
| 2026-09-18 | HLS sound by ear in the app, and sliding-window live playlists. HLS has since run in the app and on SDI; no long live playlist is recorded. | **PASS** | Live playlist, 3 minutes: +21.1 to +21.2 ms on SDI in six readings, the +21.3 that the clip itself carries (`scripts/live-sync/README.md`). An earlier run read +10.5 to +24.1 with 6 short reads; the rerun didn't show it. Not judged by ear | docs/BUGS.md:17369 |
| 2026-09-22 | The SRT reconnect fix "not yet through a real session". SRT has been used many times since. | **PASS** | Sender stopped and restarted, reconnected: still playing after 60 s, +0.3 ms | docs/BUGS.md:10574 |
| 2026-09-26 | Step 4d leftovers. The 2026-09-28 soaks cover most; the pinned back-out switch in the app is not recorded as run. | **PASS** | The pinned switch plays on SRT, WHEP and NDI and refuses an offset with its message | docs/AUDIO_RESAMPLER_DESIGN.md:2459 |
| 2026-11-20 | A soak of a 25p file on a 1080p59.94 output (case C6). | **PASS** | 60 minutes, 63 Plays and 63 seeks: 0 late, 0 dropped, no freeze, no sound stop. Every picture held 2 or 3 card frames, 83,800 of them, except at a seek, a Play or the file's loop. A 59.94 file for 60 minutes: PASS on the release soak's own report | docs/BUGS.md:3262 |

## Still open (47)

| Date recorded | Check | State in the docs | Where |
|---|---|---|---|
| 2026-08-25 (git) | NDI on the second Mac (over a real network): never connected, because that Mac had no NDI runtime. | never run | docs/WHEP_LOADED_NETWORK_FINDINGS.md:696 |
| 2026-08-25 (git) | Whether asking for lost WHEP packets again improves the picture on real Wi-Fi loss: repeat Run C on the MacBook Air. Planned again for HEVC against H.264 on 2026-12-24. Simulated loss and round trips have been run; the Wi-Fi comparison has not. | never run | docs/WHEP_LOADED_NETWORK_FINDINGS.md:799, docs/WHEP_LOADED_NETWORK_FINDINGS.md:839, docs/HEVC_WHEP_PLAN.md:777 |
| 2026-09-23 | MediaMTX (SRT and WHIP/WHEP) across a real link between two machines: every run is loopback. | never run | docs/BUGS.md:10056 |
| 2026-09-24 | Whether SRT or an audio-only restart can start the sound mirror against a clock that is already running, and what offset results. | **SRT reconnect run 2026-12-28:** +0.3 ms before and after. An audio-only restart is still never measured | docs/AUDIO_RESAMPLER_DESIGN.md:1738, docs/BUGS.md:10510 |
| 2026-09-25 | WHEP with injected packet loss on MediaMTX and Cloudflare, recorded at the device: do the 20 ms holes in the sound go away? Waits for the concealment fix. | never run (fix not built) | docs/BUGS.md:10302 |
| 2026-09-26 | Which side makes OBS hang when Manifold disconnects from local SRT: disconnect an ffmpeg caller from the same OBS listener. | never run | docs/BUGS.md:10134 |
| 2026-09-27 | Whether a server passes on, and a sender obeys, a WHEP keyframe request: Chrome as the publisher, other servers, and which half of OBS to Cloudflare drops it. | never run | docs/BUGS.md:10086, docs/AUDIO_RESAMPLER_DESIGN.md:2636, docs/HEVC_WHEP_PLAN.md:878 |
| 2026-09-28 | NDI sync at the device with a sender that is not OBS, to show whether the remaining +22 ms is OBS's, and with OBS / DistroAV on the shipped timecode hold. A home-made SDK sender read -0.67 ms on 2026-10-05; OBS / DistroAV has not been re-read. | partly run | docs/BUGS.md:9868, docs/BUGS.md:9884, docs/AUDIO_RESAMPLER_DESIGN.md:3153, docs/BUGS.md:9114 |
| 2026-09-28 | HLS sync on the computer's sound inside Manifold (criterion 11). On 2026-12-26 two other players stood in for it. | deferred, never measured | docs/AUDIO_RESAMPLER_DESIGN.md:3254, docs/AUDIO_RESAMPLER_DESIGN.md:4231, docs/BUGS.md:8618 |
| 2026-09-29 | SRT sound from a real sender that packs several AAC frames together (vMix, Wirecast or a hardware encoder). | never run | docs/AUDIO_RESAMPLER_DESIGN.md:3924, docs/BUGS.md:9373, docs/BUGS.md:9424 |
| 2026-09-29 | Cloudflare SRT mutes: repeat the original reference-noise test (9 mutes in 20 min) with the starvation hold in. | never re-measured | docs/BUGS.md:9788 |
| 2026-09-29 | Cloudflare SRT drift: publish a single-clock clip with ffmpeg and record 25 min, to tell OBS's drift from Cloudflare's. | never run (waited for an ingest URL) | docs/AUDIO_RESAMPLER_DESIGN.md:7847, docs/AUDIO_RESAMPLER_DESIGN.md:7868 |
| 2026-09-29 | Which side caused the 4 s WHEP pause over Cloudflare: watch the same stream in a second receiver when it recurs. | never run | docs/BUGS.md:9839, docs/BUGS.md:9862 |
| 2026-09-30 | The starvation hold on WHEP and NDI, with stalls forced; and any stall in a Release build. SRT was done. | **partly run 2026-12-28:** after the sender stops for 1–2 s, WHEP and SRT sound on SDI breaks up for 15 to 35 s (`BUGS.md`); NDI is back in 0.7 s. If the server stalls instead, under 1 s. Still owed: a Release build | docs/AUDIO_RESAMPLER_DESIGN.md:8089, docs/AUDIO_RESAMPLER_DESIGN.md:7971 |
| 2026-09-30 | OBS WHIP drift at frame rates other than 23.976, above all 59.94 (worked out as -111 ppm). | never measured (arithmetic only) | docs/AUDIO_RESAMPLER_DESIGN.md:8862, docs/BUGS.md:9619, docs/AV_SYNC_FINDINGS.md:939, docs/WHEP_TIMESTAMP_ROBUSTNESS.md:16 |
| 2026-10-01 | The 25, 50 and 59.94 sync clips looped in OBS as a live source (only 23.976 has been). | never run | docs/AUDIO_RESAMPLER_DESIGN.md:6203 |
| 2026-10-05 | 2a: with live sound on SDI, step the audio offset; each change should crossfade with no click or gap. Log clean; no verdict by ear. | **measured 2026-12-28, ear still owed:** no gap on any. WHEP clean. NDI: small breaks in the second after a step (0.6 a second, up to 0.24 of full scale). SRT: 3.8 small breaks a second all the time, not from the steps | docs/AUDIO_RESAMPLER_DESIGN.md:5584, docs/AUDIO_RESAMPLER_DESIGN.md:5586, docs/AUDIO_RESAMPLER_DESIGN.md:5621, docs/AUDIO_RESAMPLER_DESIGN.md:5673, docs/AUDIO_RESAMPLER_DESIGN.md:4432 |
| 2026-10-05 | File sound on SDI after the dropout fix, on the Resolve workstation: sync at the device and a listening check. Sync has since been measured on the wire on the Mac Studio (-0.09 ms, 2026-12-26). | deferred; partly run since | docs/BUGS.md:9143, docs/BUGS.md:9197, docs/AUDIO_RESAMPLER_DESIGN.md:6559, docs/USER_GUIDE_SYNC.md:601, docs/release-notes/0.9.0-changelog.md:83, docs/BUGS.md:613 |
| 2026-10-05 | What the computer plays, recorded after the same fix, and an AAC file on the FFmpeg path to SDI. | AAC on the FFmpeg path: **PASS 2026-12-28**, +0.3 ms, same as its PCM twin. The computer recording is still owed | docs/AUDIO_RESAMPLER_DESIGN.md:6536, docs/AUDIO_RESAMPLER_DESIGN.md:6576 |
| 2026-10-06 | Cloudflare WHEP: whether the -62 ms calibration reading is what is heard at the device; and whether an OBS restart needs a new calibration. | never run | docs/AUDIO_RESAMPLER_DESIGN.md:7763, docs/USER_GUIDE_SYNC.md:594, docs/USER_GUIDE_SYNC.md:595 |
| 2026-10-06 | HLS stepping between a 601 and a 709 rendition: the scope headers as drawn, and only one frame under the old color. | **partly run 2026-12-28:** 0 of 3,116 frames under the wrong color, and the header went to Rec. 601. The step back to 709 did not happen, so it is still owed | docs/BUGS.md:8188, docs/BUGS.md:8195 |
| 2026-10-09 | Live interlaced streams, field-coded ones included, confirmed on an SDI analyser or monitor. | never measured | docs/BUGS.md:7879, docs/BUGS.md:7926, docs/INTERLACED_FINDINGS.md:307 |
| 2026-10-11 | Whether the 78 ms on OBS's HDR path is OBS's or Manifold's: calibrate an HEVC SRT stream for at least 120 s from a sync-only scene. | partly run 2026-11-02 | docs/BUGS.md:1883, docs/BUGS.md:1910 |
| 2026-10-22 | S7-5: a reference monitor on SDI and HDMI switches to PQ, HLG and SDR by itself and shows the HDR metadata. The signal itself was measured by loopback. | partly run; monitor half open | docs/BUGS.md:254, docs/COLOR_MANAGEMENT_FINDINGS.md:7201, docs/COLOR_MANAGEMENT_FINDINGS.md:7252 |
| 2026-10-23 | On SDI, whether a color change really arrives one frame before its picture: needs an SDI analyser or the reference monitor. | never run | docs/BUGS.md:5129, docs/BUGS.md:5142 |
| 2026-10-25 | HDMI HDR: HLG, PQ to HLG or SDR, and the one-frame dropout on a color change, repeated on a second Mac and on the LG. | parked, never re-measured | docs/BUGS.md:5058, docs/BUGS.md:5063, docs/BUGS.md:5104, docs/HDMI_HDR_SIGNALLING_DECKLINK.md:139, docs/HDMI_HDR_SIGNALLING_DECKLINK.md:140 |
| 2026-10-26 | SDI output past the point where the displays go to sleep. A keep-awake was added the same day; this Mac never sleeps its displays. | never run | docs/BUGS.md:606, docs/SDI_OUTPUT_TIMING.md:116 |
| 2026-10-26 | Extra SDI delay when the main display runs at 60 Hz (worked out as +8.3 ms). The 60 Hz runs of 2026-11-02 counted repeats and skips on SDI, not delay. | never measured | docs/SDI_OUTPUT_TIMING.md:97 |
| 2026-10-26 | Switching DeckLink device while output runs: the old one should end on black. | never run | docs/BUGS.md:4865 |
| 2026-10-27 | Interlaced files on a reference monitor over SDI: motion right on top-field-first, judder on bottom-field-first. | partly run; monitor half open | docs/BUGS.md:287, docs/INTERLACED_FINDINGS.md:347, docs/INTERLACED_FINDINGS.md:751 |
| 2026-11-03 (git) | Audio-only files on SDI: the card in interlaced modes, and a 30-minute listening check. The rest was checked by eye over HDMI on 2026-11-14. | 1080i50 and 1080i59.94: **PASS 2026-12-28**, no break in 69 s. The 30-minute listening check is still owed | docs/STILLS_AND_AUDIO_ONLY_PLAN.md:502, docs/STILLS_AND_AUDIO_ONLY_PLAN.md:504, docs/CARD_CLOCK_FINDINGS.md:2293 |
| 2026-11-06 | A genlocked DeckLink card (house reference): its rate, and sync on it. | never run (no reference signal) | docs/BUGS.md:38, docs/CARD_CLOCK_FINDINGS.md:254, docs/CARD_CLOCK_FINDINGS.md:430, docs/release-notes/1.0.md:61 |
| 2026-11-06 | How an open card input changes the output clock, with the loop cable out or another app using the input. | never run | docs/CARD_CLOCK_FINDINGS.md:251, docs/CARD_CLOCK_FINDINGS.md:252 |
| 2026-11-06 | T12: 30 min of file sound on the computer with SDI output on, recorded for drift and dropouts. The later attended recordings were short. | never run | docs/CARD_CLOCK_FINDINGS.md:424 |
| 2026-11-10 | The computer's sound follows a change of default output device while SDI output runs: attended listening check. | never run | docs/SDI_AUDIO_NIGHT7.md:307, docs/BUGS.md:6206 |
| 2026-11-12 | 100 output restarts at 59.94 with a card input open on a separate sub-device, to see whether the silent start gets rarer (it also happens with the input closed: `CARD_CLOCK_FINDINGS.md` §10.32). | never run | docs/ROADMAP_IDEAS.md:81 |
| 2026-11-14 | The computer's sound against the SDI picture, as an absolute figure at both connectors. `K` is set from reported latencies. | tried twice, never measured; owed after release | docs/BUGS.md:4270, docs/CARD_CLOCK_FINDINGS.md:2092, docs/CARD_CLOCK_FINDINGS.md:2021 |
| 2026-11-17 | What a picture-freeze recovery does to the computer's sound; and a real one on SDI with the card lock off. | never measured | docs/PICTURE_FREEZE_AUDIT.md:293, docs/PICTURE_FREEZE_AUDIT.md:292 |
| 2026-11-18 | Card pull with a late swap that should hold a frame (P4, P5), with a two-period stall, and during a large backup copy. | **partly run 2026-12-28:** two 20 GB copies on the internal disk (17 s and 8 s) during the 25p soak above: 0 late, 0 dropped. A long copy to the NAS, and P4 and P5, are still owed | docs/CARD_PULL_MARGIN.md:1027, docs/CARD_PULL_MARGIN.md:2247, docs/CARD_PULL_MARGIN.md:2258 |
| 2026-11-20 | The restart that brings SDI sound back when the card stops asking for it: never met a real stop. Also 59.94 SDI with plain B off. | never exercised | docs/BUGS.md:3336, docs/BUGS.md:3372 |
| 2026-12-18 | DeckLink callback stalls with the card in another slot or another Mac. | never run | docs/BUGS.md:4266 |
| 2026-12-24 | Move the window between displays while SDI output starts, runs and stops on a live stream; and repeat the long plain-B soak after that fix. | never run | docs/BUGS.md:2666, docs/BUGS.md:2667, docs/HEVC_WHEP_PLAN.md:485 |
| 2026-12-24 | HEVC over WHEP in the window, SDR: pixel values on the ASUS, 4:2:0 and 4:2:2. | never run | docs/HEVC_WHEP_PLAN.md:483 |
| 2026-12-24 | WHEP HEVC cases not tried: sync while waiting for a repair, a sender with temporal layers, B-frames live, 4:2:2, and a codec change mid-session. | **partly run 2026-12-28:** 4:2:2 PASS twice (SDI and computer within 1 ms; an earlier run was 18 apart), and sync holds while repairs arrive (1.2 ms). Temporal layers and B-frames can't run: MediaMTX closes the stream. A codec change mid-session is still owed | docs/HEVC_WHEP_PLAN.md:619, docs/HEVC_WHEP_PLAN.md:392, docs/HEVC_WHEP_PLAN.md:767, docs/HEVC_WHEP_PLAN.md:882 |
| 2026-12-25 | WHEP repairs that come late or never over Cloudflare, and over a real distant or congested link. Late repairs were simulated on 2026-12-26. | partly run | docs/HEVC_WHEP_PLAN.md:653, docs/HEVC_WHEP_PLAN.md:827 |
| 2026-12-26 | WHEP sound on SDI after the sender-clock fix, over Cloudflare and with OBS as the sender. | never run | docs/BUGS.md:8475, docs/BUGS.md:8493, docs/HEVC_WHEP_PLAN.md:869 |
| 2026-12-26 | The color-changes-with-its-frame fix, over Cloudflare. | never run | docs/BUGS.md:8394, docs/HEVC_WHEP_PLAN.md:771 |

## Unsure (5)

These read as open, but later work may have answered them.

| Date recorded | Check | State in the docs | Where |
|---|---|---|---|
| 2026-08-27 (git) | WHEP on a heavily loaded real network. HEVC work since then met real Cloudflare loss, but no loaded-network run is recorded. | untested | docs/WHEP_LOADED_NETWORK_FINDINGS.md:1121 |
| 2026-09-24 | NDI mute baseline at the device. The 2026-09-28 NDI soak counted mutes, but not against this baseline. | probably superseded | docs/AUDIO_RESAMPLER_DESIGN.md:1695 |
| 2026-09-25 | The 110-130 ms jump in SDI sound at card start with a live source: other transports not tested. The anchor code was rewritten in November. | probably superseded | docs/BUGS.md:10314 |
| 2026-11-20 | A half-second window hold at an HDR-mode transform switch with SDI output on. A soak makes no such switch. | window rather than SDI | docs/WINDOW_PRESENT_PATH.md:1217, docs/WINDOW_PRESENT_PATH.md:1261 |
| 2026-12-14 | The audio-only SDI soak (rc100b) "still to run". Later release soaks had audio-only blocks, but this entry was not updated. | probably stale | docs/BUGS.md:3466 |
