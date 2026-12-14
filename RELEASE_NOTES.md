# Manifold — Release Notes

Published with each release. `scripts/release-mac.sh` hands this file to the shared uploader,
which parses the section matching the version being released and puts the entries into the R2
manifest as a `notes` array. Keep entries short — they render in an update dialog, not on a
changelog page. Format notes are at the bottom.

## 1.0

- VoiceOver and Voice Control: every control in the player, the scopes, Markers, Settings and the other windows now has a name, and sliders and menus say their current value. Nothing looks or works differently.
- Settings ▸ Scopes & Guides ▸ Scope scale is now SDR scope scale: it applies when a scope shows SDR. Your choice carries over.
- The scopes' gear names the unit its SDR choice reads in, for example SDR (10-bit) or SDR (IRE).
- Fixed: audio-only files on SDI could start a Play one frame behind and, rarely, skip a frame.
- Coming in 1.1: XAVC (H.264 and HEVC in MXF), and loudness measurement (LUFS, true peak, LRA).

## 0.9.9

- New window size: Same as last window, in Settings ▸ General ▸ Windows ▸ Window size for new windows. Every new window opens at the picture size you last set, and a new file keeps the window's size, with black bars for a different shape. Added at a tester's request.
- In Same as last window, the picture's scale shows over it when the file changes, for example "Fit · 142%", and the window's title shows it while it's above 100%.
- A smaller download: about 25 MB, down from 51 MB. The guide screenshots are compressed and show at the same size.
- The download is now named Manifold-0.9.9-33.dmg: the version, then the build.
- Fixed: the Waveform, Parade and YRGB Parade showed regular dim rows (combing) or isolated dim lines on 10-bit video-range footage.
- Fixed: scope brightness pumped during playback and scrubbing. Each part of the trace's brightness now depends only on its own data, so sparse pictures look brighter and flat ones dimmer than before.
- Fixed: Field 1, Field 2 and Deinterlace were slightly dark. They now match the source exactly.
- Exported frames, LUT output and SDI from 4:2:0 and 4:4:4 sources are now rounded exactly (SDI from 4:2:2 without a LUT is unchanged), and so is the window picture when it's scaled.

## 0.9.8

- Help ▸ Manifold User Guide and Help ▸ Sync and Color Guide now have screenshots throughout. Footage courtesy of Poor Bear Films, from the film The Power We Hold.
- Typing a period in the timecode box enters two zeros, as in Resolve and Media Composer: 1.. goes to 00:01:00:00.
- Fixed: the Tags, Subtitles and DeckLink menus showed some section headers twice. In the DeckLink menu, "Match source — unavailable" now sits below the modes.

## 0.9.7

- Audio stats in the Inspector: click Scan Audio to measure every channel of every audio track in a file. Each channel reads Present or Silent, with its peak and RMS in dBFS. The scan runs in the background, and the results are remembered for the file.
- A channel is Silent when its peak is below −90 dBFS. Flip calls a channel silent by its average (RMS) instead, so a channel that's empty except for a short click can read Silent in Flip and Present in Manifold.
- If macOS can't give Manifold its license (a locked keychain, or access refused), Manifold keeps working for up to 7 days after it last read it, then shows "Manifold can't read its license" with Try Again. Your license is never removed or changed.
- A Sony X-OCN file now says it's Sony X-OCN, which Manifold doesn't play, instead of naming an unrecognized codec.
- The Inspector scrolls when it's taller than the window.
- Help ▸ Export Diagnostics… holds much more of a live stream: about 70 minutes of an SRT session, up from about 7.
- Fixed: very rarely, an audio-only file playing to SDI could repeat a frame partway through a Play.

## 0.9.6

- Help ▸ Manifold User Guide opens the whole guide in one window, with a sidebar of chapters and ⌘F search across all of them.
- Markers to and from Avid Media Composer: File ▸ Export Markers… can write Avid Media Composer (XML), and File ▸ Import Markers… reads Media Composer's marker exports. Timecode, duration, name, notes and color carry over.
- Markers to and from Final Cut Pro: Export Markers… can write FCPXML, which Final Cut imports as a new event holding the clip with its markers. Import Markers… reads Final Cut's .fcpxml and .fcpxmld exports. Final Cut has no marker colors.
- A file Manifold can't play, such as a JPEG 2000 or H.264 MXF, now says which format it is instead of opening to an empty window, and output goes to black.
- Clearer names and messages: connection errors say what to try next and stay until closed, connecting shows a notice, menu items that can't act are grayed out, and File ▸ Start DeckLink Output / Stop DeckLink Output says what a click does.
- Export Frame confirms each save with a banner, or says why it failed. NDI problems now show a banner, and a connected NDI source that stops sending is disconnected with a message.
- The antenna button stops any live stream, as its tooltip says. It used to connect NDI when an SRT, web or HLS stream was playing.
- Some items were renamed, among them Export Shortcuts and Streams… (was Export Settings…), Show Markers Window, Match source, Grid brightness (was Graticule brightness), and the macOS, Reference and Bypass display modes.

## 0.9.5

- Repeated frames on SDI during playback are now very rare, at 23.976, 25 and 59.94, including with a display running at a scaled resolution. Very rarely, one frame can still repeat at the start of a Play at 59.94.
- If the card stops asking for SDI sound during playback, Manifold restarts the output after 3 seconds. If it happens again within a minute, Manifold shows "SDI sound stopped; restart output": stop and start output to bring the sound back.
- Fixed: very rarely, after a seek during playback, SDI's sound could stay silent for about a minute while the picture played.
- If the picture stops updating, Manifold now recovers in about 0.2 seconds instead of about 0.4.
- Manifold reads the markers embedded in a file: QuickTime chapter tracks, MP4 chapters, and Premiere Pro's Comment and Chapter markers. They show beside your own and can't be edited. Mark ▸ Convert All File Markers to Markers, or a file marker's right-click menu, makes editable markers. View ▸ Show File Markers hides them.
- File ▸ Export Markers… can write Premiere Pro (XML). In Premiere, File ▸ Import opens it as a sequence holding your clip with its markers, at the file's own timecode. Every marker arrives as a Comment marker, and Manifold's 16 colors map to the nearest of Premiere's 8.
- Export Markers… can also write a chapter list for ffmpeg or for a YouTube description, timed from the file's first frame. Manifold says if a YouTube list breaks one of YouTube's chapter rules. Only converted file markers are exported.
- Manifold now finds a file's start timecode in QuickTime metadata and Premiere's XMP when it has no timecode track or container timecode. The marker start timecode can replace a start found there.
- Scopes: a new YRGB Parade, brighter graticules, and Settings ▸ Scopes & Guides ▸ Scopes ▸ Graticule brightness. If you preferred the old look, lower Graticule brightness.
- The Markers slot's gear menu has Open Markers Editor and a text size (Small, Medium, Large), also in Settings ▸ Scopes & Guides ▸ Scopes. Hovering a row in the Markers list now shows its details.

## 0.9.4

- Markers: press M to mark the frame on screen, even while playing. A marker has a name, notes, keywords, a duration and one of Resolve's 16 colors. There is one marker per frame. ⇧M edits a marker, ⌥M adds one and opens it for editing, and I and O mark a span.
- The Markers list sits in a scope slot or in its own window (⌃⌘M), with a thumbnail for each marker. Click a marker to jump to it; double-click to edit it.
- Round trip with DaVinci Resolve. File ▸ Export Markers… writes a marker EDL that Resolve imports onto a timeline at the file's own timecode, frame-exact, drop-frame included. File ▸ Import Markers… brings Resolve's markers back. Markers also export as CSV and plain text. Keywords don't travel through EDLs (a Resolve limit).
- Markers are saved per file on this Mac, never written into your media, and follow the file if it's renamed or moved. You can turn that off in Settings ▸ Files.
- Files without timecode count markers from 00:00:00:00. If your Resolve timeline starts at 01:00:00:00 (Resolve's default), set the marker start timecode in the Markers slot's gear menu before exporting, so the markers land on the right frames. When you import an EDL that's an hour off, Manifold offers to shift it.
- View ▸ Show Markers hides markers without deleting anything.
- Share Frame… (⇧⌘E) sends the current frame as a JPEG through the macOS share menu. HDR (PQ/HLG) pictures are tone-mapped to SDR for sharing; Export Frame still saves the full-quality PNG, HDR included. For HDR pictures the menu reads "Share Frame (SDR)…" and the shared file name ends in " SDR".
- Export Frame… and Share Frame… now name files after the clip and its timecode (e.g. "MyClip 01-02-14-05"), or the stream and the date and time. Settings ▸ Frame Export can put exported frames in a folder per clip.
- DeckLink: Open Desktop Video Setup… is in Settings ▸ DeckLink Output and the DeckLink menu. Sub-devices the card's connector mapping makes inactive are grayed out, and if a mapping change makes the output's sub-device unusable while output is on, output stops with a message saying why.

## 0.9.3

- SDI sound was about 2.5 frames late against its picture in 0.9.0 to 0.9.2. It is now in sync. Stream calibrations stay valid. If you set a stream's audio offset by ear against an SDI monitor, it will now play about 2.5 frames early: reset it.
- Files with sound no longer repeat or skip a frame on SDI during long playback. With DeckLink output on, file playback now follows the card's own clock, as files without sound have since 0.9.2.
- SDI sound stays locked to its picture, sample for sample, through Play, Pause, seeks, loops and output restarts.
- With DeckLink output on and sound on the Mac, the Mac's sound now stays locked to the SDI picture, through long playback and changes of output device. The window's picture runs ahead of both by about 0.1 s at 59.94 and 0.2 s at 23.98, the time a frame takes to reach SDI.
- Audio-only files now play to SDI and HDMI, with the same card the window shows: name, format, channels, sample rate and length. Their sound follows the audio destination like a video file's, so with the destination set to SDI the Mac no longer plays it too. 44.1 kHz files are converted to 48 kHz for SDI.
- SDI sound no longer goes silent for the rest of the session when the Mac's sound output changes during playback, for example when a screen-sharing app connects.
- Starting DeckLink output no longer skips a frame on SDI shortly after it starts, and at 59.94 it no longer sometimes repeats a frame in the first seconds.
- If SDI sound starts silent, Manifold now notices and restarts the output, a short break in picture and sound. This is rare, and seen when the same card is also capturing. If your DeckLink 8K Pro also captures, we recommend a connector mapping in Desktop Video Setup that gives output and capture separate sub-devices, such as "SDI 1 In or Out".
- Not tested with a genlocked DeckLink card (house reference). If you use reference and see a problem, let us know.

## 0.9.2

The update dialog's notes: plain text, most consequential first. The dialog shows six and folds the
rest behind "Show more".

- The picture could freeze during long playback, in the window and on SDI, and SDI audio went silent, until Manifold was restarted. Manifold now detects this and recovers in under half a second. You see the picture hold for about a third of a second, then jump ahead about 20 frames to catch up. SDI audio plays straight through, with no gap or jump.
- Files without sound no longer repeat or skip a frame on SDI during long playback. SDI output now follows the card's own clock for these files. Files with sound are next.
- Help ▸ Export Diagnostics… now includes a Picture Recovery section.
- Export Settings and Import Settings, in Settings ▸ General, move your keyboard shortcuts and saved streams to another Mac. Streams are exported only in an encrypted file, with a password of at least 12 characters. The password can't be recovered.
- Importing streams only adds: a stream with the same name and URL is skipped, and the same name with a different URL or passphrase is added as "(copy)". Undo Import on the summary takes an import back. The automatic backup and Restore from Backup cover shortcuts only, so keep your exported file.
- Manifold now opens still images, shown as macOS shows them: every SDR format your Mac can read, plus HDR AVIF and Ultra HDR (gain-map) JPEG. Color controls don't apply to a still. DPX stills aren't supported.
- Manifold now opens audio-only files: WAV, AIFF, Broadcast WAV, MP3, M4A, AAC and audio-only movies. Play, seek, loop and meter them.
- While a still or an audio-only file is open, SDI and HDMI keep their mode and send black with silent audio.
- Audio-only files play on the Mac even when the audio destination is SDI. Sending them to SDI comes in 0.9.3.
- Scopes on a still read the file's stored values. A gain-map file is scoped from its SDR base image, and the scope header says so.
- Audio files show their channel layout by name, such as 5.1 or 7.1, when macOS can read one from the file. This applies to the Inspector for video files too.
- The Inspector shows a Broadcast WAV file's timecode or time reference, and its origination date.
- Settings ▸ Files can now make Manifold the default app for WAV, AIFF, MP3, M4A and AAC, one type at a time. Nothing changes until you choose.
- Settings ▸ DeckLink Output ▸ Audio at launch chooses where sound goes when Manifold starts. The toolbar picker now changes it for the session only, and can be set with output off.
- Double-click a .manifoldsettings file, or drop one on a player window, to preview its import in Manifold. Nothing changes until you click Import.
- Deleting a saved stream now asks first, because it removes the stream's saved URL and passphrase from this Mac for good. Undo Import asks too when it would remove streams.
- With autoplay off, opening a file over one that is playing no longer leaves the transport stuck, with Pause showing and nothing moving.
- PQ in As macOS Shows It stays correct when you move a window to another display. No mode switch needed.
- System Services shortcuts, such as ⇧⌘L for Search With Google, keep their keys inside Manifold.
- The transform readout says "white and black" instead of "Lb/Lw".

## 0.9.1

The update dialog's notes: plain text, most consequential first. The dialog shows six and folds the
rest behind "Show more". The full notes for testers are `docs/release-notes/0.9.1.md`; the internal
changelog is `docs/release-notes/0.9.1-changelog.md`.

- Build 23: if you clicked the This display checkbox in 0.9.1 build 22, check it's still set the way you want in Reference. The checkbox is now grayed when it should be, and the section says when it applies.
- SDI no longer stutters with a 60 Hz main display: output is timed by its own frame rate, and 1080p119.88 is frame-accurate.
- HDR in As macOS Shows It now matches QuickTime: HLG and PQ highlights roll off instead of clipping.
- HLG in Reference is no longer far too bright. It follows BT.2408, with reference white at 203 nits.
- iPhone 120 fps clips and other high-frame-rate files play instead of freezing.
- Each window keeps time with the display it is on, and live 59.94 plays smoothly on a 60 Hz display.
- The control bar fits narrow and vertical windows, and Help ▸ Sync and Color Guide is built in.
- Saved streams and their A/V offsets carry over; there's no need to recalibrate.

## 0.9.0

The update dialog's notes: plain text, most consequential first. The dialog shows six and folds the
rest behind "Show more". The full notes for testers are `docs/release-notes/0.9.0.md`; the internal
changelog is `docs/release-notes/0.9.0-changelog.md`.

- After you open 0.9.0, don't go back to 0.8.4: your saved streams won't connect there, and editing them in 0.8.4 can delete them.
- Sound and picture stay in sync on SRT, WHEP and NDI, with less delay. The new A/V menu measures a stream's offset and saves it.
- Color, per window: macOS, Reference (BT.1886) or Bypass. Override a file's or stream's color tags, or load a .cube LUT.
- SDI and HDMI tell the monitor when the picture is HDR, fill the output mode at any picture size, and send interlaced files as 1080i.
- SRT plays HEVC, including 10-bit HDR, shows picture in a second or two, and no longer breaks up or loses its sound.
- Your license and saved streams now live in the macOS Keychain. They move there by themselves the first time 0.9.0 opens.
- New tabbed Settings, a Highlight color, and Keyboard Shortcuts… to see and change every key. Some keys have moved.

## 0.8.4

- Live streams now carry audio on SDI. SRT, HLS, WHEP and NDI were all silent on the card before this.
- NDI sources now play audio on the Mac.
- Fixed: NDI audio was being rebuilt by the receiver instead of passed through. You now hear what the sender is sending.
- SDI output follows the source's resolution and frame rate on its own — files and all four stream types.
- You can still choose the output mode by hand, and a source that doesn't state its frame rate now says so.
- When the output mode doesn't match the source, Manifold tells you the picture is black instead of just showing black.

## 0.8.3

- DNxHR 4:4:4 files now decode correctly. They previously came up green and magenta — Manifold's
  own decoder can't read that profile. With Apple's Pro Video Formats installed, those files now
  go to the system decoder instead. Without it the picture is still wrong, but Manifold now says
  why rather than leaving you wondering whether the file is broken.
- Fixed: some MXF files declare full range in a way Manifold wasn't reading, so they came up with
  lifted blacks and clipped highlights. The inspector now reports what the file actually declares.
- Open Recent in the File menu.
- The inspector reports display aspect ratio — 1.78, 2.39 and so on — alongside the raster and
  pixel aspect.
- Pro Video Formats is listed in Settings under I/O and Runtimes, alongside the NDI runtime and
  DeckLink. It's an optional Apple package that adds AVC-Intra, XAVC, IMX, DVCPRO HD, uncompressed
  and ProRes RAW to what Manifold can open.
- Caption rows in the inspector are simpler: they say whether a service carries data, and the
  detail has moved to Export Diagnostics.
- Fixed: the app could take a long time to show its window at launch while it read your license
  from the keychain.

## 0.8.2

- Fixed: ARRI open-gate files were drawn slightly narrow, and the scopes were reading about 32
  columns of black at each edge. Manifold now crops to the picture the file declares, so what you
  see and what the scopes measure are the actual image.
- HLS streams. Paste an .m3u8 link and it plays, with the scopes and SDI following as they do for
  any other source. Video only in this release; audio is next.
- The inspector now reports embedded closed captions — CEA-608 and CEA-708, which services are
  present, in what language, and whether they carry any data. Reading them is a later release.
- Known: DNxHR 444 files may show incorrect color. A fix is in progress.

## 0.8.1

- Reference markers on the waveform, parade and vectorscope, alongside the one already on the
  meters. Type a value — a code, a nit level, a percentage, a hex color — and a line or a ring
  marks it. Two per scope.
- A skintone axis on the vectorscope, off by default, in the scope's own options.
- Scope options now open in a panel rather than a menu, so you can change several things without
  it closing each time.
- Manifold can now be the default app for MXF, QuickTime and MP4 files. Set it per file type in
  Settings; the file types you don't set are left alone.
- Fixed: some text read "licence" where it should have read "license".

## 0.8.0

- SRT streams now carry audio, including multichannel. Channel order is read from the stream
  rather than assumed.
- MXF and DNx files with several audio tracks can now be switched between. 0.7.0 said any audio
  track could be selected — that was true for QuickTime and MP4 but not for MXF, which only ever
  played its first track. It does now.
- The inspector shows audio tracks for MXF files, which it never has. Codec, layout, sample rate
  and bit depth, one row per track.
- Surround channels are named the way delivery layouts name them. Some files declare their
  surrounds in a way that was reaching the meters as Lsd and Rsd; a 5.1 has one surround pair and
  it reads Ls and Rs, and a 7.1 reads Ls Rs Lss Rss.
- Fixed: seeking an MXF could briefly play a moment of audio from before the seek.
- Scrubbing now shows real decoded frames from the file, so the picture you see while dragging
  is the frame you land on.
- Scopes move while you scrub. They used to freeze for the whole gesture.
- Fixed: HDR files no longer dim to SDR while scrubbing.
- Scrubbing MXF and DNx is much faster, and HDR MXF previews are no longer flattened to SDR.
- SDI output now follows the scrub, matching the desktop and the scopes. It previously held the
  frame you started from — worth knowing if you monitor SDI in a suite.

## 0.7.0

- Streams now carry audio. WHEP streams have never had sound — it simply wasn't received. Audio
  now plays in sync with picture, feeds the meters, and goes out over SDI like any other source.
  SRT audio is next.
- Stream audio stays locked to picture for the length of a session, rather than drifting apart
  over several minutes.
- A lost packet no longer freezes the picture for around 22 frames. Incomplete frames are now
  skipped and the previous frame held, instead of being sent to the decoder and triggering a
  keyframe wait. Measured over 13 minutes on a real connection: 82 packets lost, 62 recovered,
  no decode errors.
- New audio meters, a fifth scope alongside waveform, RGB parade, vectorscope and CIE. Channels
  are labeled with their roles from the file — L, R, C, LFE, Ls, Rs — where the file declares
  them.
- Multi-track files: any audio track can now be selected. Previously only track 1 played.
  Switching tracks no longer disturbs video playback.
- Window titles now show the file or stream name. N shows the full name in the HUD.
- Fixed a bug in the Window menu that was preventing correct display.
- Removed a duplicate About entry in the Window menu

## 0.6.2

- Fixed: license keys were not surviving app updates. The key itself was always safely stored —
  the app was checking a separate settings file first and giving up before it ever read the key.
  It now reads the key first, so your license carries across this and every future update. You
  should not need to enter it again; if you were asked to re-enter it after the last update, this
  build restores it on its own the first time you open it.
- Play/pause, the scrubber, J/K/L, the arrow-key jog and timecode entry are now grayed out while a
  live stream is showing, with a tooltip saying why. They never did anything on a stream — a live
  source has no playback position to move to. Volume, mute, scopes, guides, framing, raster size,
  frame export and the inspector all stay available as before.
- Saved stream passphrases are handled more carefully: if one cannot be read, Manifold now says so
  and leaves it alone instead of connecting without it and reporting a confusing connection error.
- Diagnostics exports now lead with a network path section, so a report from a fast local
  connection and one from a loaded or distant link can actually be compared.

## 0.6.1

- Streams recover better on a lossy connection: lost packets are now re-requested rather than
  waiting for the next keyframe.
- Resizing a window from a corner now follows the pointer instead of fighting it.
- Fixed: the NDI runtime download link pointed at the Windows installer. It now gets the macOS one.
- Still images now say they are not supported, instead of quietly doing nothing.
- Dropping a file that can't be opened no longer replaces the one you were watching.

## 0.6.0

- Windows are now independent: each one has its own file, its own scopes, and its own transport.
- Only one window plays at a time — clicking into another window pauses the first.
- Scopes and the control bar no longer shrink the picture. The window grows instead.
- Drag the divider above the scopes to make them taller.
- New raster size control: 100%, 75%, 50%, 25% or fit to screen, where 100% is one source pixel.
- Type a timecode to go to it. Arrow keys step a frame, hold Shift for a second.
- Drop a file onto a window to replace what it is showing.
- The Refresh button now lights up when the file changes on disk.
- Fixed: streams no longer assume 16:9 — vertical and 4:3 sources are framed correctly.
- Autoplay is now off by default.

## 0.5.1

- Fixed: some files played as a black screen, depending on how their audio track was recorded.
- Files that can't be opened now say so, instead of loading into an empty player.
- Scope value labels now sit clear of the trace, so they stay readable on a bright picture.
- Scope traces are brighter by default.
- Check for Updates… in the Manifold menu, and Manifold now tells you when a new build is out.

## 0.5.0

- First tester release.
- Play files, and live streams over SRT, WHEP and NDI.
- SDI output via Blackmagic DeckLink.
- Scopes: waveform, vectorscope, parade and CIE.
- Export Diagnostics… in the Manifold menu, for sending us logs when something goes wrong.
- Saved streams can be edited in place, and passphrases are kept in your keychain.

---

# Format

A release section is a level-2 heading whose text is the version, followed by bullets:

> `## 0.5.0`
> `- One short line per entry.`
> `- Another entry.`

Rules the parser enforces:

- The heading must match `MARKETING_VERSION` from project.yml exactly. A `v` prefix is accepted.
- Entries are `-` or `*` bullets, collected until the next level-2 heading.
- Anything in the section that is not a bullet — prose, sub-headings — is ignored.
- Fenced code blocks are stripped before parsing, so an example section inside one cannot be
  mistaken for a real release. This section deliberately uses blockquotes rather than a fence
  anyway, so the real notes above are the first `## 0.5.0` in the file under either rule.

**Newest version first.** The parser takes the first matching heading, so ordering is a second
line of defense against a duplicated section.

If there is no section for the version being released, the release still goes out: the uploader
warns and publishes an empty notes array. It will not fail a build that is already signed,
notarized and verified.
