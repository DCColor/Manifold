// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Absolute path to the vendored static libav headers (ThirdParty/ffmpeg/include),
// derived from this manifest's location so it's robust regardless of the build's
// working directory (SwiftPM CLI or Xcode/DerivedData). Package.swift lives at
// <repo>/Packages/ManifoldCore/Package.swift, so three levels up is the repo root.
let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // Packages/ManifoldCore
    .deletingLastPathComponent()   // Packages
    .deletingLastPathComponent()   // <repo root>
let ffmpegInclude = repoRoot.appendingPathComponent("ThirdParty/ffmpeg/include").path
// The vendored SHARED libav (LGPL §6), for the one test target that decodes real MXF (`LibavFrameRequestTests`). The app
// links these through project.yml; no library target here links them.
let ffmpegLib = repoRoot.appendingPathComponent("ThirdParty/ffmpeg/lib").path

let package = Package(
    name: "ManifoldCore",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ManifoldCore", targets: ["ManifoldCore"]),
        // Linked by the APP target directly (project.yml), for App/WebRTC's bridge and
        // depacketizer. ManifoldCore does not use it.
        .library(name: "RTCPWire", targets: ["RTCPWire"]),
        .library(name: "DisplayProviders", targets: ["DisplayProviders"]),
        // Linked by the APP target directly (project.yml), for the saved-stream store and sheet.
        .library(name: "StreamBookmarkModel", targets: ["StreamBookmarkModel"]),
        // Linked by the APP target directly (project.yml), for every live transport's colorimetry,
        // the override picker and the renderer's provenance tier.
        .library(name: "ColorimetryModel", targets: ["ColorimetryModel"]),
        // Linked by the APP target directly (project.yml), for SRT's and WHEP's declared colour.
        .library(name: "SPSColor", targets: ["SPSColor"]),
        // ManifoldCore uses it (the file chroma resolver, §6.10 Stage 3b S2); a product so the tests
        // and anything else can name it.
        .library(name: "FileChroma", targets: ["FileChroma"]),
        // ManifoldCore uses it (the no-decoder banner, docs/J2K_IMF_DCP_AUDIT.md Stage 0); a product so the tests can name it.
        .library(name: "CodecSupport", targets: ["CodecSupport"]),
        // ManifoldCore uses it (a file's scan and field order, interlaced I1); a product so the tests can name it.
        .library(name: "FileScan", targets: ["FileScan"]),
        // Linked by the APP target directly (project.yml), for App/SRT's audio decoder.
        .library(name: "AACFraming", targets: ["AACFraming"]),
        // Linked by the APP target directly (project.yml), for calibration mode's sheet, the flash
        // detector in the renderer, and the bundled sync clips. ManifoldCore uses it too (the beep tap).
        .library(name: "SyncCalibration", targets: ["SyncCalibration"]),
        // The `.cube` LUT parser and its CPU reference evaluator (colour S6, L0). Linked by the APP target from L1.
        .library(name: "LUTCube", targets: ["LUTCube"]),
        // Linked by the APP target directly (project.yml), for the transport bar's scrubber.
        .library(name: "PlayheadSlider", targets: ["PlayheadSlider"]),
        // ManifoldCore uses it (frame-stepping on the AVFoundation path); a product so the tests can name it.
        .library(name: "FrameGrid", targets: ["FrameGrid"]),
        // ManifoldCore uses it (the picture-freeze watchdog's decision and counts); a product so the tests can name it.
        .library(name: "RendererWatchdog", targets: ["RendererWatchdog"]),
        // ManifoldCore uses it (the file audio reader's output layout); a product so the tests can name it.
        .library(name: "AudioOutputLayout", targets: ["AudioOutputLayout"]),
        // Linked by the APP target directly (project.yml), for the renderer's paused-picture rules.
        .library(name: "FrameQueuePolicy", targets: ["FrameQueuePolicy"]),
        // Linked by the APP target directly (project.yml): the DeckLink output pacer's rate and its interval statistics
        // (docs/DISPLAY_LINK_PER_WINDOW_PLAN.md §4.4).
        .library(name: "OutputPacing", targets: ["OutputPacing"]),
        // Linked by the APP target directly (project.yml): what a refused DeckLink output start says (docs/BUGS.md).
        .library(name: "DeckLinkRefusal", targets: ["DeckLinkRefusal"]),
        .library(name: "FrameShareFormat", targets: ["FrameShareFormat"]),
        // SMPTE frame-count ↔ label arithmetic (TimecodeReader's, moved 2026-11-15) and markers on files
        // (docs/MARKERS_PLAN.md). Leaf targets so `swift test` reaches them; Markers is linked by the APP target.
        .library(name: "SMPTETimecode", targets: ["SMPTETimecode"]),
        .library(name: "Markers", targets: ["Markers"]),
        // A file's embedded chapters through the vendored libav (docs/CHAPTER_MARKERS_PLAN.md §2.5). Not linked by the app yet
        // (Stage 1: reader, mapping and tests only).
        .library(name: "ChapterRead", targets: ["ChapterRead"]),
        // Audio stats in the Inspector (docs/AUDIO_STATS_PLAN.md). Linked by the APP target.
        .library(name: "AudioStats", targets: ["AudioStats"]),
        .library(name: "AudioStatsRead", targets: ["AudioStatsRead"]),
        // One exact frame of an AVFoundation file, for marker thumbnails (docs/MARKERS_PLAN.md §4.4). Linked by the APP target.
        .library(name: "FrameGrab", targets: ["FrameGrab"]),
        // Linked by the APP target directly (project.yml): every shortcut's default, the user's overrides, and the one
        // key dispatcher (docs/SHORTCUTS_AUDIT.md §4.4).
        .library(name: "ShortcutRegistry", targets: ["ShortcutRegistry"]),
        // Linked by the APP target directly (project.yml): the settings file and its backups
        // (docs/SETTINGS_EXPORT_PLAN.md).
        .library(name: "SettingsTransfer", targets: ["SettingsTransfer"]),
        // Linked by the APP target directly (project.yml): log and diagnostics redaction (privacy P1).
        .library(name: "PrivacyRedaction", targets: ["PrivacyRedaction"]),
        // Linked by the APP target directly (project.yml): the NDI source list's order and change test (the
        // NDI flyout jitter, 2026-10-29).
        .library(name: "SourceListOrder", targets: ["SourceListOrder"]),
        .library(name: "LiveConnectionWatch", targets: ["LiveConnectionWatch"]),
        // Linked by the APP target directly (project.yml) and used by ManifoldCore: a file's picture orientation (the
        // display matrix reduced to one of eight) and the player window's size solve (docs/BUGS.md, iPhone clips, 2026-10-29).
        .library(name: "PictureGeometry", targets: ["PictureGeometry"]),
        // Linked by the APP target directly (project.yml) and used by ManifoldCore: Broadcast Wave chunks and the words
        // for an audio-only file (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §5.2).
        .library(name: "AudioFileInfo", targets: ["AudioFileInfo"]),
        // ManifoldCore uses it (opening a still); a product because the Inspector reads its words too.
        .library(name: "StillImageInfo", targets: ["StillImageInfo"]),
        // Linked by the APP target directly (project.yml): the Keychain activation record and the
        // one-way move of the licence email and machine id out of the preferences plist (privacy P1).
        .library(name: "LicenseRecord", targets: ["LicenseRecord"]),
        // Linked by the APP target directly (project.yml): the Graviton license client, ported from
        // Graviton-Releases shared/license.js (Ed25519 keys, /activate and /validate, the hardware ID).
        .library(name: "LicenseClient", targets: ["LicenseClient"]),
        // Re-exported by ManifoldCore (LiveDiagnosticsReexport.swift): the two live-diagnostics launch switches.
        .library(name: "LiveDiagnostics", targets: ["LiveDiagnostics"])
    ],
    targets: [
        // Clang module exposing the vendored static libav headers to Swift. Only
        // the interface — the static archives are linked into the app binary
        // (see project.yml). The -I makes <libavcodec/...> etc. resolve when this
        // module is compiled.
        .target(
            name: "CFFmpeg",
            path: "Sources/CFFmpeg",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I", ffmpegInclude])
            ]
        ),
        // Pure numeric scope trace-build (histogram → RGBA). Compiled -O EVEN IN DEBUG: the
        // hot loops are ~100× slower under -Onone (a Debug-build artifact), which lagged the
        // scopes during development. The -O here (appended after SwiftPM's per-config flags,
        // so it wins) keeps them fast in Debug; Release is unaffected (already -O). Re-exported
        // by ManifoldCore below so `import ManifoldCore` exposes `ScopeTrace`.
        .target(
            name: "ScopeCompute",
            path: "Sources/ScopeCompute",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        // The trace builds' alpha and the graticule pixel grid (docs/SCOPES_095_PLAN.md §2.4). ScopeCompute is a leaf
        // with no dependencies, so `swift test` reaches it directly. Public API only (no @testable): the target is -O.
        .testTarget(
            name: "ScopeComputeTests",
            dependencies: ["ScopeCompute"],
            path: "Tests/ScopeComputeTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The polyphase ASRC (docs/AUDIO_RESAMPLER_DESIGN.md §3.6). Pure arithmetic over arrays
        // plus Accelerate — no media types, no libav, no app state.
        //
        // ⚠️ ITS OWN TARGET, NOT A FILE IN ManifoldCore, AND THE REASON IS TESTABILITY RATHER THAN
        // TIDINESS. A test bundle LINKS the targets it depends on, and ManifoldCore resolves libav
        // symbols that are linked into the app binary by project.yml, not by this package — so a
        // test target depending on ManifoldCore cannot link here. Depending on a leaf target with
        // no dependencies is what makes `swift test` work at all. Same shape as ScopeCompute
        // above, and same -O for the same reason: the hot loop is ~100x slower under -Onone, which
        // would make the CPU figures meaningless and the test run glacial.
        //
        // Step 1 built this offline. Step 3 puts it in the live path, through LiveAudioResample
        // below — never directly from ManifoldCore.
        .target(
            name: "AudioResample",
            path: "Sources/AudioResample",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        .testTarget(
            name: "AudioResampleTests",
            dependencies: ["AudioResample"],
            path: "Tests/AudioResampleTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        // The ASRC at the live-audio seam (docs/AUDIO_RESAMPLER_DESIGN.md §7 step 3): CMSampleBuffer
        // in, CMSampleBuffers out on a contiguous output axis. `FrameEngine.LiveAudioSink` is its
        // only caller.
        //
        // ⚠️ A LEAF TARGET FOR THE SAME LINKING REASON AS AudioResample. The axis arithmetic this
        // holds — anchor, group-delay compensation, format reset, drain, hole/overlap — is the
        // highest-risk part of the design (§4.1), and it can only be tested by `swift test` if it
        // does not live in ManifoldCore. CoreMedia and Accelerate are system frameworks and link.
        // Same -O as its siblings: the per-sample interleave loop is on the audio path.
        .target(
            name: "LiveAudioResample",
            dependencies: ["AudioResample"],
            path: "Sources/LiveAudioResample",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        .testTarget(
            name: "LiveAudioResampleTests",
            dependencies: ["LiveAudioResample"],
            path: "Tests/LiveAudioResampleTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        // The video track's own RTCP (step 4e-1): PLI, Receiver Report, interarrival jitter, and
        // SR selection by SSRC. Pure C, no dependencies. A LEAF TARGET FOR THE SAME REASON AS
        // AudioResample: the byte layouts are only observable at test time, and a test bundle
        // cannot link anything that depends on ManifoldCore. The app reaches it through the
        // RTCPWire product; nothing in this package does.
        .target(
            name: "RTCPWire",
            path: "Sources/RTCPWire"
        ),
        .testTarget(
            name: "RTCPWireTests",
            dependencies: ["RTCPWire"],
            path: "Tests/RTCPWireTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The save/restore of a video renderer's file-path providers (clock, paused, range) around a
        // live source's session. A leaf target so `swift test` can replay an NDI-shaped session: the
        // renderer and the sources are app code. The app links it through the DisplayProviders
        // product; nothing in this package does. docs/BUGS.md, "NDI and HLS leave the renderer's
        // clock installed after disconnect".
        .target(
            name: "DisplayProviders",
            path: "Sources/DisplayProviders",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "DisplayProvidersTests",
            dependencies: ["DisplayProviders"],
            path: "Tests/DisplayProvidersTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // `StreamType` and `StreamBookmark`, the persisted shape of a saved stream. A leaf target so
        // `swift test` can decode a stored `streamBookmarks` blob with the REAL type, not a copy of it
        // (the per-source audio offset's migration test, docs/AUDIO_RESAMPLER_DESIGN.md §19.8). The
        // store and the sheet are app code; the app links this through the StreamBookmarkModel product.
        .target(
            name: "StreamBookmarkModel",
            path: "Sources/StreamBookmarkModel",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "StreamBookmarkModelTests",
            // ColorimetryModel for the Stage D tests only: a stored override string read as the app
            // reads it. The model target itself stays a leaf.
            dependencies: ["StreamBookmarkModel", "ColorimetryModel"],
            path: "Tests/StreamBookmarkModelTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // A live source's colorimetry: the three CICP axes and their provenance, the user's override
        // presets with their stable storage strings and per-transport availability, `resolve`, and the
        // renderer's provenance tier (docs/COLOR_MANAGEMENT_FINDINGS.md §6.9, Stage A). A leaf target,
        // no dependencies, so `swift test` reaches what was verified by measurement only. NDI's parse
        // and the CoreVideo tagging stay in the app.
        .target(
            name: "ColorimetryModel",
            path: "Sources/ColorimetryModel",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ColorimetryModelTests",
            dependencies: ["ColorimetryModel"],
            path: "Tests/ColorimetryModelTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // What an H.264 or HEVC SPS declares about colour, per axis, from the VUI's video_signal_type
        // (docs/COLOR_MANAGEMENT_FINDINGS.md §6.9, Stage SPS; §6.10, Stage 2 and decision 4). One
        // result type, one reader per codec, the bit reader shared. SRT and WHEP read it; neither the
        // vendored FFmpeg (no decoders) nor CoreMedia (reserved codes pass as declared) gives a
        // per-axis answer. A leaf target, no dependencies, so `swift test` reaches it with real SPS bytes.
        // Was `H264SPSColor` until HEVC Stage 2; `H264SPSColor` is now the H.264 reader's namespace.
        .target(
            name: "SPSColor",
            path: "Sources/SPSColor",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "SPSColorTests",
            dependencies: ["SPSColor"],
            path: "Tests/SPSColorTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // A file's native chroma: the ProRes fourCC table, the SPS in avcC/hvcC, a libav pix_fmt's
        // shifts, and the format that carries the answer (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10,
        // Stage 3b S2). A leaf target for the same linking reason as the others: `swift test` cannot
        // link ManifoldCore, which does the CoreMedia and libav reads and calls in here.
        .target(
            name: "FileChroma",
            dependencies: ["ColorimetryModel", "SPSColor"],
            path: "Sources/FileChroma",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FileChromaTests",
            dependencies: ["FileChroma", "ColorimetryModel", "SPSColor"],
            path: "Tests/FileChromaTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The no-decoder banner's wording (docs/J2K_IMF_DCP_AUDIT.md Stage 0). A leaf target for the same linking reason
        // as FileChroma: ManifoldCore does the libav read and calls in here.
        .target(
            name: "CodecSupport",
            // The live decoder's failure rule and the SPS's chroma and bit depth (ReadFailure, DecodeCapability); the scan
            // readers for H.264 in MXF (MXFVideoEssence).
            dependencies: ["ColorimetryModel", "FileScan", "SPSColor"],
            path: "Sources/CodecSupport",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "CodecSupportTests",
            dependencies: ["CodecSupport", "ColorimetryModel", "SPSColor"],
            path: "Tests/CodecSupportTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // A file's scan (progressive or interlaced) and field order, from the container (`fiel`, the MXF
        // descriptor) and the bitstream (ProRes and DNx frame headers, H.264 and HEVC parameter sets, slices and
        // SEI), and the rule between them (docs/INTERLACED_FINDINGS.md §10, I1). A leaf target for the same
        // linking reason as FileChroma: ManifoldCore does the CoreMedia and libav reads and calls in here.
        .target(
            name: "FileScan",
            dependencies: ["SPSColor"],
            path: "Sources/FileScan",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FileScanTests",
            dependencies: ["FileScan", "SPSColor"],
            path: "Tests/FileScanTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // Splits one PES payload into its ADTS frames (docs/BUGS.md, "SRT audio decodes nothing
        // when a PES carries more than one ADTS frame"). A leaf target for the same reason as
        // RTCPWire: `swift test` must reach the byte layouts. The app links it through the
        // AACFraming product; nothing in this package does.
        .target(
            name: "AACFraming",
            path: "Sources/AACFraming",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "AACFramingTests",
            dependencies: ["AACFraming"],
            path: "Tests/AACFramingTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // Calibration mode (docs/AUDIO_RESAMPLER_DESIGN.md §19.2, §19.10): the sync clips' tone-onset
        // and flash detectors, the coded-interval matcher, the confidence rules and the proposal. A
        // leaf target, no dependencies, so `swift test` reaches all of it: the matcher's four checks
        // (pairing_check.py's, with the mean score) and the detectors on synthesised clip audio.
        .target(
            name: "SyncCalibration",
            path: "Sources/SyncCalibration",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "SyncCalibrationTests",
            dependencies: ["SyncCalibration"],
            path: "Tests/SyncCalibrationTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // LiveClock's windowed start-up realign: the mean of one window of depth samples
        // (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, *The B-frame start-up offset*). A leaf target for
        // the same linking reason as FileAudioLookahead: `swift test` cannot link ManifoldCore.
        .target(
            name: "StartupRealign",
            path: "Sources/StartupRealign",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "StartupRealignTests",
            dependencies: ["StartupRealign"],
            path: "Tests/StartupRealignTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The file audio pumps' tap look-ahead (docs/AUDIO_RESAMPLER_DESIGN.md §19.12): the tap is
        // filled 250 ms past what the system renderer has taken, so SDI never waits on the muted
        // renderer's refill timer. A leaf target (CoreMedia only) for the same linking reason as
        // AudioResample: `swift test` must reach the pump loop and its retire-on-seek rule, and a
        // test bundle cannot link ManifoldCore. Both file pumps (FrameEngine's AVFoundation pump,
        // LibavAudioSource) drive it.
        .target(
            name: "FileAudioLookahead",
            path: "Sources/FileAudioLookahead",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FileAudioLookaheadTests",
            dependencies: ["FileAudioLookahead"],
            path: "Tests/FileAudioLookaheadTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // A `.cube` LUT (docs/COLOR_MANAGEMENT_FINDINGS.md §6.11, *S6 — LUT*): the parser, which builds the
        // whole table or refuses the file, and the CPU reference evaluator that defines what the shader computes
        // (L1 is scored against it). A leaf target, no dependencies, so `swift test` reaches all of it. -O like
        // ScopeCompute: a 65³ file is 274 625 rows, and the parse time is one of L0's predictions.
        .target(
            name: "LUTCube",
            path: "Sources/LUTCube",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        .testTarget(
            name: "LUTCubeTests",
            dependencies: ["LUTCube"],
            path: "Tests/LUTCubeTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        // A video `stsd` declared longer than its entries (docs/BUGS.md, "A video `stsd` longer than
        // its entries hides the video track"). The box scanner only: it reads the movie box and says
        // what it found. A leaf target, Foundation only, so `swift test` reaches it with synthetic
        // movies; ManifoldCore asks it only after AVFoundation has exposed no video track.
        .target(
            name: "ContainerRepair",
            path: "Sources/ContainerRepair",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ContainerRepairTests",
            dependencies: ["ContainerRepair"],
            path: "Tests/ContainerRepairTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The transport bar's scrubber and its playhead style (Ball / Line, 2026-10-16): an NSSlider
        // whose cell overrides only `drawKnob`. A leaf target, AppKit only, so `swift test` can measure
        // the line against a stock NSSliderCell — its centre, and the value a click or drag lands on.
        .target(
            name: "PlayheadSlider",
            path: "Sources/PlayheadSlider",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "PlayheadSliderTests",
            dependencies: ["PlayheadSlider"],
            path: "Tests/PlayheadSliderTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // A constant-rate track's exact frame times (docs/BUGS.md, "frame-stepping on the AVFoundation file path
        // lands one frame early"). A leaf target, CoreMedia only, for the same linking reason as the others:
        // `swift test` cannot link ManifoldCore, which steps on it.
        .target(
            name: "FrameGrid",
            path: "Sources/FrameGrid",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FrameGridTests",
            dependencies: ["FrameGrid"],
            path: "Tests/FrameGridTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The picture-freeze watchdog's decision and its Export Diagnostics counts (docs/PICTURE_FREEZE_AUDIT.md). A leaf target,
        // Foundation only, for the same linking reason as the others.
        .target(
            name: "RendererWatchdog",
            path: "Sources/RendererWatchdog",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "RendererWatchdogTests",
            dependencies: ["RendererWatchdog"],
            path: "Tests/RendererWatchdogTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The file audio reader's output channel layout, and the check a source's own layout must pass before it is
        // trusted (docs/BUGS.md, "a malformed channel layout silences a 1- or 2-channel file"). A leaf target,
        // CoreAudioTypes only, for the same linking reason as the others.
        .target(
            name: "AudioOutputLayout",
            path: "Sources/AudioOutputLayout",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "AudioOutputLayoutTests",
            dependencies: ["AudioOutputLayout"],
            path: "Tests/AudioOutputLayoutTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The renderer's two paused-picture rules — which end a full queue trims, and when the paused-seek fallback
        // may draw (docs/BUGS.md, "a paused step or seek can come to rest one or two frames past its target"). A leaf
        // target, no dependencies, so `swift test` can replay the traced bursts; the renderer is app code.
        .target(
            name: "FrameQueuePolicy",
            path: "Sources/FrameQueuePolicy",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FrameQueuePolicyTests",
            dependencies: ["FrameQueuePolicy"],
            path: "Tests/FrameQueuePolicyTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The DeckLink output pacer's period (a whole number of ticks per frame, at least 60 a second) and the tick
        // interval statistics its log reports (docs/DISPLAY_LINK_PER_WINDOW_PLAN.md §4.4). A leaf target, no dependencies;
        // the pacer thread is app code.
        .target(
            name: "OutputPacing",
            path: "Sources/OutputPacing",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "OutputPacingTests",
            dependencies: ["OutputPacing"],
            path: "Tests/OutputPacingTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // What a refused DeckLink output start says to the operator: the measured busy answer from EnableVideoOutput
        // gets a message, every other refusal keeps its log line (docs/BUGS.md, the 2160p23.98 refusal). A leaf target,
        // no dependencies, so `swift test` pins that only that code from that call is mapped; the bridge is app code.
        .target(
            name: "DeckLinkRefusal",
            path: "Sources/DeckLinkRefusal",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "DeckLinkRefusalTests",
            dependencies: ["DeckLinkRefusal"],
            path: "Tests/DeckLinkRefusalTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // Export Frame's and Share Frame's file name, and Share Frame's SDR JPEG (Robbie, 2026-11-15; App/FrameShare.swift).
        // A leaf target, CoreGraphics and ImageIO only, so `swift test` pins the name rules and the measured conversion.
        .target(
            name: "FrameShareFormat",
            path: "Sources/FrameShareFormat",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FrameShareFormatTests",
            dependencies: ["FrameShareFormat"],
            path: "Tests/FrameShareFormatTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // SMPTE timecode arithmetic, drop-frame and the 24-hour wrap (docs/MARKERS_PLAN.md D17). Foundation only. Moved out of
        // ManifoldCore's TimecodeReader, which forwards here, so the arithmetic has tests.
        .target(
            name: "SMPTETimecode",
            path: "Sources/SMPTETimecode",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "SMPTETimecodeTests",
            dependencies: ["SMPTETimecode"],
            path: "Tests/SMPTETimecodeTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The picture at one exact frame (AVAssetReader, never a toleranced seek): marker thumbnails, where the scrub
        // producer's infinite-tolerance seek gave keyframes and blanks on long-GOP (docs/MARKERS_PLAN.md §4.4). AVFoundation
        // only, so `swift test` can prove it on a long-GOP file the test writes.
        .target(
            name: "FrameGrab",
            path: "Sources/FrameGrab",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FrameGrabTests",
            dependencies: ["FrameGrab"],
            path: "Tests/FrameGrabTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // Marker thumbnails on MXF (docs/MARKERS_PLAN.md §15): a small drop-frame ProRes MXF, decoded through the vendored libav
        // with the rule LibavScrubProducer uses (`FrameRequest`), must give each frame its own picture. The ONLY target that
        // links libav, so `swift test` reaches real MXF timestamps; it links the vendored shared dylibs and finds them at run
        // time through an rpath to ThirdParty/ffmpeg/lib (gitignored, staged by scripts/build_ffmpeg.sh).
        .testTarget(
            name: "LibavFrameRequestTests",
            dependencies: ["CFFmpeg", "FrameGrab"],
            path: "Tests/LibavFrameRequestTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-Xcc", "-I", "-Xcc", ffmpegInclude])
            ],
            linkerSettings: [
                .unsafeFlags(["-L", ffmpegLib, "-lavformat", "-lavcodec", "-lavutil",
                              "-Xlinker", "-rpath", "-Xlinker", ffmpegLib])
            ]
        ),
        // Embedded chapters (docs/CHAPTER_MARKERS_PLAN.md): the libav reader, a leaf target so a test can link it with real
        // libav (no test target links ManifoldCore). Headers as ManifoldCore's; the app supplies the dylibs when it links it.
        .target(
            name: "ChapterRead",
            dependencies: ["CFFmpeg", "Markers"],
            path: "Sources/ChapterRead",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-Xcc", "-I", "-Xcc", ffmpegInclude])
            ]
        ),
        // The reader on small fixtures made once with /opt/homebrew/bin/ffmpeg (CHAPTER_MARKERS_PLAN §11), each also read
        // with AVFoundation as the cross-check (D-C2). Links the vendored shared libav as LibavFrameRequestTests does.
        .testTarget(
            name: "ChapterReaderTests",
            dependencies: ["ChapterRead", "Markers", "CFFmpeg"],
            path: "Tests/ChapterReaderTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-Xcc", "-I", "-Xcc", ffmpegInclude])
            ],
            linkerSettings: [
                .unsafeFlags(["-L", ffmpegLib, "-lavformat", "-lavcodec", "-lavutil",
                              "-Xlinker", "-rpath", "-Xlinker", ffmpegLib])
            ]
        ),
        // Audio stats (docs/AUDIO_STATS_PLAN.md): per-channel peak, RMS and silence, their words and the cache. A leaf, Foundation
        // only, -O like AudioResample: the accumulator runs over every sample of a file.
        .target(
            name: "AudioStats",
            path: "Sources/AudioStats",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"])
            ]
        ),
        // The two readers, each opening its own context on the file, never the playback engine's (AUDIO_STATS_PLAN §4): the
        // vendored libav for MXF and libav-routed .mov, AVFoundation for the rest. Same shape as ChapterRead: headers here,
        // the app supplies the dylibs. -O: the per-sample loops are here too.
        .target(
            name: "AudioStatsRead",
            dependencies: ["CFFmpeg", "AudioStats"],
            path: "Sources/AudioStatsRead",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O", "-Xcc", "-I", "-Xcc", ffmpegInclude])
            ]
        ),
        // Every number checked against the ffmpeg on PATH (astats, scripts/audio-stats/reference.py) on the fixtures in
        // ~/Code/Manifold/fixtures/audio-stats and fixtures/audio (§9.3). Links the vendored shared libav as ChapterReaderTests does.
        .testTarget(
            name: "AudioStatsTests",
            dependencies: ["AudioStats", "AudioStatsRead", "CFFmpeg"],
            path: "Tests/AudioStatsTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-Xcc", "-I", "-Xcc", ffmpegInclude])
            ],
            linkerSettings: [
                .unsafeFlags(["-L", ffmpegLib, "-lavformat", "-lavcodec", "-lavutil",
                              "-Xlinker", "-rpath", "-Xlinker", ffmpegLib])
            ]
        ),
        // Markers on files (docs/MARKERS_PLAN.md): the model, Resolve's 16 colours, the Resolve marker EDL, CSV and text,
        // the content fingerprint and the store. Foundation and CryptoKit only.
        .target(
            name: "Markers",
            dependencies: ["SMPTETimecode"],
            path: "Sources/Markers",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "MarkersTests",
            dependencies: ["Markers", "SMPTETimecode"],
            path: "Tests/MarkersTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The shortcut registry (docs/SHORTCUTS_AUDIT.md §4.4): the catalog of every shortcut, the overrides stored in
        // one defaults key, the conflict / reserved / warning rules, and the key dispatcher the app's one NSEvent monitor
        // feeds. AppKit and SwiftUI only for the NSEvent adapter and the menu key; the tests drive the dispatcher with
        // synthesized NSEvents.
        .target(
            name: "ShortcutRegistry",
            path: "Sources/ShortcutRegistry",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ShortcutRegistryTests",
            dependencies: ["ShortcutRegistry"],
            path: "Tests/ShortcutRegistryTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The settings file: its format, its reader and refusals, and the automatic backups
        // (docs/SETTINGS_EXPORT_PLAN.md). Foundation only, so `swift test` reaches every rule. The app presents plans
        // and applies them; nothing here touches defaults or the Keychain.
        .target(
            name: "SettingsTransfer",
            dependencies: ["StreamBookmarkModel"],
            path: "Sources/SettingsTransfer",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "SettingsTransferTests",
            dependencies: ["SettingsTransfer", "ShortcutRegistry", "StreamBookmarkModel"],
            path: "Tests/SettingsTransferTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // What Manifold withholds from its own log lines and from a diagnostics export: IP addresses,
        // SRT stream ids, NDI source addresses and host names, absolute paths, file names, display
        // serials (docs/PRIVACY_AUDIT.md, stage P1). Foundation only, so `swift test` reaches every
        // rule with a corpus of real log lines.
        .target(
            name: "PrivacyRedaction",
            path: "Sources/PrivacyRedaction",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "PrivacyRedactionTests",
            dependencies: ["PrivacyRedaction"],
            path: "Tests/PrivacyRedactionTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // How a discovered-source list is shown while a menu holds it open: rows keep their places, arrivals go
        // at the end, and a poll that finds the same sources publishes nothing (the NDI flyout jitter,
        // docs/BUGS.md, 2026-10-29). Foundation-free, so `swift test` reaches it.
        .target(
            name: "SourceListOrder",
            path: "Sources/SourceListOrder",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "SourceListOrderTests",
            dependencies: ["SourceListOrder"],
            path: "Tests/SourceListOrderTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // When a live connection that had started counts as lost: NDI's receiver connection count held at zero past a grace
        // period (docs/BUGS.md, 0.9.6 UI polish, batch 2 fix 3). No imports, so `swift test` reaches it.
        .target(
            name: "LiveConnectionWatch",
            path: "Sources/LiveConnectionWatch",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "LiveConnectionWatchTests",
            dependencies: ["LiveConnectionWatch"],
            path: "Tests/LiveConnectionWatchTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // A file's orientation (QuickTime track matrix, AVFoundation `preferredTransform`, libav display matrix) as one
        // of the eight axis-aligned transforms, with the sampling rule the offscreen pass applies; and the player
        // window's size solve with its two floors (docs/BUGS.md, "iPhone clips open rotated or flipped", 2026-10-29).
        // CoreGraphics types only, so `swift test` reaches both: the renderer and the sizer are app code.
        .target(
            name: "PictureGeometry",
            path: "Sources/PictureGeometry",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "PictureGeometryTests",
            dependencies: ["PictureGeometry"],
            path: "Tests/PictureGeometryTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // Broadcast Wave `bext` and iXML, and the words the card and the Inspector use for an audio-only file. Foundation
        // only, so `swift test` reaches the chunk walk (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §5.2).
        .target(
            name: "AudioFileInfo",
            path: "Sources/AudioFileInfo",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "AudioFileInfoTests",
            dependencies: ["AudioFileInfo"],
            path: "Tests/AudioFileInfoTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // Opens a still: the vet, the route C decode, what the file's bytes state, and the Inspector's words. ImageIO and
        // no engine state, so `swift test` reaches it (docs/STILLS_AND_AUDIO_ONLY_PLAN.md, B0 result).
        .target(
            name: "StillImageInfo",
            path: "Sources/StillImageInfo",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "StillImageInfoTests",
            dependencies: ["StillImageInfo"],
            path: "Tests/StillImageInfoTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The licence's Keychain activation record and the migration that takes `license.email` and
        // `license.machineId` out of the preferences plist (docs/PRIVACY_AUDIT.md, stage P1). Foundation
        // only. The tests run the migration against a SCRATCH Keychain service and a SCRATCH defaults
        // suite — never the real licence items.
        // The Graviton license client: a port of Graviton-Releases shared/license.js, which the
        // Electron apps share and Manifold cannot `require`. Foundation, CryptoKit and IOKit only, and
        // NO LOGGING CALL anywhere in it (a test scans the sources). The tests are the port of
        // Graviton-Releases tests/license.test.js, with a scripted transport and a generated keypair.
        .target(
            name: "LicenseClient",
            path: "Sources/LicenseClient",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "LicenseClientTests",
            dependencies: ["LicenseClient"],
            path: "Tests/LicenseClientTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The two live-diagnostics launch switches (docs/TEST_HOOK_AUDIT.md §11, batch B). Its own target so swift test
        // can reach it: no test target depends on ManifoldCore.
        .target(
            name: "LiveDiagnostics",
            path: "Sources/LiveDiagnostics",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "LiveDiagnosticsTests",
            dependencies: ["LiveDiagnostics"],
            path: "Tests/LiveDiagnosticsTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "LicenseRecord",
            dependencies: ["LicenseClient"],
            path: "Sources/LicenseRecord",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "LicenseRecordTests",
            dependencies: ["LicenseRecord", "LicenseClient"],
            path: "Tests/LicenseRecordTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // The card as master clock during file playback (docs/CARD_CLOCK_FINDINGS.md §10): pure steering logic. ManifoldCore uses it.
        .target(
            name: "CardClock",
            path: "Sources/CardClock",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "CardClockTests",
            dependencies: ["CardClock"],
            path: "Tests/CardClockTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "ManifoldCore",
            dependencies: ["CFFmpeg", "ScopeCompute", "AudioResample", "LiveAudioResample", "CardClock", "SyncCalibration", "LiveDiagnostics",
                           "FileAudioLookahead", "StartupRealign", "FileChroma", "SPSColor", "ColorimetryModel", "CodecSupport",
                           "ContainerRepair", "FrameGrid", "AudioOutputLayout", "FileScan", "PictureGeometry",
                           "AudioFileInfo", "StillImageInfo", "SMPTETimecode", "FrameGrab",
                           // The start-timecode precedence and its user-data / XMP readers (CHAPTER_MARKERS_PLAN §13).
                           "Markers",
                           // The picture-freeze watchdog's decision and counts (PacingRendererWatchdog.swift).
                           "RendererWatchdog"],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                // So Swift's import of CFFmpeg can also locate the libav headers.
                .unsafeFlags(["-Xcc", "-I", "-Xcc", ffmpegInclude]),
                // ── TELEMETRY / TUNING-HOOK SWITCH, OWNED BY THE PACKAGE ──────────────────────
                //
                // LiveClock's `[LIVECLOCK]` telemetry and its tuning hooks (setDepths /
                // setForceUnityRate, called by the app's DEBUG-only SyntheticLiveSource) are gated
                // on `#if DEBUG || MANIFOLD_TELEMETRY`. This line is the second half of that
                // condition, and it exists because the FIRST half is not reliably reachable.
                //
                // WHY NOT JUST DEBUG. Xcode decides a package target's DEBUG by the configuration
                // NAME, not by the configuration's type: only a config literally named "Debug" is
                // built as SwiftPM `.debug`. Anything else — including this project's "Profile" —
                // is built `.release` with no DEBUG, no matter what type project.yml assigns it.
                // (Verified: with `Profile: debug` the generated project's Profile config carries
                // the full debug preset — SWIFT_OPTIMIZATION_LEVEL -Onone, GCC 0, TESTABILITY YES —
                // and the package STILL compiled without DEBUG.) `#if DEBUG` therefore vanished
                // from this module under Profile while the app still had it, breaking the API
                // across the boundary and silently removing all clock telemetry.
                //
                // WHY IT IS UNCONDITIONAL. `.when(configuration: .debug)` keys off that SAME broken
                // mapping, so it cannot distinguish Profile from Release either. There is no
                // package-side predicate that separates them — the two are indistinguishable here.
                //
                // >>> CONSEQUENCE, STATED PLAINLY: THIS DEFINES MANIFOLD_TELEMETRY IN **RELEASE**
                // >>> TOO. A shipping archive contains the [LIVECLOCK] strings and the two tuning
                // >>> setters — the code is compiled in and the strings are in the binary.
                //
                // ⚠️ EMISSION IS NOW GATED AT RUNTIME, SO THE STRINGS ARE NOT EVIDENCE OF OUTPUT.
                // `LiveClock` carries a flag that defaults to OFF and is captured per clock at
                // construction; only `ManifoldApp.init` turns it on, under `#if DEBUG`. So a
                // Release build compiles the telemetry, ships the format strings, and writes
                // nothing. Do not read `strings | grep LIVECLOCK` on an archive as proof that a
                // build emits — it only proves the code is present, which this line guarantees in
                // every configuration.
                //
                // That gate is the reason the paragraph below is written in the PAST tense.
                //
                // ⚠️ CORRECTED 2026-09-21 BY MEASUREMENT. This paragraph previously read "Nothing
                // in Release can REACH them (SyntheticLiveSource and the whole WHEP stack are
                // `#if DEBUG` in the app and are not compiled in, so no code path installs a
                // LiveClock)". **That was false, and it is the kind of false that gets read once
                // and acted on.** Only `SyntheticLiveSource.swift` is wholly `#if DEBUG` (its
                // directive is on line 1). The live TRANSPORTS are product features and ship:
                //
                //     symbols in the Release build product, measured with nm:
                //       WHEPClient 116 · WHEPFrameRouter 79 · SRTClient 166 · LiveDisplayRoute 28
                //       SyntheticLiveSource 0   ← the only one that is actually absent
                //
                // `WHEPClient.swift`'s first `#if` is at line 450 of 802 and gates a log line, not
                // the file. What `#if DEBUG` removes from Release is the hidden ⌃⌥H / ⌃⌥L
                // SHORTCUTS and the synthetic harness — not the transports, which are reached
                // from the ordinary Stream Sources UI.
                //
                // THE REACHABILITY CHAIN, every link verified ungated:
                //
                //     App/Live/LiveDisplayRoute.swift:168   (no #if anywhere in the file)
                //         → LiveClock(startupDepth:targetDepth:)
                //     LiveClock.swift:676, :677, :999       (ungated) → emit(_:)
                //     LiveClock.swift:1067                  #if DEBUG || MANIFOLD_TELEMETRY
                //                                           ← always true here, because of THIS line
                //     LiveClock.swift:1069                  FileHandle.standardError.write(…)
                //
                // So a Release build WROTE `[LIVECLOCK] depth=… target=… rate=…` to stderr at
                // 1 Hz for as long as any NDI / WHEP / SRT / HLS source was connected. Confirmed in
                // the stripped Release ARCHIVE, not just a build product: five [LIVECLOCK] format
                // strings survive, including the 1 Hz one — and they still do, because the fix was
                // a runtime gate rather than a recompile.
                //
                // FIXED 2026-09-21 by `LiveClock.enableTelemetry()` (see above). The reachability
                // chain is unchanged and still correct — `LiveDisplayRoute` still installs a clock
                // on every connection — but the clock now decides whether to write, and in Release
                // nothing ever turns it on. The structural fix (move emission to the App layer, or
                // a Core-side switch that is not MANIFOLD_TELEMETRY) is still the right end state;
                // the gate is what stopped the bleeding without touching the timing path.
                .define("MANIFOLD_TELEMETRY")
            ]
        )
    ]
)
