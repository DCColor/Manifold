//
//  WindowDeck.swift
//  Manifold
//
//  THE REGISTRATION SEAM AND THE ARBITER. One window = one deck = one FrameEngine + one
//  MetalVideoRenderer, and this file is the ONLY place that wires a deck to anything app-wide OR
//  decides which deck may play.
//
//  ── WHY THIS EXISTS ────────────────────────────────────────────────────────────────────
//
//  Stage 1 gave every window its own FrameEngine. Before that there was exactly one engine, and
//  ContentView's `.onAppear` wired it to five singletons — the four `*.shared.renderer`
//  assignments, the three `onWillActivateStream` hooks, both audio taps, the SDI silence gate and
//  the system-audio routing closure. With one engine those assignments were IDEMPOTENT: every
//  window wrote the same object, so "last writer wins" and "only writer" were the same statement
//  and nothing could go wrong.
//
//  With N engines they stop being idempotent and become N conflicting writers of app-wide state,
//  spread across a sixty-line block that every window runs. Stage 1 moved them here and kept the
//  old policy verbatim (most recently registered deck wins). Stage 2 replaces that policy with
//  arbitration.
//
//  ── THE MODEL STAGE 2 IMPLEMENTS ───────────────────────────────────────────────────────
//
//    * ONE DECK PLAYS AT A TIME. Becoming key PAUSES the previously-playing deck and makes the new
//      one playable. Pause via `yieldTransport()` (rate 0), never a mute — a paused synchronizer is
//      already silent, and a second silence mechanism would drift out of step with the first.
//    * A DECK OWNING AN EXCLUSIVE DEVICE — DeckLink output, or a live NDI/WHEP/SRT connection —
//      keeps playback and audio. Every other deck's transport is DISABLED, with a standing message
//      naming the owning file and saying to turn it off there.
//    * NON-OWNING DECKS STAY FULLY USABLE OTHERWISE: paused frame, scopes, inspector, frame export,
//      guides, raster size, Refresh metadata, Edit in Flip, captions. It is PLAYBACK that is gated,
//      not the window.
//    * RELEASING THE DEVICE PAUSES EVERYTHING. Nothing auto-resumes; the user presses play where
//      they want it.
//    * DEVICE-CLAIM CONTROLS ARE DISABLED IN NON-OWNING DECKS, with the reason in the tooltip.
//      Silent theft of a broadcast output is the worst outcome available here.
//
//  ── THE ONE INVARIANT ──────────────────────────────────────────────────────────────────
//
//  EVERY transition — key change, device claim, device release, registration, deregistration,
//  app reactivation, a stream dropping on its own — runs through `applyArbitration`, which
//  recomputes the WHOLE picture from current facts and applies it. Nothing computes a delta and
//  nothing patches one field. This is modelled on `DeckLinkService.applyAudioRouting`, whose
//  comment states the principle: "The SINGLE place the system-renderer mute is re-evaluated… so a
//  stale destination can never leave desktop audio muted."
//
//  ── WHY viewDidMoveToWindow AND NOT .onAppear ──────────────────────────────────────────
//
//  `.onAppear` fires per VIEW INSERTION and hands back no window identity. It can fire more than
//  once for one window, and it cannot tell you WHICH window it fired for — so it cannot key a
//  registry, and it cannot deregister. `viewDidMoveToWindow` fires with the NSWindow in hand, and
//  fires again with nil on teardown, which is exactly the register/deregister pair a registry
//  needs. It is also the app's existing idiom for reaching the window: WindowConfigurator
//  (PlayerWindow.swift) already does this, though via a `DispatchQueue.main.async` hop because
//  `view.window` is nil during `makeNSView`. Overriding `viewDidMoveToWindow` needs no hop and
//  also survives a view being re-hosted into a different window.
//
//  ── LIFETIME ───────────────────────────────────────────────────────────────────────────
//
//  Every reference held here is WEAK. SwiftUI owns the engine and the renderer (both
//  `@StateObject` in ContentView) and AppKit owns the window; this registry is a directory, not
//  an owner. A missed deregistration therefore degrades to a pruned nil rather than to a window
//  that outlives its own close. The closures installed into the singletons capture the engine
//  weakly for the same reason — before stage 1 they captured it strongly and that was harmless
//  (the engine was app-lifetime), but a strong capture now would pin a closed window's engine,
//  and its audio renderer, inside `DeckLinkService.shared` forever.
//

import SwiftUI
import AppKit
import Combine
import CoreMedia   // CMTimeGetSeconds — the NDI desktop-audio timebase read below
import UniformTypeIdentifiers
import ManifoldCore
import StreamBookmarkModel
import ColorimetryModel   // SourceChroma — the file's chroma to the renderer (Stage 3b S2)
import ShortcutRegistry   // ShortcutID — the window's shortcut handlers (docs/SHORTCUTS_AUDIT.md §4.4)
import AudioFileInfo   // AudioCardText — the audio-only card's words for the output (B5)
import AudioStats      // AudioStatsModel, the window's audio stats (docs/AUDIO_STATS_PLAN.md §6)
import FileScan   // SourceScan, FieldView — the window's field view (interlaced I4)
import FrameShareFormat   // FrameFileName — Export Frame's and Share Frame's file name (Robbie, 2026-11-15)
import PictureGeometry   // FixedPictureArea — the "Same as last window" title marker
import DisplayProviders   // PullSourcePictureDelay: when NDI and HLS hold their picture

// MARK: - Exclusive devices

/// A device that only ONE deck may hold at a time.
///
/// AN ENUM WITH EXHAUSTIVE SWITCHES, for the reason `LiveSource`'s own header gives: adding a
/// device must FAIL THE BUILD, not silently skip a site. Every question the arbiter asks about a
/// device — is it live, how do I release it, what do I call it in front of a user — is answered by
/// a switch below, so a fifth device cannot be added without answering all three.
///
/// The three live cases wrap `LiveSource` rather than restating it. The two types compose and must
/// not merge: `LiveSource` is the authority on WHICH TRANSPORT owns the renderer (mutual exclusion
/// among transports, enforced by its `Arbitration` token), and `DeckRegistry` is the authority on
/// WHICH DECK owns it. Do not add a window parameter to `LiveSource`'s API — its safety property
/// comes from being small and having one job.
enum ExclusiveDevice: Hashable {
    case deckLink
    case live(LiveSource)

    static var everyDevice: [ExclusiveDevice] { [.deckLink] + LiveSource.allCases.map(Self.live) }

    /// Is this device ACTUALLY live right now, as the owning service reports it?
    ///
    /// The arbiter's record of who claimed what is reconciled against this on every pass, so a
    /// device that went away by ANY path — a stream dropping, a card unplugged, a failed start
    /// reverting `isOutputting` — releases its claim without needing a bespoke notification.
    var isLive: Bool {
        switch self {
        case .deckLink:      return DeckLinkService.shared.isOutputting
        case .live(let src): return src.isLive
        }
    }

    /// Turn it off. Idempotent, and reachable from window teardown — the owning window closing must
    /// not leave a broadcast output running against a renderer that no longer exists.
    @MainActor
    func release() {
        switch self {
        case .deckLink: DeckLinkService.shared.stopScheduledOutput()
        // Retires whatever live source is up, through the one funnel that knows a disconnect must
        // be guarded on `isConnected` (see LiveSource.retireActive).
        case .live:     LiveSource.retireActive()
        }
    }

    /// Plain-speak name for the standing message and tooltips.
    var label: String {
        switch self {
        case .deckLink:      return "DeckLink output"
        case .live(let src): return src.displayLabel
        }
    }
}

// MARK: - What a deck is allowed to do

/// The arbitration verdict for ONE deck. Recomputed in full on every pass and assigned wholesale;
/// `Equatable` so an unchanged verdict does not republish and re-render the window.
struct DeckGate: Equatable {

    /// May this deck's TRANSPORT act — play/pause and Space, the scrubber, J/K/L, the arrow jog,
    /// loop, mute and the volume fader? True for exactly one deck at a time.
    var transportEnabled = true

    /// May this deck CLAIM OR RELEASE an exclusive device — File ▸ Start DeckLink Output / Connect to First NDI
    /// Source, the DeckLink and streaming controls, Disconnect? False in every deck while another deck owns one.
    var deviceControlsEnabled = true

    /// Does this deck hold the device hook bundle — i.e. do the four singleton routers' renderers,
    /// the DeckLink audio tap and the system-audio routing point HERE?
    ///
    /// Views read this to answer "is that live source MINE": a stream connected in another window
    /// must not draw this window's control bar, wipe this window's scopes on disconnect, or let
    /// this window's file load live-switch the card's output mode.
    var drivesDevices = false

    /// May this deck's PLAYBACK POSITION move — play/pause and Space, the scrubber, J/K/L, the
    /// arrow jog, loop, frame stepping and timecode entry?
    ///
    /// ── WHY THIS IS SEPARATE FROM `transportEnabled` AND NOT FOLDED INTO IT ─────────────────
    ///
    /// A live source has no position to move to. NDI, WHEP and SRT push frames straight at the
    /// renderer through `LiveDisplayRoute` and never touch the engine, so during a stream
    /// `engine.hasMedia` is false, `duration` is 0 and `currentTime` is 0 — every position control
    /// is already inert. It was just still ENABLED, which is the bug: a play button that depresses
    /// and does nothing reads as broken software rather than as an inapplicable control.
    ///
    /// ⚠️ IT IS NOT THE WINDOW THAT IS GATED, IT IS THE POSITION. Clearing `transportEnabled`
    /// instead would have been the one-line version and it would have been wrong: that flag also
    /// carries mute and the volume fader, which stay meaningful on a stream (NDI carries audio,
    /// and mute reaches the DeckLink card through `applyAudioMute`). Over-disabling costs a user
    /// a control that works; this narrower flag disables only what genuinely cannot act.
    ///
    /// The two compose — a control needs BOTH to be live — so a non-active deck showing a stream
    /// is gated by each for its own reason, and each reason is true.
    var positionControlsEnabled = true

    /// Why the transport is gated, in one sentence. nil when it is not. Feeds tooltips always, and
    /// the standing banner when `isStanding`.
    var reason: String?

    /// Why the POSITION controls are gated, in one sentence, when the reason is the source rather
    /// than the arbitration. nil when they are not.
    ///
    /// Kept apart from `reason` because the two conditions are independent and can hold at once;
    /// a single string would have to pick one and would then be silently wrong about the other.
    var positionReason: String?

    /// TRUE when `reason` describes a STANDING CONDITION the user must clear somewhere else —
    /// another deck owns an exclusive device. Only these get an on-screen affordance; a deck that
    /// is merely not the front one has a reason for its tooltips and says nothing on screen,
    /// because "click me" is not news.
    var isStanding = false
}

// MARK: - One window's deck

/// The per-window playback deck: this window's identity, engine and renderer.
///
/// `ObservableObject` so ContentView can hold it in a `@StateObject` — which is also the point,
/// because `@StateObject` evaluates its initializer exactly once per window and `@State` would
/// re-run the expression on every View-struct re-creation (the measured bug documented on
/// `RendererStore` in ContentView.swift).
///
/// ⚠️ ONLY `gate` IS `@Published`, AND THE REST DELIBERATELY ARE NOT. `window` / `engine` /
/// `renderer` are written from AppKit callbacks (`viewDidMoveToWindow`) and from `updateNSView`,
/// both of which can land INSIDE a SwiftUI update pass; publishing them would invalidate the view
/// mid-update ("Modifying state during view update"). No view needs to re-render when they change —
/// they are read at action time, never rendered.
///
/// `gate` is different: views must re-render when it changes, so it has to publish. It is written
/// from exactly one place (`DeckRegistry.applyArbitration`), and the two triggers that CAN fire
/// inside a view update — registration and deregistration — schedule that pass for the next
/// main-actor turn rather than running it inline. See `DeckRegistry.setNeedsArbitration`.
@MainActor
final class WindowDeck: ObservableObject {

    /// The NSWindow hosting this deck, or nil before the view is in a window / after teardown.
    fileprivate(set) weak var window: NSWindow?

    /// This deck's window has CLOSED — for good, not merely left the registry. Set by the
    /// `NSWindow.willCloseNotification` observer and nowhere else (a view moving between windows also
    /// deregisters, and must keep working). Nothing may load into a closed deck: its engine has been
    /// stopped, and a load arriving after that played the file with no window (docs/BUGS.md, "closing a
    /// window while its file is still loading" — an `.onOpenURL` delivered to a window closed 0.1 s after
    /// it opened, measured 2026-10-21).
    fileprivate(set) var hasClosed = false

    /// The import preview for a settings file opened into this window. Per window because a sheet is.
    let settingsImport = SettingsTransferModel()

    /// This window's engine and renderer. Populated by `WindowDeckRegistrar` before the window
    /// callback can run, so `DeckRegistry.register` always sees a complete deck.
    ///
    /// `fileprivate(set)` on `engine` rather than `fileprivate`: the View menu's mirror
    /// (`RasterMenuState`) has to ask the key deck whether it has a source, and that is a read.
    ///
    /// `renderer` was widened to `fileprivate(set)` for the same reason in Phase 2b: the chain
    /// readout (`DisplayChainModel`) reports the SOURCE colour state, and the renderer is where
    /// that state lives — it is what the layer was actually configured from. Reading it there
    /// rather than re-deriving from the inspector is what stops the readout and the picture
    /// disagreeing. Still a read; the write side is unchanged.
    fileprivate(set) weak var engine: FrameEngine?
    fileprivate(set) weak var renderer: MetalVideoRenderer?

    /// THIS WINDOW'S CHROME STATE, reachable from outside the view that owns it.
    ///
    /// Weak, like `engine` and `renderer` and for the same reason: `ContentView` owns it as a
    /// `@StateObject` and this class is a directory, not an owner.
    ///
    /// ⚠️ IT EXISTS FOR THE MENU BAR, AND ONLY FOR IT. A `CommandMenu` is built in the App scene,
    /// which has no window's state in scope — so "set the key window's raster size" needs a route
    /// from an app-level menu item to one window's `WindowChrome`, and this registry is already the
    /// app's one seam for exactly that shape of question ("which deck does this app-wide thing
    /// apply to"). See `DeckRegistry.setRasterSize`.
    ///
    /// NOT `@Published`, for the reason the class header gives about `engine`/`renderer`: it is
    /// written from `updateNSView`, which can land inside a SwiftUI update pass.
    fileprivate(set) weak var chrome: WindowChrome? {
        // Interlaced I4: a scan that arrived before the chrome did is applied when it arrives. Deferred a turn: this is
        // written from `updateNSView`, and the apply writes `@Published` chrome state.
        didSet {
            guard chrome !== oldValue, chrome != nil, let scan = lastSourceScan else { return }
            DispatchQueue.main.async { [weak self] in self?.noteSourceScan(scan) }
        }
    }

    /// What this window does for each shortcut it answers (docs/SHORTCUTS_AUDIT.md §4.4). The registry says which
    /// key; this says what happens and whether it can happen now. Registered by this window's `ContentView` on
    /// appear, because the actions read that view's state, and emptied on disappear so the closures cannot keep a
    /// closed window's objects alive. Menu items and the key dispatcher both arrive here through `ShortcutCenter`.
    var shortcutHandlers: [ShortcutID: DeckShortcut] = [:]

    /// This window's timecode entry, which the dispatcher hands bare keys to while it is open. Set by
    /// `TransportKeyMonitor.attach`.
    weak var transportKeys: TransportKeyMonitor?

    /// THIS WINDOW'S SIZE CONSTRAINT — the forwarding `NSWindowDelegate` that replaced the static
    /// `contentAspectRatio`. Owned here, and not by a view, because it must be exactly as long-lived
    /// as the window: it holds SwiftUI's own delegate for the duration and has to hand it back at
    /// close. `DeckRegistry` attaches it at registration and detaches it at deregistration;
    /// `WindowConfigurator` feeds it the picture's shape and the chrome height on every update pass.
    ///
    /// Per window like everything else on a deck, which is what makes two windows with different
    /// chrome states size independently — the constraint reads THIS deck's `WindowChrome`.
    let sizer = WindowSizer()

    /// This window's per-source audio offset for its live connect (docs/AUDIO_RESAMPLER_DESIGN.md
    /// §19.8): the session value, the bookmark it came from, the indicator's words. Set by
    /// `DeckRegistry.connectLive`, edited by the nudge keys and `AudioOffsetControl`.
    private(set) lazy var audioOffset = LiveAudioOffsetModel(deck: self)

    /// This window's colorimetry override for its live connect (docs/COLOR_MANAGEMENT_FINDINGS.md
    /// §6.9, Stage B): held here for SRT, forwarded to NDIService for NDI. Set up by
    /// `DeckRegistry.connectLive`, edited by the Color control and Color ▸ Next Tag Override.
    private(set) lazy var colorOverride = LiveColorOverrideModel(deck: self)

    /// This window's colour override for its FILE (colour S5, §6.11): per window, Auto again when a new
    /// file opens. Every file colour tag reaches the renderer through it (`FileColorOverride.swift`).
    private(set) lazy var fileColor = FileColorOverrideModel(deck: self)

    /// This window's markers on its file (docs/MARKERS_PLAN.md): stored per file by content, edited per window.
    private(set) lazy var markers = MarkerModel(deck: self)

    /// This window's audio stats (docs/AUDIO_STATS_PLAN.md): read from the cache when a file opens, measured on Scan Audio.
    private(set) lazy var audioStats = AudioStatsModel.forWindow()

    /// This window's Interpretation LUT (colour S6, §6.11): one slot per window, kept across source changes,
    /// gone at quit (decision 5). `InterpretationLUT.swift`.
    private(set) lazy var lut = InterpretationLUTModel(deck: self)

    /// The override in force on this window's source, in the title's words ("2020 SDR", "Override 9·1·6"),
    /// or nil on Auto. The chain readout's Source line names it beside "overridden" (colour S5).
    var interpretationLabel: String? {
        let o = DeckRegistry.shared.liveSource(for: self).map { colorOverride.current(for: $0) } ?? fileColor.override
        return o == .auto ? nil : o.shortLabel
    }

    /// Color ▸ Next Tag Override: the live stream's override when this window shows one, else the file's (colour S5).
    func cycleColorOverride(live: LiveSource?) {
        if let live { colorOverride.cycle(on: live) } else { fileColor.cycle() }
    }

    /// This window's calibration mode (docs/AUDIO_RESAMPLER_DESIGN.md §19.10): the sheet's state and
    /// the run, whose detectors exist only while it listens. Opened from the A/V menu.
    private(set) lazy var calibration = SyncCalibrationModel(deck: self)

    /// What this deck is allowed to do. THE ARBITER OWNS THIS — see `DeckRegistry`.
    @Published fileprivate(set) var gate = DeckGate()

    /// Coalescing flag for `setNeedsWindowTitle`. NOT `@Published`, like everything else here that
    /// no view renders.
    fileprivate var titleUpdateScheduled = false

    /// A human name for this deck, for the message another deck shows while this one holds a
    /// device. FILE ONLY — a deck showing a live stream has no file name (the takeover unloaded
    /// it), so the registry falls back to the name recorded at claim time and then to an honest
    /// "another window". Deliberately NOT a `??` chain at the call site: guessing is what produced
    /// the fallback bugs this stage exists to clean up.
    ///
    /// ⚠️ ONLY WHILE A FILE IS LOADED: `currentURL`, which `stop()` clears. It used to read `engine.metadata`
    /// first, and nothing ever clears that, so after a live takeover — and after the stream ended — the title,
    /// the standing message and the arbiter's log still named the departed file (found in colour S6 L3, BUGS.md).
    /// The URL's last path component IS the name: both metadata producers set `fileName` from it, so reading
    /// the URL alone loses nothing and cannot go stale.
    var displayName: String? {
        engine?.currentURL?.lastPathComponent
    }

    /// The name Export Frame and Share Frame give a frame of this window, without extension (Robbie, 2026-11-15;
    /// `FrameFileName`). A file: "<clip name> <HH-MM-SS-FF>", the clip name being the file's name without its extension
    /// and the timecode the one the transport readout shows at the playhead: the file's source timecode, else the elapsed
    /// time. A stream this deck owns: "<stream name> <date time>", the name being `windowTitle`'s (never a URL). Neither:
    /// nil, and the renderer falls back to "Manifold frame <date time>". The folder (Settings' per-clip folder, item 7) is the
    /// same clip or stream name, made safe for a folder (`FrameFileName.folderName`).
    ///
    /// The playhead, not the captured slot's own PTS: they are the same frame when paused, which is how frames are taken;
    /// during playback the picture can be a frame or two behind the playhead (the render queue's depth).
    /// The picture (picture codes) is PQ or HLG: Share Frame reads "Share Frame (SDR)…" in More, the Share button's tooltip
    /// and, while this is the key deck, the File menu (`SharePictureState`). Set from the renderer (`DeckRegistry.configure`).
    @Published var pictureIsHDR = false {
        didSet {
            guard pictureIsHDR != oldValue, DeckRegistry.shared.keyDeck === self else { return }
            SharePictureState.shared.keyPictureIsHDR = pictureIsHDR
        }
    }

    /// The frame-save banner (docs/BUGS.md, 0.9.6 UI polish item 3): Export Frame's, Export Frame for Support's and Share
    /// Frame's result in this window, shown by `ContentView.frameSaveBanner` and cleared by its timer or close button. Its own
    /// slot, not `engine.playbackNotice`: a save can land while a connection error is showing, and it carries Show in Finder.
    @Published var frameSaveNotice: FrameSaveNotice?

    /// The per-clip folder's fallback sentence (`MetalVideoRenderer.onExportNotice`), which arrives just before the same
    /// export's `onFrameSaved` and is folded into its banner there.
    fileprivate var pendingExportNote: String?

    var frameName: FrameName? {
        if let engine, engine.hasMedia, let url = engine.currentURL {
            let t = engine.currentTime
            let tc = engine.currentSourceTimecode(at: t).map(FrameFileName.timecodeField)
                ?? FrameFileName.elapsedTimecode(seconds: t, rate: engine.metadata?.frameRate ?? 0)
            return .clip(name: url.deletingPathExtension().lastPathComponent, timecodeField: tc)
        }
        if let live = DeckRegistry.shared.liveLabel(for: self) {
            return .stream(name: live, date: Date())
        }
        return nil
    }

    /// What this window is called in the Window menu and in Mission Control.
    ///
    /// ⚠️ THE TITLE BAR IS HIDDEN (`.hiddenTitleBar`), SO NOTHING HERE IS DRAWN IN THE WINDOW.
    /// This exists entirely for the two places macOS shows a window's name anyway — the Window
    /// menu and Mission Control — which is where multi-window navigation actually happens, and
    /// where every window reading "Manifold" made comparing two files harder than it needed to be.
    ///
    /// Three cases for the NAME, in priority order — and the order matters because the first two
    /// can never both hold: a live takeover UNLOADS the file (that is why `displayName` is
    /// documented FILE ONLY). Then one suffix, which is orthogonal to all three.
    ///
    ///   1. A file        → its name, e.g. "shot_042_v3.mov".
    ///   2. A live stream OWNED BY THIS DECK → what the user called it: the NDI source name, or
    ///      the bookmark name they picked. Falls back to the transport ("NDI stream") when the
    ///      connect came from a path that had no name to give — File ▸ Connect to First NDI Source, say.
    ///   3. Neither       → "Manifold". Deliberately the app name and not "Untitled": this is not
    ///      a document app, an empty window is not an unsaved document, and two empty windows
    ///      reading the same thing is exactly as informative as it should be — there is nothing
    ///      to tell them apart by.
    ///
    ///   4. **And whatever the name is, Bypass appends " — Bypass" to it.** §6.1 requires a
    ///      standing marker so nobody judges a picture in Bypass three days after leaving it there,
    ///      and §6.8 found the control-bar badge inheriting the overlay HUD's auto-hide — it is
    ///      only visible while the bar is awake. The Window menu and Mission Control do not
    ///      auto-hide, and **nothing here is drawn over the picture**, which is the constraint this
    ///      placement was chosen under. It is an addition to the badge, not a replacement.
    ///
    ///      ⚠️ Full screen has no marker at all: the title bar is hidden, the control bar
    ///      auto-hides, and the alternative is drawing over the picture. Accepted limit, §6.8.
    ///
    ///   5. **A live stream with a per-source audio offset appends " — A/V +80 ms"**, before any
    ///      Bypass suffix, whenever O ≠ 0 (docs/AUDIO_RESAMPLER_DESIGN.md §19.8). Same reasoning as
    ///      case 4: the control-bar badge hides with the overlay HUD, this does not, and nothing is
    ///      drawn over the picture. Only while this deck owns a live source, so a value left in the
    ///      model after a disconnect never shows. Full screen has no marker: the same accepted limit.
    ///
    ///   6. **A live stream with a colorimetry override in force appends " — Color 2020 PQ"**, before
    ///      the A/V suffix, on every transport, NDI included (docs/COLOR_MANAGEMENT_FINDINGS.md §6.9,
    ///      decision 4). The Color control's yellow hides with the overlay HUD; this does not. Only
    ///      while this deck owns the live source, like case 5.
    ///
    ///   7. **A loaded LUT appends " — LUT name.cube"** after the colour suffix, " (bypassed)" while
    ///      bypassed, with or without a source (colour S6, L3): the LUT stays across sources.
    ///
    /// ⚠️ NEVER A URL, for a stream. A stream path can carry the stream key, and this string goes
    /// into the Window menu, into Mission Control, and into any screenshot of either. That is the
    /// same rule the bookmark rows and the standing message already follow.
    var windowTitle: String {
        let base: String
        if let name = displayName { base = name }
        else if let live = DeckRegistry.shared.liveLabel(for: self) { base = live }
        else { base = "Manifold" }
        return ([base] + titleMarkers.map(\.text)).joined(separator: " — ")
    }

    /// One standing marker: what kind it is, and its words. `titleMarkers` is THE ONE SOURCE OF THE MARKER TEXT (Robbie,
    /// 2026-11-28): the window title joins all of them, the file name overlay (N) shows some of them, in the same words.
    struct TitleMarker: Equatable {
        enum Kind { case color, lut, range, scale, audioOffset, fieldView, comparing, bypass }
        let kind: Kind
        let text: String
    }

    /// The markers after the name, in title order (`windowTitle` cases 4–7 above, and the Range override).
    var titleMarkers: [TitleMarker] {
        var markers: [TitleMarker] = []
        func add(_ kind: TitleMarker.Kind, _ text: String) { markers.append(TitleMarker(kind: kind, text: text)) }
        if let live = DeckRegistry.shared.liveSource(for: self) {
            if let color = colorOverride.titleSuffix(for: live) { add(.color, color) }
        } else if let color = fileColor.titleSuffix {
            // Colour S5: a file's override, in the same words.
            add(.color, color)
        }
        // Colour S6, L3: the window's LUT, on any source and with none — " — LUT name.cube", "(bypassed)".
        if let lutWords = lut.titleSuffix { add(.lut, lutWords) }
        // The Inspector's Range override, while it is not Auto (0.9.6 UI polish item 36): it changes the picture, so it is
        // marked like a color override. A file only; a stream's range has no override here. Words: `RangeOverride.marker`.
        if displayName != nil, let range = engine?.rangeOverride.marker { add(.range, range) }
        // "Same as last window": the picture is drawn larger than 100% (" — Fit 142%"). Its value is written on file
        // change and when a resize ends (`updateScaleMarker`), never per drag tick, so it is stored and not derived.
        if let percent = scalePercent { add(.scale, "Fit \(percent)%") }
        if DeckRegistry.shared.liveLabel(for: self) != nil, audioOffset.isAvailable, audioOffset.sessionMs != 0 {
            add(.audioOffset, LiveAudioOffsetModel.indicator(audioOffset.sessionMs))
        }
        // `chrome` is weak and nil before the window is configured; a nil chrome is the default
        // mode, so an absent marker is the right answer during that gap rather than a guess.
        // Colour S2: during a hold the title says what is being compared, in place of the Bypass
        // marker (the picture is then NOT in the chosen mode). Both come back on release.
        // Interlaced I4: a field view, " — Field 1 (display only)", whatever the display transform (docs/INTERLACED_FINDINGS.md §14).
        if chrome?.fieldViewOffered == true, let fields = chrome?.fieldView.titleSuffix { add(.fieldView, fields) }
        if let held = chrome?.heldDisplayTransform { add(.comparing, "COMPARING: " + held.compareLabel) }
        else if chrome?.displayTransform == .bypass { add(.bypass, "Bypass") }
        return markers
    }

    /// THE INSPECTOR'S RANGE OVERRIDE (0.9.6 UI polish item 36): the engine's setter, then the title, SYNCHRONOUSLY — the
    /// shape of `FileColorOverride.set`, `setDisplayTransform` and the LUT, whose markers pass. The batch 3 attended check
    /// (2026-11-28) found the " — Range: Full (set)" marker missing with only the deferred `engine.$rangeOverride`
    /// subscription driving it (`observeTitleInputs`, which stays as a backstop). Logged so the next check has evidence.
    @MainActor
    func setRangeOverride(_ range: RangeOverride) {
        guard let engine else { return }
        engine.setRangeOverride(range)
        applyWindowTitle()
        NSLog("[RANGE] override → %@ (title marker %@)", range.label,
              titleMarkers.contains { $0.kind == .range } ? "on" : "off")
    }

    /// "SAME AS LAST WINDOW": the fit scale as a whole percent while it is above 100%, else nil. The title's
    /// " — Fit 142%" marker (`titleMarkers`).
    private(set) var scalePercent: Int?

    /// Re-read the fit scale for the title marker. Called on file change (`ContentView`'s source observer) and when a
    /// resize of a window in that mode ends (`WindowSizer.onKeptAreaResized`): never per drag tick, so the title does
    /// not churn the Window menu and Mission Control through a drag. Other modes, an audio-only file and no source
    /// have no marker.
    @MainActor
    func updateScaleMarker() {
        var percent: Int?
        if chrome?.sameAsLastWindow == true, let engine, engine.mediaKind != .audioOnly, let source = engine.displaySize {
            percent = FixedPictureArea.titlePercent(fitScale: sizer.fitScale(source: source))
        }
        guard percent != scalePercent else { return }
        scalePercent = percent
        applyWindowTitle()
    }

    /// Push `windowTitle` at the window, if there is one yet.
    ///
    /// Cheap and idempotent, which is what lets every trigger call it freely: the arbitration pass
    /// (stream connect/disconnect), `register` (the window arriving), and `DeckHostView`'s
    /// subscription to this deck's engine (a file loading or unloading).
    ///
    /// ⚠️ `window?` IS A SILENT DROP, AND THAT IS WHY THE CALLERS ARE SHAPED THE WAY THEY ARE.
    /// A deck exists before its window does — `makeNSView` populates the engine, and only the
    /// later `viewDidMoveToWindow` supplies the NSWindow — so a title derived in that gap has
    /// nowhere to go and vanishes. MEASURED, on the first derivation of every new window:
    ///
    ///     apply deck=8bfdd11c window=nil was=<nowin> want=Manifold meta=<nil> url=<nil>
    ///
    /// That drop is only safe because the window's ARRIVAL is itself a trigger (`register` calls
    /// this synchronously). It must stay that way: an edge-triggered caller alone would consume
    /// the one title change a load produces and lose it, and nothing would re-derive it until the
    /// user next activated the app.
    ///
    /// The equality check is not just tidiness — `NSWindow.title` writes post a change notification
    /// that AppKit acts on, and this is called from an arbitration pass that runs on every service
    /// publish.
    @MainActor
    func applyWindowTitle() {
        let title = windowTitle
        if window?.title != title { window?.title = title }
        // Colour S6, L3: every source edge (a file loading or unloading, a stream connecting or going) passes
        // through here, so this is where "has a source" is noticed. The readout and the scope headers read it
        // (`hasSource`); one colour announcement makes them re-read when it flips.
        let present = hasSource
        if present != lastHasSource {
            lastHasSource = present
            renderer?.sourceColorStateChanged()
        }
    }

    /// Interlaced I4: the file the current scan describes, so a scan for a different file (or none) is a source change.
    private var fieldViewSourceURL: URL?
    /// The last scan the engine published for this window (`.notRead` after an unload). The chain readout's Fields row.
    private(set) var lastSourceScan: SourceScan?

    /// Interlaced I4 (docs/INTERLACED_FINDINGS.md §14): the engine published this window's scan (at load, restated on the
    /// libav path, `.notRead` at unload). Says whether the field views are offered and against which field order, and
    /// **returns the view to Weave on every source change** (§14.2 decision 5), so a view never carries over to a file
    /// nobody chose it for. The renderer is told from here and from `DeckRegistry.setFieldView`, nowhere else.
    func noteSourceScan(_ scan: SourceScan) {
        lastSourceScan = scan
        guard let chrome else { return }
        let url = scan == .notRead ? nil : engine?.currentURL
        let offered = FieldView.offered(scan)
        let sourceChanged = url == nil || url != fieldViewSourceURL
        fieldViewSourceURL = url
        if chrome.fieldViewOffered != offered { chrome.fieldViewOffered = offered }
        if chrome.fieldOrder != scan.fieldOrder { chrome.fieldOrder = scan.fieldOrder }
        if (sourceChanged || !offered), chrome.fieldView != .weave {
            print("[FIELDS] the source changed — the window returns to Weave")
            chrome.fieldView = .weave
        }
        renderer?.setFieldView(chrome.fieldView, order: scan.fieldOrder)
        DisplayTransformMenuState.shared.setNeedsRefresh()
        NotificationCenter.default.post(name: Self.fieldViewDidChange, object: self)
        applyWindowTitle()
    }

    /// Posted (object: the deck) when this window's field view, or whether it is offered, may have changed.
    static let fieldViewDidChange = Notification.Name("WindowDeck.fieldViewDidChange")

    /// Colour S6, L3: this window shows a source — a file, or a live stream it owns. **Not** "the renderer has
    /// colour codes": an untagged file and a cleared deck both hold nil codes. With no source the chain readout
    /// and the scope headers say "no source", and name no LUT output space (§6.11, L2's open item).
    /// A released live stream is no source even before the arbiter lets go of it (`liveSourceWasReleased`).
    var hasSource: Bool {
        engine?.currentURL != nil
            || (DeckRegistry.shared.liveSource(for: self) != nil && renderer?.liveSourceWasReleased != true)
    }
    private var lastHasSource: Bool?

    /// This window shows a source AND that source reaches the renderer: a video file or a live stream, and not a still
    /// or an audio-only file. It is what frame export and every colour control ask, and the scopes unless the renderer
    /// holds a still's frame (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §3.2). `hasSource` is true for both, because `currentURL`
    /// is set.
    var hasPicture: Bool { hasSource && engine?.mediaKind.feedsRenderer != false }

    /// The display modes can act: there is a picture to transform. A still and an audio-only file publish a shape for
    /// the window sizer, so `displaySize` alone no longer says so.
    var colorControlsEnabled: Bool { engine?.displaySize != nil && engine?.mediaKind.feedsRenderer != false }

    /// The raster sizes can act: there is a picture to size to. They are window geometry, so a still has them. An
    /// audio-only file does not: a percentage of nothing is false (§3.3, §5.2).
    var rasterControlsEnabled: Bool { engine?.displaySize != nil && engine?.mediaKind != .audioOnly }

    /// Coalesce a title re-derivation onto the next main-actor turn.
    ///
    /// ⚠️ THE HOP IS REQUIRED, NOT TIDINESS. `@Published` fires its publisher from `willSet` — the
    /// subscriber runs BEFORE the new value is stored. Applying the title synchronously inside
    /// such a sink reads the PREVIOUS `currentURL`/`metadata` and writes a title one edge stale,
    /// which is the same class of bug as writing nothing. Same reason, and the same idiom, as
    /// `DeckRegistry.setNeedsArbitration`.
    ///
    /// The coalescing also collapses the three publishes one load produces (`currentURL`, then
    /// `hasMedia`, then `metadata` a moment later) into a single write.
    @MainActor
    func setNeedsWindowTitle() {
        guard !titleUpdateScheduled else { return }
        titleUpdateScheduled = true
        Task { @MainActor [weak self] in
            self?.titleUpdateScheduled = false
            self?.applyWindowTitle()
        }
    }

    /// TRUE only when this deck is positively identifiable as a NON-front window while another
    /// registered deck IS front.
    ///
    /// ⚠️ THE CONSERVATIVE DIRECTION IS LOAD-BEARING — read `DeckRegistry.frontmostDeckWindow`
    /// before changing it. This answers "is some OTHER deck definitely in front", not "am I key".
    /// The naive form (`window === NSApp.keyWindow`) is wrong for the single-window case that is
    /// 99% of use: a Finder double-click that launches or reactivates the app can arrive before
    /// the window is key, so the naive test would report the ONE open window as a background deck
    /// and silently suppress autoplay on the app's most common path.
    var isBackgroundDeck: Bool {
        guard let window else { return false }                        // no identity → never assume
        guard let front = DeckRegistry.shared.frontmostDeckWindow else { return false }
        return front !== window
    }

    /// Autoplay for a load originating in THIS window: the user's preference, suppressed when this
    /// deck is demonstrably not the front one OR when its transport is gated (another deck owns a
    /// device — loading a file to inspect it is legitimate, starting it playing is not).
    var shouldAutoplayOnLoad: Bool {
        Preferences.shared.autoplayOnLoad && !isBackgroundDeck && gate.transportEnabled
    }

    /// Nothing here has media or a stream of its own — the state that makes a window a candidate
    /// for re-use when a Finder open arrives. `drivesDevices` folds in "and no stream is showing
    /// here", so a window displaying NDI is never treated as empty.
    var isEmptyDeck: Bool {
        guard let engine else { return false }
        if engine.hasMedia { return false }
        if gate.drivesDevices, LiveSource.connected != nil { return false }
        return true
    }

    /// Load a file INTO THIS DECK, honouring its own autoplay gate. Exists so a call site holding
    /// one deck can load into ANOTHER (the `.onOpenURL` window re-use) without `engine` having to
    /// leave this file — the whole point of the registration seam is that nothing outside it wires
    /// itself to a deck's internals.
    func load(url: URL) {
        guard !hasClosed else {
            NSLog("%@", "[OPEN] not loading \(url.lastPathComponent) — its window has closed")
            return
        }
        SessionPaths.note(url)   // for the diagnostics redactor (privacy P1)
        engine?.load(url: url, autoplay: shouldAutoplayOnLoad)
    }

}

// MARK: - The registry / arbiter

/// Every open deck, which one may play, and which one holds the app-wide device hooks.
@MainActor
final class DeckRegistry {

    static let shared = DeckRegistry()

    /// Weak by design — see the LIFETIME note in the file header.
    private struct Entry {
        weak var deck: WindowDeck?
        weak var window: NSWindow?
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    /// A recorded device claim. `label` is what to CALL the claimant in the standing message when
    /// it has no file name (a stream-owning deck does not) — the source or bookmark name, supplied
    /// by the call site that knows it. Never a URL: a stream path can carry the stream key.
    private struct Claim {
        let deck: ObjectIdentifier
        let label: String?
        /// Set the first time the device is observed LIVE. Until then the claim is PENDING: a
        /// stream connect is asynchronous (SRT's can be ~8 s of connect plus analysis), and a
        /// device that is not live yet must still block a second deck from claiming it, or the
        /// connect window is exactly the hole a broadcast output could be stolen through.
        var confirmedLive: Bool
    }

    private var claims: [ExclusiveDevice: Claim] = [:]

    /// The deck whose transport is live. One at a time, by construction.
    private var activeDeckID: ObjectIdentifier?

    /// The owner as of the previous pass, so the pass that observes ownership ENDING can pause
    /// everything exactly once. "Releasing the device pauses everything; nothing auto-resumes."
    private var previousOwnerID: ObjectIdentifier?

    /// The deck currently holding the app-wide device hooks. Weak: if its window closes without a
    /// clean deregistration, this goes nil rather than resurrecting a dead deck.
    private weak var hostDeck: WindowDeck?

    /// The last DECK window to become key. Survives app deactivation on purpose: `NSApp.keyWindow`
    /// is nil while the app is in the background, and a colourist ⌘-Tabbing away to check a note
    /// must not lose playback. This is the memory that makes "keep the active deck on resign" work
    /// without an observer that has to do anything.
    private weak var keyDeckWindow: NSWindow?

    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []

    /// One-shot launch work that belongs to the APP, not to whichever deck registered first.
    private var hasRunLaunchTasks = false

    /// Set for the duration of one pass to expire claims that never went live. See `Claim`.
    private var lapsePendingClaims = false
    private var lapseTask: Task<Void, Never>?

    /// How long a claim may stay PENDING before it lapses. Bounded rather than indefinite: a
    /// connect that silently fails (NDI logs and gives up; it publishes no failure state) would
    /// otherwise leave every other deck's device controls disabled forever, naming a stream that
    /// never arrived. Comfortably longer than the slowest real connect — SRT's worst case is ~3 s
    /// of connect plus ~5 s of `avformat_find_stream_info`.
    private static let claimGracePeriod: Duration = .seconds(20)

    private var arbitrationScheduled = false

    private init() {
        // BELT AND BRACES. `viewDidMoveToWindow(nil)` is the primary deregistration path and it is
        // the one that fires in practice, but it depends on AppKit tearing the view hierarchy down
        // in the order we expect. A window close is unambiguous, so observe it too; `deregister`
        // is idempotent, so whichever arrives first wins and the second is a no-op.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                // A CLOSE, not just a deregistration: mark the deck before it leaves the registry, so a load
                // still on its way to it (a deferred `.onOpenURL`) finds it closed. See `WindowDeck.hasClosed`.
                DeckRegistry.shared.entries[ObjectIdentifier(window)]?.deck?.hasClosed = true
                DeckRegistry.shared.deregister(window: window)
            }
        })

        // ── HOW THE APP LEARNS WHICH WINDOW IS ACTIVE ──────────────────────────────────────
        //
        // `NSWindow.didBecomeKeyNotification`, filtered through the registry. NOT SwiftUI's
        // mechanisms: `@Environment(\.controlActiveState)` reports `.inactive` for EVERY window
        // when the application deactivates, including the one that was key, so you cannot recover
        // which deck to make playable on reactivation; `.focusedSceneValue` inherits the same
        // ambiguity.
        //
        // ⚠️ THE RULE IS A LOOKUP, NOT AN EXCEPTION LIST. This notification also fires for the
        // About window, the Settings window, the NSOpenPanels in `presentCaptionPicker()` and the
        // Preferences export-folder picker, and the GuidesPanel popover (NSPopover is backed by a
        // window that can take key). If the window is NOT a registered deck we do NOTHING AT ALL —
        // which handles every auxiliary window present and future, and gives the right UX for
        // free: opening Settings or a file picker does not pause your playback. Filtering by class
        // or title would be a bug farm.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                let registry = DeckRegistry.shared
                guard registry.entries[ObjectIdentifier(window)] != nil else { return }
                registry.keyDeckWindow = window
                // File ▸ Share Frame…'s "(SDR)" follows the key deck's picture (Robbie, 2026-11-15).
                SharePictureState.shared.keyPictureIsHDR = registry.entries[ObjectIdentifier(window)]?.deck?.pictureIsHDR ?? false
                // ── WHERE THE SIZE CONSTRAINT IS INSTALLED, AND WHY HERE ──────────────────
                //
                // Taking `window.delegate` during SwiftUI's scene setup makes SwiftUI TEAR THE SCENE
                // DOWN — measured on the document-launch path, where the window then never comes on
                // screen at all (the isolation test is written up in the WindowSizer header).
                // Becoming key is the earliest moment that is demonstrably past setup, and the hop
                // gives AppKit's own key-window handling the turn it is in the middle of. Idempotent,
                // so every later activation is a no-op.
                if let keyDeck = registry.entries[ObjectIdentifier(window)]?.deck {
                    Task { @MainActor in
                        guard keyDeck.window === window else { return }
                        keyDeck.sizer.installConstraint()
                    }
                }
                // ⚠️ DEFERRED, NOT DIRECT — see `setNeedsArbitration`. This notification is
                // delivered by AppKit pumping its event queue, and at launch that pump is nested
                // inside SwiftUI installing the scene, so a direct pass publishes `gate` into a
                // view that is mid-update. MEASURED: this was one of the app's launch-time
                // "Publishing changes from within view updates" emissions, with
                // `applyArbitration` called from this very closure.
                registry.setNeedsArbitration()
            }
        })

        // APP REACTIVATION: re-derive from `NSApp.keyWindow`. Deferred one turn because key status
        // is not necessarily settled at the moment this fires.
        //
        // There is deliberately NO `didResignActiveNotification` observer, and that absence IS the
        // handling: `keyDeckWindow` is a stored reference that outlives deactivation, so the
        // active deck simply persists across a ⌘-Tab. An observer here could only do the wrong
        // thing (recompute from a nil `keyWindow` and drop the active deck).
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { DeckRegistry.shared.setNeedsArbitration() }
        })

        // A DEVICE CAN GO AWAY WITHOUT ANYONE ASKING — a stream drops, a card is unplugged, a
        // start fails and reverts. Those are the transitions no call site reports, so observe the
        // services themselves and let the ordinary pass reconcile. Deferred one turn because
        // `objectWillChange` fires BEFORE the value lands, and the pass reads the value. Written
        // out four times rather than looped over `[any ObservableObject]`: the protocol's
        // publisher is an associated type, so an existential cannot be asked for it.
        let needsPass: () -> Void = { [weak self] in
            MainActor.assumeIsolated { self?.setNeedsArbitration() }
        }
        DeckLinkService.shared.objectWillChange.sink { _ in needsPass() }.store(in: &cancellables)
        NDIService.shared.objectWillChange.sink { _ in needsPass() }.store(in: &cancellables)
        WHEPClient.shared.objectWillChange.sink { _ in needsPass() }.store(in: &cancellables)
        SRTClient.shared.objectWillChange.sink { _ in needsPass() }.store(in: &cancellables)

        // ── THE SOFT-RETIREMENT SEAM, INSTALLED ONCE AT APP SCOPE ─────────────────────────
        //
        // These used to be per-host closures capturing ONE engine and calling `stop()` on it. Both
        // halves were wrong under the multi-window model: reaching one engine left every other
        // deck playing into a renderer it no longer owned, and `stop()` is a full UNLOAD that
        // destroys the paused frame, scopes, inspector and frame export the model promises
        // non-owning decks keep. They capture no engine at all now — the registry decides, per
        // deck, which verb applies. See `liveStreamWillActivate`.
        //
        // `[weak self]` and not `DeckRegistry.shared`: these are installed from inside `shared`'s
        // own initializer, and reaching back through the static there is re-entrant.
        let willActivate: () -> Void = { [weak self] in
            MainActor.assumeIsolated { self?.liveStreamWillActivate() }
        }
        NDIService.shared.onWillActivateStream = willActivate
        WHEPFrameRouter.shared.onWillActivateStream = willActivate
        SRTFrameRouter.shared.onWillActivateStream = willActivate
        // HLS installs it on the CLIENT, not on a router, because it has no router: a pull source
        // has no frame-delivery object between the transport and the renderer — `HLSClient` pulls
        // on the display tick and enqueues in the same call. NDI is the same shape and for the same
        // reason its hook is on `NDIService`. Same closure, same guarantee: the deck losing the
        // display gets a full `stop()`, so no departed file's duration, end timecode, aspect,
        // colour tags or clean aperture can stand behind the stream — and every other deck merely
        // yields its transport and keeps its paused frame, scopes and inspector.
        HLSClient.shared.onWillActivateStream = willActivate

        // ── AND THE SAME SEAM FOR THE PICTURE'S SHAPE ─────────────────────────────────────
        //
        // ONE hook, not three, because `LiveSource` guarantees one live source at a time and the
        // hooks above guarantee one deck it displays in — so there is exactly one live frame size
        // in existence. `LiveDisplaySize` holds the latch and the thread discipline (it is called
        // from the render thread, a decode queue and a session thread); this end knows which deck
        // it belongs to, which is the half no transport can answer.
        LiveDisplaySize.shared.onChange = { [weak self] format in
            MainActor.assumeIsolated { self?.liveDisplayFormatChanged(format) }
        }
    }

    /// A live source stated its frame size (or lost it). Goes to the HOST deck — the one whose
    /// renderer the routers point at, i.e. the window the stream is actually in — for the same
    /// reason `liveStreamWillActivate` picks that deck to `stop()`. Every other deck's engine
    /// describes its own file and must not be told about somebody else's stream.
    ///
    /// A no-op when there is no host deck — there is no window for the size to be about. The latch
    /// does NOT re-publish an unchanged size, so a deck adopting the hooks mid-stream is seeded
    /// from `LiveDisplaySize.current` in `attachDeviceHooks` rather than waiting for a change that
    /// may never come.
    /// ⚠️ TWO CONSUMERS OF ONE LATCH, AND THEY WANT DIFFERENT HALVES OF IT.
    ///
    /// The ENGINE wants the shape only — it feeds `videoAspect`, the framing guides, the caption
    /// rect and the window's aspect lock, none of which have any use for a cadence. The DECKLINK
    /// SERVICE wants both, because an output display mode is a (family, rate) pair and it cannot
    /// resolve one from a raster alone.
    ///
    /// Splitting here, at the one place that already knows which deck the stream belongs to, is why
    /// neither consumer needed a second seam: the transports still publish one value, once.
    private func liveDisplayFormatChanged(_ format: LiveVideoFormat?) {
        hostDeck?.engine?.setLiveDisplaySize(format?.size)
        // The card follows the LIVE source's format the same way it follows a file's — which,
        // until this line existed, it simply never did. See `DeckLinkService.liveFormatChanged`.
        DeckLinkService.shared.liveFormatChanged(format)
    }

    // MARK: Frontmost

    /// The front window AMONG REGISTERED DECKS, or nil when the question is unanswerable or
    /// meaningless.
    ///
    /// Returns nil in three cases, and each nil is a deliberate "don't suppress anything":
    ///   * fewer than two decks — a lone window can never be "a background window";
    ///   * the key/main window is not a deck (Settings, About, an NSOpenPanel, a popover) — the
    ///     user is in a panel, which says nothing about which DECK is front;
    ///   * nothing is key or main at all (the app is in the background, e.g. a Finder open
    ///     arriving at a launch).
    ///
    /// AppKit's key window is checked first and its main window second: a Manifold window that is
    /// front while a panel holds key still reads as main, which is the answer we want.
    var frontmostDeckWindow: NSWindow? {
        prune()
        guard entries.count > 1 else { return nil }
        let deckWindows = entries.values.compactMap(\.window)
        if let key = NSApp.keyWindow, deckWindows.contains(where: { $0 === key }) { return key }
        if let main = NSApp.mainWindow, deckWindows.contains(where: { $0 === main }) { return main }
        return nil
    }

    /// THE DECK A MENU COMMAND APPLIES TO — the key window's, by the same four-fallback lookup the
    /// arbiter uses to decide which deck may play (`keyDeckID`, whose doc comment explains why each
    /// fallback exists). Deliberately the same lookup and not a private `NSApp.keyWindow` test: a
    /// menu item that acted on a different window from the one the transport belongs to would be a
    /// second, quieter answer to "which window is the user in".
    var keyDeck: WindowDeck? {
        prune()
        return deck(for: keyDeckID())
    }

    /// At least one player window is open and on screen. Help ▸ Export Diagnostics… opens a window to present its sheet in
    /// when there is none (docs/BUGS.md, 0.9.6 UI polish item 35). `isVisible`, not just a live entry: a closed SwiftUI
    /// window can outlive its close for a moment before `prune` sees it go.
    var hasVisibleDeckWindow: Bool {
        prune()
        return entries.values.contains { $0.window?.isVisible == true }
    }

    /// Set the KEY window's raster size — the View menu's action.
    ///
    /// The write goes to that window's own `WindowChrome`, which is the single owner of the value;
    /// everything downstream (the window's geometry, the readout, the menu's checkmark) follows from
    /// the publish, exactly as it does when the state changes for any other reason. Nothing is
    /// duplicated here and no geometry is computed here.
    func setRasterSize(_ size: RasterSize) {
        guard let chrome = keyDeck?.chrome else { return }
        chrome.rasterSize = size
    }

    /// ── THE ONE MUTATOR OF A WINDOW'S DISPLAY TRANSFORM — Phase 2a, §6.4 ────────────────────
    ///
    /// The Color menu's action, and the function a Phase 2b control-bar pulldown must call too.
    ///
    /// ⚠️ **IT WRITES BOTH THE STATE AND THE RENDERER, WHICH IS NOT HOW `setRasterSize` ABOVE
    /// WORKS — AND THE ASYMMETRY IS FORCED.** Every other per-window value reaches its consumer by
    /// `ContentView` observing the `@Published` and forwarding it. That is the better pattern and
    /// it is not available here: `ContentView`'s modifier chain is AT the Swift type-checker's
    /// limit, and adding one more `.onChange` fails the build with "unable to type-check this
    /// expression in reasonable time" — measured, twice, while building this. The same constraint
    /// is already documented on `transportKeys.attach` in that file's `.onAppear`.
    ///
    /// So the forward happens here, where this deck's `chrome` and `renderer` are both already in
    /// hand. `chrome` remains the single OWNER — the menu's checkmark and any future readout
    /// derive from it, never from the renderer's mirror.
    ///
    /// ⚠️ **THE CONSEQUENCE, AND IT IS THE THING TO GET RIGHT:** a write to
    /// `chrome.displayTransform` that does not come through this function will change the
    /// checkmark and NOT the picture. There is no observer to catch it. If that ever becomes
    /// likely, the fix is to break up `ContentView`'s body far enough to afford the `.onChange`,
    /// not to add a second forwarding path.
    ///
    /// ⚠️ KEY WINDOW, NOT ALL WINDOWS. §6.3 chose per-window precisely so "what the client sees"
    /// and "what the file is" can sit side by side, and an app-wide write would delete the
    /// comparison this control exists to make.
    /// - Parameter deck: the window to act on. **nil means the key deck**, which is what the Color
    ///   menu wants — a menu command has no window in scope. The control-bar pulldown passes its
    ///   own deck instead: it is physically inside one window, so the target is not in question,
    ///   and naming it removes any dependence on what `NSApp.keyWindow` reports while an `NSMenu`
    ///   is tracking. Both routes still land here, which is what the §6.7 constraint requires —
    ///   the constraint is that there is ONE mutator, not that it can only ever mean the key deck.
    ///
    /// - Parameter temporary: **colour S2, hold-to-compare.** `true` shows `mode` WITHOUT choosing
    ///   it: `chrome.displayTransform` (the checkmark, the pulldown, the label) does not move, and
    ///   `chrome.heldDisplayTransform` carries the mode being shown. Passing the CHOSEN mode with
    ///   `temporary: true` ends the hold. Still this one function, so the §6.7 constraint holds for
    ///   the hold too: the renderer is only ever told from here.
    func setDisplayTransform(_ mode: DisplayTransformMode, on deck: WindowDeck? = nil, temporary: Bool = false) {
        guard let deck = deck ?? keyDeck, let chrome = deck.chrome else { return }
        if temporary {
            let held: DisplayTransformMode? = (mode == chrome.displayTransform) ? nil : mode
            guard chrome.heldDisplayTransform != held else { return }
            chrome.heldDisplayTransform = held
            deck.renderer?.setDisplayTransform(held ?? chrome.displayTransform)
            // No `DisplayTransformMenuState` refresh: the checkmark reads the CHOSEN mode, which a
            // hold does not change.
            deck.applyWindowTitle()
            return
        }
        // A real choice ends any hold in progress.
        chrome.heldDisplayTransform = nil
        chrome.displayTransform = mode
        // The renderer re-presents the current frame itself, so this reaches a PAUSED picture —
        // see `MetalVideoRenderer.setDisplayTransform`, and the 2026-08-11 first-frame entry in
        // docs/BUGS.md for why a re-present rather than a redraw is what is required.
        deck.renderer?.setDisplayTransform(mode)
        DisplayTransformMenuState.shared.setNeedsRefresh()
        // The Bypass marker in the window title — `windowTitle` case 4. SYNCHRONOUS, and
        // deliberately NOT `setNeedsWindowTitle()`: that hop exists because `@Published` fires from
        // `willSet`, so a title derived inside such a sink reads the PREVIOUS value. This is not a
        // sink — the assignment above has already completed and `chrome.displayTransform` reads the
        // new mode here. Coalescing it would only delay the marker by a runloop turn.
        deck.applyWindowTitle()
    }

    /// ── THE ONE MUTATOR FOR A WINDOW'S FIELD VIEW (interlaced I4, docs/INTERLACED_FINDINGS.md §3, §14) ──────────────
    ///
    /// `setDisplayTransform`'s shape and its reason: writes the owning `WindowChrome` and forwards to that deck's renderer,
    /// so the menu check, the pulldown and the picture cannot disagree. A direct write to `chrome.fieldView` would move the
    /// control and NOT the picture. The only other writer is the deck's source-change reset (`noteSourceScan`).
    /// - Parameter deck: the window; nil means the key deck (the Color menu).
    func setFieldView(_ view: FieldView, on deck: WindowDeck? = nil) {
        guard let deck = deck ?? keyDeck, let chrome = deck.chrome else { return }
        // Offered only for a woven interlaced file (§14.2 decision 4); anything else stays Weave.
        let view = chrome.fieldViewOffered ? view : .weave
        guard chrome.fieldView != view else { return }
        chrome.fieldView = view
        deck.renderer?.setFieldView(view, order: chrome.fieldOrder)
        DisplayTransformMenuState.shared.setNeedsRefresh()
        NotificationCenter.default.post(name: WindowDeck.fieldViewDidChange, object: deck)
        deck.applyWindowTitle()
    }

    // MARK: - Opening a file

    /// ── THE ONE PLACE A USER-INITIATED OPEN DECIDES WHICH WINDOW GETS THE FILE ──────────────
    ///
    /// Present the open panel and act on the result. Called from the control bar's folder button,
    /// the empty state's Open… pill, and File ▸ Open… (⌘O) — `deck` is the window the user invoked
    /// it from, or nil from the menu, where the key deck is the answer.
    ///
    /// `NSOpenPanel` and not SwiftUI's `.fileImporter`, now that there are three call sites and one
    /// of them is a menu command in the App scene with no view state to bind a `isPresented` to.
    /// It is also the app's established idiom for a picker that must work from anywhere — the
    /// export-folder picker and the caption picker both use it, and the caption picker's comment
    /// records why. Application-modal, so it is safe with several windows open.
    func presentOpenPanel(from deck: WindowDeck?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a file"
        // Measured conformance: .mov/.mp4/.mxf/.mkv/.avi/.m4v/.r3d conform to `public.movie`, and .wav/.aif/.mp3/.m4a to
        // `public.audio` and to neither `.movie` nor `.image`.
        panel.allowedContentTypes = [.movie, .image, .audio]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openFromUserAction(url, preferring: deck)
    }

    /// Route a chosen file to a window. THE ORDER OF THE TWO RULES IS THE WHOLE POLICY:
    ///
    ///   1. **AN EMPTY WINDOW IS ALWAYS RE-USED, whatever the preference says.** "A new window"
    ///      cannot mean "leave this blank one sitting behind a new blank one" — nobody has ever
    ///      wanted the stray, and a preference that produced one would read as a bug rather than as
    ///      a setting. This is the same rule `.onOpenURL` applies to a Finder double-click.
    ///   2. Otherwise the preference decides: replace this window's content, or stand up a second
    ///      deck beside it.
    ///
    /// A DROP DOES NOT COME THROUGH HERE — see `load(_:into:)`. A drop names its own target and must
    /// not be second-guessed by a preference about menus.
    func openFromUserAction(_ url: URL, preferring deck: WindowDeck?) {
        let target = deck ?? keyDeck

        // RULE 1.
        if let target, target.isEmptyDeck {
            load(url, into: target)
            return
        }

        // RULE 2.
        let destination = OpenDestination(
            rawValue: UserDefaults.standard.string(forKey: OpenDestination.defaultsKey) ?? ""
        ) ?? .thisWindow

        switch destination {
        case .thisWindow:
            guard let target else { openInNewWindow(url); return }   // no window at all to load into
            load(url, into: target)
        case .newWindow:
            openInNewWindow(url)
        }
    }

    /// Load a file into ONE NAMED DECK. The explicit path: a drop onto a window's picture, and the
    /// destination every branch above eventually reaches.
    ///
    /// Retires that deck's live source first, for the reason the file importer always has: a stream
    /// still pushing into the renderer while a file's frame pump starts is the double-source flash.
    /// `retireLiveIfOwned` is a no-op for a deck that owns nothing, and specifically leaves ANOTHER
    /// window's stream alone.
    func load(_ url: URL, into deck: WindowDeck) {
        retireLiveIfOwned(by: deck)
        deck.load(url: url)                       // honours that deck's own autoplay gate
        deck.window?.makeKeyAndOrderFront(nil)
    }

    /// Stand the file up in a NEW window, through LaunchServices.
    ///
    /// ⚠️ THE ROUND TRIP IS DELIBERATE, NOT LAZINESS. Opening the URL against this app's own bundle
    /// delivers it to `ContentView.onOpenURL` — which is where SwiftUI creates the window, and where
    /// the empty-window re-use already lives. Doing it any other way (a second `openWindow` scene id
    /// plus a hand-off of the pending URL) would be a SECOND way to open a file into a new window,
    /// with its own copy of the re-use rule to keep in step.
    ///
    /// `withApplicationAt: Bundle.main.bundleURL` and NOT the one-argument `open(_:)`, which would
    /// hand the file to whatever app the SYSTEM prefers for it — usually QuickTime Player.
    private func openInNewWindow(_ url: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                NSLog("%@", "[OPEN] new-window open failed — \(error.localizedDescription)")
            }
        }
    }

    // MARK: Registration

    /// Register a deck's window and configure it. Idempotent for a window already registered to
    /// the same deck (a re-entrant `viewDidMoveToWindow` re-runs the wiring harmlessly — every
    /// assignment in `configure` is a plain overwrite of a per-window value).
    fileprivate func register(_ deck: WindowDeck, window: NSWindow) {
        prune()
        deck.window = window
        // ⚠️ SYNCHRONOUS, AND BEFORE ANYTHING ELSE THAT COULD RETURN EARLY. This is the moment the
        // deck acquires somewhere to put a title, and it is the ONLY moment that recovers a title
        // derived while `window` was still nil — see the drop documented on `applyWindowTitle`.
        // The deferred arbitration pass at the bottom of this function would also get there, but a
        // turn later and only for as long as that pass keeps being scheduled; the title of a window
        // that has just appeared should not depend on either.
        deck.applyWindowTitle()
        entries[ObjectIdentifier(window)] = Entry(deck: deck, window: window)
        // BEFORE `configure`: the sizer learns which window it governs here, so every PROGRAMMATIC
        // resize works from the moment the deck exists. It deliberately does NOT take the window's
        // delegate here — doing so during scene setup tears the scene down (MEASURED; see the
        // WindowSizer header). That happens on the first key notification below.
        deck.sizer.bind(to: window)
        configure(deck)
        // DEFERRED, NOT INLINE: this runs inside `viewDidMoveToWindow`, which can land in a SwiftUI
        // update pass, and the pass publishes `gate`. One main-actor turn also lets the new window
        // become key first, which is the same ordering the autoplay gate needs.
        setNeedsArbitration()
    }

    /// Drop a window's deck. Safe to call for a window that was never registered.
    ///
    /// ⚠️ THE OWNING WINDOW CLOSING IS THE CASE THAT BITES. If a deck closes while holding DeckLink
    /// output or a live stream, doing nothing leaves the device claimed, the singletons' `weak var
    /// renderer` nil, the card falling to neutral black — and every surviving window still
    /// transport-disabled, naming a window that no longer exists. So the device is RELEASED here,
    /// synchronously, before anything else. Everything is then left PAUSED: the next key window
    /// becomes the active deck so its transport is enabled, but nothing auto-promotes to playing.
    fileprivate func deregister(window: NSWindow) {
        guard let entry = entries.removeValue(forKey: ObjectIdentifier(window)) else { return }
        entry.deck?.window = nil

        // Hand the window delegate back to SwiftUI and drop our reference to it — symmetric with the
        // `bind` in `register` and the `installConstraint` on first key. It belongs here rather than
        // only in the sizer's deinit, because the deck outlives this call by however long SwiftUI
        // holds its `@StateObject`, and a proxy left in the chain is a delegate message going to an
        // object that no longer speaks for any window. (The deinit is still needed as well: this
        // reference to the deck is WEAK, so a deck that dies before deregistering never gets here.)
        //
        // ⚠️ ON THE NEXT TURN, NOT NOW. This runs inside `NSWindow.willCloseNotification`, and this
        // observer was registered at launch, before any window's delegate — so it runs FIRST. Handing
        // the slot back here re-registers the delegate mid-post: AppKit drops the proxy's observation,
        // and an observer added during a post does not receive it, so SwiftUI's own delegate never got
        // `windowWillClose:`, never retired its window controller, and the window, its view graph and
        // its FrameEngine all stayed alive (MEASURED 2026-10-21, a window that had been key). Deferred,
        // the proxy is still in place for this close and forwards it to SwiftUI. `detach()` tolerates
        // a window that has gone in the meantime (its reference is weak).
        if let sizer = entry.deck?.sizer {
            DispatchQueue.main.async { sizer.detach() }
        }

        if let deck = entry.deck {
            let id = ObjectIdentifier(deck)
            for (device, claim) in claims where claim.deck == id {
                NSLog("%@", "[ARBITER] owning window closed while holding \(device.label) — releasing it")
                device.release()
                claims[device] = nil
            }
        }

        // The hooks must not stay pointed at a dead deck even for one turn — the arbitration pass
        // below is deferred, and a live audio tap on a departing engine is not something to carry
        // across a main-actor hop.
        if hostDeck === entry.deck { detachDeviceHooks(from: hostDeck); hostDeck = nil }

        setNeedsArbitration()
    }

    private func prune() {
        entries = entries.filter { $0.value.window != nil && $0.value.deck != nil }
    }

    private func deck(for id: ObjectIdentifier?) -> WindowDeck? {
        guard let id else { return nil }
        return entries.values.compactMap(\.deck).first { ObjectIdentifier($0) == id }
    }

    // MARK: Per-deck wiring (runs for EVERY window)

    /// Wire one deck's engine to its own renderer. Purely per-window — nothing here touches
    /// app-wide state, so every deck runs it and no deck can disturb another.
    ///
    /// This is the half that was ALREADY correct per window before stage 1 and merely could not
    /// take effect: with one shared engine, `engine.onVideoFrame` is a single-assignment closure,
    /// so the second window to run `.onAppear` repointed the shared engine's video tee at its own
    /// Metal renderer and the FIRST window's picture froze. One engine per deck makes these
    /// assignments correct by construction.
    private func configure(_ deck: WindowDeck) {
        guard let engine = deck.engine else { return }

        // Apply persisted volume (mute is not persisted — starts unmuted). Per deck: each engine
        // has its own output gain. See the volume note in docs/MULTIWINDOW_FINDINGS.md.
        engine.setVolume(Float(Preferences.shared.playbackVolume))

        guard let renderer = deck.renderer else { return }

        // The renderer reads the engine for its clock, pause state and range/chroma flags. Strong
        // captures are correct HERE and only here: the renderer and the engine are both owned by
        // the same window and die together, and the reverse edge (engine → renderer, below) is
        // weak, so there is no cycle.
        renderer.clock = { engine.currentSyncTime().seconds }
        renderer.isPausedProvider = { engine.isPausedNow() }
        renderer.isFullRangeProvider = { engine.currentEffectiveIsFullRange() }
        renderer.chromaConventionProvider = { engine.currentChromaConventionRaw() }
        // Export Frame's and Share Frame's file name (Robbie, 2026-11-15). Both capture on the main thread; anywhere else the
        // renderer's own fallback name is used rather than reading main-actor state off it.
        renderer.frameNameProvider = { [weak deck] in
            guard Thread.isMainThread else { return nil }
            return MainActor.assumeIsolated { deck?.frameName }
        }
        // Share Frame's "(SDR)" titles follow the PICTURE's transfer (Robbie, 2026-11-15).
        deck.pictureIsHDR = renderer.pictureIsHDR
        renderer.onPictureCodesChanged = { [weak deck, weak renderer] in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { deck?.pictureIsHDR = renderer?.pictureIsHDR ?? false }
        }
        // An export that could not use the per-clip folder says so in this window's banner (item 7): as the second sentence
        // of the save's own banner, which follows at once (0.9.6 UI polish item 3).
        renderer.onExportNotice = { [weak deck] text in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { deck?.pendingExportNote = text }
        }
        // Every save ends in a banner: the file's name and Show in Finder, or why it failed (0.9.6 UI polish item 3).
        renderer.onFrameSaved = { [weak deck] notice in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated {
                guard let deck else { return }
                deck.frameSaveNotice = notice.adding(note: deck.pendingExportNote)
                deck.pendingExportNote = nil
            }
        }

        // …and the engine feeds this window's renderer, and only this one.
        engine.onVideoFrame = { [weak renderer] sb in renderer?.enqueue(sb) }
        engine.onFlush = { [weak renderer] in renderer?.flush() }
        // The gate too: a still has no playback position. The held picture changes now, the gate on the next turn.
        engine.onMediaKindChanged = { [weak self] in
            self?.updateHeldPicture()
            self?.setNeedsArbitration()
        }
        // B5: an audio-only file's facts arrive after its commit; the output's card says them once they do.
        // Any change of the engine's published state; the setter ignores a card that has not changed, so this costs a compare.
        engine.objectWillChange
            .sink { [weak self, weak engine] _ in
                guard engine?.mediaKind == .audioOnly else { return }
                DispatchQueue.main.async { self?.updateHeldPicture() }   // objectWillChange sends before the value is stored
            }
            .store(in: &cancellables)
        // A paused window's display link has stopped, and the one-shot wipe runs on its next tick.
        engine.onClearPicture = { [weak renderer] in renderer?.clearToBlack(); renderer?.wakeDisplayLink() }
        // A failed open only (2026-12-03): a running SDI/HDMI output sends black, not the previous file under the error. This
        // window's renderer only; another window feeding the output is untouched.
        engine.onDropOutputFrames = { [weak renderer] in renderer?.dropDeckLinkFrames() }
        engine.onStillScopeFrame = { [weak renderer] in renderer?.setStillScopeFrame($0) }
        // The renderer's queue paces this engine's file decode (0.9.1, docs/BUGS.md, the 120 fps freeze): a full queue parks
        // the pump, and each frame the queue gives up resumes it. Weak to the renderer for the same reason as above.
        let sinkGate = engine.videoSinkGate
        sinkGate.setHasRoom { [weak renderer] in renderer?.queueHasRoom() ?? true }
        renderer.onQueueRoom = { sinkGate.roomAvailable() }
        #if MANIFOLD_CARDCLOCK
        sinkGate.depthProvider = { [weak renderer] in renderer?.queueDepthForWatch() }   // ⚠️ pre-ship removal, with `PumpWatch`
        #endif
        // Play, pause, shuttle: a paused renderer has stopped its display link, and Play may need no new frame.
        engine.onClockRateChange = { [weak renderer] in renderer?.wakeDisplayLink() }
        // THE SOURCE'S COLOUR TAGS, ON THE LOAD PATH RATHER THAN BEHIND THE INSPECTION TASK.
        // Same per-window wiring as the two above, and per-window for the same reason: this
        // deck's engine describes this deck's file to this deck's layer. The engine calls it on
        // main, before it starts reading, so the layer knows what it is looking at before a frame
        // can exist. See `FrameEngine.onSourceColorTags`.
        // Colour S5: through the window's file override, which makes the one `setSourceColorSpace` call —
        // the file's codes with `.fromCodes` on Auto (a file's undeclared axis arrives as nil from the
        // format description, so the codes are the resolution), the override's otherwise.
        engine.onSourceColorTags = { [weak deck] primaries, transfer, matrix, hdr10 in
            deck?.fileColor.fileTags(primaries: primaries, transfer: transfer, matrix: matrix, hdr10: hdr10)
        }
        // A new file resets the window's file override to Auto, before its tags arrive (decided 2026-10-13).
        engine.onSourceCommitted = { [weak deck] url in
            deck?.fileColor.fileCommitted(url)
        }
        // Markers follow this deck's file: loaded by content fingerprint on every file change, cleared on unload.
        deck.markers.observe(engine)
        // Audio stats follow this deck's file too: the cache is read per file, a running scan is left on a file change.
        deck.audioStats.observe(engine)
        // A CONTAINER / BITSTREAM COLOUR DISAGREEMENT (colour S3), on the same edges as the colour tags:
        // a readout line only, never a change to the codes above.
        engine.onSourceColorNote = { [weak renderer] note in
            renderer?.setSourceColorNote(note)
        }
        // THE FILE'S CHROMA (Stage 3b S2, D10), on the same edges as the colour tags and for the same
        // reason: the Chroma line describes this deck's file before its first frame, and stops
        // describing it at unload. The carried format the renderer reads off the buffers itself.
        engine.onSourceChroma = { [weak renderer] chroma, reason in
            renderer?.setSourceChroma(chroma, reason: reason)
        }
        // THE SOURCE'S DECLARED GEOMETRY — `clap` and `pasp` — at the same site and per-window for
        // the same reason: this deck's engine describes this deck's file to this deck's renderer.
        // Fired from the same point in the load as the colour tags, which is what keeps it ahead
        // of the first frame.
        engine.onSourceGeometry = { [weak renderer] encodedW, encodedH, aperture, pixelAspect, orientation in
            renderer?.setSourceGeometry(encodedWidth: encodedW, encodedHeight: encodedH,
                                        aperture: aperture, pixelAspect: pixelAspect, orientation: orientation)
        }
        // INTERLACED I3: the file's field structure, same edges, same destination (per-field 4:2:0 chroma).
        // I4: the deck too, for the window's field views (docs/INTERLACED_FINDINGS.md §14).
        engine.onSourceScan = { [weak renderer, weak deck] scan in
            renderer?.setSourceInterlaced(InterlacedChroma.perField(scan))
            deck?.noteSourceScan(scan)
        }
        // THE SCRUB SEAM'S DESTINATION — per-window, same shape and same site as the three above.
        // The engine's coalescer has already applied the delivery-side token check; this is the
        // hand-off itself. `presentImmediate` bypasses the frame queue and the `pts <= clock()`
        // gate, which is what a drag FORWARD of the pinned scrub clock needs. Fires for every
        // AVFoundation-openable source; silent on MXF, which has no producer until Stage 3.
        engine.onScrubFrame = { [weak renderer] pixelBuffer, pts in
            renderer?.presentImmediate(pixelBuffer: pixelBuffer, pts: pts)
        }

        // Seed the kernel's CIE mode from the persisted value so the scatter opens in the
        // last-left mode even if a source loaded before the CIE scope is shown. Set BEFORE
        // start(), so the first rendered frame already plots in the right mode. (The CIE view's
        // header/graticule read the same @AppStorage directly, so they are already correct; this
        // keeps the kernel-side plot in agreement.) The CIE mode shortcut and the header menu push their own
        // updates afterwards via CIEScopeModel.applyMode.
        renderer.cieUseUV = UserDefaults.standard.object(forKey: Self.cieUseUVKey) as? Bool ?? true

        renderer.start()
    }

    /// The @AppStorage key ContentView and CIEScopeView both bind. Read here rather than passed
    /// in, so the seeding cannot silently diverge from the value the CIE views themselves read.
    private static let cieUseUVKey = "manifold.cie.useUV"

    // MARK: - THE ONE METHOD

    /// Schedule a pass for the next main-actor turn, coalescing bursts.
    ///
    /// Used by every AppKit-lifecycle trigger — registration, deregistration, app reactivation,
    /// A KEY-WINDOW CHANGE, a service publishing a change — because those can fire inside a
    /// SwiftUI update pass and the pass writes `@Published` state.
    ///
    /// ⚠️ THE KEY-WINDOW CHANGE USED TO BE ON THE OTHER LIST, AND THAT MISCLASSIFICATION WAS THE
    /// BUG. It was grouped with the action-initiated triggers on the reasoning that it "arrives on
    /// ordinary event handling". It does not: it arrives as an `NSWindow.didBecomeKeyNotification`
    /// delivered by AppKit pumping its event queue, and at launch that pump is nested inside
    /// SwiftUI's scene install. Being notification-delivered is what puts it in THIS category, not
    /// whether a human caused it.
    ///
    /// ── WHAT MUST STILL CALL `applyArbitration` DIRECTLY, AND WHY IT IS NOT LATENCY ──────────
    ///
    /// `claim` and `release` stay synchronous, and the reason is ORDERING, not responsiveness.
    /// `claim` runs `applyArbitration("claiming …")` BEFORE `standUp()` because step 5 of a pass
    /// re-points the device hooks, and `standUp()` calls straight back into
    /// `liveStreamWillActivate` — synchronously, for NDI and SRT. Defer the pass and the stand-up
    /// happens first, against hooks still aimed at the PREVIOUS host deck: the card would be fed
    /// by the old owner's renderer. Coalescing cannot make that safe, because the hazard is the
    /// re-entrant callback inside `standUp`, not the gate publish.
    ///
    /// Ownership itself is never at risk either way: it lives in `claims`, written synchronously
    /// before the pass, and `currentOwnerID` — which is what refuses a second claimant — reads
    /// `claims`, never `gate`. Two decks cannot both believe they own a device regardless of when
    /// arbitration runs.
    private func setNeedsArbitration() {
        guard !arbitrationScheduled else { return }
        arbitrationScheduled = true
        Task { @MainActor [weak self] in
            self?.arbitrationScheduled = false
            self?.applyArbitration("deferred")
        }
    }

    /// RECOMPUTE THE WHOLE PICTURE AND APPLY IT. The single place any of this is decided.
    ///
    /// Deliberately computes from current facts every time rather than reacting to a delta: the
    /// triggers are many (key change, claim, release, register, deregister, reactivation, a stream
    /// dropping on its own) and a per-trigger patch would need to be right in every combination.
    /// Six steps, in this order, each one a consequence of the last:
    ///
    ///   1. Reconcile the claim records against what the devices actually report.
    ///   2. Decide the owner — the deck holding any claim.
    ///   3. Decide the active deck — the owner if there is one, else the key deck.
    ///   4. Pause every deck that is not the active one (and the active one too, on the pass that
    ///      observes ownership ending — nothing auto-resumes).
    ///   5. Point the device hooks at the active deck, atomically.
    ///   6. Publish each deck's gate.
    /// The output's picture follows the deck driving it: while that deck has a still or an audio-only file the output
    /// holds black (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §3.4), and a video or live source commit releases it, because either
    /// changes `mediaKind` (a stream's takeover through `stop()`). Another window's file is not this output's business.
    /// B5 (0.9.3): an audio-only file is sent to SDI and HDMI on the card's clock, with its card as the picture (the window card's
    /// words). With the card lock off (`MANIFOLD_CARDLOCK_1B=0`, a diagnostic switch) the card has no clock for it: black, silent.
    private func updateHeldPicture() {
        let engine = hostDeck?.engine
        switch engine?.mediaKind {
        case .audioOnly:
            guard FrameEngine.sdiSoundOnCardTimeline, let engine else {
                DeckLinkService.shared.setHeldBlack(reason: "Audio-only files aren’t sent to SDI or HDMI with the card lock off. Output is black.")
                return
            }
            var lines: [String] = []
            if let facts = AudioOnlyFacts(engine: engine) { lines = [facts.format, facts.channels, facts.sampleRate] }
            lines.append(AudioCardText.duration(engine.duration))
            DeckLinkService.shared.setHeldPicture(reason: "Audio-only file: SDI and HDMI show its card, with its sound.",
                                                  card: HeldAudioCard(name: engine.currentURL?.lastPathComponent ?? "", lines: lines),
                                                  timeline: true)
        case .still:
            DeckLinkService.shared.setHeldBlack(reason: "Still images aren’t sent to SDI or HDMI. Output is black.")
        default:
            DeckLinkService.shared.setHeldBlack(reason: nil)
        }
    }

    private func applyArbitration(_ trigger: String) {
        prune()

        // ── 1. RECONCILE ──────────────────────────────────────────────────────────────────
        for (device, claim) in claims {
            guard deck(for: claim.deck) != nil else { claims[device] = nil; continue }
            if device.isLive {
                claims[device]?.confirmedLive = true
            } else if claim.confirmedLive || lapsePendingClaims {
                // It went live and has now stopped, or it never came up inside the grace period.
                claims[device] = nil
            }
        }

        // A deck whose live source has gone ends any calibration run on it (§19.10): its detectors
        // must not outlive the stream, nor sample a file opened next.
        for entry in entries.values {
            guard let deck = entry.deck, liveLabel(for: deck) == nil else { continue }
            deck.calibration.connectionEnded()
        }

        // ── 2. OWNER ──────────────────────────────────────────────────────────────────────
        // Single-deck by construction: `claim(_:by:_:)` refuses a claim from any deck other than
        // the one already holding something, so one deck can hold several devices (DeckLink output
        // OF an NDI stream is the ordinary broadcast case) and two decks can never hold one each.
        let ownerID = claims.values.first?.deck
        let ownerDeck = deck(for: ownerID)
        let ownershipEnded = (previousOwnerID != nil && ownerID == nil)
        previousOwnerID = ownerID

        // ── 3. ACTIVE DECK ────────────────────────────────────────────────────────────────
        // An owner outranks key status: that is what "the owner trumps" means. Otherwise the key
        // deck plays. `keyDeckID` falls back to the last key DECK, which is what keeps playback
        // alive while a panel holds key or the app is in the background.
        let stillAlive = deck(for: activeDeckID) != nil ? activeDeckID : nil
        activeDeckID = ownerID ?? keyDeckID() ?? stillAlive

        // ── 4. PAUSE ──────────────────────────────────────────────────────────────────────
        for entry in entries.values {
            guard let deck = entry.deck, let engine = deck.engine else { continue }
            let isActive = ObjectIdentifier(deck) == activeDeckID
            if isActive && !ownershipEnded { continue }
            // SOFT: yield the transport, keep the media. A non-active deck stays a fully usable
            // inspection surface — paused frame, scopes, inspector, frame export.
            engine.yieldTransport()
        }
        if ownershipEnded {
            NSLog("[ARBITER] exclusive device released — every deck paused; nothing auto-resumes")
        }

        // ── 5. HOOKS ──────────────────────────────────────────────────────────────────────
        retargetDeviceHooks(to: deck(for: activeDeckID))

        // ── 6. GATES ──────────────────────────────────────────────────────────────────────
        let ownedDevices = claims.keys.sorted { $0.label < $1.label }
        let standing = ownedDevices.isEmpty ? nil
            : standingMessage(devices: ownedDevices, ownerDeck: ownerDeck)

        for entry in entries.values {
            guard let deck = entry.deck else { continue }
            let id = ObjectIdentifier(deck)
            let isActive = id == activeDeckID
            let isOwner = (ownerID == id)

            var gate = DeckGate()
            gate.transportEnabled = isActive
            gate.deviceControlsEnabled = (ownerID == nil) || isOwner
            gate.drivesDevices = (deck === hostDeck)

            // A live source showing IN THIS DECK has no playback position. `drivesDevices` is the
            // ownership half — the three clients are singletons, so without it every window would
            // answer "yes, a stream is up" for a stream displaying in one of them and grey its own
            // play button over its own file. Same trap `activeLiveSource` documents in ContentView.
            //
            // Recomputed on every pass, and the pass is driven by the four services'
            // `objectWillChange` (see the sinks in `observe()`), so connect and disconnect both
            // re-gate without a bespoke notification.
            if gate.drivesDevices, let live = LiveSource.connected {
                gate.positionControlsEnabled = false
                gate.positionReason =
                    "\(live.displayLabel) is a live stream — there is no playback position to move to. "
                    + "Disconnect to return to file playback."
            }
            if deck.engine?.mediaKind == .still {
                gate.positionControlsEnabled = false
                gate.positionReason = "A still image has no playback position."
            }
            if let standing, !isOwner {
                gate.reason = standing
                gate.isStanding = true
            } else if !isActive {
                // Two different truths, and saying the wrong one is a small lie the user can catch:
                // with no active deck at all (2+ windows, none of them key yet) there IS no other
                // window holding the transport.
                gate.reason = activeDeckID == nil
                    ? "Click this window to make it the active deck."
                    : "The transport is in another window — click there, or here to take it over."
            }
            if deck.gate != gate { deck.gate = gate }

            // The pass already runs on every trigger that can change a STREAM title — the four
            // services' `objectWillChange`, window registration, deck removal. It does NOT run on
            // a file load, which is why ContentView observes the engine for that half.
            deck.applyWindowTitle()
        }

        updateHeldPicture()

        // ── LAUNCH WORK THAT BELONGS TO THE APP ───────────────────────────────────────────
        //
        // ⚠️ WHY NOT `ManifoldApp.init()`, WHICH IS WHERE "APP SCOPE" WOULD LITERALLY PUT IT.
        // Output needs a renderer: `startScheduledOutput` arms the renderer's v210 staging convert,
        // and a start with no renderer establishes a card that is fed neutral black forever,
        // because nothing re-arms the convert when a renderer later appears. So this runs at the
        // earliest moment a renderer is attached — the first pass with a host deck — and is
        // guarded to once per process HERE. That is the actual fix: it used to sit in the
        // host-adoption path, so it fired from whichever deck adopted the hooks first, which was
        // arbitrary, and re-ran (harmlessly, on the service's own guard) for every adoption after.
        if !hasRunLaunchTasks, let host = hostDeck {
            hasRunLaunchTasks = true
            DeckLinkService.shared.autoStartOnLaunchIfEnabled()
            // `isOutputting` flips synchronously and optimistically inside the start path, so this
            // reads the real answer: the launch window claims the card only if it actually took it.
            // A pref that is off, or hardware that is not ready, leaves no phantom claim behind.
            if DeckLinkService.shared.isOutputting {
                claims[.deckLink] = Claim(deck: ObjectIdentifier(host), label: nil, confirmedLive: true)
                setNeedsArbitration()
            }
        }

        // THE VIEW MENU DESCRIBES THE KEY DECK, so it is re-derived by every pass that could have
        // changed which deck that is — a key-window change, a registration, a close. The two
        // triggers this pass cannot see (the raster state changing, a source arriving) call the same
        // function from ContentView. It reads current facts and writes no state back; see
        // `RasterMenuState`.
        RasterMenuState.shared.setNeedsRefresh()
        // THE COLOR MENU DESCRIBES THE KEY DECK TOO, and by the same three events — so it is
        // re-derived here alongside the View menu rather than from a second, differently-timed
        // trigger. Its own two ContentView triggers mirror the raster ones exactly.
        DisplayTransformMenuState.shared.setNeedsRefresh()

        // ONLY WHEN THE PICTURE ACTUALLY CHANGED. Passes are cheap and frequent — the four service
        // subscriptions mean NDI's ~1 Hz discovery republish alone triggers one — and a line per
        // pass would bury the diagnostics log this app exists to be debugged from. The trigger is
        // deliberately outside the comparison: the same verdict reached for a different reason is
        // not news.
        let summary = "decks=\(entries.count)"
            + " active=\(deck(for: activeDeckID)?.displayName ?? (activeDeckID == nil ? "none" : "untitled"))"
            + " owner=\(ownerDeck?.displayName ?? (ownerID == nil ? "none" : "untitled"))"
            + (ownedDevices.isEmpty ? "" : " devices=\(ownedDevices.map(\.label).joined(separator: "+"))")
        if summary != lastLoggedSummary {
            lastLoggedSummary = summary
            NSLog("%@", "[ARBITER] \(trigger) — \(summary)")
        }
    }

    private var lastLoggedSummary: String?

    /// Which deck the user is working in, best available answer. Four fallbacks, each covering a
    /// state the one above it cannot see:
    ///
    ///   1. `NSApp.keyWindow`, if it is a deck — the ordinary answer.
    ///   2. The last deck that WAS key, if it is still open. This is what makes app deactivation
    ///      and auxiliary windows harmless: `keyWindow` is nil while the app is in the background
    ///      and is the panel while Settings or an NSOpenPanel is up, and in neither case has the
    ///      user said anything about which DECK should play.
    ///   3. `NSApp.mainWindow`, if it is a deck — a Manifold window that is front while a panel
    ///      holds key still reads as main.
    ///   4. THE SOLE DECK, if there is exactly one. ⚠️ THIS ONE IS LOAD-BEARING, not tidiness: a
    ///      window that was already key before it registered posts no `didBecomeKey` afterwards, so
    ///      without this the app's overwhelmingly common case — one window — could come up with
    ///      NO active deck and a permanently dead transport. Same principle as
    ///      `frontmostDeckWindow`: a lone window can never be the background one.
    private func keyDeckID() -> ObjectIdentifier? {
        if let key = NSApp.keyWindow, let deck = entries[ObjectIdentifier(key)]?.deck {
            return ObjectIdentifier(deck)
        }
        if let window = keyDeckWindow, let deck = entries[ObjectIdentifier(window)]?.deck {
            return ObjectIdentifier(deck)
        }
        if let main = NSApp.mainWindow, let deck = entries[ObjectIdentifier(main)]?.deck {
            return ObjectIdentifier(deck)
        }
        if entries.count == 1, let deck = entries.values.first?.deck {
            return ObjectIdentifier(deck)
        }
        return nil
    }

    /// The standing message a non-owning deck shows. Names the owning file (or the stream, when
    /// the owner has no file) and says to turn it off there.
    ///
    /// ⚠️ NOT A FOURTH `??` TERM ON `connectErrorBanner`. That chain is documented as working only
    /// because its sources are mutually exclusive — an arbitration message is not — and it
    /// auto-dismisses after 9 s, which is exactly wrong for a condition that stands until the user
    /// acts. ContentView renders this in a separate, non-dismissing affordance.
    private func standingMessage(devices: [ExclusiveDevice], ownerDeck: WindowDeck?) -> String {
        let list = devices.map(\.label).joined(separator: " and ")
        let verb = devices.count > 1 ? "are" : "is"
        let them = devices.count > 1 ? "them" : "it"
        // File name first; then the name recorded at claim time (an NDI source, a bookmark); then
        // an honest fallback. Never a URL — a stream path can carry the stream key.
        let name = ownerDeck?.displayName ?? claims.values.compactMap(\.label).first
        let where_ = name.map { "“\($0)”" } ?? "another window"
        return "\(list) \(verb) running in \(where_). Turn \(them) off there to play here."
    }

    // MARK: - The device hook bundle (ONE deck at a time, attached and detached atomically)

    /// Point every app-wide device consumer at `deck`, or at nothing.
    ///
    /// THE BUNDLE MOVES AS ONE UNIT. Renderer, audio tap, SDI silence gate, system-audio routing
    /// and the audio format hook are five hooks describing ONE relationship — "this deck is the one
    /// the card and the live routers talk to" — and a half-transferred bundle is a window whose
    /// picture goes to the card while another window's audio does.
    private func retargetDeviceHooks(to deck: WindowDeck?) {
        guard hostDeck !== deck else { return }
        // ⚠️ NEVER RE-POINT AN ACTIVE ROUTER. `LiveDisplayRoute` saves the outgoing renderer's clock
        // providers at activate and restores them at deactivate; moving the router's renderer in
        // between is what cross-wires one window's picture to another's synchronizer. It is also
        // how a `clearToBlack` on disconnect would land on a window showing a paused file. This
        // cannot normally happen — a live device pins its owner as the active deck, and a closing
        // owner releases before this runs — so reaching here at all is worth a line in the log.
        if let live = ExclusiveDevice.everyDevice.first(where: \.isLive) {
            NSLog("%@", "[ARBITER] refusing to re-point the device hooks while \(live.label) is live")
            return
        }
        detachDeviceHooks(from: hostDeck)
        hostDeck = deck
        attachDeviceHooks(to: deck)
    }

    private func detachDeviceHooks(from deck: WindowDeck?) {
        guard let deck else { return }

        DeckLinkService.shared.renderer = nil
        DeckLinkService.shared.audioTap = nil
        DeckLinkService.shared.isCardAudioSilentProvider = nil
        DeckLinkService.shared.systemAudioRouting = nil
        DeckLinkService.shared.cardFrameSink = nil
        DeckLinkService.shared.pictureLineSink = nil
        DeckLinkService.shared.cardOutputChanged = nil
        deck.engine?.cardOutputEnded()
        deck.engine?.audioTap.onFormatChange = nil
        // The outgoing engine must stop steering HLS's output — otherwise a background deck's
        // mute would keep reaching a stream the host deck now owns.
        deck.engine?.externalAudioOutput = nil

        // ⚠️ THE OUTGOING ENGINE MUST BE TOLD IT NO LONGER OWES THE CARD ITS SILENCE. It is holding
        // `deckLinkOwnsAudio == true` from the last routing call, and nothing else will ever clear
        // it — this window's desktop audio would stay muted for the rest of the session. Through
        // `setDeckLinkOwnsAudio` → `applyAudioMute`, which is the engine's one mute rule; not a
        // second mechanism.
        deck.engine?.setDeckLinkOwnsAudio(false)
        updatePictureHolds(owns: false, muted: false)

        NDIService.shared.renderer = nil
        NDIService.shared.audioTap = nil
        SRTFrameRouter.shared.audioTap = nil
        HLSClient.shared.audioTap = nil
        WHEPFrameRouter.shared.renderer = nil
        SRTFrameRouter.shared.renderer = nil
        HLSClient.shared.renderer = nil
    }

    /// The live sources that hold their picture for its sound, told whether that is needed now.
    private func updatePictureHolds(owns: Bool, muted: Bool) {
        NDIService.shared.setHoldsPicture(PullSourcePictureDelay.holdsNDI(cardOwnsAudio: owns, muted: muted))
        HLSClient.shared.setHoldsPicture(PullSourcePictureDelay.holdsHLS(cardOwnsAudio: owns, muted: muted))
    }

    private func attachDeviceHooks(to deck: WindowDeck?) {
        guard let deck, let engine = deck.engine else { return }
        let renderer = deck.renderer   // weak on every service below; nil is tolerated everywhere

        // DeckLink output sources real video from this renderer (File ▸ Start DeckLink Output / toolbar control).
        DeckLinkService.shared.renderer = renderer
        // D4b-2: SDI audio from the engine's PTS-keyed PCM ring, gated by the transport. The card's
        // audio callback pulls from the ring at the SOURCE TIME of the frame the renderer currently
        // has staged for the card, so A/V are aligned by construction.
        DeckLinkService.shared.audioTap = engine.audioTap
        // Weak capture, and the `?? true` matches DeckLinkService's own default at the call site
        // (`isCardAudioSilentProvider?() ?? true`): with no engine to ask, the honest answer is
        // silence, never a drone of whatever PCM the ring last held.
        DeckLinkService.shared.isCardAudioSilentProvider = { [weak engine] in
            engine?.isCardAudioSilent() ?? true
        }
        // D4b-3: the SDI and computer paths are mutually exclusive. This is the service's ONLY
        // authority over the system renderer — it passes (outputEnabled && destination == .sdi),
        // and the engine folds that into its existing applyAudioMute rule.
        DeckLinkService.shared.systemAudioRouting = { [weak self, weak engine] owns in
            engine?.setDeckLinkOwnsAudio(owns)
            // NDI and HLS hold their picture for SDI's sound (`PullSourcePictureDelay`), so they need the same
            // decision, at the same moment.
            self?.updatePictureHolds(owns: owns, muted: engine?.isMuted ?? false)
        }
        // …and evaluate it NOW for the incoming engine, from DeckLinkService's own rule rather than
        // a copy of it. Without this the new owner would not learn the card's state until the next
        // start/stop/destination change — which, if output is already running, is never.
        engine.setDeckLinkOwnsAudio(DeckLinkService.shared.ownsSystemAudio)
        updatePictureHolds(owns: DeckLinkService.shared.ownsSystemAudio, muted: engine.isMuted)
        // The card as master clock (docs/CARD_CLOCK_FINDINGS.md §10): the owning engine gets the card's frames, and is told
        // of an output already running, for the same reason as the line above.
        DeckLinkService.shared.cardFrameSink = { [weak engine] slot, host in engine?.noteCardFrame(slot: slot, host: host) }
        DeckLinkService.shared.pictureLineSink = { [weak engine] serial, phi, first, last, matched in
            engine?.notePictureLine(serial: serial, phi: phi, firstSlot: first, lastSlot: last, matched: matched)
        }
        DeckLinkService.shared.cardOutputChanged = { [weak engine] frameSeconds in
            if let frameSeconds { engine?.cardOutputBegan(frameSeconds: frameSeconds) } else { engine?.cardOutputEnded() }
        }
        if let frameSeconds = DeckLinkService.shared.activeFrameSeconds { engine.cardOutputBegan(frameSeconds: frameSeconds) }
        // The card must be ENABLED with a fixed rate/channel count before playback starts, so a
        // file whose audio format differs re-establishes the output (this is also what lets you
        // enable output BEFORE loading a file and still get audio).
        //
        // HOST-ONLY, AND THAT IS THE BEHAVIOUR-PRESERVING CHOICE. Before stage 1 this was set on
        // `engine.audioTap` — one engine, one tap, so exactly one handler existed. Setting it on
        // every deck's tap would be a NEW behaviour: any background window loading a 5.1 file
        // would re-establish the card out from under the foreground window.
        engine.audioTap.onFormatChange = { fmt in DeckLinkService.shared.audioFormatChanged(fmt) }

        // NDI displays THROUGH this same renderer — it pulls frames on the display tick and feeds
        // the same enqueue the file sources do.
        NDIService.shared.renderer = renderer
        // …and so does HLS, which is the same PULL shape: `renderer.onDisplayTick` plus the same
        // `enqueue`.
        HLSClient.shared.renderer = renderer
        // HLS audio: the tap feeds the meters and the SDI embed, and the stream is ALSO AUDIBLE —
        // but not through the engine. `AVPlayer` plays it to the default output device itself, and
        // `HLSAudioTap` simply passes the samples through on their way there.
        //
        // ⚠️ AND DELIBERATELY *ONLY* THIS ONE SEAM, WHICH IS THE WHOLE LIST FOR A PULL SOURCE. The
        // SRT block below warns that a transport wired with `renderer` + `audioTap` alone is
        // "silently half-connected" because it is missing the other six — that warning is about
        // PUSH sources, and it does not transfer. `beginLiveAudio`, `mirrorLiveAudio`,
        // `endLiveAudio` and `liveAudioDrift` all exist to put a pushed stream's audio onto
        // `LiveClock` and mirror that clock into the synchronizer's timebase. HLS has no LiveClock
        // — `HLSClient` does not use `LiveDisplayRoute` at all — and needs none, because
        // AVFoundation already paces both media off the item's own timebase (measured; see
        // `HLSAudioTap`). Wiring those seams here would be installing a control loop with no
        // actuator, which is the same mistake the HLS header rejects on the video side.
        HLSClient.shared.audioTap = engine.audioTap
        // ── THE MUTE / FADER / SDI-DESTINATION DECISION, ROUTED TO HLS'S SECOND OUTPUT ───────
        //
        // HLS is the only transport whose audio does NOT pass through `engine.audioRenderer`, so
        // it is the only one `applyAudioMute` cannot govern on its own. This hands it the SAME
        // already-combined decision (`isMuted || offSpeed || deckLinkOwnsAudio`, plus the fader)
        // rather than a second control — see `FrameEngine.externalAudioOutput`.
        //
        // ⚠️ `deckLinkOwnsAudio` IS THE TERM THIS EXISTS FOR. Without it, enabling DeckLink output
        // with the destination at `.sdi` would silence the engine's renderer and leave the HLS
        // stream playing from the Mac — the program audible from the card AND the desktop at once,
        // which is the exact condition `setDeckLinkOwnsAudio` exists to prevent everywhere else.
        //
        // Assigning this FIRES IT IMMEDIATELY (`didSet` on the engine side), so the incoming deck's
        // current mute/volume reaches a stream that is already running — no separate seeding call
        // to forget, and the same reason `setDeckLinkOwnsAudio` is evaluated eagerly above.
        engine.externalAudioOutput = { [weak self, weak engine] muted, volume in
            HLSClient.shared.applyAudioOutput(muted: muted, volume: volume)
            // Fires on every mute change too: sound set to SDI but muted needs no held picture.
            self?.updatePictureHolds(owns: DeckLinkService.shared.ownsSystemAudio, muted: engine?.isMuted ?? false)
        }
        // Tee NDI audio into the SAME PTS-keyed PCM ring the file paths feed, so the clock-anchored
        // SDI output, SDI/Computer routing and mute apply to NDI for free.
        //
        // ⚠️ STILL ASSIGNED, BUT IT IS NOW THE FALLBACK ROUTE, NOT THE ROUTE. With the four seams
        // below wired, the pump enqueues through `LiveAudioSink`, which tees to this same tap and
        // THEN to the renderer. NDI pushes to the tap directly only when `beginLiveAudio` could not
        // open a session — see the one-route-or-the-other note in `NDIService.runAudioPump`.
        NDIService.shared.audioTap = engine.audioTap
        // ── NDI DESKTOP AUDIO — THE SAME FOUR SEAMS WHEP AND SRT HAVE, WITH ONE SUBSTITUTED ─────
        //
        // WHEP and SRT wire `beginLiveAudio` / `mirrorLiveAudio` / `liveAudioDrift` / `endLiveAudio`.
        // NDI wires `beginLiveAudio` / **`anchorLiveAudio`** / `liveAudioTimebase` / `endLiveAudio`.
        //
        // ⚠️ THE SUBSTITUTION IS NOT A SHORTCUT. `mirrorLiveAudio` takes a `LiveClock.Mapping`, and
        // NDI owns no LiveClock — it stamps `CACurrentMediaTime()` at pull and runs at a true rate
        // 1.0. So NDI anchors its own line (`mediaNow − lead`) through `anchorLiveAudio`, and the
        // resampler's loop holds it on content time, exactly as it holds WHEP's and SRT's mirrored
        // lines (AUDIO_RESAMPLER_DESIGN.md §2.8). `liveAudioTimebase` is read only by NDI's 10 ms
        // re-anchor, which runs on the pinned back-out switch alone.
        //
        // (Until resampler step 4d this note explained why NDI needed its own closed loop while WHEP
        // and SRT were re-anchored incidentally by LiveClock's slew. Since 4d every transport runs
        // the same loop.) See `FrameEngine.anchorLiveAudio`.
        NDIService.shared.beginLiveAudio = { [weak engine] cushion in
            engine?.beginLiveAudio(cushion: cushion, path: .ndi, awaitsSenderReport: false)
        }
        NDIService.shared.anchorLiveAudio = { [weak engine] media, host in
            engine?.anchorLiveAudio(mediaTime: media, hostTime: host)
        }
        // `currentSyncTime()` is `nonisolated` — read straight from the pump thread, which is the
        // point: the measurement has to be taken next to the `monotonicNow()` it is compared with.
        NDIService.shared.liveAudioTimebase = { [weak engine] in
            guard let engine else { return .nan }
            return CMTimeGetSeconds(engine.currentSyncTime())
        }
        NDIService.shared.liveAudioRatioPinned = { [weak engine] in
            engine?.liveAudioSessionPinsRatio ?? false
        }
        NDIService.shared.endLiveAudio = { [weak engine] in engine?.endLiveAudio() }
        // Readiness / status / error / measured synchronizer rate. Diagnostic only — nothing acts
        // on it yet — but the live path has never read ANY of it, and a renderer in `.failed` would
        // otherwise be indistinguishable from bad samples. `nonisolated`, so the pump reads it
        // directly beside the clock values it is compared against.
        NDIService.shared.liveAudioRendererState = { [weak engine] in
            engine?.liveAudioRendererState()
                ?? FrameEngine.LiveAudioRendererState(
                    isReadyForMoreMediaData: false,
                    hasSufficientMediaDataForReliablePlaybackStart: false,
                    statusRawValue: 0, errorDescription: "engine gone",
                    synchronizerRate: 0, timebaseSeconds: .nan)
        }
        // SRT audio, STAGE 1: the TAP ONLY — metered and SDI-capable, silent on the desktop,
        // exactly as NDI is. Deliberately NOT `beginLiveAudio`: that opens the audio RENDERER and
        // the clock mirror, which is stage 2. Wiring only this is what keeps stage 1 falsifiable —
        // if the meters move, audio reached the tap, and nothing else can explain it.
        SRTFrameRouter.shared.audioTap = engine.audioTap
        // A web stream displays through this SAME renderer, feeding the same enqueue NDI and the
        // file sources feed — but paced by LiveClock rather than FrameSync or the file timebase.
        WHEPFrameRouter.shared.renderer = renderer
        // WHEP audio reaches the shared audio RENDERER, not only the tap — so a web stream is
        // actually audible, unlike NDI, which feeds the tap alone (metered and SDI-capable, but
        // silent on the desktop). Same injection pattern as the renderer above: the router has no
        // engine handle and must not acquire one.
        WHEPFrameRouter.shared.beginLiveAudio = { [weak engine] cushion in
            // RTP audio: its sender owes us RTCP Sender Reports (RFC 3550 §6.4.1), so the first
            // anchor waits for the first one too. A protocol property, not a server one.
            engine?.beginLiveAudio(cushion: cushion, path: .whep, awaitsSenderReport: true)
        }
        // Nonisolated on the engine side — fires on whichever thread changed LiveClock's mapping.
        WHEPFrameRouter.shared.mirrorLiveAudio = { [weak engine] mapping, tick in
            engine?.mirrorLiveAudio(mapping, tick: tick)
        }
        WHEPFrameRouter.shared.liveAudioPresented = { [weak engine] mapping in
            engine?.liveAudioPresented(mapping)
        }
        WHEPFrameRouter.shared.liveAudioPositionJump = { [weak engine] jump in
            engine?.liveAudioPositionJump(jump)
        }
        WHEPFrameRouter.shared.liveAudioSenderReport = { [weak engine] r in
            engine?.liveAudioSenderReport(isAudio: r.isAudio.boolValue, ntp: r.ntp, rtp: r.rtp,
                                          audioOrigin: r.haveAudioOrigin.boolValue ? r.audioOrigin : nil,
                                          videoOrigin: r.haveVideoOrigin.boolValue ? r.videoOrigin : nil)
        }
        WHEPFrameRouter.shared.liveAudioEarliestPacket = { [weak engine] isAudio, rtp, host in
            engine?.liveAudioEarliestPacket(isAudio: isAudio, rtp: rtp, host: host)
        }
        WHEPFrameRouter.shared.liveAudioAnswerSDP = { [weak engine] sdp in
            engine?.liveAudioAnswerSDP(sdp)
        }
        WHEPFrameRouter.shared.endLiveAudio = { [weak engine] in engine?.endLiveAudio() }
        WHEPFrameRouter.shared.liveAudioEstablished = { [weak engine] ch in engine?.liveAudioEstablished(channels: ch) }
        WHEPFrameRouter.shared.liveAudioAbsent = { [weak engine] in engine?.liveAudioAbsent() }
        WHEPFrameRouter.shared.liveAudioDrift = { [weak engine] c in engine?.liveAudioDrift(against: c) }
        // An SRT stream is a push source exactly like WHEP — same renderer, same enqueue, same
        // LiveClock pacing through the same LiveDisplayRoute.
        SRTFrameRouter.shared.renderer = renderer
        // ⚠️ THE SAME SIX SEAMS WHEP HAS, AND THE ASYMMETRY IS WHY THIS BLOCK EXISTS. SRT had only
        // `renderer` and `audioTap` wired, so its audio reached the meters and stopped there. Any
        // transport that decodes audio needs all of these or it is silently half-connected — which
        // is the same shape as the `isLive` enumeration bug in ContentView: a per-transport list
        // that a new transport can fail to join without anything failing loudly.
        // ⚠️ `path:` IS THE TRANSPORT LABEL AND IT WAS THE BUG. This line was a copy of WHEP's
        // above, back when `beginLiveAudio` defaulted `path` to `.whep` — so every SRT session
        // fed the tap under WHEP's name and printed `AudioTap[WHEP]` and `[WHEP-AUDIO]` from end
        // to end, over numbers that were entirely real. The default is gone; the argument is
        // required, and a fifth transport cannot inherit WHEP's name by omission.
        SRTFrameRouter.shared.beginLiveAudio = { [weak engine] cushion in
            engine?.beginLiveAudio(cushion: cushion, path: .srt, awaitsSenderReport: false)
        }
        SRTFrameRouter.shared.mirrorLiveAudio = { [weak engine] mapping, tick in
            engine?.mirrorLiveAudio(mapping, tick: tick)
        }
        SRTFrameRouter.shared.liveAudioPresented = { [weak engine] mapping in
            engine?.liveAudioPresented(mapping)
        }
        SRTFrameRouter.shared.liveAudioPositionJump = { [weak engine] jump in
            engine?.liveAudioPositionJump(jump)
        }
        SRTFrameRouter.shared.endLiveAudio = { [weak engine] in engine?.endLiveAudio() }
        SRTFrameRouter.shared.liveAudioEstablished = { [weak engine] ch in
            engine?.liveAudioEstablished(channels: ch)
        }
        SRTFrameRouter.shared.liveAudioAbsent = { [weak engine] in engine?.liveAudioAbsent() }
        SRTFrameRouter.shared.liveAudioDrift = { [weak engine] c in engine?.liveAudioDrift(against: c) }
        #if DEBUG
        // [AV-LAG] telemetry, pre-ship removal (docs/BUGS.md): the renderer's once-a-second reading of
        // the audio being heard against the live clock, for either push transport. The HEARD figure,
        // which carries the per-source audio offset O (§19.1); `liveAudioDrift` is blind to O.
        // Identical while O = 0.
        // `MANIFOLD_AVLAG_FILE=1` (measurement only, pre-ship removal): with no live audio, report audio − clock as 0, so a
        // FILE logs [AV-LAG] too. A file's clock is the synchronizer's audio timeline, so `av` then reads where the picture
        // is against that timeline when it reaches the glass (the frame choice and tick → glass), not the audio device.
        // Installed only with MANIFOLD_LIVE_PROBES=1 (test-hook batch B, docs/TEST_HOOK_AUDIT.md §11): with no hook the
        // renderer runs neither [AV-LAG] nor the [AV-CONTENT] flash detector. Sync Calibration's detector is separate.
        if LiveLogGates.probes {
            let avLagFile = ProcessInfo.processInfo.environment["MANIFOLD_AVLAG_FILE"] == "1"
            renderer?.avLagAudioMinusClock = { [weak engine] c in
                // WHEP's sound axis against its picture's, for scripts/live-sync: the beeps are on the first, the flashes on the second.
                if let line = engine?.liveAudioCalibrationRead(against: c)?.lineOffset {
                    FileHandle.standardError.write(Data(String(format: "[AV-CONTENT] line=%+.3f ms\n", line * 1e3).utf8))
                }
                return engine?.liveAudioHeardMinusClock(against: c) ?? (avLagFile ? 0 : nil)
            }
        }
        #endif

        // SEED THE INCOMING DECK WITH WHATEVER SHAPE IS ALREADY ON SCREEN. `LiveDisplaySize` only
        // fires on a CHANGE, so a deck that becomes host while a source is running would otherwise
        // hold a nil size until the stream's dimensions happened to change — i.e. usually forever,
        // and the window would sit on the 16:9 fallback over a picture that is not 16:9. Normally
        // unreachable (a live device pins its owner, and `retargetDeviceHooks` refuses to move the
        // hooks while one is live), but the synthetic harness is not an `ExclusiveDevice` and can
        // reach it, and "normally unreachable" is not a reason to be wrong when it is reached.
        //
        // ONLY WHEN THERE IS ONE. Passing nil here would run on EVERY ordinary host adoption — a
        // key-window change with no stream anywhere near it — and wipe the incoming deck's own
        // FILE size. `nil` from this seam means "nothing to say", not "no picture".
        if let liveFormat = LiveDisplaySize.shared.current {
            engine.setLiveDisplaySize(liveFormat.size)
            // …AND THE CARD TOO, for the same reason: a deck adopting the hooks mid-stream would
            // otherwise leave the output at whatever mode the previous host had established.
            DeckLinkService.shared.liveFormatChanged(liveFormat)
        }

        DeckLinkService.shared.refreshDevices()   // populate the device picker
    }

    // MARK: - Claim and release

    /// The deck holding any exclusive device, if any.
    private var currentOwnerID: ObjectIdentifier? { claims.values.first?.deck }

    /// Claim `device` for `deck`, then run the action that actually stands it up.
    ///
    /// THE RECORDING POINT, and it is deliberately a WRAPPER rather than a parameter on the
    /// services. `LiveSource` answers which TRANSPORT owns the renderer and must not learn about
    /// windows; `DeckLinkService` has no window concept at all. So the registry records the
    /// claimant immediately before calling the existing funnels, and clears it after the teardown.
    ///
    /// Refuses when another deck owns something — belt and braces behind the disabled controls,
    /// because a refusal is the only correct answer if a claim ever reaches here another way.
    /// Returns whether the claim was taken.
    @discardableResult
    func claim(_ device: ExclusiveDevice, by deck: WindowDeck, label: String? = nil,
               _ standUp: () -> Void) -> Bool {
        prune()
        let id = ObjectIdentifier(deck)
        if let owner = currentOwnerID, owner != id {
            NSLog("%@", "[ARBITER] refusing \(device.label): another window owns "
                + claims.keys.map(\.label).joined(separator: "+"))
            return false
        }
        claims[device] = Claim(deck: id, label: label, confirmedLive: device.isLive)
        scheduleClaimLapse()
        // BEFORE the stand-up, so the hooks and the host deck are already correct when the service
        // calls straight back into `liveStreamWillActivate` — which NDI and SRT do synchronously.
        applyArbitration("claiming \(device.label)")
        standUp()
        applyArbitration("claimed \(device.label)")
        return true
    }

    /// Release `device` (and, for a live source, whatever else is live — `retireActive` retires the
    /// lot) and run the teardown. Idempotent; a deck that owns nothing is refused with a log.
    func release(_ device: ExclusiveDevice, from deck: WindowDeck, _ tearDown: (() -> Void)? = nil) {
        let id = ObjectIdentifier(deck)
        if let owner = currentOwnerID, owner != id {
            NSLog("%@", "[ARBITER] refusing to release \(device.label) from a window that does not own it")
            return
        }
        if let tearDown { tearDown() } else { device.release() }
        claims[device] = nil
        // A live teardown goes through `LiveSource.retireActive`, which retires EVERY transport —
        // so drop every live claim, not just the named one, rather than leaving a record the next
        // reconcile would have to clean up.
        if case .live = device {
            claims = claims.filter { key, _ in
                if case .live = key { return false }
                return true
            }
        }
        applyArbitration("released \(device.label)")
    }

    // MARK: - Convenience funnels for the view layer

    /// Start or stop DeckLink output from `deck`, recording (or dropping) the claim around it.
    /// One entry point so the toolbar button and File ▸ Start / Stop DeckLink Output can never disagree about ownership.
    func toggleDeckLinkOutput(from deck: WindowDeck) {
        if DeckLinkService.shared.isOutputting {
            release(.deckLink, from: deck) { DeckLinkService.shared.stopScheduledOutput() }
        } else {
            claim(.deckLink, by: deck) { DeckLinkService.shared.startScheduledOutput() }
        }
    }

    func startDeckLinkOutput(from deck: WindowDeck) {
        claim(.deckLink, by: deck) { DeckLinkService.shared.startScheduledOutput() }
    }

    func stopDeckLinkOutput(from deck: WindowDeck) {
        release(.deckLink, from: deck) { DeckLinkService.shared.stopScheduledOutput() }
    }

    /// Stand a live source up from `deck`. `label` is what to call this deck in another window's
    /// standing message — an NDI source name or a bookmark name. NEVER a URL: a stream path can
    /// carry the stream key, which is why the bookmark rows pass the name they display.
    ///
    /// `bookmark`: the saved stream this connect came from, if any — its audio offset is the
    /// session's starting value (docs/AUDIO_RESAMPLER_DESIGN.md §19.8), and so is its colorimetry
    /// override on SRT and WHEP (docs/COLOR_MANAGEMENT_FINDINGS.md §6.9, Stage D). nil (NDI, a pasted
    /// URL, the DEBUG ⌃⌥D override) = session values only, starting at 0 and Auto.
    func connectLive(_ source: LiveSource, from deck: WindowDeck, label: String? = nil,
                     bookmark: StreamBookmark? = nil, _ standUp: () -> Void) {
        // A connect the transport will turn down must leave the running stream alone: its name (the claim's
        // label), its audio offset and its color override are all set below, before the transport is asked.
        // So ask first. `standUp` still runs, because the refusal's message is the transport's.
        if currentOwnerID == ObjectIdentifier(deck), source.declinesConnect(to: label) {
            NSLog("[ARBITER] %@ keeps running — this connect will be declined, and changes nothing", source.displayLabel)
            standUp()
            return
        }
        claim(.live(source), by: deck, label: label) {
            // After the claim is granted and before the transport opens its audio session, so the
            // first anchor places the value with no splice.
            deck.audioOffset.prepare(source: source, bookmark: bookmark)
            // The bookmark's saved override, or Auto (§6.9 Stages B and D). Before the transport
            // opens, so the first frame is decoded under it.
            deck.colorOverride.prepare(source: source, bookmark: bookmark)
            standUp()
        }
    }

    /// The live source THIS deck owns, or nil when it owns none.
    @MainActor
    func liveSource(for deck: WindowDeck) -> LiveSource? {
        let id = ObjectIdentifier(deck)
        for (key, claim) in claims where claim.deck == id {
            if case .live(let source) = key { return source }
        }
        return nil
    }

    /// What to call the live source THIS deck owns, or nil when it owns none.
    ///
    /// Prefers the source's own live truth over the label recorded at claim time: NDI publishes
    /// `connectedSourceName`, which follows a source SWITCH that the claim label would not. WHEP
    /// and SRT publish no name at all, so for those the claim label — the bookmark name the user
    /// picked — is the only human name in the system, and the transport name is the honest floor
    /// under it.
    @MainActor
    func liveLabel(for deck: WindowDeck) -> String? {
        let id = ObjectIdentifier(deck)
        let owned = claims.first { key, claim in
            if case .live = key { return claim.deck == id }
            return false
        }
        guard let (device, claim) = owned, case .live(let source) = device else { return nil }
        if source == .ndi, let name = NDIService.shared.connectedSourceName, !name.isEmpty {
            return name
        }
        if let label = claim.label, !label.isEmpty { return label }
        return source.displayLabel
    }

    /// The name THIS deck's live claim was made with: a saved stream's name, an NDI source's name, or a host for a pasted
    /// address; nil when it owns no live source or claimed without a name (NDI's quick connect, before discovery finds a
    /// source). Unlike `liveLabel`, no transport-name floor: the connecting tooltip says "the first NDI source" for nil
    /// (`ConnectingText`, docs/BUGS.md, 0.9.6 UI polish item 30). Never a URL, for `connectLive`'s reason.
    @MainActor
    func liveClaimName(for deck: WindowDeck) -> String? {
        let id = ObjectIdentifier(deck)
        let owned = claims.first { key, claim in
            if case .live = key { return claim.deck == id }
            return false
        }
        guard let label = owned?.value.label, !label.isEmpty else { return nil }
        return label
    }

    /// Retire this deck's live source. A no-op when this deck has none — which is what makes it
    /// safe on the file-open paths, where the old code called the blanket `LiveSource.retireActive`
    /// and would now tear down a stream belonging to a different window.
    func retireLiveIfOwned(by deck: WindowDeck) {
        let id = ObjectIdentifier(deck)
        // The device actually held, so the log names the transport being torn down rather than a
        // placeholder. `release` drops every live claim regardless — `LiveSource.retireActive`
        // retires the lot, so leaving a sibling record behind would be a lie the next pass has to
        // clean up.
        let owned = claims.first { key, claim in
            if case .live = key { return claim.deck == id }
            return false
        }
        guard let device = owned?.key else { return }
        release(device, from: deck) { LiveSource.retireActive() }
    }

    /// A settings file from Finder or the Dock: show its import preview, and nothing else.
    ///
    /// SwiftUI made `deck`'s window for this open (docs/MULTIWINDOW_FINDINGS.md §3.2). A preview needs no window
    /// of its own, so when another window can carry the sheet the new one closes, as for a file that re-uses an
    /// empty window. Here any other window will do, even one that is playing: a sheet displaces nothing. Never
    /// one already showing a sheet, because SwiftUI would drop the second without a word.
    ///
    /// The hop is `.onOpenURL`'s, for the same reason: the callback comes before the window is registered.
    func previewSettingsFile(_ url: URL, openedInto deck: WindowDeck) {
        Task { @MainActor in
            guard !deck.hasClosed else { return }
            // Behind the licence gate the sheet would sit on top of the gate, which disables everything else.
            guard LicenseManager.shared.gateDecision != .gated else {
                NSLog("[SETTINGS] a file was not opened: the app is gated")
                return
            }
            prune()
            let others = NSApp.orderedWindows.compactMap { entries[ObjectIdentifier($0)]?.deck }.filter { $0 !== deck }
            // A window already showing an import comes first: it comes forward, and `previewFile` declines.
            let target = others.first { $0.settingsImport.importing != nil }
                ?? others.first { $0.window?.attachedSheet == nil }
            if deck.window != nil, let target {
                deck.window?.close()
                target.window?.makeKeyAndOrderFront(nil)
                target.settingsImport.previewFile(url)
                return
            }
            deck.settingsImport.previewFile(url)
        }
    }

    /// An empty deck a newly-opened file could be loaded into instead of leaving a stray window.
    /// Prefers the front one, so "the front window has no media" is answered literally when it can
    /// be. Never returns `excluding`, and never a deck with media or a stream of its own.
    func emptyDeckToReuse(excluding deck: WindowDeck) -> WindowDeck? {
        prune()
        let candidates = entries.values.compactMap(\.deck).filter { $0 !== deck && $0.isEmptyDeck }
        if let front = frontmostDeckWindow, let d = entries[ObjectIdentifier(front)]?.deck,
           candidates.contains(where: { $0 === d }) {
            return d
        }
        return candidates.first
    }

    private func scheduleClaimLapse() {
        lapseTask?.cancel()
        lapseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.claimGracePeriod)
            guard !Task.isCancelled, let self else { return }
            self.lapsePendingClaims = true
            self.applyArbitration("claim grace expired")
            self.lapsePendingClaims = false
        }
    }

    // MARK: - The soft-retirement seam

    /// A live source is about to take the display. Called by NDI, WHEP and SRT through the hooks
    /// installed in `init`, and by the synthetic harness through the same entry point.
    ///
    /// ⚠️ TWO DIFFERENT VERBS, AND THE DISTINCTION IS THE WHOLE POINT. The deck the stream is taking
    /// the display FROM — the one whose renderer the routers point at — genuinely loses its file:
    /// its picture is about to be something else, so `stop()` (a full unload) is the honest verb,
    /// and it is what leaves no stale duration, end timecode or scrubber length behind the live
    /// source. EVERY OTHER DECK merely stops being allowed to play, and must keep its paused frame,
    /// scopes, inspector and frame export — so it gets `yieldTransport()`.
    ///
    /// This used to be one closure capturing one engine and calling `stop()` on it, which was wrong
    /// in both directions at once: it unloaded a file it had no business unloading, and it left
    /// every other deck playing into a renderer it no longer owned.
    func liveStreamWillActivate() {
        prune()
        for entry in entries.values {
            guard let deck = entry.deck, let engine = deck.engine else { continue }
            if deck === hostDeck { engine.stop() } else { engine.yieldTransport() }
        }
    }
}

// MARK: - The representable

/// Mounts a zero-size NSView whose only job is to hand its NSWindow to `DeckRegistry`.
///
/// A sibling of `WindowConfigurator` (PlayerWindow.swift), which does the same reach-for-the-window
/// trick for aspect locking and the traffic-light fade.
struct WindowDeckRegistrar: NSViewRepresentable {
    let deck: WindowDeck
    let engine: FrameEngine
    let renderer: MetalVideoRenderer?
    /// This window's chrome state, so the menu bar can reach it — see `WindowDeck.chrome`.
    let chrome: WindowChrome

    func makeNSView(context: Context) -> NSView {
        // Populate BEFORE the view can be added to a window, so `viewDidMoveToWindow` — and
        // therefore `DeckRegistry.register` — never observes a half-built deck. Plain stored
        // properties on a non-@Published class, so this cannot invalidate a view mid-update.
        deck.engine = engine
        deck.renderer = renderer
        deck.chrome = chrome
        return DeckHostView(deck: deck)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        deck.engine = engine
        deck.renderer = renderer
        deck.chrome = chrome
    }
}

/// The NSView that owns the window callback. `viewDidMoveToWindow` fires with the window in hand
/// on insertion and with nil on teardown — the register/deregister pair, with identity, that
/// `.onAppear`/`.onDisappear` cannot supply.
private final class DeckHostView: NSView {
    private let deck: WindowDeck
    /// Guards against a re-entrant callback for the SAME window (AppKit may call this more than
    /// once) and gives the nil case the identity it needs to deregister the right entry.
    ///
    /// ⚠️ WEAK, AND THAT IS THE FIX FOR A LEAK OF THE WHOLE WINDOW. This view lives inside the window,
    /// so a strong reference back to it is a cycle, and closing a window does not remove its views:
    /// `viewDidMoveToWindow(nil)`, the only place this was cleared, never runs on a close. MEASURED
    /// (2026-10-21): every closed window, its view graph and its FrameEngine stayed alive, 25 created
    /// and 0 destroyed. A close is deregistered by `NSWindow.willCloseNotification` (DeckRegistry), so
    /// nothing here needs the window to outlive it.
    private weak var registeredWindow: NSWindow?

    /// THE TITLE'S FILE-SIDE TRIGGER, AND IT LIVES HERE FOR A LIFETIME REASON.
    ///
    /// It used to be a `.onChange(of: deck.windowTitle, initial: true)` in ContentView's body.
    /// That is edge-triggered on a derived string, and it fires for the first time while this view
    /// is not yet in a window — so `applyWindowTitle` had nowhere to write, the write was dropped
    /// (see the note there), and because a load only moves that string ONCE, the observer never
    /// fired again. What actually repaired the title afterwards was the arbitration pass, reached
    /// from `NSApplication.didBecomeActiveNotification` — i.e. the title was being fixed by the
    /// user activating the app, which is why opening a menu appeared to fix it.
    ///
    /// Held here because this object's lifetime IS the window's: `viewDidMoveToWindow` gives both
    /// the moment to subscribe (window in hand, so nothing can be dropped) and the moment to tear
    /// down. A view-body modifier has neither.
    private var titleObservers: Set<AnyCancellable> = []

    init(deck: WindowDeck) {
        self.deck = deck
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window !== registeredWindow else { return }
        if let previous = registeredWindow {
            DeckRegistry.shared.deregister(window: previous)
        }
        registeredWindow = window
        if let window {
            DeckRegistry.shared.register(deck, window: window)
            observeTitleInputs()
        } else {
            titleObservers.removeAll()
            deck.window = nil
        }
    }

    /// Subscribe to everything `WindowDeck.displayName` reads.
    ///
    /// THREE INPUTS, AND WHAT EACH ONE IS ACTUALLY FOR:
    ///
    ///   * `currentURL` — the load edge that matters. It is published in `loadAsset`'s COMMIT
    ///     phase, synchronously, and `displayName` already falls back to its `lastPathComponent`,
    ///     so this is what makes the correct name appear at load time rather than when metadata
    ///     lands. It is also cleared by `stop()`, so it carries the unload edge too.
    ///   * `metadata` — no longer read by `displayName` (it was never cleared, so it named a departed
    ///     file; colour S6 L3). Still subscribed: it costs one coalesced re-derivation per load.
    ///   * `hasMedia` — belt to the URL's braces. Every path that sets it also sets `currentURL`,
    ///     so it adds no edge that is reachable today; it is here so a future load path that
    ///     establishes media without going through `currentURL` cannot leave a window unnamed.
    ///
    /// The engine is captured, not re-read: it is ContentView's `@StateObject`, created once per
    /// window and never swapped, and `makeNSView` assigned it before this view could exist.
    private func observeTitleInputs() {
        titleObservers.removeAll()
        guard let engine = deck.engine else { return }

        // `Published.Publisher` replays its current value on subscribe, so this also performs the
        // initial derivation — a window adopted after a file was already loaded gets named.
        let inputs: [AnyPublisher<Void, Never>] = [
            engine.$currentURL.map { _ in () }.eraseToAnyPublisher(),
            engine.$metadata.map   { _ in () }.eraseToAnyPublisher(),
            engine.$hasMedia.map   { _ in () }.eraseToAnyPublisher(),
            // The Inspector's Range override is a title marker too (0.9.6 UI polish item 36).
            engine.$rangeOverride.map { _ in () }.eraseToAnyPublisher(),
        ]

        Publishers.MergeMany(inputs)
            .sink { [weak deck] _ in
                // Deferred, never inline — `@Published` publishes from `willSet`, so the value
                // this title is derived FROM has not landed yet. See `setNeedsWindowTitle`.
                MainActor.assumeIsolated { deck?.setNeedsWindowTitle() }
            }
            .store(in: &titleObservers)
    }
}
