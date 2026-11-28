import SwiftUI
import ShortcutRegistry
import AppKit
import ManifoldCore

@main
struct ManifoldApp: App {
    // ⚠️ THERE IS NO ENGINE HERE ANY MORE, AND THAT IS THE POINT. `@StateObject private var engine
    // = FrameEngine()` used to live on this line, giving the whole app ONE playback engine that
    // every window shared. Windows are independent decks now: ContentView owns its own engine, so
    // a second window is a second deck rather than a second view onto the first one's transport.
    // See WindowDeck.swift for the registration seam that keeps the app-wide hooks coherent.
    //
    // App-layer licensing (see LicenseManager.swift). Owns the trial + license state and the gate.
    @StateObject private var license = LicenseManager.shared
    // ⚠️ OBSERVED HERE, AND THAT IS WHAT MAKES File ▸ Open Recent UPDATE. The commands below are
    // rebuilt when state this scene observes changes; an unobserved read of `RecentFiles.shared`
    // inside the menu would render once and then never follow the list.
    @StateObject private var recents = RecentFiles.shared
    // ⚠️ OBSERVED HERE FOR THE SAME REASON `recents` IS, and it is the only thing that makes the
    // conditional Pro Video Formats item below appear/disappear. Reading
    // `ProVideoWorkflow.shared.availability` inside the menu closure WITHOUT this property would
    // evaluate once — at launch, while the probe is still `.unknown` — and never follow it.
    @StateObject private var proVideo = ProVideoWorkflow.shared
    // Observed for the same reason again — the NDI runtime item below is now conditional too.
    @StateObject private var ndi = NDIService.shared
    // Opens the About scene below. `openWindow` and not `orderFrontStandardAboutPanel`, because the
    // standard panel cannot host the attributions — see AboutWindow.swift.
    @Environment(\.openWindow) private var openWindow
    // Manifold ▸ License… opens Settings on its License pane.
    @Environment(\.openSettings) private var openSettings
    // Every menu key below is the registry's; observing it re-evaluates the commands after a rebind, so the menus
    // show the new key without a relaunch.
    @ObservedObject private var shortcuts = ShortcutCenter.shared.registry

    init() {
        // ⚠️ BEFORE THE FIRST LOG LINE, AND THAT ORDERING IS THE POINT. The tap reserves a head
        // section that is never evicted so the [BUILD] banner survives a long session — which is
        // only worth doing if the tap is already listening when that banner is emitted. Installed
        // here rather than in a scene, because a scene body runs after startup logging has begun.
        LogTap.shared.install()
        #if DEBUG
        // Privacy P2's sandbox self-test (`MANIFOLD_DEBUG_STREAMS_SELFTEST`): runs on a scratch defaults suite and
        // Keychain service and EXITS here — before licensing reads its Keychain items, before any window, before the
        // cache and NDI installs below. Unset, it returns at once. Pre-ship removal (docs/BUGS.md).
        MainActor.assumeIsolated { StreamSecretsSandbox.runIfRequested() }
        #endif
        // Privacy P1: the URLSession.shared disk cache (licence replies, WHEP request URLs) goes,
        // before anything can make a request. Our own requests no longer write one.
        PrivateURLSession.removeLegacyDiskCache()
        PrivateURLSession.makeDefaultCacheMemoryOnly()
        // Privacy P1: NDI discovery starts when an "NDI" submenu OPENS, which SwiftUI does not
        // report (see NDIMenuOpenWatcher.swift).
        NDIMenuOpenWatcher.install()
        // The shortcut registry's one key monitor (docs/SHORTCUTS_AUDIT.md §4.4): every key the menus do not
        // take — transport, holds, timecode entry, the debug hooks. App-level because a hold needs key-up and
        // `ContentView` can take no more modifiers (§6.7); see Shortcuts/ShortcutCenter.swift.
        MainActor.assumeIsolated { ShortcutCenter.shared.install() }
        // Share Frame…'s temporary files a previous run left behind, if any (FrameShare.swift).
        MainActor.assumeIsolated { FrameSharer.sweepAtLaunch() }
        #if DEBUG
        MainActor.assumeIsolated { AppearanceProbe.startIfAsked() }
        #endif
        #if DEBUG
        // ⚠️ THE ONLY THING THAT TURNS [LIVECLOCK] ON, AND IT IS `#if DEBUG` ON PURPOSE.
        //
        // ManifoldCore cannot gate its own telemetry at compile time: `MANIFOLD_TELEMETRY` is
        // defined unconditionally in Package.swift because Xcode maps a package's configuration by
        // NAME, so `#if DEBUG || MANIFOLD_TELEMETRY` is always true there and a Release build was
        // emitting `[LIVECLOCK]` at 1 Hz for every live source. The decision has to be made HERE,
        // in the app, which is the only layer that can tell the configurations apart.
        //
        // ORDERING IS LOAD-BEARING: `LiveClock` captures this at CONSTRUCTION, so it must be set
        // before any live source can connect. This is app `init`, before any scene body has run and
        // long before a transport exists, which is as early as the app has.
        LiveClock.enableTelemetry()
        // Resampler step 4d's back-out switch: pin the ratio at 1.0 (step 3 behaviour) without a
        // rebuild. An environment variable rather than a preference, so it cannot persist past the
        // launch that asked for it. Debug ▸ Resampler Ratio flips it too, from the next connect.
        if ProcessInfo.processInfo.environment["MANIFOLD_PIN_RESAMPLER_RATIO"] == "1" {
            FrameEngine.setLiveAudioRatioPinned(true)
        }
        // The ProRes VideoToolbox route's refusal hook (`open` or `decode:N`): how its libav fallback is tested
        // on a Mac where VideoToolbox never refuses. Before any file can be opened. Pre-ship removal (docs/BUGS.md).
        if let spec = ProcessInfo.processInfo.environment["MANIFOLD_PRORES_VT_REFUSE"] {
            ProResVideoToolboxRefusal.set(spec)
        }
        #endif
        // FIRST LINE OF EVERY LOG, before anything else can emit. A log that cannot state which
        // build produced it is not evidence — see BuildInfo for why this is derived rather than
        // assumed, and why the "not valid for measurement" warning keys on -Onone and not on DEBUG.
        BuildInfo.logAtStartup()
        // The DEBUG chroma switch (`MANIFOLD_FORCE_CHROMA_420`, Stage 3b) reaches the file resolver in
        // ManifoldCore, which cannot see DEBUG under Profile. Always false in Release. Before any file
        // can be opened.
        FileChromaPolicy.set(force420: MetalVideoRenderer.forceChroma420,
                             reason: MetalVideoRenderer.forceChroma420Reason)
        // D1: prove the DeckLink SDK links and the card is reachable — enumerate + log at startup.
        DeckLinkService.shared.logDevicesAtStartup()
        // …and restore the operator's manual output-mode pick BEFORE any source can be opened, so a
        // file or stream arriving early cannot briefly establish the card at a mode the operator
        // already overrode. Cheap and synchronous: one UserDefaults read.
        DeckLinkService.shared.restoreManualMode()
        // …and the audio destination, before Enable output on launch can start the card.
        DeckLinkService.shared.restoreAudioDestination()
        // Quit ends the output on a final black frame tagged SDR, as a stop does, before the process exits (Robbie,
        // 2026-10-25). Nothing else runs at quit: the process used to exit with the card on its last frame.
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: .main) { _ in
            DeckLinkService.shared.stopScheduledOutputForQuit()
        }
        // Opt this PROCESS in to Apple's professional-video-workflow plug-in decoders and format
        // readers. See ProVideoWorkflow.swift for what it costs (12–15 ms, hence off the main
        // actor) and why "we called it" is not the same as "they are installed".
        //
        // ⚠️ WHY HERE. The registration is documented as PER-PROCESS and must precede any file
        // open. `init()` runs before the first scene body — and therefore before ContentView's
        // stored property initialisers, which the licensing entry in docs/BUGS.md establishes run
        // earlier than the scene's `.task` modifiers are even attached. So this is ahead of
        // `.onOpenURL`, ahead of the Open dialog, and ahead of Open Recent: every route media can
        // arrive by. It sits with the other two process-wide installs above for that reason.
        //
        // ⚠️ AND `init()` ALONE IS NOT THE ORDERING GUARANTEE, BECAUSE THE WORK IS OFF-MAIN.
        // Starting early makes the race vanishingly unlikely; it does not make it impossible. The
        // guarantee is `await ProVideoWorkflow.shared.ready()` on the open path, which is what
        // actually orders registration before the first decode.
        //
        // ⚠️ THE HEADER'S NETWORK-FACING CAVEAT — DECIDED, NOT ASSUMED. Apple warns that opting in
        // "is not recommended for network-facing applications such as web browsers, messaging
        // clients, mail clients". Manifold is a QC tool and is squarely the intended audience, but
        // it also carries NDI, WHEP, SRT and HLS, so the caveat is answered per transport rather
        // than waved off. Registration is process-global: it cannot be scoped to the file path.
        //
        //   NDI   — STRUCTURAL. No VideoToolbox decoder is ever created. The NDI SDK hands back
        //           CVPixelBuffers and NDIService converts them; there is no codec lookup to reach
        //           a plug-in with.
        //   SRT   — STRUCTURAL. The only decoder is LiveVideoDecoder, whose format description
        //   WHEP    comes from CMVideoFormatDescriptionCreateFromH264ParameterSets — which can
        //           only ever produce 'avc1', a codec built into VideoToolbox. The fourCC is
        //           chosen by US from the transport's payload type and is never read off the wire,
        //           so no stream can name a plug-in codec into existence. (SRTClient.swift's own
        //           comment records that the access-unit builder is H.264-only by construction.)
        //
        //   HLS   — ⚠️ NOT STRUCTURAL, AND SAYING OTHERWISE WOULD BE FALSE. HLSClient plays
        //           through AVPlayer, which selects a decoder from what the STREAM declares. With
        //           the plug-ins registered process-wide, a manifest declaring a plug-in fourCC
        //           could in principle reach one. What bounds it is narrower than structure: HLS
        //           carries H.264/HEVC by spec, the URL is typed by the user rather than followed
        //           from a document, and the plug-ins are Apple-signed bundles from an Apple
        //           package. That is a real residual, accepted knowingly, and it is the thing to
        //           re-examine if HLS ever starts following URLs it was not handed directly.
        ProVideoWorkflow.shared.beginRegistrationAtLaunch()
        // Filesystem presence only — NOT `refreshRuntimeStatus()`, which would dlopen the runtime
        // and call NDIlib_initialize() at launch for every user. See NDIService.runtimePresence.
        NDIService.shared.probeRuntimePresenceAtLaunch()
    }

    var body: some Scene {
        // `id:` names the window's saved frame; see `PlayerScene`.
        WindowGroup(id: PlayerScene.windowID) {
            ContentView()
                .frame(minWidth: 720, minHeight: 460)
                // THE PLAYER WINDOW IS ALWAYS DARK (Robbie, 2026-10-27), as QuickTime's and Resolve's are: the control bar,
                // its pulldowns, its popovers (the chain readout, the guides panel) and the on-picture overlays, so in the
                // system's light appearance none of them turns light and the highlight stays the highlight (the text
                // variant's light branch is never reached here). SwiftUI's own setting, because SwiftUI owns the window's
                // appearance: MEASURED, `NSWindow.appearance = .darkAqua` set at bind time read back nil and Aqua once the
                // scene settled. Settings, Keyboard Shortcuts and About are other scenes and follow the system. Chrome only:
                // the picture is Metal's, and its bytes do not depend on the window's appearance (docs/SETTINGS_REDESIGN.md §9).
                .preferredColorScheme(.dark)
                // `.onOpenURL` MOVED DOWN INTO ContentView, because it needs an engine and this
                // scope no longer has one. SwiftUI delivers an opened URL to a window in the
                // group, and the modifier now sits on the view that owns that window's deck — so
                // the file lands in the engine belonging to the window that received it. See the
                // measured multi-window behaviour in docs/MULTIWINDOW_FINDINGS.md.
                //
                // Gate the whole app behind the license/trial. Offline users with a valid
                // embedded-verified key are usable and never see the gate — network is never the gate.
                .licenseGate(license)
                .task { await license.bootstrap() }
                // Update NOTIFIER (see UpdateChecker). A `.task` and not `init()`: this must run
                // after the window is up and must never delay startup. Silent unless there is
                // genuinely something newer — and silent on every failure, so a tester with no
                // network sees nothing at all. Guarded to one check per process.
                .task { await UpdateChecker.shared.checkAtLaunch() }
                // One-shot migration of stream secrets (URL and passphrase) into the Keychain, privacy P2. A `.task`
                // for the same reason the update check is one — it must never delay startup — and
                // MOVED OUT OF `StreamBookmarkStore.init` for a stronger reason than that: the
                // store is built by `ContentView`'s stored property initialiser, which runs before
                // these modifiers are even attached, so a Keychain WRITE sat ahead of the first
                // frame in a place no restructuring of the licensing path could reach. Guarded to
                // one attempt per process, because this closure runs once per window.
                .task { StreamBookmarkStore.shared.migrateSecretsAtLaunch() }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            // REPLACING, not adding: `.appInfo` is the "About Manifold" slot at the top of the app
            // menu, and leaving the stock item in place alongside ours would put two About entries
            // there. The stock panel reads the same bundle keys this one does, so nothing is lost
            // by taking the slot — what is gained is the attributions the stock panel cannot show.
            // NO SIDEBAR COMMANDS: no window here has a sidebar. This takes SwiftUI's hidden Toggle Sidebar out of the View
            // menu, but NOT out of the menu bar: MEASURED, SwiftUI keeps a hidden one (`toggleSidebar:`, ⌥⌘S, the Finder's
            // sidebar key) in the Help menu instead. `MenuKeyKeeper` (Shortcuts/ShortcutCenter.swift) is what keeps ⌥⌘S on
            // Show/Hide Scopes (Robbie's checklist item 1, 2026-10-27).
            CommandGroup(replacing: .sidebar) { }
            CommandGroup(replacing: .appInfo) {
                Button("About Manifold") { openWindow(id: AboutScene.windowID) }
                // Directly under About, where macOS apps conventionally put it. Runs the SAME check
                // the launch path runs, but reports "up to date" as well — the one path where
                // silence would be wrong, because the user asked.
                Button("Check for Updates…") { UpdateChecker.shared.checkFromMenu() }
            }
            // Discoverable path to the License state — opens Settings (⌘,) on its License pane.
            // Keyboard Shortcuts… directly below Settings…, as well as in Help (Robbie, 2026-10-24). `before:
            // .systemServices` and not `after: .appSettings`: MEASURED, an `after: .appSettings` group lands ABOVE
            // Settings… (the License… group below does).
            CommandGroup(before: .systemServices) {
                Button("Keyboard Shortcuts…") { openWindow(id: KeyboardShortcutsScene.windowID) }
            }
            CommandGroup(after: .appSettings) {
                // Opens Settings on its License pane. A Button and not `SettingsLink`, because the pane has to be
                // chosen first; the choice is in memory (`SettingsNavigation`), so this writes no preference.
                Button("License…") {
                    SettingsNavigation.shared.pane = .license
                    openSettings()
                }
                // Downloads Vizrt's macOS NDI runtime installer. It is a DIRECT .pkg download,
                // not a page: see NDIService.runtimeInstallURL, which is the single source of
                // truth for the URL and carries the measured evidence for which link this has to
                // be.
                //
                // ⚠️ WAS UNCONDITIONAL UNTIL 2026-09-09, AND THE OLD REASONING IS KEPT BECAUSE IT
                // IS STILL TRUE — JUST OUTWEIGHED. It read: "Always enabled — also useful for
                // reinstalling/updating." A direct .pkg link genuinely does stay useful when you
                // already have the runtime, which a support PAGE does not. What changed is that a
                // second item of this kind arrived (Pro Video Formats below), and two items of the
                // same kind following two different rules is worse than either rule applied to
                // both. Weighed against that: deliberately reinstalling the NDI runtime is rare,
                // and someone doing it can reach Vizrt's site — or, now, Preferences, which keeps
                // a button in BOTH states precisely so this path did not disappear, only move.
                //
                // ⚠️ HIDDEN WHILE `.unknown` TOO, same rule as Pro Video Formats: the probe lands a
                // few ms after launch, and flashing the item on screen and removing it on every
                // launch of a machine that HAS the runtime is worse than appearing a moment late on
                // one that does not.
                //
                // ⚠️ KEYED ON `runtimePresence`, NOT `runtimeAvailable`. The latter is a Bool that
                // is `false` until something calls `refreshRuntimeStatus()`, which does not happen
                // at launch by design — so it would show this item on EVERY machine until the user
                // visited Settings. See NDIService.runtimePresence.
                if ndi.runtimePresence == .notInstalled {
                    Button("Install NDI Runtime…") {
                        NSWorkspace.shared.open(NDIService.runtimeInstallURL)
                    }
                    // The fallback beside it, under the same condition: NDI's own page, if the package path moves.
                    Button("NDI Downloads Page…") {
                        NSWorkspace.shared.open(NDIService.toolsPageURL)
                    }
                }
                // Same rule as the NDI item above — offered only when we know it is missing,
                // hidden while `.unknown`. The two are deliberately identical in shape: these are
                // the app's only two "you need this" menu items, and one rule applied to both
                // beats a rule each.
                //
                // MEASURED that the conditional works at all — see `proVideo`'s declaration for
                // why the observed property must exist. The commands closure evaluates with
                // `.unknown` and then RE-EVALUATES once the probe lands, confirmed in both
                // directions: `.unknown` → `.installed` on this machine, and `.unknown` →
                // `.notInstalled` with the probe pointed at a missing directory.
                if proVideo.availability == .notInstalled {
                    Button("Download Pro Video Formats…") {
                        // Same URL the Preferences button opens — ProVideoWorkflow.downloadURL is
                        // the single source of truth, exactly as NDIService.runtimeInstallURL is
                        // for the item above. Not duplicated here.
                        NSWorkspace.shared.open(ProVideoWorkflow.downloadURL)
                    }
                }
            }
            // Help ▸ the bundled guides, at the top of Help where a Mac app's help goes (HelpGuides.swift). It replaces
            // the stock "Manifold Help" item: the app has no Help Book, so that item only said help was unavailable.
            // Every `HelpGuide` is listed, so the Manifold User Guide arrives as a case, not as a menu edit.
            CommandGroup(replacing: .help) {
                ForEach(HelpGuide.allCases) { guide in
                    Button(guide.title) { openWindow(id: guide.windowID) }
                }
            }
            // Help ▸ Download Sync Clips… — the free sync clips for calibration mode
            // (docs/AUDIO_RESAMPLER_DESIGN.md §19.10). Opens the one download link in the browser;
            // `SyncClipLibrary.downloadURL` is the single source of truth (A/V ▸ Download ProRes Sync
            // Clips… opens the same). Not gated: calibration ships.
            CommandGroup(after: .help) {
                Divider()   // the guides above, on their own (Robbie, 2026-11-02)
                Button("Keyboard Shortcuts…") { openWindow(id: KeyboardShortcutsScene.windowID) }
                Button("Download Sync Clips…") { SyncClipLibrary.openDownload() }
                // The two support exports, together under one separator (Robbie, 2026-10-28; Export Diagnostics… was
                // the app menu's last item until then). `MenuKeyAudit.supportGroup` holds them to this order. Neither
                // is gated: the people who need them are the testers, on whichever configuration we shipped them, and
                // the release gate's debug switch must not hide them.
                Divider()
                // With no window open there is nothing to present the sheet on, so open one and present it there (0.9.6
                // item 35; `DiagnosticsExporter.beginInNewWindow`).
                Button("Export Diagnostics…") {
                    if DeckRegistry.shared.hasVisibleDeckWindow {
                        DiagnosticsExporter.shared.begin()
                    } else {
                        DiagnosticsExporter.shared.beginInNewWindow()
                        openWindow(id: PlayerScene.windowID)
                    }
                }
                // The frame's diagnostic set (Robbie, 2026-10-24). Never part of Export Diagnostics (`exportFrameForSupport`).
                ShortcutMenuItem(id: .exportFrameForSupport, registry: shortcuts)
            }
            // ⌘O, in the File menu directly under New Window (`.newItem` is that group), where a
            // Mac user looks for it. The app had no Open item at all: opening a file meant finding
            // the folder button on the auto-hiding control bar, or the pill on the empty state.
            //
            // Where the file LANDS is `DeckRegistry.openFromUserAction`'s decision, not this
            // button's — an empty window is re-used, otherwise the Settings preference chooses this
            // window or a new one. `from: nil` means "the key window", which is what a menu command
            // acts on.
            CommandGroup(after: .newItem) {
                Button("Open…") { DeckRegistry.shared.presentOpenPanel(from: nil) }
                    .registryShortcut(.fileOpen, shortcuts)
                // Directly under Open…, where a Mac user looks for it. A SwiftUI command rather
                // than an item inserted into `NSApp.mainMenu`: the insertion approach was built,
                // measured, and RETIRED — SwiftUI removes a foreign item the first time the menu
                // bar is displayed, so it passed every in-process check and was never once on
                // screen. The measurement is written up on `OpenRecentMenu`.
                OpenRecentMenu(recents: recents)
                Divider()
                // ⌥⌘E, formerly the hidden ⌃⌥E (docs/SHORTCUTS_AUDIT.md §4.2). The control bar's button is the same
                // action. The image only, since 2026-10-24 (§8 item 1).
                ShortcutMenuItem(id: .exportFrame, registry: shortcuts)
                // The same frame as an SDR JPEG through the share sheet (Robbie, 2026-11-15; FrameShare.swift). ⇧⌘E. Reads
                // "Share Frame (SDR)…" while the key window's picture is PQ or HLG.
                ShareFrameMenuItem(registry: shortcuts)
                // Markers to and from the key window's file (docs/MARKERS_PLAN.md §6): Resolve EDL, CSV, text.
                Divider()
                ShortcutMenuItem(id: .importMarkers, registry: shortcuts)
                ShortcutMenuItem(id: .exportMarkers, registry: shortcuts)
                // The measurement set (.rgba16f, .v210, .v210.json beside the PNG) is Help ▸ Export Frame for Support…
                // since 2026-10-24, a public item; it was a debug item here that morning.
                Divider()
                // Device claims (§8: ⌥⌘⌫ and ⇧⌘D since 2026-10-24). One Disconnect replaces three retire keys (audit
                // C1); one item starts or stops the DeckLink output. A window that does not own the devices beeps.
                // Connect to First NDI Source is a debug hook now (⌃⌥N), not a menu item.
                ShortcutMenuItem(id: .disconnectLive, registry: shortcuts)
                DeckLinkMenuItem(registry: shortcuts)
            }
            // The View menu: raster size (⌘1–⌘4, ⌘0) — how large the picture is drawn, as a
            // percentage of the source raster. The app's first real menu of window commands; see
            // RasterSize.swift for why it is a menu and not another item on the control bar.
            RasterSizeCommands()
            // The Color menu: the display transform (OS / Bypass) for the key window — Phase 2a of
            // docs/COLOR_MANAGEMENT_FINDINGS.md §6.4. A NEW top-level menu because there was no
            // Color menu to extend, and because the existing Color CONTROL on the control bar is
            // gated to NDI sources and governs INTERPRETATION rather than the display transform —
            // §6.3 keeps those two visibly separate on purpose. See DisplayTransform.swift.
            //
            // ⚠️ NOT `#if DEBUG`. This ships. It is the user-facing half of the colour-management
            // work, not a dev affordance — the gated Debug menu below is a different thing.
            DisplayTransformCommands()
            // The Mark menu: markers and In/Out on the key window's file (docs/MARKERS_PLAN.md §3.1).
            MarkCommands()
            #if DEBUG
            // ── ⚠️ GATED: A MENU BAR ITEM IS A CATEGORICALLY MORE EXPOSED AFFORDANCE ────────────
            //
            // Every dev affordance before this one was a hidden keystroke — undiscoverable without
            // being told the chord, and harmless to someone who was not. A TOP-LEVEL MENU is the
            // opposite: it is in the menu bar, in front of anyone who looks, and behind it sit a
            // tone generator that REPLACES PROGRAMME AUDIO and a recorder that WRITES FILES TO THE
            // DESKTOP. `#if DEBUG` does not cover this — Profile defines DEBUG and every build cut
            // to date has been Profile, so "DEBUG-gated" means "in front of every tester".
            //
            // So the menu is opt-in at launch. Nothing behind it changed; only whether it exists.
            if DebugMenuGate.isEnabled {
            //
            // ⌃⌥A and ⌃⌥⇧B are these menu items' own keys, from the registry (debug actions: not rebindable). A
            // CommandMenu is bound to the application, not to whatever has focus, so its key cannot be shadowed.
            //
            // `#if DEBUG`, matching the trigger it drives — Profile carries DEBUG, so this is
            // present in the builds testers actually run, and absent from Release.
            CommandMenu("Debug") {
                NDIAudioToneTestCommand(registry: shortcuts)
                NDIAudioGroupedCommand()
                NDIAudioLeadCommand()
                Divider()
                ResamplerRatioCommand()
                ForcedVideoJumpCommand()
                Divider()
                NDIAudioWAVCaptureCommand()
                Divider()
                ChromaScrubBenchCommand(registry: shortcuts)
            }
            }
            #endif
        }

        // The standard macOS Settings window (⌘,): toolbar tabs (App/SettingsView.swift; docs/SETTINGS_REDESIGN.md).
        // `.contentMinSize` states the intent but is not enough on its own: the Settings scene still clears the
        // resizable flag, so `SettingsWindowFit` keeps the window resizable and sizes each pane (measured, §5).
        Settings {
            SettingsView()
        }
        .windowResizability(.contentMinSize)

        // About Manifold. A single-instance `Window` rather than a `WindowGroup`: choosing About
        // twice should raise the window that is already open, not stack a second copy of it.
        // NOT gated behind the license gate — attribution and licence text must be readable
        // whatever the app's own licensing state is.
        // Help ▸ Keyboard Shortcuts… (docs/SHORTCUTS_AUDIT.md §4.5). Single-instance, like About, and for the
        // same reason; its automatic Window-menu item is removed the same way.
        Window("Keyboard Shortcuts", id: KeyboardShortcutsScene.windowID) {
            KeyboardShortcutsView(registry: ShortcutCenter.shared.registry)
        }
        .commandsRemoved()

        // Mark ▸ Show Marker List (⌃⌘M): the Markers window, following the key player window's file
        // (docs/MARKERS_PLAN.md §4.1 (b)). Single-instance; choosing it again raises it.
        Window("Markers", id: MarkersWindowScene.windowID) {
            MarkersWindowView()
        }
        .defaultSize(width: 980, height: 420)
        .commandsRemoved()

        // Help ▸ Manifold User Guide and Help ▸ Sync and Color Guide (HelpGuides.swift). Single-instance, like Keyboard
        // Shortcuts: choosing one again raises its window. Each has its own window, so both can be open side by side.
        // 1040 wide holds the guide's sidebar beside a full-width page; below 720 the sidebar hides behind a button.
        Window(HelpGuide.manual.title, id: HelpGuide.manual.windowID) {
            HelpGuideView(guide: .manual)
        }
        .defaultSize(width: 1040, height: 900)
        .commandsRemoved()

        Window(HelpGuide.syncAndColor.title, id: HelpGuide.syncAndColor.windowID) {
            HelpGuideView(guide: .syncAndColor)
        }
        .defaultSize(width: 1040, height: 900)
        .commandsRemoved()

        Window("About Manifold", id: AboutScene.windowID) {
            AboutView()
        }
        .windowResizability(.contentSize)
        // ── NO SECOND "About Manifold", IN THE WINDOW MENU ─────────────────────────────────
        //
        // SwiftUI gives every single-instance `Window` scene an automatic Window-menu item, titled
        // with the scene's own title, so the window can be raised after it is closed. Here that put
        // a second "About Manifold" in the Window menu — a duplicate of the app-menu item above, in
        // the one menu that should list windows and nothing else.
        //
        // ⚠️ `CommandGroup(replacing: .singleWindowList) { }` DOES NOT REMOVE IT. That is the
        // obvious fix and the one the internet recommends; it was tried here and MEASURED to have
        // no effect on macOS 26 — the item survived it unchanged. `Scene.commandsRemoved()` is the
        // scene-level API for the same intent and is what actually works.
        //
        // The source was confirmed rather than assumed: renaming this scene to "ZZZPROBE" changed
        // the Window-menu entry to "ZZZPROBE", which is what proves the entry comes from the scene
        // and not from the `CommandGroup(replacing: .appInfo)` above.
        //
        // This removes ONLY this scene's automatic commands. Opening About is unaffected — that is
        // the app-menu Button, which calls `openWindow(id:)` directly.
        .commandsRemoved()
    }
}

#if DEBUG
/// ── WHETHER THE DEBUG MENU IS IN THE MENU BAR AT ALL ─────────────────────────────────────────
///
/// Two ways in, because the two use cases have opposite ergonomics and the app already has a
/// precedent for each:
///
///   **1. A preference — the primary one.**
///
///         defaults write com.graviton.manifold manifold.debugMenu -bool YES
///
///      Survives relaunch, works with an ordinary double-click launch, and is turned off with
///      `defaults delete`. This is the one for the case that has to keep working: somebody on
///      different hardware checking whether the 200 ms desktop-audio lead is enough for THEIR
///      output device. That person is listening to a normally-launched app over a session, and
///      requiring them to run from Terminal to have the ladder would be friction on exactly the
///      workflow this gate is supposed to preserve. Same shape as
///      `DeckLinkService.audioTrimKey`, which is already documented as a `defaults write`.
///
///   **2. An environment variable — for a single run that leaves nothing behind.**
///
///         MANIFOLD_DEBUG_MENU=1 /Applications/Manifold.app/Contents/MacOS/Manifold
///
///      Matches `ScrubFrameProducer.stats` (`MANIFOLD_SCRUB_STATS`), and fits the run-from-Terminal-
///      to-capture-logs workflow. Nothing persists, so it cannot be left on by accident.
///
/// ⚠️ LATCHED ONCE, AT FIRST READ. `static let` with an initialiser closure is evaluated exactly
/// once and is thread-safe. A gate re-read per menu build could change under a running app and
/// leave half the surface live — a menu that has gone while a keyboard shortcut it owns has not.
/// The answer is fixed for the process lifetime.
///
/// ⚠️ IT SAYS SO WHEN IT IS ON, AND NOTHING WHEN IT IS OFF. A tester who set the preference weeks
/// ago and forgot needs the log to remind them why there is a Debug menu; someone who never asked
/// for it should see no trace of the feature at all.
enum DebugMenuGate {
    static let defaultsKey = "manifold.debugMenu"
    static let environmentVariable = "MANIFOLD_DEBUG_MENU"

    static let isEnabled: Bool = {
        let viaEnvironment = ProcessInfo.processInfo.environment[environmentVariable] == "1"
        let viaPreference = UserDefaults.standard.bool(forKey: defaultsKey)
        guard viaEnvironment || viaPreference else { return false }
        NSLog("[DEBUG-MENU] enabled via %@ — the Debug menu is in the menu bar. It contains a tone "
            + "generator that REPLACES program audio and a recorder that writes .wav files to the "
            + "Desktop. Turn it off with: defaults delete com.graviton.manifold %@",
              viaEnvironment ? "\(environmentVariable)=1" : "the \(defaultsKey) preference",
              defaultsKey)
        return true
    }()
}

/// Debug ▸ NDI Audio Tone Test — one item that cycles OFF → 1 kHz 0 dBFS → 1 kHz −6 dBFS → OFF and
/// names the state it is in.
///
/// ⚠️ A SEPARATE `View` RATHER THAN A `Button` INLINE IN THE `CommandMenu`, and that is not style.
/// The title has to track `NDIService.audioToneTestTitle`, so something has to OBSERVE the service;
/// a `@StateObject`/`@ObservedObject` cannot be declared inside a `commands` builder. Giving the
/// item its own view is what lets the menu re-title itself when the mode changes, so the menu is the
/// readout and there is no need to go and find the log line.
///
/// WHAT IT DOES: substitutes a continuous synthesised sine for NDI's pulled samples at the single
/// point where they enter `makeAudioSampleBuffer`, and changes nothing else — same buffer sizes
/// (the real 480..530 from this tick's pull), same rate and channel count, same PTS ticks, same
/// construction, same `LiveAudioSink`, same renderer. It bisects "is the desktop crackle in the
/// SAMPLES or in the PATH".
///
/// ⚠️ The tap tees BEFORE the renderer, so the meters show the tone and SDI CARRIES IT if DeckLink
/// output is on. Do not leave it running into a real output.
private struct NDIAudioToneTestCommand: View {
    @ObservedObject private var ndi = NDIService.shared
    let registry: ShortcutRegistry
    var body: some View {
        Button(ndi.audioToneTestTitle) { NDIService.shared.cycleAudioToneTest() }
            .registryShortcut(.debugToneTest, registry)
    }
}

/// Debug ▸ Record NDI Audio to WAV — writes the EXACT bytes handed to `LiveAudioSink`, copied out
/// of the CMSampleBuffer's own block buffer at the enqueue point, to a .wav on the Desktop.
///
/// It captures whatever is in the buffers, so it serves the tone test and real NDI audio equally —
/// the filename records which was running when the capture started. This is the one instrument that
/// separates "are the bytes good" from "is the renderer playing them properly", which every
/// counter-based measurement so far has been unable to do.
///
/// Same `@ObservedObject` reasoning as the item above: the title has to track the service so the
/// menu can show the elapsed time and size while recording.
/// Debug ▸ Chroma Scrub Bench (⌃⌥⇧B) — Stage 3b S2's P6 and P7, unattended (pre-ship list,
/// docs/BUGS.md). On the key deck's paused file: export the frame playback put on screen, then 60
/// scrub positions at 20 Hz across the file (the scrub seam, exactly as a drag feeds it), then a
/// scrub back to the paused position and a second export, which is the SCRUB producer's frame. Then
/// the release, which prints the `[SCRUB]` latency line (with `MANIFOLD_SCRUB_STATS=1`). The two
/// exports' `.rgba16f` are what P6 compares.
private struct ChromaScrubBenchCommand: View {
    let registry: ShortcutRegistry
    var body: some View {
        Button("Chroma Scrub Bench") { ChromaScrubBench.run() }
            .registryShortcut(.debugScrubBench, registry)
    }
}

@MainActor
private enum ChromaScrubBench {
    static func run() {
        guard let deck = DeckRegistry.shared.keyDeck, let engine = deck.engine,
              let renderer = deck.renderer, engine.hasMedia, engine.duration > 0 else {
            NSLog("[SCRUB-BENCH] load a file in the key window first"); return
        }
        let home = engine.currentTime
        let span = engine.duration * 0.9
        print("[SCRUB-BENCH] begin \(engine.currentURL?.lastPathComponent ?? "?") at \(home)s")
        Task { @MainActor in
            print("[SCRUB-BENCH] export playback")
            renderer.exportCurrentFrame(diagnosticSet: true)
            // Export names carry whole seconds: two inside one second would share a name.
            try? await Task.sleep(for: .milliseconds(1500))
            // 60 positions at 20 Hz, spread over the file in a fixed scattered order (a golden-ratio
            // walk), so no two neighbours are adjacent frames.
            for i in 0..<60 {
                engine.scrubSeek(to: (Double(i) * 0.618_034).truncatingRemainder(dividingBy: 1) * span)
                try? await Task.sleep(for: .milliseconds(50))
            }
            engine.scrubSeek(to: home)
            try? await Task.sleep(for: .milliseconds(1500))
            print("[SCRUB-BENCH] export scrub")
            renderer.exportCurrentFrame(diagnosticSet: true)
            try? await Task.sleep(for: .milliseconds(1500))
            engine.exactSeek(to: home)
            print("[SCRUB-BENCH] end")
        }
    }
}

/// Debug ▸ Renderer Input — TEST 2. Toggles NDI's renderer input between its native shape
/// (variable 480..530 samples at ~92 Hz) and WHEP's (fixed 960 at 50 Hz), which is known good
/// through this exact renderer. A/B it live; the samples are identical either way, only the
/// packaging changes.
private struct NDIAudioGroupedCommand: View {
    @ObservedObject private var ndi = NDIService.shared
    var body: some View {
        Button(ndi.audioGroupedTitle) { NDIService.shared.toggleGroupedAudio() }
    }
}

/// Debug ▸ Desktop Audio Lead — cycles 40 / 60 / 80 / 100 / 120 / 150 / 200 / 250 / 300 / 400 / 600 ms, re-anchoring the timebase on
/// the next pull rather than requiring a reconnect.
///
/// This is the one that matters: the renderer reports
/// `hasSufficientMediaDataForReliablePlaybackStart = NO` for entire sessions at 40 ms, while WHEP
/// (300 ms) and SRT (250 ms) run clean through the same renderer. Watch `sufficientForStart` and
/// `queue` in the per-second `[NDI-AUDIO] renderer:` line as you step it.
private struct NDIAudioLeadCommand: View {
    @ObservedObject private var ndi = NDIService.shared
    var body: some View {
        Button(ndi.audioLeadTitle) { NDIService.shared.cycleDesktopAudioLead() }
    }
}

/// Debug ▸ Resampler Ratio — flips between step 4d's loop and step 3's pinned 1.0, from the next
/// connect (the mode is captured per session). Not persisted; `MANIFOLD_PIN_RESAMPLER_RATIO=1` sets
/// the same switch at launch.
private struct ResamplerRatioCommand: View {
    @State private var pinned = FrameEngine.liveAudioRatioPinned
    var body: some View {
        Button(pinned ? "Resampler Ratio: PINNED 1.0 (step 3) — next connect"
                      : "Resampler Ratio: LOOP (step 4d) — next connect") {
            pinned.toggle()
            FrameEngine.setLiveAudioRatioPinned(pinned)
        }
    }
}

/// Debug ▸ Force Video Jump — resampler step 5 verification ONLY. ⚠️ REMOVE BEFORE SHIP.
///
/// Snaps, freeze guards and queue-fulls almost never fire on their own (none in ~5 h of the saved
/// step-4 sessions), so the splice needs a real video-timeline jump on demand. This is one: it
/// steps the live push source's LiveClock target by ±0.2 s through `adjustTargetDepth`, which
/// re-anchors the clock's mapping exactly as a snap does — `now()` moves, the picture holds or
/// discards 200 ms, and audio learns of it only through the moved mapping. It is not an injected
/// error step.
///
/// Order matters: BACK first (target 0.25 → 0.45 on SRT: `now()` −0.2 s, the audio INSERTS 200 ms),
/// then FORWARD (0.45 → 0.25: +0.2 s, the audio DROPS 200 ms). Forward first would hit the 0.10
/// floor and move 150 ms, and a drop needs the renderer queue the backward step builds.
private struct ForcedVideoJumpCommand: View {
    var body: some View {
        Button("Force Video Jump: BACK 200 ms (audio inserts) — target +0.2 s") { Self.jump(0.2) }
        Button("Force Video Jump: FORWARD 200 ms (audio drops) — target −0.2 s") { Self.jump(-0.2) }
    }

    @MainActor static func jump(_ delta: Double) {
        let direction = delta > 0 ? "BACK (now() −0.2 s)" : "FORWARD (now() +0.2 s)"
        if SRTFrameRouter.shared.hasLiveClock {
            NSLog("[DEBUG-SPLICE] forced video jump %@ on SRT — LiveClock target %+.3f s", direction, delta)
            SRTFrameRouter.shared.adjustTargetDepth(by: delta)
        } else if WHEPFrameRouter.shared.hasLiveClock {
            NSLog("[DEBUG-SPLICE] forced video jump %@ on WHEP — LiveClock target %+.3f s", direction, delta)
            WHEPFrameRouter.shared.adjustTargetDepth(by: delta)
        } else {
            NSLog("[DEBUG-SPLICE] no live SRT or WHEP clock — connect a push source first "
                + "(NDI and HLS have no LiveClock)")
        }
    }
}

private struct NDIAudioWAVCaptureCommand: View {
    @ObservedObject private var ndi = NDIService.shared
    var body: some View {
        Button(ndi.audioCaptureTitle) { NDIService.shared.toggleAudioWAVCapture() }
    }
}
#endif
