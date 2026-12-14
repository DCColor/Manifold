import SwiftUI
import ShortcutRegistry
import CoreGraphics
import Metal
import Combine
import ManifoldCore   // ScopeTrace — the -O-compiled trace-build (fast in Debug too)
import ColorimetryModel   // ColorimetryTable — the one primaries table (colour S3)

/// Per-mode plot bounds for the CIE plane — the SINGLE source of truth shared by the kernel
/// dispatch (computeCIEGPU) and the graticule/scatter mapping, so overlay + scatter align in BOTH
/// modes. `a` = horizontal axis (u' or x), `b` = vertical axis (v' or y). The plane stays square;
/// independent axis bounds map into it (a mild stretch, same as u'v' already does 0.62 vs 0.60).
struct CIEPlaneBounds {
    let aMin: Float, aMax: Float, bMin: Float, bMax: Float
    /// CIE 1976 u'v' — frames the whole locus with a little headroom.
    static let uv = CIEPlaneBounds(aMin: 0, aMax: 0.62, bMin: 0, bMax: 0.60)
    /// CIE 1931 xy — standard diagram bounds.
    static let xy = CIEPlaneBounds(aMin: 0, aMax: 0.75, bMin: 0, bMax: 0.85)
    static func forMode(useUV: Bool) -> CIEPlaneBounds { useUV ? uv : xy }
}

/// Native CIE chromaticity scope: a CIE 1976 u'v' (or CIE 1931 xy) scatter of the frame's pixels,
/// plotted in the SOURCE gamut. Samples the GPU-resident PRE-DISPLAY offscreen texture
/// (source-primaries, transfer-encoded RGB): cieKernel linearizes each pixel by the source
/// transfer, converts source-primaries linear RGB → XYZ → chromaticity, and builds a
/// planeW×planeH histogram on the GPU. Only the tiny histogram is read back; ScopeTrace paints the
/// scatter (dedicated log-brightness + point-dilation) and the graticule Canvas overlays the
/// spectral-locus horseshoe + 709/P3/2020 gamut triangles. Render-coupled, mirroring the
/// vectorscope. Stage B: xy toggle (⌃⌥X), per-triangle show/hide (⌃⌥1/2/3), dedicated hardcoded
/// intensity, and a detected-space header readout. Prefs wiring is a later unified pass.
final class CIEScopeModel: ObservableObject {

    /// The computed CIE scatter image. Kept in `trace`, NOT `@Published` here, so a new image re-renders only the
    /// `ScopeTraceLayer` that draws it, not this scope's header and controls (see `ScopeTraceImage`).
    let trace = ScopeTraceImage()
    var image: CGImage? {
        get { trace.image }
        set { trace.image = newValue }
    }
    weak var renderer: MetalVideoRenderer?

    /// Source space, appended to the header. Written ONLY by `ScopeColorFeed`, from the renderer:
    /// the chain readout's names plus its tier word, e.g. "Rec. 709 · Rec. 709 — assumed".
    @Published var spaceReadout: String = ""

    // The CIE VIEW state — mode (u'v'/xy) and per-triangle visibility — is persisted @AppStorage
    // read directly by CIEScopeView (single source of truth: keys "manifold.cie.*"). The kernel's
    // copy lives on the renderer (cieUseUV), seeded/synced from the same stored value. Nothing in
    // this model's sampling reads them, so they don't live here.

    /// The ONE path a mode change (u'v' ↔ xy) takes, shared by the ⌃⌥X shortcut and the header
    /// options menu so they can't drift: write the persisted @AppStorage value, push the derived
    /// copy to the renderer's kernel, and request a re-plot (covers paused — the mode change drives
    /// the SCATTER, not just the overlay). `storage` is the caller's own @AppStorage binding on
    /// "manifold.cie.useUV"; both callers' bindings resolve to the same key.
    static func applyMode(useUV: Bool, storage: Binding<Bool>, renderer: MetalVideoRenderer?) {
        storage.wrappedValue = useUV
        renderer?.cieUseUV = useUV
        renderer?.setNeedsRefresh()
    }

    // MARK: - Dedicated (hardcoded) trace tuning — Stage B; exposed in the prefs pass later.

    /// Log-compressed brightness gain. The CIE scatter's most-saturated corners are its SPARSEST
    /// bins (few fully-saturated pixels), so it's boosted hard to make the gamut extent read.
    /// Raised 5.0 → 6.25 (+25%) IN STEP WITH `baseGain` (WaveformScope.swift), which the other
    /// three scopes multiply into their gain. This scope is not on that constant — it has no
    /// per-scope pref and does not read the global master — so a default-brightness change has to
    /// be made here too or the CIE trace drifts dimmer relative to the rest of the tray.
    private static let cieGain: Float = 6.25
    /// Point-dilation radius (1 → a 3px soft dot) so sparse single-pixel bins are visible.
    private static let cieDilation: Int = 1
    /// Hardcoded white trace (the gamut triangles carry the color; the scatter is neutral).
    private static let traceColor: (r: Float, g: Float, b: Float) = (1, 1, 1)

    // MARK: - Graticule reference data (xy chromaticities; mapped per-mode in the draw code)

    /// CIE 1976 u'v' from CIE 1931 xy. Used only in u'v' mode (xy mode plots the stored xy directly).
    @inline(__always)
    static func uv(x: CGFloat, y: CGFloat) -> (u: CGFloat, v: CGFloat) {
        let d = -2 * x + 12 * y + 3
        return (4 * x / d, 9 * y / d)
    }

    /// CIE 1931 2° spectral locus (xy), ~380–700 nm. Drawn as a closed polyline (locus + the
    /// straight "line of purples" from 700 nm back to 380 nm) — the horseshoe boundary.
    static let spectralLocusXY: [(x: CGFloat, y: CGFloat)] = [
        (0.1741, 0.0050), // 380
        (0.1740, 0.0050), // 385
        (0.1738, 0.0049), // 390
        (0.1733, 0.0048), // 400
        (0.1726, 0.0048), // 410
        (0.1714, 0.0051), // 420
        (0.1703, 0.0058), // 425
        (0.1689, 0.0069), // 430
        (0.1669, 0.0086), // 435
        (0.1644, 0.0109), // 440
        (0.1611, 0.0138), // 445
        (0.1566, 0.0177), // 450
        (0.1510, 0.0227), // 455
        (0.1440, 0.0297), // 460
        (0.1355, 0.0399), // 465
        (0.1241, 0.0578), // 470
        (0.1096, 0.0868), // 475
        (0.0913, 0.1327), // 480
        (0.0687, 0.2007), // 485
        (0.0454, 0.2950), // 490
        (0.0235, 0.4127), // 495
        (0.0082, 0.5384), // 500
        (0.0039, 0.6548), // 505
        (0.0139, 0.7502), // 510
        (0.0389, 0.8120), // 515
        (0.0743, 0.8338), // 520
        (0.1142, 0.8262), // 525
        (0.1547, 0.8059), // 530
        (0.1929, 0.7816), // 535
        (0.2296, 0.7543), // 540
        (0.2658, 0.7243), // 545
        (0.3016, 0.6923), // 550
        (0.3373, 0.6589), // 555
        (0.3731, 0.6245), // 560
        (0.4087, 0.5896), // 565
        (0.4441, 0.5547), // 570
        (0.4788, 0.5202), // 575
        (0.5125, 0.4866), // 580
        (0.5448, 0.4544), // 585
        (0.5752, 0.4242), // 590
        (0.6029, 0.3965), // 595
        (0.6270, 0.3725), // 600
        (0.6482, 0.3514), // 605
        (0.6658, 0.3340), // 610
        (0.6801, 0.3197), // 615
        (0.6915, 0.3083), // 620
        (0.7006, 0.2993), // 625
        (0.7079, 0.2920), // 630
        (0.7190, 0.2809), // 640
        (0.7260, 0.2740), // 650
        (0.7300, 0.2700), // 660
        (0.7334, 0.2666), // 680
        (0.7347, 0.2653)  // 700
    ]

    /// A gamut triangle: three primary chromaticities in xy + a display color + label.
    struct Gamut {
        let name: String
        let r: (x: CGFloat, y: CGFloat)
        let g: (x: CGFloat, y: CGFloat)
        let b: (x: CGFloat, y: CGFloat)
        let color: Color

        init(_ primaries: ColorPrimaries, name: String, color: Color) {
            let set = primaries.rendered
            self.name = name
            self.r = (CGFloat(set.red.x), CGFloat(set.red.y))
            self.g = (CGFloat(set.green.x), CGFloat(set.green.y))
            self.b = (CGFloat(set.blue.x), CGFloat(set.blue.y))
            self.color = color
        }
    }

    /// 709 / P3 / 2020 gamut triangles (xy primaries). Visibility per-triangle (show709/…).
    /// The chromaticities are `ColorimetryTable`'s (colour S3): the scope holds no primaries of its own.
    static let gamuts: [Gamut] = [
        Gamut(.rec709, name: "709", color: Color(white: 0.85)),
        Gamut(.p3D65, name: "P3", color: Color(red: 0.35, green: 0.85, blue: 1.0)),      // cyan
        Gamut(.rec2020, name: "2020", color: Color(red: 1.0, green: 0.75, blue: 0.30))   // amber
    ]

    /// D65 white point (xy).
    static let whiteXY: (x: CGFloat, y: CGFloat) = (CGFloat(PrimariesSet.d65.x), CGFloat(PrimariesSet.d65.y))

    /// The gamut a CICP PRIMARIES code names, as chromaticities, from `ColorimetryTable` — the same
    /// table the layer's colorspace (`makeColorSpace`) and the CIE kernel's RGB→XYZ matrix are built
    /// from, so all three describe the picture that is shown.
    ///
    /// The vectorscope's user colour targets need a RGB→XYZ matrix for the source gamut to convert an
    /// sRGB entry into the source's primaries; they derive it from these chromaticities plus
    /// `whiteXY`.
    ///
    /// The RENDERED set: every entry on D65. DCI-P3 (11) is DCI-P3 adapted to D65, as CoreVideo draws
    /// it (S0); 5 and 6 are EBU 3213 and SMPTE-C (before S3, both were 709 here and P3 covered 11).
    /// Absent and unknown codes are 709, the fallback every CICP reader in this app takes.
    static func gamut(forPrimariesCode code: Int?) -> Gamut {
        let p = ColorPrimaries.resolve(code)
        return Gamut(p, name: p.name, color: Color(white: 0.85))
    }

    // MARK: - Plane sizing

    private var plane = 300
    private let minPlane = 256
    private let maxPlane = 600

    /// Track the rendered square side so the plane buffer resolution scales with size.
    func setDisplaySide(_ side: CGFloat) {
        let p = scopeBucketWidth(side, min: minPlane, max: maxPlane)
        if p != plane { plane = p }
    }

    // MARK: - Render-coupled sampling state (main-only) — see WaveformScopeModel for the rationale.

    private var active = false
    private var sampling = false
    private var pendingSample = false
    /// One-shot publish suppressor: set by clear() on a source teardown so a GPU sample already in
    /// flight can't republish the old plot after the panel is blanked. Reset when a genuinely new
    /// sample cycle begins (startSample), so a new source's frames draw normally.
    private var cleared = false
    /// Paused re-sample on a default changing — see WaveformScopeModel, including why it re-samples only when
    /// `sampleInputs` changed.
    private var prefsObserver: AnyCancellable?
    /// What a sample is built from apart from the frame: no preference, but the kernel's mode and the renderer's
    /// picture primaries and transfer — see WaveformScopeModel.
    private var sampleInputs: [AnyHashable] {
        [plane, renderer?.cieUseUV, renderer?.picturePrimariesCode, renderer?.pictureTransferCode]
    }
    private var sampledWith: [AnyHashable]?

    func start() {
        active = true
        if prefsObserver == nil {
            prefsObserver = NotificationCenter.default
                .publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.defaultsChanged() }
        }
        requestSample()
    }

    private func defaultsChanged() {
        guard image == nil || sampleInputs != sampledWith else { return }
        requestSample()
    }

    func stop() {
        active = false
        pendingSample = false
        prefsObserver?.cancel()
        prefsObserver = nil
        image = nil
    }

    /// Blank the published plot on a source teardown (NDI disconnect), WITHOUT deactivating: the
    /// renderer invalidates the offscreen this scope reads, so nothing resamples the old frame, and
    /// `cleared` suppresses any sample already in flight. When a new source renders, the render-
    /// coupled frameRendered path resumes sampling and the plot returns — no restart needed.
    func clear() {
        pendingSample = false
        cleared = true
        image = nil
    }

    /// Render-coupled trigger (CVDisplayLink render thread) — hops to main; the GPU compute
    /// self-commits on its own command buffer, so this never blocks the render.
    func frameRendered() {
        DispatchQueue.main.async { [weak self] in self?.requestSample() }
    }

    private func requestSample() {
        guard active, renderer != nil else { return }
        if sampling { pendingSample = true; return }
        startSample()
    }

    private func finishSample() {
        sampling = false
        if pendingSample { startSample() }
    }

    private func startSample() {
        guard let renderer else { return }
        sampling = true
        pendingSample = false
        cleared = false   // a real new cycle — allow its publish (supersedes any prior blank request)

        // cieKernel builds the planeW×planeH histogram over the GPU-resident offscreen (mode +
        // bounds come from renderer.cieUseUV — the single source of truth); only the small plane
        // buffer is read back. The trace-build runs on the GPU completion thread (fast -O call).
        let plane = self.plane
        let gain = Self.cieGain, dilation = Self.cieDilation, color = Self.traceColor
        let issued = renderer.computeCIEGPU(planeW: plane, planeH: plane) { [weak self] hist, w, h in
            guard let self else { return }
            let img = self.buildCIETraceImage(histogram: hist, planeW: w, planeH: h,
                                              gain: gain, dilation: dilation, color: color)
            DispatchQueue.main.async {
                if self.active, !self.cleared, let img { self.image = img }
                #if DEBUG
                if self.active, !self.cleared, let img { ScopePerf.published("cie", img) }
                #endif
                self.finishSample()
            }
        }
        if !issued { sampling = false } else { sampledWith = sampleInputs }
        #if DEBUG
        if issued { ScopePerf.count("compute.cie") }
        #endif
    }

    /// Turn a planeW×planeH chromaticity histogram (vertical axis already flipped in-kernel) into
    /// the scatter CGImage. NO row-downsample (it's a 2-D scatter, not a value histogram).
    private func buildCIETraceImage(histogram accum: [UInt32], planeW: Int, planeH: Int,
                                    gain: Float, dilation: Int,
                                    color: (r: Float, g: Float, b: Float)) -> CGImage? {
        guard planeW > 0, planeH > 0, accum.count >= planeW * planeH else { return nil }

        let pixels = ScopeTrace.ciePixels(histogram: accum, planeW: planeW, planeH: planeH,
                                          gain: gain, dilation: dilation,
                                          colorR: color.r, colorG: color.g, colorB: color.b)

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: planeW, height: planeH,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: planeW * 4,
                       space: cs, bitmapInfo: bitmapInfo, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Floating square CIE chromaticity panel: chromaticity scatter + spectral-locus horseshoe and
/// 709/P3/2020 gamut-triangle overlays. Header shows the active mode + detected source space.
struct CIEScopeView: View {
    @ObservedObject var model: CIEScopeModel
    /// When shown in a tray slot, the slot's selection binding — makes the header label a picker.
    var slotSelection: Binding<ScopeKind>? = nil

    // Persisted view state — the single source of truth for mode + triangle visibility. Written by
    // the CIE keyboard shortcuts (ContentView, same keys), read here so the draw reflects the last
    // state at launch. The renderer's kernel copy (cieUseUV) is seeded/synced from useUV.
    @AppStorage("manifold.cie.useUV")   private var useUV = true
    @AppStorage("manifold.cie.show709")  private var show709 = true
    @AppStorage("manifold.cie.showP3")   private var showP3 = true
    @AppStorage("manifold.cie.show2020") private var show2020 = true
    /// The pixel grid the white-point cross is placed on (0.9.5).
    @Environment(\.displayScale) private var displayScale
    // Same key as Preferences.graticuleBrightness (Settings ▸ Scopes ▸ Graticule brightness); @AppStorage here so the
    // graticule redraws live, as the value scopes' `scopeScale` does.
    @AppStorage(Preferences.graticuleBrightnessKey) private var graticuleBrightness = Preferences.defaultGraticuleBrightness

    /// Header title for the active mode.
    private var modeLabel: String { useUV ? "CIE 1976 u′v′" : "CIE 1931 xy" }

    /// Mode selection routed through the SHARED action (CIEScopeModel.applyMode) so a menu pick does
    /// exactly what ⌃⌥X does — writes the stored value AND drives the kernel + re-plots. A plain
    /// `$useUV` binding would only flip the overlay's @AppStorage, leaving the scatter in the old
    /// mode; this must not.
    private var modeBinding: Binding<Bool> {
        Binding(get: { useUV },
                set: { CIEScopeModel.applyMode(useUV: $0, storage: $useUV, renderer: model.renderer) })
    }

    /// CIE-specific options menu (gear): mode picker (drives the kernel) + per-triangle visibility
    /// toggles (overlay-only). Distinct from the leading slot-picker menu. Shortcut hints teach the
    /// accelerators. Same @AppStorage underneath — a click and the shortcut do the same thing.
    /// The mode's key hint stays in its section heading and the triangles' in their row labels. The keys are the
    /// shortcut registry's and have no default since 2026-10-23 (they were ⌃⌥X and ⌃⌥1/2/3), so a hint shows only
    /// when the user has bound one (`ShortcutCenter.hint`).
    ///
    /// ⚠️ THE MODE ROWS WRITE THROUGH `modeBinding`, NOT `$useUV`, and that is the same requirement
    /// the `Picker` had: the binding routes through `CIEScopeModel.applyMode`, which drives the
    /// KERNEL as well as the stored value. Assigning `useUV` directly would flip the overlay and
    /// leave the scatter plotting in the old mode.
    private var cieOptions: some View {
        ScopeGear(title: "CIE options", help: "CIE options", accessibilityName: "CIE Options") {
            ScopeGearSectionHeader(ShortcutCenter.hint("Mode", .cieSpace), isFirst: true)
            ScopeGearRadioRow(label: "u′v′ (1976)", selected: useUV) { modeBinding.wrappedValue = true }
            ScopeGearRadioRow(label: "xy (1931)", selected: !useUV) { modeBinding.wrappedValue = false }
            ScopeGearSectionHeader("Gamut triangles")
            Toggle(ShortcutCenter.hint("709", .cie709), isOn: $show709).font(.caption)
            Toggle(ShortcutCenter.hint("P3", .cieP3), isOn: $showP3).font(.caption)
            Toggle(ShortcutCenter.hint("2020", .cie2020), isOn: $show2020).font(.caption)
        }
    }

    /// Is a gamut currently visible? (drives both its triangle and its legend entry.)
    private func isVisible(_ gamut: CIEScopeModel.Gamut) -> Bool {
        switch gamut.name {
        case "709":  return show709
        case "P3":   return showP3
        default:     return show2020
        }
    }

    var body: some View {
#if DEBUG
        let _ = ScopePerf.count("body.CIEScopeView")
#endif
        GeometryReader { geo in
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    // Label = the active mode; suffix = the detected source space (may be empty).
                    ScopeSlotHeader(name: modeLabel,
                                    suffix: model.spaceReadout.isEmpty ? "" : "  ·  \(model.spaceReadout)",
                                    selection: slotSelection)
                    // CIE-specific options (mode + triangle visibility) — a gear menu right after
                    // the suffix, distinct from the leading slot-picker chevron.
                    cieOptions
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 6)
                // Same fixed band as the other three scopes — see the note in VectorscopeScope,
                // which is where the layout bug this shares is written up in full.
                .frame(height: scopeHeaderHeight)

                ZStack {
                    Color.black
                    // Structure UNDER the trace, references and labels OVER it (ScopeGraticuleLayer).
                    graticule(.underTrace)
                    ScopeTraceLayer(trace: model.trace) { img in
                        Image(decorative: img, scale: 1.0)
                            .resizable()
                            .interpolation(.none)
                    }
                    graticule(.overTrace)
                }
                // Accessibility only: the plot is one image element. Its graticule Canvases and trace image say nothing alone,
                // and the header's readout already names the scale.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(modeLabel) Plot")
                .accessibilityAddTraits(.isImage)
                .aspectRatio(1, contentMode: .fit)   // stay square, fit available space
                // Takes the height the square does not, so the VStack fills the slot and the header
                // above it PINS TO THE TOP. The square is CENTRED in what is left. See
                // VectorscopeScope for the measurement and for why centred beat top-aligned. Only
                // the PLOT is square-constrained; the header never was part of the measurement.
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.15)))
            .onAppear { model.setDisplaySide(min(geo.size.width, geo.size.height)) }
            .onChange(of: min(geo.size.width, geo.size.height)) { _, side in
                model.setDisplaySide(side)
            }
        }
    }

    /// Map an xy chromaticity to a plot point for the ACTIVE mode — the SAME normalization the
    /// kernel uses (per-mode bounds, vertical axis flipped for image row order), so overlay and
    /// scatter align in both u'v' and xy. In u'v' mode the stored xy is converted; in xy mode it's
    /// plotted directly.
    private func plot(x: CGFloat, y: CGFloat, in size: CGSize) -> CGPoint {
        let bounds = CIEPlaneBounds.forMode(useUV: useUV)
        let a: CGFloat, b: CGFloat
        if useUV {
            let (u, v) = CIEScopeModel.uv(x: x, y: y)
            a = u; b = v
        } else {
            a = x; b = y
        }
        let fa = (a - CGFloat(bounds.aMin)) / CGFloat(bounds.aMax - bounds.aMin)
        let fb = (b - CGFloat(bounds.bMin)) / CGFloat(bounds.bMax - bounds.bMin)
        return CGPoint(x: fa * size.width, y: (1 - fb) * size.height)
    }

    /// One layer of the graticule (ScopeGraticuleLayer). Under the trace: the spectral locus and the D65 white point,
    /// the structure the scatter is read inside. Over it: the gamut triangles and their legend, the references.
    private func graticule(_ layer: ScopeGraticuleLayer) -> some View {
        Canvas { ctx, size in
            let w = ScopeGraticuleStyle.lineWidth
            let gb = graticuleBrightness
            guard layer == .overTrace else {
                // Spectral-locus horseshoe: closed polyline (locus + line of purples).
                var locus = Path()
                let pts = CIEScopeModel.spectralLocusXY.map { plot(x: $0.x, y: $0.y, in: size) }
                if let first = pts.first {
                    locus.move(to: first)
                    for p in pts.dropFirst() { locus.addLine(to: p) }
                    locus.closeSubpath()   // 700 nm → 380 nm: the line of purples
                }
                ctx.stroke(locus, with: .color(.white.opacity(ScopeGraticuleBrightness.line(ScopeGraticuleStyle.cieLocusOpacity, gb))), lineWidth: w)

                // D65 white-point marker (small cross), on the pixel grid.
                let wp = plot(x: CIEScopeModel.whiteXY.x, y: CIEScopeModel.whiteXY.y, in: size)
                let gx = gridAligned(wp.x, scale: displayScale, extent: size.width)
                let gy = gridAligned(wp.y, scale: displayScale, extent: size.height)
                var cross = Path()
                cross.move(to: CGPoint(x: gx - 4, y: gy)); cross.addLine(to: CGPoint(x: gx + 4, y: gy))
                cross.move(to: CGPoint(x: gx, y: gy - 4)); cross.addLine(to: CGPoint(x: gx, y: gy + 4))
                ctx.stroke(cross, with: .color(.white.opacity(ScopeGraticuleBrightness.line(ScopeGraticuleStyle.cieWhitePointOpacity, gb))),
                           lineWidth: w)
                return
            }

            // Gamut triangles — vertices from xy primaries, only if their flag is set.
            for gamut in CIEScopeModel.gamuts where isVisible(gamut) {
                let rP = plot(x: gamut.r.x, y: gamut.r.y, in: size)
                let gP = plot(x: gamut.g.x, y: gamut.g.y, in: size)
                let bP = plot(x: gamut.b.x, y: gamut.b.y, in: size)
                var tri = Path()
                tri.move(to: rP); tri.addLine(to: gP); tri.addLine(to: bP); tri.closeSubpath()
                ctx.stroke(tri, with: .color(gamut.color.opacity(ScopeGraticuleBrightness.line(ScopeGraticuleStyle.cieTriangleOpacity, gb))),
                       lineWidth: w)
            }

            // Legend (top-left) — swatch + name for each VISIBLE gamut only.
            var ly: CGFloat = 8
            for gamut in CIEScopeModel.gamuts where isVisible(gamut) {
                var swatch = Path()
                swatch.move(to: CGPoint(x: 8, y: ly + 4)); swatch.addLine(to: CGPoint(x: 20, y: ly + 4))
                ctx.stroke(swatch, with: .color(gamut.color.opacity(ScopeGraticuleBrightness.line(0.9, gb))), lineWidth: 1.5)
                ctx.draw(
                    Text(gamut.name).font(.system(size: 8, design: .monospaced))
                        .foregroundColor(gamut.color.opacity(ScopeGraticuleBrightness.label(0.9, gb))),
                    at: CGPoint(x: 24, y: ly + 4), anchor: .leading
                )
                ly += 12
            }
        }
    }
}
