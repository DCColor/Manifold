//
//  DisplayTransformControl.swift — §6.3 tiers 1–3 in the control bar. Phase 2b.
//
//  Tier 1: the mode name, always visible, small, with a warning marker in Bypass.
//  Tier 2: the pulldown, plain language, MEANING as the subtitle rather than mechanism.
//  Tier 3: the chain, one disclosure inside the pulldown's popover.
//
//  ── ⚠️ ITS OWN FILE, AND ITS OWN View STRUCTS, ON PURPOSE ───────────────────────────────────
//
//  `ContentView`'s body is at the Swift type-checker's limit — §6.7 records the build failing
//  outright ("unable to type-check this expression in reasonable time") when Phase 2a tried to add
//  one `.onChange` to it, and that file already documents the same constraint on
//  `transportKeys.attach`. Everything here is therefore a separate `View` with its own body, and
//  `ContentView` gains exactly one element in the control-bar `HStack` and no modifiers.
//
//  ── ⚠️ EVERY MODE CHANGE GOES THROUGH `DeckRegistry.setDisplayTransform` ────────────────────
//
//  §6.7's Phase 2b constraint, and it is not a style preference. That function writes the owning
//  `WindowChrome` *and* forwards to that deck's renderer, because `ContentView` cannot afford the
//  `.onChange` that would otherwise carry the value. **A direct write to `chrome.displayTransform`
//  moves this control and the menu checkmark and NOT the picture, with no observer to catch it** —
//  it would look like it works. There are no writes to `chrome.displayTransform` in this file.
//

import SwiftUI
import AppKit

// MARK: - The control-bar item

/// The display-transform pulldown for ONE window, plus its standing Bypass marker.
///
/// Reads this window's `WindowChrome` directly (it is in scope — this view is inside the window),
/// and writes only through the registry. That asymmetry is the constraint above: the READ side can
/// observe, the WRITE side must go through the one mutator.
struct DisplayTransformControl: View {
    let deck: WindowDeck
    @ObservedObject var chrome: WindowChrome
    /// The file gives the renderer no picture (audio-only). The pulldown greys; the chain popover stays reachable by its
    /// key, and says why. An input, not read off the deck: SwiftUI re-draws this view only when an input changes.
    var greyed = false
    /// Per window, owned here. Lifetime is this control's, which is the window's.
    @StateObject private var chainModel = DisplayChainModel()

    private var mode: DisplayTransformMode { chrome.displayTransform }
    private var isBypass: Bool { mode == .bypass }

    var body: some View {
#if DEBUG
        let _ = ScopePerf.count("body.DisplayTransformControl")
#endif
        // Interlaced I4: the field-view control beside this one, only while the source offers it (a woven interlaced
        // file), so every other source's control bar holds exactly what it did. Its own file and view (the header's reason).
        // One HStack in both cases, so the transform item keeps its identity (and an open chain popover) when it changes.
        HStack(spacing: 8) {
            transformItem
            if chrome.fieldViewOffered {
                FieldViewControl(deck: deck, chrome: chrome)
            }
        }
    }

    /// Greyed, the tooltip says why, in the chain readout's words (a still: "Still image: shown as macOS shows it").
    private var greyedHelp: String? { greyed ? chainModel.chain.soleLine : nil }

    /// The display-transform item itself: badge, pulldown and the chain popover.
    private var transformItem: some View {
        HStack(spacing: 5) {
            // ⚠️ THE BADGE IS A SIBLING OF THE MENU, NOT ITS LABEL, AND THAT IS A MEASURED FIX.
            //
            // It was inside the `Menu`'s label first, as an amber `Capsule` with black text. It
            // rendered as PLAIN WHITE TEXT: `.menuStyle(.borderlessButton)` strips a label's
            // background and foreground and lets the control bar's own
            // `.foregroundStyle(.white.opacity(0.9))` win. Caught by sampling the capture —
            // **zero non-grey pixels anywhere in the indicator** — not by looking at it, because
            // bold white "⚠ BYPASS" looks deliberate in a screenshot.
            //
            // Outside the menu label it is an ordinary view and keeps its colours, the same way
            // the scopes-tray button keeps its green.
            // Colour S2: while a hold is showing another mode, its badge replaces the Bypass one —
            // the picture is not in the chosen mode, and that is what has to be said.
            if let held = chrome.heldDisplayTransform {
                compareBadge(held)
            } else if isBypass {
                bypassBadge
            }

            Menu {
                menuContent
            } label: {
                label
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(greyed)
            .opacity(greyed ? 0.35 : 1)
            // On the Menu itself, not its label view, which the borderless style may strip (FieldViewControl does the same).
            .accessibilityLabel("Display Transform")
            .accessibilityValue(isBypass ? "Bypass, no color management"
                                         : (mode == .reference ? "Reference, BT.1886" : "macOS"))
        }
        .help(greyedHelp ?? (isBypass
              ? "Display transform: BYPASS — no color management. Diagnostic only."
              : (mode == .reference
                 ? "Display transform: Reference — BT.1886 for this display"
                 : "Display transform: macOS — what your client will see")))
        .onAppear { chainModel.bind(deck: deck) }
        // Keeps the chain's Transform line honest when the mode is changed from the Color MENU
        // rather than from this pulldown. `chrome` is observed, so this fires for both routes.
        .onChange(of: chrome.displayTransform) { _, _ in chainModel.refresh() }
        .onChange(of: chrome.heldDisplayTransform) { _, _ in chainModel.refresh() }
        .onChange(of: greyed) { _, _ in chainModel.refresh() }
        // ⚠️ TIER 3 IS PRESENTED FROM HERE, NOT FROM `ContentView`. The presentation modifier has
        // to live on a view in this file — see the header on why `ContentView` cannot take one.
        .popover(isPresented: $chrome.showTransformChain, arrowEdge: .bottom) {
            DisplayChainReadout(model: chainModel)
                // Recompute on OPEN as well as on the screen events: the window may have been
                // dragged to another display while the popover was closed, and a readout that is
                // stale the moment it is opened is worse than none.
                .onAppear { chainModel.refresh() }
        }
    }

    // MARK: Tier 1 — always visible

    /// ⚠️ **THE STANDING BYPASS INDICATOR — §6.1 REQUIRES IT AND SAYS WHY.** Bypass "is never
    /// *correct*, only diagnostic", and on a display already calibrated to 709/2.4 it is close to
    /// Reference *by coincidence* — so it "needs a standing indicator so nobody judges a picture in
    /// it three days after leaving it there."
    ///
    /// It is deliberately loud: filled amber capsule, warning glyph, the word BYPASS. Not a tint on
    /// an icon, which is what the rest of this control bar uses for ordinary state and which is
    /// exactly what someone stops seeing after an hour. **Nothing is drawn in OS mode** — the
    /// default state carries no marker at all, so the marker's presence always means something.
    private var bypassBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .imageScale(.small)
            Text("BYPASS")
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.orange))
        .foregroundStyle(.black)
        .accessibilityLabel("Display transform: Bypass, no color management")
        .accessibilityAddTraits(.isStaticText)
    }

    /// Colour S2 — the hold-to-compare marker, a sibling of the menu for the Bypass badge's measured reason
    /// (inside the menu label it would be stripped to white). The app's yellow since 2026-10-25: the user is
    /// holding it, an assertion like an override; amber stays the Bypass badge's, a warning.
    private func compareBadge(_ held: DisplayTransformMode) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "hand.raised.fill")
                .imageScale(.small)
            Text("COMPARING: \(held.compareLabel)")
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.appYellow))
        .foregroundStyle(.black)
        .accessibilityLabel("Comparing against \(held.compareLabel) while the key is held")
        .accessibilityAddTraits(.isStaticText)
    }

    /// The menu's own label — tier 1's "mode name in the control bar". Kept plain, because
    /// anything styled here is stripped by the borderless menu style; the marker is the badge.
    @ViewBuilder
    private var label: some View {
        HStack(spacing: 4) {
            Image(systemName: "display")
            Text(isBypass ? "Bypass" : (mode == .reference ? "Reference" : "macOS"))
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .fixedSize()
        }
    }

    // MARK: Tier 2 — the pulldown

    /// §6.3's pulldown. Reference since colour S1 (§6.11), with §6.3's subtitle.
    ///
    /// The separator before Bypass is load-bearing and §6.3 says so: it "says 'different kind of
    /// thing' before anyone reads a word."
    @ViewBuilder
    private var menuContent: some View {
        Toggle(isOn: binding(for: .os)) {
            Text(Self.rowLabel(DisplayTransformMode.os.menuTitle, DisplayTransformMode.os.menuSubtitle))
        }
        Toggle(isOn: binding(for: .reference)) {
            Text(Self.rowLabel(DisplayTransformMode.reference.menuTitle, DisplayTransformMode.reference.menuSubtitle))
        }
        Divider()
        Toggle(isOn: binding(for: .bypass)) {
            Text(Self.rowLabel(DisplayTransformMode.bypass.menuTitle, DisplayTransformMode.bypass.menuSubtitle))
        }
        Divider()
        // Tier 3 lives behind one more step, per §6.3's progressive disclosure: "available, not
        // prominent".
        // ⚠️ DEFERRED BY ONE RUNLOOP TURN, AND WITHOUT THIS THE POPOVER NEVER APPEARS.
        // Setting the presentation flag synchronously inside a menu action loses the race with the
        // menu's own dismissal: the state flips while the `NSMenu` is tearing down, the anchor is
        // mid-transition, and nothing is presented. Measured — the first version simply did
        // nothing when the item was clicked, with no error anywhere.
        Button("Show Transform Chain…") {
            DispatchQueue.main.async { chrome.showTransformChain = true }
        }
        // The catalog's action (Show/Hide Transform Chain), in the form this item performs: it only shows.
        .accessibilityLabel("Show Transform Chain")
    }

    /// ⚠️ **THE SUBTITLE IS ONE `AttributedString` IN ONE `Text`, AND THAT IS THE THIRD ATTEMPT.**
    ///
    /// Attempt 1 drew its own `Image(systemName: "checkmark")` at `.opacity(checked ? 1 : 0)` with
    /// the subtitle in a `VStack`: a checkmark on BOTH rows (AppKit does not honour a zero-opacity
    /// image in a menu item) and no subtitles (a `VStack` label is flattened to its first `Text`).
    ///
    /// Attempt 2 — §6.8's recorded fix — moved to `Toggle` for a real checkmark and put the
    /// subtitle in a **second `Text`** in the label, which is the documented form. **§6.8 recorded
    /// that as fixed and it was not.** A luminance scan of the rendered menu shows the row at
    /// single-line height with no subtitle pixels anywhere: title text peaks at 227, the band
    /// beneath it never leaves the menu's own gradient. The second `Text` was silently dropped.
    ///
    /// Attempt 3, measured against four alternatives in an isolated harness before it was written
    /// here (a second `Text`, a `Label`, a plain `"\n"` in one `Text`, and an `AttributedString`):
    /// **a plain newline draws both lines but in one style, and only the `AttributedString` draws a
    /// real subtitle** — smaller, secondary-coloured, and still under `Toggle`'s own checkmark.
    /// §6.3 is explicit that "the subtitles do the teaching", so this is the difference between a
    /// control that explains itself and one that merely looks like it does.
    ///
    /// ⚠️ **AND IT IS ONLY EVER TRUE IF IT IS MEASURED.** Two of the three attempts above rendered
    /// as something plausible. Anything that changes this construction gets a luminance scan of the
    /// subtitle band, not a look.
    static func rowLabel(_ title: String, _ subtitle: String) -> AttributedString {
        var t = AttributedString(title)
        t.font = .system(size: 13)
        var s = AttributedString("\n" + subtitle)
        s.font = .system(size: 11)
        s.foregroundColor = .secondaryLabelColor
        return t + s
    }

    /// `Toggle` is what makes AppKit draw a REAL checkmark — the same mechanism `RasterSizeCommands`
    /// and the Color menu already use, which is also what keeps this pulldown and the Color menu
    /// looking identical rather than merely agreeing in state.
    private func binding(for m: DisplayTransformMode) -> Binding<Bool> {
        Binding(
            get: { mode == m },
            set: { isOn in
                guard isOn else { return }   // unchecking a radio item is not a command
                set(m)
            }
        )
    }

    /// THE ONLY WRITE PATH. See the file header.
    ///
    /// `on: deck` names THIS window rather than relying on the key-window lookup. The pulldown is
    /// physically inside one window's control bar, so the deck it applies to is not in question —
    /// and making it explicit removes any dependence on what `NSApp.keyWindow` reports while an
    /// `NSMenu` is tracking.
    private func set(_ m: DisplayTransformMode) {
        DeckRegistry.shared.setDisplayTransform(m, on: deck)
        chainModel.refresh()
    }
}

// MARK: - Tier 3 — the chain

/// The transform chain, as a popover attached to the control.
///
/// Presented from `ContentView`'s control bar via `.popover` on the item — see `chainPopover`
/// below, which exists so the presentation modifier is attached HERE and not in `ContentView`.
struct DisplayChainReadout: View {
    @ObservedObject var model: DisplayChainModel

    var body: some View {
#if DEBUG
        let _ = ScopePerf.count("body.DisplayChainReadout")
#endif
        if let sole = model.chain.soleLine {
            Text(sole)
                .font(.callout)
                .padding(14)
                .frame(width: 430, alignment: .leading)
        } else {
            chainBody
        }
    }

    private var chainBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Transform chain")
                .font(.headline)

            row("Source",    sourceText)
            if let tags = model.chain.tags {
                row("Tags", tags)
            }
            row("Chroma",    model.chain.chroma)
            if let lut = model.chain.lut {
                lutRow(lut)
            }
            row("Transform", model.chain.transform)
            // Interlaced I4 (§4): after Transform, an interlaced source only.
            if let fields = model.chain.fields {
                row("Fields", fields)
            }
            row("Display",   model.chain.display)
            row("Headroom",  model.chain.headroom)
            if let buffer = model.chain.buffer {
                row("Buffer", buffer)
            }

            if let verdict = model.chain.verdict {
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: model.chain.isConverting
                          ? "arrow.triangle.branch" : "equal.circle")
                        .foregroundStyle(model.chain.isConverting ? Color.orange : Color.secondary)
                        .accessibilityHidden(true)
                    Text(verdict)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // ⚠️ SAID HERE BECAUSE THIS IS WHERE SOMEONE IS LOOKING WHEN THE PICTURE MOVED AND THE
            // WAVEFORM DID NOT. §6.5 finding 4: the scopes sample upstream of the display
            // transform, so they measure what is in the file and are immune to this control. "A
            // user who sees the picture change and the waveform hold still will otherwise read it
            // as a bug."
            // Colour S1: this display's calibration — per DISPLAY, not per window (§6.11 decision 1).
            Divider()
            DisplayCalibrationSection(screen: model.currentScreen, applies: model.chain.calibrationApplies,
                                      hdrPicture: model.chain.pictureIsHDR)

            Divider()
            Text(model.chain.fields == nil
                 ? "Scopes are unaffected by this setting — they measure the file, not the display."
                 : "Scopes are unaffected by these settings — they measure the file, not the display.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 430, alignment: .leading)
    }

    /// The Color control's colour, for the readout's text (LG session, 2026-10-22): an override's words on the Source
    /// line and an applied LUT's line, so the readout marks what the face marks. The app's yellow since 2026-10-25;
    /// the popover follows the appearance, so in light it is the yellow's darker text variant (`AppYellow.textOnLightHex`,
    /// ≥ 4.5:1), as the amber it replaced had a darker light variant. Computed, not stored: it follows the highlight colour.
    /// Since 2026-10-27 the player window is always dark (`WindowSizer.bind`), so this popover is too and this is the
    /// highlight itself; the light branch stays for any surface that really is light.
    static var assertion: Color { Color.appYellowText }

    /// The Source line, its override words (when overridden) in the app's yellow.
    private var sourceText: Text {
        let source = model.chain.source
        guard let words = model.chain.overriddenWords, source.hasSuffix(words) else { return Text(source) }
        return Text(source.dropLast(words.count)) + Text(words).foregroundColor(Self.assertion)
    }

    private func row(_ label: String, _ value: String) -> some View {
        row(label, Text(value))
    }

    /// The LUT row with its FILE NAME ON A LINE OF ITS OWN, one line, truncated in the middle, and the rest of the line
    /// below it, wrapping as before (docs/BUGS.md, 0.9.6 UI polish batch 4 item 1). Wrapped inside the line, a long name
    /// was broken mid-word and hyphenated, which reads as a name the file does not have. Not `FileNameText.wrappable`:
    /// this readout is selectable, and its zero-width spaces would be copied with the text.
    @ViewBuilder private func lutRow(_ lut: String) -> some View {
        let tint = model.chain.lutApplied ? Self.assertion : Color.secondary
        if let name = model.chain.lutName, let range = lut.range(of: name) {
            let head = String(lut[..<range.lowerBound]) + name
            let tail = String(lut[range.upperBound...])
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("LUT")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 70, alignment: .trailing)
                VStack(alignment: .leading, spacing: 1) {
                    Text(head)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(name)
                    if !tail.isEmpty {
                        Text(tail.hasPrefix(" — ") ? String(tail.dropFirst(3)) : tail)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(tint)
                .textSelection(.enabled)
            }
        } else {
            row("LUT", Text(lut).foregroundColor(tint))
        }
    }

    private func row(_ label: String, _ value: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
            value
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Colour S1: this display's calibration

/// "Is this display calibrated to BT.1886 (Rec. 709), and what are its white and black?" — §6.11,
/// decisions 1 and 2. Inside the chain readout because that is where the display is already named,
/// so the statement is made about the display the user is looking at, and it costs no new surface:
/// no new control-bar item, no new modifier on `ContentView`.
///
/// Per DISPLAY: the same record applies to every window on that display, and moving a window to
/// another display shows that display's record. Default off, Lw 100, Lb 0 (= gamma 2.4). The
/// white and black fields are greyed while "calibrated" is on, because the display applies them.
///
/// Only Reference reads the record (macOS mode leaves the conversion to ColorSync; Bypass sends the codes
/// untouched), so outside Reference the whole section is disabled and says so (Robbie, 2026-10-24). `.disabled`
/// reaches Accessibility as each control's enabled state. Nothing is written: the stored record is untouched and
/// takes effect the moment Reference is chosen.
///
/// The whole record applies to SDR pictures only: Reference shows PQ and HLG absolute (1.0 = 100 nits), and
/// `ReferencePlan.make` returns from its PQ and HLG arms before it reads `calibrated`, `whiteNits` or `blackNits` (the
/// renderer's only use of the record, `MetalVideoRenderer`'s plan). So for an HDR picture the whole section is greyed
/// with one note (0.9.1). The stored values are kept and apply again to the next SDR picture.
///
/// The labels say what they ask for (Robbie, 2026-11-02); the stored keys are unchanged (`DisplayCalibrationStore`).
struct DisplayCalibrationSection: View {
    let screen: NSScreen?
    /// The window is in Reference. `DisplayChain.calibrationApplies`.
    let applies: Bool
    /// The picture is PQ or HLG. `DisplayChain.pictureIsHDR`.
    let hdrPicture: Bool
    @ObservedObject private var store = DisplayCalibrationStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let screen {
                let cal = store.calibration(for: screen)
                Text("This display — \(screen.localizedName)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                // Greyed, with one note, where the record does nothing: outside Reference, and for an HDR picture. The note
                // comes first, directly under the display's name, so it is read before the greyed controls (Robbie, 2026-11-03).
                let inactiveNote: String? = !applies ? "These settings apply in Reference mode only."
                    : hdrPicture ? "These settings apply to SDR sources only. HDR is shown absolute (1.0 = 100 nits)." : nil
                if let inactiveNote { caption(inactiveNote) }
                // An AppKit checkbox, not a SwiftUI Toggle: in this popover a Toggle's name never reached Accessibility,
                // neither its title nor `.accessibilityLabel` (MEASURED twice, 2026-11-02: only its role and value).
                // NSButton's title is its AXTitle. The fields below are named with `.accessibilityLabel`, which works.
                CalibratedCheckbox(title: "This display is calibrated to BT.1886 (Rec. 709)", isOn: cal.calibrated) {
                    var c = cal; c.calibrated = $0; store.set(c, for: screen)
                }
                .disabled(inactiveNote != nil)
                .fixedSize()
                if inactiveNote == nil {
                    caption("Check only if the monitor itself applies BT.1886, e.g. hardware-calibrated. "
                            + "Manifold then sends the picture untouched.")
                }
                let fieldsGreyed = inactiveNote != nil || cal.calibrated
                VStack(alignment: .leading, spacing: 4) {
                    nitsField("Display white (cd/m²)", value: cal.whiteNits, dimmed: fieldsGreyed) { var c = cal; c.whiteNits = $0; store.set(c, for: screen) }
                    nitsField("Display black (cd/m²)", value: cal.blackNits, dimmed: fieldsGreyed) { var c = cal; c.blackNits = $0; store.set(c, for: screen) }
                }
                .disabled(fieldsGreyed)
                if inactiveNote == nil {
                    caption("From your calibration report. Black 0 = gamma 2.4.")
                }
            } else {
                Text("No display").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// `dimmed`: the field is greyed, the section being inactive or the display calibrated. `.disabled` does not grey a `Text`, so its label takes the checkbox title's colour.
    private func nitsField(_ label: String, value: Double, dimmed: Bool, set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.caption)
                .foregroundStyle(dimmed ? Color(nsColor: .disabledControlTextColor) : Color.primary)
                .accessibilityHidden(true)   // the field carries the name; read once, not twice
            TextField(label, value: Binding(get: { value }, set: set),
                      format: .number.precision(.fractionLength(0...3)))
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .frame(width: 64)
                .accessibilityLabel(label)
        }
    }
}

/// The This display checkbox: an `NSButton` checkbox at the caption size, so its title is its accessible name.
///
/// ⚠️ ITS ENABLED STATE IS `.disabled` AT THE CALL SITE, READ FROM THE ENVIRONMENT, AND NEVER A PROPERTY OF ITS OWN.
/// SwiftUI's host writes `environment.isEnabled` onto a hosted `NSControl` on every environment change, without calling
/// `updateNSView`, and also when a popover first shows. A separate `enabled` property therefore lost to the host (0.9.1:
/// clickable in macOS mode, then greyed after a click until the next environment change). MEASURED 2026-11-03, offscreen
/// probe, in a window and in an `NSPopover`.
private struct CalibratedCheckbox: NSViewRepresentable {
    let title: String
    let isOn: Bool
    let set: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: context.coordinator, action: #selector(Coordinator.toggled(_:)))
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        button.controlSize = .small
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.set = set
        button.title = title
        button.state = isOn ? .on : .off
        button.isEnabled = context.environment.isEnabled
    }

    final class Coordinator: NSObject {
        var set: ((Bool) -> Void)?
        @objc func toggled(_ sender: NSButton) { set?(sender.state == .on) }
    }
}
