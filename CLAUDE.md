# Manifold

Native macOS Swift/SwiftUI app. arm64 only. Product slug: `manifold`.

## Working rules

- **Never commit, amend, rebase or push.** Give Robbie a commit block and he runs it. A commit block targets `main`,
  uses a conventional commit, has a single-line `-m` plus a second `-m`, carries no AI trailers, and ends with
  `git status` and `git push`:

  ```
  git add <paths>
  git commit -m "type(scope): summary" -m "What changed and why."
  git status
  git push
  ```

- **Never install, upgrade or uninstall anything system-wide.**
- **Never launch `/Applications/Manifold.app`.** Guarded test builds only (`scripts/manifold-proc.sh guard` before and
  after), quit by PID, tell Robbie before any launch, and no synthetic keystrokes. Details: § Test environment.
- **Never echo Cloudflare URLs, stream keys, passphrases or license keys.**
- **American English everywhere.**

## Build, signing, and release

Procedure is NOT documented in this repo. It lives in the Graviton-Releases repo
(github.com/DCColor/Graviton-Releases, private), checked out somewhere ABOVE this repo —
`release-mac.sh` finds it by walking up, so the exact depth is not fixed. On this machine
it is at `~/Code/Graviton-Releases`. Read it before answering
anything about build, signing, release, or distribution:

- `docs/stacks/swift.md` — xcodegen/xcodebuild, direct codesign, notarytool, this app's
  pipeline
- `docs/DISTRIBUTION.md` — R2 layout, manifest.json schema, Worker routing
- `docs/IDENTITY.md` — certificates, renewal dates
- `docs/MACHINE-STATE.md` — build Mac state

Those documents are canonical. If anything here contradicts them, they are correct.

Note the identity string here includes the `Developer ID Application: ` prefix, because
this app calls `codesign` directly. The Electron apps must omit it. Same certificate, two
required spellings — see `IDENTITY.md`. Do not "fix" one to match the other.

## What is specific to Manifold

- `scripts/release-mac.sh` — the entire pipeline, one entry point
- `scripts/build_ffmpeg.sh`, `build_mbedtls.sh`, `build_libdatachannel.sh`,
  `build_libsrt.sh` — vendored dependency builds
- `project.yml` — XcodeGen input; version, build number, signing, embedded dylibs
- `ThirdParty/*/README.md` — provenance for the gitignored vendored libraries

## Licensing

Licensing is `Packages/ManifoldCore/Sources/LicenseClient/`, a Swift port of Graviton-Releases
`shared/license.js`. Behaviour changes start in `license.js` and are ported here by hand, with
its tests, per Graviton-Releases `CLAUDE.md` § "Shared license client — decisions". Never change
the rules here alone. The trial is Manifold's own (`App/LicenseManager.swift`); the shared
client has none.

- Server and protocol: Graviton_Licenses `LICENSING_SYSTEM.md`
- Client behaviour: Graviton-Releases `shared/SHARED_README.md` § license.js

## When raising the minimum macOS

Release manifests carry `"minOS": {"mac-arm64": "<version>"}` (Graviton-Releases
`docs/DISTRIBUTION.md` § Minimum macOS). `upload-release.sh` takes it from `RELEASE_MIN_OS_MAC`
if set, otherwise from the built app's `LSMinimumSystemVersion`, and refuses the upload if the
two differ. `App/UpdateChecker.swift` ignores the key today, which is safe while the deployment
target stays at 15.0 (`project.yml`).

When the deployment target is next raised, add the same rule as Graviton-Releases
`shared/updater.js` in the same change:

- If `minOS["mac-arm64"]` is newer than `ProcessInfo.operatingSystemVersion`, don't offer the update.
- On a menu check, say "This update needs macOS N or later. … Your current version keeps
  working." (wording from `updater.js`). At launch, log only.
- An absent or unreadable value offers the update.
- Port the `minOS:` cases from Graviton-Releases `tests/updater.test.js`.

## Test environment

- Device-level audio measurement is **Audio Hijack + the OBS recorder instance only**. There is no
  hardware loopback on the Scarlett 18i20, and none will be set up. Never propose hardware
  loopback, a loopback driver, or capturing the interface. Details and each recorder's known limits:
  `docs/AV_SYNC_FINDINGS.md` §1.2.
- The recorder's audio source is re-picked by hand after every Manifold launch. Start Audio Hijack
  only after Manifold has connected: started earlier, it can quit or relaunch Manifold.
- OBS test profiles: `docs/OBS_TEST_PROFILES.md` says what each profile sends. Before an attended OBS
  step, name the profile and check it against its row; afterwards, compare OBS's log with the row.
  Never change a tested profile for an experiment: duplicate it and add a row first. Read OBS's
  settings files read-only, and never copy a URL, stream key or passphrase out of them.
- Displays on the Mac Studio. **LG**: a calibrated, HDR-capable UI/desktop display (SDR and HDR). Close to
  reference, but NOT a reference monitor and not used for grading. Use it for any HDR viewing and for
  by-eye checks, which are sanity checks, never reference judgements. **ASUS (PA147)**: Rec. 709 SDR only,
  uncalibrated. Use it only for pixel-value checks (the OS-mode byte comparisons, the γ1.961 double-apply
  check), never for judging colour or HDR. A plan or prediction that puts an HDR or by-eye check on the
  ASUS is wrong; move it to the LG. **True reference monitoring is over SDI to a reference monitor**; no
  desktop display is the reference.
- Test media under `/Volumes/DCCOLOR/TEST FLIP` may have had its colour metadata changed on purpose (Flip demos),
  so a file's name may not match its tags. The file's own tags are the truth; its name is only a hint. Report a
  name/tag mismatch as a finding, not a defect (e.g. `MXF NCLc Matrix/cs709-g24.mxf`, `docs/color-fixtures/README.md`).
  **Never modify, retag or rewrite files on that volume**: open them read-only, in place.
- Screenshots capture the Manifold window only, by its window ID (`screencapture -x -o -l <id>`, the id
  from `CGWindowListCopyWindowInfo` for the owner "Manifold"), never the whole desktop: other windows on
  this Mac hold private conversations and credentials. If the window cannot be found, take no screenshot.
  Delete a screenshot once what it shows is recorded in text.
- Never send ⌘Q, or any keystroke, to quit or control an app. A keystroke (`System Events … keystroke`,
  `key code`) goes to whatever app is in front, not to the process named in the script: a ⌘Q meant for
  Manifold quit VS Code mid-session (2026-10-19). Drive Manifold through accessibility clicks on named
  elements, never keystrokes. Close an open menu with `perform action "AXCancel"` on that menu, not
  Escape: a Quit event waits while a menu is open.
- **Launch a build only by executing its binary directly, so the driver holds its PID. Quit it only by
  that PID, through `scripts/manifold-proc.sh quit <pid>`.** The helper checks the PID is alive and is a
  build from this tree, then sends a Quit event to that process alone. Open files in a running build with
  `manifold-proc.sh open <pid> <file>`. Never address Manifold by name, path or bundle id: no `tell
  application "…" to quit`, no `open -a` / `open -b`, no `xctrace --launch`, no `pkill`/`killall` by
  name. Sent to a build that has already exited, a by-name or by-path Quit makes AppleScript launch the
  app, and Launch Services can resolve it to the installed `/Applications/Manifold.app`. That
  copy rewrites licence values in the real plist (2026-10-27, 2026-10-28; `docs/BUGS.md`, privacy P1).
- **Guard every run:** `manifold-proc.sh guard` before and after. If any process of
  `/Applications/Manifold.app` is running, stop and report it. Never quit it yourself.
- **Tell Robbie before launching any build**, unless he has started an attended step that launches it:
  a launched build takes focus, and his typing goes to it.

## Rules

- Never install, upgrade or uninstall anything system-wide: no brew, no global pip/npm, no changes to /usr/local,
  /opt/homebrew or PATH. Never modify another project's files or binaries (GradeShare, Flip, Index, _deps). Tools
  already present may be run, read-only; if a needed tool is missing, stop and ask.

- **Don't let builds and captures pile up.** Three rules, from the 2026-12-24 disk audit (370 GB):
  - **Builds:** only `.build-cc` (current), `.build-run` (Robbie's) and `.build-base` (a comparison build, overwritten
    each time). A soak candidate keeps its own folder only until its release ships.
  - **Raw exports and captures** go in a `raw.noindex` folder inside the task's folder. Delete that folder in the session
    that commits the results; keep the logs, scripts and scores.
  - **Anything worth keeping** (patches, reusable scripts, fixtures, cited logs) moves out of `_scratch` before the
    commit: to the repo, `~/Code/Manifold/fixtures/` or `~/Code/Manifold/Archive/`.
- `Profile` is the default build configuration and it has `DEBUG=1` — dev affordances are
  reachable by keystroke. Every build cut to date has been Profile. Since 1.0 the DMG is
  `Manifold-<version>-<build>.dmg` for every configuration, and the published signal that tells a
  tester build from a public one is the manifest's `"configuration"` key (`"Profile"` or
  `"Release"`): `release-mac.sh` passes it to the uploader as `RELEASE_CONFIGURATION` and checks it
  in the live manifest. Do not remove either. The run folder, the build products, the `[BUILD]` log
  line and Export Diagnostics keep the configuration (`docs/BUGS.md`, decided 2026-12-09).
- FFmpeg ships as shared dylibs, not static archives, for LGPL 2.1 §6. Preflight fails if
  a `.a` reappears in `ThirdParty/ffmpeg/lib`. Do not "optimize" this.
- The five dylib soname majors are stated in three places. Bumping the pin means changing
  all three.
- Never write a macOS defaults key without reading it first. `defaults write` REPLACES the
  value wholesale — for an array or a dictionary it does not merge — so writing one key
  destroys whatever was already under it. Read and stash the existing value before any
  write, restore it after. This rule exists because `streamBookmarks` was erased during
  LIVECLOCK verification and there was no way back: no snapshots, no Time Machine, no
  store-side backup. See the stream-bookmark durability item in `docs/BUGS.md`.
- Any command sequence that writes macOS defaults must stop at the first failure: chain with
  `&&` or run under `set -e`, never `;`. Every `defaults write` must be preceded, in the same
  sequence, by a read that succeeded. A `;` chain once let a write run after its input had
  failed to build, and it wrote an empty value (colour S5, 2026-10-13; the stash restored it).
- Manifold is server-agnostic. Implement the protocol standard, never a specific server's
  behaviour: no code path may branch on which server or vendor it is talking to. Where a
  server deviates from the standard, fall back to the pre-existing behaviour and log the
  deviation; never special-case it. Cloudflare is one test target, not the target: every
  streaming fix is verified against at least one non-Cloudflare server (local OBS SRT, NDI,
  or MediaMTX for WHIP/WHEP) before it is committed. Constants must not be tuned from a
  single server's traces.
- **File-identity check, standing.** Any change that touches `MetalVideoRenderer`, `PassthroughShader` or `ChromaFormat` must show
  that file playback is byte-identical to the build before it: `scripts/file-identity/make-fixtures.sh` once, then
  `scripts/file-identity/run.py capture <build-folder> <label>` for each build (one guarded launch, about 7 minutes; tell Robbie first)
  and `run.py compare <A> <B>`. It covers limited and full-range H.264 and HEVC, ProRes 422 and 4444 in MOV and MXF,
  and DNxHR HQX, DNxHR 444 and DNxHD 1080i in MXF, at Range Auto, Legal and Full, playback and scrub: raw export, PNG, v210,
  display readback and scope histograms. A change meant to alter file pictures states beforehand which captures should differ, and every other one must still match. Fixtures: `~/Code/Manifold/fixtures/file-identity/`.
- **Live-sync check, standing.** Any change to live audio, SDI audio or the card clock (`DeckLinkBridge`, `DeckLinkService`, `AudioTapBuffer`,
  `LiveAudioSink`, the NDI, HLS, SRT and WHEP audio paths, picture holds, Stage 1b/1c/2) must pass `scripts/live-sync/run.py` at
  25 and 59.94, all six sources, before it is committed: file, NDI, HLS, SRT, WHEP H.264 and WHEP HEVC, each with sound on SDI and
  on the computer. About 5 minutes a rate, one guarded launch per source; tell Robbie first. No sound on either output is a failure.
  A fix proved on files is not proved on live sources: `a8bb0b8` fixed file sync on SDI and silenced NDI there from 0.9.3 to 1.0.
  Limits: `scripts/live-sync/README.md`. Never widen one without the measurement that justifies it.
- **SRT and WHEP are never slower than 1.0** (Robbie, 2026-12-28): the time from the sender to the window, and from the sender to SDI, on the
  local server. `scripts/live-sync/run.py` measures both and fails a stream over 1.0's figures. It catches about 10 ms in the window and a frame
  on SDI. A change that could add less than that is compared with 1.0 over at least 12 connections a build. 1.0's figures change only if 1.0 is measured again.
- The renderer carries two sets of colour codes. **Source codes** (`source*Code`, what the source is)
  change only through `MetalVideoRenderer.setSourceColorSpace` (and a live teardown only through
  `SavedDisplayProviders.restore`, which clears it). They drive the Source line, an override's decode
  matrix and provenance. **Picture codes** (`picture*Code`, what the picture is) are the Interpretation
  LUT's stated output space while a LUT is loaded, otherwise the source codes. The LUT and its output
  space change only through `MetalVideoRenderer.setInterpretationLUT`, and only `resolvePictureCodes`
  (called by those two setters) writes the picture codes. The picture codes drive the layer colourspace,
  EDR, the scope headers and scope maths, the SDI tag, the v210 matrix, the export ICC, Reference's plan
  and the CIE scope. The one exception: a frame converted from P3-D65 or DCI-P3 to Rec.2020 primaries for SDI is
  encoded with the BT.2020 NCL matrix, to match its Rec.2020 signal (`OutputSignal.sdiMatrixCode`, S7 follow-up 1). With no LUT, or at Same as Source, the two sets are identical. Code that describes
  the picture reads picture codes; code that describes the source reads source codes
  (`docs/COLOR_MANAGEMENT_FINDINGS.md` §6.11, S6 D3, amended in L2). Nothing writes scope colour state
  directly: the scope models' `sourceMatrixCode`, `sourceTransferCode`, `sourcePrimariesCode` and
  `spaceReadout` are written only by `ScopeColorFeed`, from the renderer's picture codes (with no source,
  `WindowDeck.hasSource` false, from its cleared source codes, the header reading "no source"; L3; for a still, from
  `MetalVideoRenderer.stillScopeColor`, the file's own tags, which are neither source nor picture codes because a still
  never reaches the layer, `docs/STILLS_AND_AUDIO_ONLY_PLAN.md` §3.5). A new
  transport, a colorimetry override or a LUT reaches the scope headers by reaching the renderer.
  Per-transport scope writes are how the headers came to describe a previous source (2026-10-06).
- Chroma is native end to end. Manifold supports 4:2:0, 4:2:2 and 4:4:4 natively: every source is
  decoded at its own chroma resolution and carried unchanged to the renderer, scopes, window and
  export. Scrub and playback take the format from the same resolver, so their frames stay
  byte-identical. The decoder is asked for:
  - **Video range, the default:** 4:2:0 → `x420` (`420v` for an 8-bit file), 4:2:2 → `x422`,
    4:4:4 → `x444`. ProRes always takes these, however its range is flagged: it arrives as stored.
  - **Full range, only for H.264 or HEVC, file or SRT/WHEP stream, whose SPS says so** (the SPS's
    `video_full_range_flag`, not the container's flag): 4:2:0 → `xf20` (`420f` at 8-bit), 4:2:2 at any
    bit depth → `xf22`. VideoToolbox converts H.264 and HEVC to the range of the format requested, so
    the wrong range changes the levels. A fallback keeps the range (`xf20`, never `x420`).
  - The Range override never changes the format requested; it only changes the shader's expansion.
  - **Not done yet, open in `docs/BUGS.md`:** full-range 4:4:4 files and streams (still `x444`; they
    need `xf44`).

  Chroma is reduced only where an output requires
  it, once, at that output, with a proper filter. Today that is only the DeckLink output, which uses
  v210 (4:2:2). SDI itself carries 4:4:4; 4:4:4 SDI output is a roadmap idea. Where a Mac or path
  can't keep native chroma, the chain readout and a banner say so. Never silently. Audit and stages:
  `docs/COLOR_MANAGEMENT_FINDINGS.md` §6.10, Stage 3b (decided 2026-10-10).
- Never add Co-Authored-By or any AI authorship trailer to commit messages or PR descriptions.
