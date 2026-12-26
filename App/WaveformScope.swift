import SwiftUI
import CoreGraphics
import AppKit
import Combine
import ManifoldCore   // ScopeTrace — the -O-compiled trace-build (fast in Debug too)
import ColorimetryModel   // YCbCrMatrix — the matrix label shares the kernels' table

/// Stores/restores a scope trace color as a 6-digit sRGB hex string (no alpha) so it
/// can live in @AppStorage, and converts to RGB floats for the trace compute.
enum ScopeColorCodec {
    static func hex(from color: Color) -> String {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        let r = Int((ns.redComponent * 255).rounded())
        let g = Int((ns.greenComponent * 255).rounded())
        let b = Int((ns.blueComponent * 255).rounded())
        return String(format: "%02X%02X%02X", r, g, b)
    }
    static func color(fromHex hex: String) -> Color {
        let (r, g, b) = rgb(fromHex: hex)
        return Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b))
    }
    /// RGB floats 0–1 for the trace compute. Falls back to white on a bad string.
    static func rgb(fromHex hex: String) -> (r: Float, g: Float, b: Float) {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = Int(s, radix: 16) else { return (1, 1, 1) }
        return (Float((v >> 16) & 0xFF) / 255.0,
                Float((v >> 8) & 0xFF) / 255.0,
                Float(v & 0xFF) / 255.0)
    }
}

/// Snap a rendered slot width (points) to the nearest 64 and clamp — used by all
/// scopes to size their internal compute buffer to the slot they actually occupy,
/// so a wider scope computes MORE horizontal detail instead of upscaling a fixed
/// buffer. Snapping avoids reallocating the buffer on every sub-pixel resize:
/// the value only changes when the width crosses a 64-pt boundary.
func scopeBucketWidth(_ width: CGFloat, min lo: Int, max hi: Int) -> Int {
    let snapped = ((Int(Swift.max(0, width)) + 32) / 64) * 64
    return Swift.max(lo, Swift.min(hi, snapped))
}

/// The value scopes' trace-image height: the plot's height in DEVICE PIXELS, so the image is drawn 1:1 (docs/BUGS.md,
/// "scope combing", 2026-12-11). `panelHeight` is the scope panel's height in points (its GeometryReader); the plot is
/// that less the header strip and the two vertical insets, which is the frame the trace image is drawn in.
///
/// ⚠️ THE MODEL AND THE VIEW MUST GET THE SAME NUMBER, SO BOTH CALL THIS. The model builds an image this tall; the view
/// draws an image of exactly this height at `height / scale` points, so one image row is one device pixel and the
/// nearest-neighbor draw neither drops nor repeats a row. An image of any other height (one built before a resize
/// landed) is stretched to the plot as before, until the re-sample the new height triggers replaces it.
func scopePlotRows(panelHeight: CGFloat, scale: CGFloat) -> Int {
    let points = panelHeight - scopeHeaderHeight - 2 * scopePlotInset
    let s = scale > 0 ? scale : 1
    return Swift.max(scopePlotRowsMin, Swift.min(scopePlotRowsMax, Int((points * s).rounded())))
}
/// A floor so a collapsed panel still builds a valid image, and a ceiling far above any tray on a 2× display.
let scopePlotRowsMin = 16
let scopePlotRowsMax = 4096

/// The height, in points, to draw a value scope's trace image at: exactly `img.height / scale` when the image was built
/// for this panel (`scopePlotRows`), so it lands 1:1 on device pixels; nil (fill the plot, as before) for an image built
/// at another height, which is replaced by the re-sample the new height triggers.
func scopeTraceFrameHeight(_ img: CGImage, panelHeight: CGFloat, scale: CGFloat) -> CGFloat? {
    let s = scale > 0 ? scale : 1
    return img.height == scopePlotRows(panelHeight: panelHeight, scale: s) ? CGFloat(img.height) / s : nil
}

// MARK: - Source-colorspace header labels (shared by the matrix-aware scopes)

/// Short YCbCr-matrix label for scope headers, in the canonical "Rec." form (period + space) that the
/// CIE scope + inspector already render (MediaInspector.matrixName / primariesName) — so every surface
/// reads character-identically. Driven by the SAME colorMatrixCode that selects the luma/chroma Kr/Kb
/// in the kernels (via ycbcrKrKb), and from the same `YCbCrMatrix` table, so the header and the math
/// can never disagree. 5 and 6 → "Rec. 601". nil / 2 (unspecified) / unknown → "Rec. 709" (the math's
/// default; the scope always plots with a concrete matrix).
func ycbcrMatrixLabel(_ code: Int?) -> String {
    YCbCrMatrix(cicp: code).label
}

/// Short gamut label for the SOURCE-PRIMARIES vectorscope graticule — driven by colorPrimariesCode
/// (the gamut whose primaries place the boxes), INDEPENDENT of the matrix. The name comes from
/// `ColorimetryTable` (colour S3), so it is the gamut the picture is drawn with: nil/2/unknown →
/// "Rec. 709"; 11 → "DCI-P3"; 5 / 6 → "EBU 3213" / "SMPTE-C".
func gamutPrimariesLabel(_ code: Int?) -> String {
    ColorPrimaries.resolve(code).name
}

// MARK: - Trace brightness mapping (shared by all scopes)

// baseGain is the gain at intensity 1.0 — i.e. perScope=global=1.0 reproduces the
// current look. The user-facing intensities multiply this (see each scope's tick).
// The gamma/floor curve constants live in ScopeTrace (ManifoldCore); baseGain stays here
// because it feeds the gain the models compute on the main thread.
let baseGain: Float = 2.0      // dense bins reach full white a bit before the very max (was 1.6, +25%)

/// The value scopes' (waveform, parade, YRGB) gain at intensity 1.0 (docs/BUGS.md, "scope flicker", 2026-12-11).
///
/// ⚠️ NOT `baseGain`, AND A DIFFERENT UNIT. These three scopes no longer divide by the frame's densest bin: each bin is
/// taken against its column's fair share (`ScopeTrace.brightness(relative:gain:)`, 1.0 = 1/1024 of the column). At 0.14 a
/// bin holding about 7× its fair share reaches full white at default intensity. `baseGain` stays 2.0 for the
/// vectorscope, which still normalizes to its own densest bin and is unchanged.
///
/// How 0.14 was chosen: on three UHD 10-bit test images (a mandelbrot, testsrc2 and a noisy gradient), the trace's mean
/// brightness over its lit pixels at default intensity has a geometric-mean ratio of about 1.0 to 0.9.9's. Per-image the
/// look differs, by design: 0.9.9 lit only the frame's densest bins on images with large flat areas (2–17% of the plot),
/// and now everything above the haze floor shows. Before/after figures are in BUGS.md.
let valueScopeBaseGain: Float = 0.14

/// The trace image's height before the view has reported its plot (`scopePlotRows`). Every image after that is
/// built at the plot's device-pixel height and drawn 1:1; until 2026-12-11 every image was a fixed 512 rows scaled
/// to the plot by nearest neighbor (docs/BUGS.md, "scope combing").
let scopeInitialPlotRows = 512

// MARK: - Vertical scale (waveform + parade value axis)

/// Graticule line opacities — scope-prefs: tunable.
///
/// ⚠️ SINCE 0.9.5 THESE FIVE, `graticuleEmphasisStyle` AND `drawGraticuleLabel`'s DEFAULTS ARE THE AUDIO METERS'
/// VALUES, AND MUST NOT MOVE FOR THE SCOPES' SAKE. The four image scopes (waveform, parade, vectorscope, CIE) draw with
/// `ScopeGraticuleStyle` below, which was brightened on its own (Robbie, 2026-11-16: "the audio meters must look exactly
/// as they do today"). The meters read these at `AudioMeterScope.swift:623`, `:763-768` and `:773-780`.
let graticuleMajorOpacity: Double = 0.22   // labeled major lines (brighter)
let graticuleMinorOpacity: Double = 0.10   // unlabeled minor ticks (fainter)
// Label legibility — scope-prefs: tunable. Labels read brighter/larger than the
// lines, with a dark backing so they survive over a bright trace.
let graticuleLabelFontSize: CGFloat = 11    // was 8
let graticuleLabelOpacity: Double = 0.6     // was 0.5 — brighter than the 0.22 lines
let graticuleLabelBackingOpacity: Double = 0.45  // dark pill behind each label
// Header strip + plot inset — scope-prefs: tunable. The header strip (name + slider)
// is its own band; the graticule/trace render in the area below it, inset top/bottom
// so the max- and min-value labels stay fully visible and clear of the slider.
let scopeHeaderHeight: CGFloat = 22
let scopePlotInset: CGFloat = 10

// MARK: - The image scopes' graticule style (0.9.5 visibility pass, docs/SCOPES_095_PLAN.md §2.4)

/// Every graticule value the four image scopes draw with, in one place, so a later per-scope "Graticule brightness"
/// control has one table to scale (plan §2.5). The audio meters do NOT use this; see the note on
/// `graticuleMajorOpacity`.
///
/// THREE CHANGES FROM 0.9.4, ALL HERE OR DRIVEN FROM HERE:
///  1. Lines are `lineWidth` (1 pt), placed on whole device pixels by `ScopePixelGrid` (`gridAligned` below). Both
///     displays on the Mac Studio run at 1×, where the old 0.5-pt lines rendered at about half their stated alpha.
///  2. Brighter lines and labels (the values below; old values in the trailing comments).
///  3. The graticule is drawn in two LAYERS around the trace (`ScopeGraticuleLayer`): structure under it, references
///     and labels over it. The trace image carries alpha since 0.9.5 (`ScopeTrace.coverage`), so empty trace shows the
///     structure and signal covers it, instead of the lines washing into the trace from above.
enum ScopeGraticuleStyle {
    /// Every structure line, and most reference lines. Was 0.5 for the value scopes, the vectorscope circle,
    /// crosshair and ticks; 0.75 for the brackets and CIE locus and cross; 0.9 for the CIE triangles.
    static let lineWidth: CGFloat = 1.0

    // ── Waveform and parade (value axis) ──
    // The ruler lines and separators came down after the attended check on the LG (Robbie, 2026-11-16: "too intense").
    // Each is half-way between the old and the first-pass intensity, measured as alpha × width: major 0.11 → 0.30 gives
    // 0.205, minor 0.05 → 0.18 gives 0.115, separator 0.09 → 0.30 gives 0.195; at 1 pt those are the alphas below.
    static let majorOpacity: Double = 0.20            // was graticuleMajorOpacity 0.22 at 0.5 pt; 0.30 in the first pass
    static let minorOpacity: Double = 0.12            // was graticuleMinorOpacity 0.10 at 0.5 pt; 0.18 in the first pass
    static let labelOpacity: Double = 0.85            // was graticuleLabelOpacity 0.6
    static let labelBackingOpacity: Double = 0.60     // was graticuleLabelBackingOpacity 0.45
    static let hlgNitsTickOpacity: Double = 0.30      // cyan; was 0.28 at 0.5 pt; 0.45 in the first pass (Robbie, 2026-11-16)
    static let hlgNitsLabelOpacity: Double = 0.70     // was 0.5
    static let paradeSeparatorOpacity: Double = 0.20  // was 0.18 at 0.5 pt; 0.30 in the first pass

    // ── Vectorscope ──
    static let vectorscopeCircleOpacity: Double = 0.35      // was 0.14
    static let vectorscopeMinorTickOpacity: Double = 0.45   // was 0.42
    static let vectorscopeMajorTickOpacity: Double = 0.65   // was 0.58
    static let vectorscopeCrosshairOpacity: Double = 0.40   // was 0.20
    static let vectorscopeCrosshairArm: CGFloat = 8         // was 6
    /// The skin-tone axis and the target brackets are matched on purpose (see the axis's draw site).
    static let vectorscopeSkintoneOpacity: Double = 0.70    // was 0.50
    static let vectorscopeBracketOpacity: Double = 0.70     // was 0.50 (width 0.75 → `lineWidth`)
    static let vectorscopeLabelOpacity: Double = 0.85       // hue names and user-target numerals; was 0.55
    static let vectorscopeLabelFontSize: CGFloat = 9        // was 8
    /// The faint keyline outside a user target's colored ring. Its width stays 0.5 pt: at 1 pt it would overlap the
    /// 1.5-pt colored ring it sits 1 pt outside.
    static let vectorscopeUserKeylineOpacity: Double = 0.50 // was 0.35

    // ── CIE ──
    static let cieLocusOpacity: Double = 0.55               // was 0.35 (width 0.75)
    static let cieTriangleOpacity: Double = 0.90            // was 0.85 (width 0.9)
    static let cieWhitePointOpacity: Double = 0.85          // was 0.70 (width 0.75)
}

/// Which side of the trace a graticule element is drawn on.
///
/// STRUCTURE (`.underTrace`) is what you read the trace AGAINST and look past: ruler lines and ticks, separators, the
/// vectorscope circle, ticks and crosshair, the CIE locus and white point. REFERENCES (`.overTrace`) are what you measure
/// against or read: every label, user lines, the PQ 100- and 203-nit lines, the vectorscope's skin-tone axis, target
/// brackets, hue names and user targets, the CIE gamut triangles and legend. A label is always over: its backing pill
/// is what keeps it readable on a trace.
enum ScopeGraticuleLayer { case underTrace, overTrace }

/// `v` (points) moved so a line of `width` points covers whole device pixels at `scale`, and stays inside `extent`.
/// See `ScopePixelGrid` (ScopeCompute), where the rule is stated and tested at 1× and 2×.
func gridAligned(_ v: CGFloat, width: CGFloat = ScopeGraticuleStyle.lineWidth, scale: CGFloat,
                 extent: CGFloat? = nil) -> CGFloat {
    CGFloat(ScopePixelGrid.alignedCenter(Double(v), lineWidth: Double(width), scale: Double(scale),
                                         extent: extent.map(Double.init)))
}

// MARK: - Label gutter (waveform + parade) — keep the value labels off the trace
//
// The trace used to run edge-to-edge, so the value labels (0 / 128 / … / 1023) sat ON TOP of it
// and were unreadable wherever the signal was bright. The plot region now starts to the right of
// a narrow label column: the trace image is inset by `leading`, the graticule LINES start there
// too, and the labels stay anchored to the panel edge — on clean background. Only the value-axis
// scopes need this; the vectorscope and CIE scopes have no edge label column (their labels ride
// the plotted features), so their geometry is untouched.

/// Horizontal insets of the plot region inside a value-axis scope panel.
struct ScopePlotGutters: Equatable {
    /// Left label column (the primary ruler — every ruler labels the left edge).
    let leading: CGFloat
    /// Right label column — only HLG, whose secondary nits ruler labels the right edge.
    let trailing: CGFloat
}

/// Rendered width of a graticule label. The labels draw in SF Mono (`.monospaced` design), whose
/// advance is exactly 0.6 em, so character-count × 0.6 × size IS the advance width — no text
/// layout pass on the draw path, and the value is stable frame to frame.
private func graticuleLabelWidth(_ text: String, fontSize: CGFloat = graticuleLabelFontSize) -> CGFloat {
    CGFloat(text.count) * fontSize * 0.6
}

/// Gutter wide enough for the widest of `labels`: the label pill (4pt edge offset + text + 3pt
/// pad — see drawGraticuleLabel) plus 3pt of clearance before the plot starts. Sized to the
/// ACTUAL strings the active ruler draws, so a 3-digit ruler (8-bit / IRE) costs less plot area
/// than PQ's 5-digit "10000" — plot area is precious on a monitoring tool.
private func scopeLabelGutter(widest labels: [String]) -> CGFloat {
    guard let w = labels.map({ graticuleLabelWidth($0) }).max(), w > 0 else { return 0 }
    return ceil(w) + 10
}

/// Plot-region gutters for the active value-axis ruler (waveform + parade share this).
///
/// ⚠️ `userLines` IS NOT OPTIONAL AND HAS NO DEFAULT, ON PURPOSE. The left gutter is what keeps the
/// value labels OFF the trace, and it is sized from the widest label the ruler will actually draw.
/// A user line draws a label too, and its label can be WIDER than any of the ruler's own — a PQ line
/// low in the plot reads "0.05" where the ruler's narrowest is "0.1", and an HLG line reads
/// "75%·203" against a ruler whose widest is "100%". Left out of this calculation, that label runs
/// over the trace. Making the parameter required means a future value-axis scope cannot forget it;
/// it is a compile error rather than a rendering bug. Positions are NORMALIZED heights (0…1).
///
/// Two assumptions inherited from the helpers above, both of which the user labels satisfy because
/// they are drawn by the same `drawGraticuleLabel`: `graticuleLabelWidth` assumes a 0.6 em advance,
/// true only for `.monospaced`; and `scopeLabelGutter`'s `+ 10` encodes that function's pill
/// geometry (4pt edge offset + 3pt pad + 3pt clearance). A user label drawn any other way would
/// need its own width rule.
func scopePlotGutters(active: ActiveVerticalScale, sdrScale: ScopeScale,
                      userLines: [Double]) -> ScopePlotGutters {
    // The SAME strings the draw will render — sized from `userLineLabels`, not approximated.
    let userLabels = userLines.map { userLineLabels(position: $0, active: active, sdrScale: sdrScale) }
    let userLeading = userLabels.map(\.leading)
    let userTrailing = userLabels.compactMap(\.trailing)
    switch active {
    case .sdr:
        return ScopePlotGutters(leading: scopeLabelGutter(widest: sdrScale.majors.map { String(Int($0)) } + userLeading),
                                trailing: 0)
    case .pq:
        return ScopePlotGutters(leading: scopeLabelGutter(widest: pqNitsLevels.map(\.label) + userLeading),
                                trailing: 0)
    case .hlg:
        // Primary % ruler on the left, secondary nits ruler on the right — both get a gutter, and a
        // user line's two labels join the matching side.
        return ScopePlotGutters(leading: scopeLabelGutter(widest: hlgPercentLevels.map { "\(Int($0))%" } + userLeading),
                                trailing: scopeLabelGutter(widest: hlgNitsLevels.map { String(Int($0)) } + userTrailing))
    }
}

/// The user-selectable vertical scale for the value-axis scopes (waveform, parade).
/// PURELY a display remap: the trace data is the same normalized 0–1 buffer; each
/// scale just maps that to its own labels/positions (8-bit 128 and 10-bit 512 land
/// at the same screen position because both are the same normalized 0.5).
enum ScopeScale: String, CaseIterable, Identifiable {
    case bit8, bit10, ire
    // HDR scale — enable when EDR/10-bit path lands (M3b+)
    case pq, hlg

    var id: String { rawValue }

    /// Scales offered in the picker today (PQ/HLG excluded until the HDR path exists).
    static let selectable: [ScopeScale] = [.bit8, .bit10, .ire]

    /// Header tag appended to each scope's title.
    var headerTag: String {
        switch self {
        case .bit8:  return "8-bit"
        // Waveform + parade both compute a genuine 10-bit histogram on the GPU (off the
        // rgb10a2 offscreen), so the 10-bit scale is real 10-bit — no "(8-bit data)" caveat.
        case .bit10: return "10-bit"
        case .ire:   return "IRE"
        case .pq:    return "PQ"
        case .hlg:   return "HLG"
        }
    }

    /// Picker label.
    var label: String {
        switch self {
        case .bit8:  return "8-bit (0–255)"
        case .bit10: return "10-bit (0–1023)"
        case .ire:   return "IRE (0–100)"
        case .pq:    return "PQ"
        case .hlg:   return "HLG"
        }
    }

    /// Top of the scale (range is 0...rangeMax, in the scale's own units).
    var rangeMax: Double {
        switch self {
        case .bit8:  return 255
        case .bit10: return 1023
        case .ire:   return 100
        case .pq, .hlg: return 1023
        }
    }

    /// Major (labeled) line values, in scale units.
    var majors: [Double] {
        switch self {
        case .bit8:  return [0, 32, 64, 96, 128, 160, 192, 224, 255]
        case .bit10: return [0, 128, 256, 384, 512, 640, 768, 896, 1023]
        case .ire:   return [0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100]
        case .pq, .hlg: return []
        }
    }

    /// Minor (unlabeled) tick values, in scale units.
    var minors: [Double] {
        switch self {
        case .bit8:  return Array(stride(from: 0.0, through: 255.0, by: 16.0))
        case .bit10: return Array(stride(from: 0.0, through: 1023.0, by: 64.0))
        case .ire:   return Array(stride(from: 0.0, through: 100.0, by: 5.0))
        case .pq, .hlg: return []
        }
    }
}

// MARK: - Transfer-aware vertical scale (waveform + parade) — TRANSFER-ANNOTATION, not trace-transform
//
// PRINCIPLE: the trace NEVER changes — it stays 10-bit code values (0–1023), same positions,
// same histogram. Only the GRATICULE (horizontal reference lines + labels) changes to annotate
// what those code values MEAN under the source's transfer function. We relabel the ruler; the
// signal is the signal.

/// Transfer-aware vertical-scale OVERRIDE for the value-axis scopes (waveform + parade).
/// SEPARATE from `scopeScale` (which only chooses the SDR sub-representation 8-bit/10-bit/IRE).
/// This chooses WHICH RULER annotates the unchanged code-value trace:
///   .auto → follows the source `transferFunctionCode` (16→PQ nits, 18→HLG %+nits, else SDR)
///   .sdr / .pq / .hlg → forces that ruler regardless of the source (for A/B and untagged media).
/// @AppStorage-persisted under one key, shared by BOTH scopes (one setting, one axis). Mirrors
/// the vectorscope's gear-menu + @AppStorage override pattern. Overlay-only: the trace math is
/// untouched — exactly like the vectorscope graticule toggles.
enum ScopeVerticalScale: String, CaseIterable, Identifiable {
    case auto, sdr, pq, hlg
    var id: String { rawValue }
    /// Gear label. The SDR row names the unit Settings ▸ Scopes & Guides ▸ SDR scope scale has chosen ("SDR (10-bit)",
    /// "SDR (IRE)"), the same tag the header shows under SDR, so the gear says what an SDR ruler will read in.
    func label(sdrScale: ScopeScale) -> String {
        switch self {
        case .auto: return "Auto (follow source)"
        case .sdr:  return "SDR (\(sdrScale.headerTag))"
        case .pq:   return "PQ (nits)"
        case .hlg:  return "HLG (% + nits)"
        }
    }
}

/// The resolved ruler after applying the override to the source transfer — what actually draws.
enum ActiveVerticalScale { case sdr, pq, hlg }

/// Resolve the active ruler from the override + the source CICP `transferFunctionCode`.
/// Read INDEPENDENTLY of the matrix/primaries codes (transfer is its own axis): 16 = PQ (ST2084),
/// 18 = HLG; everything else (1/709, 13/sRGB, nil, 2/unspecified, unknown) = SDR default.
func resolveVerticalScale(override: ScopeVerticalScale, transferCode: Int?) -> ActiveVerticalScale {
    switch override {
    case .sdr: return .sdr
    case .pq:  return .pq
    case .hlg: return .hlg
    case .auto:
        switch transferCode {
        case 16: return .pq
        case 18: return .hlg
        default: return .sdr
        }
    }
}

/// Header suffix for a value-axis scope, transfer-aware. `lead` is the per-scope signal descriptor
/// ("luma Rec. 709" for waveform, "RGB" for parade). A trailing `*` marks a FORCED (manual) ruler
/// so it reads as an override, not an auto-detected one.
func valueScopeHeaderSuffix(lead: String, active: ActiveVerticalScale,
                            sdrScale: ScopeScale, forced: Bool, note: String? = nil, sourcePresent: Bool) -> String {
    guard sourcePresent else { return ScopeHeaderText.suffix(sourcePresent: false, described: "") }
    let star = forced ? " (set)" : ""
    let tail = note.map { " · \($0)" } ?? ""
    switch active {
    case .sdr: return " · \(lead) (\(sdrScale.headerTag))\(tail)"
    case .pq:  return " · \(lead) · PQ (nits)\(star)\(tail)"
    case .hlg: return " · \(lead) · HLG (%·nits)\(star)\(tail)"
    }
}

// MARK: - PQ / HLG graticule math (ITU-R BT.2100)

/// ST 2084 (PQ) inverse-EOTF: absolute display luminance in NITS → normalized PQ code [0,1].
/// L = nits / 10000 (PQ peak is 10000 nits); code = ((c1 + c2·L^m1) / (1 + c3·L^m1))^m2.
/// For a FULL-RANGE 10-bit trace the normalized code IS the vertical height fraction (code/1023),
/// so this value places the marker directly. (203 nits → ~0.581 → ~code 594; confirmed inline.)
func pqCodeNormalized(nits: Double) -> Double {
    let m1 = 0.1593017578125
    let m2 = 78.84375
    let c1 = 0.8359375
    let c2 = 18.8515625
    let c3 = 18.6875
    let L = max(0.0, nits) / 10000.0
    let Lm1 = pow(L, m1)
    let num = c1 + c2 * Lm1
    let den = 1.0 + c3 * Lm1
    return pow(num / den, m2)
}

/// HLG OETF (scene-linear E [0,1] → signal E' [0,1]), ITU-R BT.2100.
private func hlgSignal(sceneLinear e: Double) -> Double {
    let a = 0.17883277, b = 0.28466892, c = 0.55991073
    let x = max(0.0, min(1.0, e))
    if x <= 1.0 / 12.0 { return (3.0 * x).squareRoot() }
    return a * log(12.0 * x - b) + c
}

/// HLG display NITS (via the OOTF at a nominal peak) → HLG signal value E' [0,1].
/// Display L ≈ peak · E^γ (scene-linear E, system gamma γ). Invert: E = (nits/peak)^(1/γ), then
/// signal = OETF(E). γ = 1.2 is the nominal HLG system gamma at a 1000-nit peak display. For the
/// full-range trace the signal value IS the height fraction. (203 nits → 75%; 1000 nits → 100%.)
private func hlgSignalForNits(_ nits: Double, peak: Double = 1000.0, gamma: Double = 1.2) -> Double {
    let e = pow(max(0.0, nits) / peak, 1.0 / gamma)   // scene-linear normalized
    return hlgSignal(sceneLinear: e)
}

// MARK: - The INVERSES (normalized height → ruler value), for the user-line readout
//
// Every function above answers "where does this value sit?". A user line is stored the other way
// round — as a NORMALIZED HEIGHT — so its readout needs the opposite direction, and nothing in this
// app had it. All four are closed-form; none needs a numeric solve.
//
// PRIOR ART, AND WHY IT COULD NOT BE CALLED: `PassthroughShader.metal` already carries `ciePqEOTF`
// and `cieHlgInvOETF` for the CIE scope's linearization. They prove the inversion is analytic, and
// the PQ one is the same algebra as `pqNits` below — but they are MSL, running on the GPU, not
// reachable from Swift. They also stop short of what a readout needs: `ciePqEOTF` returns
// NORMALIZED linear and discards the absolute nit scale on purpose ("irrelevant for chromaticity"),
// and `cieHlgInvOETF` deliberately OMITS the display OOTF, which is exactly the half that turns an
// HLG signal into a luminance. So these are written fresh, against the forward functions above.

/// Absolute display luminance in NITS at a normalized PQ code — THE INVERSE of `pqCodeNormalized`.
/// ST 2084 solved for L: L = ((max(E'^(1/m2) − c1, 0)) / (c2 − c3·E'^(1/m2)))^(1/m1), nits = L·10000.
///
/// The denominator cannot vanish for a clamped code: E' ≤ 1 so c2 − c3·E' ≥ c2 − c3 = 0.164, which
/// is why there is no guard here. The `max(…, 0)` on the numerator is load-bearing though — below
/// the PQ code floor E'^(1/m2) dips under c1 and a negative base would make `pow` return NaN.
func pqNits(codeNormalized code: Double) -> Double {
    let m1 = 0.1593017578125
    let m2 = 78.84375
    let c1 = 0.8359375
    let c2 = 18.8515625
    let c3 = 18.6875
    let ep = pow(clampedUnit(code), 1.0 / m2)
    let num = max(ep - c1, 0.0)
    let den = c2 - c3 * ep
    return pow(num / den, 1.0 / m1) * 10000.0
}

/// Scene-linear E at an HLG signal value E′ — the inverse OETF, i.e. the inverse of `hlgSignal`.
/// Branches at E′ = 0.5, which is where the forward function's own branch (scene-linear 1/12) lands:
/// sqrt(3·(1/12)) = 0.5, and the log branch agrees there to 5 decimal places.
private func hlgSceneLinear(signal s: Double) -> Double {
    let a = 0.17883277, b = 0.28466892, c = 0.55991073
    let x = clampedUnit(s)
    if x <= 0.5 { return x * x / 3.0 }
    return (exp((x - c) / a) + b) / 12.0
}

/// Display NITS at an HLG signal value — THE INVERSE of `hlgSignalForNits`, and it must undo BOTH
/// of that function's steps: the OETF (above) and then the OOTF, L ≈ peak·E^γ. Same nominal peak and
/// system gamma as the forward function, so the two round-trip; a different peak here would silently
/// disagree with the secondary nits ruler drawn beside it.
private func hlgNitsForSignal(_ s: Double, peak: Double = 1000.0, gamma: Double = 1.2) -> Double {
    peak * pow(hlgSceneLinear(signal: s), gamma)
}

/// Clamp to the unit interval. User-line positions are normalized heights and every entry point
/// takes one, including values that could have been hand-written into the defaults plist.
@inline(__always)
func clampedUnit(_ v: Double) -> Double { Swift.max(0.0, Swift.min(1.0, v)) }

/// Format a nits value for a label: integers once the value is big enough for a fraction to be
/// noise, more precision as it shrinks.
///
/// ⚠️ THE THRESHOLDS ARE 9.95 AND 0.995, NOT 10 AND 1, AND THE TRAILING ZEROS ARE STRIPPED. Both
/// exist so a user line and the FIXED LADDER spell the same height the same way — the ladder draws
/// "10" and "0.1", and a user line sitting on it must not read "10.0" and "0.10" beside it.
/// Round-tripping 10 nits through the transfer lands a hair BELOW 10 (9.999999999999998), so a bare
/// `>= 10` test drops into the one-decimal branch and renders "10.0"; testing against the value that
/// will round to 10 at zero decimals is the fix. Verified against all eight PQ ladder levels and all
/// five HLG ones — every label matches the ruler's own string exactly.
private func nitsLabel(_ n: Double) -> String {
    guard n.isFinite, n > 0 else { return "0" }
    let dp = n >= 9.95 ? 0 : (n >= 0.995 ? 1 : 2)
    var s = String(format: "%.\(dp)f", n)
    if s.contains(".") {
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
    }
    return s
}

/// What a user line reads on the ACTIVE ruler. This is the whole point of the inverses above: the
/// line is STORED as a normalized height, and this is the only place that height is interpreted.
///
/// ⚠️ THE LINE DOES NOT MOVE WHEN THIS STRING CHANGES. Switching 8-bit → 10-bit → IRE relabels the
/// same line ("128" → "512" → "50"), because all three are spellings of one normalized value.
/// Switching SDR → PQ relabels it too ("512" → "94"), and that is a change of INTERPRETATION, not a
/// change of position: nits are what a transfer function ASSIGNS to a code, so the same code is a
/// different luminance under PQ than under HLG and is not a luminance at all under SDR. Storing the
/// height rather than the reading is what makes the line mark the SIGNAL.
///
/// ⚠️ HLG RETURNS TWO LABELS, SPLIT THE SAME WAY THE HLG RULER SPLITS ITS OWN. That ruler is two
/// ladders — signal % anchored LEFT, nits @1000-nit peak anchored RIGHT — and a user line sits on
/// both, so it reads on both. Putting the pair in one left-hand label ("75%·203") was the first
/// version and it is worse twice over: it stops matching the ruler it is drawn against, and it
/// widens the LEFT gutter to fit nine characters where the ruler's widest is four, costing plot
/// width on every HLG line. Split, each label joins a gutter that is already sized for that ladder's
/// own strings, and neither gutter grows at all.
private func userLineLabels(position: Double, active: ActiveVerticalScale,
                            sdrScale: ScopeScale) -> (leading: String, trailing: String?) {
    let p = clampedUnit(position)
    switch active {
    case .sdr: return (String(Int((p * sdrScale.rangeMax).rounded())), nil)
    case .pq:  return (nitsLabel(pqNits(codeNormalized: p)), nil)
    case .hlg: return ("\(Int((p * 100).rounded()))%", nitsLabel(hlgNitsForSignal(p)))
    }
}

// MARK: - The user-line FIELD: what unit it edits in, and the two conversions

/// The unit a user-line field edits in on the active ruler, and what counts as a valid entry.
///
/// ⚠️ THIS IS A DISPLAY UNIT, NOT THE STORED ONE. The line is stored as a normalized height and
/// nothing here changes that — the field converts on the way in and on the way out, which is what
/// makes switching the ruler RELABEL the field instead of MOVING the line.
struct UserLineUnit {
    /// Printed after the field. Also what the entry means, so it must name a real ruler unit.
    let suffix: String
    /// Valid entries are 0…this. The lower bound is always 0 — every ruler starts at the plot floor.
    let upperBound: Double
    /// True only where the ruler spans orders of magnitude and a fraction carries information: PQ
    /// nits run from 0.1 to 10000. Code values, IRE and HLG % are integer domains.
    let allowsFractions: Bool
}

/// The active ruler's field unit.
///
/// ⚠️ HLG EDITS IN PERCENT, NOT NITS, THOUGH ITS RULER DRAWS BOTH. Three reasons, in order of
/// weight. (1) Percent is the PRIMARY ladder — `drawHLGGraticule` labels it left and dominant and
/// calls nits "secondary ... fainter". (2) Percent is EXACT: for HLG the signal value IS the
/// normalized height, so percent is that stored number with the point moved, and a typed 75 round
/// trips to exactly 75. (3) Nits for HLG is not a property of the signal at all — it exists only
/// under an assumed 1000-nit peak display and γ 1.2 (see `hlgSignalForNits`'s defaults), so a typed
/// nit value would silently bake a display assumption into stored data. The nits reading is not
/// lost: `userLineLabels` still prints it on the line's right-hand label, where the ruler puts it.
func userLineUnit(active: ActiveVerticalScale, sdrScale: ScopeScale) -> UserLineUnit {
    switch active {
    case .sdr:
        return UserLineUnit(suffix: sdrScale == .ire ? "IRE" : "code",
                            upperBound: sdrScale.rangeMax, allowsFractions: false)
    case .pq:
        return UserLineUnit(suffix: "nits", upperBound: 10000, allowsFractions: true)
    case .hlg:
        return UserLineUnit(suffix: "%", upperBound: 100, allowsFractions: false)
    }
}

/// Normalized height → the number the field shows. The same interpretation `userLineLabels` draws,
/// as a value rather than a string, so the field and the line's own label can never disagree.
func userLineFieldValue(position: Double, active: ActiveVerticalScale, sdrScale: ScopeScale) -> Double {
    let p = clampedUnit(position)
    switch active {
    case .sdr: return p * sdrScale.rangeMax
    case .pq:  return pqNits(codeNormalized: p)
    case .hlg: return p * 100
    }
}

/// A typed value → the normalized height to store. The exact inverse of `userLineFieldValue`, which
/// for PQ means the FORWARD transfer function: the field is in nits, storage is in code, and
/// `pqCodeNormalized` is the map between them. Not clamped here — the caller decides what to do with
/// an out-of-range entry, and this one silently coercing is precisely what it must not do.
func userLineNormalized(fieldValue v: Double, active: ActiveVerticalScale, sdrScale: ScopeScale) -> Double {
    switch active {
    case .sdr: return sdrScale.rangeMax > 0 ? v / sdrScale.rangeMax : 0
    case .pq:  return pqCodeNormalized(nits: v)
    case .hlg: return v / 100
    }
}

/// Line-emphasis tiers for the HDR graticules: normal, strong (SDR white 100 nits), key
/// (BT.2408 HDR diffuse/graphics white 203 nits — the primary grading reference).
enum GratEmphasis { case normal, strong, key }

/// The line + label style for an emphasis tier. Extracted from the inline switch in
/// `drawPQGraticule` so a user line can ask for `.key` BY NAME and get literally the same weight the
/// 203-nit line draws at, rather than a second copy of three numbers that agree until someone tunes
/// one of them. `.normal` defers to the shared graticule constants; `.strong` and `.key` are the two
/// deliberate steps above them.
func graticuleEmphasisStyle(_ e: GratEmphasis) -> (lineOpacity: Double, lineWidth: CGFloat, labelOpacity: Double) {
    switch e {
    case .key:    return (0.60, 1.0, 0.9)
    case .strong: return (0.42, 1.0, 0.8)
    case .normal: return (graticuleMajorOpacity, 0.5, graticuleLabelOpacity)
    }
}

/// The SCOPES' emphasis tiers (0.9.5). Same three steps as `graticuleEmphasisStyle`, which stays as the meters' (their
/// level marker asks for `.key` by name). Every tier is `ScopeGraticuleStyle.lineWidth` wide, so every line is on the
/// pixel grid; the tiers differ in alpha and in which layer they are drawn on (`.strong` and `.key` over the trace).
/// Was: key 0.60 / 1.0 / 0.9, strong 0.42 / 1.0 / 0.8, normal 0.22 / 0.5 / 0.6.
func scopeGraticuleEmphasisStyle(_ e: GratEmphasis) -> (lineOpacity: Double, lineWidth: CGFloat, labelOpacity: Double) {
    switch e {
    case .key:    return (0.75, ScopeGraticuleStyle.lineWidth, 1.0)
    case .strong: return (0.55, ScopeGraticuleStyle.lineWidth, 0.9)
    case .normal: return (ScopeGraticuleStyle.majorOpacity, ScopeGraticuleStyle.lineWidth, ScopeGraticuleStyle.labelOpacity)
    }
}

/// One PQ nits reference line: its nits value, label, and emphasis.
struct PQNitsLevel { let nits: Double; let label: String; let emphasis: GratEmphasis }

/// PQ nits ladder — non-linearly spaced (perceptual); each lands at its ST2084 code height.
/// 203 nits (BT.2408 diffuse white) and 100 nits (SDR white) are the emphasized references.
let pqNitsLevels: [PQNitsLevel] = [
    .init(nits: 0.1,   label: "0.1",   emphasis: .normal),
    .init(nits: 1,     label: "1",     emphasis: .normal),
    .init(nits: 10,    label: "10",    emphasis: .normal),
    .init(nits: 100,   label: "100",   emphasis: .strong),
    .init(nits: 203,   label: "203",   emphasis: .key),
    .init(nits: 1000,  label: "1000",  emphasis: .normal),
    .init(nits: 4000,  label: "4000",  emphasis: .normal),
    .init(nits: 10000, label: "10000", emphasis: .normal),
]

/// HLG PRIMARY signal-% ladder (left-edge ruler) — the signal axis maps ~directly to the code
/// range, so % ≈ code fraction. Named (not inlined in the draw) so the label gutter can be sized
/// from the same strings the draw renders.
let hlgPercentLevels: [Double] = [0, 25, 50, 75, 100]

/// HLG secondary nits ladder (assuming a nominal 1000-nit peak display). Placed via the HLG
/// OOTF/EOTF; labels are secondary to the primary % scale.
let hlgNitsLevels: [Double] = [1, 10, 100, 203, 1000]

/// Native luma waveform scope. Samples the GPU-resident PRE-DISPLAY offscreen texture (raw
/// code values), never screen pixels, so it agrees with a Resolve waveform on the same frame:
/// waveformKernel bins the 10-bit luma histogram on the GPU, only the tiny histogram is read
/// back, and ScopeTrace builds the trace image. Render-coupled sampling (see frameRendered).
final class WaveformScopeModel: ObservableObject {

    /// The computed waveform trace (green-on-black) image. Kept in `trace`, NOT `@Published` here, so a new image re-renders only the
    /// `ScopeTraceLayer` that draws it, not this scope's header and controls (see `ScopeTraceImage`).
    let trace = ScopeTraceImage()
    var image: CGImage? {
        get { trace.image }
        set { trace.image = newValue }
    }

    /// Set by the owner when the scope is shown. Weak — the renderer outlives nothing here.
    weak var renderer: MetalVideoRenderer?

    /// Source YCbCr matrix code (CICP), for the header label ONLY — the luma MATH reads the same
    /// code off the renderer (computeWaveformGPU), so label and weighting stay in lock-step. Written
    /// ONLY by `ScopeColorFeed`, from that same renderer code. nil/2/unknown → 709.
    @Published var sourceMatrixCode: Int?

    /// Source transfer-function code (CICP) — drives the AUTO vertical-scale ruler (16=PQ, 18=HLG,
    /// else SDR), INDEPENDENTLY of the matrix/primaries. Written by `ScopeColorFeed` the same way as
    /// sourceMatrixCode; the graticule is the only consumer (the TRACE is unaffected). nil/2 → SDR.
    @Published var sourceTransferCode: Int?
    /// A still's caveat for the header, or nil. Written only by `ScopeColorFeed`.
    @Published var headerNote: String?
    /// False with nothing connected or open, when the header reads "no source". Written only by `ScopeColorFeed`.
    @Published var sourcePresent = false

    // Column buckets (histogram width) — tracks the rendered slot width, clamped, so a wider
    // scope computes more horizontal detail instead of upscaling a fixed buffer.
    private var columns = 512
    private let minColumns = 256
    private let maxColumns = 1024

    /// Histogram precision: TRUE 10-bit (1024 luma bins), read straight off the rgb10a2
    /// offscreen by waveformKernel. buildTraceImage maps 1024 → `plotRows` (the plot's device-pixel height). The histogram is scopeW*1024*4 ≈ 1–4MB — tiny (no full-frame readback).
    private let gpuLumaBins = 1024

    /// Track the scope's rendered slot width so the per-column histogram resolution
    /// scales with display width (wider scope -> finer detail, no upscaling smear).
    func setDisplayWidth(_ width: CGFloat) {
        let w = scopeBucketWidth(width, min: minColumns, max: maxColumns)
        if w != columns { columns = w; requestSample() }
    }

    /// The trace image's height: the plot's height in device pixels (`scopePlotRows`), so the view draws it 1:1. Set by
    /// the view on appear and whenever the panel's height or the display scale changes; a change re-samples at once, so
    /// a paused frame is rebuilt at the new height instead of being stretched.
    private var plotRows = scopeInitialPlotRows

    func setPlotHeight(panelHeight: CGFloat, scale: CGFloat) {
        let rows = scopePlotRows(panelHeight: panelHeight, scale: scale)
        if rows != plotRows { plotRows = rows; requestSample() }
    }

    // Render-coupled sampling state (all touched only on main). `active` = this scope is
    // visible and should sample. `sampling` = a compute cycle is in flight (the one-in-
    // flight gate). `pendingSample` = a frame rendered while sampling — coalesce and
    // re-sample the LATEST frame once the in-flight cycle publishes (so the final frame of
    // a burst / a paused frame is never missed).
    private var active = false
    private var sampling = false
    private var pendingSample = false
    /// One-shot publish suppressor: set by clear() on a source teardown so a GPU sample already in
    /// flight can't republish the old trace after the panel is blanked. Reset when a genuinely new
    /// sample cycle begins (startSample), so a new source's frames draw normally.
    private var cleared = false

    /// Live pref-coupling: re-sample the current frame when a scope-display preference
    /// changes (intensity/gain/trace color/scale…) so a paused colorist sees the trace
    /// respond without needing a render. All scope prefs are @AppStorage, which does NOT
    /// drive Preferences.objectWillChange — so we observe UserDefaults.didChangeNotification
    /// (posted AFTER the write, so the re-sample reads the NEW value). Coalesced by the
    /// existing gate; no separate throttle. Active only while the scope is visible.
    ///
    /// ⚠️ THE NOTIFICATION SAYS "SOME DEFAULT CHANGED", NOT WHICH, AND IT IS PROCESS-WIDE. Every window's
    /// scopes hear every write: a window frame autosaved, a recent file noted, another window's file
    /// opened. Re-sampling on each one made every paused window recompute and republish its scopes
    /// on every other window's open — ~5 times per open per window, so the Nth window's open cost
    /// ~5N computes per scope (BUGS.md, 2026-10-27, "scope publishes grow with each file opened").
    /// So the observer re-samples only when something the last sample was built from has changed
    /// (`sampleInputs`), or when there is no trace to keep.
    private var prefsObserver: AnyCancellable?

    /// Everything a sample is built from apart from the frame itself: the preferences
    /// `startSample` snapshots, the histogram width, and the renderer's picture matrix (the
    /// kernel's Kr/Kb). A new frame arrives through `frameRendered`, not here.
    private var sampleInputs: [AnyHashable] {
        [Preferences.shared.waveformIntensity, Preferences.shared.globalScopeIntensity,
         Preferences.shared.waveformTraceColorHex, columns, plotRows, renderer?.pictureMatrixCode]
    }
    /// `sampleInputs` as of the last sample issued.
    private var sampledWith: [AnyHashable]?

    /// Process EVERY source row (full-res). Cheap on the GPU (the kernel is the fast part)
    /// and yields a denser, more accurate trace, especially for thin features (fine text,
    /// single-pixel edges).
    private let gpuRowStride = 1

    /// Mark the scope visible and sample the current offscreen frame once (covers opening
    /// the tray while paused — the offscreen already holds the current frame). Sampling is
    /// otherwise driven by the renderer's per-frame callback (frameRendered) plus a
    /// preference-change re-sample (below), not a timer.
    func start() {
        active = true
        if prefsObserver == nil {
            prefsObserver = NotificationCenter.default
                .publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)   // deliver on main; value is already written
                .sink { [weak self] _ in self?.defaultsChanged() }
        }
        requestSample()
    }

    /// A default changed somewhere in the process: re-sample only if it was one of ours (see `prefsObserver`).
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

    /// Render-coupled trigger: called by MetalVideoRenderer on the CVDisplayLink render
    /// thread right after a new frame is written to the offscreen. Hops to main so the gate
    /// + Preferences reads stay on main; the GPU compute self-commits on its own command
    /// buffer, so this never blocks the render path.
    func frameRendered() {
        DispatchQueue.main.async { [weak self] in self?.requestSample() }
    }

    /// Main-thread entry to the one-in-flight gate. If a cycle is already running, remember
    /// to re-sample when it finishes (coalescing bursts to the latest frame); otherwise
    /// start a cycle now.
    private func requestSample() {
        guard active, renderer != nil else { return }
        if sampling { pendingSample = true; return }
        startSample()
    }

    private func startSample() {
        // The gate is claimed here (main); released on the completion's main hop below.
        guard let renderer else { return }
        sampling = true
        pendingSample = false
        cleared = false   // a real new cycle — allow its publish (supersedes any prior blank request)

        // Snapshot the effective gain on the main thread (Preferences read here):
        // valueScopeBaseGain × this scope's intensity × the global master.
        let gain = valueScopeBaseGain
            * Float(Preferences.shared.waveformIntensity)
            * Float(Preferences.shared.globalScopeIntensity)
        // Trace hue (snapshot on main); brightness stays the intensity's job.
        let color = ScopeColorCodec.rgb(fromHex: Preferences.shared.waveformTraceColorHex)

        // waveformKernel bins the histogram over the GPU-resident offscreen texture; only the
        // small histogram (≤4MB) is read back — no full-frame copy. The trace-build runs right
        // here on the GPU completion thread (a fast -O ScopeTrace call), then hops to main to
        // publish.
        let scopeW = columns
        let rows = plotRows      // snapshot on main, like the gain
        let bins = gpuLumaBins   // true 10-bit histogram, full source resolution
        let issued = renderer.computeWaveformGPU(scopeW: scopeW, bins: bins, rowStride: gpuRowStride) { [weak self] hist, sw, b in
            guard let self else { return }
            let img = self.buildTraceImage(histogram: hist, scopeW: sw, bins: b, displayRows: rows, gain: gain, color: color)
            DispatchQueue.main.async {
                if self.active, !self.cleared, let img { self.image = img }
                #if DEBUG
                if self.active, !self.cleared, let img { ScopePerf.published("wf", img) }
                #endif
                self.finishSample()
            }
        }
        // If no compute was issued (no frame yet / setup failed), the completion will never
        // fire — release the gate so the next request can try again.
        if !issued { sampling = false } else { sampledWith = sampleInputs }
        #if DEBUG
        if issued { ScopePerf.count("compute.wf") }
        #endif
    }

    /// Release the one-in-flight gate (main) and, if a frame arrived while this cycle was
    /// running, immediately sample the latest offscreen frame — so the final frame of a
    /// burst (or a paused frame) is never left unsampled.
    private func finishSample() {
        sampling = false
        if pendingSample { startSample() }
    }

    /// Turn a luma histogram (layout [row*scopeW + bucket], row = luma-max at top) into
    /// the green-on-black trace CGImage. Shared UNCHANGED by both the CPU and GPU paths —
    /// only the histogram's SOURCE differs (CPU bin loop vs waveformKernel). This is the
    /// small CPU pass (operates on the ~1MB histogram, not the frame).
    /// BGRA-agnostic RGBA output; row stride = scopeW*4.
    private func buildTraceImage(histogram accum: [UInt32], scopeW: Int, bins: Int, displayRows: Int, gain: Float,
                                 color: (r: Float, g: Float, b: Float)) -> CGImage? {
        guard scopeW > 0, bins > 0, displayRows > 0, accum.count >= scopeW * bins else { return nil }
        // Trace-image height = the plot's device-pixel height (`plotRows`), so it is drawn 1:1. It may be more rows than
        // bins on a tall plot: `ScopeTrace.displayRows` gives every row a window of at least two bins.

        // Numeric build (rows: the mean of each window's non-empty bins → brightness against the column's fair share →
        // curve LUT → RGBA fill) is in ScopeTrace, compiled -O even in Debug so it's fast during development (it's
        // ~100× slower under -Onone). docs/BUGS.md, "scope combing" and "scope flicker" (2026-12-11).
        let pixels = ScopeTrace.waveformPixels(histogram: accum, scopeW: scopeW, bins: bins,
                                               displayRows: displayRows, gain: gain,
                                               colorR: color.r, colorG: color.g, colorB: color.b)

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: scopeW, height: displayRows,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: scopeW * 4,
                       space: cs, bitmapInfo: bitmapInfo, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Floating waveform panel. Fixed size for v1. Shows the trace image plus a subtle
/// 8-bit code-level graticule.
struct WaveformScopeView: View {
    @ObservedObject var model: WaveformScopeModel
    /// When shown in a tray slot, the slot's selection binding — makes the header label a picker.
    var slotSelection: Binding<ScopeKind>? = nil
    // Same key as Preferences.scopeScale — @AppStorage here for live graticule updates.
    @AppStorage("scopeScale") private var scopeScale: ScopeScale = .bit10
    // Same key as Preferences.graticuleBrightness — @AppStorage here for live graticule updates, like scopeScale.
    @AppStorage(Preferences.graticuleBrightnessKey) private var graticuleBrightness = Preferences.defaultGraticuleBrightness
    // Transfer-aware ruler override, SHARED with parade (one key). Default .auto follows the source.
    @AppStorage("manifold.scope.verticalScale") private var verticalScale: ScopeVerticalScale = .auto
    /// The pixel grid the graticule lines are aligned to (0.9.5).
    @Environment(\.displayScale) private var displayScale

    // ── This scope's two user reference lines ───────────────────────────────────────────────
    //
    // Four scalar keys on the `outerTicks` precedent: dotted names, declared here in the view,
    // nothing in Preferences, no JSON store — two lines is not a collection. The `manifold.waveform.`
    // prefix is what keeps them SEPARATE from the parade's identically-shaped set; the two scopes
    // share the drawing code and share nothing else. Off by default, like every graticule extra.
    //
    // ⚠️ THE POSITION IS A NORMALIZED HEIGHT (0 = bottom of the plot, 1 = top), NOT A NIT OR A CODE
    // VALUE. 8-bit, 10-bit and IRE are three spellings of one normalized value, so a line stored
    // this way does not move when the ruler changes — only `userLineLabels`' reading of it does.
    @AppStorage("manifold.waveform.line1.enabled")  private var line1On = false
    @AppStorage("manifold.waveform.line1.position") private var line1Position = 0.50
    @AppStorage("manifold.waveform.line2.enabled")  private var line2On = false
    @AppStorage("manifold.waveform.line2.position") private var line2Position = 0.75

    /// The enabled lines' positions, in draw order. The ONE value handed to both `scopePlotGutters`
    /// and `drawActiveValueGraticule`: they must agree, or the gutter is sized for labels the draw
    /// never renders — or, worse, not sized for ones it does.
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

    /// Label-column insets for the active ruler — the trace starts past them so the value labels
    /// stay on clean background instead of on top of a bright trace.
    private var gutters: ScopePlotGutters {
        scopePlotGutters(active: activeScale, sdrScale: scopeScale, userLines: userLines)
    }

    var body: some View {
#if DEBUG
        let _ = ScopePerf.count("body.WaveformScopeView")
#endif
        GeometryReader { geo in
            VStack(spacing: 0) {
                // Header strip: name (left) + intensity slider (right). Own band.
                HStack(spacing: 4) {
                    // Luma is weighted by the SOURCE matrix (colorMatrixCode) — surface it so a
                    // 2020-weighted trace can't silently read as 709. Same code that drives the math.
                    // The transfer-aware suffix annotates the ruler (SDR code / PQ nits / HLG %·nits).
                    ScopeSlotHeader(name: "WAVEFORM",
                                    suffix: valueScopeHeaderSuffix(lead: "luma \(ycbcrMatrixLabel(model.sourceMatrixCode))",
                                                                   active: activeScale, sdrScale: scopeScale,
                                                                   forced: verticalScale != .auto, note: model.headerNote, sourcePresent: model.sourcePresent),
                                    selection: slotSelection)
                    ScopeValueAxisGear(line1On: $line1On, line1Position: $line1Position,
                                       line2On: $line2On, line2Position: $line2Position,
                                       active: activeScale, sdrScale: scopeScale, scopeName: "Waveform")
                    Spacer(minLength: 4)
                    Image(systemName: "sun.max")
                        .font(.system(size: 8))
                        .foregroundStyle(.white.opacity(0.4))
                        .accessibilityHidden(true)
                    Slider(value: Preferences.shared.waveformIntensityBinding,
                           in: Preferences.scopeIntensityRange)
                        .controlSize(.mini)
                        .frame(width: 70)
                        .accessibilityLabel("Waveform Intensity")
                    ColorPicker("", selection: Preferences.shared.waveformTraceColorBinding)
                        .labelsHidden()
                        .controlSize(.mini)
                        .accessibilityLabel("Waveform Trace Color")
                    Button {
                        Preferences.shared.waveformTraceColorHex = Preferences.defaultWaveformTraceColorHex
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 9))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.5))
                    .help("Reset trace color")
                    .accessibilityLabel("Reset Waveform Trace Color")
                }
                .padding(.horizontal, 6)
                .frame(height: scopeHeaderHeight)

                // Scope area below the header: trace + graticule, vertically inset so
                // the top (max) and bottom (0) labels stay fully visible.
                ZStack {
                    Color.black
                    // Structure UNDER the trace, references and labels OVER it (ScopeGraticuleLayer).
                    graticule(.underTrace)
                        .padding(.vertical, scopePlotInset)
                    ScopeTraceLayer(trace: model.trace) { img in
                        // .none (nearest-neighbor): keeps the thin bright trace crisp
                        // against black. A smoothing filter (.low/.high) would blur the
                        // trace into the background and read softer — the wrong direction
                        // for a scope. The image is built at the plot's device-pixel height
                        // (`scopePlotRows`) and drawn at exactly that many pixels, so the
                        // filter never has to drop or repeat a row (`scopeTraceFrameHeight`).
                        Image(decorative: img, scale: 1.0)
                            .resizable()
                            .interpolation(.none)
                            .frame(height: scopeTraceFrameHeight(img, panelHeight: geo.size.height, scale: displayScale))
                            .padding(.vertical, scopePlotInset)
                            // Start the trace to the RIGHT of the label column (and left of the
                            // right-hand one, when a ruler uses it) so the labels stay readable.
                            .padding(.leading, gutters.leading)
                            .padding(.trailing, gutters.trailing)
                    }
                    graticule(.overTrace)
                        .padding(.vertical, scopePlotInset)
                }
                // Accessibility only: the plot is one image element. Its graticule Canvases and trace image say nothing alone,
                // and the header's readout already names the scale.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Waveform Plot")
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

    /// One layer of the graticule. The Canvas spans the FULL panel width (no leading padding): the
    /// lines are inset by the gutters, but the labels anchor to the panel edge so they land in the
    /// gutter. Keyed, so a new trace does not redraw it: see `KeyedCanvas`. The two layers share one
    /// key; each is its own view, so each keeps its own drawing.
    private func graticule(_ layer: ScopeGraticuleLayer) -> some View {
        let key = ValueGraticuleKey(active: activeScale, sdrScale: scopeScale, gutters: gutters, userLines: userLines,
                                    displayScale: displayScale, graticuleBrightness: graticuleBrightness)
        return KeyedCanvas(key: key) { ctx, size in
            drawActiveValueGraticule(ctx, size: size, active: key.active, sdrScale: key.sdrScale,
                                     gutters: key.gutters, userLines: key.userLines,
                                     layer: layer, displayScale: key.displayScale, brightness: key.graticuleBrightness)
        }
        .equatable()
    }
}

/// Two-tier value-axis graticule shared by waveform + parade: labeled MAJOR lines (brighter)
/// spanning the plot region + short unlabeled MINOR edge ticks (fainter). Positions come from
/// the selected scale, mapped value/rangeMax -> normalized height. Lines span the PLOT region
/// (inside `gutters`), never the label column — the labels sit in the gutter on clean background.
func drawValueGraticule(_ ctx: GraphicsContext, size: CGSize, scale: ScopeScale,
                        gutters: ScopePlotGutters, layer: ScopeGraticuleLayer, displayScale: CGFloat,
                        brightness: Double) {
    let maxV = scale.rangeMax
    guard maxV > 0 else { return }
    let x0 = gutters.leading
    let x1 = size.width - gutters.trailing
    let w = ScopeGraticuleStyle.lineWidth
    func y(_ v: Double) -> CGFloat {
        gridAligned(size.height * (1.0 - v / maxV), scale: displayScale, extent: size.height)
    }

    switch layer {
    case .underTrace:
        // Minor ticks: short marks at both plot edges (reduces clutter vs full-width lines).
        for v in scale.minors {
            let yy = y(v)
            var p = Path()
            p.move(to: CGPoint(x: x0, y: yy)); p.addLine(to: CGPoint(x: x0 + 6, y: yy))
            p.move(to: CGPoint(x: x1 - 6, y: yy)); p.addLine(to: CGPoint(x: x1, y: yy))
            ctx.stroke(p, with: .color(.white.opacity(ScopeGraticuleBrightness.line(ScopeGraticuleStyle.minorOpacity,
                                                                                    brightness))), lineWidth: w)
        }
        // Major lines: full plot width.
        for v in scale.majors {
            let yy = y(v)
            var p = Path()
            p.move(to: CGPoint(x: x0, y: yy)); p.addLine(to: CGPoint(x: x1, y: yy))
            ctx.stroke(p, with: .color(.white.opacity(ScopeGraticuleBrightness.line(ScopeGraticuleStyle.majorOpacity,
                                                                                    brightness))), lineWidth: w)
        }
    case .overTrace:
        // Value label in the LEFT gutter (standard scope convention — Resolve/broadcast
        // waveforms put the scale on the left). Plain integer, no thousands separator.
        for v in scale.majors {
            drawGraticuleLabel(ctx, size: size, y: y(v), text: String(Int(v)), trailing: false,
                               opacity: ScopeGraticuleBrightness.label(ScopeGraticuleStyle.labelOpacity, brightness),
                               backingOpacity: ScopeGraticuleStyle.labelBackingOpacity)
        }
    }
}

// MARK: - HDR (PQ / HLG) graticules — relabel the same code-value axis, trace unchanged

/// Draw a graticule value label in a dark pill at vertical position `y`, anchored to an edge.
/// `trailing == false` → LEFT edge (the primary scale, standard scope convention); true → right
/// edge (used only for a secondary ruler that must stay distinct from the left-side primary).
/// The vertical center is clamped so the full text box stays inside the plot (never clipped).
/// Labels anchor to the PANEL edge and therefore land inside the label gutter (see
/// ScopePlotGutters / scopeLabelGutter, which is sized from these same strings + this pill's
/// 4pt edge offset and 3pt padding) — clear of the trace, which starts past the gutter.
///
/// ── INTERNAL, NOT `private`, BECAUSE THE METERS DRAW THE SAME PILL ────────────────────────
///
/// ⚠️ THE FIVE NUMBERS IN HERE — 4 pt edge offset, 3 pt pad, corner radius 3, the ±1 plate bleed,
/// and the end-clamp — ARE THE PILL, and they were briefly hand-copied into AudioMeterScope.swift
/// so the meters' graticule could label its dBFS ruler. A comment saying "keep these in step"
/// does not keep five numbers in step; the same argument that made `graticuleEmphasisStyle` a
/// function rather than a fourth copy of three opacities applies verbatim here, so this is now one
/// implementation with two callers instead. `AudioMeterScopeView.graticule` is the second.
///
/// ⚠️ THE GUTTER IS THE WAVEFORM'S, NOT THIS FUNCTION'S. The paragraph above describes how the
/// value-axis scopes USE these labels, and the meters do not have a label gutter at all — their
/// labels sit directly ON the bars, which is why the backing pill is load-bearing there rather than
/// merely tidy. Nothing in this function assumes a gutter exists; do not add such an assumption.
///
/// `backingOpacity` (0.9.5): the pill's darkness. Its default is the meters' value, unchanged, so the meters' two calls
/// (which pass none) draw exactly as before; the scopes pass `ScopeGraticuleStyle.labelBackingOpacity`.
func drawGraticuleLabel(_ ctx: GraphicsContext, size: CGSize, y: CGFloat,
                        text: String, trailing: Bool, opacity: Double,
                        fontSize: CGFloat = graticuleLabelFontSize,
                        backingOpacity: Double = graticuleLabelBackingOpacity) {
    let resolved = ctx.resolve(
        Text(verbatim: text)
            .font(.system(size: fontSize, design: .monospaced))
            .foregroundColor(.white.opacity(opacity))
    )
    let ts = resolved.measure(in: CGSize(width: 200, height: 100))
    let halfH = ts.height / 2
    let ly = Swift.min(Swift.max(y, halfH), size.height - halfH)
    if trailing {
        let cx = size.width - 4
        let bg = CGRect(x: cx - ts.width - 3, y: ly - halfH - 1, width: ts.width + 6, height: ts.height + 2)
        ctx.fill(Path(roundedRect: bg, cornerRadius: 3), with: .color(.black.opacity(backingOpacity)))
        ctx.draw(resolved, at: CGPoint(x: cx, y: ly), anchor: .trailing)
    } else {
        let cx: CGFloat = 4
        let bg = CGRect(x: cx - 3, y: ly - halfH - 1, width: ts.width + 6, height: ts.height + 2)
        ctx.fill(Path(roundedRect: bg, cornerRadius: 3), with: .color(.black.opacity(backingOpacity)))
        ctx.draw(resolved, at: CGPoint(x: cx, y: ly), anchor: .leading)
    }
}

/// PQ (ST 2084) NITS graticule. The TRACE is unchanged 10-bit code values; this ONLY relabels
/// the ruler. Each nits level is placed at its ST2084 inverse-EOTF code height (non-linear /
/// perceptual). 203 nits (BT.2408 HDR diffuse/graphics white — the key HDR grading reference)
/// and 100 nits (SDR white) draw brighter/thicker so they stand out.
func drawPQGraticule(_ ctx: GraphicsContext, size: CGSize, gutters: ScopePlotGutters,
                     layer: ScopeGraticuleLayer, displayScale: CGFloat, brightness: Double) {
    let x0 = gutters.leading
    let x1 = size.width - gutters.trailing
    for level in pqNitsLevels {
        let norm = pqCodeNormalized(nits: level.nits)   // 0…1 == full-range code fraction == height
        let style = scopeGraticuleEmphasisStyle(level.emphasis)
        let y = gridAligned(size.height * (1.0 - norm), width: style.lineWidth, scale: displayScale,
                            extent: size.height)
        // The plain levels are structure; the 100- and 203-nit references are drawn over the trace.
        let lineLayer: ScopeGraticuleLayer = level.emphasis == .normal ? .underTrace : .overTrace
        if layer == lineLayer {
            var p = Path()
            p.move(to: CGPoint(x: x0, y: y)); p.addLine(to: CGPoint(x: x1, y: y))
            ctx.stroke(p, with: .color(.white.opacity(ScopeGraticuleBrightness.line(style.lineOpacity, brightness))),
                       lineWidth: style.lineWidth)
        }
        // Nits label in the LEFT gutter (standard scope convention); line spans the plot region.
        if layer == .overTrace {
            drawGraticuleLabel(ctx, size: size, y: y, text: level.label, trailing: false,
                               opacity: ScopeGraticuleBrightness.label(style.labelOpacity, brightness),
                               backingOpacity: ScopeGraticuleStyle.labelBackingOpacity)
        }
    }
}

/// HLG graticule. PRIMARY (dominant): HLG signal % (0–100%) at 0/25/50/75/100 — the signal axis
/// maps ~directly to the code range, so % ≈ code fraction. SECONDARY: nits assuming a nominal
/// 1000-nit peak display (via the HLG OOTF/EOTF), as a fainter reference. The dominant % labels
/// anchor LEFT (standard scope convention); the nits secondary anchors RIGHT so the two rulers
/// stay visually distinct and never collide. Trace unchanged — graticule only.
func drawHLGGraticule(_ ctx: GraphicsContext, size: CGSize, gutters: ScopePlotGutters,
                      layer: ScopeGraticuleLayer, displayScale: CGFloat, brightness: Double) {
    let x0 = gutters.leading
    let x1 = size.width - gutters.trailing
    let w = ScopeGraticuleStyle.lineWidth
    let backing = ScopeGraticuleStyle.labelBackingOpacity
    // PRIMARY — HLG signal %: plot-width lines, dominant labels in the LEFT gutter.
    for pct in hlgPercentLevels {
        let y = gridAligned(size.height * (1.0 - pct / 100.0), scale: displayScale, extent: size.height)
        switch layer {
        case .underTrace:
            var p = Path()
            p.move(to: CGPoint(x: x0, y: y)); p.addLine(to: CGPoint(x: x1, y: y))
            ctx.stroke(p, with: .color(.white.opacity(ScopeGraticuleBrightness.line(ScopeGraticuleStyle.majorOpacity,
                                                                                    brightness))), lineWidth: w)
        case .overTrace:
            drawGraticuleLabel(ctx, size: size, y: y, text: "\(Int(pct))%", trailing: false,
                               opacity: ScopeGraticuleBrightness.label(ScopeGraticuleStyle.labelOpacity, brightness),
                               backingOpacity: backing)
        }
    }
    // SECONDARY — nits @1000-nit peak: fainter short ticks at the plot edges, labels in the RIGHT
    // gutter (opposite the dominant % scale) so the practical nits reference reads clearly apart.
    for nits in hlgNitsLevels {
        let ep = hlgSignalForNits(nits)   // signal 0…1 == height fraction
        let y = gridAligned(size.height * (1.0 - ep), scale: displayScale, extent: size.height)
        switch layer {
        case .underTrace:
            var p = Path()
            p.move(to: CGPoint(x: x0, y: y)); p.addLine(to: CGPoint(x: x0 + 28, y: y))
            p.move(to: CGPoint(x: x1 - 28, y: y)); p.addLine(to: CGPoint(x: x1, y: y))
            ctx.stroke(p, with: .color(.cyan.opacity(ScopeGraticuleBrightness.line(ScopeGraticuleStyle.hlgNitsTickOpacity,
                                                                                   brightness))), lineWidth: w)
        case .overTrace:
            drawGraticuleLabel(ctx, size: size, y: y, text: "\(Int(nits))", trailing: true,
                               opacity: ScopeGraticuleBrightness.label(ScopeGraticuleStyle.hlgNitsLabelOpacity, brightness),
                               backingOpacity: backing)
        }
    }
}

/// One scope's published trace image, in an object of its own.
///
/// ⚠️ A NEW TRACE MUST RE-RENDER ONLY THE IMAGE. The image is published once per frame. While it was a
/// `@Published` field of the scope model, every publish re-ran the scope view's whole body — the header,
/// its slider, colour picker and gear menu, and the graticule — to swap one picture (docs/BUGS.md,
/// 2026-10-27). The model still owns the image (`model.image` reads and writes this), and the scope view
/// observes the model for everything else; only `ScopeTraceLayer` observes this.
final class ScopeTraceImage: ObservableObject {
    @Published var image: CGImage?
}

/// Draws `trace`'s image through `content`, and is the only view that re-renders when it changes.
/// `content` is the scope's own image modifiers, unchanged; nothing is drawn while there is no image.
struct ScopeTraceLayer<Content: View>: View {
    @ObservedObject var trace: ScopeTraceImage
    @ViewBuilder let content: (CGImage) -> Content

    var body: some View {
#if DEBUG
        let _ = ScopePerf.count("body.ScopeTraceLayer")
#endif
        if let img = trace.image { content(img) }
    }
}

/// A `Canvas` that redraws when `key` changes, or when its size does — NOT on every body pass of the view
/// that holds it. Used with `.equatable()`.
///
/// ⚠️ A SCOPE'S GRATICULE MUST NOT REDRAW BECAUSE SOMETHING ELSE IN ITS VIEW DID. A plain `Canvas` in a
/// scope view's body re-runs its drawing on every pass of that body, although nothing it draws has
/// changed. While the trace image was published through the scope view (once per frame), that made the
/// value-axis rulers (PQ and HLG label every line) the largest app-side cost on the main thread while
/// playing (docs/BUGS.md, 2026-10-27); the window's own passes (10 a second while playing) still reach it.
///
/// `key` must hold EVERY input `draw` reads apart from the size. An input left out of it is drawn stale
/// until some other input changes. The drawing itself is unchanged: same function, same inputs.
struct KeyedCanvas<Key: Equatable>: View, Equatable {
    let key: Key
    let draw: (inout GraphicsContext, CGSize) -> Void

    static func == (a: Self, b: Self) -> Bool { a.key == b.key }

    var body: some View {
        Canvas { ctx, size in draw(&ctx, size) }
    }
}

/// Everything `drawActiveValueGraticule` reads apart from the size: the `KeyedCanvas` key of the
/// waveform's and the parade's graticules (the parade's column separators read only `gutters`).
struct ValueGraticuleKey: Equatable {
    let active: ActiveVerticalScale
    let sdrScale: ScopeScale
    let gutters: ScopePlotGutters
    let userLines: [Double]
    /// The display's backing scale: the pixel grid the lines are aligned to (0.9.5). A window moved between a 1× and a
    /// 2× display must redraw, so it is part of the key.
    let displayScale: CGFloat
    /// Settings ▸ Scopes ▸ Graticule brightness (`ScopeGraticuleBrightness`). Changing it must redraw both layers.
    let graticuleBrightness: Double
}

/// Draw one LAYER of the active transfer-aware graticule onto a value-axis scope. Dispatches on the
/// RESOLVED ruler; SDR falls through to the code/IRE graticule. Shared by waveform + parade so both
/// annotate the same axis identically. Each scope calls this twice, once per layer: `.underTrace`
/// below its trace image, `.overTrace` above it (see `ScopeGraticuleLayer`).
func drawActiveValueGraticule(_ ctx: GraphicsContext, size: CGSize,
                              active: ActiveVerticalScale, sdrScale: ScopeScale,
                              gutters: ScopePlotGutters, userLines: [Double],
                              layer: ScopeGraticuleLayer, displayScale: CGFloat, brightness: Double) {
    switch active {
    case .sdr: drawValueGraticule(ctx, size: size, scale: sdrScale, gutters: gutters,
                                  layer: layer, displayScale: displayScale, brightness: brightness)
    case .pq:  drawPQGraticule(ctx, size: size, gutters: gutters, layer: layer, displayScale: displayScale,
                               brightness: brightness)
    case .hlg: drawHLGGraticule(ctx, size: size, gutters: gutters, layer: layer, displayScale: displayScale,
                                brightness: brightness)
    }
    // AFTER the ruler, and OVER the trace, so a user line reads on top of the structure it is
    // measured against — the same ordering decision the vectorscope's skintone axis records. Both
    // scopes reach this one call, so a line drawn here appears on both by construction; the
    // waveform's lines and the parade's differ only by the array that arrives here.
    if layer == .overTrace {
        drawUserLines(ctx, size: size, active: active, sdrScale: sdrScale,
                      gutters: gutters, positions: userLines, displayScale: displayScale)
    }
}

/// User-placed reference lines. `positions` are NORMALIZED HEIGHTS (0 = bottom of the plot, 1 = top)
/// and are already filtered to the enabled ones by the caller.
///
/// ⚠️ A NORMALIZED HEIGHT IS THE STORED QUANTITY, AND THAT IS WHY THIS FUNCTION NEEDS NO INVERSE TO
/// POSITION ANYTHING. The height IS the fraction of the plot, exactly as the trace's own 0–1 code
/// values are, so placement is one multiply on every ruler. The inverse is needed only for the
/// LABEL, which is `userLineLabels`' job. Storing nits instead would invert the situation: placement
/// would need a forward map per ruler, and the line would jump whenever the transfer changed.
///
/// Drawn at the `.key` tier — the weight the 203-nit BT.2408 line uses — via the scopes'
/// `scopeGraticuleEmphasisStyle`, because a user line is the same KIND of thing: a reference you put
/// there deliberately and read against, not background structure you look past. Over the trace.
///
/// NOT GRATICULE: line and labels ignore Settings ▸ Scopes ▸ Graticule brightness and draw at the `.key` values at every
/// slider position. They are the user's own marking (Robbie, 2026-11-16).
private func drawUserLines(_ ctx: GraphicsContext, size: CGSize,
                           active: ActiveVerticalScale, sdrScale: ScopeScale,
                           gutters: ScopePlotGutters, positions: [Double], displayScale: CGFloat) {
    guard !positions.isEmpty else { return }
    let x0 = gutters.leading
    let x1 = size.width - gutters.trailing
    let style = scopeGraticuleEmphasisStyle(.key)
    let backing = ScopeGraticuleStyle.labelBackingOpacity
    for pos in positions {
        let y = gridAligned(size.height * (1.0 - clampedUnit(pos)), width: style.lineWidth,
                            scale: displayScale, extent: size.height)
        var p = Path()
        p.move(to: CGPoint(x: x0, y: y)); p.addLine(to: CGPoint(x: x1, y: y))
        // The user's own marking, not graticule: Graticule brightness does not touch it (Robbie, 2026-11-16).
        ctx.stroke(p, with: .color(.white.opacity(style.lineOpacity)), lineWidth: style.lineWidth)
        let labelOpacity = style.labelOpacity
        // Both gutters were sized from these exact strings — see scopePlotGutters — so the labels
        // land on clean background rather than on the trace. The trailing one exists only under HLG,
        // whose ruler carries a second ladder on the right.
        let labels = userLineLabels(position: pos, active: active, sdrScale: sdrScale)
        drawGraticuleLabel(ctx, size: size, y: y, text: labels.leading,
                           trailing: false, opacity: labelOpacity, backingOpacity: backing)
        if let secondary = labels.trailing {
            drawGraticuleLabel(ctx, size: size, y: y, text: secondary,
                               trailing: true, opacity: labelOpacity, backingOpacity: backing)
        }
    }
}

// MARK: - Shared value-axis gear menu (waveform + parade)

/// What a commit attempt decided. Pure data, so `userLineCommitDecision` can be exercised directly
/// instead of only through a live text field.
enum UserLineCommitOutcome: Equatable {
    /// Nothing was typed, or what was typed means the height already stored. Write NOTHING.
    case unchanged
    /// The buffer was typed under a ruler that is no longer the active one. Write NOTHING.
    case discarded
    /// Unparseable, or outside the ruler's range. Write NOTHING.
    case rejected
    /// A genuinely new normalized height.
    case write(Double)
}

/// THE WHOLE COMMIT DECISION, WITH NO VIEW STATE IN IT — the fix for a bug that could only be
/// diagnosed by reading the preferences plist, because the logic was buried in a `View` where
/// nothing could reach it. Every guard below is here rather than in `UserLineRow.commit()` so it can
/// be tested against the exact sequences that broke it.
///
/// ── 1. IDEMPOTENT: `text != seeded` IS THE ONLY DEFINITION OF "THE USER TYPED SOMETHING" ──
///
/// ⚠️ THE OLD `abs(normalized - position) > 1e-9` GUARD CANNOT DO THIS JOB, AND ASSUMING IT COULD IS
/// THE BUG. That guard asks "is the parsed value different from what is stored", and a value parsed
/// back from a ROUNDED DISPLAY STRING is legitimately different — 378 code shows as "23" nits, and
/// "23" re-derives to 377.68 code. So merely focusing a field and leaving moved the line, every
/// time, with no typing at all. Comparing the BUFFER against WHAT IT WAS SEEDED WITH asks the right
/// question: a buffer nobody edited is byte-identical to its seed, whatever rounding produced it.
///
/// ── 2. THE BUFFER REMEMBERS ITS RULER, AND A STALE ONE IS DISCARDED ───────────────────────
///
/// ⚠️ A BUFFER TYPED UNDER ONE RULER MUST NEVER BE COMMITTED UNDER ANOTHER. The ruler radio rows and
/// these fields share a popover, so clicking a ruler BLURS a focused field — the blur and the ruler
/// change land in the same update and their order is SwiftUI's to choose, not ours. Interpreting the
/// buffer under whatever ruler happens to be current is how "378" typed as a code value becomes 378
/// PQ nits and stores 661 code (measured). Comparing the seeded ruler against the current one makes
/// the guard independent of that ordering.
///
/// DISCARD, NOT REINTERPRET — chosen over converting the entry through the ruler it was typed under.
/// Both are safe from the 661-code failure; the difference is what a half-typed value MEANS. The
/// user did not press Return; they clicked a different control, and treating that as "commit 378"
/// moves the line to a value they never confirmed, then relabels it into units they were not looking
/// at — so the field reads 661 and the line has jumped, from an action that was about the ruler. The
/// two failure modes are not symmetric: discarding costs a retype of something still on screen,
/// reinterpreting silently moves a reference line on a measurement instrument. Discarding is also
/// the behaviour the unfocused case already had, so focused and unfocused now agree.
func userLineCommitDecision(text: String, seeded: String,
                            seededActive: ActiveVerticalScale, seededSdrScale: ScopeScale,
                            active: ActiveVerticalScale, sdrScale: ScopeScale,
                            position: Double) -> UserLineCommitOutcome {
    // (1) Nobody typed anything. This is the guard that makes focus-and-leave a no-op.
    guard text != seeded else { return .unchanged }
    // (2) The ruler moved under the buffer.
    guard seededActive == active, seededSdrScale == sdrScale else { return .discarded }

    let trimmed = text.trimmingCharacters(in: .whitespaces)
    // Locale-aware first (a decimal-comma locale types "0,5"), then the plain parse as a fallback so
    // a "0.5" typed on such a system is still understood.
    let entered = (try? Double(trimmed, format: .number)) ?? Double(trimmed)
    let unit = userLineUnit(active: active, sdrScale: sdrScale)
    guard let v = entered, v.isFinite, v >= 0, v <= unit.upperBound else { return .rejected }

    let normalized = clampedUnit(userLineNormalized(fieldValue: v, active: active, sdrScale: sdrScale))
    // Still worth asking: a retype of the value already there must not cost every scope a GPU
    // re-sample. This is now a genuine no-op test, not a substitute for guard (1).
    guard abs(normalized - position) > 1e-9 else { return .unchanged }
    return .write(normalized)
}

/// One user line's row in the gear popover: a checkbox that draws it, and a field carrying its
/// value IN THE ACTIVE RULER'S UNITS.
///
/// ── WHY THIS IS A STRING BUFFER AND NOT `TextField(value:format:)` ────────────────────────
///
/// ⚠️ THE WRITE MUST HAPPEN ON SUBMIT AND ON BLUR, AND AT NO OTHER TIME. `position` is `@AppStorage`,
/// so every write reaches `UserDefaults` — and every scope model subscribes to
/// `UserDefaults.didChangeNotification` and re-samples the current frame on it (see
/// `WaveformScopeModel.start`). A binding that wrote per keystroke would fire a GPU compute pass per
/// scope per character: typing `203` would place the line at 2, then 20, then 203, with the trace
/// jumping under it twice on the way to the value that was meant. So the field edits a LOCAL STRING
/// and `commit()` is the only thing that ever assigns, called from `.onSubmit` and from focus
/// leaving. This is the one place this deliberately departs from `GuidesPanel`, whose fields write
/// straight through — free there, because guides are a SwiftUI overlay with no GPU behind them.
///
/// The field's own style still follows that panel: `.roundedBorder`, fixed narrow width, centred-ish
/// text, a caption unit beside it.
///
/// ── OUT-OF-RANGE ENTRIES ARE REJECTED, NOT CLAMPED ────────────────────────────────────────
///
/// ⚠️ A REJECTED ENTRY PUTS THE FIELD BACK AND WRITES NOTHING. Clamping would be worse than useless
/// on an instrument: type 2000 on a 10-bit ruler and a clamp gives you a line at 1023 labelled
/// "1023" — the app has quietly answered a different question and the only evidence is a number you
/// have already stopped looking at. The commonest way to land out of range is a UNIT error (typing
/// nits while the ruler is showing code), which is exactly the mistake a clamp hides and a snap-back
/// exposes. Reverting is visible, costs one retype, and never leaves a line somewhere unintended.
struct UserLineRow: View {
    let label: String
    @Binding var isOn: Bool
    /// ⚠️ NORMALIZED HEIGHT, 0…1 — never the number in the field. See `userLineFieldValue`.
    @Binding var position: Double
    let active: ActiveVerticalScale
    let sdrScale: ScopeScale

    /// What is being typed. Not the stored value, and deliberately allowed to disagree with it while
    /// a caret is in the field — that disagreement IS the deferred write.
    @State private var text = ""

    /// ⚠️ THE BUFFER AS IT WAS LAST SEEDED, AND THE RULER IT WAS SEEDED UNDER. Together these are
    /// what make a commit safe: `text != seeded` is the only thing that counts as "the user typed",
    /// and the two ruler fields let a commit tell that the axis moved beneath a half-typed value.
    /// Written ONLY by `seed(from:)`, so they cannot drift out of step with `text`.
    @State private var seeded = ""
    @State private var seededActive: ActiveVerticalScale = .sdr
    @State private var seededSdrScale: ScopeScale = .bit10

    @FocusState private var focused: Bool

    private var unit: UserLineUnit { userLineUnit(active: active, sdrScale: sdrScale) }
    private var displayed: Double { userLineFieldValue(position: position, active: active, sdrScale: sdrScale) }

    var body: some View {
        HStack(spacing: 6) {
            Toggle(label, isOn: $isOn)
                .font(.caption)
                .fixedSize()
            Spacer(minLength: 4)
            TextField("", text: $text)
                .frame(width: 60)
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .focused($focused)
                .onSubmit { commit() }
                .accessibilityLabel("\(label) Position")
            Text(unit.suffix)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .leading)
        }
        // NOT `.disabled(!isOn)`, which is what GuidesPanel does to its dependent controls. A
        // position is a property of the line whether or not the line is being drawn, and setting a
        // value before switching it on is a natural order; a safe-zone slider with the zones off has
        // no such reading. Deliberate divergence, not an oversight.
        .onAppear { reseed() }
        // Re-format when the STORED value changes under us — another window editing the same
        // @AppStorage key, or this row's own commit. Skipped while focused so it cannot overwrite
        // what is being typed.
        .onChange(of: displayed) { _, _ in if !focused { reseed() } }
        // ⚠️ A RULER CHANGE RESEEDS EVEN WHILE FOCUSED, AND THAT IS THE DISCARD. Switching 8-bit →
        // 10-bit → PQ relabels the field (378 → 378 → 23) while the line stays exactly where it is,
        // which is the whole normalized-storage argument made visible. Anything half-typed is
        // dropped rather than carried into units it was not meant for — see `userLineCommitDecision`.
        .onChange(of: active) { _, _ in reseed() }
        .onChange(of: sdrScale) { _, _ in reseed() }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
    }

    /// Stored value → field text. Integer rulers print plainly; PQ borrows `nitsLabel`, so the field
    /// spells a value the same way the drawn label does.
    private func format(_ v: Double) -> String {
        unit.allowsFractions ? nitsLabel(v) : String(Int(v.rounded()))
    }

    /// Fill the buffer from a normalized height under the CURRENT ruler, and record both, so a later
    /// commit can tell whether anything was typed and whether the axis has moved since.
    ///
    /// ⚠️ THE ONLY WRITER OF `text`, `seeded`, `seededActive` AND `seededSdrScale`. Setting `text`
    /// anywhere else would leave `seeded` stale, and a stale seed reads as "the user typed
    /// something" — which is the bug this replaced, wearing a different hat.
    private func seed(from height: Double) {
        let s = format(userLineFieldValue(position: height, active: active, sdrScale: sdrScale))
        text = s
        seeded = s
        seededActive = active
        seededSdrScale = sdrScale
    }

    /// Seed from what is actually stored. Takes `position` explicitly rather than reading it back
    /// after a write, because a `@Binding` over `@AppStorage` is not guaranteed to read back the new
    /// value within the same update.
    private func reseed() { seed(from: position) }

    /// The ONLY writer of `position`. Every decision lives in `userLineCommitDecision`; this applies
    /// the answer and nothing more.
    private func commit() {
        switch userLineCommitDecision(text: text, seeded: seeded,
                                      seededActive: seededActive, seededSdrScale: seededSdrScale,
                                      active: active, sdrScale: sdrScale, position: position) {
        case .unchanged, .discarded, .rejected:
            // Nothing stored moves. Put the buffer back to what IS stored, under the ruler now
            // showing — a rejected entry snaps back visibly, a discarded one re-reads in new units.
            reseed()
        case .write(let height):
            position = height
            // Seed from the height just written, not from `position`. Also re-formats, so a PQ nits
            // entry reads back as the nearest code actually kept.
            seed(from: height)
        }
    }
}

/// Gear menu for the value-axis scopes: the shared transfer-aware vertical scale (Auto / SDR / PQ /
/// HLG), and THAT scope's own two user reference lines. Placed in BOTH the waveform and parade
/// headers. Mirrors the vectorscope's gear-menu pattern; overlay-only — nothing here touches the
/// trace math.
///
/// ⚠️ THE TWO HALVES ARE STORED DIFFERENTLY BECAUSE THEY MEAN DIFFERENT THINGS. The vertical scale
/// is ONE @AppStorage key, read directly here: the two scopes annotate the same axis and must stay
/// in lock-step, so sharing the key IS the feature. The USER LINES are the opposite — per-scope and
/// independent, nothing linked — so they arrive as BINDINGS from the view that owns them. That keeps
/// the literal-key @AppStorage declarations in the views (the `outerTicks` precedent) while leaving
/// exactly one copy of this UI, and it is what makes "same feature, separate storage" enforceable:
/// there is no key in here for the two scopes to end up sharing by accident.
///
/// (Was `ScopeVerticalScaleMenu`, then `ScopeValueAxisMenu`. Renamed again with the popover
/// conversion: it is not a menu any more, and a name that says otherwise is how the next person
/// reaches for `Section` and wonders why it renders as a grey bar.)
struct ScopeValueAxisGear: View {
    @AppStorage("manifold.scope.verticalScale") private var verticalScale: ScopeVerticalScale = .auto

    @Binding var line1On: Bool
    @Binding var line1Position: Double
    @Binding var line2On: Bool
    @Binding var line2Position: Double

    /// The RESOLVED ruler and its SDR sub-scale, passed in rather than re-derived. The owning view
    /// already computes these for `gutters` and `drawActiveValueGraticule`, and the field must edit
    /// in the units the line is actually drawn against — deriving them a second time here is how the
    /// two would come to disagree. `active` cannot be computed from `verticalScale` alone anyway: on
    /// `.auto` it depends on the source's transfer code, which only the scope's model carries.
    let active: ActiveVerticalScale
    let sdrScale: ScopeScale
    /// The owning scope's name ("Waveform"), for the gear's accessibility label. Not drawn.
    let scopeName: String

    var body: some View {
        ScopeGear(title: "Vertical scale & reference markers",
                  help: "Vertical scale: Auto follows the source transfer (PQ→nits, HLG→%/nits, otherwise SDR); SDR reads in the unit set in Settings ▸ Scopes & Guides ▸ SDR scope scale. Force a ruler to annotate untagged media or A/B. Reference markers are this scope's own: type a value in the active ruler's units. Storage is a normalized height, so switching rulers re-labels a marker rather than moving it. The trace never changes.",
                  accessibilityName: "\(scopeName) Options") {
            ScopeGearSectionHeader("Vertical scale · transfer", isFirst: true)
            ForEach(ScopeVerticalScale.allCases) { s in
                ScopeGearRadioRow(label: s.label(sdrScale: sdrScale), selected: verticalScale == s) { verticalScale = s }
            }
            ScopeGearSectionHeader("Reference markers")
            UserLineRow(label: "Marker 1", isOn: $line1On, position: $line1Position,
                        active: active, sdrScale: sdrScale)
            UserLineRow(label: "Marker 2", isOn: $line2On, position: $line2Position,
                        active: active, sdrScale: sdrScale)
        }
    }
}
