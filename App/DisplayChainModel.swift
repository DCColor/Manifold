//
//  DisplayChainModel.swift — §6.3 tier 3, the transform chain, for ONE window.
//
//  Three lines: what the source declares, what this window's mode does with it, and what macOS
//  will do on the way to the screen this window is actually on. Phase 2b. A fourth, Buffer, while
//  a live push source (SRT, WHEP) drives the window: its cushion and any raise (§6.10, Stage 0b-2a).
//
//  ── WHY THIS IS RECOMPUTED ON EVENTS AND NOT READ PER FRAME ─────────────────────────────────
//
//  Every input is per-source or per-display: the CICP codes change when a source loads, the mode
//  changes when the user picks one, and the display profile changes when the window moves screens
//  or the screen's profile is reassigned. None of it is per-frame, and parsing a 1024-entry ICC
//  table on every frame to produce text nobody is looking at would be absurd. So the model is
//  driven by `NSWindow.didChangeScreenNotification` and `NSWindow.didChangeScreenProfileNotification`
//  plus an explicit `refresh()` from the control when it opens.
//
//  ⚠️ **THE PROFILE-CHANGE PATH IS WIRED BUT WAS NOT EXERCISED LIVE.** Changing a display's assigned
//  profile means changing a macOS display setting, and this work was done under an explicit
//  instruction not to. §6.8 records it as untested. The SCREEN-change path (dragging a window
//  between displays) was tested and is reported there.
//

import AppKit
import SwiftUI
import CoreGraphics
import ManifoldCore
import ColorimetryModel   // ChromaReadout — the Chroma line (Stage 3b S1)
import FileScan   // FieldView — the Fields row and the Source row's scan (interlaced I4)

/// The three lines of the chain readout, plus the sentence underneath them.
struct DisplayChain: Equatable {
    /// The whole readout, in place of the chain, for a file that never reaches the renderer: "Audio-only file".
    var soleLine: String? = nil
    var source: String
    var transform: String
    var display: String
    /// The plain-language verdict — "macOS is converting…" / "macOS is passing…" — or nil when the
    /// question does not apply (Bypass) or cannot be answered honestly (no comparable curve).
    var verdict: String?
    /// True when the verdict is the "converting" one, so the view can weight it.
    var isConverting: Bool = false
    /// The live push source's buffer — "250 ms + SRT 120 ms", and any raise with its reason
    /// (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, decision 5). nil without one (a file, NDI, HLS).
    var buffer: String? = nil
    /// The chroma the renderer is drawing, against what the source declared (Stage 3b S1, D10):
    /// "4:2:2 10-bit (x422) — native", or the loss and its reason. From the renderer only.
    var chroma: String = "—"
    /// Colour S3: the file's container tags against its own bitstream, when they disagree. nil otherwise.
    var tags: String? = nil
    /// Colour S4: this window's display's EDR headroom — "Highlights up to 4.5× SDR white", or "HDR peak about 1000 nits (10.0× SDR white)" in a reference mode (0.9.6 item 19), or
    /// "Display is in SDR mode". From the renderer's own sample of its window's screen, the one the `[EDR]` log prints.
    var headroom: String = "—"
    /// Colour S6, L3 (D7): the window's LUT — "name.cube — 3D 33³ · tetrahedral · out Rec.2020 PQ (HDR10)
    /// (stated)" — or nil with none. `InterpretationLUTModel.readoutLine`.
    var lut: String? = nil
    /// The LUT's file name, as it appears at the start of `lut`, so the view can let it wrap without a hyphen
    /// (`FileNameText`, docs/BUGS.md, 0.9.6 UI polish batch 4 item 1). `lut` stays plain: the `[CHAIN] LUT` log prints it.
    var lutName: String? = nil
    /// The Source line's override words — "overridden (Override 1·1·9)", its tail — or nil when the source is not
    /// overridden. The view draws them in the Color control's colour, the app's yellow (LG session, 2026-10-22; amber until 2026-10-25).
    var overriddenWords: String? = nil
    /// The LUT is changing the picture (loaded, not bypassed): the view draws the LUT line in the app's yellow, as the face is.
    var lutApplied: Bool = false
    /// The window's chosen mode is Reference, the only mode that reads the display's calibration: the calibration
    /// section is enabled only then (Robbie, 2026-10-24). The chosen mode, not a hold's.
    var calibrationApplies: Bool = false
    /// The PICTURE is PQ or HLG (`pictureTransferCode` 16 or 18: an override or a LUT stated as PQ/HLG counts). Reference
    /// shows it absolute and never reads the display's calibration record (`ReferencePlan.make` returns from its PQ and HLG
    /// arms before it), so the This display section is greyed whole (0.9.1).
    var pictureIsHDR: Bool = false
    /// Interlaced I4: the window's field view (docs/INTERLACED_FINDINGS.md §14). nil unless the source is interlaced.
    var fields: String? = nil
}

@MainActor
final class DisplayChainModel: ObservableObject {

    @Published private(set) var chain = DisplayChain(
        source: "—", transform: "—", display: "—", verdict: nil)

    private weak var deck: WindowDeck?
    private var observers: [NSObjectProtocol] = []

    // MARK: Binding

    /// Attach to a window's deck and start following that window's screen.
    ///
    /// Idempotent — the control calls it from `.onAppear`, and calling it again must not stack
    /// observers.
    ///
    /// ⚠️ **OBSERVES UNFILTERED AND COMPARES THE WINDOW IN THE HANDLER, RATHER THAN REGISTERING
    /// WITH `object: window`.** The obvious version scopes each observer to this deck's `NSWindow`
    /// — but `deck.window` is nil for the first layout passes (it is populated from
    /// `viewDidMoveToWindow`), and it is a plain stored property, not `@Published`, so there is no
    /// event to re-bind on and no way for a view to notice it arriving. Scoped registration would
    /// therefore silently observe nothing on exactly the path that matters. Filtering in the
    /// handler resolves `deck.window` at delivery time, when it is always populated.
    ///
    /// The cost is that every window's model wakes for any window's screen change, and with a
    /// handful of windows that is a pointer comparison and a return.
    func bind(deck: WindowDeck) {
        self.deck = deck
        guard observers.isEmpty else { refresh(); return }

        // ⚠️ BOTH NOTIFICATIONS, AND THEY ARE NOT THE SAME EVENT.
        //   * didChangeScreen        — this window moved to a different display.
        //   * didChangeScreenProfile — the display it is already on was assigned a different
        //                              profile. §6.5's "one stray click in System Settings ▸
        //                              Displays ▸ Colour Profile" arrives here and nowhere else,
        //                              and §6.7 measured the macOS HDR switch doing exactly this
        //                              to the LG.
        for name in [NSWindow.didChangeScreenNotification,
                     NSWindow.didChangeScreenProfileNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let w = note.object as? NSWindow, w === self.deck?.window
                    else { return }
                    self.refresh()
                }
            })
        }

        // ⚠️ THE THIRD EVENT, AND IT IS THE SOURCE SIDE RATHER THAN THE DISPLAY SIDE.
        // Without it the Source line only moved when something re-opened the popover, so a
        // colorimetry override made with the readout OPEN changed the tags, the layer and the
        // picture and left the line reading the old value — measured, §6.8 Phase 2c part 1.
        // Filtered on the renderer the same way the two above filter on the window.
        observers.append(NotificationCenter.default.addObserver(
            forName: MetalVideoRenderer.sourceColorStateDidChange, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let r = note.object as? MetalVideoRenderer,
                      r === self.deck?.renderer else { return }
                self.refresh()
            }
        })
        // And the Chroma row: the renderer's carried format changed, or a source declared its chroma
        // (Stage 3b S1). Same per-renderer filter.
        observers.append(NotificationCenter.default.addObserver(
            forName: MetalVideoRenderer.chromaStateDidChange, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let r = note.object as? MetalVideoRenderer,
                      r === self.deck?.renderer else { return }
                self.refresh()
            }
        })
        // And the Headroom row (colour S4): the renderer re-read its window's screen and it moved — HDR
        // switched, the window moved display, brightness. Same per-renderer filter.
        observers.append(NotificationCenter.default.addObserver(
            forName: MetalVideoRenderer.displayHeadroomDidChange, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let r = note.object as? MetalVideoRenderer,
                      r === self.deck?.renderer else { return }
                self.refresh()
            }
        })
        // And the Fields row (interlaced I4): this deck's field view changed, or its source's scan did.
        observers.append(NotificationCenter.default.addObserver(
            forName: WindowDeck.fieldViewDidChange, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let d = note.object as? WindowDeck, d === self.deck else { return }
                self.refresh()
            }
        })
        // And the Buffer row: a push route activating, a raised cushion, the route released. Same
        // per-renderer filter.
        observers.append(NotificationCenter.default.addObserver(
            forName: LiveBufferReadout.didChange, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let r = note.object as? MetalVideoRenderer,
                      r === self.deck?.renderer else { return }
                self.refresh()
            }
        })
        refresh()
    }

    deinit {
        // `observers` holds opaque tokens, not self-references; removing them off the main actor is
        // safe and `NotificationCenter` is thread-safe for this call.
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: Recompute

    /// Rebuild all three lines from current facts. Cheap enough to call on any of the events above;
    /// never called per frame.
    func refresh() {
        guard let deck else { return }
        // Colour S2: during a hold the chain describes what is ON SCREEN, and says it is held.
        let held = deck.chrome?.heldDisplayTransform
        let mode = held ?? deck.chrome?.displayTransform ?? .os
        let renderer = deck.renderer

        // ── SOURCE ──────────────────────────────────────────────────────────────────────────
        // The codes the RENDERER is using, not the inspector's — they are the ones the layer was
        // configured from, and if the two ever disagree this readout should show the one that
        // decided the picture.
        let pCode = renderer?.sourcePrimariesCode
        let tCode = renderer?.sourceTransferCode
        let sourceCS = renderer?.sourceDerivedColorSpace
        let mCode = renderer?.sourceMatrixCode
        let sourceLine: String
        var overriddenWords: String?
        // Colour S6, L3: a cleared deck holds nil codes, as an untagged file does, so the codes cannot say there is
        // no source; the deck can (`hasSource`). Without it the line named the 709 defaults, and with a LUT stated
        // the scopes named the LUT's space, over no picture at all.
        let present = deck.hasPicture
        // Interlaced I4: the deck's scan, which an unload clears (`.notRead`); the file's metadata is never cleared.
        let scan = present ? deck.lastSourceScan : nil
        if !present || (sourceCS == nil && pCode == nil && tCode == nil && mCode == nil) {
            sourceLine = "no source"
        } else {
            // ⚠️ NAMES THE CODES THE RENDERER IS ACTUALLY USING, NOT THE TAG. An untagged file has
            // no CICP, but it is not being rendered through "—": `makeColorSpace` resolves absent
            // and unknown codes to the full 709 set (§3, and §2 measured the untagged fallback as
            // BYTE-IDENTICAL to the 709 profile). Printing a dash for the curve would be the one
            // thing this readout exists to prevent — a line that says less than the app knows.
            // So an absent axis prints the resolved value, and the TIER carries the absence.
            //
            // ── THE ORDER IS CICP'S OWN: PRIMARIES, TRANSFER, MATRIX ───────────────────────
            //
            // Names first in that order, then range, then the numeric triple in the SAME order
            // with the same separator the codes are written with everywhere else, then the tier:
            //
            //   Rec. 709 · Rec. 709 · Rec. 709 · limited — CICP 1-1-1 — assumed
            //
            // The earlier form printed transfer first and primaries second while calling the
            // numbers "CICP p/t", so the words and the numbers disagreed about which axis was
            // which — readable only if you already knew the answer.
            // Colour S3: the name of the primaries AS DRAWN — "DCI-P3 adapted to D65" for 11 (S0).
            let p = ColorPrimaries(cicp: pCode ?? 1)?.renderedName ?? MediaInspector.primariesName(forCode: pCode ?? 1)
            let t = MediaInspector.transferName(forCode: tCode ?? 1)
            let m = MediaInspector.matrixName(forCode: mCode ?? 1)

            // ⚠️ RANGE IS A SEPARATE AXIS AND IT CAN BE GENUINELY UNKNOWN. nil from the renderer
            // means no source has stated one — print that rather than "limited", which would be a
            // guess wearing a fact's clothes. Everything else here is measured or resolved.
            let range = renderer?.sourceIsFullRange.map { $0 ? "full" : "limited" } ?? "range unknown"

            // ⚠️ THE TIER COMES FROM THE SOURCE'S OWN RESOLUTION, NEVER FROM WHETHER THE CODES ARE
            // nil. §6.8's Phase 2c part 1: NDI and WHEP resolve before they publish, so a nil-test
            // here called an assumption and a user override alike "tagged". `SourceColorProvenance`
            // carries the answer from the site that actually knows it.
            let provenance = renderer?.sourceColorProvenance ?? .assumed
            // Colour S5: an override says which — "overridden (Override 9·1·6)", in the title's words.
            let tier = provenance.label
                + (provenance == .overridden ? deck.interpretationLabel.map { " (\($0))" } ?? "" : "")

            // Interlaced I4 (§4): "1080i59.94 TFF · " first, for an interlaced file only; every other line is unchanged.
            let scanPrefix = scan.flatMap { s in
                s.chainPrefix(height: deck.engine?.metadata?.height ?? 0,
                              fieldToken: (deck.engine?.metadata?.frameRate).map { SDIStandardRate.nearest(to: $0).fieldToken })
            }.map { $0 + " · " } ?? ""
            sourceLine = scanPrefix + "\(p) · \(t) · \(m) · \(range)"
                       + " — CICP \(pCode ?? 1)-\(tCode ?? 1)-\(mCode ?? 1)"
                       + " — \(tier)"
            if provenance == .overridden { overriddenWords = tier }
        }

        // ── TRANSFORM ───────────────────────────────────────────────────────────────────────
        var transformLine: String
        switch mode {
        case .os:     transformLine = "macOS — the system color-manages the picture from its tags (colorspace declared to the layer)"
        case .bypass: transformLine = "Bypass — no colorspace declared, no conversion"
        // Colour S1: the renderer's own plan, so the line names the curve and the Lb/Lw IN USE —
        // the same object that decided the picture, never a re-derivation.
        case .reference:
            transformLine = renderer?.referencePlan?.summary ?? "Reference — no source yet"
        }
        if held != nil { transformLine += " (held)" }

        // ── DISPLAY ─────────────────────────────────────────────────────────────────────────
        // Resolved from THIS window's screen. `NSScreen.main` would be wrong the moment a second
        // window exists, which is the whole reason this model is per-window.
        let screen = deck.window?.screen
        var displayLine = "no screen"
        var displayCurve: ICCTransferCurve?
        if let screen {
            let name = screen.localizedName
            if let cs = Self.displayColorSpace(for: screen) {
                let curve = ICCTransferCurve.parseRTRC(colorSpace: cs)
                displayCurve = curve
                displayLine = "\(name) — \(curve.plainDescription)"
            } else {
                displayLine = "\(name) — no profile available"
            }
        }

        // ── THE VERDICT ─────────────────────────────────────────────────────────────────────
        var verdict: String?
        var converting = false
        // HDR lines first (docs/HLG_MACOS_MODE_PLAN.md). In As macOS Shows It with the HLG adjustment or the PQ HDR10 tone
        // map on (§3.10c), macOS maps the picture to the display, so say that, and that the scopes do not follow it. In
        // Reference, PQ and HLG are absolute display light, 1.0 = 100 nits (HLG transcoded to PQ, 0.9.1), so at a granted
        // headroom of 1.0 everything above 100 nits clips. Said only when that is what the layer does: an HLG plan that
        // refused is not transcoding.
        let transfer = present ? renderer?.pictureTransferCode : nil
        let headroom = renderer?.displayHeadroom
        let referenceAbsolute = mode == .reference
            && (transfer == 16 || (transfer == 18 && renderer?.referencePlan?.shader?.mode == 2))
        let tier = renderer?.pictureStatedByLUT == true ? "LUT output" : (renderer?.sourceColorProvenance ?? .assumed).label
        if transfer == 18, mode == .os, renderer?.hlgAdjustmentActive == true {
            verdict = "HLG (\(tier)) → macOS HLG adjustment · follows display brightness · scopes show the file"
        } else if transfer == 16, mode == .os, renderer?.pqToneMapActive == true {
            verdict = "PQ (\(tier)) → macOS HDR10 tone map · follows display · scopes show the file"
        } else if referenceAbsolute, let headroom, !headroom.isGranted {
            verdict = (headroom.isSDRMode ? "display in SDR mode" : "no headroom granted") + " · above 100 nits clips"
        // Colour S6, L2: the verdict compares what reaches the LAYER, which is the picture's colorspace (the
        // source's unless a LUT states its output). The Source line above stays the source's.
        } else if mode == .os, present, let displayCurve, let pictureCS = renderer?.pictureDerivedColorSpace {
            let sourceCurve = ICCTransferCurve.parseRTRC(colorSpace: pictureCS)
            // ⚠️ NUMERIC, over [0,1] — never a comparison of ICC encodings. §6.5's probe made
            // exactly that mistake and reported "TRCs differ, A/B should be visible" for two
            // spellings of one curve. `maxDeviation` is the shared arithmetic.
            if let dev = sourceCurve.maxDeviation(from: displayCurve) {
                converting = dev > ICCTransferCurve.sameCurveThreshold
                verdict = converting
                    ? "macOS is converting this picture for this display."
                    : "macOS is passing this picture through unchanged."
            } else {
                // Honest third case rather than a guess. A PQ or HLG source has no rTRC at all
                // (§3: transfer is declared through `cicp` and a LUT), so there is no curve to
                // compare and neither sentence above would be true.
                verdict = "The source is PQ or HLG, which an ICC profile's curve (rTRC) can't describe; "
                        + "no curve comparison is possible."
            }
        }

        var next = DisplayChain(source: sourceLine, transform: transformLine,
                                display: displayLine, verdict: verdict, isConverting: converting,
                                buffer: LiveBufferReadout.report(for: renderer)?.text,
                                chroma: renderer.map {
                                    ChromaReadout.text(carried: $0.carriedPixelFormat,
                                                       source: $0.sourceChroma, reason: $0.chromaReason,
                                                       note: $0.chromaNote)
                                } ?? "no source",
                                tags: renderer?.sourceColorNote,
                                headroom: HeadroomReadout.text(renderer?.displayHeadroom),
                                lut: deck.lut.readoutLine,
                                lutName: deck.lut.name,
                                overriddenWords: overriddenWords,
                                lutApplied: deck.lut.isApplied,
                                calibrationApplies: deck.chrome?.displayTransform == .reference,
                                pictureIsHDR: transfer == 16 || transfer == 18,
                                fields: Self.fieldsLine(scan: scan, chrome: deck.chrome))
        // Equality guard: `@Published` publishes on every assignment, and this can fire from a
        // notification during a view update.
        // Colour S3: the Source and Tags lines in the log, once per change, so an unattended run reads
        // the readout's own words rather than a screenshot of them.
        if next.source != chain.source || next.tags != chain.tags {
            print("[CHAIN] Source: \(next.source)" + (next.tags.map { " | Tags: \($0)" } ?? ""))
        }
        // On a screen change too: two SDR displays read the same words, and the log must still say
        // which display the line now describes (S4's timing reads this line).
        if next.lut != chain.lut {
            print("[CHAIN] LUT: " + (next.lut ?? "none"))
        }
        // The verdict in the log too, so an unattended run reads the HLG lines (docs/HLG_MACOS_MODE_PLAN.md).
        if next.verdict != chain.verdict {
            print("[CHAIN] Verdict: " + (next.verdict ?? "none"))
        }
        if next.fields != chain.fields, let fields = next.fields {
            print("[CHAIN] Fields: " + fields)
        }
        if next.headroom != chain.headroom || next.display != chain.display {
            print("[CHAIN] Headroom: \(next.headroom)" + (screen.map { " on \"\($0.localizedName)\"" } ?? ""))
        }
        if deck.engine?.mediaKind == .audioOnly { next.soleLine = "Audio-only file" }
        if deck.engine?.mediaKind == .still { next.soleLine = StillImageSurface.colorLine }
        if next != chain { chain = next }
    }

    /// Interlaced I4: the Fields row. The view and what it does for a woven interlaced file; a field sequence says it has no
    /// views; nil for anything not interlaced, so a progressive source's readout is unchanged.
    private static func fieldsLine(scan: SourceScan?, chrome: WindowChrome?) -> String? {
        guard let scan, scan.isInterlaced else { return nil }
        guard FieldView.offered(scan) else { return "each picture is one field — shown as stored (no field views)" }
        return (chrome?.fieldView ?? .weave).readout(scan.fieldOrder)
    }

    /// The screen this window is on — the display the readout's calibration section edits.
    var currentScreen: NSScreen? { deck?.window?.screen }

    /// The display's assigned profile. `CGDisplayCopyColorSpace` first, matching what
    /// `MetalVideoRenderer`'s `[CSPROBE]` destination probe resolves, so the readout and the probe
    /// describe the same profile.
    private static func displayColorSpace(for screen: NSScreen) -> CGColorSpace? {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDisplayCopyColorSpace(CGDirectDisplayID(num.uint32Value))
        }
        return screen.colorSpace?.cgColorSpace
    }
}
