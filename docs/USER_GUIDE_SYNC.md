# Audio sync on live streams

> **DRAFT, 2026-10-05.** User guide section. Every figure here comes from
> `AUDIO_RESAMPLER_DESIGN.md` §19 (19.1–19.15) and `BUGS.md`. "Notes for the editor" at the end lists
> the claims still waiting on a measurement, and the screenshots needed.

---

## 1. Why sound and picture can be out of sync on a live stream

A live stream passes through three hands before it reaches Manifold:

- **The sender.** The encoder that makes the stream (OBS, a hardware encoder, an NDI source). It
  stamps sound and picture with times. Many senders stamp them slightly apart, and the amount changes
  with the sender's settings.
- **The server.** The service that relays the stream (Cloudflare Stream, MediaMTX). Some servers add
  an offset of their own.
- **The network.** It delays sound and picture, but it does not change the times they are stamped
  with.

Manifold plays sound and picture exactly as the stream stamps them, and it holds them steady once
playing. It does not guess at a sender's or a server's offset, and it never corrects one for you.

If the stream arrives with its sound early or late, Manifold plays it early or late. The only way to
know by how much is to measure it, with a clip made for the job. That is what calibration does
(section 3). The result goes into the **audio offset** (section 2).

---

## 2. The audio offset

The audio offset moves the sound against the picture for the stream you are watching.

- **Positive = sound later.** +40 ms plays the sound 40 ms later than the stream says.
- **Negative = sound earlier.** −40 ms plays it 40 ms earlier.
- **Range: −250 to +500 ms.**

A change takes effect at once, with no gap or click in the sound.

### Where to find it

While a stream is playing, the control bar has an **A/V** menu.

[Screenshot: the A/V menu open on a live stream — stageD/M01-av-menu.png]

| Menu item | What it does |
|---|---|
| Sound later +1 ms (⌥]) | Moves the sound 1 ms later |
| Sound earlier −1 ms (⌥[) | Moves the sound 1 ms earlier |
| Sound later +10 ms (⇧⌥]) | Moves the sound 10 ms later |
| Sound earlier −10 ms (⇧⌥[) | Moves the sound 10 ms earlier |
| Reset to 0 ms | Removes the offset |
| Save +40 ms to "*stream name*" | Stores the current offset with the saved stream |
| Revert to Saved (+0 ms) | Goes back to the stored value |
| Calibrate… | Opens calibration (section 3) |
| Save Sync Clip… | Saves a sync clip to disk (section 4) |
| Download ProRes Sync Clips… | Opens the download page for the full-quality clips (section 4) |

### Nudging with the keyboard

1. Click the video window so it is in front.
2. Press **⌥]** to move the sound 1 ms later, or **⌥[** to move it 1 ms earlier.
3. Add **⇧** to move it 10 ms at a time.

The keys are the two bracket keys to the right of P on a US keyboard. On other layouts, use the keys
in that same position. The keys do nothing while you are typing in a text field. Holding a key down
repeats it.

### Knowing an offset is on

Whenever the offset is not 0:

- a cyan **A/V +40 ms** badge sits in the control bar;
- the window title ends with **— A/V +40 ms**.

Nothing is drawn over the picture.

[Screenshot: the control bar badge and the window title with an offset of +80 ms — stageB/A02-whep-plus80.png]

**Known limits:**
- The control bar hides itself a few seconds after you stop moving the pointer, and the badge hides
  with it. The window title keeps showing the offset.
- In full screen there is no window title, so nothing shows that an offset is on.

### Saving an offset with a saved stream

An offset you set while connected lasts until you disconnect. To keep it:

1. Set the offset (by keyboard, by the menu, or by calibration).
2. Choose **A/V ▸ Save +40 ms to "*stream name*"**.

The next time you connect to that stream, Manifold starts with the saved value.
**Revert to Saved** goes back to the saved value if you have nudged away from it. Both items are
grayed out when the current offset already matches the saved one.

A saved value is right for as long as the sender and its settings stay the same. Calibrate again
after you change them (section 6).

You can also type a value into the **Audio offset** field when you edit a saved stream (Connect
Stream… ▸ edit). A value outside −250 to +500 ms is refused under the field, and nothing is saved.

[Screenshot: the saved-stream sheet with the Audio offset field — stageB/C01-sheet-field-mediamtx.png]
[Screenshot: the range error under the field — stageB/F01-sheet-range-error-visible.png]

**Streams with no saved entry** (an NDI source, or a URL connected without saving it): the menu reads
"Not a saved stream: this offset lasts for this connection only". The offset returns to 0 when you
disconnect.

### Why sound can only be made a little earlier on some streams

Making sound **later** always works: Manifold holds the sound back a little longer.

Making sound **earlier** means playing sound Manifold has already received, sooner. It can only do
that with sound it is already holding, and it keeps a safety margin of about 160 ms so playback never
runs dry. How much sound it holds depends on the stream:

- On some streams there is room for 200 ms or more.
- On others there is very little, or none. In our tests, Cloudflare's SRT output had no room at all,
  session after session.

When you ask for more than there is room for, Manifold refuses the whole change. The offset stays
where it was, and a banner explains:

- **"Can move sound earlier by at most 9 ms on this stream right now. It stays at −130 ms."** That much
  is available. A change of up to that amount will be accepted, including a few seconds later.
- **"Can't move sound any earlier on this stream right now — it arrives too close to when it plays."**
  There is no room at all on this stream.
- **"The audio offset can be set from −250 to +500 ms. It stays at +500 ms."** You reached the end of
  the range.

[Screenshot: the "at most N ms" banner — stageB/E01-srt-refusal-figure.png]
[Screenshot: the "can't move sound any earlier" banner — stageB/A2-02-whep-refusal-none-left.png]

If the sound needs to be earlier than Manifold can make it, correct it at the sender instead, if the
sender has its own audio sync setting.

---

## 3. Calibrating, step by step

Calibration measures how far apart sound and picture are in the stream as Manifold plays it, and
offers the offset that fixes it. **Manifold never applies a value by itself.** Nothing changes until
you press Apply.

### What you need

- A Manifold sync clip at the **same frame rate as the sender's output** (section 4).
- The sender playing that clip on a loop, with the clip's sound going into the stream.
- Manifold connected to the stream.

### Steps

1. **Get the right clip.** With the stream connected, choose **A/V ▸ Save Sync Clip…**. The panel
   names the stream's frame rate ("This stream is 23.976 fps.") and preselects the matching clip.
   Save it.
2. **Play it on the sender, on a loop.** Section 4 shows how in OBS and in DaVinci Resolve. Turn off
   any other sound source on the sender (microphones, other clips), so the stream carries only the
   clip's beeps.
3. **Let the stream settle.** Wait about a minute after connecting. A stream that has just connected
   can take up to a minute to settle.
4. **Open calibration:** **A/V ▸ Calibrate…**
5. **Press Start.** Leave the clip playing, and don't touch the offset while it measures. If the
   offset changes during a run, calibration starts again ("The audio offset changed — measuring
   again.").
6. **Wait for the result.** It usually takes 15 to 60 seconds. While it works, the sheet shows:
   - **Pairs found: N of 10**: each pair is one flash matched with its beep. It needs at least 10.
   - **spread**: how much the pairs disagree. It must be less than one frame.
   - a line saying what it is waiting for (see section 6, "Calibration won't give a result").

   [Screenshot: the sheet while measuring — stageD/S2-whep5994-02-progress.png]

7. **Read the result.** The sheet says, for example:
   - **"Sound is heard 40 ms late."** (or early, or "in sync with the picture");
   - the figure measured over the last 10 pairs;
   - **"Current offset 0 ms → proposed −40 ms."**

   [Screenshot: the result, with Apply and Save offered — stageD/S2-whep5994-03-result.png]

8. **Apply it.** Choose one:
   - **Apply and Save:** applies the value now and stores it with the saved stream, for every later
     connection.
   - **Apply for Session:** applies it until you disconnect. On NDI, and on streams with no saved
     entry, this is the only choice.
   - **Cancel:** changes nothing.
   - **Measure Again:** runs another measurement without applying.
9. **Check it.** After applying, the sheet says "Start again to check: it should read close to 0 ms."
   Press **Start**. In our tests the check read within about 3 ms of 0.

   [Screenshot: the applied state — stageD/S2-whep5994-04-applied.png]
   [Screenshot: the check reading in sync — stageD/S2-whep5994-05-recheck.png]

10. **Close the sheet**, and stop the clip on the sender when you are done.

### Good to know

- **Calibration includes the offset already applied.** If an offset is on and you calibrate again,
  the proposal is the new total, not an amount to add.
- **"Not applicable."** If the fix is to make the sound earlier by more than the stream has room for
  (section 2), the sheet says so: "Not applicable: moving sound 27 ms earlier needs more of the stream
  buffered than it has. At most 0 ms is available on this stream right now." Apply is grayed out. The
  measurement is still correct; the stream just can't be corrected from Manifold's end.

  [Screenshot: the "Not applicable" result — stageD/X01-result-not-applicable.png]

- **What calibration measures:** the stream as it reaches Manifold. It does not measure your display,
  your speakers or your SDI chain. Those delays are the same for every stream and are not part of the
  audio offset.
- **When a calibration stops being right:** after any change on the sender (section 6), and on
  Cloudflare SRT, where the stream's own offset can change during a session (section 5).

---

## 4. The sync clips

Each sync clip is black, with one white frame at a time, and a short beep that starts exactly on that
white frame and lasts exactly one frame. Calibration measures the time between the flash and the
beep as they arrive.

### The clips that come with Manifold

There is one clip for each of seven frame rates: 23.976, 24, 25, 29.97, 30, 50 and 59.94.

- **To get one:** **A/V ▸ Save Sync Clip…** (or **Get Sync Clip…** in the calibration sheet). It
  preselects the clip for the stream's frame rate. You can pick another from the menu in the panel.
- **The file:** `manifold-sync-23.976p-h264.mov`. It is 1920×1080 H.264 with uncompressed audio, and
  16 to 20 seconds long.
- **They loop exactly.** Sound and picture end on the same sample, so the clip can loop for hours
  without drifting.

If the stream's rate matches no clip, the panel says so: "This stream is 60 fps: there is no 60 fps
clip, 59.94p is the nearest." In that case, set the sender's output to one of the clip rates for the
calibration (section 6).

[Screenshot: the Save Sync Clip panel with its rate line and rate menu — NEW CAPTURE NEEDED]

> **If you have `.mp4` sync clips from an earlier tester build, delete them.** OBS doesn't trim
> their sound at the loop point, so they drift by 10–15 ms on every loop.

### The ProRes masters

The same clips in ProRes 422 with 24-bit PCM sound, about 60 seconds each, for finishing and
playout systems. They are a separate download: **A/V ▸ Download ProRes Sync Clips…** or **Help ▸
Download Sync Clips…** opens the download page in your browser. They also loop exactly.

[Screenshot: Help ▸ Download Sync Clips… — stageD/M02-help-menu.png]

### The label on the clip

Each clip has a gray label burned into the picture, for example:

`Manifold sync clip   23.976p   code 23-29-31-37 x1   frame 000024`

- **23.976p:** the clip's frame rate. Check that it matches the sender's output.
- **code 23-29-31-37:** the flashes are not evenly spaced. The gaps between them run 23, 29, 31 and
  37 frames, then repeat. Because of this uneven pattern, calibration can never match a beep to the
  wrong flash. It can read an offset of up to about ±2 seconds without confusion.
- **x1 / x2:** the size of each step in that pattern. x1 means the gaps are counted in frames. The 50
  and 59.94 clips are x2: the gaps are doubled (46, 58, 62 and 74 frames), so the beeps stay far enough
  apart.
- **frame 000024:** the frame number within the clip, from 0. Use it to check that the sender is not
  dropping or repeating frames.

The beep is a 1 kHz tone at −20 dBFS. Between beeps there is a very quiet hiss (−60 dBFS). It is
there on purpose: it keeps the encoder sending sound continuously. Don't remove it or gate it.

[Screenshot: one frame of the 23.976 clip with its label, and a flash frame — NEW CAPTURE NEEDED]

### Playing a clip from OBS

1. In the scene you stream from, add a **Media Source**.
2. Choose the sync clip as its local file.
3. Turn on **Loop**.
4. Turn on **Restart playback when source becomes active**.
5. Mute every other sound source in that scene (Mic/Aux, Desktop Audio, other media), so the stream
   carries only the clip's sound.
6. In **Settings ▸ Video**, set the **output frame rate (FPS)** to the clip's rate, e.g. 23.976. Apply
   it.
7. Make the source visible. It starts and keeps looping.
8. Start streaming, connect Manifold, and calibrate (section 3).

[Screenshot: the OBS Media Source properties with Loop on — NEW CAPTURE NEEDED]
[Screenshot: OBS Settings ▸ Video with FPS set to 23.976 — NEW CAPTURE NEEDED]

**Why the frame rate matters:** with OBS at 60 fps and the 23.976 clip, each flash lands on whichever
60 fps frame comes next. In our tests that scattered the readings by about one 60 fps frame
(roughly 19 ms) from one connection to the next. With OBS set to 23.976, the same setup agreed within
2–3 ms.

When the calibration is done, set the frame rate back if you changed it, and **calibrate again at
the rate you will actually stream at.** Changing the sender's frame rate can change its offset
(section 6).

### Playing a clip from DaVinci Resolve over SDI

Use this when your program goes out of Resolve over SDI into an encoder.

1. Use a **ProRes master** at your project's frame rate.
2. Put it on a timeline whose frame rate matches the clip.
3. Set Resolve's video output (DeckLink or UltraStudio) to the same frame rate, with audio on the SDI
   output.
4. Turn on loop playback and play.
5. On the encoder (OBS's DeckLink input, or a hardware encoder), check the stream's frame rate matches
   the clip.
6. Connect Manifold to the stream and calibrate (section 3).

This chain (Resolve → SDI → OBS → Cloudflare WHEP) was one of our test setups. The sender played
in sync, and Manifold held sync across the session.

[Screenshot: Resolve timeline with the master, loop on, and the video output settings — NEW CAPTURE NEEDED]

---

## 5. Notes for each kind of stream

### Cloudflare Stream, SRT output

- **Calibrate it, and expect either direction.** The offset on Cloudflare's SRT output is in the
  stream itself, and it has differed from session to session. In one, sound arrived about 70–80 ms
  **early**. In two later ones it arrived late, by about one frame (about 40 ms at 23.976 fps), on
  every reconnect.
  - **Sound early:** calibration proposes a positive offset (sound later). That always applies.
  - **Sound late:** calibration proposes a negative offset, and on this path it will almost certainly
    say "Not applicable". There is no room to make sound earlier here (section 2). Correct it at the
    sender, or use Cloudflare's WebRTC (WHEP) output.
- **Long sessions:** the offset can change during a session. We have measured a slow drift of up to
  about 40 ms in 25 minutes. In another session, sound arrived one frame late for the first 40–60
  minutes, then in sync for the rest, after a brief interruption in the stream. That one-frame change
  was in the stream Cloudflare sent, not in Manifold. Calibrate again every 20–30 minutes, or use
  Cloudflare's WebRTC (WHEP) output.
- **The sender must publish over SRT** for Cloudflare's SRT output to play. A stream published with
  WebRTC (WHIP) could not be played over SRT in our tests: Manifold connected but received nothing.

### Cloudflare Stream, WebRTC (WHEP) output

- **Calibrate it.** The offset on this path comes from the stream as it was sent. It held steady
  across reconnects but differed between sessions. With the same OBS set-up, sound was about 5 ms
  early in one session and about 60 ms early in another, both within about 5 ms on every connection.
- **One calibration holds across reconnects**, so Apply and Save is fine on this path. Calibrate again
  when the sender starts a new session.
- **Once calibrated, it holds for long sessions.** We measured under 10 ms of drift over 4½ hours.
- There is plenty of room to make sound earlier on this path.

### MediaMTX

- **Set `useAbsoluteTimestamp: true`** on the MediaMTX path you play over WebRTC (WHEP). Without it,
  MediaMTX replaces the sender's timing information, and sound can drift slowly away from the picture
  over a long session. With OBS at 23.976 that drift is about a quarter of a second an hour.
  Reconnecting resets it.
- **One calibration holds across reconnects.** Over eight reconnects, with and without
  `useAbsoluteTimestamp`, calibration read a test stream's known offset to within 5 ms every time, and
  agreed with MediaMTX's other outputs. Apply and Save is fine.

### NDI

- **Session only.** An NDI source has no saved entry, so a calibration applies until you disconnect.
  The calibration sheet says "NDI: a result applies to this session only." and offers only **Apply for
  Session**.
- **Calibrate each session**, and again after any change on the sender.
- **Senders differ:**
  - **OBS with DistroAV:** steady. Three reconnects agreed within 2–3 ms (with OBS's output frame rate
    set to the clip's rate). It does carry an offset of its own, so calibrate.
  - **Some other senders wander by 10–20 ms within a session.** On those, a calibration is good to
    about ±10–20 ms at best, and only for that session.
- **"Clocked" or paced NDI output:** some senders have a setting that paces their video output. In
  our tests, turning it on or off moved one sender's offset by about 85 ms. Calibrate again after
  changing it.

[Screenshot: the calibration sheet on NDI, Apply for Session only — stageD/N02-result-ndi-session-only.png]

### HLS

- **No audio offset and no calibration.** Apple's player plays HLS and controls its own audio, so
  Manifold can't move it.
- The A/V control reads **"A/V offset — not on HLS"**, grayed out. Its menu still offers the sync
  clips. Calibration says "Calibration isn't available on HLS." and Start is disabled.
- The Audio offset field is grayed out for HLS streams: "Not for HLS — Apple's player owns the audio."

[Screenshot: the HLS A/V menu — stageD/H01-hls-av-menu.png]
[Screenshot: the calibration sheet on HLS — stageD/H02-sheet-hls-disabled.png]

### SDI output (DeckLink)

- **SDI audio follows the same offset as the computer's audio.** When you change the offset during a
  live stream, the SDI audio moves with it and crossfades, with no click.
- **The offset belongs to the live stream.** When you disconnect and play a file, SDI has no offset.
- Calibration measures the stream, not your SDI chain (card, converters, monitor).
- **Known limit: keep sound-earlier offsets small with SDI.** In testing, SDI audio broke up beyond
  about −30 ms, while the computer's audio still played cleanly to −80 ms. Going back to a smaller
  offset clears it within a second.

---

## 6. Troubleshooting

### Sync was right, and now it isn't

**Calibrate again after any change on the sender.** Each of these has moved a sender's offset by tens
of milliseconds in our tests:

- **changing the frame rate.** Moving OBS's output from 60 to 23.976 moved its NDI offset by about
  85 ms;
- **changing output or encoder settings**, or restarting the encoder;
- **turning "clocked" or paced NDI output on or off** (about 85 ms on one sender);
- **switching to a different encoder or sender.** Each has its own offset.

Also calibrate again every 20–30 minutes on long Cloudflare SRT sessions (section 5).

### The results jump around between runs

Usually the stream's frame rate doesn't match the clip's.

1. Look at the rate line in the calibration sheet or the Save Sync Clip panel. "This stream is 60 fps:
   there is no 60 fps clip, 59.94p is the nearest" means they don't match.
2. Set the sender's output frame rate to the clip's rate (section 4), or use the clip for the
   stream's own rate.
3. Calibrate again.

If the rates match and results still vary by 10–20 ms, the sender itself may be wandering (section 5,
NDI). Take the value that comes up most often, and calibrate again in each session.

### "Can move sound earlier by at most N ms on this stream right now"

The stream doesn't arrive far enough ahead of when it plays for Manifold to make the sound that much
earlier (section 2).

- You can apply up to N ms. The rest stays uncorrected.
- The figure changes with the stream. Try again a little later.
- To fix the rest, correct it at the sender, if it has an audio sync setting.

### Calibration won't give a result

The line under "Pairs found" says what it is waiting for:

| The sheet says | What to do |
|---|---|
| "Waiting for the clip's flashes and beeps." | Check the clip is playing and visible on the sender, its sound is not muted, and its sound goes into the stream. Check Manifold isn't muted. |
| "Flashes seen: N, beeps heard: N. Matching them by the clip's code…" | It is seeing the clip. Wait. If one count stays at 0, that half of the clip isn't reaching the stream. |
| "The pairs disagree by more than a frame: still listening." | Check the clip's rate matches the stream's (above). Other sound sources on the sender can also interfere. Mute them. |
| "Waiting for the figure to hold within ±2 ms over five pairs." | The sender is wandering slightly. Wait, or press Stop and Start again. |
| "The figure is still moving (N ms a second): the stream is settling." | The stream has just connected or recovered from a network hiccup. Wait. |
| "Waiting for the stream's frame rate." | The stream hasn't reported its rate yet. Wait a few seconds. |

If nothing has settled after two minutes, press **Stop**, check the sender, and start again.

### Contacting support

If sync is still wrong, or something here doesn't match what you see:

1. Leave Manifold running, and don't quit it.
2. Choose **Help ▸ Export Diagnostics…** and save the file.
3. Send it to us with:
   - what you were sending from (encoder and version), and its output frame rate;
   - the server and connection type (Cloudflare SRT, Cloudflare WHEP, MediaMTX, NDI, HLS);
   - the clip you calibrated with;
   - what the calibration sheet showed (the result and the check);
   - whether SDI output was on;
   - roughly when it happened.

Stream keys, passphrases and the private part of each stream address are removed from the file.
The server's name stays, so we can tell which service you were using.

[Screenshot: Help ▸ Export Diagnostics… — NEW CAPTURE NEEDED]

---

## Notes for the editor (remove before publishing)

### Sections still to write

The first three are **Robbie's flagged priority (2026-10-24)**. They are notes to be written up properly later, not
guide text. The app's wording they quote is the 2026-10-24 build's (`BUGS.md`, the UI wording entry under the release
scope's item 3).

- ⚑ **Reference mode and the per-display "Calibrated to Rec.709 / BT.1886" setting** (Robbie's flagged priority,
  added 2026-10-24). Where: Color ▸ Show/Hide Transform Chain (⌥⌘4), the section under "This display — *name*".
  - **What Reference promises:** the light a BT.1886 reference monitor would put out for these code values.
  - **Unchecked** (the default): the display is described by its profile, and Manifold converts the codes from that
    profile to BT.1886, using **White** and **Black** (Lw and Lb, in cd/m²). Black 0 is exactly gamma 2.4.
  - **Checked:** the codes go out untouched, because the display itself applies BT.1886. White and Black are
    grayed: the display applies them.
  - **Remembered per display**, not per window. Moving a window to another display shows that display's setting,
    so the picture can change when the window moves.
  - ⚠️ **Fails silently** if checked on a display that is not calibrated to BT.1886: Manifold trusts the checkbox and
    converts nothing, so the picture is wrong and nothing says so.
  - **macOS and Bypass ignore it.** In macOS mode ColorSync converts for the display; Bypass sends the codes
    untouched. The section is grayed in both and reads "These settings apply in Reference mode only."; the values are kept and
    apply as soon as Reference is chosen.
  - **Why macOS mode can look different from Reference:** macOS decodes Rec.709 at about γ1.961 (the curve every
    SDR colorspace `makeColorSpace` makes carries, `COLOR_MANAGEMENT_FINDINGS.md` §2), not BT.1886's 2.4.
  - **Scopes measure the file, not the display:** no display mode or calibration setting moves a scope.
- ⚑ **LUTs** (Robbie's flagged priority, added 2026-10-24). Where: the Color control's LUT section.
  - **What LUT Outputs means:** the color space the LUT's output is in. It becomes the picture's color space for
    everything after the LUT: the window, HDR, the scopes, the SDI tag and exported frames. The Source line keeps
    describing the source.
  - **Why Same as Source (no change) is the default:** most LUTs (looks, creative grades) leave the picture in the
    color space it came in.
  - **When to change it:** only for a LUT that converts to another color space, e.g. Rec.709 → PQ.
  - **A LUT with a display transform baked in for a standard** (e.g. LogC → Rec.709) is described by the standard
    it outputs: Rec.709 for that example.
  - **Display- or calibration-specific LUTs** (one made for one monitor) aren't supported in this slot. The menu
    says to use Bypass.
  - The readout names the LUT's output space only when it isn't Same as Source.
- ⚑ **Export Frame for Support** (Robbie, 2026-10-24). Where: Help ▸ Export Frame for Support….
  - **Both support exports are in Help**, together under one separator: Export Diagnostics… (text about the session)
    then Export Frame for Support… (the picture). Export Diagnostics… was in the Manifold menu until 2026-10-28; older
    screenshots and tester notes show it there. File keeps only the ordinary Export Frame.
  - **What it writes**, after a save panel (the suggested name is the date and time, never the source's name):
    - `.png`: the frame, as Export Frame writes it;
    - `.v210`: exactly what goes to SDI for this frame, the same conversion the DeckLink output uses, so it can be
      read without a capture card;
    - `.rgba16f`: the renderer's output, the raw picture the PNG and the `.v210` were made from;
    - `.v210.json`: the color state and the metadata a reader needs (size, row length, chroma, matrix, and any
      primaries conversion for SDI).
  - **Say plainly that the files hold the picture.** The panel says "Includes the current frame's picture. Share
    only with people allowed to see this footage." They are never added to Export Diagnostics; a user sends them
    deliberately.
  - **When support may ask for them:** the picture, the scopes or SDI look wrong for one frame or one file (color,
    levels, chroma, an HDR or Rec.2020 SDI signal), and a log alone cannot show what was drawn.
- **Sender setup recipes** (added 2026-10-07). OBS settings per transport (SRT, WHEP, NDI/DistroAV),
  SDR and HDR, with the expected Manifold chain readout for each.
  - **HDR:** Color Format P010 (10-bit), Color Space Rec. 2100 PQ or HLG, Color Range Limited, SDR
    White Level 203 nits (BT.2408 reference white; OBS defaults to 300), HDR Nominal Peak 1000, a
    10-bit encoder (HEVC Main 10).
  - **Confirmed for HDR over SRT, PQ (2026-10-11, OBS 32.2.2 to MediaMTX;** `COLOR_MANAGEMENT_FINDINGS.md`
    §6.10, *Stage 3b S5 and Stage 6 — results*; profiles in `OBS_TEST_PROFILES.md`): Settings ▸
    Advanced ▸ Video: **Color Format P010, Color Space Rec. 2100 (PQ), Color Range Limited, SDR White
    Level 203, HDR Nominal Peak Level 1000**. Settings ▸ Output (Advanced) ▸ Streaming: **Apple VT HEVC
    Hardware Encoder, profile Main 10, CBR, keyframe interval 1 s, B-frames off**, bitrate 10000; custom
    SRT output. Expected readout: Source `Rec. 2020 · PQ (ST 2084) · Rec. 2020 · limited — CICP 9-16-9
    — tagged`, Chroma `4:2:0 10-bit (x420) — native`. An SDR source in the OBS scene arrives at the
    203-nit level, and PQ content passes through unchanged.
  - **4:2:2 (confirmed the same day):** the same, with **Color Format P216** and **profile Main 4:2:2
    10**. Expected Chroma line `4:2:2 10-bit (x422) — native`. Needs a Mac whose VideoToolbox encodes
    HEVC 4:2:2 (the M4 Max does).
  - **Say that OBS sends no HDR10 metadata over SRT.** It knows the values (mastering display P3,
    0–1000 nits, MaxCLL/MaxFALL 1000/1000 from the HDR Nominal Peak setting), but they are not in the
    bitstream, so Manifold's `[HDR10-SEI]` line stays silent. Nothing in Manifold uses the metadata today.
  - **Bitrate:** keep it at 10000 or below through MediaMTX 1.21.1, which sends a reader nothing above
    roughly 10–13 Mb/s (§6.10, S3/S4). 10000 played for 19 minutes without a gap from the server.
  - **Say that H.264 HDR from OBS is 8-bit,** so expect banding (measured 2026-10-07,
    `COLOR_MANAGEMENT_FINDINGS.md` §6.9, *The OBS re-check*).
  - ~~**Say that HEVC over SRT is not supported yet** (planned before release).~~ Supported (Stages 1–6,
    §6.10).
  - **Re-check before writing the sync advice:** on 2026-10-11 OBS's own stream put the sync clip's
    flash **77–78 ms after its beep** in the timestamps it sent (both HEVC profiles), so the calibration
    read −79 / −78 ms while Manifold's playback held the stream's timing to within 1 ms. The cause on
    the OBS side is not established (Robbie's hypothesis: the many media sources in that scene
    collection). Earlier OBS H.264 sessions should be compared before the guide says anything about it.
  - **Write it after** colorimetry override Stages B–C.

### Claims to re-check before this ships

- **Cloudflare SRT, both directions:** "about 70–80 ms early" is 2026-09-29 (§18.13, the device
  agreed). "About 30–40 ms late" is 2026-10-05 (+27 ms, on the drifting MP4, §19.10 item 3) and
  2026-10-06 on the loop-exact `.mov` (§19.14):
  - seven readings over three reconnects, +37.7 … +43.4 ms;
  - Not Applicable every time, 0.0 ms of advance available.
  - Whether the direction depends on the session, the OBS set-up or Cloudflare is not known. The
    guide says "either direction" for that reason.
- **Cloudflare SRT "one frame late, then in sync after an interruption" and "every 20–30 min":** the
  90-minute hold (§19.8 D5) ran 2026-10-06 (§19.14) at O = 0, because nothing could be applied:
  - +41.27 → +44.19 → −0.14 → +0.54 ms at +0 / +30 / +60 / +90;
  - ❌ against the ±10 ms band.
  - §19.15: the +41 ms, and its −41.7 ms step (exactly one frame at 23.976), are in the timestamps
    Cloudflare delivered (beep PTS − flash PTS), on all three connections. Manifold's alignment held
    within ±3.3 ms throughout.
  - The step came during a 1.48 s input gap, on the video side (the audio PTS stayed continuous with
    its samples). Whether OBS's SRT output or Cloudflare re-stamped is not known.
  - Local SRT with a forced catch-up showed no step (§19.15 item 4).
  - "Up to about 40 ms in 25 minutes" is still §19.5's slope figure.
- **Cloudflare SRT "the sender must publish over SRT":** from one attempt on 2026-10-06 (§19.14 §2). A
  WHIP-published input gave 0 bytes in 32 s on the SRT output. Not checked against Cloudflare's
  documentation. Confirm before publishing.
- **WHEP (Cloudflare and MediaMTX) "the same on every connection; Save is fine":** this replaces the
  2026-10-06 draft's "different every connection, apply for the session" and "wait four minutes".
  Those came from a calibration bug (§19.15, BUGS.md FIXED 2026-10-06): on WHEP the figure left out
  the SR-line offset Manifold applies, so it read what is heard − that offset.
  - Fixed and re-measured 2026-10-06 (§19.15, "The fix, built and verified").
  - Cloudflare, re-read: §19.14's three connections read −4.8 / −4.5 / −4.5 ms (all eight runs
    −6.5…−2.7).
  - Cloudflare, measured live on the fixed build (2026-10-06 18:23, §19.15 "Cloudflare WHEP on the
    fixed build, live"): three connections, six calibrations, −64.8…−60.4 ms.
    - The SR line differed by up to 38 ms between them.
    - Apply and Save stored +63 ms. After a reconnect, the saved value loaded and the re-check read
      +1.4 ms.
  - MediaMTX: 16 / 16 calibrations over 8 reconnects on both configs read the +80 ms file at
    +75.1…+80.1 ms, each within 2.2 ms of ffmpeg's RTSP read.
  - At the device (recorder at 60 fps): two connections agreed with calibration within +1.7 / +0.5 ms.
  - The Cloudflare "within about 5 ms on every connection" is each session's spread (re-read 3.8 ms,
    live 4.4 ms). The MediaMTX "within 5 ms" is the 16.
  - ⚠️ **"About 5 ms … about 60 ms early" is two sessions with the same OBS set-up, six hours apart.**
    The cause of the change (OBS, its WHIP output, or Cloudflare) is not known.
    - "Calibrate again when the sender starts a new session" is inferred from those two sessions. It
      has not been tested across an OBS restart.
    - The live session was not checked at the device (Audio Hijack). The fixed formula's device check
      is MediaMTX's `cap2`.
    - Confirm before publishing.
- **MediaMTX `useAbsoluteTimestamp` drift note** (0.25 s an hour at 23.976 on the default config) is
  from device captures (§18.21–§18.25), not from calibration. The bug does not touch it.
- **SDI:** the −30 ms limit is from one session's log plus an ear check on speakers Robbie judged
  inadequate. All SDI ear checks and device A/V on SDI are deferred to the Release-build check on the
  Resolve workstation (§19.10 item 2, §19.12).
- **The redaction sentence** matches `DiagnosticsRedactor` today: URL paths, queries, passphrases,
  stream IDs and keys are blanked; host and port survive. The support list assumes the BUGS.md
  pre-ship item "Export Diagnostics: add a Sync section per session". Until that lands, diagnostics
  carry no sync section.
- **The ProRes download** (`manifold-sync-clips-v1.zip`) is not uploaded yet, and its contents are
  not decided (BUGS.md pre-ship).
- **The Resolve steps** are written from §18.24's chain. Resolve-side loop playback of a master has
  not been checked on its own.
- **"Wait about a minute after connecting"** is general advice from §19.10 choice 2 (a 40 s settle on
  SRT) and §19.13 (NDI's 20–50 s start-up settle). It is not a rule the app enforces.
- **BUGS.md OPEN 2026-10-05, calibration sheet rate warning:** if built, update "The results jump
  around between runs".

### Screenshots

Existing captures are in `~/Desktop/manifold-shots/`. ⚠️ Several stage B window titles show test
names ("SRT debug URL", "MediaMTX Whip - Locla"). Recapture those with a plainly named saved stream
before publishing. Stage D captures predate the `.mov` clips (§19.11), so any visible clip file name
reads `.mp4`.

| Placeholder | Existing capture | Notes |
|---|---|---|
| A/V menu open on a live stream | `stageD/M01-av-menu.png` | |
| Control bar badge and window title, +80 ms | `stageB/A02-whep-plus80.png` | test stream name in title |
| Saved-stream sheet, Audio offset field | `stageB/C01-sheet-field-mediamtx.png` | |
| Range error under the field | `stageB/F01-sheet-range-error-visible.png` | |
| "At most N ms" banner | `stageB/E01-srt-refusal-figure.png` (alt. `D01-srt-refusal-at-most.png`) | title reads "SRT debug URL" |
| "Can't move sound any earlier" banner | `stageB/A2-02-whep-refusal-none-left.png` | |
| (optional) range-end banner | `stageB/B04-srt-range-banner.png` | |
| Calibration: measuring | `stageD/S2-whep5994-02-progress.png` | |
| Calibration: result with Apply and Save | `stageD/S2-whep5994-03-result.png` | |
| Calibration: applied | `stageD/S2-whep5994-04-applied.png` | |
| Calibration: check in sync | `stageD/S2-whep5994-05-recheck.png` | |
| (optional) calibration idle | `stageD/S2-whep5994-01-sheet-idle.png` | |
| (optional) the same, no saved stream | `stageD/S1-srt23976-01…05` | |
| "Not applicable" result | `stageD/X01-result-not-applicable.png` | |
| NDI, Apply for Session only | `stageD/N02-result-ndi-session-only.png` (also `N01`, `N03`) | |
| HLS A/V menu | `stageD/H01-hls-av-menu.png` (older, plain-text control: `stageB/C04-hls-control-disabled.png`) | |
| HLS calibration sheet | `stageD/H02-sheet-hls-disabled.png` | |
| (optional) HLS nudge banner, field grayed | `stageB/C05-hls-nudge-note.png`, `stageB/C02-sheet-field-hls-disabled.png` | |
| Help ▸ Download Sync Clips… | `stageD/M02-help-menu.png` | |
| Save Sync Clip panel (rate line, rate menu) | — | **new capture** |
| A frame of the 23.976 clip with its label, and a flash frame | — | **new capture** (can be pulled from the clip with ffmpeg) |
| OBS Media Source properties, Loop on | — | **new capture** |
| OBS Settings ▸ Video, FPS 23.976 | — | **new capture** |
| Resolve timeline, loop on, video output settings | — | **new capture** |
| Help ▸ Export Diagnostics… (with Export Frame for Support… below it) | — | **new capture** |
