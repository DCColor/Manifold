# SDI and live checks that need Robbie

Made 2026-12-28 from `LIVE_SDI_OPEN_CHECKS.md`. Grouped by what each sitting needs. Within a group, the most useful comes first.
Check a box, write the figure beside it, and move the row in `LIVE_SDI_OPEN_CHECKS.md`.

**Every sitting**
- Use a build of the current code, not the installed app. Turn on File ▸ Start DeckLink Output.
- "Calibrate" means the A/V menu ▸ Calibrate… ▸ Start, then write down the figure and press Cancel, so nothing is saved.
- "Sync clip" means A/V ▸ Save Sync Clip…, or `build/syncclips/`.
- OBS: check the profile against its row in `OBS_TEST_PROFILES.md` before and after. A new test gets a duplicate profile and a new row.
- Audio Hijack: start it after Manifold has connected, and pick the recorder's audio source again after each launch.

## 1. This Mac, headphones on the SDI monitor's sound (20 min)

- [ ] **Offset steps, by ear.** Play music over SRT with sound on SDI. Press A/V ▸ Sound later +10 ms ten times, then earlier ten times. Repeat on NDI. *Pass: no tick.* On the wire, SRT has about 4 small breaks a second all the time, and NDI has a few just after each step. This says whether they can be heard.
- [ ] **File sound on SDI, by ear.** Play a file for 5 minutes with pauses and seeks. *Pass: no click, dropout or drift.* Sync is already measured.
- [ ] **Audio-only file on SDI** for 30 minutes. *Pass: no dropout.*

## 2. This Mac with OBS (90 min)

- [ ] **WHEP sound on SDI from OBS.** Profile *MediaMTX Local*, scene SYNC. Calibrate with sound on Computer, then on SDI. *Pass: within 5 ms of each other.* Reconnect and repeat.
- [ ] **NDI from OBS.** NDI Main Output on, scene SYNC. Calibrate. Restart the NDI output and repeat. *Pass: within ±10 ms. It used to read about +22.*
- [ ] **OBS hangs when Manifold disconnects.** Profile *SRT Local*, streaming. Connect with `ffmpeg -i <address> -f null -` instead of Manifold, and quit it with `q`. Repeat with `kill -9`. *If OBS hangs, OBS is at fault. If not, Manifold is.*
- [ ] **HDR offset of about 78 ms.** A scene collection holding only the sync clip. Calibrate on *SRT Local*, then on *HEVC SRT*, each after 2 minutes. *The difference is OBS's HDR path.*
- [ ] **OBS WHIP drift at 59.94.** A duplicate of *MediaMTX Local* at 59.94, with the 59.94 sync clip. Calibrate at 1 minute and again at 31. *Expected: about −200 ms (−111 ppm). Write it down for the OBS report.*
- [ ] **Sync clips at 25, 50 and 59.94 looped in OBS,** over SRT. Calibrate each. *Pass: the figure holds across loops.*
- [ ] **A stall in a Release build.** Release build, *SRT Local*. In Terminal, `kill -STOP` MediaMTX for 2 s, then `kill -CONT`. *Pass: sound back within 3 s.* The Profile build's results are in the open-checks list.

## 3. Cloudflare (2 h; the first three share one session)

- [ ] **WHEP sound on SDI and color changes.** Profile *WHIP Cloudflare*. Calibrate on Computer, then SDI. *Pass: within 5 ms.* Then switch OBS to *WHIP Cloudflare HEVC PQ* and reconnect. *Pass: no wrongly colored picture at the start.*
- [ ] **Is −62 ms what is heard?** Same stream: Calibrate, then record 60 s with Audio Hijack and the Recorder. *Pass: both agree within 10 ms.* Restart the OBS stream and Calibrate again. *Does the figure change?*
- [ ] **The 4 s pause.** Keep the stream open in a browser player beside Manifold for the session. *If the picture stops in both, it is upstream.*
- [ ] **Late repairs.** 30 minutes on HEVC, then Export Diagnostics. *Write down the repaired, late and lost counts.*
- [ ] **Keyframe requests.** Publish from Chrome instead of OBS, with 10 s keyframes, and connect mid-way. *Does the picture start at once?* Repeat with OBS.
- [ ] **SRT mutes.** Profile *SRT Cloudflare*, playing `mutes-pitch-ref-1200s.wav`. Record 20 minutes with Audio Hijack, then run `scripts/soak/analysis/mutes.sh`. *Before the fix: 9 mutes.*
- [ ] **SRT drift.** Publish the sync clip with ffmpeg, not OBS, and record Cloudflare's SRT output for 25 minutes (`scripts/soak/README.md`). *Drift here is Cloudflare's; none means OBS's.* I need the ingest address set up by you; never paste it into a log.

## 4. Audio Hijack and the Recorder (2 h)

- [ ] **30 minutes of file sound on Computer with SDI on.** The 23.976 sync clip, looped. *Pass: the same sync at start and end, no dropout.*
- [ ] **HLS on Computer.** A local HLS sync clip, 5 minutes. *Expected: +21 ms, the clip's own.*
- [ ] **What Computer plays with SDI off.** A file with pauses and seeks. *Pass: no dropout in steady play.*
- [ ] **Change the Mac's sound output while SDI runs.** System Settings ▸ Sound, there and back. *Pass: the sound moves to the new device within 2 s and SDI does not stop.*
- [ ] **Computer sound against the SDI picture.** Needs a photo sensor or a camera on the SDI monitor, recorded with the Mac's sound. Tried twice; the card's own input gives no sound to Audio Hijack.

## 5. Reference monitor, or an SDI analyzer (45 min)

- [ ] **HDR switching.** Open an SDR, a PQ and an HLG file in turn, on SDI and then HDMI. *Pass: the monitor switches each time by itself and shows the HDR metadata.*
- [ ] **Color one frame early.** Alternate a Rec. 709 and a Rec. 2020 file. *Pass: no one-frame flash at the change.* An analyzer settles it.
- [ ] **Timeline clicks.** Play a 23.976 H.264 file and click around the timeline. On the wire, 3 clicks in 10 show one wrong picture; note how visible it is.
- [ ] **Live motion.** Watch a 59.94 stream with steady motion for 5 minutes, on SRT and then NDI. On the wire, pictures repeat and skip in bouts, in 1.0 too; note how visible it is.
- [ ] **Interlaced files.** The top-field-first and bottom-field-first 1080i59.94 fixtures. *Pass: smooth, and juddering, in that order.*

## 6. Card, cables and settings on this Mac (60 min)

- [ ] **Switch output device while playing.** DeckLink Output Options ▸ the other device. Needs a second active output in Desktop Video Setup. *Pass: the old output goes black.*
- [ ] **100 restarts with an input open on another sub-device.** The mapping is in `ROADMAP_IDEAS.md`. *Pass: sound every time, if need be after one restart (the silent start also happens with the input closed).* Once it is cabled I can run this unattended.
- [ ] **Input open, loop cable out.** Pull the cable from the card's output to its input. I can then measure the clock unattended.
- [ ] **Main display at 60 Hz.** System Settings ▸ Displays, LG to 60 Hz. I can then measure the SDI delay unattended. *Expected: +8.3 ms.*
- [ ] **Display sleep.** Lock Screen ▸ turn display off after 1 minute, then play a file to SDI for 5 minutes. *Pass: SDI never stops.* Put the setting back.
- [ ] **House sync,** when there is a signal. *Pass: the sync clip on SDI within ±2 ms.*

## 7. The ASUS connected (30 min)

- [ ] **Move the window between displays** on a live stream while SDI output starts, runs and stops. *Pass: the window never freezes.*
- [ ] **HEVC over WHEP, pixel values** in the window, 4:2:0 and 4:2:2, SDR. I can run it unattended once the ASUS is connected.

## 8. A second Mac (2 h)

- [ ] **NDI over the network.** Install the NDI runtime there, connect to this Mac's NDI sender, Calibrate. *Pass: within ±15 ms, no silence.*
- [ ] **MediaMTX over a real link,** SRT and WHEP, 10 minutes each. *Pass: no dropout.*
- [ ] **WHEP on poor Wi-Fi,** H.264 against HEVC (Run C, `WHEP_LOADED_NETWORK_FINDINGS.md` §8). *Write down skipped frames and repairs for each.*
- [ ] **HDMI HDR** with a DeckLink there, and on the LG over HDMI: PQ to HLG to SDR. *Does the display follow?*
- [ ] **DeckLink stalls** with the card in that Mac: one release soak block.

## 9. Other equipment

- [ ] **vMix, Wirecast or a hardware encoder** over SRT. *Pass: sound plays, and Calibrate gives a steady figure.*

**Not on this list:** checks that no longer apply, and those waiting for code that isn't built. They are in `LIVE_SDI_OPEN_CHECKS.md`.
