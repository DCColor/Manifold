# Live-sync check

Is every source's sound there, and in sync with its picture, on SDI and on the computer? And are SRT and WHEP as quick as they were in 1.0? Run it for any change to live
audio, SDI audio or the card clock, and before every release (`CLAUDE.md`, `docs/Manifold-BUILD.md`).

It exists because SDI sound for NDI went silent in a fix for something else (`a8bb0b8`, 2026-11-10) and shipped that way
from 0.9.3 to 1.0. Nobody had listened to NDI on SDI after the change.

## Run it

```
scripts/live-sync/run.py                       # all six sources at 25p, about 5 minutes
scripts/live-sync/run.py --rate 59.94          # 23.976, 24, 25, 29.97 or 59.94
scripts/live-sync/run.py --only ndi,hls        # file, ndi, hls, srt, whep, whep-hevc
scripts/live-sync/run.py --build .build-cc     # a Profile build folder under the repo root
```

Exit 0 only if every row passes. For a change, run 25 and 59.94. For a release, run 23.976 as well.

**It launches Manifold once per source, and takes the card.** Tell Robbie first. It refuses to start while the installed
app, or another build, is running. It quits by PID and sends no keystrokes. Every stream is local.

**Needs:** a DeckLink with output 0 cabled to its own input 0, ffmpeg with libx264 and libx265, the NDI SDK and runtime,
MediaMTX in `$MEDIAMTX_DIR` (default `~/Code/Manifold/fixtures/mediamtx`), and the sync clips (`scripts/syncclips/generate.sh`).
Fixtures are made on the first run at each rate, in `~/Code/Manifold/fixtures/live-sync.noindex`. Logs and a JSON of each
run go to `~/Code/_scratch/manifold-live-sync`.

## What it does

For each source: launch with SDI output on and Audio destination on SDI, connect, wait for the sound to settle (22 s at
most, longer on NDI), and record the SDI input for 9 s. Then set Audio destination to Computer and record 9 s more.

- **SDI figure:** each beep against its flash, both read off the wire (`onset.cpp`). + = sound late.
- **Computer figure:** the same pair from Manifold's own clocks (`MANIFOLD_LIVE_PROBES`), as Calibrate Sync reads it.
  **It is not a recording of the device.** It fails if no sound reaches the player or it is timed wrong. It cannot see a
  fault past the app: a wrong output device, a muted Mac.
- **On the file row and HLS** the computer figure shows that the sound is there and the window's picture is on time. HLS is
  played by Apple's player, so its own output is not measured.

## What fails

| | SDI | Computer | SDI and computer apart |
|---|---|---|---|
| File | 0 ±2 ms | 0 ±10 ms | |
| NDI | 0 ±15 | 0 ±15 | 5 |
| HLS | +21.3 ±5 | +21.3 ±10 | |
| SRT | 0 ±5 | 0 ±20 | |
| WHEP, H.264 and HEVC | within ±150 | within ±150 | 5 |

Always a failure: **no sound on either output**; sound still on SDI with the destination on Computer; a late or dropped
frame; the window drawing its picture early, or more than a frame and 17 ms late; anything that stopped the measurement.

- **HLS's +21.3** is the clip's own: 1,024 samples of AAC start-up that the segments do not trim.
- **WHEP has no absolute limit** because the local server gives each connection its own offset. The two outputs must agree.
- **NDI's ±15** is under a frame at 59.94. Manifold's running estimate of the sender's timing is that rough in the first
  minute: four connections at 59.94 read +3.0 to +10.0 on SDI and +0.4 to +6.5 on the computer (2026-12-27). The two outputs
  agreed within 3.5 each time. The check first waits, up to 35 s, for the estimate to stop moving.
- **SRT's ±20 on the computer** covers a fault already in `docs/BUGS.md`: the computer's sound swings 10 to 20 ms around the
  picture over tens of seconds, while SDI holds +0.3. Bring it back to ±10, and add the 5 ms agreement, when that is fixed.

## Delay: SRT and WHEP are never slower than 1.0

The time a picture takes from leaving the sender to the window, and to SDI (`delay.py`). ffmpeg sends the same packets to the server and to a listener in the check, which notes when each of the clip's flashes left. The window's
time is Manifold's own (`[AV-CONTENT]`, `[AV-LAG]`); SDI's is read off the wire. About 120 ms of every figure is the check's own link to the server.

1.0 (`4c69775`), measured 2026-12-28 with this check's senders, ms:

| | SRT, window | SRT, SDI | WHEP, window | WHEP, SDI |
|---|---|---|---|---|
| 23.976 | 655 | 819 | 498 | 651 |
| 24 | 654 | 815 | 501 | 656 |
| 25 | 657 | 807 | 495 | 654 |
| 29.97 | 631 | 772 | 487 | 612 |
| 59.94 | 574 | 639 | 473 | 528 |

- **Window:** 1.0's median connection. A stream fails more than 10 ms past it: connections of one build differ by up to that.
- **SDI:** 1.0's fastest connection. A stream fails more than a frame and 10 ms past it, because which card frame a connection lands on is chance.
- **WHEP HEVC** is held to H.264's figures; 1.0 did not play it.
- **A delay that can't be read is a failure.** The figures are for this Mac: LG at 120 Hz, DeckLink 8K Pro.
- **It can't see a few ms.** For that, compare two builds, alternating, over at least 12 connections each. Done on 2026-12-28, that found WHEP 2 to 5 ms slower than 1.0 to the window, which this check passes (`docs/BUGS.md`).

## Known faults it allows

Both are in `docs/BUGS.md`.

- One neutral frame can drop as output starts, before any picture. Noted on the row, not failed.
- Live pictures repeat and skip on SDI in bouts (measured 2026-12-28, 1.0 included). When one slips a frame, the sound takes about 20 s to walk back. A row spoiled by that is measured
  once more. Silence is never retried.

It does not move the audio offset, so *SRT at 59.94: SDI sound breaks up when it is moved earlier* is not covered.

## Change a limit only with a measurement

Write the figures that justify it in the commit. A limit widened to make a row pass is how the next one ships.
