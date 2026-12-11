# Screenshot shot list: Manifold User Guide and Sync and Color Guide

Robbie's shot list (2026-11-28). Not shipped: the build bundles only `docs/manual/NN-name.md`. Each row is one picture
the guides already have a placeholder for. Until its file exists, a dev build shows a gray box with the ID and what the
shot shows, and warns; a release build (`release-mac.sh`) leaves the picture out, and its preflight lists how many are
still missing. Once the file is in place, the next build shows it. All of them in place is a 1.0 release gate
(`docs/Manifold-BUILD.md`).

63 shots: 47 for the User Guide, 16 for the Sync and Color Guide. Four Sync and Color Guide shots are the same capture
as a User Guide shot, saved twice (marked **same capture**).

## Rules for every shot

- **Take every guide shot with SnapNDrag Pro, not the system's ⇧⌘4 or ⇧⌘5** (Robbie, 2026-12-11). SnapNDrag Pro tags
  its captures with Apple's **Generic RGB** profile, which is what every shot in the guides carries. A system capture
  tags the profile of the display it was taken on (on the LG, "LG TV SSCR2"). The guides keep each file's profile and
  WebKit honors it, so a shot from the system tool renders with slightly different tones from the shots around it.
  Before saving, check: `sips -g profile <file>` should read **Generic RGB Profile**.
- **A window alone:** SnapNDrag Pro's window capture, with the shadow off, so the picture sits flat on the page.
- **A window with a menu, list, popover, panel or sheet** (the row's Size or Capture says so): a menu or popover is a
  window of its own, so a window capture leaves it out. Use SnapNDrag Pro's selection (rectangle) capture with its
  timer instead, and open the menu during the countdown. Keep the window in one place, draw the rectangle around the
  window and the space its menus open into, and take the shots of one window size together (Robbie, 2026-12-06).
  Whether SnapNDrag Pro keeps the last rectangle between captures, as ⇧⌘5 did: UNKNOWN until tried.
- **A plain, hidden desktop for every rectangle:** a rectangle takes whatever is behind the menu and the window's
  corners. Quit or hide every other app first, and use a plain dark desktop picture.
- **Never the whole screen:** other windows on this Mac hold private conversations and credentials.
- **Dark appearance** (System Settings ▸ Appearance ▸ Dark).
- **2× Retina.** See *Before you start*: the LG is not in a Retina mode today.
- **Fixtures and test clips only** (`~/Code/Manifold/fixtures/`, including `fixtures/guide/` and `fixtures/stills/guide/`
  made for these shots, `HDR TEST.mov`, the sync clips, an OBS test profile). Never client media, and no camera-roll
  pictures (the `IMG_…` files in `fixtures/stills/`).
- **Nothing private in the picture:** no stream URLs, stream keys or passphrases, no license key, licensee name or
  license status, no file paths (a file name alone is fine when it's a fixture's; the one exception is obs-media-source,
  whose clip lives in `/Users/Shared/Manifold Demo/`), no Mac name, no IP addresses. Check the window title and every
  field before you save.
- **Save as** the name in the row, with `@2x` (for example `start-empty-window@2x.png`), in `docs/manual/images/`
  (User Guide) or `docs/guides/images/` (Sync and Color Guide). Create the folder with the first shot. The `@2x`
  tells the page to draw the picture at half its pixel size. Rename the file macOS saves; don't re-encode it.
- **Size** is the window's size in points. The file is twice that in pixels. The page column is about 640 pt wide.
  Anything wider is scaled down to fit, so keep windows no wider than the row says, or the text gets small.

## Before you start

1. **Put the LG in a Retina mode.** Today it runs 3840 × 2160 at "looks like 3840 × 2160", which is 1× (read with
   `system_profiler SPDisplaysDataType`, 2026-11-28). In System Settings ▸ Displays, choose a scaled resolution for the
   LG, for example "looks like 1920 × 1080". Check the first capture: its pixel size should be twice the window's. Put
   the LG back afterwards. The ASUS isn't used for any shot.
2. Tell the session before launching a build for shooting. Follow CLAUDE.md's launch rules (`manifold-proc.sh guard`,
   launch by path, quit by PID).
3. Turn on **Always Show Controls** (⌥⌘T) in each window unless a row says the controls are hidden.
4. Settings that a shot changes (a shortcut, an offset, a tag override, a LUT, framing guides) go back afterwards. The
   row says how.

## Group A: no file open

LG, dark. A new window (⌘N) with nothing in it, or the Settings window (⌘,).

| ID | Chapter ▸ section | Capture | Save as | Size |
|---|---|---|---|---|
| start-empty-window | Getting started ▸ The window | A new, empty player window: "Open a file — or connect a stream", the Open… and Connect Stream… buttons. Window at its new-window size. | `docs/manual/images/start-empty-window@2x.png` | about 800 × 500 pt |
| settings-general | Settings ▸ General | Settings, **General** pane, with **Window size for new windows** set to **Same as last window**. Highlight color at its default (yellow). Retaken 2026-12-11 for Same as last window; Generic RGB. | `docs/manual/images/settings-general@2x.png` | as it opens |
| window-size-menu | Opening files ▸ Window size and full screen ▸ Same as last window | Settings ▸ General ▸ Windows, the **Window size for new windows** menu open, **Same as last window** checked: a tight crop of the Windows section and the menu. **Taken 2026-12-11 with system ⇧⌘4 (a rectangle), so it carries the display's ICC profile (LG TV SSCR2), not Generic RGB like the other shots. Retake it with SnapNDrag Pro (Rules for every shot) when convenient.** | `docs/manual/images/window-size-menu@2x.png` | about 620 pt wide |
| settings-files | Opening files ▸ Open a file; Settings ▸ Files | Settings, **Files** pane: Open files in, the Opening Files rows, Frame Export, the markers settings. The Frame Export folder must read **Desktop** (no path); if it shows another folder, click Use Desktop first, and put it back afterwards. | `docs/manual/images/settings-files@2x.png` | as it opens |
| settings-scopes | Scopes ▸ Scope settings for every window; Settings ▸ Scopes & Guides | Settings, **Scopes & Guides** pane, at the defaults. | `docs/manual/images/settings-scopes@2x.png` | as it opens |
| settings-decklink | SDI and HDMI output ▸ What you need; Settings ▸ DeckLink Output | Settings, **DeckLink Output** pane with the DeckLink device connected: the DeckLink line reading "1 device (Desktop Video …)", Enable output on launch, Audio at launch, SDI scaling, SDI output modes. | `docs/manual/images/settings-decklink@2x.png` | as it opens |
| settings-sources | Settings ▸ Sources | Settings, **Sources** pane: the NDI Runtime and Pro Video Formats rows. | `docs/manual/images/settings-sources@2x.png` | as it opens |
| settings-export-streams | Settings ▸ General ▸ Move your shortcuts and saved streams to another Mac | Settings ▸ General ▸ **Export Shortcuts and Streams…**: the sheet with Keyboard shortcuts and Saved streams checked and **both password fields empty**. Capture the Settings window with the sheet. Click Cancel afterwards. | `docs/manual/images/settings-export-streams@2x.png` | as it opens |
| shortcuts-window | Keyboard shortcuts ▸ Change a shortcut | **Help ▸ Keyboard Shortcuts…**, scrolled to Transport, with one shortcut changed so its dot shows (for example Loop to ⌥L). Put it back with its arrow afterwards. | `docs/manual/images/shortcuts-window@2x.png` | about 760 × 600 pt |
| support-diagnostics | Troubleshooting ▸ Send a report to support | **Help ▸ Export Diagnostics…** in an empty window: the sheet with no Connection chosen, City or region and What were you doing? empty, Include file names off. Click Cancel afterwards. | `docs/manual/images/support-diagnostics@2x.png` | window with the sheet |

## Group B: an SDR test clip

LG, dark, macOS HDR state doesn't matter. Open `~/Code/Manifold/fixtures/scopes/scope_skin_1080p.mov` and choose
**View ▸ 50%** (picture 960 × 540 pt). macOS display mode unless a row says otherwise. Pause on a frame with skin and
color in it.

| ID | Chapter ▸ section | Capture | Save as | Size |
|---|---|---|---|---|
| welcome-window | Welcome to Manifold | The player window with the controls showing and the scopes open (⌥⌘S): Waveform, Vectorscope, Parade. | `docs/manual/images/welcome-window@2x.png` | 960 pt wide |
| start-controls | Getting started ▸ The window ▸ The controls | The bottom of the window: drag the window wide enough that the More button (…) disappears and every control shows. Capture the window. | `docs/manual/images/start-controls@2x.png` | as wide as needed, under 1200 pt |
| start-more-menu | Getting started ▸ The window ▸ The controls | Drag the window narrow (about 560 pt) and click the More button (…): the menu open with the controls that moved into it. Capture the window with the menu. | `docs/manual/images/start-more-menu@2x.png` | about 560 pt wide |
| start-timecode-entry | Getting started ▸ Play a file ▸ Go to a timecode | Click the left-hand timecode and type four digits (for example 0012), so the readout shows a new timecode being typed. Press Esc afterwards. | `docs/manual/images/start-timecode-entry@2x.png` | 960 pt wide |
| files-inspector | Opening files ▸ See details about a file | The Inspector open (⌘I) beside the picture, scrolled to the top. | `docs/manual/images/files-inspector@2x.png` | window with the Inspector |
| files-audio-stats | Opening files ▸ Measure a file's audio | `~/Code/Manifold/fixtures/audio-stats/s4-mxf-4stereo.mxf` open, the Inspector's Audio section after **Scan Audio**: four stereo tracks, Present and Silent channels, the footer with the silence rule. Not yet captured; not yet linked from the chapter. | `docs/manual/images/files-audio-stats@2x.png` | window with the Inspector |
| color-display-menu | Color and display modes ▸ Choose a display mode | Click **Display transform** in the controls: the menu open with macOS, Reference and Bypass, their second lines and keys. Capture the window with the menu. | `docs/manual/images/color-display-menu@2x.png` | 960 pt wide |
| display-transform-menu | Sync and Color Guide ▸ The three display transforms | **Same capture** as color-display-menu, saved again. | `docs/guides/images/display-transform-menu@2x.png` | 960 pt wide |
| color-compare-badge | Color and display modes ▸ Hold to compare | Hold **C** in macOS mode and capture while holding: the compare badge on the picture and the window title naming Reference. | `docs/manual/images/color-compare-badge@2x.png` | 960 pt wide |
| compare-badge | Sync and Color Guide ▸ Hold to compare | **Same capture** as color-compare-badge, saved again. | `docs/guides/images/compare-badge@2x.png` | 960 pt wide |
| color-transform-chain | Color and display modes ▸ See what's happening to the color | **Color ▸ Show/Hide Transform Chain** (⌥⌘4) in macOS mode: the panel with Source, Transform and Display. | `docs/manual/images/color-transform-chain@2x.png` | window with the panel |
| color-this-display | Color and display modes ▸ Judge the picture on a desk display | Switch to **Reference** (⌥⌘2), open the Transform chain panel, and show its **This display** part: the BT.1886 checkbox **unchecked**, Display white and Display black. Don't change the values. Back to macOS mode afterwards. | `docs/manual/images/color-this-display@2x.png` | window with the panel |
| reference-this-display | Sync and Color Guide ▸ Reference mode and display calibration | **Same capture** as color-this-display, saved again. | `docs/guides/images/reference-this-display@2x.png` | window with the panel |
| color-tags-menu | Color and display modes ▸ Fix a file that's tagged wrong | Click **Tags** with no correction on: Auto, the five presets, Reset to File's Tags, Next Tag Override, Load LUT…. | `docs/manual/images/color-tags-menu@2x.png` | 960 pt wide |
| color-override | Sync and Color Guide ▸ Overriding a source's color tags | **Tags** ▸ choose **Rec.2020 SDR**, then open **Tags** again and change one tag in the Override section: the menu showing the presets, the Override section with the changed tag, and Reset to File's Tags at the top. Choose Auto afterwards. | `docs/guides/images/color-override@2x.png` | 960 pt wide |
| color-lut | Color and display modes ▸ Use a LUT | **Tags ▸ Load LUT…** with `~/Code/Manifold/fixtures/guide/guide-warm.cube` ("Guide Warm": synthetic, a gentle warm look). Open **Tags** again: the LUT's name, LUT Outputs, Bypass LUT, Remove LUT, Recent LUTs. | `docs/manual/images/color-lut@2x.png` | 960 pt wide |
| lut-outputs | Sync and Color Guide ▸ LUTs | The same menu as color-lut, also showing **Interpolation**. If color-lut already shows Interpolation, save that capture again. Choose Remove LUT afterwards. | `docs/guides/images/lut-outputs@2x.png` | 960 pt wide |
| scopes-strip | Scopes and framing guides ▸ Show the scopes | Scopes open (⌥⌘S) with Waveform, Vectorscope and Parade, playing paused. | `docs/manual/images/scopes-strip@2x.png` | 960 pt wide |
| scopes-picker | Scopes and framing guides ▸ Show the scopes | Click the first scope's name: the list of scopes open. Capture the window with the list. | `docs/manual/images/scopes-picker@2x.png` | 960 pt wide |
| scopes-waveform-gear | Scopes and framing guides ▸ The scopes ▸ Waveform, Parade and YRGB Parade | The Waveform's **gear** open: Vertical scale · transfer, Reference markers. | `docs/manual/images/scopes-waveform-gear@2x.png` | window with the popover |
| scopes-vectorscope-gear | Scopes and framing guides ▸ The scopes ▸ Vectorscope | The Vectorscope's **gear** open, with **Skin tone line** on so the line shows on the trace. Turn it back off afterwards if it was off. | `docs/manual/images/scopes-vectorscope-gear@2x.png` | window with the popover |
| scopes-cie | Scopes and framing guides ▸ The scopes ▸ CIE | Change one slot to **CIE**: the chart with the 709, P3 and 2020 triangles. Put the slot back afterwards. | `docs/manual/images/scopes-cie@2x.png` | 960 pt wide |
| guides-popover | Scopes and framing guides ▸ Framing guides | Click **Framing guides**: the popover with Broadcast safe zones on, Frame guide at 2.39, Social media safe zones off. | `docs/manual/images/guides-popover@2x.png` | window with the popover |
| guides-on-picture | Scopes and framing guides ▸ Framing guides | The popover closed, controls hidden (move the pointer off the window): the action-safe and title-safe boxes and the 2.39 guide on the picture. Turn the guides off afterwards. | `docs/manual/images/guides-on-picture@2x.png` | 960 pt wide |
| export-frame-message | Export ▸ Save the frame on screen | Press ⌥⌘E with the export folder set to Desktop: the message at the top of the picture naming the saved file, with Show in Finder. Delete the exported PNG afterwards. | `docs/manual/images/export-frame-message@2x.png` | 960 pt wide |
| sdi-menu | SDI and HDMI output ▸ Choose the device, sound and mode | Output on (⇧⌘D) to the DeckLink device, then click the arrow beside the TV button: Output device, Audio destination, Output mode and the Signal section. Stop output afterwards. | `docs/manual/images/sdi-menu@2x.png` | window with the menu |

## Group C: a clip with markers

LG, dark. Open `~/Code/Manifold/fixtures/markers/mk-2398-tc.mov`, View ▸ 50%. Add five or six markers in different
colors with short neutral names ("Check flash", "Logo", "Title safe") and one span (I, O, M). Delete them afterwards
(select them in the Markers list and press Delete); don't use Delete All Stored Markers…, which removes every file's
markers.

| ID | Chapter ▸ section | Capture | Save as | Size |
|---|---|---|---|---|
| markers-scrubber | Markers ▸ Add a marker | The window with the controls showing: the flags in their colors on the scrubber and the span as a band. | `docs/manual/images/markers-scrubber@2x.png` | 960 pt wide |
| markers-edit | Markers ▸ Edit or delete a marker | ⇧M on a marker with a name, a one-line note and two keywords: the marker window. | `docs/manual/images/markers-edit@2x.png` | the marker window |
| markers-scope | Markers ▸ The Markers list | Scopes open, one slot set to **Markers**, thumbnails on. | `docs/manual/images/markers-scope@2x.png` | 960 pt wide |
| markers-window | Markers ▸ The Markers list | **Mark ▸ Show Markers Window** (⌃⌘M): the Markers window with its toolbar. | `docs/manual/images/markers-window@2x.png` | about 980 × 420 pt |
| markers-export | Markers ▸ Export markers | **File ▸ Export Markers…** with the **Format** menu open. The save location must read **Desktop** (no path). Cancel afterwards. | `docs/manual/images/markers-export@2x.png` | the panel |

## Group D: other kinds of file

LG, dark. One file at a time.

| ID | Chapter ▸ section | Capture | Save as | Size |
|---|---|---|---|---|
| files-still | Opening files ▸ Still images and audio files | `~/Code/Manifold/fixtures/stills/guide/guide-scope-skin-1080p.png` (a frame of `scope_skin_1080p.mov`), View ▸ 50%: the controls reading "Still image" with its size and SDR. | `docs/manual/images/files-still@2x.png` | under 960 pt wide |
| files-audio-card | Opening files ▸ Still images and audio files | `~/Code/Manifold/fixtures/audio/wav-48000-stereo-24.wav` playing: the card with name, format, channels, sample rate and length, and the scrubber. | `docs/manual/images/files-audio-card@2x.png` | as it opens |
| scopes-audio-meters | Scopes and framing guides ▸ The scopes ▸ Audio Meters | `~/Code/Manifold/fixtures/audio/wav-48000-5.1-24.wav` playing, scopes open with one slot on **Audio Meters**: six meters moving. Clip lights only if the file clips. | `docs/manual/images/scopes-audio-meters@2x.png` | window with the scopes |
| files-fields-menu | Opening files ▸ Interlaced files | `~/Code/Manifold/fixtures/guide/guide-1080i2997-interlaced.mov` (1080i29.97, top field first), View ▸ 50%, paused on a frame with movement, with the **Fields** control open: Both fields (Weave), Field 1, Field 2, Deinterlace. | `docs/manual/images/files-fields-menu@2x.png` | 960 pt wide |
| files-subtitles-menu | Opening files ▸ Subtitles | Group B's clip (`scope_skin_1080p.mov`) with `~/Code/Manifold/fixtures/guide/scope_skin_1080p.srt` loaded, paused at about 1 s so "Subtitle test" shows, and the arrow beside **Subtitles** open. Clear subtitles afterwards. | `docs/manual/images/files-subtitles-menu@2x.png` | 960 pt wide |

## Group E: an HDR (PQ) clip

**LG with macOS HDR on** (System Settings ▸ Displays ▸ High Dynamic Range), dark. Never the ASUS. Open
`/Volumes/DCCOLOR/TEST FLIP/HDR TEST.mov` read-only, in place (its tags: Rec. 2020 PQ, 3840 × 2160, 23.98; never
retag or copy it). **View ▸ 25%** (picture 960 × 540 pt).

| ID | Chapter ▸ section | Capture | Save as | Size |
|---|---|---|---|---|
| color-hdr-headroom | Color and display modes ▸ HDR | macOS mode, Transform chain panel open (⌥⌘4): the Headroom line reading "Highlights up to …× SDR white". | `docs/manual/images/color-hdr-headroom@2x.png` | window with the panel |
| transform-chain | Sync and Color Guide ▸ Reading the transform chain | macOS mode, the Transform chain panel with every line showing: Source, Chroma, Transform, Display, Headroom. If color-hdr-headroom already shows every line, save it again. | `docs/guides/images/transform-chain@2x.png` | window with the panel |
| decklink-hdr-metadata | Sync and Color Guide ▸ What reaches SDI and HDMI | Output on to the DeckLink device, the arrow beside the TV button open: the Signal section with PQ and which HDR metadata goes out. Stop output afterwards. | `docs/guides/images/decklink-hdr-metadata@2x.png` | window with the menu |

## Group F: live streams

LG, dark. Start Audio Hijack only if a row needs sound measured (none here). Before you start (Robbie, 2026-12-06):

- **Sync clip: 23.976.** Save the 23.976 clip (A/V ▸ Save Sync Clip…) into `/Users/Shared/Manifold Demo/` for OBS's
  Media Source. The SRT Local profile runs at 23.976, and calibration uses that clip. The 25p clip is for
  sync-clip-frame only.
- **Scene collection: a duplicate.** Duplicate OBS's scene collection as **Manifold Demo** and point its Media Source
  at the 23.976 clip there. Never change the tested SYNC scene. Its row in `docs/OBS_TEST_PROFILES.md` comes first.
- **NDI name:** rename the NDI output **Manifold Demo**, and rename it back to **OBS PGM** afterwards.
- **Profile:** SRT Local from `docs/OBS_TEST_PROFILES.md` (name it, and check it against its row first), sending over
  local SRT and NDI.

Use the sync clip or a test pattern, never a client feed. **Don't add, edit or delete saved streams for these shots.** Saved
streams are hard to restore (`docs/BUGS.md`, stream-bookmark durability).

| ID | Chapter ▸ section | Capture | Save as | Size |
|---|---|---|---|---|
| streams-ndi-menu | Live streams ▸ Connect an NDI source | Rename OBS's NDI output **Manifold Demo** first. Then arrow beside **Streaming** ▸ **NDI** open, listing Manifold Demo. NDI puts the sending computer's name before the source's, so first rename this Mac in System Settings ▸ General ▸ Sharing to a neutral name (for example **Studio**), and write the old name down. Change it back straight after the shot. If the real name still shows, don't save the shot. | `docs/manual/images/streams-ndi-menu@2x.png` | window with the menu |
| streams-sources-sheet | Live streams ▸ Connect an SRT, web or HLS stream | Streaming ▸ **Manage…**: the saved streams by name, the Add a stream fields **empty**. If any saved stream shows its address, don't save the shot. Close it without saving. | `docs/manual/images/streams-sources-sheet@2x.png` | the window |
| streams-error-banner | Live streams ▸ Connect an SRT, web or HLS stream ▸ When a stream doesn't play | The orange message "No NDI source found on this network within 5 seconds." on the picture. For example, stop OBS's NDI output, then choose the source before it leaves the menu. Any message that shows an address is out. | `docs/manual/images/streams-error-banner@2x.png` | window |
| streams-av-menu | Live streams ▸ Sound and picture sync ▸ Set the audio offset | SRT stream playing, offset set to +40 ms (⌥⇧] four times), the **A/V** menu open: Sound later, Sound earlier, Reset to 0 ms, Save…, Revert to Saved. Reset to 0 ms afterwards. | `docs/manual/images/streams-av-menu@2x.png` | window with the menu |
| av-menu | Sync and Color Guide ▸ The audio offset | **Same capture** as streams-av-menu, saved again. | `docs/guides/images/av-menu@2x.png` | window with the menu |
| av-offset-badge | Sync and Color Guide ▸ The audio offset | Offset at +40 ms, menu closed: the A/V +40 ms badge in the controls and the end of the window title. The title must not show the address: check it shows the stream's saved name. | `docs/guides/images/av-offset-badge@2x.png` | window |
| offset-refused | Sync and Color Guide ▸ Why sound can only be made a little earlier on some streams | Press ⌥⇧[ until Manifold refuses: the message "Can move sound earlier by at most … ms on this stream right now". Reset to 0 ms afterwards. | `docs/guides/images/offset-refused@2x.png` | window |
| save-sync-clip-panel | Sync and Color Guide ▸ Calibrating, step by step | **A/V ▸ Save Sync Clip…**: the panel naming the stream's rate with its clip preselected. The location must read Desktop (no path). Cancel afterwards. | `docs/guides/images/save-sync-clip-panel@2x.png` | the panel |
| calibration-measuring | Sync and Color Guide ▸ Calibrating, step by step | Sync clip looping in OBS, **A/V ▸ Calibrate…** ▸ Start: the sheet part-way through, with pairs found, the spread and what it's waiting for. | `docs/guides/images/calibration-measuring@2x.png` | window with the sheet |
| streams-calibration | Live streams ▸ Sound and picture sync ▸ Calibrate a stream | The same sheet with a result: "Sound is heard … ms late", the proposed offset, Apply and Save, Apply for Session, Cancel, Measure Again. Click Cancel afterwards. | `docs/manual/images/streams-calibration@2x.png` | window with the sheet |
| calibration-result | Sync and Color Guide ▸ Calibrating, step by step | **Same capture** as streams-calibration, saved again. | `docs/guides/images/calibration-result@2x.png` | window with the sheet |
| sync-clip-frame | Sync and Color Guide ▸ The sync clips | One frame of a sync clip at its flash, with the burned-in label. Open the 25p sync clip in Manifold, step to a flash frame and use **File ▸ Export Frame** (a frame, not a screen capture). This one is 1×: save it without `@2x`. | `docs/guides/images/sync-clip-frame.png` | the frame, 1920 × 1080 px |
| obs-media-source | Sync and Color Guide ▸ On the sender: playing a clip from OBS | OBS ▸ the sync clip's Media Source **Properties**, its Local File in `/Users/Shared/Manifold Demo/` (the one path allowed in a shot): Loop and Restart playback when source becomes active checked. | `docs/guides/images/obs-media-source@2x.png` | the dialog |
| workflow-at-a-glance | Sync and Color Guide ▸ The workflow at a glance | A composite, not one capture: OBS's main window with the sync clip in the scene, beside Manifold's calibration sheet with a result (calibration-result), with labels. Capture OBS's window alone (never its Settings ▸ Stream page), then put the two together in an image editor. | `docs/guides/images/workflow-at-a-glance@2x.png` | about 1280 pt wide |

## Checking the list against the guides

Every ID above appears as `![…](images/<id>.png)` in `docs/manual/NN-name.md` or the Sync and Color Guide, and every
image reference there appears above. To list the ones still missing:

    python3 scripts/guide/build_guide.py --src docs/manual/00-welcome.md … --slug manual --check
