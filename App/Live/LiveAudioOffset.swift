//
//  LiveAudioOffset.swift — the per-source audio offset O, stage B (docs/AUDIO_RESAMPLER_DESIGN.md
//  §19.4, §19.8): the session value per window, its standing indicator, and the control.
//
//  O > 0 = the sound is heard LATER. The mechanism is stage A's (§19.1, §19.7): FrameEngine hands
//  the value to the steering, which moves its line and requests ONE splice, or refuses an advance
//  the queue cannot cover. This file is only the user's side of that:
//
//    * THE SESSION VALUE. Set at connect from the bookmark the stream was connected from (nil = 0),
//      or 0 for anything without one (NDI, a pasted URL, the DEBUG ⌃⌥D override). The nudge keys and
//      the control edit it. It lasts for the connect: every live-audio session the transport opens
//      inside it starts on it (`FrameEngine.liveAudioSessionOffset`).
//    * SAVE TO BOOKMARK persists it into that bookmark, and nothing else does. Editing the field in
//      the Stream Sources sheet changes the STORED value, which applies from the next connect.
//    * THE INDICATOR, whenever O ≠ 0: a control-bar badge and the window-title suffix
//      " — A/V +80 ms" (`WindowDeck.windowTitle`). Nothing is drawn over the picture — the same rule
//      the Bypass marker was placed under (COLOR_MANAGEMENT_FINDINGS.md §6.8). ⚠️ The badge lives in
//      the control bar and so hides with the OVERLAY HUD exactly as the Bypass badge does; the title
//      is the part that does not auto-hide. Full screen has no marker: accepted, as for Bypass.
//    * REFUSALS ARE SAID, never applied in part: an advance the queue cannot cover, a value outside
//      the range, pinned mode. In plain words, in the window's notice banner.
//    * HLS: no offset. Apple's player owns the audio; the control is disabled and says so.
//

import SwiftUI
import AppKit
import ManifoldCore
import StreamBookmarkModel
import ShortcutRegistry

// MARK: - The session value, per window

@MainActor
final class LiveAudioOffsetModel: ObservableObject {
    /// O for the current connect, ms. 0 when nothing is connected or nothing was set.
    @Published private(set) var sessionMs = 0
    /// The bookmark this connect came from, and its stored value at connect or at the last save.
    @Published private(set) var bookmarkID: UUID?
    @Published private(set) var bookmarkName: String?
    @Published private(set) var savedMs: Int?
    @Published private(set) var source: LiveSource?

    private weak var deck: WindowDeck?

    init(deck: WindowDeck) { self.deck = deck }

    /// The one-line note the disabled HLS control carries.
    static let hlsNote = "HLS streams can’t take an audio offset."

    /// An offset can be applied to this connect: a live source Manifold plays the audio of.
    var isAvailable: Bool { source != nil && source != .hls }

    /// The saved value differs from the session's: Save to Bookmark has something to do.
    var differsFromSaved: Bool { bookmarkID != nil && (savedMs ?? 0) != sessionMs }

    // MARK: Connect

    /// A connect is starting from this window (`DeckRegistry.connectLive`, the one funnel). The
    /// session value is the bookmark's, or 0; it is handed to the engine BEFORE the transport opens
    /// its audio session, so the first anchor places it with no splice.
    func prepare(source: LiveSource, bookmark: StreamBookmark?) {
        self.source = source
        bookmarkID = source == .hls ? nil : bookmark?.id
        bookmarkName = source == .hls ? nil : bookmark?.name
        savedMs = source == .hls ? nil : bookmark?.audioOffsetMs
        sessionMs = source == .hls ? 0 : (bookmark?.audioOffsetMs ?? 0)
        deck?.engine?.liveAudioSessionOffset = Double(sessionMs) / 1000
        // A saved advance the first anchor cannot cover is refused there (docs/COLOR_MANAGEMENT_FINDINGS.md
        // §6.10, decision 7): the engine is already at 0 when this is called, from the audio pump.
        deck?.engine?.onLiveAudioStartOffsetRefused = { [weak self] requested, available in
            DispatchQueue.main.async { self?.startRefused(requestedSeconds: requested, availableSeconds: available) }
        }
        NSLog("[AUDIO-OFFSET] connect (%@) — session value %@ (%@)",
              String(describing: source), Self.text(sessionMs),
              source == .hls ? "HLS: no offset, Apple’s player owns the audio"
                  : bookmark == nil ? "no saved stream: this connection only"
                  : "from the saved stream’s setting")
        deck?.applyWindowTitle()
    }

    // MARK: Changes

    /// ⌥] / ⌥[ (±1 ms), ⇧ for ±10, and the control's items.
    func nudge(byMs delta: Int) { set(sessionMs + delta) }

    /// Ask for O = `ms`. Applied whole or refused whole, with the refusal said in plain words.
    func set(_ ms: Int) {
        guard isAvailable else {
            if source == .hls { notice(Self.hlsNote) }
            return
        }
        let range = FrameEngine.liveAudioOffsetRangeMs
        guard range.contains(ms) else {
            notice("The audio offset can be set from \(Self.signed(range.lowerBound)) to "
                   + "\(Self.signed(range.upperBound)) ms. It stays at \(Self.text(sessionMs)).")
            return
        }
        guard ms != sessionMs, let engine = deck?.engine else { return }
        if let outcome = engine.setLiveAudioOffset(Double(ms) / 1000) {
            switch outcome {
            case let .applied(_, new, _), let .pending(_, new):
                sessionMs = Int((new * 1000).rounded())
            case let .refusedAdvance(_, _, available, _):
                notice(Self.refusalText(availableSeconds: available, current: sessionMs))
            case .outOfRange:
                notice("The audio offset can be set from \(Self.signed(range.lowerBound)) to "
                       + "\(Self.signed(range.upperBound)) ms.")
            case .disabledPinned:
                notice("The audio offset is off while the resampler ratio is pinned (a debug setting).")
            case .refusedByStage:
                notice("Couldn’t change the audio offset on this stream right now.")
            case .unchanged, .retired:
                break
            }
        } else {
            // Connecting: no audio session yet. The value is placed when it opens.
            engine.liveAudioSessionOffset = Double(ms) / 1000
            sessionMs = ms
        }
        deck?.applyWindowTitle()
    }

    /// Persist the session value into the bookmark this connect came from.
    /// The session's saved advance was refused at the first anchor. The engine runs at 0; so does the
    /// session value. The bookmark keeps its value — Revert to Saved retries it through the normal
    /// test once the stream is running — and the user is told, in the same banner as every refusal.
    private func startRefused(requestedSeconds: Double, availableSeconds: Double) {
        let requested = Int((requestedSeconds * 1000).rounded())
        guard sessionMs == requested else { return }   // the user has moved it since: theirs stands
        sessionMs = 0
        let fromBookmark = bookmarkID != nil && savedMs == requested
        NSLog("[AUDIO-OFFSET] %@ %@ was refused at the start of the session — playing at 0 ms%@",
              fromBookmark ? "the saved" : "the session's", Self.text(requested),
              fromBookmark ? "; the saved stream keeps it" : "")
        notice(Self.startRefusalText(requestedMs: requested, availableSeconds: availableSeconds,
                                     fromBookmark: fromBookmark))
        deck?.applyWindowTitle()
    }

    func saveToBookmark() {
        guard let id = bookmarkID else { return }
        switch StreamBookmarkStore.shared.setAudioOffset(sessionMs, forBookmark: id) {
        case .success(let b):
            savedMs = b.audioOffsetMs
            NSLog("[AUDIO-OFFSET] saved %@ to the saved stream", Self.text(sessionMs))
        case .failure(let e):
            notice(e.message)
        }
    }

    /// Back to what the bookmark has stored (0 for none).
    func revertToSaved() { set(savedMs ?? 0) }

    private func notice(_ text: String) {
        NSLog("[AUDIO-OFFSET] notice: %@", text)
        deck?.engine?.playbackNotice = text
    }

    // MARK: Words

    /// "+80 ms", "−40 ms", "0 ms" — a true minus sign (U+2212), as the badge, the title and the
    /// messages print it. Pure, so callable from any isolation.
    nonisolated static func text(_ ms: Int) -> String { ms == 0 ? "0 ms" : "\(signed(ms)) ms" }
    nonisolated static func signed(_ ms: Int) -> String { ms > 0 ? "+\(ms)" : ms < 0 ? "−\(-ms)" : "0" }

    /// The badge and the title suffix's words.
    nonisolated static func indicator(_ ms: Int) -> String { "A/V \(text(ms))" }

    /// Stage A's refusal, in plain words. The figure is what the queue allows NOW, floored to whole
    /// ms so the sentence never promises a fraction the next press could not deliver.
    static func startRefusalText(requestedMs: Int, availableSeconds: Double, fromBookmark: Bool) -> String {
        let ms = Int((max(0, availableSeconds) * 1000).rounded(.down))
        let head = "The \(fromBookmark ? "saved " : "")audio offset (\(text(requestedMs))) needs more buffered "
            + "sound than this stream has"
        return (ms >= 1
            ? head + " — it can move sound earlier by at most \(ms) ms right now."
            : head + " — sound arrives too close to when it plays.")
            + (fromBookmark ? " Playing at 0 ms; the saved stream keeps \(text(requestedMs))." : " Playing at 0 ms.")
    }

    static func refusalText(availableSeconds: Double, current: Int) -> String {
        let ms = Int((max(0, availableSeconds) * 1000).rounded(.down))
        return ms >= 1
            ? "Can move sound earlier by at most \(ms) ms on this stream right now. It stays at \(text(current))."
            : "Can’t move sound any earlier on this stream right now — it arrives too close to when it plays. It stays at \(text(current))."
    }
}

// MARK: - The control-bar item

/// The audio offset's control and its standing badge, for ONE window. Shown only while this window
/// has a live source. Same construction as `DisplayTransformControl`, for the reasons recorded
/// there: the badge is a SIBLING of the menu (a borderless menu label loses its colours), and this is
/// one element in `ContentView`'s control bar with no modifiers.
struct AudioOffsetControl: View {
    @ObservedObject var model: LiveAudioOffsetModel
    /// The nudge keys in the titles and tooltip come from here, so they follow a rebind in Keyboard Shortcuts.
    @ObservedObject private var shortcuts = ShortcutCenter.shared.registry
    /// The window's calibration mode, opened from this menu (§19.10).
    let calibration: SyncCalibrationModel

    var body: some View {
        HStack(spacing: 5) {
            if model.isAvailable && model.sessionMs != 0 { badge }
            if model.isAvailable {
                Menu { menuContent } label: { label }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    // On the Menu itself, not its label view, which the borderless style may strip.
                    .accessibilityLabel("Audio Offset")
                    .accessibilityValue(LiveAudioOffsetModel.text(model.sessionMs))
            } else {
                // HLS: disabled, and the note is ON the control, not only in a tooltip. Still a menu,
                // so the sync clips and calibration's own note (it is off on HLS too) are reachable.
                Menu { hlsMenuContent } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                        Text("A/V offset — not on HLS")
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .fixedSize()
                    }
                    .opacity(0.45)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Audio Offset")
                .accessibilityValue(LiveAudioOffsetModel.hlsNote)
            }
        }
        .help(model.isAvailable
              ? "Audio offset for this stream: \(LiveAudioOffsetModel.text(model.sessionMs)). "
                + "Positive = sound later." + nudgeKeysHelp
              : LiveAudioOffsetModel.hlsNote)
    }

    /// The tooltip's key sentence, from the registry: " ⌥] / ⌥[ = ±1 ms, ⇧⌥] / ⇧⌥[ = ±10 ms." A pair with a key missing is
    /// left out; with no keys at all, nothing.
    private var nudgeKeysHelp: String {
        func pair(_ later: ShortcutID, _ earlier: ShortcutID, _ amount: String) -> String? {
            guard let l = shortcuts.label(for: later), let e = shortcuts.label(for: earlier) else { return nil }
            return "\(l) / \(e) = ±\(amount)"
        }
        let parts = [pair(.audioLater1, .audioEarlier1, "1 ms"), pair(.audioLater10, .audioEarlier10, "10 ms")].compactMap { $0 }
        return parts.isEmpty ? "" : " " + parts.joined(separator: ", ") + "."
    }

    /// ⚠️ THE STANDING INDICATOR, whenever O ≠ 0. A filled cyan capsule, so it reads as a SETTING
    /// that is on, distinct from Bypass's amber WARNING. Nothing is drawn when O = 0.
    private var badge: some View {
        HStack(spacing: 3) {
            Image(systemName: "waveform")
                .imageScale(.small)
            Text(LiveAudioOffsetModel.indicator(model.sessionMs))
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(Self.badgeColour))
        .foregroundStyle(.black)
        .accessibilityLabel("Audio offset \(LiveAudioOffsetModel.text(model.sessionMs))")
        .accessibilityAddTraits(.isStaticText)
    }

    /// sRGB (0.35, 0.80, 1.00): the pixel check in §19.8 counts this colour.
    static let badgeColour = Color(.sRGB, red: 0.35, green: 0.80, blue: 1.00)

    private var label: some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform")
            Text("A/V")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .fixedSize()
        }
    }

    @ViewBuilder
    private var menuContent: some View {
        // The keys are named in the titles, NOT bound here: a key equivalent on a control-bar
        // menu's item would be a second claimant for the chord (TransportKeyMonitor handles it).
        // The names come from the registry, so a rebind shows here; they were fixed text until 0.9.6
        // (docs/BUGS.md, 0.9.6 UI polish item 4). An action with no key shows its title alone.
        // Assistive technology hears the catalog's titles ("Audio Later by 1 ms"), without the signs and the key glyphs.
        Button(shortcuts.hint("Sound later +1 ms", .audioLater1)) { model.nudge(byMs: 1) }
            .accessibilityLabel(shortcuts.definition(.audioLater1).title)
        Button(shortcuts.hint("Sound earlier −1 ms", .audioEarlier1)) { model.nudge(byMs: -1) }
            .accessibilityLabel(shortcuts.definition(.audioEarlier1).title)
        Button(shortcuts.hint("Sound later +10 ms", .audioLater10)) { model.nudge(byMs: 10) }
            .accessibilityLabel(shortcuts.definition(.audioLater10).title)
        Button(shortcuts.hint("Sound earlier −10 ms", .audioEarlier10)) { model.nudge(byMs: -10) }
            .accessibilityLabel(shortcuts.definition(.audioEarlier10).title)
        Divider()
        Button("Reset to 0 ms") { model.set(0) }
            .disabled(model.sessionMs == 0)
        Divider()
        if let name = model.bookmarkName {
            Button("Save \(LiveAudioOffsetModel.text(model.sessionMs)) to “\(name)”") { model.saveToBookmark() }
                .disabled(!model.differsFromSaved)
            Button("Revert to Saved (\(LiveAudioOffsetModel.text(model.savedMs ?? 0)))") { model.revertToSaved() }
                .disabled(!model.differsFromSaved)
        } else {
            Text("Not a saved stream: this offset lasts for this connection only")
        }
        Divider()
        calibrationItems
    }

    /// Calibration mode and the sync clips (docs/AUDIO_RESAMPLER_DESIGN.md §19.10).
    @ViewBuilder
    private var calibrationItems: some View {
        Button("Calibrate…") { calibration.present() }
        Button("Save Sync Clip…") {
            SyncClipLibrary.saveClip(frameInterval: calibration.frameInterval, window: NSApp.keyWindow)
        }
        Button("Download Sync Clips…") { SyncClipLibrary.openDownload() }
    }

    @ViewBuilder
    private var hlsMenuContent: some View {
        Text(LiveAudioOffsetModel.hlsNote)
        Divider()
        calibrationItems
    }
}
