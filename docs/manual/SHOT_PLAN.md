# Shot plan: screenshot week

The order to take the 63 rows of `docs/manual/SCREENSHOTS.md`: the User Guide's 46 placeholders, the Sync and Color
Guide's 16, the markers-export retake and the new audio stats shot. Not shipped. **SCREENSHOTS.md stays the
authority** on what each picture shows. This file only puts the rows in setup order and adds how to get there safely.
Where the two disagree, SCREENSHOTS.md wins. Bring the disagreement back so one of the two can be fixed.

Planned 2026-12-06 against 0.9.7 (build 30, `project.yml`). Nothing is captured yet: `docs/manual/images/` and
`docs/guides/images/` don't exist.

**63 files, 56 to 58 captures.** Five rows are a second save of another capture (marked **⧉**). Two more,
lut-outputs and transform-chain, are a second save if their first capture already shows what they need.

Flags used below:

- **[HW]**: needs hardware or a live sender: DeckLink, NDI from OBS, SRT from OBS.
- **[STATE]**: needs a state that isn't the default: an error banner, a refused offset, a calibration in progress, a
  changed setting. The row says how to reach it and how to undo it.
- **[DECIDED Dn]**: was an open decision; Robbie decided it on 2026-12-06. § 11 has each decision.

---

## 1. The build you shoot with, and the states no shot may show

**Shoot on a team-signed `.build-cc` Profile build of HEAD. Never on `/Applications/Manifold.app`.** The session
builds and launches it. Robbie drives the UI and takes the pictures.

| Step | Who | What |
|---|---|---|
| Build | session | `xcodebuild -project Manifold.xcodeproj -scheme Manifold -configuration Profile -derivedDataPath ./.build-cc/shots build`, **without** `CODE_SIGNING_ALLOWED=NO`. Automatic signing with team 8UQ7MDM87B (`project.yml`) lets the build read its license with no Keychain prompt. |
| Before launch | session | `scripts/manifold-proc.sh guard`, chained with `&&` to the launch. If the installed app is running, stop and report it. Tell Robbie before launching: the build takes focus. |
| Launch | session | Run the binary by its **absolute** path (`…/.build-cc/shots/Build/Products/Profile/Manifold.app/Contents/MacOS/Manifold`) and keep its PID. No harness environment variables (see below). |
| Open files | Robbie | File ▸ Open… or File ▸ Open Recent. The session can also run `scripts/manifold-proc.sh open <pid> <file>`. |
| Quit | session | `scripts/manifold-proc.sh quit <pid>`, then `guard` again. Never ⌘Q sent by a script, never quit by name. |

**Why team-signed.** An unsigned build gets a Keychain prompt at launch. If that prompt is denied outside the
Keychain-fault grace, the build sits at the **Keychain gate** with every window disabled (`App/LicenseManager.swift`,
`KeychainGateContent`). A team-signed build reads the real license and shows neither.

**Why no harness variables.** `MANIFOLD_LICENSE_HARNESS=<name>` points the license at an empty harness service but
leaves the trial clock on the real one (`App/KeychainStore.swift:150-160`). The build would then be in its trial and
put the trial notice banner on the first window (`App/ContentView.swift:1435`, `App/LicenseManager.swift:953`).
SCREENSHOTS.md rules out license status in any picture. `MANIFOLD_DEBUG_DIAL_URL` dials a URL with no saved name, so
the title and menus could show the address (the av-offset-badge row needs the saved name). `MANIFOLD_DEBUG_MENU` adds
menu items that aren't in the guides. `MANIFOLD_DEBUG_STREAMS_SANDBOX` runs headless and exits.

**No shot needs the trial screen, the Keychain gate or a license sheet.** If any of them appears, stop and don't
save the shot. The Settings ▸ **License** pane is out of every picture: pick panes from the sidebar and never
capture with License selected.

**The update alert.** If the published manifest is newer than build 30, every launch puts up an app-modal update
alert. Click **Not now** (by hand). Check the manifest's build before the first launch.

**Restoring settings.** This build shares `com.graviton.manifold` with the installed app, so every setting a shot
changes is a real setting. Undo each one through the UI as its row says. As a safety net, before the first launch
the session saves a snapshot of the domain to `~/Code/_scratch/manifold-shots/` (a read). After the last quit it
compares key by key and **prints only the names** of keys that changed. Leave out `license.*`, and never print a
value. `license.keychainFaultGraceUntil` is expected to change: a signed launch refreshes it. Never restore the
snapshot wholesale. Never write `streamBookmarks`, even when it differs. If any other key needs a write, write that
one key, read first, chained with `&&` (CLAUDE.md § Rules). Delete the snapshot folder when the week is done.

---

## 2. Before the first shot

| # | Check | Notes |
|---|---|---|
| P1 | **LG in a Retina mode:** System Settings ▸ Displays ▸ LG ▸ "looks like 1920 × 1080". | Today it runs at 1×. Check the first capture: its pixel size must be twice the window's size in points. Put the LG back at the end of the week. The ASUS is used for nothing. |
| P2 | Appearance **Dark**. | |
| P3 | **Hide everything else:** quit or hide (⌥⌘H from Finder) every app with private content: mail, chat, VS Code with this session, browsers, OBS until § 8. Use a plain dark desktop picture. | A by-hand capture can catch whatever is behind a menu or a window's corner. See § 2.1. |
| P4 | **HDR off** on the LG for §§ 3–6 and 8. Turn it on only for § 7. | |
| P5 | Settings ▸ Files ▸ **Frame Export** reads **Desktop**. | Several shots need Desktop, and frame exports land there. |
| P6 | Make the two folders as the first shot is saved: `docs/manual/images/`, `docs/guides/images/`. | |
| P7 | **[DECIDED D2]** Test LUT: `~/Code/Manifold/fixtures/guide/guide-warm.cube`. | Made 2026-12-06: synthetic, 33-point, TITLE "Guide Warm", a gentle warm look (R × 1.04, G × 1.005, B × 0.92 on display code values). Recipe in `fixtures/guide/README.txt`. |
| P8 | **[DECIDED D3]** Still: `~/Code/Manifold/fixtures/stills/guide/guide-scope-skin-1080p.png`. | Made 2026-12-06: one frame (1 s) of `scope_skin_1080p.mov`, 1920 × 1080 RGB PNG tagged BT.709 (cICP 1/1/0/1). Recipe in `fixtures/stills/guide/README.txt`. No camera-roll pictures (the `IMG_…` files). |

### 2.1 How to capture

- **Every shot with SnapNDrag Pro, never the system's ⇧⌘4 or ⇧⌘5** (Robbie, 2026-12-11). SnapNDrag Pro tags Apple's
  **Generic RGB** profile, as every guide shot carries; a system capture tags the display's own profile ("LG TV SSCR2"
  on the LG), and the guide renders that file's tones slightly differently from its neighbors. Check each file with
  `sips -g profile <file>`: it must read **Generic RGB Profile**.
- **Window only (most rows):** SnapNDrag Pro's window capture, shadow off. Rename the file; don't re-encode it.
- **A row whose Capture names a menu, list, popover, panel or sheet [DECIDED D1]: a rectangle.** In macOS a menu
  or popover is its own window, so a window capture leaves it out. Use SnapNDrag Pro's selection (rectangle) capture
  with its timer, and open the menu during the countdown. P3 must hold: the rectangle takes whatever is behind the
  menu and the window's corners.
  - **One rectangle per size.** Leave the window where it is for the whole setup. Draw the rectangle around the window
    and the space its menus open into; the setups below already take each size's shots together. Redraw when the size
    changes (2f's wide and narrow windows, § 8's 25% window, the Settings window, a sheet's window) or a menu runs past
    the rectangle. Whether SnapNDrag Pro keeps the last rectangle between captures: UNKNOWN until tried. Check each
    capture's edges before saving.

  The Transform chain panel is a popover too: it closes when focus moves, so open it during the countdown. Check the
  first sheet capture (settings-export-streams): if a window capture includes the attached sheet, sheets use the plain
  window method. UNKNOWN until tried.
- **Hold-a-key rows (color-compare-badge):** SnapNDrag Pro's window capture with its timer. Click the window, then
  hold **C** in Manifold until the shutter. If the countdown takes focus from Manifold and the badge doesn't show, use the
  saved rectangle for that size instead.
- **Before saving any shot:** read the window title and every field. No URL, key, passphrase, path (except
  obs-media-source's), Mac name, IP address, license name or status.

---

## 3. Setup 1: no file open (11 shots)

**LG, dark, HDR off. A new empty window (⌘N), Always Show Controls on (⌥⌘T). Settings (⌘,) as it opens.**
DeckLink device connected (it normally is) for settings-decklink.

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 1.1 | start-empty-window | | New window, nothing in it: "Open a file — or connect a stream", Open… and Connect Stream…. Window at its new-window size; don't resize. | window | `docs/manual/images/start-empty-window@2x.png` | about 800 × 500 pt |
| 1.2 | settings-general | [STATE] | Settings ▸ **General**, **Window size for new windows** set to **Same as last window**. Highlight color at its default (yellow). Retaken 2026-12-11; Generic RGB. **Undo:** the setting back to what it was. | window | `docs/manual/images/settings-general@2x.png` | as it opens |
| 1.2a | window-size-menu | [STATE] | Same pane, the **Window size for new windows** menu open, **Same as last window** checked. A tight crop of the Windows section and the menu. **Taken 2026-12-11 with system ⇧⌘4 (a rectangle), so it carries the display's ICC profile (LG TV SSCR2), not Generic RGB like the other shots. Retake it with SnapNDrag Pro (§ 2.1) when convenient.** **Undo:** as 1.2. | rectangle (§ 2.1) | `docs/manual/images/window-size-menu@2x.png` | about 620 pt wide |
| 1.3 | settings-export-streams | [STATE] | General ▸ **Export Shortcuts and Streams…**: Keyboard shortcuts and Saved streams checked, **both password fields empty**. Then **Cancel**: never export. | window with sheet (§ 2.1) | `docs/manual/images/settings-export-streams@2x.png` | as it opens |
| 1.4 | settings-files | | **Files** pane. Frame Export reads **Desktop** (P5). | window | `docs/manual/images/settings-files@2x.png` | as it opens |
| 1.5 | settings-scopes | | **Scopes & Guides** pane at the defaults. If it isn't at the defaults, don't reset it: note what differs and ask. | window | `docs/manual/images/settings-scopes@2x.png` | as it opens |
| 1.6 | settings-decklink | [HW] DeckLink | **DeckLink Output** pane: "1 device (Desktop Video …)", Enable output on launch, Audio at launch, SDI scaling, SDI output modes. Change nothing. | window | `docs/manual/images/settings-decklink@2x.png` | as it opens |
| 1.7 | settings-sources | | **Sources** pane: NDI Runtime and Pro Video Formats rows. | window | `docs/manual/images/settings-sources@2x.png` | as it opens |
| 1.8 | shortcuts-window | [STATE] | Close Settings. **Help ▸ Keyboard Shortcuts…**, scrolled to Transport, Loop changed to **⌥L** so its dot shows. **Undo:** click Loop's arrow to put it back, and check the dot is gone. | window | `docs/manual/images/shortcuts-window@2x.png` | about 760 × 600 pt |
| 1.9 | support-diagnostics | [STATE] | In the empty window, **Help ▸ Export Diagnostics…**: no Connection chosen, City or region and What were you doing? empty, Include file names off. Then **Cancel**. | window with sheet | `docs/manual/images/support-diagnostics@2x.png` | window with the sheet |
| 1.10 | streams-sources-sheet | [STATE] | Arrow beside **Streaming** ▸ **Manage…**: saved streams by name, Add a stream fields **empty**. If any row shows an address, don't save. Close **without saving**. Add, edit and delete nothing (`docs/BUGS.md`, stream-bookmark durability). | window | `docs/manual/images/streams-sources-sheet@2x.png` | the window |

streams-sources-sheet is a Group F row. It's here because it needs no sender, and taking it before OBS runs keeps
it apart from a live stream.

---

## 4. Setup 2: the SDR clip (26 files, 22 to 23 captures)

**LG, dark, HDR off. Open `~/Code/Manifold/fixtures/scopes/scope_skin_1080p.mov`, View ▸ 50% (picture 960 × 540 pt),
Always Show Controls on, macOS display mode. Pause on a frame with skin and color in it.** Keep that frame for the
whole setup. The window size changes only in 2f.

### 2a. Scopes open (⌥⌘S): Waveform, Vectorscope, Parade

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 2.1 | welcome-window | | Controls showing, scopes open on Waveform, Vectorscope, Parade. Paused. | window | `docs/manual/images/welcome-window@2x.png` | 960 pt wide |
| 2.2 | scopes-strip | | The same state. Take it again rather than reusing 2.1, in case the two chapters want different framing. | window | `docs/manual/images/scopes-strip@2x.png` | 960 pt wide |
| 2.3 | scopes-picker | | Click the first scope's name: the list of scopes open. | window with the list (§ 2.1) | `docs/manual/images/scopes-picker@2x.png` | 960 pt wide |
| 2.4 | scopes-waveform-gear | | Waveform's **gear** open: Vertical scale · transfer, Reference markers. | window with the popover | `docs/manual/images/scopes-waveform-gear@2x.png` | window with the popover |
| 2.5 | scopes-vectorscope-gear | [STATE] | Vectorscope's **gear** open, **Skin tone line** on so it shows on the trace. Note first whether it was on. **Undo:** off again if it was off. | window with the popover | `docs/manual/images/scopes-vectorscope-gear@2x.png` | window with the popover |
| 2.6 | scopes-cie | [STATE] | One slot set to **CIE**: the 709, P3 and 2020 triangles. **Undo:** the slot back to what it was. | window | `docs/manual/images/scopes-cie@2x.png` | 960 pt wide |

Close the scopes (⌥⌘S) before 2b.

### 2b. Picture, Inspector, timecode

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 2.7 | start-timecode-entry | [STATE] | Click the left-hand timecode and type four digits (for example 0012), so a new timecode is being typed. Capture, then **Esc**. | window | `docs/manual/images/start-timecode-entry@2x.png` | 960 pt wide |
| 2.8 | files-inspector | | Inspector open (⌘I) beside the picture, scrolled to the top. Close it afterwards. | window | `docs/manual/images/files-inspector@2x.png` | window with the Inspector |

### 2c. Color: macOS mode first, then Reference, then back

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 2.9 | color-display-menu | | Click **Display transform**: macOS, Reference and Bypass, their second lines and keys. | window with the menu | `docs/manual/images/color-display-menu@2x.png` | 960 pt wide |
| 2.10 | display-transform-menu | ⧉ 2.9 | Save 2.9 again. | — | `docs/guides/images/display-transform-menu@2x.png` | 960 pt wide |
| 2.11 | color-compare-badge | [STATE] | macOS mode, **hold C**: the compare badge on the picture, and the window title naming Reference. Hold-a-key method (§ 2.1). | window | `docs/manual/images/color-compare-badge@2x.png` | 960 pt wide |
| 2.12 | compare-badge | ⧉ 2.11 | Save 2.11 again. | — | `docs/guides/images/compare-badge@2x.png` | 960 pt wide |
| 2.13 | color-transform-chain | | macOS mode, **Color ▸ Show/Hide Transform Chain** (⌥⌘4): Source, Transform, Display. | window with the panel | `docs/manual/images/color-transform-chain@2x.png` | window with the panel |
| 2.14 | color-this-display | [STATE] | **Reference** (⌥⌘2), Transform chain panel open on **This display**: BT.1886 **unchecked**, Display white and Display black as they are. Change no value. **Undo:** back to macOS (⌥⌘1). | window with the panel | `docs/manual/images/color-this-display@2x.png` | window with the panel |
| 2.15 | reference-this-display | ⧉ 2.14 | Save 2.14 again. | — | `docs/guides/images/reference-this-display@2x.png` | window with the panel |

Close the Transform chain panel. Check the mode reads macOS before 2d.

### 2d. Tags and LUT

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 2.16 | color-tags-menu | | No correction on. Click **Tags**: Auto, the five presets, Reset to File's Tags, Next Tag Override, Load LUT…. | window with the menu | `docs/manual/images/color-tags-menu@2x.png` | 960 pt wide |
| 2.17 | color-override | [STATE] | **Tags ▸ Rec.2020 SDR**, then open **Tags** again and change one tag in Override: the presets, the Override section with the changed tag, Reset to File's Tags at the top. **Undo:** **Tags ▸ Auto**, and check the Source line reads the file's own tags. | window with the menu | `docs/guides/images/color-override@2x.png` | 960 pt wide |
| 2.18 | color-lut | [STATE] [DECIDED D2] | **Tags ▸ Load LUT…** with `~/Code/Manifold/fixtures/guide/guide-warm.cube`. The picture warms gently; that is the look. The open panel will show a path: don't capture it. Then open **Tags** again: the LUT's name, LUT Outputs, Bypass LUT, Remove LUT, Recent LUTs. | window with the menu | `docs/manual/images/color-lut@2x.png` | 960 pt wide |
| 2.19 | lut-outputs | [STATE] ⧉ 2.18 if it shows Interpolation | The same menu, also showing **Interpolation**. If 2.18 already shows it, save 2.18 again. **Undo:** **Remove LUT**. | window with the menu | `docs/guides/images/lut-outputs@2x.png` | 960 pt wide |

Recent LUTs keeps the test LUT's name after Remove LUT. It's a neutral name, so leave it.

### 2e. Framing guides, frame export, subtitles

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 2.20 | guides-popover | [STATE] | Click **Framing guides**: Broadcast safe zones on, Frame guide **2.39**, Social media safe zones off. Note the settings before, to undo them. | window with the popover | `docs/manual/images/guides-popover@2x.png` | window with the popover |
| 2.21 | guides-on-picture | [STATE] | Popover closed, pointer off the window so the controls hide: the action-safe and title-safe boxes and the 2.39 guide. **Undo:** guides back to what they were before 2.20. | window | `docs/manual/images/guides-on-picture@2x.png` | 960 pt wide |
| 2.22 | export-frame-message | [STATE] | Controls back (Always Show Controls), **⌥⌘E** with Frame Export on Desktop: the message at the top of the picture naming the saved file, with Show in Finder. **Undo:** delete the PNG from the Desktop. | window | `docs/manual/images/export-frame-message@2x.png` | 960 pt wide |
| 2.23 | files-subtitles-menu | [STATE] | (Group D row, same clip.) Load `~/Code/Manifold/fixtures/guide/scope_skin_1080p.srt`, go to about **1 s** so "Subtitle test" shows, pause, open the arrow beside **Subtitles**. **Undo:** clear the subtitles. | window with the menu | `docs/manual/images/files-subtitles-menu@2x.png` | 960 pt wide |

### 2f. Window width, then SDI output

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 2.24 | start-controls | | Drag the window wide until the More button (…) disappears and every control shows. | window | `docs/manual/images/start-controls@2x.png` | as wide as needed, under 1200 pt |
| 2.25 | start-more-menu | | Drag it narrow (about 560 pt) and click **More (…)**: the menu with the controls that moved into it. | window with the menu | `docs/manual/images/start-more-menu@2x.png` | about 560 pt wide |
| 2.26 | sdi-menu | [HW] DeckLink [STATE] | **View ▸ 50%** again. Output on (**⇧⌘D**) to the DeckLink device, then the arrow beside the **TV** button: Output device, Audio destination, Output mode, Signal. The picture also goes out over SDI to the reference monitor; that's expected. **Undo:** stop output (⇧⌘D), and check the TV button is off. | window with the menu | `docs/manual/images/sdi-menu@2x.png` | window with the menu |

---

## 5. Setup 3: the audio stats shot (1 shot, new)

**LG, dark. Open `~/Code/Manifold/fixtures/audio-stats/s4-mxf-4stereo.mxf` in a fresh window, View ▸ 50%.**

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 3.1 | files-audio-stats | [STATE] | Inspector (⌘I), **Audio** section, **Scan Audio**, wait until it finishes: four stereo tracks, Present and Silent channels, the footer with the silence rule. Scroll the Inspector so the whole Audio section shows; the title rows above it may scroll off. | window | `docs/manual/images/files-audio-stats@2x.png` | window with the Inspector |

The scan result is kept in the per-file stats cache (`docs/PRIVACY_AUDIT.md`). It holds only the fixture, so
nothing needs undoing. **Follow-up after the shot (docs, separate commit):** the row says the shot isn't linked from
`docs/manual/02-opening-files.md` § Measure a file's audio (line 73). Add the image reference there, then the
build's `--check` counts it.

---

## 6. Setup 4: the markers clip (5 shots, including the markers-export retake)

**LG, dark. Open `~/Code/Manifold/fixtures/markers/mk-2398-tc.mov`, View ▸ 50%, Always Show Controls on.** Add five
or six markers in different colors with short neutral names ("Check flash", "Logo", "Title safe") and one span
(I, O, M). Give one marker a one-line note and two keywords, for 4.2. Write the names down, to delete exactly
those afterwards. **Use only this file:** `fixtures/markers/` also holds folders from outside sources
(`for joey`, `joey xml 2`, `p2`). Don't open them for a shot.

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 4.1 | markers-scrubber | | Controls showing: flags in their colors on the scrubber, the span as a band. | window | `docs/manual/images/markers-scrubber@2x.png` | 960 pt wide |
| 4.2 | markers-edit | | Playhead on the marker with name, note and two keywords. **⇧M**: the marker window. Close it **without changing anything**. | the marker window | `docs/manual/images/markers-edit@2x.png` | the marker window |
| 4.3 | markers-scope | [STATE] | Scopes open, one slot set to **Markers**, thumbnails on. **Undo:** the slot back to what it was, thumbnails as they were. | window | `docs/manual/images/markers-scope@2x.png` | 960 pt wide |
| 4.4 | markers-window | | Close the scopes. **Mark ▸ Show Markers Window** (⌃⌘M): the Markers window with its toolbar. | the Markers window | `docs/manual/images/markers-window@2x.png` | about 980 × 420 pt |
| 4.5 | markers-export **(retake)** | [STATE] | **File ▸ Export Markers…**, save location **Desktop** (no path), **Format** menu open. The menu must list all **eight** formats in `docs/manual/07-markers.md:123-132`. Avid Media Composer (XML) and Final Cut Pro (FCPXML) came after the shot list was written (`980f3b4`, `6b1ba45`), so an earlier capture is out of date. Then **Cancel**: export nothing. | the panel with its menu (§ 2.1) | `docs/manual/images/markers-export@2x.png` | the panel |

**Undo the markers:** select the markers you added in the Markers list and press Delete, then check the scrubber is
empty. **Never** Delete All Stored Markers…: it removes every file's markers.

---

## 7. Setup 5: other kinds of file (5 shots, including the sync clip frame)

**LG, dark. One file at a time, each in a fresh window.** Close the previous window first (File ▸ Close).

| Order | ID | Flags | File | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|---|
| 5.1 | files-still | [DECIDED D3] | `~/Code/Manifold/fixtures/stills/guide/guide-scope-skin-1080p.png` | View ▸ 50%: the controls read "Still image", its size and SDR. Check the title shows a file name only. | window | `docs/manual/images/files-still@2x.png` | under 960 pt wide |
| 5.2 | files-audio-card | | `~/Code/Manifold/fixtures/audio/wav-48000-stereo-24.wav` | Playing: the card with name, format, channels, sample rate, length, and the scrubber. | window | `docs/manual/images/files-audio-card@2x.png` | as it opens |
| 5.3 | scopes-audio-meters | [STATE] | `~/Code/Manifold/fixtures/audio/wav-48000-5.1-24.wav` | Playing, scopes open, one slot on **Audio Meters**: six meters moving. Capture mid-play. **Undo:** the slot back. | window | `docs/manual/images/scopes-audio-meters@2x.png` | window with the scopes |
| 5.4 | files-fields-menu | | `~/Code/Manifold/fixtures/guide/guide-1080i2997-interlaced.mov` (1080i29.97, TFF) | View ▸ 50%, paused on a frame with movement so Weave shows combing, the **Fields** control open: Both fields (Weave), Field 1, Field 2, Deinterlace. Leave Fields on Both afterwards. | window with the menu | `docs/manual/images/files-fields-menu@2x.png` | 960 pt wide |
| 5.5 | sync-clip-frame | [STATE] [DECIDED D5] | the **25p** sync clip (its only use), saved from the app (below) | **A/V ▸ Save Sync Clip…**, choose the **25p** clip, save into `/Users/Shared/Manifold Demo/`. Open it, step to a flash frame (the burned-in label showing), **File ▸ Export Frame** to the Desktop. Move the PNG into place and rename it. **Not a screen capture, and no `@2x`.** | the exported frame | `docs/guides/images/sync-clip-frame.png` | 1920 × 1080 px |

5.2 and 5.3 play sound out of the Mac Studio, in the machine room. Nothing needs listening to.

If A/V ▸ Save Sync Clip… isn't available with a file open (UNKNOWN; the menu belongs to streams), save the clip in
§ 9's first step instead and take 5.5 then. While the save panel is open, also save the **23.976** clip into the
same folder for OBS (§ 9, F0).

---

## 8. Setup 6: the HDR clip (3 shots)

**LG with macOS HDR ON** (System Settings ▸ Displays ▸ High Dynamic Range), dark. **Never the ASUS.** Open
`/Volumes/DCCOLOR/TEST FLIP/HDR TEST.mov` **read-only, in place**: no retag, no copy, no override. Its tags: Rec. 2020
PQ, 3840 × 2160, 23.98. **View ▸ 25%** (picture 960 × 540 pt). macOS display mode.

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 6.1 | color-hdr-headroom | | Transform chain panel (⌥⌘4): Headroom reads "Highlights up to …× SDR white". If it reads SDR or no headroom, HDR is off on the LG or the window is on the ASUS: stop and fix. | window with the panel | `docs/manual/images/color-hdr-headroom@2x.png` | window with the panel |
| 6.2 | transform-chain | ⧉ 6.1 if every line shows | Every line: Source, Chroma, Transform, Display, Headroom. If 6.1 shows all five, save it again. | window with the panel | `docs/guides/images/transform-chain@2x.png` | window with the panel |
| 6.3 | decklink-hdr-metadata | [HW] DeckLink [STATE] | Close the panel. Output on (⇧⌘D) to the DeckLink device, arrow beside the **TV** button: Signal shows PQ and the HDR metadata that goes out. **Undo:** stop output. | window with the menu | `docs/guides/images/decklink-hdr-metadata@2x.png` | window with the menu |

A PNG capture of an HDR window holds the picture as macOS tone-maps it to SDR. That's fine: these shots are about
the panel and the menu text, not the picture. HDR off on the LG afterwards.

---

## 9. Setup 7: live streams from OBS (12 files, 10 captures)

**LG, dark, HDR off. Audio Hijack is not needed (no row measures sound).** Use only the sync clip or a test pattern,
never a client feed. **Add, edit and delete no saved streams.**

### F0. Prepare OBS (once, before 7.1)

1. **Profile: SRT Local** (`docs/OBS_TEST_PROFILES.md:35`). Before streaming, name it and check it against its row:
   SRT listener, H.264 VT, CBR 6000, 1 s keyframes, Main, no B-frames, 709 Limited, 23.976, AAC 320. Afterwards,
   compare OBS's log with the row. Manifold dials it through the saved bookmark **Local SRT**. Its passphrase is in
   the Keychain, which a team-signed build reads with no prompt.
2. **[DECIDED D5] The clip in OBS: 23.976.** SRT Local runs at 23.976 and Save Sync Clip preselects the stream's own
   rate. A 25p clip in a 23.976 canvas would drop and repeat frames, and calibration (7.8, 7.9) would be less likely
   to settle. OBS plays the **23.976** clip from `/Users/Shared/Manifold Demo/`. The 25p clip is used only for 5.5.
3. **[DECIDED D6] A duplicate scene collection; the tested SYNC scene is not changed.** The row for **Manifold Demo**
   is already in `docs/OBS_TEST_PROFILES.md` (§ Profiles, under Scenes), marked PLANNED. In OBS: Scene Collection ▸
   Duplicate of "Untitled", named **Manifold Demo**. Point its "Media" source at the 23.976 clip in
   `/Users/Shared/Manifold Demo/`, with **Loop** and **Restart playback when source becomes active** on. Check it
   against the row, then replace PLANNED with the date in that file.
4. **[DECIDED D6] NDI name.** The NDI output is DistroAV's global Main Output, named **OBS PGM**
   (`docs/OBS_TEST_PROFILES.md:42`). Rename it **Manifold Demo** for 7.1 and 7.2, and **rename it back to OBS PGM at
   the end**. Note the change in the session log.
5. Read OBS's settings read-only. Copy no URL, key or passphrase out of them. Never open Settings ▸ Stream in a
   picture.

### 9a. NDI

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 7.1 | streams-ndi-menu | [HW] NDI [STATE] [DECIDED D4] | NDI names sources "MACHINE (source)". **Before the shot, Robbie renames this Mac** in System Settings ▸ General ▸ Sharing to a neutral name (for example **Studio**), writing the old name down first. Restart OBS's NDI output so it announces the new name. In a new window, arrow beside **Streaming** ▸ **NDI**: the list shows "STUDIO (Manifold Demo)" or similar. Opening that submenu starts NDI discovery; that's expected. If the real name still shows, don't save. **Undo, straight after the shot:** rename the Mac back in Sharing, and check the name. | window with the menu | `docs/manual/images/streams-ndi-menu@2x.png` | window with the menu |
| 7.2 | streams-error-banner | [HW] NDI [STATE] | Stop OBS's NDI output, then choose **Manifold Demo** quickly, before it leaves the menu: the orange "No NDI source found on this network within 5 seconds." on the picture. Any message showing an address is out. **Undo:** close the window; start OBS's NDI output again only if 7.1 needs another try. | window | `docs/manual/images/streams-error-banner@2x.png` | window |

7.2 needs the NDI source to still be listed after it has stopped sending. If it leaves the list too fast, try again;
there is no harness variable for this banner, and none should be added for a screenshot.

### 9b. SRT stream playing: the A/V offset

Start streaming in OBS (SRT Local). In a new window, **Streaming ▸ Local SRT**. Wait until the picture and sound
play. **The window title must show "Local SRT", never an address.** Check before every shot here.

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 7.3 | streams-av-menu | [HW] SRT [STATE] | Offset **+40 ms** (⌥⇧] four times), the **A/V** menu open: Sound later, Sound earlier, Reset to 0 ms, Save…, Revert to Saved. **Never click Save…**: it writes the bookmark's offset. | window with the menu | `docs/manual/images/streams-av-menu@2x.png` | window with the menu |
| 7.4 | av-menu | ⧉ 7.3 | Save 7.3 again. | — | `docs/guides/images/av-menu@2x.png` | window with the menu |
| 7.5 | av-offset-badge | [HW] SRT [STATE] | Still +40 ms, menu closed: the **A/V +40 ms** badge in the controls and at the end of the title. Then **A/V ▸ Reset to 0 ms**. | window | `docs/guides/images/av-offset-badge@2x.png` | window |
| 7.6 | offset-refused | [HW] SRT [STATE] | From 0 ms, press ⌥⇧[ until Manifold refuses: "Can move sound earlier by at most … ms on this stream right now". Then **Reset to 0 ms**, and check the badge is gone. | window | `docs/guides/images/offset-refused@2x.png` | window |
| 7.7 | save-sync-clip-panel | [HW] SRT [STATE] | **A/V ▸ Save Sync Clip…**: "This stream is 23.976 fps." with the 23.976 clip preselected, location **Desktop** (no path). Then **Cancel**. | the panel | `docs/guides/images/save-sync-clip-panel@2x.png` | the panel |

### 9c. Calibration (OBS looping the sync clip)

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 7.8 | calibration-measuring | [HW] SRT [STATE] | **A/V ▸ Calibrate…** ▸ **Start**: the sheet part-way, with pairs found, the spread and what it's waiting for. Capture while it's measuring; restart (Cancel, Calibrate…) if it finishes first. | window with the sheet | `docs/guides/images/calibration-measuring@2x.png` | window with the sheet |
| 7.9 | streams-calibration | [HW] SRT [STATE] | The same sheet with a result: "Sound is heard … ms late", the proposed offset, Apply and Save, Apply for Session, Cancel, Measure Again. **Click Cancel. Never Apply and Save**: it writes the saved stream. | window with the sheet | `docs/manual/images/streams-calibration@2x.png` | window with the sheet |
| 7.10 | calibration-result | ⧉ 7.9 | Save 7.9 again. | — | `docs/guides/images/calibration-result@2x.png` | window with the sheet |

### 9d. OBS's side

| Order | ID | Flags | Exact UI state | Capture | Save as | Size |
|---|---|---|---|---|---|---|
| 7.11 | obs-media-source | [HW] OBS | OBS ▸ the sync clip's Media Source **Properties**: Local File in `/Users/Shared/Manifold Demo/` (the one path allowed in a shot), Loop and Restart playback when source becomes active checked. Cancel the dialog. | the dialog | `docs/guides/images/obs-media-source@2x.png` | the dialog |
| 7.12 | workflow-at-a-glance | [HW] OBS, composite | Capture **OBS's main window alone** with the sync clip in the scene (never Settings ▸ Stream). Check its status bar and docks show no URL or key. Put it together with 7.9 in an image editor, with labels. The only re-encoded picture besides 5.5. | composite | `docs/guides/images/workflow-at-a-glance@2x.png` | about 1280 pt wide |

**After F:** stop streaming and the NDI output in OBS. Rename the NDI output back to **OBS PGM**. Check this Mac
has its own name again (7.1). Switch OBS back to
its usual scene collection. Close the stream window. Check in Streaming ▸ Manage… that the saved streams are as
before, by name only.

---

## 10. After the last shot

1. Session: quit the build by PID (`manifold-proc.sh quit <pid>`), then `manifold-proc.sh guard`.
2. Session: compare the defaults with the snapshot (§ 1) by key name. Fix any difference through the UI. Delete
   `~/Code/_scratch/manifold-shots/`.
3. Delete from the Desktop: the 2.22 PNG, the 5.5 PNG if a copy is left, any stray screenshots.
4. `/Users/Shared/Manifold Demo/`: keep it until the guides are final (OBS points at it), then delete it.
5. LG back to its usual resolution. HDR as Robbie keeps it.
6. Check that every row is in place:
   `python3 scripts/guide/build_guide.py --src docs/manual/00-welcome.md … --slug manual --check` (SCREENSHOTS.md,
   last section), and the same for the Sync and Color Guide. Both should report 0 missing, except files-audio-stats
   until it's linked (§ 5).
7. Look at each saved file's pixel size: twice the row's size in points (sync-clip-frame: 1920 × 1080).

---

## 11. Decisions (Robbie, 2026-12-06)

| # | Decision | Done in the docs | Where it applies |
|---|---|---|---|
| D1 | **Rectangle capture on a plain, hidden desktop**, with one saved ⇧⌘5 selection per window size, for every shot with a menu, list, popover, panel or sheet. | SCREENSHOTS.md § Rules for every shot rewritten to match. Capture tool changed to SnapNDrag Pro (Robbie, 2026-12-11; Generic RGB). | § 2.1; every such row |
| D2 | **A synthetic LUT with a visible, gentle look (warm)**, in `fixtures/`, used for both LUT shots. | Made: `fixtures/guide/guide-warm.cube`, recipe in `fixtures/guide/README.txt`. SCREENSHOTS.md color-lut names it. | P7; 2.18, 2.19 |
| D3 | **No camera-roll PNGs. A synthetic still**, a frame exported from `scope_skin_1080p.mov`, in `fixtures/stills/`. | Made: `fixtures/stills/guide/guide-scope-skin-1080p.png`, recipe in `fixtures/stills/guide/README.txt`. SCREENSHOTS.md files-still names it. | P8; 5.1 |
| D4 | **Robbie renames this Mac in Sharing for the NDI shot only**, and changes it back straight after. | SCREENSHOTS.md streams-ndi-menu says so. | 7.1, After F |
| D5 | **23.976 for calibration** (OBS's Media Source, 7.7 to 7.9). **25p only for the sync clip frame.** | SCREENSHOTS.md Group F rewritten. | F0.2; 5.5 |
| D6 | **Duplicate the scene collection**, with its row in `docs/OBS_TEST_PROFILES.md` first; **rename the NDI output back** to OBS PGM after. | The row is in OBS_TEST_PROFILES.md, marked PLANNED until the collection is made and checked. SCREENSHOTS.md Group F says so. | F0.3, F0.4; After F |

## 12. Count check

| Setup | Rows | Of which ⧉ (second save) |
|---|---|---|
| 1 No file open | 11 (10 from Group A + streams-sources-sheet) | 0 |
| 2 SDR clip | 26 (21 manual + 5 guide, with files-subtitles-menu from D; files-audio-stats moved to 3) | 3, + lut-outputs if it matches |
| 3 Audio stats | 1 | 0 |
| 4 Markers | 5 | 0 |
| 5 Other files | 5 (4 from D + sync-clip-frame) | 0 |
| 6 HDR | 3 | transform-chain if it matches |
| 7 Live streams | 12 | 2 |
| **Total** | **63** (47 User Guide, 16 Sync and Color Guide) | 5 always, up to 7 |
