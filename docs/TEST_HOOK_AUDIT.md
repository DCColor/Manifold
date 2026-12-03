# Test hook audit for 1.0 (one-build model)

**Date:** 2026-12-03. **Tree:** `main` at `508e7ad`, plus uncommitted marker-export work that touches none of the code
below. **Method:** read-only. Every gate below was found by walking the `#if`/`#ifdef` stack above the line, not by
reading comments. Nothing was built or launched, so log volume and CPU cost are **UNKNOWN** wherever they are mentioned.

**Status, 2026-12-03: batch A done.** `scripts/soak/repro/run.sh` dials through `MANIFOLD_DEBUG_DIAL_URL` and sends no
keystrokes. Every ⌃⌥ debug key follows the developer opt-in (`DebugMenuGate`). ⌃⌥W, the NDI tone test, renderer-input A/B,
audio lead ladder, NDI WAV recorder and SRT WAV capture are removed. BUGS.md records env-only verification tools as
"env-only under one build". Batch B (0.9.7) covers logging and telemetry (§7). Line numbers below are as of `508e7ad` and
are stale for the files batch A changed.

**The question:** 1.0 ships the Profile configuration (the one-build model). What in that build can a user reach
that they should not, and should each item be removed, compiled out, or kept hidden?

---

## 1. Why `#if DEBUG` hides nothing in this model

| Fact | Where |
|---|---|
| Profile defines `DEBUG` for Swift | `project.yml:82` (`DEBUG MANIFOLD_CONFIG_PROFILE`) |
| Profile defines `DEBUG=1` for clang (ObjC, ObjC++, C) | `project.yml:736`; generated `Manifold.xcodeproj/project.pbxproj` Profile target: `"DEBUG=1"` |
| ManifoldCore defines `MANIFOLD_TELEMETRY` in **every** configuration | `Packages/ManifoldCore/Package.swift:996` |
| Swift `assert` and `NSAssert` are off in Profile (optimized, `ENABLE_NS_ASSERTIONS = NO`) | `project.yml` Profile `SWIFT_OPTIMIZATION_LEVEL: "-O"`; `project.pbxproj:1065`, `:1265` |

So in the shipped build, `#if DEBUG`, `#ifdef DEBUG` and `#if DEBUG || MANIFOLD_TELEMETRY` are all **true**. The only
things that still separate a user from a test hook are:

- **`MANIFOLD_CONFIG_DEBUG`**, defined only by the Debug configuration (`project.yml:78`);
- **`MANIFOLD_CARDCLOCK`**, defined only by a hand-built measurement build (`scripts/decklink-loopback/cardclock.sh:4`);
- **a runtime opt-in**: `DebugMenuGate` (`manifold.debugMenu` or `MANIFOLD_DEBUG_MENU=1`, `App/ManifoldApp.swift:500-514`);
- **a launch environment variable**, which a Finder or Dock launch never sets.

**Recommendation terms used below:**

- **Remove:** delete the code.
- **Compile out:** move it behind `MANIFOLD_CONFIG_DEBUG` (or a new developer-only flag) so the shipped binary does
  not contain it. In the one-build model this also takes it away from soak runs on the shipping binary, so it fits
  only hooks no harness uses.
- **Keep hidden:** leave it in the shipped binary, behind an env var or the explicit opt-in, and document it.

The pre-ship removal entries in `docs/BUGS.md` were mostly written for a two-build model, where Release would ship
and Profile would stay with testers. In the one-build model, every one of those removals also takes a verification
capability off the binary customers run. Where this audit recommends **keep hidden** against a BUGS.md removal
entry, that conflict is flagged so it can be decided, not silently overridden.

---

## 2. What an ordinary 1.0 user can reach with no setup

Only three things. Everything else needs `defaults write` or a launch environment.

1. **The ⌃⌥ debug keys** (§3.2). They answer in every Profile build, with no opt-in.
2. **Always-on diagnostic logging and probes** (§7). They run whenever the matching source is connected.
3. **`[AV-CONTENT]` beep detection** on every live audio buffer (§7.2).

---

## 3. The named items

### 3.1 `MANIFOLD_LICENSE_HARNESS`

| | |
|---|---|
| Where | `App/KeychainStore.swift:160-165` (redirect), `:171-177` (env read), `App/LicenseManager.swift:620-622` (log line) |
| Gate | `#if DEBUG` (always true in Profile) |
| Reached by | Launch env `MANIFOLD_LICENSE_HARNESS=<name>` |
| What it does | Points the stored license key and the activation record at Keychain service `tools.graviton.manifold.license.harness.<name>` instead of the real one. The preferences plist is then not consulted (`KeychainStore.swift:167-169`). **The trial clock is never redirected** (`:156-159`). |
| Risk | Low. It can only make a licensed install look unlicensed; signatures are still verified, so it cannot grant a license. It logs when it is on. |
| Used by | Nothing in this repo, `~/Code/_scratch` or Graviton-Releases references it. Its origin is the live license tests (D8, 2026-10-28). Where those tests live today is **UNKNOWN**. |
| **Recommendation** | **Keep hidden.** It is the only way to run the license flow on the shipping binary without touching a real license. If the live license tests will not be run again before 1.0, **remove** instead. |

### 3.2 The ⌃⌥ debug keys (⌃⌥D, ⌃⌥H, ⌃⌥N and siblings)

All of them are registry actions with `debug: .profile` (`Packages/ManifoldCore/Sources/ShortcutRegistry/ShortcutCatalog.swift:382-397`).
Whether they answer is decided in one place, `ShortcutDebugGate.isEnabled(.profile)`
(`App/Shortcuts/ShortcutCenter.swift:36-44`), which returns `true` under `#if DEBUG`. **So they are live in every
Profile build, with no opt-in.** The Debug menu's opt-in only hides their listing in Keyboard Shortcuts
(`ShortcutCenter.swift:55-61`). The handlers are at `App/ContentView.swift:1925-1976` (`#if DEBUG`, from `:1919`).

| Key | Action | Side effect | Recommendation |
|---|---|---|---|
| ⌃⌥N | Connect to the first NDI source (`ContentView.swift:1928`, `LiveSource.swift:242`) | Starts NDI discovery and connects to whatever source answers first | Keep hidden behind the opt-in |
| ⌃⌥W | libdatachannel link smoke test (`ContentView.swift:1932-1939`) | Log line only; no network | **Remove** (a stage-2 link check, long since answered by real WHEP sessions) |
| ⌃⌥H | Connect WHEP: `MANIFOLD_STREAM_DEBUG_URL`, else `MANIFOLD_STREAM_DEBUG_BOOKMARK`, else the first saved web stream (`:1941-1958`) | Opens a network connection to a saved stream | Keep hidden behind the opt-in |
| ⌃⌥⇧H | Retire the live source (`:1960`) | Disconnects | Keep hidden behind the opt-in |
| ⌃⌥⇧E | Export the next decoded WHEP frame as a PNG (`:1962`, `WHEPClient.swift:377`, `LiveVideoDecoder.swift:887-893`) | Writes a PNG into the export folder (Desktop by default) | Keep hidden behind the opt-in, or **remove** (Help ▸ Export Frame for Support… covers the shipped need) |
| ⌃⌥D | Connect SRT: `MANIFOLD_SRT_DEBUG_URL`, else the first saved SRT stream, else **`srt://127.0.0.1:9000`** (`:1964-1974`, target at `:2015`) | Opens a network connection; with nothing saved, dials localhost | Keep hidden behind the opt-in; **remove the localhost fallback** |
| ⌃⌥⇧D | Retire the live source (`:1975`) | Disconnects | Keep hidden behind the opt-in |

**The fix is one predicate**, which `docs/BUGS.md:614-621` already lists at the release gate: in
`ShortcutCenter.swift:39-44`, return `DebugMenuGate.isEnabled` instead of `true`. The hooks then answer only when the
developer opt-in is on, and the Keyboard Shortcuts listing already follows the same gate.

**Harness impact:** `scripts/soak/repro/run.sh:3`, `:8` and `:85` press ⌃⌥D through `System Events … keystroke`. That
both depends on this hook and breaks the repo rule against sending keystrokes (`CLAUDE.md`, *Test environment*).
Move it to `MANIFOLD_DEBUG_DIAL_URL` (§5.1), which `cardlock.sh:36` and `linkpace.sh:129` already use, **before**
changing the predicate. No other harness presses a ⌃⌥ key: `rc-soak.py` drives public menu items through AX
(`rc-soak.py:51-52`, `:154`, `:234`, `:275`).

The `.configDebug` tier (⌃⌥L, ⌃⌥⇧L, ⌃⌥P, ⌃⌥U, ⌃⌥S, ⌃⌥[, ⌃⌥]; `ShortcutCatalog.swift:398-411`) is already off in
Profile (`ShortcutCenter.swift:45-50`). See §6.

### 3.3 The test tone (Debug ▸ NDI Audio Tone Test, ⌃⌥A)

| | |
|---|---|
| Where | `App/NDI/NDIService.swift:1374-1509` (whole block `#if DEBUG`), menu item `App/ManifoldApp.swift:534-540`, sample substitution `NDIService.swift:1519-1523` |
| Reached by | Debug menu only. ⌃⌥A is a `.menu` action with a modified chord, and the key dispatcher only takes bare `.menu` chords (`ShortcutRegistry.swift:104`), so ⌃⌥A works only while the Debug menu exists. That needs `manifold.debugMenu` or `MANIFOLD_DEBUG_MENU=1` (`ManifoldApp.swift:376`). |
| What it does | Replaces NDI program audio with a 1 kHz sine, cycling off → 0 dBFS → −6 dBFS. It reaches the meters **and SDI** if DeckLink output is on (`NDIService.swift:1401-1404`). |
| Risk | A full-scale tone on a live SDI output. |
| **Recommendation** | **Remove**, together with the rest of the NDI audio bisection items in the Debug menu (§4). The question it answered (samples or path, `NDIService.swift:1383-1393`) belongs to the NDI desktop audio work, whose defects are recorded as fixed (`docs/BUGS.md:15512`). If that investigation is still open, keep it behind the opt-in until it closes. |

### 3.4 The debug WAV captures (two of them)

| | NDI capture | Live (SRT) capture |
|---|---|---|
| Where | `App/NDI/NDIService.swift:1637-1822` (`#if DEBUG`), menu item `ManifoldApp.swift:671-676` | `App/Live/LiveAudioWAVCapture.swift:51-321` (whole file `#if DEBUG`), wired only into SRT at `App/SRT/SRTFrameRouter.swift:1597-1598`, `:2062` |
| Reached by | Debug ▸ Record NDI Audio to WAV (needs the Debug menu opt-in) | `defaults write com.graviton.manifold manifold.captureLiveAudioWAV -bool YES`, or `MANIFOLD_CAPTURE_LIVE_AUDIO_WAV=1` (`LiveAudioWAVCapture.swift:72-87`) |
| What it does | Records up to 120 s of the bytes handed to the renderer, to `~/Desktop` | Records the first 10 s of live audio after launch, once per launch, to `~/Desktop` (`:196`) |
| Shown in UI | Its menu item | Settings ▸ Advanced, read-only, only with the Debug menu opt-in (`App/SettingsView.swift:855-858`) |
| **Recommendation** | **Remove** | **Remove.** Its own header records that the SRT fault it was built for was upstream of the decoder (`LiveAudioWAVCapture.swift:17-20`). Removing it also removes the `manifold.captureLiveAudioWAV` key and its Settings row. |

---

## 4. The Debug menu (opt-in) and the rest of its items

The menu exists only when `DebugMenuGate.isEnabled` (`App/ManifoldApp.swift:365-396`, gate at `:467-515`), latched once
per launch. **Keep the gate as the single developer opt-in:** it is the right shape, and §3.2 makes the ⌃⌥ keys follow
it too.

| Item | Where | What it does | Recommendation |
|---|---|---|---|
| NDI Audio Tone Test (⌃⌥A) | §3.3 | | Remove |
| Renderer Input A/B | `ManifoldApp.swift:603-608`; `NDIService.swift:1529-1632` | Repackages NDI audio as 960-sample groups | Remove (NDI bisection) |
| Desktop Audio Lead ladder | `ManifoldApp.swift:617-622`; `NDIService.swift:1171` | Steps the NDI desktop audio lead, 40–600 ms | Remove (NDI bisection). `MANIFOLD_NDI_AUDIO_LEAD` (`NDIService.swift:1001-1010`) goes with it. |
| Resampler Ratio | `ManifoldApp.swift:627-637` | Pins the live audio ratio at 1.0 from the next connect | **Remove** (`docs/BUGS.md:7560`). `MANIFOLD_PIN_RESAMPLER_RATIO` (`ManifoldApp.swift:80-82`) goes with it. |
| Force Video Jump ±200 ms | `ManifoldApp.swift:650-669` (marked "REMOVE BEFORE SHIP") | Moves the live clock target ±0.2 s | **Remove** (`docs/BUGS.md:1419`) |
| Record NDI Audio to WAV | §3.4 | | Remove |
| Chroma Scrub Bench (⌃⌥⇧B) | `ManifoldApp.swift:559-597` | 60 scrubs plus two frame exports on the key window's file | **Remove** (`docs/BUGS.md:1656`), or keep behind the opt-in while chroma work continues. `scripts/chroma/README.md` uses it through `MANIFOLD_DEBUG_MENU`. |

Also behind the same opt-in: Settings ▸ Advanced (`App/SettingsView.swift:27`, `:66-70`, `:846-869`; read-only) and the
debug rows in Keyboard Shortcuts (`ShortcutCenter.swift:55-61`). **Keep hidden.** Drop the WAV row with §3.4.

If every recommended removal lands, the menu is empty. Then remove `CommandMenu("Debug")` too, and keep
`DebugMenuGate` as the developer-mode latch for §3.2 and Settings ▸ Advanced, renamed to say what it now gates.

---

## 5. Launch environment variables

None of these can be set by a Finder or Dock launch. Grouped by what they do. "Harness" names the scripts that set
them (§8 has the full map).

### 5.1 Automation: drives the app unattended

| Variable | Where | Gate | What it does | Harness | Recommendation |
|---|---|---|---|---|---|
| `MANIFOLD_DEBUG_TRANSPORT` | `App/DebugStepHook.swift:36-70` | DEBUG | Runs a play, seek, step, shuttle, loop, destination and output script once a file loads | rc-soak, cardlock, w1c, cardlock-hunt | **Keep hidden** (conflicts with BUGS.md pre-ship removal) |
| `MANIFOLD_DEBUG_STEPS` | `DebugStepHook.swift:6-34` | DEBUG | Frame steps, then a support frame export after each | AX playback driving (memory note) | Keep hidden |
| `MANIFOLD_DEBUG_DIAL_URL` | `App/ContentView.swift:316-326`, call at `:735` | DEBUG | The first window dials this URL 2 s after it appears | cardlock.sh, linkpace.sh | **Keep hidden.** Make it the one dial hook. |
| `MANIFOLD_SRT_DEBUG_URL` | `ContentView.swift:1965` | DEBUG | ⌃⌥D's target | soak/repro/run.sh | **Remove** after run.sh moves to `MANIFOLD_DEBUG_DIAL_URL` (`docs/BUGS.md:1467`) |
| `MANIFOLD_STREAM_DEBUG_URL`, `MANIFOLD_STREAM_DEBUG_BOOKMARK` | `ContentView.swift:1942-1951`, cursor `:305-309` | DEBUG | ⌃⌥H's target | none found | **Remove** (`docs/BUGS.md:1467`) |
| `MANIFOLD_DEBUG_STREAMS_SANDBOX`, `_SELFTEST`, `_REPORT`, `_SEED`, `_INTERRUPT_AFTER_WRITES` | `App/Preferences.swift:1308-1570`, run from `ManifoldApp.swift:42-46` | DEBUG | Headless privacy-P2 migration self-test on a scratch defaults suite and Keychain service, then `exit` | none found | **Remove** (P2 done; `docs/BUGS.md:5001`). Safe meanwhile: refuses without the sandbox, `exit(2)` on a malformed name (`:1331-1337`). |

### 5.2 File writers: unattended exports

| Variable | Where | Gate | Writes | Harness | Recommendation |
|---|---|---|---|---|---|
| `MANIFOLD_FRAME_EXPORT_DIR` | `App/MetalVideoRenderer.swift:6512-6520` | DEBUG | Support frame set into a folder instead of the save panel | DEBUG_STEPS runs | Keep hidden (conflicts with BUGS.md) |
| `MANIFOLD_DISPLAY_READBACK` | `MetalVideoRenderer.swift:6558-6561` | DEBUG | Adds `.display.rgba16f` and `.json` to a frame export | scripts/interlaced/i4cmp.cpp | Keep hidden |
| `MANIFOLD_DIAG_EXPORT_PATH` | `App/DiagnosticsExport.swift:1023-1038` | DEBUG | Export Diagnostics to a path instead of the save panel | none found | Keep hidden (privacy verification needs it) |
| `MANIFOLD_DECKLINK_DUMP_DIR`, `_DUMP_ON_PLACEMENT` | `App/DeckLink/DeckLinkService.swift:1947-1962` | DEBUG | First v210 frame of each output start (and after each placement change) | none found | Keep hidden |
| `MANIFOLD_SCOPE_DUMP_DIR` | `App/ScopePerf.swift:80` | DEBUG | Scope image dumps (with `MANIFOLD_SCOPE_PERF`) | none found | Remove with ScopePerf, or keep hidden |

### 5.3 Fault injectors and behavior changers

These change what the app does, not just what it logs.

| Variable | Where | Gate | What it does | Harness | Recommendation |
|---|---|---|---|---|---|
| `MANIFOLD_DECKLINK_LATE_SWAP_AT` | `MetalVideoRenderer.swift:528-537` | DEBUG | Withholds or delays chosen frames on the SDI path | rc-soak (allowed extra, `rc-soak.py:95`) | Keep hidden |
| `MANIFOLD_DECKLINK_SLIP_AT` | `MetalVideoRenderer.swift:538-547` | DEBUG | Moves the SDI pull target ±n frames at set times | none found | Remove, or keep hidden for Stage 2 checks |
| `MANIFOLD_SDI_AUDIO_BOTH` | `DeckLinkService.swift:116-123` | DEBUG | SDI carries audio when the destination is Computer | none found | Remove (`docs/BUGS.md:1614`) |
| `MANIFOLD_SDI_RECOVERY_GAP_MS` | `DeckLinkService.swift:1330-1332` | DEBUG | Overrides the silent-start restart gap | none found | Remove |
| `MANIFOLD_SDI_AUDIO_START`, `_RECOVER`, `_PREROLL`, `_START_FAULT` | `App/DeckLink/DeckLinkBridge.mm:410-420`, `:568-583` | `#ifdef DEBUG` | Legacy start, recovery off, preroll depth, injected stalls or gaps | none found | Remove (`docs/BUGS.md:1614`) |
| `MANIFOLD_DECKLINK_REFUSE_MODE_ONCE` | `DeckLinkBridge.mm:2857-2865` | `#ifdef DEBUG` | First mode check reads as refused | none found | Remove |
| `MANIFOLD_DECKLINK_ENABLE_HR` | `DeckLinkBridge.mm:2884-2891` | `#ifdef DEBUG` | Every `EnableVideoOutput` fails with the given HRESULT | none found | Remove |
| `MANIFOLD_IDLE_FAIL_START` | `MetalVideoRenderer.swift:775-779` | DEBUG | Every display-link restart fails | none found | Remove |
| `MANIFOLD_PRORES_VT_REFUSE` | `ManifoldApp.swift:85-87` | DEBUG | ProRes VideoToolbox route refuses at open or at frame N | none found | Remove (`docs/BUGS.md:5563`) |
| `MANIFOLD_FORCE_CHROMA_420` | `MetalVideoRenderer.swift:1674-1684`, `ManifoldApp.swift:93-97`, `NDIService.swift:2831-2851` | DEBUG | Forces 4:2:0 everywhere; the readout says so | scripts/chroma/README.md | Remove (`docs/BUGS.md:1656`) |
| `MANIFOLD_FORCE_SOFTWARE_DECODE` | `App/Live/LiveVideoDecoder.swift:192-196` | DEBUG | Live H.264/HEVC decode in software | scripts/chroma/README.md | Remove (`docs/BUGS.md:1656`) |
| `MANIFOLD_WHEP_TARGET_DEPTH` | `App/WebRTC/WHEPFrameRouter.swift:440-447` | DEBUG | WHEP live clock target depth, 0.15–1.0 s | none found | Remove |
| `MANIFOLD_NDI_AUDIO_LEAD` | `NDIService.swift:1001-1010` | DEBUG | NDI desktop audio lead | none found | Remove (with §4) |
| `MANIFOLD_PIN_RESAMPLER_RATIO` | `ManifoldApp.swift:80-82` | DEBUG | Pins the live resampler at 1.0 | none found | Remove (with §4) |
| `MANIFOLD_DEBUG_PLI_EVERY_S` | `App/WebRTC/DataChannelBridge.m:815`, `:899-906`, `:1857-1863` | `#if DEBUG` | Sends a WHEP PLI every N seconds | scripts/verify-4e1.sh | **Remove**, with verify-4e1.sh (`docs/BUGS.md:1391`) |
| `MANIFOLD_DEBUG_NDI_WATCHER_DETACHED` | `App/NDIMenuOpenWatcher.swift:120-123` | DEBUG | Disables the NDI submenu watcher | none found | Remove |

**Ungated in every configuration**, by deliberate decision. Each is a diagnostic off-switch for a shipped default.

| Variable | Where | What it turns off | Harness | Recommendation |
|---|---|---|---|---|
| `MANIFOLD_PACER_PRESENT_TX` | `MetalVideoRenderer.swift:549-557` | `=1` restores the transactional present (plain B is the default) | rc-soak | Keep hidden |
| `MANIFOLD_PACER_PHASE` | `MetalVideoRenderer.swift:558-570` | `=0` or `=1` turns off C+ | rc-soak | Keep hidden |
| `MANIFOLD_CARDLOCK_1B` | `Packages/ManifoldCore/Sources/CardClock/CardClockAudio.swift:13-17` | `=0` turns off Stage 1b, 1c and Stage 2 | cardlock-1b-plan, cardlock-hunt, w1c | Keep hidden |
| `MANIFOLD_CARDLOCK_STAGE2` | `Packages/ManifoldCore/Sources/CardClock/CardClockStage2.swift:25-27` | `=0` turns off Stage 2 | w1c-run.py | Keep hidden |

### 5.4 Measurement logging (read-only)

All are `DEBUG` unless noted. They add log lines and change nothing else.

| Variable | Where | Emits | Harness | Recommendation |
|---|---|---|---|---|
| `MANIFOLD_DECKLINK_CADENCE_LOG` (`1`, `2`) | `MetalVideoRenderer.swift:518`, `DeckLinkService.swift:1202-1206`, `:1904`, `App/CardPullPhaseLog.swift:25`, `DeckLinkBridge.mm:1001-1012` | `[CADENCE]`, and with `=2` `[TICKPHASE]`, `[PULLPHASE]` | rc-soak, cardlock, linkpace, w1c | Keep hidden |
| `MANIFOLD_PLAYBACK_STATS` | `MetalVideoRenderer.swift:1686-1730` | `[PLAYBACK-STATS]` 1 Hz | rc-soak, cardlock, linkpace, w1c, chroma | Keep hidden (conflicts with BUGS.md:1656) |
| `MANIFOLD_PRESENT_TIMING` | `App/PresentTimingLog.swift:36-41` | `[PRESENT-TIMING]` | rc-soak | Keep hidden |
| `MANIFOLD_CARDCLOCK_LOG` | `DeckLinkBridge.mm:32-43`, `MetalVideoRenderer.swift:1722` | `[CARDCLOCK]` | cardclock, cardlock, w1c | Keep hidden |
| `MANIFOLD_AUDIO_CORR_LOG` | `DeckLinkBridge.mm:44-48` | `[AUDIO-CORR]` | w1c-defout, w1c-run, w1c-wire | Keep hidden |
| `MANIFOLD_AVLAG_FILE` | `App/WindowDeck.swift:1892-1903` | `[AV-LAG]` for files too | linkpace-summary.py | Keep hidden. `[AV-LAG]` itself is pre-ship removal (`docs/BUGS.md:1467`), but soak/repro/run.sh reads it. |
| `MANIFOLD_DECKLINK_SIGNAL_TRACE` | `DeckLinkService.swift:1908` | `[SIGNAL-TRACE]` | none found | Remove or keep hidden |
| `MANIFOLD_SCRUB_STATS` | `Packages/ManifoldCore/Sources/ManifoldCore/ScrubFrameProducer.swift:76-82` | `[SCRUB]` latency | chroma | Keep hidden |
| `MANIFOLD_SCOPE_PERF` | `App/ScopePerf.swift:9-124` (counters in 20+ view bodies, each one `guard enabled` at `:26`) | `[SCOPE-PERF]` | none found | Remove (costs one Bool check per view update while it stays) |
| `MANIFOLD_SCOPE_PROBE` | `MetalVideoRenderer.swift:5327-5332` | Mean scope bins per fifth of the width | none found | Remove |
| `MANIFOLD_MENU_AUDIT` | `App/Shortcuts/ShortcutCenter.swift:107-125` | `[MENU-AUDIT]` every 3 s | none found | Remove |
| `MANIFOLD_DEBUG_NDI_MENU_PROBE` | `NDIMenuOpenWatcher.swift:145-230` | NDI menu probe lines, `_printChanges` (`ContentView.swift:576-578`) | none found | Remove |
| `MANIFOLD_DEBUG_APPEARANCE` | `App/AppearanceProbe.swift:9-47` | Appearance change log | none found | Remove |

### 5.5 Already compiled out of the shipped build

Inside `#if MANIFOLD_CARDCLOCK`, which only `scripts/decklink-loopback/cardclock.sh:4` defines. **No action.**
`MANIFOLD_CARDCLOCK_AUDIO_DEVICE_UID` (`FrameEngine.swift:711-720`), `MANIFOLD_STAGE2_K_MS` (`:860-864`),
`MANIFOLD_CARDLOCK_STEER_HZ` (`:918-926`), `MANIFOLD_PUMPWATCH_SELFTEST` (`:1573`), `MANIFOLD_RENDERER_RECOVER`
(`:1739-1742`), `MANIFOLD_RENDERER_SELFTEST` (`:1766`), and the PumpWatch hooks in `LibavFrameSource.swift`,
`FileFrameSource.swift` and `VideoSinkGate.swift`. `docs/BUGS.md:1614` asks for these to be removed before ship. In
the one-build model, compiled-out is enough.

### 5.6 Not in the app binary

Read only by `swift test`: `MANIFOLD_WRITE_GOLDEN` (`Packages/ManifoldCore/Tests/MarkersTests/*`),
`MANIFOLD_CHAPTER_PROBE_LIST`, `MANIFOLD_CHAPTER_PROBE_RATE`, `MANIFOLD_TC_PROBE_LIST`, `MANIFOLD_XMP_PROBE_LIST`
(`Packages/ManifoldCore/Tests/ChapterReaderTests/*`). Build-time only: `MANIFOLD_DIST_DIR` (`scripts/release-mac.sh`),
`MANIFOLD_APP` (`scripts/soak/go.sh:27`). **No action.**

Names that appear only in comments, with no reader left: `MANIFOLD_WHEP_URL` (`App/WebRTC/WHEPClient.swift:145`),
`MANIFOLD_SCRUB_PRODUCER` (`ScrubFrameProducer.swift:68`), `MANIFOLD_AUDIO_OFFSET_MS`
(`Packages/ManifoldCore/Tests/LiveAudioResampleTests/LiveAudioOffsetTests.swift:159`). **No action.**

`NDI_RUNTIME_DIR_V6` (`App/NDI/NDIBridge.mm:52`) is the NDI SDK's own runtime lookup, not a test hook.

---

## 6. Code in the shipped binary that nothing in Profile can reach

| Code | Where | Why unreachable | Recommendation |
|---|---|---|---|
| SyntheticLive harness (⌃⌥L, ⌃⌥⇧L, ⌃⌥P, ⌃⌥S, 827 lines) | `App/Live/SyntheticLiveSource.swift:1` (`#if DEBUG`, whole file); handlers `ContentView.swift:1978-2003` | Its keys are `.configDebug` tier, off in Profile (`ShortcutCenter.swift:45-50`) | **Compile out:** `#if MANIFOLD_CONFIG_DEBUG` on the file and the handlers |
| Force Unity Rate (⌃⌥U), live depth ±50 ms (⌃⌥[, ⌃⌥]) | `ContentView.swift:1990-2005`; `SRTFrameRouter.swift:1777-1803`; `LiveClock.swift:414-441` (`DEBUG \|\| MANIFOLD_TELEMETRY`) | Same | Compile out with the above. The LiveClock half is in ManifoldCore, which cannot see `MANIFOLD_CONFIG_DEBUG`; leave it unless that changes. |

---

## 7. Logging

### 7.1 There are no log levels

Logging is `NSLog` (524 call sites in `App` and `Packages/ManifoldCore/Sources`), `print` (377), and direct
`FileHandle.standardError` writes (for example `LiveClock.swift:1872-1915`). Nothing uses `os.Logger`. Verbosity is
decided only by `#if` (inert in Profile, §1) and env vars. `LogTap` redirects fd 1 and fd 2 into a pipe
(`App/DiagnosticsExport.swift:245-246`) and keeps a 128 KB head plus a ~3.9 MB tail (`:198-199`), which is what Export
Diagnostics sends. **Every periodic line therefore shortens how much history a support export holds.**

### 7.2 Periodic output in Profile with no env var set

| Emitter | Where | Cadence | Gate in Profile |
|---|---|---|---|
| `[LIVECLOCK]` depth, target and rate | `Packages/ManifoldCore/Sources/ManifoldCore/LiveClock.swift:1782-1791` | 1 Hz per live clock (WHEP, SRT) | Runtime flag turned on at `App/ManifoldApp.swift:76`, under `#if DEBUG` |
| Live audio renderer probe and paired probe | `FrameEngine.swift:4468-4476`; `LiveAudioRendererProbe.swift`, `LiveAudioPairedProbe.swift` | Per session, periodic | Same flag (`LiveClock.telemetryIsEnabled`) |
| **`[AV-CONTENT]` beep detector** | `FrameEngine.swift:4120-4121` (created), `:4221` (scans every buffer); `MetalVideoRenderer.swift:3991-4005` | **Every live audio buffer** | Same flag |
| `[SRT-FLOW]` | `App/SRT/SRTFrameRouter.swift:2838-2860` | 1 Hz | `DEBUG \|\| MANIFOLD_TELEMETRY` |
| SRT transport stats | `App/SRT/SRTClient.swift:1177-1240` | Periodic | `DEBUG \|\| MANIFOLD_TELEMETRY` |
| `[WHEP-DECODE]` stats | `App/WebRTC/WHEPClient.swift:496-523` | Per stats tick | `DEBUG \|\| MANIFOLD_TELEMETRY` |
| WHEP flow and drift | `App/WebRTC/WHEPFrameRouter.swift:1192-1280`, `:1541-1555` | 1 Hz | `DEBUG \|\| MANIFOLD_TELEMETRY` |
| Live depth ledger | `App/Live/LiveDepthTelemetry.swift:376-475` | 5 s | `DEBUG \|\| MANIFOLD_TELEMETRY` |
| `[WHEP-AUDIO]`, `[WHEP-RTP]` | `App/WebRTC/DataChannelBridge.m:1097`, `:1835-1845` | 1 Hz, at least 2 lines | **Ungated, every configuration** (`docs/BUGS.md:8647`) |
| `[NDI-AUDIO] renderer:` | `App/NDI/NDIService.swift:2219` | Periodic while NDI audio runs | **Ungated** |
| `[WHEP-SRFIT]` | `Packages/ManifoldCore/Sources/LiveAudioResample/SenderReportLineFit.swift:506`; `LiveAudioResampleStage.swift:901` | Per window, plus session END | **Ungated** (it must reach a Release log, `LiveAudioResampleSteering.swift:324-326`) |
| SRT audio packet probe, NDI push trace, NDI buffer dumps | `App/SRT/SRTAudioDecoder.swift:674-829`; `NDIService.swift:2504-2727`, `:1973`, `:2073` | First few packets or buffers per connection | DEBUG |

Lines per second during a live session, and the CPU cost of the beep detector: **UNKNOWN** (not measured; nothing was
run). Measure both on a Profile run with one WHEP, one SRT and one NDI source before deciding.

`scripts/release-mac.sh:12-16` keeps Profile as the tester build precisely so `[SRT-FLOW]`, `[WHEP-FLOW]` and the depth
lines reach Export Diagnostics, so some of this output is a support feature, not noise.

**Recommendation:**

- **Keep** the per-connection support rollups: `[SRT-FLOW]`, `[WHEP-FLOW]`, the depth ledger, `[WHEP-SRFIT]`, `[NDI-AUDIO] renderer:`.
- **Keep hidden** (put behind an env var) the dev probes that ride the LiveClock flag. Split that flag: `[LIVECLOCK]` 1 Hz,
  the live audio renderer and paired probes, and **the `[AV-CONTENT]` beep detector**. The detector does real work on
  every buffer for a line no customer needs. `scripts/soak/soak.mjs:295` depends on `[AV-CONTENT]`, so `go.sh` must
  set the new variable in the same change.
- **Gate** the ungated `DataChannelBridge.m` 1 Hz lines (`docs/BUGS.md:8647`). Note that gating them on `DEBUG` does
  nothing in this model; it needs a runtime switch.
- Whether any of these lines carry stream identifiers was not audited here (**UNKNOWN**). `DiagnosticsRedactor`
  scrubs the export, but the unified log gets the unredacted `NSLog` text.

---

## 8. What the harnesses depend on (do not break)

| Harness | Env | Defaults (argument domain, never written) | UI driving | Log tags it parses, and their gate in Profile |
|---|---|---|---|---|
| `scripts/soak/go.sh`, `soak.mjs`, `soaklog.mjs` | none from the app (`MANIFOLD_APP` is the script's own) | none | Operator, by voice prompt | `[BUILD]` ungated (`BuildInfo.swift:130`); `[ARBITER]` ungated (`WindowDeck.swift:1163`, `:1464`); **`[AV-CONTENT]` needs the LiveClock flag** (§7.2); `[WHEP-SRFIT]` ungated |
| `scripts/soak/repro/run.sh` | `MANIFOLD_SRT_DEBUG_URL` | none | **⌘N and ⌃⌥D by `System Events` keystroke** | `[AV-LAG]` (DEBUG), `[LICENSE]`, `[SRT…]` |
| `scripts/decklink-loopback/rc-soak.py` and `rc-soak-report.py` | `MANIFOLD_DEBUG_TRANSPORT`, `_DECKLINK_CADENCE_LOG`, `_PLAYBACK_STATS`; allowed extras `_DECKLINK_LATE_SWAP_AT`, `_PACER_PHASE`, `_PRESENT_TIMING`, `_PACER_PRESENT_TX` (`rc-soak.py:95-96`, `:115-117`) | `-manifold.decklink.audioDestination`, `-manifold.decklink.manualOutputMode` (`:123`) | AX: File ▸ Start/Stop DeckLink Output, File ▸ Close All, Mark ▸ Add Marker, gear ▸ Regenerate Thumbnails | `[CADENCE]`, `[PLAYBACK-STATS]`, `[TRANSPORT]`, `[PRESENT-TIMING]`, `[RENDER-PERF]` (DEBUG); `[PACER]`, `[PACER-PHASE]`, `[LINK]`, `[MARKERS]`, `[RENDERER-RECOVER]`, `[RENDERER-NEARMISS]`, `[SDI-AUDIO-RECOVER]` (ungated); `[CARDLOCK]`, `[DIAG]`, `[IDLE]`, `[SDI-AUDIO]` (mostly ungated, some DEBUG lines) |
| `cardlock.sh`, `cardlock-hunt.py`, `w1c-*.py`, `linkpace.sh` | `MANIFOLD_DEBUG_DIAL_URL`, `_DEBUG_TRANSPORT`, `_CARDCLOCK_LOG`, `_DECKLINK_CADENCE_LOG`, `_PLAYBACK_STATS`, `_AUDIO_CORR_LOG`, `_CARDLOCK_1B`, `_CARDLOCK_STAGE2` | | | `[CARDCLOCK]`, `[CADENCE]`, `[AUDIO-CORR]`, `[TRANSPORT]` |
| `cardclock.sh`, `w1c-kit.sh` | the §5.5 set | | | Needs a `-DMANIFOLD_CARDCLOCK` build; unaffected by anything here |
| `scripts/verify-4e1.sh` | `MANIFOLD_DEBUG_PLI_EVERY_S` | | | Removed with the hook (§5.3) |
| `scripts/chroma/README.md` | `MANIFOLD_DEBUG_MENU`, `_FORCE_CHROMA_420`, `_FORCE_SOFTWARE_DECODE`, `_SCRUB_STATS`, `_PLAYBACK_STATS` | | Debug ▸ Chroma Scrub Bench | |
| `scripts/interlaced/i4cmp.cpp` | `MANIFOLD_DISPLAY_READBACK` | | | |

**Constraints that follow:**

1. Keep every "keep hidden" env var in §5 **independent of the Debug menu opt-in**. If one is ever moved behind it, a
   harness can pass `-manifold.debugMenu YES` as a launch argument (argument domain, as `rc-soak.py:123` already does
   for the output mode). That writes nothing to defaults.
2. Move `soak/repro/run.sh` off ⌃⌥D and `MANIFOLD_SRT_DEBUG_URL` (to `MANIFOLD_DEBUG_DIAL_URL`) **before** the §3.2
   predicate change or the §5.1 removal. The move also retires its keystrokes.
3. If the LiveClock flag is split (§7.2), `soak/go.sh` must set the new `[AV-CONTENT]` variable in the same commit.
4. None of the recommended removals touches a tag in rc-soak-report.py's list. `[PLAYBACK-STATS]`, `[CADENCE]`,
   `[TRANSPORT]` and `[PRESENT-TIMING]` are all kept.

---

## 9. Hidden defaults keys

Found by searching every `manifold.*` key literal and every `defaults write` instruction in the source. Every other
key has a Settings or menu control.

| Key | Where | Gate | What it does | Recommendation |
|---|---|---|---|---|
| `manifold.debugMenu` | `App/ManifoldApp.swift:501` | DEBUG | The developer opt-in (§4) | **Keep hidden:** the one opt-in |
| `manifold.captureLiveAudioWAV` | `App/Live/LiveAudioWAVCapture.swift:73` | DEBUG | Arms the SRT WAV capture to the Desktop | **Remove** (§3.4) |
| `manifold.decklink.audioTrimSeconds` | `App/DeckLink/DeckLinkService.swift:580-595` | **Ungated, every configuration** | SDI audio trim, read at output start | **Keep hidden:** a documented field trim for support. Shown read-only in Settings ▸ Advanced. |

`manifold.liveaudio.starvation`, `manifold.liveaudio.steering.emit` and `manifold.stage2.stop` look like keys but
are dispatch queue labels (`LiveAudioResampleSteering.swift:331`, `:1729`; `FrameEngine.swift:846`).

---

## 10. Summary, in order of user exposure

| # | Item | Reach | Recommendation |
|---|---|---|---|
| 1 | ⌃⌥N, ⌃⌥H, ⌃⌥⇧H, ⌃⌥⇧E, ⌃⌥D, ⌃⌥⇧D | **Any user, no setup** | Keep hidden: one predicate, `ShortcutCenter.swift:39-44` → `DebugMenuGate.isEnabled`. Drop ⌃⌥D's localhost fallback. Migrate repro/run.sh first. |
| 2 | ⌃⌥W | Any user | Remove |
| 3 | `[AV-CONTENT]` beep detector and LiveClock dev probes | Any live session | Keep hidden: split off the LiveClock flag, behind an env var |
| 4 | DataChannelBridge 1 Hz lines | Any WHEP session | Gate at runtime |
| 5 | Debug menu: tone test, renderer A/B, audio lead, resampler ratio, forced jump, NDI WAV, scrub bench | `defaults write` | Remove all (scrub bench optional). Then remove the menu, keep the latch. |
| 6 | SRT WAV capture and `manifold.captureLiveAudioWAV` | `defaults write` | Remove |
| 7 | `manifold.decklink.audioTrimSeconds` | `defaults write` | Keep hidden |
| 8 | `MANIFOLD_LICENSE_HARNESS` | Env | Keep hidden (remove if the live license tests are finished) |
| 9 | Automation, file-writer and measurement env vars used by harnesses (§5.1, §5.2, §5.4, §8) | Env | Keep hidden |
| 10 | Fault injectors no harness uses (§5.3) | Env | Remove |
| 11 | `MANIFOLD_STREAM_DEBUG_*`, `MANIFOLD_SRT_DEBUG_URL`, streams sandbox, PLI trigger | Env | Remove |
| 12 | SyntheticLive and the `.configDebug` handlers | Unreachable | Compile out |
| 13 | `MANIFOLD_CARDCLOCK` hooks | Not in the build | No action |

**Decisions for Robbie:**

- **Keep hidden vs BUGS.md.** Items 7 and 9 contradict BUGS.md pre-ship removal entries that assumed a separate
  public build. Confirm the one-build model supersedes those entries, and update them.
- **NDI desktop audio.** Whether that investigation is closed decides item 5's tone, A/B and lead items.
- **License harness.** Whether the live license tests will run again before 1.0 decides item 8.
