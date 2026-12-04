# Marker export: Premiere Pro in 0.9.5; Final Cut Pro and Avid in the next build: plan

Read-only audit, 2026-11-17. No code was changed, nothing was built or launched.

**Updated 2026-11-17 (same day):**

- Robbie's decisions are recorded in §8. **0.9.5 ships the Premiere export only.**
- Robbie's P0 capture settles most Premiere UNKNOWNs (§1.3, §6.3).
- The Final Cut (§2) and Avid (§3) sections stay as research for the next build. Robbie will first supply sample files
  with embedded markers from both apps.

**Updated 2026-11-25:** Joey's Media Composer samples and Abba's Final Cut document are read in §10–§15 (read-only; nothing
built or launched). Where §10–§15 disagree with §2–§3, §10–§15 are newer. New label **S:** seen in those samples.

**Updated 2026-12-02:** Joey's second Media Composer export (J1, J5) is read in §10.9 and folded into §10.2–§10.8 and
§12–§15 (read-only; nothing built or launched). New label **S2:** seen in that export.

**Updated 2026-12-03:** J2 passed (Joey: Manifold's Avid XML imports directly into Media Composer), and Joey's third
export (J1b) is read in §10.10 and applied to the writer and reader (§14.2). New label **S3:** seen in that export.

**Sources.**

- **This repo:** the files cited inline.
- **Reference files:** Frame.io's Premiere xmeml and Avid XML in `docs/markers/frameio-reference/` (read for structure only).
- **Vendor documentation**, cited by URL. helpx.adobe.com and Avid's sites refused direct fetches, so those facts come
  from search excerpts of the cited pages.

**Labels.**

- **DOC:** confirmed by vendor documentation.
- **REF:** seen in a reference file in this repo.
- **P0:** measured in Robbie's Premiere exports, `~/Code/Manifold/fixtures/markers/premiere-p0.xml` (23.976) and
  `premiere-p0-df.xml` (29.97 DF). They were read for structure only. No marker name or comment is quoted in this
  plan. Which Premiere version wrote them is not recorded in the files.
- **UNKNOWN:** not confirmed; each one names the attended step that settles it.

**On this Mac (2026-11-17).**

- Premiere Pro 25.6.6, 26.5.3 and 27.0.0 are installed.
- **Final Cut Pro and Media Composer are not installed** (Spotlight finds no bundle). The FCP and Avid attended steps
  need a Mac that has them.
- Nothing may be installed here (CLAUDE.md).

## 0. The promise

`docs/release-notes/0.9.4.md:57`, under the markers limits:

> - **Exports to Premiere, Avid and Final Cut** aren't available yet. They're planned.

What the wording commits to:

- **It names three apps, Avid included.** It names no version and no date.
- **Decided (Robbie, 2026-11-17, §8): 0.9.5 ships Premiere only.**
  - **0.9.5's release notes must say the Final Cut and Avid exports are still planned.**
  - Otherwise the 0.9.4 line has quietly lost two apps.
- **It says "exports to" the apps.** Delivering it means each app opens Manifold's file and shows the markers at the
  right frames. A file in the app's format is not enough on its own. The attended round trip (§6.3) is therefore the
  acceptance test, not the golden files.
- **`docs/release-notes/next.md`** has no marker entry yet.

## 1. Premiere Pro: import paths

| Path | Exists? | Fields that survive | Timecode | Needs media? |
|---|---|---|---|---|
| **FCP 7 XML (xmeml)**, File ▸ Import | **Yes, DOC.** Adobe: "Premiere Pro retains the sequence markers, sequence settings, track layout, locked tracks, and sequence timecode start points" ([importing XML](https://helpx.adobe.com/premiere-pro/using/importing-xml-project-files-final.html)) | Sequence markers: name, comment, in/out (DOC by the xmeml spec). Color as `<pproColor>` (P0). Type: **not written** (P0) | Sequence `<timecode>` start is retained (DOC) | **Not required by DOC**: Frame.io's file has no `<file>` at all, only a color-matte generator (REF, `…_Premiere.xml:52`). Whether a sequence with no media imports with markers: **UNKNOWN** (P2) |
| Clip markers in xmeml (`<marker>` inside a `<clipitem>`) | **UNKNOWN.** Adobe documents sequence markers only; forum reports conflict. P0 had no clip marker, so it doesn't settle this. It's not needed: Manifold writes sequence markers only | — | — | — |
| **OpenTimelineIO**, File ▸ Import | **Yes**, in current Premiere. The helpx release notes say Premiere "now supports importing and exporting OpenTimelineIO (OTIO) projects" ([release notes](https://helpx.adobe.com/premiere/desktop/whats-new/release-notes.html)). Adobe staff list **sequence markers: start, duration, name, color** ([announcement](https://community.adobe.com/announcements-732/now-released-otio-import-and-export-311699)) | Name, duration, color; comment **UNKNOWN** | **UNKNOWN** | **UNKNOWN** |
| CSV | **No import documented.** Only a 2023 feature request exists ([idea](https://community.adobe.com/t5/premiere-pro-ideas/csv-markers-file-import-to-sequence-or-clip/idi-p/13515885)). Export to CSV exists (forum; Adobe documents it for Prelude) | — | — | — |
| EDL | **No.** No Adobe documentation says EDL comments become markers; forum reports say they do not | — | — | — |
| XMP in the media file | **Yes**, Premiere reads clip markers from a file's XMP ([media preferences](https://helpx.adobe.com/premiere/desktop/get-started/preferences-and-settings/media-preferences.html); Manifold reads them too, CHAPTER_MARKERS_PLAN §12) | All, typed, colored | Frames from the first frame (§12.6) | It *is* the media |
| Frame.io comments | Yes (DOC), but a service path, not a file | — | — | — |

**Rejected.**

- **XMP:** writing XMP would mean rewriting the user's media file, or writing a sidecar that only some formats honor.
  Manifold never modifies media.
- **CSV and EDL:** Premiere does not import them as markers.

**Recommendation: xmeml with sequence markers.**

- It is the one path Adobe documents for markers.
- It works in every installed Premiere (25.6 to 27.0) and in older ones.
- Frame.io's export shows the shape (MARKERS_PLAN §0.2).

**OTIO is the alternative, kept for later.**

- Its color and comment encoding for Premiere are UNKNOWN.
- Its first stable Premiere version is UNKNOWN: a search excerpt says 26.2.2, a third-party source says 25.6.
- One P0 export from 26.5 settles both, and OTIO would also open in Resolve. It is not needed for 0.9.5.

### 1.1 What the xmeml must hold

From Apple's FCP 7 XML reference
([elements](https://developer.apple.com/library/archive/documentation/AppleApplications/Reference/FinalCutPro_XML/Elements/Elements.html),
[basics](https://developer.apple.com/library/archive/documentation/AppleApplications/Reference/FinalCutPro_XML/Basics/Basics.html)),
and Frame.io's file:

- **`<marker>`** may sit in `clip`, `clipitem` or `sequence`. Its children are `name`, `comment`, `in`, `out` and
  `color` (`red`/`green`/`blue`/`alpha`) (DOC).
  - Premiere writes color instead as **`<pproColor>`**, one integer in A,B,G,R byte order (P0; all eight in §4.1).
    - **Green writes no `<pproColor>` at all** (P0).
    - Premiere writes no `<color>` element (P0).
    - Whether Premiere *reads* `<pproColor>` back from xmeml is **UNKNOWN** (P2).
- **`in` / `out`** are frame counts at the sequence rate, counted from the sequence start, 0-based (DOC, P0).
  - **A one-frame marker writes `out = -1`** (P0, every point marker in both files).
  - A ranged marker writes its end frame. P0 is consistent with `out = in + duration` (exclusive), but the drawn length
    isn't recorded, so the exact form is confirmed only by P2.
- **`<rate>`:** `<timebase>` is the integer rate and `<ntsc>TRUE</ntsc>` marks a 1000/1001 rate (DOC).
  - Frame.io wrote `ntsc FALSE` for 23.976, which is wrong (REF, MARKERS_PLAN §0.2). Manifold writes TRUE.
- **`<timecode>`** carries `rate`, `string`, `frame` and `displayformat` (`DF` / `NDF`) (DOC).
  - DOC: DF is valid only at timebase 30.
  - 29.97 DF is settled (P0, §1.3). 59.94 DF in xmeml is **UNKNOWN** (P3).
- **`<file><pathurl>`** must start with `file://localhost/` or `file:///` and be RFC 2396-escaped (DOC).
  - Premiere writes `file://localhost/` with `%20` for spaces (P0).
- **`version`:** Premiere writes `<xmeml version="4">` after `<!DOCTYPE xmeml>` (P0), as Frame.io does (REF).

### 1.3 What P0 showed

There are two files, both written by Robbie's Premiere. Each holds one sequence with one clip and 11 sequence markers.
The markers are:

- eight one-frame markers, one per Premiere color;
- one ranged marker;
- one marker named as the chapter;
- one more one-frame marker that the brief didn't describe. It is Green and has a longer comment.

**Structure.**

- **File:** UTF-8 **with a BOM**, LF line endings, `<!DOCTYPE xmeml>` with no DTD, `<xmeml version="4">`.
- **Where markers go:** directly under `<sequence>`, after the sequence `<timecode>` and before `<labels>`. They are
  not inside any clipitem.
- **Order:** not by time. The importer can't depend on order and the exporter needn't sort, but Manifold sorts anyway
  so the golden files are stable.
- **Children:** `<comment>`, `<name>`, `<in>`, `<out>`, then `<pproColor>` when the color isn't Green.
  - Every marker has a `<comment>`, written empty when there is none.
  - **No type element.** Nothing marks the chapter marker as a Chapter except its name. **xmeml does not carry marker
    type.**
- **One-frame:** `out = -1`.
- **Ranged:** `out` = the end frame. In the 23.976 file the range is 72 frames.

**Comment line breaks.**

- The comment Robbie entered on two lines comes out with **no CR or LF**. Its characters are letters, digits, spaces
  and `.,` only.
- So Premiere either flattened the break when it exported, or never stored it. Which one is **UNKNOWN**.
- Either way, nothing shows Premiere *importing* a line break. Until P4 shows that it does, the exporter **replaces each
  run of line breaks in notes with a single space**. That costs nothing Premiere would have shown.

**Sequence timecode.**

- 23.976: `<rate><timebase>24</timebase><ntsc>TRUE</ntsc>`, `<string>01:00:00:00</string>`, `<frame>86400</frame>`,
  `<displayformat>NDF</displayformat>`.
- 29.97 DF: `<timebase>30</timebase><ntsc>TRUE</ntsc>`, `<displayformat>DF</displayformat>`, `;` separators in
  `<string>`.
- **`<frame>` is a plain frame count at the timebase, and `<string>` is that count labeled in the display format.**
  - The DF file's start is the same instant as the 23.976 file's. Premiere's `MZ.ZeroPoint` is 915372057600000 ticks
    = 3603.6 s in both.
  - At 30 frames per second that is `<frame>108000</frame>`, which Premiere labels `01;00;03;18` in DF.
  - So for 01:00:00;00 DF, Manifold writes `frame` = 107892, the DF count, which is `basis.startFrame`, and
    `string` = `01;00;00;00`.
  - That is what §4.2 already proposed.
  - Whether Premiere's import trusts `frame` or `string` when they disagree is **UNKNOWN**. Manifold never makes them
    disagree.
- **Caveat:** the DF sequence holds the **23.976 clip** (same file, same `<file>` timecode, 24 NDF), so a DF clip in a
  DF sequence is still untested. Its markers are the 23.976 positions re-timed to 30 fps.

**Media and audio.**

- **`<file>`:** written in full on its first use, then referenced as `<file id="file-1"/>` on the linked clips.
- **Audio:** the stereo clip comes out as **two mono-exploded audio clipitems**. They sit on A1 and A2 with
  `premiereChannelType="stereo"`, one `<sourcetrack><trackindex>` each, and `<link>` blocks that tie video and both
  audio items together.
- **Ticks:** `<pproTicksIn>`/`<pproTicksOut>` sit on each clipitem, at 254016000000 ticks per second. Manifold can omit
  them. Frame.io does (REF). Whether import needs them is settled by P2.
- **Premiere-only attributes:** `MZ.*` and `TL.*` attributes, `<labels>`, `<logginginfo>` and `<colorinfo>` are UI
  state. Manifold omits them.

### 1.2 Proposed layout (corrected against P0, §1.3)

One sequence named after the clip. E3 is decided: the sequence holds the media clip.

- **Sequence:** rate and duration from the file; `<timecode>` = the file's start (§4.2).
- **One video clipitem:** the media file itself, with `<file>` / `<pathurl>`, `start` 0, `end` = frames, `in` 0,
  `out` = frames.
  - The editor then gets the picture under the markers.
- **Audio, when the file has audio:** Premiere's own layout (P0). For stereo, that is two clipitems on A1 and A2 with
  `premiereChannelType="stereo"`, `<sourcetrack>` 1 and 2, and `<link>`s to the video item.
  - Other channel counts are **UNKNOWN**: P0 had stereo only. P2 checks a mono file and a multichannel file.
- **Markers on the sequence only,** after the sequence `<timecode>`, as Premiere writes them:
  - Frame.io duplicates them onto the generator item (REF); MARKERS_PLAN §7 already decided against that.
  - Each marker writes, in Premiere's order:
    - `<comment>`: the notes with line breaks flattened (§1.3), plus `[a, b]` keywords when E2's checkbox is on; empty
      when there are none;
    - `<name>`;
    - `<in>` = frame;
    - `<out>` = `-1` for 1 frame, or frame + duration for more;
    - `<pproColor>` (§4.1), omitted for Green.
- **File:** UTF-8, LF, with the BOM as Premiere writes it. `version="4"`.

## 2. Final Cut Pro: FCPXML (next build, not 0.9.5)

**Deferred (Robbie, 2026-11-17, §8).** **B0 received 2026-12-03: findings in §16.**

- The Final Cut export moves to the build after 0.9.5.
- Before any code, Robbie supplies a **sample FCPXML with embedded markers exported from Final Cut itself**. It takes
  the place that P0 took for Premiere.
- That sample settles F1's version and format-name questions and F3's duration and note encoding, before anything is
  written. Save it as `~/Code/Manifold/fixtures/markers/fcp-sample.fcpxml` (or `.fcpxmld`), read-only, and never quote
  its marker text.
- **E1 is decided for when it's built:** no color becomes a to-do.
- **E4** (the start override) is deferred with it.
- Everything below is the research, kept as is so that build starts from it.

**Versions (DOC).**

- Current FCP is **12.4** (2026-09-29) ([support](https://support.apple.com/en-us/102825)).
- FCP 12.0 writes FCPXML **1.14**, 11.0 writes 1.13, 10.8 writes 1.12, and 10.6 writes 1.10, the version that
  introduced the `.fcpxmld` bundle.
- **The only DTD Apple publishes online is 1.10**
  ([DTD](https://developer.apple.com/documentation/professional-video-applications/document-type-definition)).
- "If the document does not match the DTD, Final Cut Pro rejects the import operation completely" (same page).
- Which older versions 12.4 imports is not documented: **UNKNOWN** (F1).

**Target: FCPXML 1.10, as a single `.fcpxml` file** (not a bundle).

- Manifold can validate against a DTD it has actually read.
- It covers FCP 10.6 and later.
- If F1 shows 12.4 refuses it, use the 1.14 DTD from [Apple's FCP support page](https://support.apple.com/final-cut-pro)
  and re-validate.
- Whether a plain `.fcpxml` still imports in 12.4: **UNKNOWN** (F1).

**Markers (DTD 1.10, DOC).**

- `marker`:
  - `start` (required), `duration`, `value` (required: the name), `note`;
  - `completed`: `0` makes a to-do and `1` a completed to-do; without the attribute it is a standard marker.
- `chapter-marker`: `start`, `duration`, `value`, `note`, `posterOffset`.
- Markers attach to `asset-clip`, `clip`, `gap`, `ref-clip`, `sync-clip`, `mc-clip`, `title`, `video` and `audio`.
  They cannot attach to `spine` or `sequence`.
- **An `asset-clip` placed directly in an `<event>`** (no project) may carry markers. The DTD allows it, and Apple's
  sample 2 puts asset-clips straight into an event
  ([items](https://developer.apple.com/documentation/professional-video-applications/describing-final-cut-pro-items-in-fcpxml)).
- **`keyword`** (`start`, `duration`, `value` = comma-separated keywords, `note`) is a range on the same clip.
  - So Manifold's keywords survive here, as keyword ranges over each marker's span, and nowhere else (MARKERS_PLAN §7).
- **Colors:** none. FCP has types only: standard blue, chapter orange, to-do red, completed green
  ([markers](https://support.apple.com/guide/final-cut-pro/intro-to-markers-ver397279dd/mac)). The DTD has no color
  attribute (DOC).
- **Duration:** Apple says markers in FCPXML have "a duration equal to a single video frame"
  ([metadata](https://developer.apple.com/documentation/professional-video-applications/associating-ratings-keywords-markers-and-metadata-with-media)).
  - Whether FCP keeps a longer `duration` on import: **UNKNOWN** (F3).
  - If it does not, a ranged marker's length survives only in the keyword range.

**Time (DOC).**

- Times are rational seconds: `1001/24000s`, `5s`.
- **A clip's `start` is its local (source) time, and a marker's `start` is in that same local time.**
  - In Apple's sample, an asset starting at 10 s with a marker at 18 s puts the marker 8 s into the media.
  - So: asset `start` = the media's start timecode in seconds, and marker `start` = asset `start` + frame ×
    frameDuration.
  - Always exact multiples of frameDuration, so no rounding arises. Whether FCP requires frame-aligned times: **UNKNOWN**,
    and moot, since they always are.
- `tcFormat="DF"` or `"NDF"` goes on the `asset-clip`.
- **frameDuration:** 1001/24000s (23.976), 1/24s, 1/25s, 1001/30000s, 1/30s, 1/50s, 1001/60000s, 1/60s.
  - Non-standard or variable rates: **UNKNOWN** (F5).

**Minimal file.** Apple names the required parts; this exact file is not yet imported anywhere:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>
<fcpxml version="1.10">
  <resources>
    <format id="r1" frameDuration="1001/30000s" width="1920" height="1080"/>
    <asset id="r2" name="<clip>" start="<startTC s>" duration="<frames×1001/30000s>" hasVideo="1" hasAudio="1"
           format="r1" audioSources="1" audioChannels="2" audioRate="48000">
      <media-rep kind="original-media" src="file:///…/clip.mov"/>
    </asset>
  </resources>
  <event name="<clip> markers">
    <asset-clip name="<clip>" ref="r2" format="r1" start="<startTC s>" duration="…" tcFormat="DF">
      <marker start="…" duration="1001/30000s" value="<name>" note="<notes>"/>
      <chapter-marker start="…" duration="1001/30000s" value="<name>"/>
      <keyword start="…" duration="…" value="titles,graphics"/>
    </asset-clip>
  </event>
</fcpxml>
```

- **Import result (DOC):** importing creates the event and copies or links the media per the user's preference.
- **Empty events are refused (DOC):** "Events must contain at least one clip or project."
- **`<format>`:** Apple's `name` strings (`FFVideoFormat1080p2997`) are optional in the DTD. Whether FCP accepts a
  nameless format with explicit width, height and frameDuration: **UNKNOWN** (F1).
- **Wrong audio attributes:** whether FCP reconforms or rejects the asset is **UNKNOWN** (F4). Manifold writes what the
  demuxer reports.
- **Missing or offline media:** undocumented. A forum shows FCP can make an offline clip given "sufficient data".
  Whether its markers survive is **UNKNOWN** (F6).

## 3. Avid Media Composer (next build, not 0.9.5)

**Deferred (Robbie, 2026-11-17, E5).** Robbie will supply a Media Composer marker export (XML, and TXT if possible)
with embedded markers. It stands in for step A1 below: `~/Code/Manifold/fixtures/markers/avid-sample.*`, read-only.

**Two routes.**

- **Tab-delimited text** (Markers window ▸ Import Markers).
  - Avid's own MediaCentral help calls it a "tab-delimited text file (.txt) that you can import into Media Composer"
    ([IPC help](https://resources.avid.com/supportfiles/attach/interplay_central/ipc_help/InterplayCentral_Help/UG_Logging.20.14.html)).
  - The field layout is not documented anywhere fetched: **UNKNOWN**.
  - Third-party tools (InqScribe, editools) describe the legacy line as
    `User⇥HH:MM:SS:FF⇥Track⇥Colour⇥Comment`, for example `Manifold⇥01:00:10:00⇥V1⇥red⇥Check grade`.
  - Legacy colors: white, red, yellow, green, cyan, blue, magenta, black.
  - A duration column, `A1`/`TC` tracks, line endings and encoding (Mac Roman vs Latin-1 for accents) are all UNKNOWN.
- **Marker XML** (`Avid:StreamItems`, `_ATN_CRM_*` attributes).
  - Frame.io writes it (REF, MARKERS_PLAN §0.3): color name, user, comment, `_ATN_CRM_TC` as a **frame count**,
    track `V1` and length.

**Media Composer 2024.6 changed both (DOC, search excerpts of
[What's New 2024.6](https://resources.avid.com/SupportFiles/attach/WhatsNew_MediaComposer_v24.6.pdf)).**

- Marker colors went to **16**. The new ones are Purple, Violet, Pink, Denim, Forest, Orange, Gold and Grey.
- The name field split into **Marker Name** and **User**.
- **Avid recommends XML for backward compatibility:** older versions map the new colors to the original eight. In
  **TXT** "all expanded colors will default to a single color and the Marker Name field will be ignored".
- So the TXT layout changed in 2024.6, and its new columns are UNKNOWN.

**Known import failures (forum, UNKNOWN):**

- markers import onto a **sequence**, not a source clip;
- a start-timecode mismatch or a track the sequence lacks makes the import fail ("offset past the end of the
  sequence").

**Recommendation: marker XML, not TXT, and only after a template exists.**

- The template is one marker list exported from a current Media Composer, one marker per color, saved to
  `docs/markers/avid-reference/` (MARKERS_PLAN step A1).
- Without Media Composer on hand this cannot be verified, so it is not proposed for 0.9.5.
- Avid's 16 colors fit Manifold's 16 better than any other app's (§4.1). The exact names are UNKNOWN until A1.

## 4. Mapping Manifold markers to each format

Manifold marker (`Packages/ManifoldCore/Sources/Markers/Marker.swift:13-31`):

- `frame`, `duration` (≥ 1);
- `name` (one line), `notes` (multi-line), `keywords`;
- `color`, one of Resolve's 16 (`MarkerColor.swift:16-18`);
- the file's `TimecodeBasis`: start frame, nfr, rate, DF, and whether the file has timecode, with the per-file start
  override (`Marker.swift:76-104`).

The FCPXML and Avid columns are for the next build (§2, §3).

| Field | Premiere xmeml (0.9.5) | FCPXML (next) | Avid (next) |
|---|---|---|---|
| Frame | `<in>` frames from the sequence start (exact; P0) | `start` = asset start + frame × frameDuration (exact) | TC or frame count (XML: frame count) |
| Duration | `<out>` = `-1` for 1 frame (P0), else frame + duration (P2 confirms) | `duration`; kept by FCP: **UNKNOWN** (F3) | length (XML) |
| Name | `<name>` | `value` | Marker Name (2024.6+) |
| Notes | `<comment>`, line breaks flattened to a space (P0, §1.3); P4 may allow keeping them | `note`, line breaks as `&#10;`: kept **UNKNOWN** (F3) | comment; line breaks **UNKNOWN** |
| Keywords | No field. **E2: appended as `[a, b]` to the comment when the keywords checkbox is on** (off by default, as the EDL's D13) | **Kept** as `<keyword>` ranges over each marker's span | Lost |
| Color | 16 → 8 (§4.1) as `<pproColor>`, Green omitted (P0); read back **UNKNOWN** (P2) | **Lost**: types only (§4.3) | 16 → Avid's 16 (A1) |
| Type | **Not carried by xmeml** (P0): everything imports as Premiere's default type | `chapter-marker` for markers with the keyword "chapter" (§4.3) | — |
| Start TC | Sequence `<timecode>` (§4.2) | asset `start` (§4.2) | Must match the sequence's |
| Media path | `<pathurl>` | `media-rep src` (required) | None |

### 4.1 Colors: 16 → Premiere's 8

**Premiere's palette.**

- 8 colors, in its dialog order: **Green, Red, Purple, Orange, Yellow, White, Blue, Cyan**.
  - CHAPTER_MARKERS_PLAN §12.5 (recorded).
  - ExtendScript `setColorByIndex` 0–7 has the same names in the same order
    ([ppro-scripting](https://ppro-scripting.docsforadobe.dev/print_page/), Adobe's guide, community-hosted).
- The import table §12.5 decided (D-C13), as built in `XMPMarkers.swift:39-56`: Green→Green, Red→Red, Purple→Lavender,
  Orange→Sand, Yellow→Yellow, White→Cream, Blue→Blue, Cyan→Cyan.

**Proposed export table.**

- It is the exact reverse of that table, so those eight round-trip with no change.
- The other eight Resolve colors go through **the hue rule Manifold already uses** to name an unmeasured Premiere value
  (CHAPTER_MARKERS_PLAN §16.1): White when saturation < 0.12; Red < 12° or ≥ 330°, Orange < 40°, Yellow < 75°,
  Green < 160°, Cyan < 200°, Blue < 250°, Purple < 330°.
- That rule is applied to Manifold's own swatches (`MarkerColor.hex`). Hues were computed for this plan.
- Run on the eight reverse rows too, it gives the same answer for each, so export and import agree.

| Manifold (Resolve) | Swatch | Hue | Premiere | How | `<pproColor>` written |
|---|---|---|---|---|---|
| Green | #02B601 | 120° | **Green** | reverse of D-C13 | *(none)* |
| Red | #E42900 | 11° | **Red** | reverse | 4281740498 |
| Lavender | #AB9DCF | 257° | **Purple** | reverse | 4289825711 |
| Sand | #CB9C69 | 31° | **Orange** | reverse | 4280578025 |
| Yellow | #F2A701 | 41° | **Yellow** | reverse | 4281049552 |
| Cream | #F6EEE5 | sat 0.07 | **White** | reverse | 4294967295 |
| Blue | #078AE7 | 205° | **Blue** | reverse | 4294741314 |
| Cyan | #08D4D6 | 181° | **Cyan** | reverse | 4292277273 |
| Pink | #FF4DCF | 316° | Purple | hue rule | 4289825711 |
| Purple | #9B0FFE | 275° | Purple | hue rule | 4289825711 |
| Fuchsia | #C7347A | 331° | Red | hue rule | 4281740498 |
| Rose | #FFABC1 | 344° | Red | hue rule | 4281740498 |
| Sky | #9DE6FD | 194° | Cyan | hue rule | 4292277273 |
| Mint | #7DE002 | 87° | Green | hue rule | *(none)* |
| Lemon | #E0EC65 | 65° | Yellow | hue rule | 4281049552 |
| Cocoa | #795B4C | 20° | Orange | hue rule | 4280578025 |

**Premiere's eight `<pproColor>` values, all measured (P0).**

Robbie placed the markers in Premiere's dialog order and gave them ascending frames. The two files agree value for
value.

| Premiere | `<pproColor>` | Hex (A,B,G,R) | RGB | Agrees with |
|---|---|---|---|---|
| Green | **not written** | — | — | three other uncolored markers in the same files, which are Premiere's default color |
| Red | 4281740498 | FF362CD2 | #D22C36 | §12.5 measured |
| Purple | 4289825711 | FFB18BAF | #AF8BB1 | §12.5 measured |
| Orange | 4280578025 | FF246FE9 | #E96F24 | §12.5 measured |
| Yellow | 4281049552 | FF2BA1D0 | #D0A12B | new |
| White | 4294967295 | FFFFFFFF | #FFFFFF | new |
| Blue | 4294741314 | FFFC8D42 | #428DFC | Frame.io (REF) |
| Cyan | 4292277273 | FFD6F419 | #19F4D6 | new |

- **Green is the absence of `<pproColor>`.** The exporter omits the element for Green. An importer treats a missing
  element as Green.
  - Writing an explicit Green integer is not an option, because no measured value exists.
- **The hue rule (§16.1) names all seven measured colors correctly.** Red 356°, Orange 23°, Yellow 43°, Cyan 172°,
  Blue 216°, Purple 297°, White by saturation. So the import side's fallback agrees with Premiere's own palette.
- **Follow-up, outside this plan:** the XMP reader (`XMPMarkers.swift:39-56`) knows only three measured integers.
  Yellow, White, Cyan and Blue can now be added to its table as exact matches. That is a separate change, made under
  CHAPTER_MARKERS_PLAN, and it needs to confirm that XMP uses the same integers as xmeml.

**The export notice** counts what changed, for example "5 markers took the nearest of Premiere's 8 colors". It never
names a marker.

### 4.2 Timecode and the start override

**Premiere.**

- **Sequence `<timecode>`:**
  - `frame` = `basis.startFrame`;
  - `string` = `basis.label(0)` (`;` before the frames for DF);
  - `displayformat` = DF/NDF;
  - `rate` timebase = `basis.nfr`, with `ntsc` TRUE when `rate` is not an integer.
  - P0 confirms this encoding for 23.976 NDF and 29.97 DF: `frame` is the plain count, and `string` is its label
    (§1.3).
- **Marker `<in>`** = `marker.frame`. It is relative, so the start timecode never enters the marker itself.
- **A file without timecode, with an override (D6/D-C17):**
  - The **sequence** takes the override, so the markers read in Premiere's sequence exactly as in Manifold.
  - The **clip** in it reads Premiere's own interpretation of the file (00:00:00:00). That is correct, and the help text
    says so.
- **59.94/50 DF** is UNKNOWN in xmeml (P3).

**FCP.**

- Asset `start` = the file's own start timecode in seconds (`basis.startFrame × frameDuration`, exact, DF included,
  because `startFrame` is a frame count).
- **The start override is not applied for FCP.**
  - FCP reads the media's own start when it links the asset.
  - An asset `start` that disagrees with the media is **UNKNOWN** (F2): it might be rejected, reconformed or trusted.
  - Recommended: write the media's own start (0 for a file without timecode) and say so in the export notice when an
    override is set.
  - Since marker times are relative to the asset start, the markers still land on the right frames.
  - If F2 shows FCP honors a stated asset `start`, the override can be applied later.

**Avid.** The import fails when start timecodes disagree (forum), which is one more reason to wait for A1.

### 4.3 Types: FCP and Premiere

**FCP.**

- A marker with the keyword **"chapter"** becomes a `chapter-marker`.
  - That keyword is exactly what Convert gives a file's chapters (CHAPTER_MARKERS_PLAN §16.1, D-C4).
  - So converted chapters come out as chapters.
- Every other marker becomes a standard `marker`.
- **Decision for Robbie (E1):** should any color become a **to-do** (`completed="0"`)? FCP's to-do is red.
  - Recommended: **no**. A color means whatever the colorist chose, and guessing "red means to-do" invents
    meaning.
  - All other markers stay standard. Color loss is stated in the notice: "Final Cut has no marker colors; 12 colors
    were dropped."

**Premiere.**

- **xmeml carries no marker type (P0).** Premiere exported its own Chapter marker as a plain marker, recognizable only
  by its name.
- So every exported marker imports as Premiere's default type (Comment). Converted chapters arrive as Comment markers
  that keep their name and their "chapter" keyword in the comment, if E2's checkbox is on.
- The export notice doesn't mention type; nothing changed from the user's point of view.

### 4.4 File markers (chapters and XMP)

**D-C5 applies to every new format:** export writes **user markers only**.

- The exporters receive `model.markers`, as `MarkerFileIO.swift:68-69` does today.
- A file's chapters or Premiere XMP markers reach an export only after **Mark ▸ Convert**.
- The export notice adds one line when the file has unconverted file markers: "This file's 6 file markers were not
  exported; convert them first."

## 5. UI, naming, inputs, privacy

**Where it goes: Export Markers… (File menu, the slot gear, the Markers window toolbar).**

- The save panel's format pop-up (`ExportAccessory`, `MarkerFileIO.swift:197-231`) gains, in 0.9.5, one entry:
  **"Adobe Premiere Pro XML (.xml)"**. "Final Cut Pro XML (.fcpxml)" follows in the next build.
- `MarkerFileIO.Format` is an `Int` raw-value enum stored in `manifold.markers.exportFormat`
  (`MarkerFileIO.swift:18-31`). **New cases go at the end**: Premiere is 3, and FCP later takes 4. A saved choice
  keeps its meaning.
- The keywords checkbox:
  - is enabled for the EDL and for Premiere (E2 decided: keywords into comments, opt-in, off by default);
  - will be disabled for FCP, which keeps keywords natively.

**File names** follow the existing rule `"<clip> markers.<ext>"` (`MarkerFileIO.swift:52`): `<clip> markers.xml`, and
later `<clip> markers.fcpxml`.

**New inputs.**

- **The export needs the media file's URL** (both formats, when FCP comes). Today it is `MarkerModel.fileURL`, which
  is private (`MarkerModel.swift:81`).
  The model gains a read-only accessor.
- **They also need from the engine:**
  - frame count (the model already keeps `lastFrame` for chapter mapping);
  - width and height;
  - audio presence, channel count and rate (FCP's asset).
- Export is refused for no file, or for a file whose rate Manifold cannot express (F5), with a notice. It never writes
  a guessed rate.

**Privacy (MARKERS_PLAN §5.1).**

- Names, notes, keywords and the **media path** go only into the exported file.
- **Logging:**
  - `MarkerLog` gains `xmeml` and `fcpxml` formats with counts only: n, colors mapped, keywords dropped or kept,
    chapters written, override ignored.
  - A sentinel test asserts the log line holds no name, note or path, like `XMPMarkersTests.testXMPLogLineHoldsCountsOnly`.
- **Notices** show counts. Panels and alerts may show the user's own words to the user, as today.
- **The exported file holds the media's absolute path.** That is inherent to both formats. The help text says so,
  because a user sending the XML to someone sends their folder structure with it.

## 6. Test plan

### 6.1 Fixtures

Use `~/Code/Manifold/fixtures/markers/` (README there). Each frame burns in its frame number and timecode label, so a
marker's frame can be read off the picture in any app:

| Fixture | What it tests |
|---|---|
| `mk-2398-tc.mov` | 23.976, 01:00:00:00 NDF |
| `mk-2997df-tc.mov` | 29.97 DF from 01:00:00;00, crossing minute 1 |
| `mk-2997df-tc.mxf` | DF, crossing the hour |
| `mk-25-notc.mp4` | 25, no timecode |
| `mk-2398-notc.mp4` | 23.976, no timecode: the override case |

Plus `~/Code/Manifold/fixtures/chapters/w1/premiere_chapters - prores.mov`, for the chapter-keyword → `chapter-marker`
path.

**Missing:** a 59.94 file with timecode, for P3 and F5. Cut one into `fixtures/markers/` the same way, recording the
command in that README.

### 6.2 Unit tests (`swift test`, Packages/ManifoldCore)

New `PremiereXMLTests` beside `ResolveEDLTests` in 0.9.5, and `FCPXMLTests` in the next build. The FCP items below
apply then. The writers are pure functions in the Markers target, like `ResolveEDL.export`.

- **P0 structure test:** the writer's output for P0's case has the same element order and placement as
  `premiere-p0.xml`. It compares structure only, never marker text. That file is outside the repo, so the test skips
  with a message when the file is absent.

- **Golden files**, one per format per case, in `Tests/MarkersTests/Fixtures/`. The cases:
  - 23.976 NDF from 01:00:00:00;
  - 29.97 DF from 01:00:00;00;
  - 25 with no timecode;
  - 23.976 with no timecode and override 01:00:00:00 (Premiere sequence TC shows the override; FCP asset start stays 0);
  - 59.94.
- **Golden files start as the writer's output and become the reference only after P2/F1 import them.** Until then they
  catch regressions only.
- **Exactness:**
  - FCP marker `start` = asset start + frame × frameDuration, as reduced rationals, checked at frame 0, the last frame,
    and across DF minute and hour boundaries;
  - xmeml `<in>` = frame;
  - 1-frame and ranged durations.
- **Escaping:**
  - `& < > " '`, emoji, combining accents, a 1000-character name, notes with CR, LF and blank lines;
  - a path with spaces, `#`, `%`, `?` and non-ASCII characters, as `pathurl` / `src`, RFC 2396 / file URL;
  - every output parses with `XMLParser`.
- **FCPXML DTD validation** with `/usr/bin/xmllint --noout --dtdvalid <fcpxml-1.10.dtd>` on every golden file.
  - Whether Apple's DTD may be committed is **UNKNOWN**. Until that is settled, keep it under
    `~/Code/Manifold/fixtures/fcpxml/`, and have the test skip with a message when the file is absent.
- **Colors:**
  - the 16 → 8 table (§4.1);
  - `export(import(p)) == p` for all eight Premiere colors (the reverse property);
  - the hue rule applied to `MarkerColor.hex` gives the table;
  - the `<pproColor>` integers (P0, §4.1), with Green writing no element.
- **Comments:** CR, LF and CRLF runs flatten to one space (§1.3); an empty comment writes `<comment></comment>`.
- **Rules:**
  - chapters are never exported unconverted (D-C5);
  - the "chapter" keyword → `chapter-marker`;
  - keywords → `<keyword>` ranges (FCP) or dropped and counted (Premiere);
  - no export for an empty marker list (the existing guard).
- **Log sentinel:** counts only, for both formats.

### 6.3 Attended steps (Robbie)

**Premiere** (installed: 25.6.6, 26.5.3, 27.0.0; use 26.5.3 first).

**P0: reference capture. DONE 2026-11-17 (Robbie).**

- Files: `~/Code/Manifold/fixtures/markers/premiere-p0.xml` (23.976, start 01:00:00:00) and `premiere-p0-df.xml`
  (29.97 DF). They hold 11 sequence markers:
  - eight one-frame markers, in Premiere's eight colors, in dialog order;
  - one ranged marker, with the comment entered on two lines;
  - one Chapter marker;
  - one extra Green marker.
- Findings are in §1.3 and §4.1.

| Question | Answer |
|---|---|
| Eight `<pproColor>` values | **Settled.** Green is omitted; the other seven integers are in §4.1 |
| `out` for a one-frame marker | **Settled:** `-1` |
| Ranged marker | `out` = end frame. Exclusive `in + duration` is **likely, confirmed by P2** |
| `version` | **Settled:** `4`, with a BOM |
| Marker type | **Settled: not written.** The Chapter marker exports as a plain marker |
| Comment line break | **None in the export.** Whether import keeps one: **P4** |
| Sequence timecode NDF / 29.97 DF | **Settled:** `frame` = count, `string` = label, `DF`/`NDF` |
| Audio layout | **Settled for stereo:** two exploded clipitems, A1 and A2 |
| Clip marker | **Not captured** (none in the files). Not needed |
| A DF clip in a DF sequence | **Not captured.** The DF file holds the 23.976 clip; P2 covers it |
| OTIO | Not captured. Optional, not needed |

**The writer exists (2026-11-17):** `Packages/ManifoldCore/Sources/Markers/PremiereXML.swift`, tests
`PremiereXMLTests`, golden files `Tests/MarkersTests/Fixtures/premiere-*.xml`. The golden files are the writer's own
output until P2 imports them. Save every export below to `~/Code/Manifold/fixtures/markers/p2/` (create it), never into
the repo. Record answers here by marker **count and color only**, never a marker's name or comment.

**Common to P2–P4 (Premiere 26.5.3 first).**

- **Import:** File ▸ Import… (⌘I), choose the `.xml`, Import. Premiere adds a bin named after the `.xml` holding the
  sequence and the clip. If a "missing media" or "translation" report appears, record its text word for word.
- **Open the sequence:** double-click it in that bin.
- **Markers:** Window ▸ Markers. Set the panel to show sequence markers (the timeline is active, not the Source monitor).
  The list shows In, Out, Duration, Name and Comment. Double-click a marker in the timeline ruler to open its dialog,
  which shows Name, Duration, Comments, the color swatches and the marker type.
- **Start timecode:** the timecode at the timeline's left edge with the playhead on the first frame (Home).

**Expected colors (§4.1)**, Manifold → Premiere: Green, Mint → Green; Red, Fuchsia, Rose → Red; Lavender, Pink, Purple →
Purple; Sand, Cocoa → Orange; Yellow, Lemon → Yellow; Cream → White; Blue → Blue; Cyan, Sky → Cyan.

**P2: import.**

1. **Colors and DF.** In Manifold, open `~/Code/Manifold/fixtures/markers/mk-2997df-tc.mov` (29.97 DF from 01:00:00;00,
   no audio). Add 16 one-frame markers, one per color, on frames 100, 200, … 1600 (Time field: type the frame's
   label from the burn-in). Add one ranged marker of 30 frames at frame 1790 (it crosses 01:01:00;00). Export Markers…,
   Format **Premiere Pro (XML)**, keywords off.
2. Import it in Premiere 26.5.3 and check:
   - **(a)** one sequence named `mk-2997df-tc`, with the clip on V1 and no audio tracks used. The start timecode reads
     **01;00;00;00** and the timeline shows `;` separators (DF). The sequence is 29.97.
   - **(b)** the Markers panel lists **17** markers.
   - **(c)** step to each marker (⇧M / ⇧⌘M, or click it in the panel): the burn-in's "F n" equals the Manifold frame,
     and the Program monitor timecode equals the burn-in's label. The ranged marker's In reads **01;00;59;20** (F1790),
     and its Out **01;01;00;22** (F1820; the fixture README has F1800 = 01:01:00;02).
   - **(d)** each marker's color in its dialog matches the table above. Any marker that shows Green when it should not
     means Premiere ignores `<pproColor>` on import: record which.
   - **(e)** every marker's type in its dialog is **Comment** (§4.3).
   - **(f)** the ranged marker: Duration reads **00;00;01;00** (30 frames), and its Out is the frame after its last
     covered frame, as Manifold's. If Duration reads 31 frames (or 29), `<out>` is inclusive (or off by one the other way):
     record it. This settles exclusive `out`.
3. **Audio (stereo).** Open `~/Code/Manifold/fixtures/chapters/w1/premiere_chapters - prores.mov` (stereo PCM, 23.976,
   01:00:00:00). Add two markers, export, import. Check:
   - **(g)** the clip's audio is on **A1 and A2**, linked to the video (selecting the video selects both), and plays in
     sync. Then right-click the A1 item ▸ Modify ▸ Audio Channels: record the clip channel format (Stereo, or Mono ×2)
     and which source channel each track uses. P0's own layout is two mono-exploded items: if Premiere shows something
     else, record it.
   - If the import reports an audio error, or the clip comes in with no audio, record the message. **The audio layout
     stays UNKNOWN until this passes.**
4. Repeat steps 1–3 in **25.6.6** and **27.0.0**; record only differences.
5. **Mono and multichannel:** no fixture exists (every marker and chapter fixture is silent or stereo). Cut a mono and a
   6-channel file into `fixtures/markers/` first (record the command in its README), then repeat step 3 with each.
   Until then those layouts are UNKNOWN.
6. The generator variant is dropped: E3 decided the sequence holds the media clip.

**P3: 59.94 DF and the start override.**

1. **59.94 DF.** Needs a 59.94 DF fixture with timecode, which doesn't exist yet (§6.1). Cut it into
   `fixtures/markers/` first. Then export as in P2 step 1 (three markers are enough: frame 0, a ranged marker of 8
   frames crossing minute 1, and the last frame) and import. Check:
   - the import is accepted, the sequence is **59.94** and its start reads **01;00;00;00** with `;` separators;
   - each marker sits on its burn-in frame.
   - If Premiere refuses the file or shows NDF, record its words: Manifold then writes 59.94 NDF, or refuses, in a
     later build.
2. **Start override.** Open `~/Code/Manifold/fixtures/markers/mk-2398-notc.mp4` (no timecode). In the Markers window,
   set the start to **01:00:00:00**. Add a marker at frame 0 and one at frame 240. Export and import. Check:
   - the sequence start reads **01:00:00:00**, and the two markers read 01:00:00:00 and 01:00:10:00 in the Markers panel;
   - open the clip in the Source monitor (double-click it in the bin): it reads **00:00:00:00** at its first frame. That
     is correct (§4.2): the override is the sequence's, not the clip's.

**P4: line breaks in comments.**

1. Copy P2 step 1's `.xml` to `p4-linebreak.xml` in the same folder. In a text editor, in the first `<comment>` that has
   text, replace one space with `&#10;`. Save it as UTF-8 (keep the BOM).
2. Import `p4-linebreak.xml` in Premiere 26.5.3 and open that marker's dialog. Check:
   - does the Comments field show **two lines**? Record yes or no.
   - Also look at the Markers panel's Comment column, and export the sequence back out (File ▸ Export ▸ Final Cut Pro
     XML…, to the same folder): does Premiere's own `<comment>` keep a break? Record yes or no.
3. Yes in the dialog: a later build may keep line breaks. No: flattening stays.

**Final Cut Pro: next build.** It isn't on this Mac. Robbie's FCP sample file (§2) comes first, then F1–F6 on a Mac
with FCP 12.x.

**F1:**

1. In FCP 12.4, File ▸ Import ▸ XML…, and choose Manifold's `mk-2997df-tc markers.fcpxml`.
2. Check:
   - **(a)** the import is accepted. If not, record FCP's message word for word: it rejects a DTD mismatch outright;
   - **(b)** an event "mk-2997df-tc markers" holds one clip;
   - **(c)** the clip's start timecode reads 01:00:00;00.
3. Also try a nameless `<format>`.

**F2:** the same with `mk-2398-notc.mp4` and an override set. Manifold writes asset start 0. Record what the clip's
timecode reads. Then a hand-edited copy with start = 01:00:00:00: is it accepted, and what does the clip read?

**F3:**

- Open the clip and check each marker sits on the frame named by its burn-in (Index ▸ Tags).
- The marker named "chapter" shows as a chapter (orange).
- Check the marker durations, and that the two-line note kept its break.
- The keywords show as keyword ranges in the browser.

**F4:** a file with no audio. Import `mk-25-notc.mp4` (Manifold writes `hasAudio="0"`) and confirm no error.

**F5:** the 59.94 fixture.

**F6:** move the media away, then import. Is there an offline clip, and are its markers present?

**Avid (A1, later):** on a Mac with Media Composer 2024.6 or later:

1. Make a sequence from `mk-2997df-tc.mov`.
2. Add one marker per color (16).
3. Export Markers as XML and as TXT to `docs/markers/avid-reference/`.

### 6.4 As built (2026-11-17)

- **Writer:** `PremiereXML.export` (pure, Markers target). Structure per §1.2 and P0. The sequence `<uuid>` is a fresh UUID per
  export (fixed in tests).
- **Audio layout, UNKNOWN until P2 step 3:** one clipitem per source channel, each on its own audio track with
  `<sourcetrack>` = that channel, all linked to the video. For exactly 2 channels it adds `premiereChannelType="stereo"`
  and link group 1, which is P0's stereo layout. Channels are summed across the file's audio tracks. P0's `MZ.*`,
  `outputchannelindex`, `<outputs>` and ticks are omitted.
- **Ranged `<out>`:** frame + duration (exclusive), pending P2(f). **59.94 DF:** written as DF at timebase 60, pending P3.
  **Comments:** line-break runs → one space, ends trimmed, pending P4.
- **Rates:** integer rates and NTSC (1000/1001) rates only. Any other rate refuses the export with a notice; nothing is
  written.
- **Path:** `file://localhost` + the path in NFC, bytes outside RFC 2396's unreserved set and `/` escaped. Which Unicode
  form Premiere writes for a non-ASCII path is UNKNOWN (P0's was ASCII).
- **Zero markers:** Export Markers… stays refused with "No markers to export.", as for EDL, CSV and text. The writer itself
  writes a valid sequence with no markers (golden `premiere-25-empty.xml`), so the decision is the app's alone.
- **XMP reader (follow-up from §4.1):** the color table now holds all seven measured integers. An XMP marker with no color
  converts to Green, Premiere's colorless default. A chapter-track or `chpl` chapter, which never has one, stays D-C4's
  Blue. The layer agrees: an XMP marker with no color is drawn with a Green outline and band, while chapter-track and `chpl`
  chapters stay neutral (`MappedChapter.layerColor`, CHAPTER_MARKERS_PLAN §16.1).

## 7. Size and order

Line counts are estimates from the existing EDL writer (`ResolveEDL.swift`, 328 lines with its reader) and its tests.

| Item | Code | Tests | Attended | Blocked by |
|---|---|---|---|---|
| Shared: format cases, media URL and info accessors, notices, log formats | ~120 lines (App) | log sentinel | — | — |
| **Premiere xmeml** writer and color table (0.9.5) | ~220 lines (ManifoldCore) | ~250 lines, 5 golden files, P0 structure test | P2–P4 (~1 h) | Nothing. P0 is done |
| **FCPXML 1.10** writer, keywords, chapter type (next build) | ~260 lines | ~300 lines, 5 golden files, DTD validation | F1–F6 (~1 h) | Robbie's FCP sample file, then **FCP on some Mac** for F1 |
| Avid marker XML (next build) | ~150 lines | ~150 lines | import check | Robbie's Avid sample file |
| OTIO for Premiere (alternative) | ~200 lines | ~200 | — | not needed |

**Order (decided 2026-11-17).**

1. **0.9.5: Premiere xmeml** and the shared plumbing, then P2–P4. It is unblocked now.
2. **0.9.5 release notes:** the Premiere export, plus "Exports to Final Cut and Avid are still planned" (§0).
3. **Next build:** Robbie's FCP and Avid sample files, then FCPXML and Avid marker XML, each checked against its
   sample before its writer is designed in detail.

## 8. Decisions (Robbie, 2026-11-17)

**Scope:** 0.9.5 ships the **Premiere export only**.

- Final Cut (FCPXML) and Avid move to the next build.
- Robbie will supply sample files with embedded markers from both apps first.
- **0.9.5's release notes must say the Final Cut and Avid exports are still planned.**

| # | Question | Decision |
|---|---|---|
| E1 | Map any color to FCP to-do? | **No to-dos.** Applies when FCP is built: standard markers, plus `chapter-marker` for the "chapter" keyword |
| E2 | Keywords into Premiere comments? | **Yes, opt-in:** the EDL's keywords checkbox, off by default |
| E3 | Premiere sequence with the media clip, or media-less like Frame.io? | **The sequence holds the media clip** |
| E4 | FCP start override | **Deferred with FCP** |
| E5 | Avid in 0.9.5? | **No, deferred** to the next build, after Robbie's sample file |

## 9. Summary

1. **Promise** (`docs/release-notes/0.9.4.md:57`) names Premiere, Avid and Final Cut. **0.9.5 ships Premiere only**, and
   its notes must say Final Cut and Avid exports are still planned (§0, §8).
2. **Premiere: FCP 7 XML (xmeml), sequence markers, with the media clip in the sequence (E3).** It keeps name, comment,
   frame and duration. About 220 + 250 lines, unblocked.
3. **Colors, all eight measured (P0):** Green writes no `<pproColor>`. Red 4281740498, Purple 4289825711, Orange
   4280578025, Yellow 4281049552, White 4294967295, Blue 4294741314, Cyan 4292277273. Resolve's 16 map to these
   through §4.1.
4. **Encoding (P0):** one-frame `out = -1`; markers under `<sequence>` after its `<timecode>`; `version="4"`, UTF-8
   with a BOM; stereo audio as two exploded clipitems.
5. **xmeml carries no marker type (P0):** everything imports as Comment, Chapter included.
6. **Line breaks:** Premiere exported none, so notes are flattened to one space unless P4 shows import keeps them.
7. **Timecode (P0):** `<frame>` = plain count and `<string>` = its label, for 23.976 NDF and 29.97 DF. The start
   override goes on the sequence.
8. **Keywords (E2):** appended to the comment, opt-in, off by default. **Chapters and file markers** are not exported
   until converted (D-C5).
9. **UNKNOWN, Premiere, still open:** whether import reads `<pproColor>` back, and whether exclusive ranged `out`
   holds (P2); import of a line break (P4); 59.94 DF and a DF clip in a DF sequence (P3/P2); mono and multichannel
   audio layouts (P2). Clip markers are not needed.
10. **Final Cut and Avid: next build,** after Robbie's sample files. E1 (no to-dos) is decided for then; E4 is
    deferred. §2 and §3 keep the research.

## 10. Avid Media Composer: Joey's samples (2026-11-25)

**Files** in `~/Code/Manifold/fixtures/markers/avid/` (outside the repo; read-only). Marker text and the user name are
not quoted here beyond what a field needs.

| File | What it is | Size |
|---|---|---|
| `AVID MARKERS TEXT.txt` | Markers window ▸ Export Markers, text. 4 lines | 173 B |
| `AVID MARKERS XML.xml` | The same 4 markers as marker XML | 15 412 B |
| `MARKER TEST.aaf` | The sequence as AAF. Writer: "Avid Media Composer 25.12.2" (a UTF-16 string in the file) | 643 072 B |
| `Screenshot 2026-11-24 at 4.19.23 PM.png` | Markers window over the timeline | 1289×752 |

### 10.1 What the screenshot shows (S)

- **Markers window columns:** #, color, User, Marker Name, TC, End, Track, Part, Creation Date, Comment. Marker Name is
  there, so this is the 2024.6+ layout (§3).
- **Four markers**, one per track: TC1 (timecode track, Green), V1 (Green), V2 (Yellow), A1 (Red). All one user, all
  created 11/20/2026 3:11 PM. **Marker Name is empty on all four**, Part is empty, each comment is its track's name.
- **End = TC + 1 frame** on every row (e.g. `…:10:23` → `…:11:00`). So End is exclusive, and a length of 1 is a
  one-frame marker.
- **Rate:** frame numbers reach 23 and roll to 00, so the sequence is 24 or 23.976. Which one, and DF/NDF: **UNKNOWN**
  (no field in the TXT or XML says). The ruler suggests a 10:00:00:00 start: **UNKNOWN**, not stated in any file.
- Every TXT and XML field below matches what the window shows, row for row. Nothing shown in the window is missing from
  the XML except Part (empty here). The TXT lacks the creation date.

### 10.2 The tab-delimited text (S)

`od -c` of the file:

- **ASCII, LF line endings, a final LF, no BOM, no header line.** One line per marker, sorted by TC.
- **8 tab-separated columns:**

| # | Column | Sample | How it's known |
|---|---|---|---|
| 1 | User | the Avid login | matches the User column |
| 2 | TC | `10:10:10:23` (`:` separators) | matches TC |
| 3 | Track | `TC1`, `V1`, `V2`, `A1` | matches Track |
| 4 | Color | `Green`, `Yellow`, `Red` | matches the swatch |
| 5 | Comment | the track name; **two of the four end in a space** | matches Comment |
| 6 | Length | `1` | End − TC |
| 7 | *(empty)* | — | **Inferred: Marker Name**, empty in the window. Still UNKNOWN: J1 had no named marker (§10.9) |
| 8 | Color again | same as column 4 | **The 16-color name; column 4 is the legacy 8** (S2: `Magenta`⇥…⇥`Pink`, §10.9) |

- The trailing spaces match the `/13` in the XML (§10.3): the comment had a carriage return and the TXT writes it as a
  space. **S2: 4 of 4 more** (every `/13` in J1's XML is a trailing space in its TXT, and no other comment has one).
  Only trailing returns have been seen; a return mid-comment is UNKNOWN (§10.9).
- A tab or line break inside a comment cannot survive this format.
- **Duration** is column 6, in frames.

### 10.3 The marker XML (S)

- **Envelope** (`AVID MARKERS XML.xml:1-7`): `<?xml version="1.0" encoding="UTF-8" standalone="no" ?>`, `<!DOCTYPE
  Avid:StreamItems SYSTEM "AvidSettingsFile.dtd">` (the DTD is not supplied), `<Avid:StreamItems
  xmlns:Avid="http://www.avid.com">`, `<Avid:XMLFileData>`, `DomainMagic` = `Domain`, `DomainKey` = `1480739396x`.
  - Frame.io writes `DomainKey` as `58424a44` (REF). That is the same number, 0x58424A44, in hex. Media Composer's form
    is decimal with a trailing `x`. Manifold copies Media Composer's.
- **ASCII, LF, no BOM, no CR anywhere.** Non-ASCII handling is UNKNOWN (Frame.io uses `&#183;`, REF).
- **One `<AvClass id="ATTR">` per marker,** in TC order, each with `__OMFI:ATTR:NumItems` = **12** (`:9`) and a `<List
  id="OMFI:ATTR:AttrRefs">` of 12 `<ListElem>`s plus **one trailing empty `<ListElem/>`** (`:71`).
- Each `<ListElem>` holds `OMFI:ATTB:Kind` (`1` int, `2` string), `OMFI:ATTB:Name`, and `OMFI:ATTB:IntAttribute` or
  `OMFI:ATTB:StringAttribute`.
- **The 12 attributes, in Media Composer's order:**

| Attribute | Kind | Sample | Meaning |
|---|---|---|---|
| `_ATN_CRM_ID` (`:13`) | string | `060a2b34…-c50f` | SMPTE-UMID-style id. Its tail is a machine identifier (privacy, §13) |
| `_ATN_CRM_LONG_CREATE_DATE` | int | `1795205469` | Unix seconds = 2026-11-20 20:11 UTC = the window's 3:11 PM US Eastern |
| `_ATN_CRM_USER` | string | the login | User |
| `_ATN_CRM_DATE` (`:28-29`) | string | `11//20//2026` | the window shows `11/20/2026`: **`/` is written `//`** |
| `_ATN_CRM_TIME` | string | `15:11` | local 24 h |
| `_ATN_CRM_COLOR_EXTENDED` (`:38`) | string | `Green` | the 16-color name (2024.6+) |
| `_ATN_CRM_COLOR` | string | `Green` | the legacy 8-color name |
| `_ATN_CRM_COM` (`:49`) | string | track name, two ending **`/13`** | Comment |
| `_ATN_CRM_LONG_MOD_DATE` | int | Unix seconds | modified |
| `_ATN_CRM_TC` (`:58`) | string | `10:10:10:23` | **a timecode string** |
| `_ATN_CRM_TRK` | string | `TC1`, `V1`, `V2`, `A1` | Track |
| `_ATN_CRM_LENGTH` (`:68`) | int | `1` | duration in frames |

- **`/` is an escape character (inferred):** `//` is a literal slash (the date), and `/13` is character 13, a carriage
  return. The TXT's trailing spaces sit on the same two markers. **S2 supports it** (4 more `/13`s, each a TXT trailing
  space, always at the end of the comment). A `/` typed in a comment was not in J1, so `//` is seen only in the date.
- **No Marker Name attribute** appears, because every name was empty. Its key (likely `_ATN_CRM_NAME`, a guess) and
  where it goes in the order: **still UNKNOWN** (J1 had no named marker; its AAF has no `_ATN_CRM_NAME` either).
- **Differences from Frame.io's Avid XML (REF, MARKERS_PLAN §0.3):** Frame.io writes 7 attributes (no ID, DATE, TIME,
  COLOR_EXTENDED, LONG_MOD_DATE), `NumItems` 7, and **`_ATN_CRM_TC` as a frame count** (`286`). Media Composer 25.12
  writes a timecode string. Whether Media Composer imports Frame.io's frame-count form: **UNKNOWN** (J3).
- **No rate, no sequence name, no start timecode anywhere in the file.** The import takes the TC string in the receiving
  sequence's own rate.

### 10.4 The AAF (S, string scan only)

- A Structured Storage file. Its strings name `CommentMarker` (10), `DescriptiveMarker` (1), `EventMobSlot` (1), and
  the same `_ATN_CRM_*` keys four times each (`_ATN_CRM_TIME` three times). So **AAF markers are CommentMarkers in an
  event slot carrying the same tagged values as the XML**. The XML loses nothing the AAF has for markers.
  - **Correction (S2):** J1's AAF, with 17 markers, has the same 10 / 1 / 1 counts, so those are class names in the
    file's dictionary, not one per marker. The per-marker evidence is the `_ATN_CRM_*` tags: 17 of each in J1 (§10.9).
- It also holds 13 `file://` URLs with a network host (media locations), the clip and sequence names, and the user
  (§13).
- **AAF stays out.** A writer needs a Structured Storage and AAF object model (no library here, nothing may be
  installed), a whole composition and mob references to media. It would carry no marker field the XML lacks. No strong
  case.

### 10.5 Recommendation: write the marker XML

- **XML, not TXT, for the first build.**
  - It carries the 16-color name *and* the legacy name (Avid's own recommendation, §3), the comment with an escape for
    line breaks, and the length.
  - The TXT has two inferred columns, can't carry a tab or a break, and Avid says it drops Marker Name and the extended
    colors (§3, DOC).
  - TXT is cheap (~60 lines) and kept in reserve: build it only if J2 shows the XML failing on some Media Composer
    version (AV1).
- **Write Media Composer 25.12's shape, not Frame.io's**: the same envelope, attribute order, `NumItems`, trailing empty
  `<ListElem/>`, LF, no BOM.
- **Attributes Manifold writes (11):** all of §10.3's except `_ATN_CRM_ID` (Frame.io omits it; Media Composer assigns
  ids; whether it requires one is **UNKNOWN**, J2). `NumItems` = 11. If J2 rejects that, generate an id of the same
  shape.

### 10.6 Field map (Manifold → Avid XML)

| Manifold | Avid | Rule |
|---|---|---|
| `frame` | `_ATN_CRM_TC` | `basis.label(frame)`: the file's start TC (or the override) + frame, `HH:MM:SS:FF`. **DF: `;` in all three places, `HH;MM;SS;FF`** (S2, XML, TXT and window). `basis.label` puts `;` before the frames only (`StartTimecode.swift:105`), so the writer swaps every `:` as `PremiereXML.swift:282` does |
| `duration` | `_ATN_CRM_LENGTH` | frames, as is. **Export of length > 1 confirmed** (S2: 198, End exclusive, §10.9). J2's file had one 30-frame marker and imported; whether Media Composer kept its length: **UNKNOWN** (not reported) |
| `name` | `_ATN_CRM_MARKNAME` | **S3:** Media Composer's Marker Name, a string attribute after `_ATN_CRM_TIME`, present only on a named marker (§10.10). Written when the name is not empty (AV4) |
| `notes` | `_ATN_CRM_COM` | Present only when not empty (S3). Line breaks flattened to one space (as Premiere) until an import shows `/13` comes back as a break (Media Composer writes `/13` mid-comment, S3). `/` → `//` |
| `keywords` | — | Lost, or appended as `[a, b]` with the existing checkbox (E2's rule) |
| `color` | `_ATN_CRM_COLOR_EXTENDED` + `_ATN_CRM_COLOR` | §10.7 |
| — | `_ATN_CRM_USER` | **`Manifold`** (AV3). Never the macOS user |
| — | `_ATN_CRM_TRK` | **`V1`** (AV2) |
| `created`, `modified` | `LONG_CREATE_DATE`, `LONG_MOD_DATE`, `DATE`, `TIME` | Unix seconds; `MM//DD//YYYY` **zero-padded** (S2: `12//01//2026` while the window shows `12/1/2026`) and `HH:MM` local 24 h (S2: Unix seconds read as US Eastern give the window's 5:56 PM). Locale dependence **UNKNOWN** |

**Edge cases.**

- **Empty notes:** no `_ATN_CRM_COM` attribute, as Media Composer writes it (S3); `NumItems` counts what is written.
- **Empty name:** no `_ATN_CRM_MARKNAME` (S3: Media Composer's unnamed markers in J1 have none).
- **Escaping:** XML `& < > "` as entities; `/` → `//`; non-ASCII as numeric references (`&#233;`), as Frame.io does.
  Media Composer itself writes raw UTF-8 (S3: `é` as `C3 A9`); J2's file held 14 `&#8212;` and imported, so numeric
  references are kept (whether the em dash displayed as one was not reported).
- **The start TC must equal the receiving sequence's.** Markers go on a sequence, not a source clip (§3, forum). The
  export notice says: "Import onto a sequence that starts at 01:00:00:00" (the file's start, or the override).
- **A sequence with no V1** (audio-only): the import fails or drops the marker, UNKNOWN (not in J2).

### 10.7 Colors: Manifold's 16 → Avid's 16

Avid's 16 (§3, DOC excerpt): legacy White, Red, Yellow, Green, Cyan, Blue, Magenta, Black; 2024.6 adds Purple, Violet,
Pink, Denim, Forest, Orange, Gold, Grey. **S2 confirms 15 spellings** (all but Gold) **and Media Composer's own legacy
fallback for 7 of the 8 new colors** (§10.9). **S3 confirms Gold:** `_ATN_CRM_COLOR_EXTENDED` `Gold`, legacy
`_ATN_CRM_COLOR` `Yellow` (§10.10). All 16 spellings and all 8 fallbacks are now Media Composer's own.

| Manifold | `COLOR_EXTENDED` | `COLOR` (legacy) | Note |
|---|---|---|---|
| Blue | Blue | Blue | same name (S2) |
| Cyan | Cyan | Cyan | same name (S2) |
| Green | Green | Green | same name (S) |
| Yellow | Yellow | Yellow | same name (S) |
| Red | Red | Red | same name (S) |
| Pink | Pink | Magenta | same name; legacy S2 |
| Purple | Purple | **Blue** | same name; legacy S2 (was guessed Magenta) |
| Fuchsia | Magenta | Magenta | nearest (S2) |
| Rose | Pink | Magenta | **shares Pink**; legacy S2 |
| Lavender | Violet | **Blue** | nearest; legacy S2 (was guessed Magenta) |
| Sky | Denim | Cyan | nearest light blue; legacy S2 |
| Mint | Forest | Green | second green; legacy S2. Avid's Forest is dark (≈ #215238 on screen), Mint is light: poor fit, no better free color |
| Lemon | Gold | Yellow | second yellow; spelling and legacy S3 |
| Sand | Orange | **Red** | nearest; legacy S2 (was guessed Yellow) |
| Cocoa | Orange | Red | **shares Orange**; Avid has no brown; legacy S2 |
| Cream | White | White | nearest (S2) |

- 14 Avid colors are used; Black and Grey never. Two pairs collapse (Rose/Pink, Cocoa/Sand), counted in the notice.
- **The legacy column is Media Composer's own fallback** for every row (S2, Lemon's S3).
- **Swatches (S2, approximate):** sampled from the screenshot (a screen capture, color management unknown):
  Red #AD2B00, Green #00BB00, Blue #0000DD, Cyan #33CCCC, Magenta #CC33CC, Yellow #FFFF00, Black #000000,
  White #FFFFFF, Pink #EF86D1, Forest #215238, Denim #5A97E2, Violet #873ED6, Purple #5C3FF5, Orange #F48131,
  Grey #8D8D8D. By hue, Manifold's Purple (#9B0FFE) is nearer Avid's **Violet** than Avid's Purple, which is
  blue-violet (its legacy fallback is Blue). The table keeps name-for-name (AV6, §14).
- Import (§12) reads `COLOR_EXTENDED` first and `COLOR` only when it is absent (Frame.io, pre-2024.6). Reverse map: each
  of Avid's 13 chromatic names to its row's Manifold color (Pink → Pink, Orange → Sand, Magenta → Fuchsia); Black,
  Grey, White → Cream (nearest neutral, UNKNOWN fit).

### 10.8 Size and tests

- **Writer:** `AvidMarkerXML.export`, pure, Markers target: ~160 lines. TXT writer if AV1 says so: ~60.
- **Unit tests (~200 lines):** golden files per §6.2's cases; a **structure test against Joey's XML** (attribute set,
  order, `NumItems`, trailing `<ListElem/>`, envelope; skips when the fixture is absent; compares structure, never
  values); escaping (`/`, `//`, `&`, CR, LF, tab, emoji, accents); DF labels across minute and hour; the color table;
  log sentinel (counts only).
- **Attended, Joey, Media Composer 25.12.2:**
  - **J1, a second reference export** (from Joey, before the writer is designed in detail): a 29.97 DF sequence with
    one marker per color (16), one **named** marker, one ranged marker (30 frames), one comment with a line break,
    one with `/`, one with an accent, and one with nothing typed. Export XML and TXT. Settles the Marker Name key, the
    16 spellings and legacy fallbacks, DF separators, `/13`, non-ASCII, TXT columns 7–8.
    **Received 2026-12-01 (§10.9):** settled DF separators, 15 spellings and 7 fallbacks, length > 1, TXT column 8,
    date padding. **Still open (J1b):** a named marker, a Gold marker, a return mid-comment, a `/`, an accent, and an
    empty comment. **J1b received 2026-12-03 (§10.10):** all six settled; emoji UNKNOWN.
  - **J2, import Manifold's XML** onto a sequence cut from `mk-2997df-tc.mov` (we send the fixture; Joey's own media
    not needed). Count, frames against the burn-in, colors, length, a `/13` comment, an empty comment, a file with no
    `_ATN_CRM_ID`. Record any error message word for word.
    **Passed 2026-12-03:** Joey confirmed Manifold's Avid XML imports directly into Media Composer (§10.10.2).
  - **J3, import Frame.io's XML** (frame-count TC) onto any sequence: does Media Composer accept it? This says whether
    Frame.io's form is a usable fallback.
  - **J4, an older Media Composer** (pre-2024.6) if Joey has one: import J2's file; colors should fall back to legacy.
  - **J5, delivered media from the marker sequence** (an OP1a MXF and a MOV): **received 2026-12-01; neither carries the
    markers** (§10.9.3).
  - **J1b, the rest of J1** (one export, XML and TXT, same 29.97 DF sequence is fine): one marker with a **Marker Name**
    (and a comment), one **Gold**, one comment with a **return in the middle** (`line one`⏎`line two`), one with a
    **`/`**, one with an **accent** (`é`) and one with an **emoji**, and one with **nothing typed**.
    **Received 2026-12-03 (§10.10):** XML only, 4 markers.

### 10.9 Joey's second export (J1, J5; 2026-12-02)

**Files** in `~/Code/_scratch/manifold-joeyavidnew/` (outside the repo; read-only). The marker text is Joey's own typing
(color names, typos kept); the login and the sequence's media names are not quoted.

| File | What it is | Size |
|---|---|---|
| `marker test.txt` | Markers ▸ Export, text. 17 lines | 761 B |
| `marker test.xml` | The same 17 markers as marker XML | 64 364 B |
| `marker test.aaf` | The sequence as AAF. Writer "Avid Media Composer 25.12.2" | 532 480 B |
| `marker test.mov` | Delivered QuickTime (J5): ProRes 422 HQ 1920×1080 29.97, 2 mono PCM, `tmcd` 01:00:00;00, 10.01 s | 71 450 288 B |
| `marker test.mxf` | Delivered OP1a MXF (J5): DNxHD 1080 29.97, 2 mono PCM, TC 01:00:00;00, 10.01 s. Writer "Avid MediaProcessor Plug-In", "MXF::SDK (4.8.7) on Win64" | 278 778 928 B |
| `Screenshot 2026-12-01 175917.png` | Markers window | 1098×543 |

Media Composer ran on **Windows** this time (the MXF's Identification set). The XML and TXT are still LF with no BOM,
so line endings do not follow the platform (in these two samples).

#### 10.9.1 What the files agree on (S2)

- **17 markers**: one ranged on **TC1**, 16 one-frame on **V3**, one per color, each comment the color's name as typed.
  XML, TXT, AAF tags and the window agree row for row, including the gold-commented marker being **Red** everywhere.
- **Window:** same columns as §10.1. Marker Name empty on all 17. **Part** is `1 of 1` on the ranged marker only; it is
  in neither the TXT nor the XML. The ranged marker's swatch is drawn as a bracket pair.
- **XML structure identical to §10.3:** the same envelope, `DomainKey`, 12 attributes in the same order, `NumItems` 12,
  one trailing `<ListElem/>` per marker, ASCII, LF, no CR. A second export with more markers changed nothing in the
  shape, so §10.8's structure test holds.
- **DF:** every TC is `HH;MM;SS;FF` with `;` in all three places (`01;00;00;10`), in XML, TXT and window. The media
  agree: 29.97, 01:00:00;00.
- **Ranged marker:** `_ATN_CRM_LENGTH` 198, TXT column 6 `198`, window TC `01;00;00;10`, End `01;00;06;28`.
  6 s 28 f − 0 s 10 f = 198 frames (no dropped numbers inside the first minute): **End is exclusive and LENGTH is the
  frame count**, confirming §10.1 for length > 1. Every other LENGTH is 1.
- **Colors:** both columns for each marker, which give the legacy fallbacks in §10.7:

| Typed | `COLOR_EXTENDED` (TXT col 8) | `COLOR` (TXT col 4) |
|---|---|---|
| red, green, blue, cyan, magenta, yello, blasck, white | Red, Green, Blue, Cyan, Magenta, Yellow, Black, White | same |
| pink | Pink | Magenta |
| forest | Forest | Green |
| denim | Denim | Cyan |
| violet | Violet | Blue |
| purple | Purple | Blue |
| orange | Orange | Red |
| grey | Grey | Black |
| gold | **Red** | **Red** (swatch red, same as row 2: Red was picked) |

- **TXT carries the extended color** in column 8 (`Magenta`⇥…⇥`Pink`). Avid's note that TXT collapses the extended
  colors (§3, DOC) is about import, or about another version: whether TXT import honors column 8 is UNKNOWN.
- **`/13`:** 4 comments end in `/13` (the ranged one, blue, yello, forest), none has one mid-string; exactly those 4 TXT
  comments end in a space. A return typed mid-comment, `/` in a comment, accents, emoji, an empty comment and
  Marker Name were **not in this export** (J1b).
- **Dates:** `_ATN_CRM_DATE` `12//01//2026` (zero-padded), `_ATN_CRM_TIME` `17:56` = `LONG_CREATE_DATE` read as US
  Eastern. `LONG_MOD_DATE` − `LONG_CREATE_DATE` is 3–8 s on every marker.
- **`_ATN_CRM_ID`:** same shape as §10.3. Its last two groups equal the trailing 12 hex digits of the MXF's
  Identification UIDs: a network adapter address (in a VM vendor's range). **A machine identifier, confirmed** (§13).

#### 10.9.2 The AAF (string scan, counts only)

- `_ATN_CRM_ID`, `USER`, `DATE`, `TIME`, `COLOR_EXTENDED`, `COM`, `LONG_CREATE_DATE`, `LONG_MOD_DATE`: **17 each**;
  `_ATN_CRM_COLOR` 34 (it is also a prefix of `COLOR_EXTENDED`, so 17). **`_ATN_CRM_LENGTH` once**, the ranged marker.
  **No `_ATN_CRM_TC` or `_ATN_CRM_TRK`.**
- So in AAF, position and track are the marker's own properties, and LENGTH is tagged only when it isn't 1; the XML
  writer fills TC, TRK and LENGTH for every marker. No `Gold` and no `_ATN_CRM_NAME` string.
- 3 `file://` URLs (media locations) and the user: same privacy class as §13's AAF. AAF stays out (§10.4).

#### 10.9.3 J5: markers in the delivered MOV and MXF? **No.**

Checked read-only with `/opt/homebrew/bin/ffmpeg -i`, a byte search and a structure walk (`python3 -I`); no file was
written.

- **ffmpeg** lists no chapters in either file. MOV metadata is brand, creation time and timecode only; MXF metadata is
  the Identification set (company, product, platform, UIDs), the package UMIDs and timecode.
- **No marker text anywhere:** none of the 17 comments (ASCII or UTF-16), no `_ATN_`, no user name, no `XMP`/`xmpDM`,
  in either file.
- **MOV boxes:** `ftyp`, `moov` (`mvhd` + 4 `trak`: video, audio, audio, `tmcd`), `free`, `wide`, `mdat`. **No `udta`,
  no `meta`, no root `uuid`, no chapter track (`tref`/`chap`), no text track.**
- **MXF KLV walk** (whole file parsed, header and footer metadata): Preface, Identification, ContentStorage,
  EssenceContainerData, MaterialPackage, SourcePackage, 8 TimelineTracks per partition, Sequences, SourceClips,
  TimecodeComponents, CDCI/Wave/Multiple descriptors, index segments, essence. **No EventTrack (`…0d01010101013900`),
  no DMSegment (`…0d01010101014100`), no descriptive-metadata framework set.**
- **Could Manifold's file-markers layer read them?** There is nothing to read. The layer looks for libav chapters
  (`ChapterReader.swift:58`, `nb_chapters`) and an XMP packet in a root `uuid` box or `moov/udta/XMP_`
  (`XMPMarkers.swift:229-264`). The MOV has none of these; the MXF is not ISO-BMFF (`XMPMarkers.swift:316`) and libav's
  MXF demuxer reports no chapters. Opening either file would correctly show no file markers.
- **Scope:** this is one export path on 25.12.2. Whether another Media Composer export setting embeds markers is
  UNKNOWN; nothing in Avid's documentation fetched for §3 says one does. **§12's MXF KLV parser is not needed.**

### 10.10 J1b and J2 (2026-12-03)

#### 10.10.1 J1b: Joey's third export (S3)

**File:** `~/Code/Manifold/fixtures/markers/joey xml 2/Untitled Sequence.02.xml` (outside the repo, never committed;
read-only). Markers window ▸ Export Markers, XML; 15 744 B. No TXT this time. Same envelope, `DomainKey`, LF, no BOM and
trailing `<ListElem/>` as §10.3 and §10.9. Four one-frame markers on **V3**, DF timecodes (`01;00;07;10` …
`01;00;12;10`). Reduced copy: `docs/markers/avid-reference/avid-mc25.12-j1b.xml` (§13).

| # | `_ATN_CRM_MARKNAME` | `COLOR_EXTENDED` / `COLOR` | `_ATN_CRM_COM` | `NumItems` |
|---|---|---|---|---|
| 1 | `name` | Red / Red | **absent** | 12 |
| 2 | `gold` | **Gold / Yellow** | **absent** | 12 |
| 3 | `empty comment` | Red / Red | **absent** | 12 |
| 4 | `wierd chars` (typo kept) | Red / Red | `dsfads \/13///13?é/13???????????` | 13 |

What it settles:

- **Gold:** spelled `Gold` in `_ATN_CRM_COLOR_EXTENDED`, legacy fallback `Yellow` in `_ATN_CRM_COLOR`. The guess
  stands; the table now cites S3 (§10.7).
- **Marker Name key: `_ATN_CRM_MARKNAME`**, a string attribute (Kind 2) placed after `_ATN_CRM_TIME`. Present only on a
  named marker: J1's unnamed markers have none. `AvidMarkerXML.markerNameKey` is set to it (AV4, §14.2).
- **Empty comment: no `_ATN_CRM_COM` attribute at all**, and `NumItems` drops by one (12 with a name and no comment,
  13 with both). Markers 1 and 2 have no comment either; the one named "empty comment" was the one meant to test it.
- **`LONG_MOD_DATE` moves:** on markers 1–3 it sits right after MARKNAME (before the colors); on marker 4 after COM,
  as in J1. It follows the marker's edit history, so the structure test compares it by presence, not position.
- **Escapes, from marker 4's bytes** (`64 73 66 61 64 73 20 5C 2F 31 33 2F 2F 2F 31 33 3F C3 A9 2F 31 33 3F…`):
  - **`\` is literal**: a backslash is not an escape.
  - **`/13` mid-comment**: two returns inside the comment (`\/13`, `///13` = `//` then `/13`), so a return typed in the
    middle is written as `/13` like a trailing one. The comment does not end with `/13` (Joey did not close it with
    Return).
  - **`//` is a typed slash** (`///13` reads as `/` + return, not as `/` + `/13`, because `//` is consumed first; the
    existing `unescape` does this).
  - **Accent: raw UTF-8.** `é` is `C3 A9`, not `&#233;`. Media Composer's file is UTF-8, as its declaration says.
  - **Emoji: UNKNOWN.** The comment holds 12 `?` (one before `é`, eleven at the end). They could be emoji Media
    Composer replaced with `?`, or typed `?`; what Joey typed is not recorded. Ask him if it matters.
- **Unchanged:** user, `_ATN_CRM_ID` shape, DATE `12//03//2026` (zero-padded, `//`), TIME, LENGTH 1.

#### 10.10.2 J2: Manifold's XML into Media Composer — **passed**

The file sent (`~/Code/Manifold/fixtures/markers/for joey/mk-2997df-tc markers.xml`, not in the repo): 15 markers,
29.97 DF (`;` throughout), 11 attributes each (**no `_ATN_CRM_ID`**), track V1, one 30-frame marker, names in the
comment as `name &#8212; notes` (14 numeric references), no `/13`, no empty comment.

**Result (Joey, 2026-12-03): it imports directly into Media Composer.** That settles: `_ATN_CRM_ID` is not required,
11 attributes import, numeric character references do not stop an import, `;` labels are read. Not reported, so still
**UNKNOWN**: frames against the burn-in, colors as shown, the 30-frame length, whether `&#8212;` displayed as an em
dash, an empty comment (none was in the file; S3 shows Media Composer omits COM, which the writer now does), and a
mid-comment `/13` on import (AV5 keeps flattening).

**Not re-tested:** the writer's new shape (MARKNAME, no COM when empty) is Media Composer's own (S3), but no import of
a Manifold file in that shape has been run. A quick re-run of J2 with the new export is worth asking for.

## 11. Final Cut Pro: Abba's document (2026-11-25)

**File:** `~/Code/Manifold/fixtures/markers/fcpx/Final Cut Pro Markers A Technical Overview for Manifold.docx` (read
with `textutil`). It is a **research write-up** (bylined Abba Shapiro, 2026-11-25), citing Apple, Intelligent
Assistance, FCP Cafe and others. **It is not an FCPXML exported from Final Cut**, so it is documentation, not a sample:
§2's prerequisite (a real FCP export) is still open (FC4). Its claims are labeled **ABBA** below and are not
re-verified here.

### 11.1 What it adds to §2

- **Versions (ABBA):** FCP **13.0 writes FCPXML 1.15**; 12.0 wrote 1.14, 11.0 1.13. §2's "current FCP is 12.4" is
  out of date. FCP exports the current or the previous DTD version. Whether it **imports** 1.10: not stated, UNKNOWN.
- **DTDs (ABBA):** Apple publishes only 1.10 online; each later DTD ships inside the FCP app bundle. FCP 13 also has an
  undocumented `Contents/MacOS/fcptool` with `xml validate` (FCP Cafe). On a Mac with FCP, that validates Manifold's
  file without an import.
- **Marker kinds (ABBA, matches §2 DOC):**
  - Standard: `marker` with no `completed` (blue).
  - To-do: `marker completed="0"` (red). Completed: `completed="1"` (green).
  - Chapter: `chapter-marker`, with optional `posterOffset` (orange). Whether `posterOffset` is relative to the marker
    or on the clip's timeline is unknown even to Abba.
- **Placement (ABBA):** markers attach to clips only, never to `sequence` or `spine`. Allowed parents: `asset-clip`,
  `clip`, `ref-clip`, `sync-clip`, `mc-clip`, `video`, `audio`, `title`, `gap`, `transition`.
- **Time (ABBA):** rational seconds; a marker's `start` is on its clip's local timeline;
  timeline position = clip `offset` + (marker `start` − clip `start`), applied at each nesting level. `tcStart` and
  `tcFormat` on the sequence give the timeline's start TC and DF/NDF.
- **Colors:** none, types only (as §2).
- **Delivered files (ABBA):** FCP writes **chapter markers only**, as a QuickTime chapter text track, when "Include
  chapter markers" is on. No XMP, no sidecar, nothing in source media.

### 11.2 Recommendation: FCPXML 1.10, one browser clip in an event

Unchanged from §2, with two amendments:

- **Smallest import:** `<fcpxml>` → `<resources>` (one `<format>`, one `<asset>` with a `<media-rep>`) → `<event>` → one
  `<asset-clip>` holding the markers (§2's file). No project, no spine: markers ride on the clip and follow it into any
  timeline it is edited into (FC2).
- **Version:** 1.10 stays the target (the only DTD readable here). If FCP 13 refuses it, or `fcptool xml validate`
  flags it, move to 1.13 (oldest one FCP 13 might still export, readable from the app bundle on Abba's Mac) (FC3).

**Frame rates and DF:** `frameDuration` per §2 (`1001/24000s` … `1/60s`); `tcFormat="DF"` on the `asset-clip` for
29.97/59.94 DF. Marker `start` = asset `start` + frame × frameDuration, exact. Asset `start` = the file's own start TC
in seconds (§4.2; E4's override still deferred).

### 11.3 Field map (Manifold → FCPXML)

| Manifold | FCPXML | Rule |
|---|---|---|
| `frame` | `start` | asset start + frame × frameDuration |
| `duration` | `duration` | frames × frameDuration. Whether FCP keeps > 1 frame: UNKNOWN (F3) |
| `name` | `value` (required) | Empty name: write `value=""`. Whether FCP accepts it: UNKNOWN (B0/F3). Fallback: first line of the notes, else `Marker` |
| `notes` | `note` | Breaks as `&#10;`; kept: UNKNOWN (F3) |
| `keywords` | `<keyword>` range over the marker's span | as §2 |
| "chapter" keyword | `chapter-marker` | as §4.3 |
| `color` | — | **Dropped and counted** (FC1). Option: also write the color name as a keyword range, so an editor can filter by it |
| type | `marker`, no `completed` | E1: never a to-do |

### 11.4 Size, tests, UNKNOWNs

- **Writer:** ~260 lines, tests ~300 (§7, unchanged).
- **Unit tests:** §6.2's FCP items, plus empty-name handling and the color-keyword option if FC1 takes it.
- **Attended, Abba (FCP 13.0):**
  - **B0, a real reference export** (needed before code; **Robbie's own, received 2026-12-03, §16**): a project with one clip of `mk-2997df-tc.mov`, holding one
    standard, one to-do, one completed and one chapter marker, a ranged marker, a two-line note, and a marker whose
    name was cleared. File ▸ Export XML at 1.15 and at the previous version; also Share a `.mov` with chapter markers
    on. Save to `~/Code/Manifold/fixtures/markers/fcpx/`.
  - **B1:** `fcptool xml validate` on Manifold's golden 1.10 files, if the tool runs; then §6.3's F1–F6 in FCP 13.
- **UNKNOWN until B0/F1–F6:** 1.10 import in FCP 13; nameless `<format>`; empty `value`; duration > 1 frame; note line
  breaks; asset `start` that disagrees with the media (F2); audio attribute mismatch (F4); offline media (F6); 59.94 DF.

## 12. Reading markers from Avid and Final Cut

| Source | Exists? | Manifold today | Size |
|---|---|---|---|
| **FCP chapter markers in a delivered `.mov`/`.mp4`** | Yes (ABBA): a QuickTime chapter text track | Already read by the chapter layer (CHAPTER_MARKERS_PLAN §11.6, §14) | **None** beyond a fixture from B0 and one test that its chapters appear |
| FCP standard/to-do markers in delivered media | **No** (ABBA) | — | — |
| **FCPXML import** (an editor sends their export) | Yes | No | **Large: ~350 lines + ~300 tests.** Walk nested clips, apply `offset`/`start` per level, map the project timeline onto the opened file via `tcStart`; refuse `timeMap`/`conform-rate` with a notice. Types map to Manifold colors (to-do → Red, completed → Green, chapter → "chapter" keyword). MarkersExtractor (open source) is a reference to read, not copy (its license UNKNOWN) |
| **Avid markers embedded in delivered MXF/MOV** | **No** (S2, J5, §10.9.3): an OP1a MXF and a ProRes MOV exported from the 17-marker sequence carry no marker, chapter, event track or DM set | Nothing to read; the chapter/XMP layer finds nothing, correctly | **None.** The MXF KLV parser is dropped |
| **Avid marker XML / TXT import** | Yes (§10) | No | **Small: ~150 lines + ~150 tests** for XML, ~60 for TXT. TC strings → frames through the opened file's basis (`StartTimecode`), which must share the sequence's start; neither file carries a rate, so the file's rate is assumed and stated in the notice |
| AAF import | Yes | No | Out: same reasons as §10.4 |

**So reading is import of their export files**, except FCP chapters, which Manifold already reads. Nothing from either
app resembles Premiere's XMP.

## 13. Privacy and fixtures

**Nothing is at risk today:** all five sample files sit in `~/Code/Manifold/fixtures/`, outside the repo. The risk is
copying them into `docs/markers/`.

| File | Holds | Commit? |
|---|---|---|
| Avid TXT | the Avid login (every line); comments are track names | **Reduced copy only** |
| Avid XML | the login (4×); `_ATN_CRM_ID`s whose tail looks like a VM network adapter id (a machine identifier); timestamps | **Reduced copy only** |
| Avid AAF | 13 network `file://` URLs (host, share, folders), the client clip name, sequence and bin names, the login | **Never.** No reduced form (binary; no AAF tool here) |
| Screenshot | the login, the client clip name, bin and sequence names | **Never.** §10.1 records what it shows |
| Abba's `.docx` | research text and Abba's byline; no client data | Not needed: §11 summarises it. Commit only if Abba agrees |

**Proposed reduced fixtures** (as D14 did for Frame.io), in `docs/markers/avid-reference/`:

- `avid-mc25.12.txt`: the TXT byte for byte (tabs, trailing spaces, LF) with the login replaced by `editor`.
- `avid-mc25.12.xml`: the XML with the login replaced by `editor` and each `_ATN_CRM_ID` replaced by the same shape
  filled with zeros and a counter. Everything else byte for byte (`//`, `/13`, order, envelope).
- J1's and B0's exports get the same treatment before any copy enters the repo; B0's FCPXML also has its `media-rep`
  paths replaced with `file:///fixtures/…`.
- Made by a sed script recorded in that folder's README, run on a copy; originals never touched.

**J1/J5 (2026-12-02).** The same rules, applied:

| File | Holds | Commit? |
|---|---|---|
| `marker test.txt` | the login (17×); comments are color names | **Reduced copy:** `avid-mc25.12-2997df.txt` (login → `editor`, 761 B, unchanged) |
| `marker test.xml` | the login (17×); 17 `_ATN_CRM_ID`s carrying the machine's network address (§10.9.1); timestamps | **Reduced copy:** `avid-mc25.12-2997df.xml` (login → `editor`, ids → counter; 64 364 B, unchanged; 34 lines differ) |
| `marker test.aaf` | 3 `file://` media URLs, media and sequence names, the login | **Never** |
| `marker test.mov`, `.mxf` | Joey's picture and sound; the MXF's Identification UIDs and UMIDs carry the same network address | **Never.** §10.9 records their structure |
| Screenshot | the login | **Never.** §10.9.1 records what it shows |

The originals sit in `~/Code/_scratch/`, which is deleted when a task finishes (global CLAUDE.md). If they should
outlive this task, move them to `~/Code/Manifold/fixtures/markers/avid-j1/` beside the first set.

**J1b (2026-12-03).** The same rules:

| File | Holds | Commit? |
|---|---|---|
| `Untitled Sequence.02.xml` | the login (4×); 4 `_ATN_CRM_ID`s carrying the same network address as J1 (§10.9.1); timestamps; the sequence name in the filename | **Reduced copy:** `avid-mc25.12-j1b.xml` (login → `editor`, ids → counter; 15 744 B, unchanged; 8 lines differ). Marker names and comment are Joey's test strings |

The original stays in `~/Code/Manifold/fixtures/markers/joey xml 2/`.

## 14. Decisions (Robbie, 2026-11-25)

**All accepted as recommended.** P1 is done: `docs/markers/avid-reference/avid-mc25.12.txt` and `avid-mc25.12.xml`,
made as its README records (login → `editor`, ids → counter; sizes unchanged).

| # | Question | Decision |
|---|---|---|
| AV1 | Avid format: XML, TXT, or both? | **XML only.** TXT only if J2/J4 show a version that needs it |
| AV2 | Track for every marker | **`V1`** (every video sequence has it; `TC1` needs a timecode track) |
| AV3 | User field | **`Manifold`**, never the macOS user name |
| AV4 | Marker Name before its key is known | **Wait for J1** before the writer is designed; if it can't wait, name goes into the comment as `name — notes` |
| AV5 | Line breaks in comments | **Flatten** until J2 shows `/13` imports as a break |
| FC1 | FCP colors | **Drop and count** in the notice; color-as-keyword as an opt-in later if wanted |
| FC2 | FCP file shape | **One asset-clip in an event**, no project |
| FC3 | FCPXML version | **1.10**; 1.13 if FCP 13 or `fcptool` refuses it |
| FC4 | Is Abba's document enough to start? | **No:** it's research. B0 (a real FCP 13 export) still comes first, as §2 required |
| R1 | Import of Avid XML / FCPXML | **Avid XML import with the Avid writer** (small, shares the parser); FCPXML import later, only if colorists receive them |
| R2 | Ask Joey for a delivered MXF/MOV (J5) | **Yes**, one export, to close §12's embedded-marker question |
| P1 | Commit reduced Avid TXT/XML per §13; never the AAF or PNG | **Yes** |

**Added 2026-12-02 (J1/J5). Applied as recommended in phase 2 (Robbie, 2026-12-02: "apply your recommendations",
vetoable); AV4 as stated (don't wait for J1b):**

| # | Question | Recommendation |
|---|---|---|
| AV4 | (still open) Marker Name | **Unchanged: wait for J1b.** J1 had no named marker. If the writer can't wait, `name — notes` in the comment. **Closed 2026-12-03 (§14.2): `_ATN_CRM_MARKNAME`** |
| AV6 | Manifold Purple/Lavender → Avid Purple/Violet: by name or by swatch? | **By name** (§10.7 as written). By swatch, Manifold Purple is nearer Avid Violet; the swap is a two-row table change if Joey's view of the colors says so |
| AV7 | Legacy `COLOR` column | **Use Media Composer's own fallbacks** (§10.7, S2). Lemon → Gold/Yellow until a Gold marker is seen |
| AV8 | DF timecode | **`;` in all three places** (S2). Import accepts either; `SMPTETimecode.frameCount` already splits on both (`SMPTETimecode.swift:91`) |
| J1b | Ask Joey for the rest of J1 | **Yes**, before the writer is finalized (§10.8): name, Gold, mid-comment return, `/`, accent, emoji, empty |
| R3 | Embedded Avid markers (J5) | **Closed: none.** Drop the MXF KLV parser from §12 |
| P2 | Commit the reduced J1 TXT/XML (done in this pass, uncommitted) | **Yes**; never the AAF, MOV, MXF or PNG |

### 14.1 Phase 2 as built (2026-12-02)

| File | Change |
|---|---|
| `Packages/ManifoldCore/Sources/Markers/AvidMarkerXML.swift` | **New.** Writer (`export`, `notice`, `timecode`, `escape`/`unescape`, `flatten`), color table both ways (`colors(for:)`, `markerColor(avidName:)`), reader (`parse`, `looksLikeAvid`, `asEDL`). **AV4's switch is `markerNameKey`** (nil: name in the comment; set it to the key J1b shows) |
| `Packages/ManifoldCore/Sources/Markers/MarkerLog.swift` | `exported(avid:)`; `imported(_ format:…)` and `importFailed(_:)` take `.avid` (counts only) |
| `Packages/ManifoldCore/Tests/MarkersTests/AvidMarkerXMLTests.swift` + `Fixtures/avid-*.xml` | **New**, 17 tests; 4 golden files (the writer's own output) and the two reduced Media Composer references copied from `docs/markers/avid-reference/` |
| `App/Markers/MarkerFileIO.swift` | Export format **Avid Media Composer (XML)** (raw value 6, appended), its own "Add keywords to comments" checkbox (`manifold.markers.avidKeywordsInComments`) and note; Import Markers… (renamed `importMarkers`) enables `.edl` and `.xml` and reads Avid XML by content, through `ResolveEDL.place` and the merge |
| `App/Markers/MarkersWindow.swift`, `App/SettingsView.swift`, `App/ContentView.swift`, `App/Markers/MarkerModel.swift` | Help strings and the rename |
| `docs/manual/07-markers.md`, `docs/release-notes/next.md` | Export and import with Media Composer |

**What the writer does:** Media Composer 25.12's shape (§10.3) with 11 attributes (no `_ATN_CRM_ID`); `_ATN_CRM_TC` from
the file's start or override, `;` throughout for DF (AV8); LENGTH in frames; user `Manifold`, track `V1`; comment =
`name — notes` (AV4), line breaks and tabs flattened (AV5), `/` → `//`, XML `& < > "` escaped, non-ASCII as `&#N;`;
`_ATN_CRM_COLOR_EXTENDED` + legacy `_ATN_CRM_COLOR` by §10.7 (AV6 by name, AV7 Media Composer's fallbacks); DATE and
TIME in local time. Any rate is written: the file states none.

**What the reader does:** any `AvClass` with `_ATN_CRM_*` attributes is a marker; TC a label (DF when it holds `;`) or
Frame.io's frame count (counted from the file's first frame); `COLOR_EXTENDED` first, then `COLOR`, unknown → Blue and
counted; `//` → `/`, `/13` and `/10` → line break, trailing breaks trimmed (Return); LENGTH → duration; track ignored
(every track lands on the file). Name stays empty while `markerNameKey` is nil, so a Manifold export comes back with
`name — notes` as its notes. The whole-hour shift and drop-frame mismatch notes are the EDL's.

**Results:** `swift test` 1461 tests in 40 bundles, 0 failures, 3 skipped (the three opt-in ChapterReader probes). Profile
build into `.build-cc`: BUILD SUCCEEDED, no warning in a changed file. `check-us-spelling.py` and `--logs` clean. Not
launched. **Pending attended:** J2 (import into Media Composer), J1b, and Manifold-side import of both references (§6.3
style checklist in the phase 2 report).

### 14.2 J1b applied (2026-12-03)

| File | Change |
|---|---|
| `Packages/ManifoldCore/Sources/Markers/AvidMarkerXML.swift` | `markerNameKey = "_ATN_CRM_MARKNAME"` (AV4): a non-empty name is its own attribute after `_ATN_CRM_TIME`, not `name — notes` in the comment; the reader reads it back as the name. `_ATN_CRM_COM` written only when the comment is not empty. Gold/Yellow unchanged, now cited to S3. Escaping unchanged (S3 shows nothing wrong with it: `//`, `/13` as written; raw UTF-8 vs numeric references is a difference J2 shows does not block import). Header comment rewritten |
| `Packages/ManifoldCore/Tests/MarkersTests/AvidMarkerXMLTests.swift` | Structure test checks every Media Composer shape (comment only, name only, name and comment) against one the writer produces, LONG_MOD_DATE by presence; new `testGoldIsMediaComposersPair`, `testParseMediaComposerJ1b`; legacy-fallback test over J1 and J1b; unescape of J1b's `\/13///13?é`; name and round-trip tests for the name attribute |
| `…/Fixtures/avid-*.xml` | Golden files regenerated (MARKNAME; no empty COM); `avid-reference-mc25.12-j1b.xml` added |
| `docs/markers/avid-reference/avid-mc25.12-j1b.xml`, `README.md` | Reduced J1b copy and how it was made |
| `App/Markers/MarkerFileIO.swift`, `docs/manual/07-markers.md`, `docs/release-notes/next.md` | "Names go at the start of the comment" removed; names go to Marker Name |

`ExportReport.namesInComments` and its notice line stay, for the nil switch; they count 0 now.

## 15. Summary (2026-11-25)

1. **Avid samples (Media Composer 25.12.2, Joey):** 4 one-frame markers on TC1, V1, V2, A1; TXT, XML, AAF and the
   screenshot agree field for field. No file states a rate or start timecode.
2. **Avid: write the marker XML** in Media Composer's own shape: 11 of its 12 `_ATN_CRM_*` attributes (no ID),
   `_ATN_CRM_TC` as a TC string (not Frame.io's frame count), `LENGTH` in frames, user `Manifold`, track `V1`.
3. **Avid colors:** both `COLOR_EXTENDED` (16) and legacy `COLOR` (8) are written; Manifold's 16 map onto 14 of Avid's,
   two pairs shared. Only Green, Yellow, Red spellings are confirmed.
4. **Avid escapes (inferred):** `/` → `//`, a carriage return → `/13`; TXT turns the return into a space. Confirmed by J1.
5. **Avid UNKNOWNs:** Marker Name key, DF separator, non-ASCII, `/13` on import, ID required, empty comment, length > 1.
   J1 (Joey's second export) and J2 (import of ours) settle them. **AAF is out**: same marker fields, far more work.
6. **FCP: Abba's file is a research document, not an FCPXML export.** It confirms §2's model and adds FCP 13 / FCPXML
   1.15, DTDs in the app bundle, and `fcptool xml validate`. A real export (B0) is still needed before code.
7. **FCP: FCPXML 1.10, one asset-clip in an event,** markers as `marker` (standard, never to-do) and `chapter-marker`
   for the "chapter" keyword; colors dropped and counted; keywords kept as keyword ranges.
8. **Reading:** FCP chapters in delivered files are already read by the chapter layer. Everything else is import of
   export files: Avid XML small (~150 + 150), FCPXML large (~350 + 300). Avid markers in delivered MXF/MOV: UNKNOWN (J5).
9. **Privacy:** the AAF (network paths, client clip name) and the screenshot must never be committed; TXT and XML go in
   only as reduced copies with the login and ids replaced.
10. **Decisions:** AV1–AV5, FC1–FC4, R1–R2, P1 in §14, all accepted as recommended (2026-11-25); the reduced Avid
    fixtures are in `docs/markers/avid-reference/`.

**Update (2026-12-02, Joey's J1/J5 export, §10.9):**

11. **17 markers, 29.97 DF, Media Composer 25.12.2 on Windows:** XML shape identical to the first export (12 attributes,
    same order, `NumItems` 12, trailing `<ListElem/>`, LF, no BOM). TXT is still 8 columns, LF.
12. **Closed:** DF timecode is `HH;MM;SS;FF` everywhere; LENGTH > 1 exports (198, End exclusive); TXT column 8 is the
    extended color, column 4 the legacy; 15 color spellings and 7 legacy fallbacks (Purple, Violet → Blue; Orange →
    Red; Grey → Black; Pink → Magenta; Forest → Green; Denim → Cyan); the date is zero-padded.
13. **Still open (J1b):** Marker Name key (none was named), Gold (the "gold" marker was Red), a mid-comment return, `/`,
    accents, emoji, empty comment. `/13` = trailing return is now 6 of 6 across both exports.
14. **J5: no markers in the delivered MOV or OP1a MXF** (no chapter track, `udta`, XMP, event track or DM set). Manifold's
    file-markers layer correctly finds nothing; §12's MXF parser is dropped. Reading Avid markers means importing the XML.
15. Reduced fixtures `avid-mc25.12-2997df.txt`/`.xml` added; proposals AV6–AV8, J1b, R3, P2 in §14.

**Update (2026-12-03, J1b and J2, §10.10):**

16. **J2 passed:** Manifold's Avid XML (no `_ATN_CRM_ID`, `&#8212;`, DF `;`) imports directly into Media Composer.
17. **J1b closed:** Gold = `Gold`/`Yellow`; Marker Name = `_ATN_CRM_MARKNAME` (now written and read); an empty comment
    has no COM attribute (now omitted); `/13` mid-comment, `//` for a typed `/`, `\` literal; accents raw UTF-8.
    **Emoji: UNKNOWN** (`?` runs, what was typed is not recorded).
18. **Next:** re-run J2 with the new export (names in Marker Name, no empty COM).

## 16. Final Cut Pro: B0, Robbie's own export (2026-12-03)

**Files:** two `.fcpxmld` bundles in `~/Code/Manifold/fixtures/markers/FCP X/`, each holding only `Info.fcpxml`:

- `mk-2997df-tc.fcpxmld`: the browser clip, exported with the clip selected (**browser export**).
- `markers.fcpxmld`: the project `markers`, one trimmed clip of `mk-2997df-tc.mov` (**project export**).

Reduced copies are in `docs/markers/fcp-reference/` (README there; §16.6). Marker text below is Robbie's own test
text, so it is quoted.

### 16.1 Versions

- **FCPXML 1.15**: `<fcpxml version="1.15">`, line 4 of both files.
- **FCP's version is not recorded.** Neither file has an app or version attribute, and the bundles hold no other
  file. The FCP on this Mac is **13.0** (`CFBundleShortVersionString` of `/Applications/Final Cut Pro.app`). That
  matches ABBA's "13.0 writes 1.15" (§11.1). That this export came from that copy is likely, not recorded.
- **FCP 13.0 ships DTDs 1.0 to 1.15**, in `Contents/Frameworks/Interchange.framework/Versions/A/Resources/`, and
  `Contents/MacOS/fcptool` (not run).
- **`marker`, `chapter-marker`, `keyword`, `event`, `asset`, `media-rep` and `asset-clip` are defined identically in
  1.10 and 1.15** (`FCPXMLv1_10.dtd:655-660, 772-777, 669-673, 33-35, 81-89, 106-110, 493-501`;
  `FCPXMLv1_15.dtd:705-710, 829-834, 719-723, 33-35, 81-89, 107-111, 527-535`).
- **Validation works here without an import.** Both exports validate against FCP's own 1.15 DTD with
  `xmllint --noout --dtdvalid`. The DTD must first be copied to a path without spaces; given the app path, xmllint
  fails with "Could not parse DTD". A sketch of §11.2's event-clip shape (`asset-clip` in a top-level `event`, a
  `note` with `&#10;`, an empty `value`, a `keyword` range) validates against the 1.10 DTD the same way.
- **So FC3 stands: write 1.10.** Nothing the writer uses changed between 1.10 and 1.15, and FCP 13.0 carries the
  1.10 DTD. Whether it imports 1.10 is still F1, but it is now cheap to test: FCP 13.0 is on this Mac.

### 16.2 What is there, against what was expected

**The browser export has no markers.** Its `asset-clip` (browser export line 27) is empty. **All five markers are
in the project export**, on the `asset-clip` inside the project's spine (project export lines 30-34).

- INFERENCE, not recorded: they were added to the clip in the timeline. FCP keeps such markers on that timeline clip,
  not on the browser clip, so the browser export cannot show them.
- What a marker on a browser clip looks like in a browser export is therefore **not seen**. The DTD and Apple's
  sample 2 say it is the same `marker` inside the event's `asset-clip` (§2).

Times below are frames of the file (frame 0 = 01:00:00;00), computed exactly from the rational seconds (§16.3).

| Expected | Found | |
|---|---|---|
| Standard "Standard é / test", first frame | `marker`, no `completed`, value `Standard é / test`, frame 855 (01:00:28;15), **the trimmed clip's first frame** | ✓ |
| To Do "To do item", ~2 s | `marker completed="0"`, `To do item`, frame 870 (01:00:29;00), **0.50 s** into the clip | **Position differs** |
| To Do completed "Done item", ~4 s | `marker completed="1"`, **`To Do completed`**, frame 878 (01:00:29;08), **0.77 s** in | **Name and position differ** |
| Chapter "Chapter one", ~6 s | `chapter-marker`, **`Chapter`**, `posterOffset="11/30s"`, frame 894 (01:00:29;24), **1.30 s** in | **Name and position differ** |
| Standard, empty name, last frame | `marker value=""`, frame 1793 (01:00:59;23). The clip's last frame is 1795 | **2 frames before the last frame** |
| Clip trimmed ~1 s at the head | Clip `start` = frame 855 (01:00:28;15): **855 frames, 28.5 s**, off the head. It ends after frame 1795, so **302 frames** are also off the tail. 941 frames on the timeline (`duration="941941/30000s"`) | **Differs** |
| Two timeline markers | **None.** Nothing in `sequence` or `spine` but the one clip, and the DTD gives neither a marker. They are either among the five or were not exported | **Missing** |
| (B0 list, §11.4) a ranged marker, a two-line note | **None.** Every marker's `duration` is one frame (`1001/30000s`); no `note` attribute anywhere | **Missing**: F3 still open |

The positions don't change the shape findings. Every marker is frame-aligned and every type is present.

### 16.3 Settled by the export

**Element shapes.** Attribute order as FCP writes it:

```xml
<marker start="…" duration="1001/30000s" value="Standard é / test"/>
<marker start="…" duration="1001/30000s" value="To do item" completed="0"/>
<marker start="…" duration="1001/30000s" value="To Do completed" completed="1"/>
<chapter-marker start="…" duration="1001/30000s" value="Chapter" posterOffset="11/30s"/>
<marker start="…" duration="1001/30000s" value=""/>
```

- Standard: no `completed`. To-do: `completed="0"`. Completed to-do: `completed="1"`. Chapter: its own element.
- Markers sit in the clip after its timing attributes, in time order, one element per line.

**`posterOffset` is relative to the chapter marker's `start`** (Abba's open question, §11.1). `11/30s` (0.367 s)
can't be a time on the clip: the clip's times all lie past 3 628 s. It is also **not frame-aligned** (10.99 frames at
29.97). Whether 11/30 s is FCP's default for a new chapter marker or where Robbie set the poster frame: not recorded.

**Times.**

- **Rational seconds, reduced by FCP:** `36285249/10000s`, `18145127/5000s`, `10887877/3000s`, `0s`. A reader must
  accept any `n/ds` and `ns`, not assume a denominator of 30000.
- **The asset's `start` is the media's own start timecode as a frame count × frameDuration**, not 3 600 s:
  `107999892/30000s` = 107 892 × 1001/30000 s. 107 892 is 01:00:00;00 counted as DF.
- **A marker's `start` is in the clip's source time, not the timeline's.** The first marker's `start` equals the
  clip's `start` (`36285249/10000s`, source 01:00:28;15). The clip's timeline position is 0: `offset="0s"`, sequence
  `tcStart="0s"`.
- **So the trim doesn't touch marker times.** On the source file, frame = marker `start` / frameDuration − the asset's
  start frame: 855, 870, 878, 894, 1793. §2's rule (asset start + frame × frameDuration) is confirmed exactly, both
  ways.
- **Duration: one frame each**, as Apple documents. The asset's own `duration="70004/1000s"` is the container's and
  is not frame-aligned. The clips' durations are frame-aligned (2 098 and 941 frames).

**Drop frame.** Only `tcFormat="DF"`, on the `asset-clip` and on the `sequence`. No time in the file is a timecode:
every value is real seconds from a frame count. DF matters only when Manifold turns a frame count into a label, which
`StartTimecode` already does. The writer writes `tcFormat` from the file's basis. The reader takes the file's own
basis and treats `tcFormat` as a display hint.

**Note.** None in the export. Both DTDs give `marker` and `chapter-marker` an optional `note` CDATA, and the
`&#10;` sketch validates. Whether FCP shows a two-line note: **UNKNOWN** (F3).

**Empty names.** FCP itself writes `value=""` (a required attribute, left empty), and it validates. So §11.3's
fallback (first line of the notes, else `Marker`) is not needed: **write `value=""`**.

**Escaping.** `é` is raw UTF-8 (`C3 A9`, precomposed); `/` is literal. FCP uses no numeric references. The writer
emits UTF-8 and escapes only `&`, `<`, `>` and `"` (plus `&#10;` and `&#9;` inside `note`).

**What FCP adds that Manifold doesn't need:**

- the `<library location>` wrapper. The DTD allows `event` at the top (`FCPXMLv1_10.dtd:16`).
- asset `uid` and `media-rep sig`, "assigned by FCP" (`FCPXMLv1_10.dtd:108`).
- `<bookmark>`, which is optional and carries the user name and the volume UUID.
- `metadata` and the smart collections.

The format's `name` (`FFVideoFormat640x360p2997`) is still F1: whether FCP accepts a format without one.

### 16.4 Writer plan (for OK; no code yet)

**`Packages/ManifoldCore/Sources/Markers/FCPXMLMarkers.swift`**, shaped like `AvidMarkerXML.swift`: `export`,
`notice`, `escape`, plus the reader (§16.5).

**File shape (FC2, FC3): FCPXML 1.10, one `asset-clip` in an `event`, no project.**

```xml
<fcpxml version="1.10">
  <resources>
    <format id="r1" frameDuration="1001/30000s" width="…" height="…"/>
    <asset id="r2" name="<file>" start="<S>" duration="<N frames>" hasVideo="1" format="r1" videoSources="1"
           [hasAudio="1" audioSources="1" audioChannels="…" audioRate="…"]>
      <media-rep kind="original-media" src="file:///…/<file>"/>
    </asset>
  </resources>
  <event name="<file> markers">
    <asset-clip ref="r2" name="<file>" start="<S>" duration="<N frames>" format="r1" tcFormat="DF|NDF">
      <marker …/> <chapter-marker …/> <keyword …/>
    </asset-clip>
  </event>
</fcpxml>
```

- **Does it import into the browser?** That is the intent: File ▸ Import ▸ XML makes a new event holding the clip,
  linked to the media, with the markers on it. Markers then follow the clip into any timeline. **Not yet proven:**
  B0 shows FCP's own browser clip, not one that has been imported (F1).
- `S` = (file start frame) × frameDuration, reduced. A file with no timecode starts at `0s`. E4 (the start override)
  is still deferred.
- **Durations, times and the frame rate:** all exact multiples of frameDuration (§2's list). A rate not on that list
  is refused with a notice (F5).

**Marker by marker:**

| Manifold | FCPXML |
|---|---|
| marker with the keyword "chapter" | `chapter-marker`, no `posterOffset` (FCP chooses; ours would be a guess) |
| any other marker | `marker`, no `completed` (E1: no color becomes a to-do) |
| `name` | `value`; empty stays `value=""` |
| `notes` | `note`, breaks as `&#10;`; omitted when empty |
| `duration` | **FB1:** frames × frameDuration (recommended); FCP's own are all one frame (§16.3) |
| `keywords` | one `keyword` range over the marker's span, comma-separated; "chapter" left out once it became the type |
| `color` | **Dropped and counted** (FC1): "Final Cut has no marker colors; 12 colors were dropped." |

**Manifold colors with no FCP type.** That is every color, because E1 writes no to-do. A round trip through FCP comes
back Blue (or Red or Green, if the editor changed a marker's type there). FC1's later opt-in stays the way to keep
colors: write each color as a keyword range (`Manifold Red`), which the reader would turn back into the color.

**Tests (~250 lines):**

- Golden files for 23.976, 25 and 29.97 DF, starting at 01:00:00:00 and at 0.
- `é /` in a name, an empty name, a two-line note, a chapter, keywords, a ranged marker.
- An opt-in test that validates each golden file with xmllint against FCP's `FCPXMLv1_10.dtd`, copied from the app;
  it skips when FCP is absent. Apple's DTDs are not committed.

Writer ~220 lines.

### 16.5 Reader plan (for OK; no code yet)

**Input.** Import Markers… accepts `.fcpxml` and `.fcpxmld` (the bundle's `Info.fcpxml`), recognized by its
`<fcpxml` root as the Avid file is by content.

**Which clip.** Every `asset-clip` whose asset is the opened file:

- First by `media-rep` file name, then by asset `name`.
- With none matching and only one asset in the file, use that one and say so.
- Otherwise refuse, naming the clips found.

**Where the markers go.** Markers on an `asset-clip` are in source time (§16.3), so they map straight onto the
opened source file, whether the clip is in the browser or in a project, trimmed or not:

- frame = round(`start` / frameDuration) − the file's start frame.
- Rounding is counted. B0's times are all exact.
- Markers outside the file are dropped and counted.

**Two routes.**

- **Route A, the source file (recommended first, FB3):** the above, for a colorist given the camera or source file
  plus the editor's FCPXML.
- **Route B, a render of the project:** timeline frame = clip `offset` + (`start` − clip `start`), per nesting level,
  then `tcStart` against the render's start timecode. This is §12's large reader; leave it until a colorist actually
  receives one (R1).
- **Refused with a notice in both:** markers inside `sync-clip`, `mc-clip` or `ref-clip` (compound) for now; any
  clip with `timeMap` or `conform-rate`; a frameDuration other than the file's.

**Type → color (FB2):**

| FCP | Manifold |
|---|---|
| standard `marker` | Blue (FCP's blue; Manifold's default) |
| `completed="0"` | Red (FCP's red) |
| `completed="1"` | Green (FCP's green) |
| `chapter-marker` | **Yellow + the keyword "chapter"** (FCP's orange; Manifold has no orange; Yellow, 0xF2A701, is nearest; the keyword makes it a chapter again on export, §4.3) |

**The other fields:**

- `value` → name; `note` → notes; `duration` → duration, at least 1.
- A `keyword` range starting where a marker starts → that marker's keywords. Others are ignored and counted.
- A `Manifold <Color>` keyword (if FC1's opt-in is built) → the color.
- Placement and merge go through `ResolveEDL.place` and the existing merge, as the Avid reader does.

**Tests (~250 lines):** the two reduced B0 files.

- The project export gives frames 855, 870, 878, 894 and 1793 on `mk-2997df-tc.mov`, with Blue, Red, Green, Yellow +
  "chapter", and Blue with an empty name.
- The browser export gives none.
- A round trip of the writer's own golden files.
- Bundles, rounding, refusals, a rate mismatch.

Reader ~300 lines.

### 16.6 Privacy (§13 applied)

| File | Holds | Commit? |
|---|---|---|
| `mk-2997df-tc.fcpxmld`, `markers.fcpxmld` | `media-rep` and library paths with the macOS user name and library name; a base64 `bookmark` holding the same plus the volume UUID; FCP's media, event and project UIDs | **Reduced copies only:** `docs/markers/fcp-reference/fcp13.0-1.15-browser-clip.fcpxml` and `…-project.fcpxml` (bookmark removed, paths → `file:///fixtures/…`, UIDs → counters; 9 and 11 lines differ; both still validate). Made in this pass, **uncommitted** |
| The FCP library (`.fcpbundle`) | Robbie's library | **Never**, and never read |

### 16.7 Decisions for Robbie

| # | Question | Recommendation |
|---|---|---|
| FB1 | Ranged markers: write the real duration, or one frame as FCP does? | **Real duration.** It's valid, and if FCP clamps it (F3) nothing is lost that one frame would keep; the notice then says so |
| FB2 | FCP chapter → which Manifold color? | **Yellow + "chapter" keyword** |
| FB3 | Reader scope | **Route A only** (source file, any clip in browser or project); route B when a colorist receives one |
| FB4 | `posterOffset` | **Omit** on write; ignore on read |
| FB5 | B0's gaps (no ranged marker, no note, no browser-clip marker) | **Go ahead without a re-export.** F1 and F3 in FCP 13.0 on this Mac, importing Manifold's own file, cover them, and that test is needed anyway |
| FB6 | Commit the reduced B0 copies (§16.6) | **Yes**, never the bundles or the library |

**Then:** the writer and reader together (~520 lines and ~500 lines of tests); then F1–F6 on this Mac's FCP 13.0
(attended, Robbie).

### 16.8 As built (2026-12-03)

**Approved (Robbie, 2026-12-03):** §16.4 and §16.5 as written, FB1–FB6 as recommended. FB1 is conditional: real
durations, and one frame if the FCP import test shows longer ones truncated or refused (`writesRealDurations`).

| File | Change |
|---|---|
| `Packages/ManifoldCore/Sources/Markers/FCPXMLMarkers.swift` | **New.** Writer (`export`, `notice`, `escape`, `fileURL`, `stamp`, `frameDuration`), exact rational `Time` with `parse` (any `n/ds`, `ns`, decimal), reader (`read`, `document(at:)` for `.fcpxmld`, `looksLikeFCPXML`). **FB1's switch is `writesRealDurations`** |
| `Packages/ManifoldCore/Sources/Markers/MarkerLog.swift` | Format `fcpxml`; `exported(fcpxml:)`, `imported(fcpxml:)`, `importRefused(fcpxml:)`: counts, the match kind and a fixed reason only |
| `Packages/ManifoldCore/Tests/MarkersTests/FCPXMLMarkersTests.swift` + `Fixtures/fcpxml-*.fcpxml`, `Fixtures/fcp-reference-13.0-*.fcpxml` | **New**, 16 tests. 5 golden files (the writer's own output) and the two reduced B0 exports |
| `App/Markers/MarkerFileIO.swift` | Export format **Final Cut Pro (FCPXML)** (raw value 7, appended; `.fcpxml`), with a one-line note and no keywords checkbox; Import Markers… enables `.fcpxml` and `.fcpxmld` and reads them (by extension, or by content for an FCPXML saved as `.xml`) |
| `App/Markers/MarkersWindow.swift` | Help strings |
| `docs/manual/07-markers.md`, `docs/release-notes/next.md` | Export to and import from Final Cut Pro |

**What the writer does:**

- **The shape is §16.4's:** FCPXML 1.10, `format` + `asset` + `media-rep`, then an `event` named "<clip> markers" holding
  one `asset-clip`. It is indented as FCP indents, with LF line endings.
- **Times are written as FCP writes an asset's start:** frames × frameDuration over its denominator, unreduced
  (`107999892/30000s`), or whole seconds (`0s`, `3600s`).
- **The asset `start` is the file's own start timecode.** With a start override in force, the notice says so.
- **Markers:**
  - A "chapter" keyword (any case) makes a `chapter-marker`; every other marker is a plain `marker` (E1).
  - `value` is always written, `""` when empty.
  - `note` is written only when there is one, with `&#10;` for line breaks.
  - `posterOffset` is never written (FB4).
- **Keywords** other than "chapter" become one `keyword` range over the marker's span.
- **Escaping:** `& < > "` are escaped; `é` and `/` are written raw.
- **Colors are dropped (FC1).** The notice counts standard markers that aren't Blue.
- **Rates:** integer and NTSC rates are written; any other rate is refused.

**What the reader does:** route A (FB3).

- **Which clip:** assets are matched by `media-rep` file name, then by asset name, then, failing both, the only asset
  carrying markers. Otherwise it refuses and names the clips found.
- **Which markers:** every `asset-clip` of that asset, however deeply nested, in the browser or a project. A marker
  counts only when it is a direct child of such an `asset-clip`.
- **Frames:** frame = (marker `start` − asset `start`) / frameDuration. Rounded times are counted.
- **Types → colors:** standard → Blue, `completed="0"` → Red, `completed="1"` → Green, `chapter-marker` → Yellow plus
  the "chapter" keyword (FB2).
- **Other fields:**
  - `note` → notes.
  - `duration` → duration, clamped to the file.
  - A `keyword` range starting at the marker's `start` → its keywords.
- **Repeats:** a marker repeated across several uses of the clip is read once.
- **Skipped and counted:**
  - markers outside the file;
  - markers on other items (gaps, other clips, compound or multicam containers);
  - markers on a use with `timeMap` or `conform-rate`;
  - keyword ranges not at a marker.
- **Refused:** a frame duration other than the file's.

**Results:**

- `swift test`: 1486 tests in 41 bundles, 0 failures, 3 skipped (the opt-in probes). Profile build into `.build-cc`:
  BUILD SUCCEEDED, no warning in a changed file. `check-us-spelling.py` and `--logs` clean. Not launched.
- Every file the tests write validates against FCP 13.0's `FCPXMLv1_10.dtd` with `/usr/bin/xmllint`, reading the DTD
  in place through a `file://` URL. FCP's own two exports validate against `FCPXMLv1_15.dtd`.
- **Attended, done (§16.9):** F1 and F3's round trip passed for plain markers, a ranged marker, notes and `é`. FB1 holds.
  FCP drops a marker that starts inside another's range: the writer now shortens the range (§16.9.1). Still open: the
  frame after a shortened range (test-c2), keywords, a two-line note, an empty name, F2, F4, F5 and F6.

### 16.9 F1 and F3: Manifold's FCPXML through FCP 13.0 and back (2026-12-03)

**Files.** None is committed. All three stay outside the repo.

| | File | Written | Holds |
|---|---|---|---|
| **M** | `~/Code/Manifold/fixtures/markers/mk-2997df-tc markers.fcpxml`, Manifold's export (identified by content, not in `FCP X/`) | 18:43:27 | FCPXML 1.10, event "mk-2997df-tc markers", 17 markers |
| **X** | `~/Code/Manifold/fixtures/markers/FCP X/mk-2997df-tc_2.fcpxmld`, FCP 13.0's re-export after importing M | 18:46:48 | FCPXML 1.15, 16 markers |
| **S** | Manifold's store document for `mk-2997df-tc.mov`, after Import Markers… of X | 18:47:23 | 16 markers |

Robbie, attended: M imports into FCP as a new event, with the clip linked. X re-imported into Manifold gives every
marker back, all Blue (expected, FC1). Duration Marker keeps 1 s. Notes and `é` are intact.

**F1: passed.**

- **(a)** FCP 13.0 imports FCPXML 1.10 with no message.
- **(b)** X holds the event "mk-2997df-tc markers" with one `asset-clip` (X lines 26-27).
- **(c)** The start is 01:00:00;00. X writes the asset and clip `start="107999892/30000s"`, `duration="2100098/30000s"`
  and `tcFormat="DF"` (X lines 6, 27). These are M's values unchanged. They also equal FCP's own import of the same
  file (B0 browser export line 26).
- **(3)** The nameless `<format>` is accepted. FCP names it `FFVideoFormat640x360p2997` itself (X lines 22-23).
- FCP adds `uid`, `sig`, a `bookmark`, `metadata`, `adjust-colorConform` (`conformNone`), `modDate` and the `library`
  wrapper. None of them touches a marker.

**F3, the writer (M against X).** Times are compared as exact frames.

- **All 16 of X's markers equal M's** in frame, duration, `value` and `note`. FCP only reduces the fractions, e.g.
  `108186078/30000s` → `18031013/5000s` (M line 13, X line 29).
- **Duration Marker, frame 1799, keeps 30 frames** (`30030/30000s`, M line 24, X line 40). **FB1 holds:
  `writesRealDurations` stays true.**
- `é` stays raw UTF-8 both ways. A marker written with no `note` comes back with none.
- **One difference:** M has two markers named "brown", at frame 1800 (01:01:00;02, M line 25) and frame 2054
  (01:01:08;16, M line 28). X has only the one at 2054 (X line 43), byte for byte M's.
  - So this is not a brown moved from 01:01:00;02 to 01:01:08;16: both were in M. The one at 1800 is missing.
  - Frame 1800 lies inside Duration Marker's range (1799–1828).
  - The clip's `modDate` is 18:44:27 (X line 27), one minute after M was written.
  - **FCP dropped it on import; Robbie did not move it** (test-c1, §16.9.1).

**F3, the reader (X against S): passed, frame for frame.** All 16 match in frame, duration, name and notes. Every
marker is Blue with no keywords, as FB2 gives for a standard `marker`. No time in X needed rounding.

- Import merges (`App/Markers/MarkerFileIO.swift:340`). So S holding exactly X's 16, all Blue, means the window held
  no markers when X was imported. INFERENCE, not recorded.
- The import's counts (`MarkerLog.imported(fcpxml:)`) are not in the unified log for 18:30 onward: **UNKNOWN**.

**Chapter.** No marker had the keyword "chapter".

- M has no `chapter-marker` and no `keyword`. The marker named "Chapter" is a plain `marker` with `note="Chapter"`
  (M line 13), so in Manifold "Chapter" was its name, not a keyword.
- It came back as a plain marker: Blue, named "Chapter", no keyword (X line 29, S).
- The chapter route was tested next, in test-c1 (§16.9.1): a "chapter" keyword arrives in FCP as a chapter marker.
  Reading one back as Yellow + "chapter" is covered by the B0 reader test, not yet by an FCP round trip.

**FCP's 00:00:59:29 in the marker popover.** It is a position counted from the clip's first frame. It is not a sign
that M's start or `tcFormat` is wrong.

- Only Duration Marker matches: frame 1799 of the file, 01:00:59;29 as the file's timecode. 1799 frames from the start
  of the clip read 00:00:59:29.
- Below one minute, DF and NDF labels are the same. The first dropped label is 00:01:00;02. So this marker can't show
  whether the popover counts in DF or NDF. The colons say only that the field isn't shown as DF.
- The start and `tcFormat` are right. FCP wrote them back unchanged and they equal its own import (F1 (c)). Every
  marker's source time is exact.
- To settle the popover's counting, open the brown at frame 2054. 00:01:08:14 means NDF frames from the clip start.
  00:01:08;16 means DF from the clip start. 01:01:08;16 means the file's timecode.

**Still open:** test-c2 (§16.9.1). Keyword ranges, a two-line note and an empty name, through FCP (F3). Also F2
(override), F4 (no audio), F5 (59.94) and F6 (offline).

#### 16.9.1 F1: FCP drops a marker that starts inside a range, and the writer's fix

**test-c1** (Robbie, attended, FCP 13.0). The file is not in the repo and not found on disk; the times below are
Robbie's.

- It held 5 markers. FCP's list shows 4.
- Missing: "Marker In that Range", 01:00:01;25 (frame 55). It starts inside RANGED MARKER, 01:00:01;14–01:00:02;13
  (frames 44–73).
- Everything else matches:
  - every timecode is exact, and the clip starts at 01:00:00;00;
  - RANGED MARKER keeps 1 s;
  - the marker with the "chapter" keyword is a chapter marker;
  - `é` is intact.
- **This is also the round trip's missing brown.** Frame 1800 starts inside Duration Marker's range (1799–1828). FCP
  dropped it on import, with no message.

**The fix (writer, `FCPXMLMarkers.keepNested`).**

- A ranged marker with a later marker starting inside it is shortened to end on the frame before that marker.
- Markers are taken in time order, so a chain shortens each link.
- A marker can't go below one frame: one sharing its start frame with the next is left as it is.
- With `writesRealDurations` off every marker is one frame, so nothing is shortened. The keyword range spans the
  shortened length.
- The export notice says so: "1 ranged marker was shortened so Final Cut keeps the marker inside it." (plural: "N ranged
  markers were shortened so Final Cut keeps the markers inside them."). `MarkerLog.exported(fcpxml:)` adds
  `shortened=N`.
- Tests:
  - `testMarkerInsideARangeShortensTheRange`: a nested marker, a chain of two, a marker on the frame after a range, a
    range with nothing inside, the notice in both numbers, DTD validation and a read back;
  - `testSameStartFrameIsNotShortened`.
  - The five golden files are unchanged: none has a marker inside a range.

**What the fix rests on (test-c2, pending, attended).** The writer assumes FCP keeps a marker that starts on the frame
right after a range ends, i.e. that a range of N frames from frame s covers s to s+N−1. Not yet seen.

`~/Code/Manifold/fixtures/markers/test-c2.fcpxml` holds 11 markers on `mk-2997df-tc.mov`, in a new event "test-c2". It
is not committed (it holds the media's full path). It validates against FCP 13.0's 1.10 DTD.

| # | Name | Timecode | Case |
|---|---|---|---|
| 1 | 1 RANGE A | 01:00:01;00 – 01:00:01;29 (30 fr) | range, not shortened |
| 2 | 2 A NEXT FRAME | 01:00:02;00 | **edge:** the frame after range 1 |
| 3 | 3 RANGE B shortened | 01:00:04;00 – 01:00:04;14 (15 fr) | as the writer shortens a 30-frame range |
| 4 | 4 B NEXT FRAME | 01:00:04;15 | **edge:** the frame after the shortened range 3 |
| 5 | 5 CHAIN 1 | 01:00:07;00 – 01:00:07;14 (15 fr) | chain, as written (60 fr before) |
| 6 | 6 CHAIN 2 | 01:00:07;15 – 01:00:07;29 (15 fr) | **edge** after 5; chain (30 fr before) |
| 7 | 7 CHAIN END | 01:00:08;00 | **edge:** the frame after 6 |
| 8 | 8 RANGE D | 01:00:10;00 – 01:00:10;29 (30 fr) | range |
| 9 | 9 D LAST FRAME (control) | 01:00:10;29 | inside range 8, on its last frame: **expected dropped** |
| 10 | 10 CHAPTER RANGE | 01:00:13;10 – 01:00:14;09 (30 fr) | a ranged `chapter-marker` |
| 11 | 11 CHAPTER NEXT FRAME | 01:00:14;10 | **edge:** the frame after the chapter's range |

- **10 markers, only #9 missing:** the fix is right as built. #9 also confirms that a marker on a range's last frame
  counts as inside it.
- **Any of #2, #4, #6, #7 or #11 missing:** FCP counts the frame after a range as inside it. The writer must then end
  each shortened range one frame earlier, and the case behind that would need a two-frame gap. A missing #6 may also
  take #7 with it.
- **11 markers:** FCP kept #9 here, so the rule isn't simply "starts inside a range". Record what differs from
  test-c1 before changing anything.

**Chapter color on import: stays Yellow.** Manifold has no color named Gold; its 16 are Resolve's names
(`MarkerColor.swift:15-17`).

- The orange-looking swatch is **Yellow**, #F2A701, 41° (`MarkerColor.swift:33`), which FB2 already gives a chapter.
- "Gold" is Media Composer's name for Manifold's **Lemon**, #E0EC65, 64° (`AvidMarkerXML.swift:100`), which is further
  from FCP's orange.
- INFERENCE: the round trip's marker named "gold" was a Yellow marker, named by how its swatch looks.
