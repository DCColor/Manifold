import SwiftUI
import CoreGraphics
import Metal
import Combine
import ManifoldCore   // ScopeTrace — the -O-compiled trace-build (fast in Debug too)

/// Native RGB parade scope: three side-by-side waveform columns (R | G | B), each plotting
/// one channel's per-column value distribution. Samples the GPU-resident PRE-DISPLAY offscreen
/// texture: paradeKernel bins the three 10-bit per-channel histograms on the GPU, only the tiny
/// histogram is read back, and ScopeTrace composites the R|G|B image. Render-coupled sampling.
final class ParadeScopeModel: ObservableObject {

    /// The composited three-column parade image (R|G|B). Kept in `trace`, NOT `@Published` here, so a new image re-renders only the
    /// `ScopeTraceLayer` that draws it, not this scope's header and controls (see `ScopeTraceImage`).
    let trace = ScopeTraceImage()
    var image: CGImage? {
        get { trace.image }
        set { trace.image = newValue }
    }

    weak var renderer: MetalVideoRenderer?

    /// Source transfer-function code (CICP) — drives the AUTO vertical-scale ruler (16=PQ, 18=HLG,
    /// else SDR), INDEPENDENTLY of the matrix/primaries. Written ONLY by `ScopeColorFeed`, from the
    /// renderer's source codes; the graticule is the
    /// only consumer (the R|G|B TRACE is unaffected). Shared axis with the waveform. nil/2 → SDR.
    @Published var sourceTransferCode: Int?
    /// A still's caveat for the header, or nil. Written only by `ScopeColorFeed`.
    @Published var headerNote: String?
    /// False with nothing connected or open, when the header reads "no source". Written only by `ScopeColorFeed`.
    @Published var sourcePresent = false

    // Each channel column is columnWidth px; the full image is 3 columns wide.
    // columnWidth tracks the per-channel slot width (slot/3), clamped.
    private var columnWidth = 192
    private let minColumnWidth = 128
    private let maxColumnWidth = 512

    /// Per-channel histogram precision: TRUE 10-bit (1024 bins), like the waveform. Mapped
    /// to `plotRows` (the plot's device-pixel height) in buildParadeTraceImage.
    private let gpuBins = 1024

    /// Track the scope's rendered slot width; each of the three channel sub-columns
    /// gets a third of it, so the parade resolution scales with display width.
    func setDisplayWidth(_ width: CGFloat) {
        let w = scopeBucketWidth(width / 3.0, min: minColumnWidth, max: maxColumnWidth)
        if w != columnWidth { columnWidth = w; requestSample() }
    }

    /// The trace image's height in device pixels — see `WaveformScopeModel.setPlotHeight`.
    private var plotRows = scopeInitialPlotRows

    func setPlotHeight(panelHeight: CGFloat, scale: CGFloat) {
        let rows = scopePlotRows(panelHeight: panelHeight, scale: scale)
        if rows != plotRows { plotRows = rows; requestSample() }
    }

    // Render-coupled sampling state (main-only) — see WaveformScopeModel for the rationale.
    private var active = false
    private var sampling = false
    private var pendingSample = false
    /// One-shot publish suppressor: set by clear() on a source teardown so a GPU sample already in
    /// flight can't republish the old trace after the panel is blanked. Reset when a genuinely new
    /// sample cycle begins (startSample), so a new source's frames draw normally.
    private var cleared = false
    /// Live pref-coupling (paused re-sample on a scope-pref change) — see WaveformScopeModel, including why it
    /// re-samples only when `sampleInputs` changed.
    private var prefsObserver: AnyCancellable?
    /// What a sample is built from apart from the frame (the parade kernel takes no matrix) — see WaveformScopeModel.
    private var sampleInputs: [AnyHashable] {
        [Preferences.shared.paradeIntensity, Preferences.shared.globalScopeIntensity,
         Preferences.shared.paradeMonochrome, Preferences.shared.paradeMonoColorHex, columnWidth, plotRows]
    }
    private var sampledWith: [AnyHashable]?

    /// Process EVERY row (full-res) — cheap on the GPU, like the waveform.
    private let gpuRowStride = 1

    /// Mark visible and sample the current offscreen frame once (covers tray-open while
    /// paused). Sampling is otherwise render-coupled (frameRendered) + pref-coupled (below),
    /// not timer-driven.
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

    /// Blank the published trace on a source teardown (NDI disconnect), WITHOUT deactivating: the
    /// renderer invalidates the offscreen this scope reads, so nothing resamples the old frame, and
    /// `cleared` suppresses any sample already in flight. When a new source renders, the render-
    /// coupled frameRendered path resumes sampling and the trace returns — no restart needed.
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

    /// Release the gate (main); if a frame arrived mid-cycle, re-sample the latest at once.
    private func finishSample() {
        sampling = false
        if pendingSample { startSample() }
    }

    private func startSample() {
        guard let renderer else { return }
        sampling = true
        pendingSample = false
        cleared = false   // a real new cycle — allow its publish (supersedes any prior blank request)
        // Effective gain (Preferences read on main): valueScopeBaseGain × parade × global master.
        let gain = valueScopeBaseGain
            * Float(Preferences.shared.paradeIntensity)
            * Float(Preferences.shared.globalScopeIntensity)
        // Snapshot the two-state mode on main: default RGB, or monochrome in one hue.
        let mono = Preferences.shared.paradeMonochrome
        let monoColor = ScopeColorCodec.rgb(fromHex: Preferences.shared.paradeMonoColorHex)

        // paradeKernel bins the 3 per-channel histograms over the GPU-resident offscreen; only
        // the small histogram (≤12MB) is read back — no full-frame copy. The trace-build runs
        // right here on the GPU completion thread (a fast -O ScopeTrace call), then publishes.
        let colW = columnWidth
        let rows = plotRows  // snapshot on main, like the gain
        let bins = gpuBins   // true 10-bit per-channel, full source resolution
        let issued = renderer.computeParadeGPU(colW: colW, bins: bins, rowStride: gpuRowStride) { [weak self] hist, cw, b in
            guard let self else { return }
            let n = cw * b
            let r = Array(hist[0..<n])
            let g = Array(hist[n..<(2 * n)])
            let bl = Array(hist[(2 * n)..<(3 * n)])
            let img = self.buildParadeTraceImage(r: r, g: g, b: bl, colW: cw, bins: b, displayRows: rows,
                                                 gain: gain, mono: mono, monoColor: monoColor)
            DispatchQueue.main.async {
                if self.active, !self.cleared, let img { self.image = img }
                #if DEBUG
                if self.active, !self.cleared, let img { ScopePerf.published("parade", img) }
                #endif
                self.finishSample()
            }
        }
        if !issued { sampling = false } else { sampledWith = sampleInputs }
        #if DEBUG
        if issued { ScopePerf.count("compute.parade") }
        #endif
    }

    /// Composite three per-channel value histograms (each colW*bins, layout
    /// [row*colW + bucket], row = value-max at top) into the R|G|B parade CGImage.
    private func buildParadeTraceImage(r accR: [UInt32], g accG: [UInt32], b accB: [UInt32],
                                       colW: Int, bins: Int, displayRows: Int, gain: Float,
                                       mono: Bool, monoColor: (r: Float, g: Float, b: Float)) -> CGImage? {
        let n = colW * bins
        guard colW > 0, bins > 0, displayRows > 0, accR.count >= n, accG.count >= n, accB.count >= n else { return nil }
        // Trace-image height = the plot's device-pixel height, drawn 1:1. Same row building as the waveform's.
        let totalW = colW * 3

        // Numeric build (rows per channel: the mean of each window's non-empty bins → brightness against that
        // channel's column fair share → curve LUT → R|G|B composite) is in ScopeTrace, compiled -O even in Debug so
        // it's fast during development. docs/BUGS.md, "scope combing" and "scope flicker" (2026-12-11).
        let pixels = ScopeTrace.paradePixels(r: accR, g: accG, b: accB, colW: colW, bins: bins,
                                             displayRows: displayRows, gain: gain, mono: mono,
                                             monoR: monoColor.r, monoG: monoColor.g, monoB: monoColor.b)

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: totalW, height: displayRows,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: totalW * 4,
                       space: cs, bitmapInfo: bitmapInfo, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Floating RGB parade panel. Wider than tall to give three columns room. Shows the
/// composited trace plus a subtle 8-bit code-level graticule and R|G|B separators.
struct ParadeScopeView: View {
    @ObservedObject var model: ParadeScopeModel
    /// When shown in a tray slot, the slot's selection binding — makes the header label a picker.
    var slotSelection: Binding<ScopeKind>? = nil
    // Same key as Preferences.scopeScale — @AppStorage here for live graticule updates.
    @AppStorage("scopeScale") private var scopeScale: ScopeScale = .bit10
    // Same key as Preferences.graticuleBrightness — @AppStorage here for live graticule updates, like scopeScale.
    @AppStorage(Preferences.graticuleBrightnessKey) private var graticuleBrightness = Preferences.defaultGraticuleBrightness
    // Transfer-aware ruler override, SHARED with the waveform (one key). Default .auto follows source.
    @AppStorage("manifold.scope.verticalScale") private var verticalScale: ScopeVerticalScale = .auto
    /// The pixel grid the graticule lines are aligned to (0.9.5).
    @Environment(\.displayScale) private var displayScale

    // ── This scope's two user reference lines ───────────────────────────────────────────────
    //
    // Four scalar keys on the `outerTicks` precedent, and the SAME SHAPE as the waveform's under a
    // `manifold.parade.` prefix. Same feature, SEPARATE STORAGE: the drawing code is shared (see
    // drawUserLines, which both scopes reach through drawActiveValueGraticule) and the values are
    // not linked in any way. Off by default, like every graticule extra.
    //
    // ⚠️ THE POSITION IS A NORMALIZED HEIGHT (0 = bottom of the plot, 1 = top), NOT A CODE VALUE.
    // A line spans all three R|G|B columns, because the value axis is one axis shared by the three.
    @AppStorage("manifold.parade.line1.enabled")  private var line1On = false
    @AppStorage("manifold.parade.line1.position") private var line1Position = 0.50
    @AppStorage("manifold.parade.line2.enabled")  private var line2On = false
    @AppStorage("manifold.parade.line2.position") private var line2Position = 0.75

    /// The enabled lines' positions, in draw order — handed to both `scopePlotGutters` and
    /// `drawActiveValueGraticule`, which must be given the same value.
    private var userLines: [Double] {
        var v: [Double] = []
        if line1On { v.append(line1Position) }
        if line2On { v.append(line2Position) }
        return v
    }

    /// Resolved ruler (auto follows the source transfer, else forced). Drives header + graticule.
    private var activeScale: ActiveVerticalScale {
        resolveVerticalScale(override: verticalScale, transferCode: model.sourceTransferCode)
    }

    /// Label-column insets for the active ruler — the R|G|B trace starts past them so the value
    /// labels stay on clean background instead of on top of a bright trace.
    private var gutters: ScopePlotGutters {
        scopePlotGutters(active: activeScale, sdrScale: scopeScale, userLines: userLines)
    }

    var body: some View {
#if DEBUG
        let _ = ScopePerf.count("body.ParadeScopeView")
#endif
        GeometryReader { geo in
            VStack(spacing: 0) {
                // Header strip: name (left) + intensity slider (right). Own band.
                HStack(spacing: 4) {
                    ScopeSlotHeader(name: "PARADE",
                                    suffix: valueScopeHeaderSuffix(lead: "RGB", active: activeScale,
                                                                   sdrScale: scopeScale, forced: verticalScale != .auto,
                                                                   note: model.headerNote, sourcePresent: model.sourcePresent),
                                    selection: slotSelection)
                    ScopeValueAxisGear(line1On: $line1On, line1Position: $line1Position,
                                       line2On: $line2On, line2Position: $line2Position,
                                       active: activeScale, sdrScale: scopeScale, scopeName: "Parade")
                    Spacer(minLength: 4)
                    Image(systemName: "sun.max")
                        .font(.system(size: 8))
                        .foregroundStyle(.white.opacity(0.4))
                        .accessibilityHidden(true)
                    Slider(value: Preferences.shared.paradeIntensityBinding,
                           in: Preferences.scopeIntensityRange)
                        .controlSize(.mini)
                        .frame(width: 70)
                        .accessibilityLabel("Parade Intensity")
                    // Pick a color -> monochrome in that color.
                    ColorPicker("", selection: Preferences.shared.paradeMonoColorBinding)
                        .labelsHidden()
                        .controlSize(.mini)
                        .accessibilityLabel("Parade Monochrome Color")
                    // Reset -> standard RGB columns.
                    Button { Preferences.shared.paradeMonochrome = false } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 9))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.5))
                    .help("Reset parade colors")
                    .accessibilityLabel("Reset Parade Colors")
                }
                .padding(.horizontal, 6)
                .frame(height: scopeHeaderHeight)

                // Scope area below the header: trace + graticule, vertically inset.
                ZStack {
                    Color.black
                    // Structure UNDER the trace, references and labels OVER it (ScopeGraticuleLayer).
                    graticule(.underTrace)
                        .padding(.vertical, scopePlotInset)
                    ScopeTraceLayer(trace: model.trace) { img in
                        // Built at the plot's device-pixel height and drawn 1:1 (`scopeTraceFrameHeight`).
                        Image(decorative: img, scale: 1.0)
                            .resizable()
                            .interpolation(.none)
                            .frame(height: scopeTraceFrameHeight(img, panelHeight: geo.size.height, scale: displayScale))
                            .padding(.vertical, scopePlotInset)
                            // Start the R|G|B trace to the RIGHT of the label column (and left of
                            // the right-hand one, when a ruler uses it) — see ScopePlotGutters.
                            .padding(.leading, gutters.leading)
                            .padding(.trailing, gutters.trailing)
                    }
                    graticule(.overTrace)
                        .padding(.vertical, scopePlotInset)
                }
                // Accessibility only: the plot is one image element. Its graticule Canvases and trace image say nothing alone,
                // and the header's readout already names the scale.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Parade Plot")
                .accessibilityAddTraits(.isImage)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.15)))
            .onAppear {
                model.setDisplayWidth(geo.size.width)
                model.setPlotHeight(panelHeight: geo.size.height, scale: displayScale)
            }
            .onChange(of: geo.size.width) { _, w in model.setDisplayWidth(w) }
            .onChange(of: geo.size.height) { _, h in model.setPlotHeight(panelHeight: h, scale: displayScale) }
            .onChange(of: displayScale) { _, s in model.setPlotHeight(panelHeight: geo.size.height, scale: s) }
        }
    }

    /// One layer of the graticule (ScopeGraticuleLayer). The Canvas spans the FULL panel width (no
    /// leading padding): lines and separators are inset by the gutters, but the labels anchor to the
    /// panel edge so they land in the gutter. Keyed, so a new trace does not redraw it: see `KeyedCanvas`.
    private func graticule(_ layer: ScopeGraticuleLayer) -> some View {
        let key = ValueGraticuleKey(active: activeScale, sdrScale: scopeScale, gutters: gutters, userLines: userLines,
                                    displayScale: displayScale, graticuleBrightness: graticuleBrightness)
        let g = key.gutters
        return KeyedCanvas(key: key) { ctx, size in
            // Transfer-aware value-axis graticule (same axis as waveform), spanning all 3 columns.
            drawActiveValueGraticule(ctx, size: size, active: key.active, sdrScale: key.sdrScale,
                                     gutters: g, userLines: key.userLines,
                                     layer: layer, displayScale: key.displayScale, brightness: key.graticuleBrightness)
            // Thin R|G|B column separators at 1/3 and 2/3 OF THE PLOT REGION — must track the
            // same inset as the trace image, or they'd drift off the channel boundaries. Structure,
            // so under the trace; on the pixel grid like the ruler lines.
            guard layer == .underTrace else { return }
            let x0 = g.leading, x1 = size.width - g.trailing
            for frac in [1.0 / 3.0, 2.0 / 3.0] {
                let x = gridAligned(x0 + (x1 - x0) * frac, scale: key.displayScale, extent: size.width)
                var sep = Path()
                sep.move(to: CGPoint(x: x, y: 0))
                sep.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(sep, with: .color(.white.opacity(
                               ScopeGraticuleBrightness.line(ScopeGraticuleStyle.paradeSeparatorOpacity,
                                                             key.graticuleBrightness))),
                           lineWidth: ScopeGraticuleStyle.lineWidth)
            }
        }
        .equatable()
    }
}
