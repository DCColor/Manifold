# Manifold — data-handling audit (for the privacy policy)

**Audit:** 2026-10-18, read-only, at `106e1d6`. **Stage P1 decided and built:** 2026-10-19. P1 is
committed as `14e1ea5`; results are in `docs/BUGS.md`, *PRE-SHIP: privacy hardening*.
**Stage P2 (stream secrets) built and tested unattended:** 2026-10-23, on `9bedbe6`, committed `3c5526d`. The
real install has NOT been migrated: that is an attended step (`docs/BUGS.md`, same entry, *P2*).

This is the input to the privacy policy. **The policy may describe only behavior that has
shipped.** Each finding below is marked:
- **P1** — changed in stage P1;
- **P2** — changed in stage P2;
- **0.9.2** — Export/Import Settings and stills, shipped in 0.9.2;
- **later** — a decided later stage;
- **open** — no decision yet;
- no mark — unchanged and fine to describe as is.

Line references are to `106e1d6` unless they name P1 code.

---

## Decisions (Robbie, 2026-10-19)

Stage **P1**:
1. **License data.** Stop writing `license.email` and `license.machineId` to UserDefaults; keep
   them only in the Keychain `activationRecord`; the UI reads them from there. On the first launch
   after upgrade, delete the plist values ONLY after the record has been read back and matches. If
   the Keychain read fails, leave the plist values alone and log it. A licensed user must never be
   de-activated by this migration.
2. **Disk cache.** The license, updater, WHEP and HLS-playlist requests use a URLSession with no URL
   cache. Report separately what AVFoundation's HLS playback caches, without changing AVPlayer. On
   upgrade, delete `~/Library/Caches/com.graviton.manifold/Cache.db`.
3. **Logs.** Redact at the source and keep NSLog (diagnostics and the test harness depend on it):
   the ICE candidate pair's IPs, plain SRT stream ids (fix the bypass), and NDI source addresses.
   NDI source names may stay unless they embed a host or IP; say which.
4. **Diagnostics.** The redactor also strips IPv4/IPv6 addresses, `/Volumes/` and other absolute
   paths, and display serial numbers. Stop printing the serial. File names are redacted by default,
   with an "Include file names" checkbox (off by default).
5. **NDI discovery** starts only when the user opens the NDI source list or connects to an NDI
   source, not from the empty start screen. The list shows "Searching…" until sources appear.

**Later stages, not in P1:**
- audit item 2, stream secrets in `streamBookmarks` — **built as P2, 2026-10-23** (below);
- item 7, the licensing port to the shared client's rules — **done, 2026-10-28** (§8);
- item 8, shipping Release builds rather than Profile.

**Decided after the first P1 results (Robbie, 2026-10-19):**
1. Make the default URL cache memory-only at launch, so AVFoundation's HLS playback writes no
   `Cache.db`.
2. Move NDI under "Connect Stream…" into a submenu; discovery starts when the NDI submenu opens.
3. Turn off `manifold.captureLiveAudioWAV` in the real prefs.
4. Add a CLAUDE.md rule: no keystrokes to quit or control an app.

All four are done; results are in `docs/BUGS.md`.

**How P1 resolved the open points:**
- **NDI source names embed a host.** NDI names a source `MACHINE (Source)`, and MACHINE is the
  sending computer's host name (seen here as `MAC-STUDIO (E8 Bars)`). In logs the host is withheld
  and the stream name kept (`LogRedaction.ndiSourceName`).
- **"Other absolute paths"** means everything outside `/System`, `/Library`, `/usr`, `/bin`, `/sbin`,
  `/dev`, `/Applications` and `/opt`, which hold no user data and name the NDI runtime and DeckLink
  framework a report needs.
- **The disk cache** is removed at every launch, not only the first: it is idempotent, and it also
  catches the empty `Cache.db` AVFoundation creates (below).

**Stage P2 (brief from Robbie, 2026-10-23; built unattended the same night):** every stream secret
moves out of UserDefaults into the Keychain, by P1's pattern (copy, read back and compare, only then
remove; a failure leaves that bookmark's plist entry alone and is logged without the secret;
idempotent, resumable, safe on a machine that never had the secret). One Keychain service, one item
per bookmark keyed by its stable id; deleting a bookmark deletes its item, renaming keeps it.

**How P2 resolved the brief against this document and the code** (the document wins where they differ):
- **This document did not define P2** beyond "audit item 2". The brief's definition was used.
- **The service and item already existed.** Before P2, `tools.graviton.manifold.streams` held one SRT
  passphrase per bookmark UUID. P2 keeps that service and that account and widens the item: it now
  holds the bookmark's whole secret, `{"kind":"manifold.stream-secret","v":1,"url":…,"passphrase":…}`
  (`StreamSecret`, Packages/ManifoldCore/Sources/StreamBookmarkModel/StreamSecrets.swift). A value
  that is not that shape is read as a pre-P2 passphrase.
- **"The Stage D IDs."** Stage D's `storageID` is the color-override preset id
  (`StreamBookmark.colorOverride`), not a bookmark id. The stable per-bookmark id is
  `StreamBookmark.id` (a UUID), already the Keychain account. That is what P2 uses.
- **What is secret.** The whole URL, not a chosen part: a WHEP or HLS path can be the stream key, an
  SRT `streamid` can be one, a query can carry a token, the user part of a URL a password, and no
  rule can tell which path segment is the key. The plist keeps `address` (`scheme://host[:port]`,
  which the list shows and §2 already logs) and `secretRef` (the account). `urlString` is written
  empty, so an older build cannot dial a migrated entry at all, rather than dialing the bare host,
  which would be a different stream.
- **WHEP/WHIP bearer tokens:** none exist. Manifold sends no Authorization header (§5) and does not
  publish (no WHIP). **NDI:** nothing is saved; NDI sources are not bookmarks.
- **Diagnostics, bookmark export/import, "copy URL"** (each path checked; `docs/BUGS.md`, *P2*):
  the export carries no bookmark field, only the captured log (redacted) and a new count line; there was
  no bookmark export or import at P2 (since 0.9.2 there is: below), and no pasteboard write anywhere in `App/`.
- **The edit form no longer shows the URL on Edit.** Since the URL is in the Keychain, showing it
  means a Keychain read, and pressing the pencil must not do one (`StreamBookmarksSheet.swift`,
  `passphraseRemovalControl`: a read can raise an authorization prompt). The field starts blank,
  blank keeps the saved URL, and "Show saved URL" reads it on request. Chosen as the conservative
  option overnight; Robbie to confirm.

**Export/Import Settings (0.9.2; decided by Robbie, 2026-11-03; `docs/SETTINGS_EXPORT_PLAN.md` §7):**
- **A file of shortcuts only** is plain JSON. It holds shortcut bindings and the app version, build and export date. No stream
  address, passphrase or license data.
- **A file with streams** reverses "stream secrets never leave the Keychain" for one user action. It holds their names, URLs and SRT
  passphrases, encrypted (AES-GCM-256, key by PBKDF2-HMAC-SHA256, 1,000,000 iterations) with a password the user chooses, of at least 12
  characters. There is never a plaintext file with stream URLs or passphrases.
- **Readable without the password:** app version, export date, section names, counts, KDF parameters and salt. No name, host or URL.
- **The file can be attacked offline,** without limit, wherever it ends up, so it is only as strong as its password. That is the reason
  for the minimum length, the iteration count and the warning at export. Nobody can recover a lost password.
- **Manifold never sends the file anywhere, and never stores the password.** Decrypted values exist in memory only between the open and
  the Keychain write. Import is add-only and saves to the Keychain as a new stream is saved.
- **Opening a file is not importing it.** A double-click, Open With or a drop on a player window only reads the file and shows the
  preview, after the password for an encrypted file. Nothing is written until the user clicks Import (run 2026-11-04,
  `SETTINGS_EXPORT_PLAN.md` §8). The file does not join Manifold's recent files.
- **Automatic backups** (§1) hold shortcut bindings only, never a secret, so nothing with stream data is written without the user
  choosing a place for it.
- **Diagnostics never include an export or a backup.** `DiagnosticsExport.swift` names neither, lists no directory and reads no file, and
  only the settings UI reaches the backups (`DiagnosticsBoundaryTests`).
- **Logs:** `[SETTINGS]` lines carry counts and positions only: no name, host, URL, path or password.

The note above that there was no bookmark export or import was true at P2 and until this feature.

---

## 1. Local storage

**Bundle ID:** `com.graviton.manifold` (`project.yml:331`). The app is **not sandboxed**: the only
entitlement is `com.apple.security.cs.disable-library-validation` (`App/Manifold.entitlements:49`).

### UserDefaults — `~/Library/Preferences/com.graviton.manifold.plist` (unencrypted)

| Key | Holds | Status |
|---|---|---|
| `license.email` | The licensee's full email (0.8.4 `LicenseManager.swift:783`) | **P1**: no longer written; removed once the Keychain record reads back equal (`LicenseRecordSync.swift`) |
| `license.machineId` | Random UUID sent to the license server (0.8.4 `:610`, `:660-661`) | **P1**: as above |
| `license.activated`, `license.validated`, `license.type` | License state flags and type | **License client port**: no longer written or read; left in place (0.8.4 does not need them) |
| `streamBookmarks` | Saved streams: `id`, `name`, `type`, `audioOffsetMs`, `colorOverride`, and since P2 `address` (`scheme://host[:port]`) and `secretRef` (the Keychain account), with `urlString` empty (`StreamBookmark.swift`). Before P2 `urlString` held the whole URL but the passphrase, and a WHEP/HLS path or SRT `streamid` can be the stream key | **P2**: the URL and passphrase are in the Keychain; existing entries move at launch, each only after its item reads back equal |
| `recentLUTs` | Up to 10 entries: absolute `.cube` path, plain bookmark, output space (`InterpretationLUT.swift:286`, `:300`) | unchanged |
| `exportFolderBookmark` | Security-scoped bookmark to the chosen export folder (`Preferences.swift:195`, `:204`) | unchanged |
| `displayCalibrations` | Keyed by display vendor-model-**serial**, with the display name (`DisplayCalibrationStore.swift:35`, `:53`) | unchanged (P1 stopped *logging* the serial) |

About 70 other keys hold UI preferences only. AppKit adds `NSWindow Frame …` keys, one per build.

### Keychain — login keychain, generic passwords

- Every item is `kSecAttrAccessibleAfterFirstUnlock` (`KeychainStore.swift:172`) and never
  synchronizable, so nothing goes to iCloud.
- **Service `tools.graviton.manifold.license`:**
  - `storedLicenseKey`: the signed `MNFL-…` key.
  - `activationRecord`: JSON. **P1:** the only home of the email and the machine id. **Since the
    license client port** it holds every field the client writes (`licenseActivated`,
    `licenseMachineId`, `licenseMachineIdSource`, `licenseLastValidatedAt`, the pending fields, …)
    beside the five 0.8.4 reads (`activated, validated, email, type, machineId`, and `v`, now 2),
    which mirror them (`LicenseRecordStore.swift`). The machine id is written before every
    activation request and never cleared; deactivation clears the email and type and keeps the id,
    so re-activating reuses the machine slot. A record that cannot be read is never overwritten.
  - `trial.firstLaunch`, `trial.lastSeen`, `trial.voided`: these deliberately outlive the app
    (`LicenseManager.swift:88-89`).
- **Service `tools.graviton.manifold.streams`:** one item per bookmark UUID. **P2:** the item holds
  the bookmark's full URL and SRT passphrase (`StreamSecret`); before P2 it held the passphrase only,
  and only for bookmarks that had one. The list and the migration of an already-migrated list read no
  item; an item is read to connect, to show the saved URL in the edit form, and to save an edit.

### Files and caches

- **The app writes nothing else to Application Support, Caches or tmp.** There is no thumbnail or
  waveform cache, and no WebKit. **Settings backups (0.9.2):** the last 10 shortcut backups, in
  `~/Library/Application Support/com.graviton.manifold/Settings Backups/`, written only when the user imports. Shortcut
  bindings only.
- **Markers (2026-11-15, docs/MARKERS_PLAN.md §5):** `~/Library/Application Support/com.graviton.manifold/Markers/`,
  one JSON file per media file, named by a SHA-256 of the file's size and first and last 4 MB (`FileFingerprint`). Holds
  the markers (names, notes, keywords: the user's content), the per-file start timecode override, and the media file's
  last path and a bookmark to it. Never in UserDefaults, never in Settings Transfer, never next to or inside the media.
  Removed when a file's last marker is deleted. Stays after uninstall until deleted.
  **Settings ▸ Files ▸ Markers** (2026-11-15): "Remember markers between sessions" (default on); off, nothing is read
  from or written to this folder or the thumbnail cache, and markers last only while the file is open. Turning it off
  deletes nothing; "Delete All Stored Markers…" (with a confirmation) removes this folder and the thumbnail cache.
- **Marker thumbnails (2026-11-15, docs/MARKERS_PLAN.md §4.4):** `~/Library/Caches/com.graviton.manifold/MarkerThumbnails/
  v<version>/<fingerprint>/<frame>.jpg`: a small JPEG (108 px high) of each marker's frame, i.e. pictures from the
  user's media. A cache: removed with its marker, the folder with a file's last marker; older versions' folders are
  purged at launch; macOS may purge it. Not written while "Remember markers between sessions" is off. Never logged.
- **Audio stats (2026-12-04, docs/AUDIO_STATS_PLAN.md §7):** `~/Library/Caches/com.graviton.manifold/AudioStats/
  v<version>/<fingerprint>.json`, keyed by the same `FileFingerprint` as markers. Holds numbers only: each channel's peak,
  mean square and sample count, the codec identifier, the reader used and the scan's date. No file name, path or
  bookmark. Written only for a scan the user started and that finished; older versions' folders are purged at launch;
  macOS may purge it. Independent of the marker settings (decided 2026-12-04). The scan's log line carries counts,
  route, seconds and outcome, never a name, path or fingerprint.
- **`~/Library/Caches/com.graviton.manifold/Cache.db` (+ `-wal`, `-shm`, `fsCachedData`)** was the
  `URLSession.shared` disk cache.
  - At the audit it held:
    - the license server's `/activate` and `/validate` replies (the activate reply likely carries
      the email);
    - the update manifest;
    - WHEP request URLs, whose paths are stream keys.
  - **P1:** the app's own requests use `PrivateURLSession` (ephemeral, `urlCache = nil`), and these
    files are removed at every launch.
  - AVFoundation's HLS loader runs in-process and opens the default URL cache. It had created an
    **empty** `Cache.db` (0 responses). **P1 (decided 2026-10-19):** the default cache is memory-only
    from launch. Measured: 40 s of HLS, no `Cache.db`.
- **`~/Library/HTTPStorages/com.graviton.manifold/`** is CFNetwork's cookie, HSTS and Alt-Svc store.
  - After P1 the app's own requests no longer add to it.
  - HLS playback (AVFoundation) wrote one `alt_services` row; there were no cookies.
- **Saved Application State** may be created by macOS (window restoration).
- **Recent documents** are opened files only, kept by macOS in
  `…/com.apple.sharedfilelist/…ApplicationRecentDocuments/com.graviton.manifold.sfl*`
  (`RecentFiles.swift:76`).

### Exports (user-initiated)

| What | Where |
|---|---|
| Frame still PNG (pixels, ICC, optional DPI) | The export folder, else `~/Desktop`, with no panel (`MetalVideoRenderer.swift:4186-4196`) |
| Diagnostics `.txt` | Save panel (`DiagnosticsExport.swift:976-986`) |
| Sync clip `.mov` | Save panel |
| Settings file `.manifoldsettings` (0.9.2): plain JSON for shortcuts only, encrypted if it holds streams | Save panel |
| v210/rgba16f dump next to each still; live and NDI WAV captures to `~/Desktop` | **Debug builds only — which every Profile build is** (item 8, later) |

---

## 2. Logging

- **The app uses no `os_log` or `Logger`.**
  - It has about 556 `NSLog` calls (to stderr and the unified log) and about 208 `print` calls
    (stdout only).
  - No log files are written. `LogTap` keeps stdout/stderr in memory only (128 KiB head + 3,968 KiB
    tail) for the diagnostics export.
- **Measured 2026-10-19:** in the unified log every Manifold NSLog line is stored as
  `(Foundation) <private>`, so the message text is not persisted unless private-data logging is
  enabled on the Mac. It still reaches stderr and a diagnostics export.
- **Redacted at the source in P1:**
  - the WHEP selected ICE pair (both addresses);
  - SRT stream ids: a plain id is withheld whole, and of an `#!::` id only `m` and `t` are kept;
  - NDI discovery listing: no addresses, host withheld;
  - NDI connect lines: host withheld;
  - libdatachannel's log callback: IPs.

  All of these go through `PrivacyRedaction.LogRedaction`.
- **P2:** the stream-secrets migration logs counts, and a kept entry by its position in the list
  ("entry 3 of 7: … left in the preferences plist"), never its URL, host or name.
- **Markers (2026-11-15):** logged only through `MarkerLog` (Packages/ManifoldCore/Sources/Markers), whose functions
  take numbers: counts, durations and fixed words. No marker name, note, keyword, file name or path reaches the log, so
  none reaches a diagnostics export (`MarkerFilesTests.testLogLinesHoldNoUserText`).
- **Embedded chapters (2026-11-17, `docs/CHAPTER_MARKERS_PLAN.md` Stage 2):** a file's chapter titles are its content,
  often a client's. They are read from the file on every open and shown, never stored in `Markers/` and never logged.
  The log gets counts only, through `MarkerLog`: `[MARKERS] chapters n=… dropped-past-end=… dropped-before-start=…
  unreadable=… reader=libav read=…ms`, `[MARKERS] chapters: file unreadable by libav`, and `[MARKERS] convert chapters
  added=… identical=… occupied=… already-converted=…` (`ChapterMappingTests.testChaptersLogLineHoldsNoTitle`, a sentinel
  test). Nothing new is stored by this stage, so no §1 row: a converted chapter is an ordinary marker (§1's Markers row).
  `Marker.embeddedID` is new and optional; it stays empty until Stage 3 converts Premiere XMP markers, whose
  `marker_guid` it will hold.
- **Premiere XMP markers (2026-11-17, `docs/CHAPTER_MARKERS_PLAN.md` Stage 3, §16):** a file's XMP marker names,
  comments and GUIDs are its content. They are read from the file on every open (Chapter and Comment types only) and
  shown, never stored in `Markers/` unless the user converts one, and never logged. The log gets counts and fixed words
  only, through `MarkerLog.xmp`: `[MARKERS] xmp status=… where=… bytes=… tracks=… chapter=… comment=… unreadable=…
  skipped=… segmentation=… weblink=… flvcuepoint=… cue=… index=… other=… read=…ms`. The file's own type strings are
  bucketed into those fixed words, never printed (`XMPMarkersTests.testXMPLogLineHoldsCountsOnly`, a sentinel test). The
  chapters line gains `chapter=`, `comment=` and `duplicates=` counts. A converted XMP marker is an ordinary marker
  (§1's Markers row): its notes hold the XMP comment, and `Marker.embeddedID` holds the marker's GUID (D-C14), so a
  second Convert skips it. That is a file-supplied identifier stored in the marker document, alongside the name and
  notes the same row already covers.
- **Start timecode from file metadata (2026-11-18, `docs/CHAPTER_MARKERS_PLAN.md` Stage 4, §17):** a file with no `tmcd`
  track and no container timecode has its QuickTime user-data and XMP start timecode read on open (box headers and two
  small payloads). The timecode itself is never logged. One line, the source kind and counts only, when either was
  present: `[TIMECODE] start source=… user-data=0|1 xmp=0|1 unreadable=…`
  (`StartTimecodeTests.testTheLogLineHoldsTheSourceKindAndCountsOnly`). Nothing new is stored: the marker document's
  existing `startTimecodeSeen` (§1's Markers row) now also holds a user-data or XMP start, and `startOverride` can hold
  one that replaces it.
- **Still logged in full (not in P1's list):**
  - the SRT host and port (`SRTClient.swift:490`, `SRTSession.m:580`);
  - the WHEP endpoint host (path withheld);
  - the HLS host;
  - opened file names.

  The diagnostics redactor removes them from an export.

---

## 3. File access

- **Reads:**
  - media is fully decoded for playback (AVFoundation, libav);
  - MXF, timecode and `stsd` are parsed from headers only;
  - embedded creator, author and software metadata is read into memory only;
  - **a still's metadata (0.9.2)** is read into memory only, by ImageIO, when the still opens (`StillImageReader.swift`). Manifold uses
    its pixel size, orientation, color profile name, bit depth and HDR details, and one date: EXIF `DateTimeOriginal`, else TIFF
    `DateTime`, shown as the Inspector's Capture Date. ImageIO's answer can also hold GPS, camera serial and owner tags; nothing reads,
    shows or logs them. Nothing from a still's metadata is stored: it lasts while the still is open, and only the file's path joins
    Recent Files, as for any file. The one log line (`[STILL]`, `FrameEngine.swift`) holds the file name, format, dimensions, HDR type and
    headroom, and no EXIF value. Export Diagnostics reads no still metadata: it carries that captured line, with the file name removed
    unless the user includes file names.
- **Nothing is ever written to a media file or a sidecar.** FFmpeg is built with no muxers and the
  `file` protocol only.
- **"Edit in Flip"** (`ContentView.swift:3146-3181`) calls
  `NSWorkspace.open([url], withApplicationAt:)` for bundle `tools.graviton.flip`. It passes the file
  URL only, with no URL scheme, Apple Events, pasteboard or network.

---

## 4. Network — Graviton services

| Request | Endpoint | Details | When |
|---|---|---|---|
| Update check | GET `https://releases.graviton.tools/manifold/manifest` | No body | Every launch, and from the menu. No opt-out (`UpdateChecker.swift:17`) |
| Activate | POST `https://license.graviton.tools/manifold/activate` | `{"key","machineId","version","platform":"darwin"}`, 15 s | When a key is entered; **every launch** while an offline activation is pending |
| Validate | POST `…/manifold/validate` | `{"key","version"}`, 8 s | At most every 7 days from the last success; every launch while locked |

- Every request carries the default User-Agent (app, build, CFNetwork and Darwin versions) and the
  user's IP address.
- The updater is custom: no Sparkle, so no system-profile reporting.

---

## 5. Network — live streams

- **No listening sockets.** Every connection is outbound, to an address the user supplies.
- **NDI:**
  - The runtime is the user's own install (dlopen `/usr/local/lib/libndi.dylib`), loaded with the
    v6.3 SDK headers.
  - Receive only: no sender, tally, metadata or advertising.
  - Receiver name NULL, so the runtime names it after the app.
  - **P1:** discovery starts only when an "NDI" submenu opens (in the toolbar menu and in the empty
    state's "Connect Stream…"), or on connect. Measured: no `libndi` mapped and 0 UDP sockets for
    30 s at launch, with or without a file open. Opening "Connect Stream…" alone loads nothing.
    If the submenu cannot be watched (a future macOS), discovery falls back to starting when
    "Connect Stream…" opens, and logs a FALLBACK line (`NDIMenuOpenWatcher`).
  - Opening Settings loads and initializes the runtime (no discovery).
- **SRT:** caller only (`SRTSession.m:702-705`); no listener or rendezvous.
- **WHEP:**
  - libdatachannel 0.24.5 (libjuice, libsrtp2, usrsctp, Mbed TLS 3.6.7).
  - **No STUN/TURN** (`WHEPClient.swift:186`).
  - The endpoint is always supplied by the user.
  - Requests: POST and DELETE, no Authorization header.
  - The offer carries the Mac's local host candidates (LAN IPs) to that server, with no mDNS
    obfuscation (**open**).
- **HLS:** AVFoundation playback plus one playlist GET (P1: `PrivateURLSession`).
- **Info.plist:** `NSLocalNetworkUsageDescription` only. There is no `NSBonjourServices` (**open**).

---

## 6. DeckLink

- Local hardware output only, through the Desktop Video driver's
  `/Library/Frameworks/DeckLinkAPI.framework`.
- No network calls from the app side.

---

## 7. Third-party code

- **Linked or loaded:**
  - FFmpeg n8.1.1 (shared dylibs, `--disable-network`);
  - libsrt 1.5.6;
  - libdatachannel 0.24.5 and its dependencies;
  - Mbed TLS 3.6.7;
  - NDI runtime (user-installed);
  - DeckLink SDK 16.0 dispatch.
- **No remote Swift packages.**
- **None of:** Sentry, Crashlytics, Firebase, MetricKit, TelemetryDeck, Amplitude, Mixpanel,
  PLCrashReporter, Bugsnag, AppCenter, PostHog, Datadog, Sparkle. `MANIFOLD_TELEMETRY` means local
  log lines only.
- **Closed source, not verifiable here:** the NDI runtime and the Desktop Video driver.

---

## 8. Licensing compared with the shared client (item 7)

**Done: Manifold runs a port of the shared client** (`Packages/ManifoldCore/Sources/LicenseClient`,
2026-10-28), so every rule below is the shared client's. Its tests are the port of
Graviton-Releases `tests/license.test.js`. The column on the right is what 0.8.4 did, and what
installed copies do until they update.

| Rule | Shared client (Manifold since the port) | 0.8.4 |
|---|---|---|
| Validation interval | At most every 7 days from the last success | Every launch |
| No offline lockout | Yes | Yes |
| Lock only on `revoked` (and a signed expiry, offline) | Yes; persisted; offline while locked stays locked | `revoked` or `invalid_key`; not persisted (the next launch reset it from the signature); signed expiry never checked |
| Offline activation | Pending, retried every launch, locks on `max_machines` | Rejected; no pending state |
| Deactivation local only | Yes; keeps the machine id | Yes; deleted the record (and, in P1 builds before the D7 fix, could delete it when the id had not been read) |
| Machine id | Existing installs keep their stored UUID; new installs SHA-256 of IOPlatformUUID, 32 hex | Random UUID |
| Request bodies | `version` on both; `platform: darwin` on activate; no machine id on validate | `{key, machineId}` on both |
| Messages | The shared client's, with the worker's real machine counts | Own wording; "maximum of 4" hardcoded |
| Diagnostics | Presence only for key, email and record | Masked email and a key fingerprint |

---

## 9. After uninstall

| Remains | Path |
|---|---|
| Preferences | `~/Library/Preferences/com.graviton.manifold.plist` (`defaults delete com.graviton.manifold`) |
| Caches | `~/Library/Caches/com.graviton.manifold/`, `~/Library/HTTPStorages/com.graviton.manifold/` |
| Window state | `~/Library/Saved Application State/com.graviton.manifold.savedState/` |
| Keychain | Services `tools.graviton.manifold.license` (key, record, **trial clock**) and `tools.graviton.manifold.streams` (since P2, every saved stream's URL and passphrase) |
| Recent files | `…/ApplicationRecentDocuments/com.graviton.manifold.sfl*` |
| Settings backups (0.9.2) | `~/Library/Application Support/com.graviton.manifold/Settings Backups/` |
| The user's exports | Export folder, Desktop, wherever diagnostics were saved |
| Machine registration | On the license server |

---

## Plain-language summary (true once P1 ships; bracketed parts need the named stage)

> **Manifold does not collect analytics, usage data or crash reports, and contains no third-party
> tracking or advertising code.**
>
> **What Manifold sends to Graviton.** When it starts, and when you choose Check for Updates,
> Manifold downloads a small version file from releases.graviton.tools. When you activate a license,
> Manifold sends your license key and a machine identifier to license.graviton.tools. After that,
> Manifold checks the license with that server at most once every 7 days, or at each launch while an
> activation is still waiting to reach the server or the license is locked. These requests
> reveal your IP address and app version to Graviton's servers, as any web request does. Your
> license email is stored only in your macOS Keychain.
>
> **Your media.** Manifold opens media files only to play and inspect them. It never modifies,
> uploads or copies them. "Edit in Flip" asks macOS to open the current file in Flip; nothing else
> is sent.
>
> **Live streams.** Manifold connects only to stream addresses you enter, or NDI sources on your
> local network. It never accepts incoming connections, and it does not announce itself as a source.
> It looks for NDI sources only when you open the NDI source list or connect to one. For WebRTC
> (WHEP) streams it uses no third-party STUN or TURN server. The server you connect to sees your IP
> address and, for WHEP, your Mac's local network addresses. The NDI runtime and Blackmagic's driver
> are third-party software with their own terms.
>
> **What stays on your Mac.** Settings, saved streams, recent files and recent LUTs are stored on
> your Mac. Saved stream addresses, stream keys and stream passwords, and your license, are kept in
> the macOS Keychain; Manifold's preferences file keeps only each saved stream's name and server name
> [true once P2 ships]. Manifold's own network responses are not cached to disk.
> [Shipped in 0.9.2:] If you export saved streams, their addresses and passwords are written to a
> file encrypted with a password you choose. Anyone with that file and that password can read them.
> Manifold can't recover the password. When an import changes your shortcuts, Manifold keeps a backup
> of them first, on your Mac; it never holds a stream address or password. Exports and backups are never
> sent anywhere, and are not part of a diagnostics report.
> Diagnostics reports are created only when you choose Export Diagnostics, saved where you choose,
> and never sent automatically. Network addresses, folder paths, machine names and display serial
> numbers are removed, and file names unless you include them. Your trial start date is kept in the
> Keychain and remains after you delete the app.
>
> **Removing your data.** Delete the app. Then remove
> `~/Library/Preferences/com.graviton.manifold.plist`, `~/Library/Caches/com.graviton.manifold`,
> `~/Library/HTTPStorages/com.graviton.manifold`, `~/Library/Application Support/com.graviton.manifold`
> [shipped in 0.9.2], and the Keychain items named `tools.graviton.manifold`. Settings files you exported
> stay where you saved them. To free a license seat, contact support.

## Open questions

1. CFNetwork still records an HTTP/3 Alt-Svc host in `~/Library/HTTPStorages/com.graviton.manifold`
   during HLS playback (one row, no cookies). Accept it, or clear the folder at launch?
2. Which build ships publicly (item 8). Profile builds carry the debug-only file writes above.
3. What the NDI runtime itself sends (Vizrt's documentation).
4. `NSBonjourServices` (e.g. `_ndi._tcp`) for NDI discovery on macOS 15+.
5. ~~The hardware-UUID machine id (item 7) will differ from every existing id: does the server need a
   migration path?~~ **Resolved: no.** Existing installs keep their stored UUID; only new installs
   derive the id from the hardware UUID (`LicenseRecord/LicenseRecordStore.swift:20-22`, `:137-142`).
6. ~~The shared client's trial rules.~~ **Resolved: it has none.** Trials are not in the shared
   client (Graviton-Releases `shared/SHARED_README.md:198`). Manifold's trial is its own: 7 days,
   Keychain-backed, voided by a clock rollback, and applied only while the client says unlicensed
   (`App/LicenseManager.swift:16-18`, `:56-57`).
7. What the license server logs, and for how long.
