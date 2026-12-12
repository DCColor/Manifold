import Foundation

/// Pure numeric scope trace-build: histogram (`[UInt32]`) → RGBA pixel buffer (`[UInt8]`).
///
/// This target is compiled with `-O` EVEN IN DEBUG (see Package.swift). The downsample /
/// max-scan / RGBA-fill loops here are ~100× slower under `-Onone` (a Debug-build artifact —
/// benchmarked ~100ms vs <1ms), which made the scopes lag during development. Compiling just
/// these hot loops optimized keeps the scopes fast in Debug while the rest of the app stays
/// `-Onone`/debuggable; Release is unaffected (already `-O`).
///
/// Deliberately no SwiftUI / CoreGraphics / model state — the callers wrap the returned RGBA
/// buffer in a CGImage. The loops use plain, readable Array subscripts (no unsafe pointers):
/// under `-O` the bounds checks are elided and the loops vectorize, so raw pointers add
/// nothing but complexity.
public enum ScopeTrace {

    // Brightness-curve constants (moved here from the App scope code). gamma > 1 pushes low
    // counts toward black so sparse areas stay dark and dense bins build to full white — a
    // Resolve-style readable trace. floor clamps pure haze to black.
    static let gamma: Float = 1.25
    static let floor: Float = 0.008

    // MARK: - Value-scope brightness: a fixed reference, not the frame's densest bin

    /// ⚠️ A PIXEL'S BRIGHTNESS DEPENDS ON ITS OWN BIN AND NOTHING ELSE IN THE FRAME (docs/BUGS.md, "scope flicker",
    /// 2026-12-11). Until then the waveform, parade and YRGB divided every bin by the frame's single densest bin. A flat
    /// area's count moving with grain, or a flat level straddling two bins, rescaled the whole trace: measured, rows
    /// whose data never changed swung 2.53× in brightness when only a 200-row strip changed. Now each bin is divided by
    /// its COLUMN'S FAIR SHARE: the column's sample count (every pixel of the column's source pixels lands in exactly one
    /// bin, so this is geometry, not content) over the bin count. `relative` 1.0 means "this bin holds 1/bins of its
    /// column"; a flat field is `bins`. The same data then gives the same pixels in every frame.

    /// `relative` (a bin's count over its column's fair share) × `gain` → 0–255, through the 1.25 gamma and the haze
    /// floor. `gain` is the effective gain (the scope's base gain × its intensity × the global master). The curve is
    /// tabulated at `curveSteps` + 1 points and this function reads the same table the builds do, so tests can rebuild
    /// a build's bytes exactly; the step is 1/4096 of full white, far below one output level.
    @inline(__always)
    public static func brightness(relative: Float, gain: Float) -> UInt8 {
        let v = relative * gain
        guard v > 0 else { return 0 }
        return curveLUT[v >= 1 ? curveSteps : Int(v * Float(curveSteps) + 0.5)]
    }

    public static let curveSteps = 4096
    static let curveLUT: [UInt8] = (0...curveSteps).map { i in
        var b = powf(Float(i) / Float(curveSteps), gamma)
        if b < floor { b = 0 }
        return UInt8(min(255.0, b * 255.0))
    }

    /// Each column's sample count: the sum of its `bins` histogram rows (layout `[row*width + x]`). The kernel counts
    /// every source pixel of a column bucket once, clamped into the end bins, so this is the bucket's pixel count; a
    /// bucket of eight source columns and one of seven are each measured against their own total.
    public static func columnTotals(_ acc: [UInt32], width: Int, bins: Int) -> [UInt64] {
        var t = [UInt64](repeating: 0, count: max(0, width))
        guard width > 0, bins > 0, acc.count >= width * bins else { return t }
        for row in 0..<bins {
            let base = row * width
            for x in 0..<width { t[x] &+= UInt64(acc[base + x]) }
        }
        return t
    }

    /// Per column, the factor that turns a display-row count into a curve index: (bins / total) × gain × curveSteps.
    /// 0 for a column with no samples. Brightness is then `curveLUT[min(steps, Int(count × factor + 0.5))]`, which is
    /// `brightness(relative: count × bins / total, gain:)` up to float rounding of the product order (tests use this).
    public static func curveFactors(totals: [UInt64], bins: Int, gain: Float) -> [Float] {
        totals.map { $0 > 0 ? Float(bins) / Float($0) * gain * Float(curveSteps) : 0 }
    }

    /// One display-row count → 0–255, with its column's `curveFactors` entry. The builds' per-pixel step; public so the
    /// tests rebuild a build's bytes exactly.
    @inline(__always)
    public static func curveByte(_ count: UInt32, _ factor: Float) -> UInt8 {
        guard count > 0, factor > 0 else { return 0 }
        let idx = Float(count) * factor + 0.5
        return curveLUT[idx >= Float(curveSteps) ? curveSteps : Int(idx)]
    }

    // MARK: - Display rows (presentation only; the histogram is never changed)

    /// The histogram rows (bins, top = row 0) that display row `d` of `displayRows` is built from: `lo..<hi`, always at
    /// least `minimumRowWindow` bins wide.
    ///
    /// ⚠️ WHY AT LEAST TWO BINS, AND WHY THE ROW IS A MEAN AND NOT A SUM (docs/BUGS.md, "scope combing", 2026-12-11).
    /// The kernels bin the renderer's range-expanded picture on a 1024-bin grid. A 10-bit video-range source has 877
    /// codes (64–940), which land 1.168 bins apart, so 148 bins (about every 7th) can never be hit: they are not lost
    /// data, there is simply no code there. Summed in pairs to 512 rows, every pair holding one of them got half the
    /// count and read as a dark line every 3–4 rows, and nearest-neighbor scaling to the plot aliased that into bands
    /// whose spacing followed the tray height. A window of at least two bins always holds a populated bin at that step,
    /// and the mean of the NON-EMPTY bins in it does not care how many unreachable bins sit beside them. A real gap
    /// wider than the window (an 8-bit source's 220 codes, 4.67 bins apart) still leaves rows empty, as it should.
    ///
    /// Windows partition the bins when `displayRows ≤ bins / 2`. Taller images (a tall tray, a 2× display) give rows
    /// narrower than two bins; those are widened toward the bin nearest the row's center, so neighboring rows share
    /// bins rather than any row falling between codes.
    public static let minimumRowWindow = 2

    public static func rowWindow(_ d: Int, displayRows: Int, bins: Int) -> Range<Int> {
        guard displayRows > 0, bins > 0 else { return 0..<0 }
        let lo = (d * bins) / displayRows
        let hi = max(lo + 1, ((d + 1) * bins) / displayRows)
        let want = min(minimumRowWindow, bins)
        if hi - lo >= want { return lo..<min(hi, bins) }
        // Too narrow: `want` bins around the row's center, kept inside the histogram.
        let center = (Double(d) + 0.5) * Double(bins) / Double(displayRows)
        var start = Int((center - Double(want) / 2).rounded())
        start = min(max(0, start), bins - want)
        return start..<(start + want)
    }

    /// `bins` histogram rows of `width` columns (layout `[row*width + x]`) → `displayRows` rows: each display row is the
    /// MEAN OF THE NON-EMPTY BINS in its window (`rowWindow`), rounded to the nearest count; 0 only where every bin in
    /// the window is empty. A non-empty window never rounds to 0 (the mean of counts ≥ 1 is ≥ 1). Presentation only:
    /// which bin a pixel was counted in is the kernel's, and is not touched here.
    public static func displayRows(_ acc: [UInt32], width: Int, bins: Int, displayRows rows: Int) -> [UInt32] {
        var d = [UInt32](repeating: 0, count: width * rows)
        guard width > 0, bins > 0, rows > 0, acc.count >= width * bins else { return d }
        var sum = [UInt64](repeating: 0, count: width)
        var n = [UInt32](repeating: 0, count: width)
        for row in 0..<rows {
            for x in 0..<width { sum[x] = 0; n[x] = 0 }
            for srow in rowWindow(row, displayRows: rows, bins: bins) {
                let sBase = srow * width
                for x in 0..<width {
                    let c = acc[sBase + x]
                    if c != 0 { sum[x] &+= UInt64(c); n[x] &+= 1 }
                }
            }
            let dBase = row * width
            for x in 0..<width where n[x] != 0 {
                d[dBase + x] = UInt32((sum[x] + UInt64(n[x] / 2)) / UInt64(n[x]))
            }
        }
        return d
    }

    /// Luma waveform. `accum` layout `[row*scopeW + bucket]` (luma-max at row 0). Builds `displayRows` rows from the
    /// `bins` histogram rows (`displayRows(_:)`: mean of the non-empty bins in each row's window), takes each against
    /// its column's fair share (`brightness(relative:gain:)`, no per-frame max), then fills an RGBA buffer of
    /// `scopeW × displayRows` tinted by the trace color. `displayRows` is the plot's height in device pixels (the image
    /// is drawn 1:1), and may be more or fewer than `bins`.
    public static func waveformPixels(histogram accum: [UInt32], scopeW: Int, bins: Int,
                                      displayRows: Int, gain: Float,
                                      colorR: Float, colorG: Float, colorB: Float) -> [UInt8] {
        let dispCount = scopeW * displayRows
        let display = Self.displayRows(accum, width: scopeW, bins: bins, displayRows: displayRows)
        let factor = curveFactors(totals: columnTotals(accum, width: scopeW, bins: bins), bins: bins, gain: gain)

        var pixels = [UInt8](repeating: 0, count: dispCount * 4)
        for i in 0..<dispCount {
            let fv = Float(curveByte(display[i], factor[i % scopeW]))
            let o = i * 4
            let r = UInt8(min(255, fv * colorR))
            let g = UInt8(min(255, fv * colorG))
            let b = UInt8(min(255, fv * colorB))
            pixels[o + 0] = r
            pixels[o + 1] = g
            pixels[o + 2] = b
            pixels[o + 3] = coverage(r, g, b)
        }
        return pixels
    }

    /// The trace's ALPHA: its brightest channel (0.9.5, docs/SCOPES_095_PLAN.md §2.4 A).
    ///
    /// ⚠️ THE RGB BYTES ARE UNCHANGED; ONLY ALPHA MOVED. Until 0.9.5 every trace pixel was opaque (α 255), black
    /// included, so the graticule could only be drawn OVER the trace, where it washed into it. With α = the brightest
    /// channel, an empty area is transparent and a structure line drawn UNDER the trace shows there, while signal
    /// covers it. The image is premultiplied (`premultipliedLast`), and every channel is ≤ this alpha, so it stays a
    /// valid premultiplied image; composited over black it is exactly the old picture.
    @inline(__always)
    static func coverage(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt8 {
        max(r, max(g, b))
    }

    /// One mono-parade pixel: brightness `v` tinted by the mono color, alpha = its brightest channel.
    @inline(__always)
    private static func writeMono(_ pixels: inout [UInt8], _ o: Int, _ v: Float,
                                  _ monoR: Float, _ monoG: Float, _ monoB: Float) {
        let r = UInt8(min(255, v * monoR)), g = UInt8(min(255, v * monoG)), b = UInt8(min(255, v * monoB))
        pixels[o + 0] = r; pixels[o + 1] = g; pixels[o + 2] = b; pixels[o + 3] = coverage(r, g, b)
    }

    /// RGB parade. Three per-channel histograms (each `colW*bins`, layout `[row*colW+bucket]`)
    /// composited into one RGBA buffer of `3*colW × displayRows`: column 0 = R, 1 = G, 2 = B.
    /// Each bin is taken against its column's fair share, as in the waveform; every channel's column holds the same
    /// pixels, so the three channels stay directly comparable (this replaced the shared per-frame max, 2026-12-11).
    /// `mono` paints all three columns in one hue (brightness still per-channel); otherwise red/green/blue.
    public static func paradePixels(r accR: [UInt32], g accG: [UInt32], b accB: [UInt32],
                                    colW: Int, bins: Int, displayRows: Int, gain: Float,
                                    mono: Bool, monoR: Float, monoG: Float, monoB: Float) -> [UInt8] {
        // Same row building as the waveform (`displayRows(_:)`), per channel.
        func mapDown(_ acc: [UInt32]) -> [UInt32] {
            Self.displayRows(acc, width: colW, bins: bins, displayRows: displayRows)
        }
        let dR = mapDown(accR), dG = mapDown(accG), dB = mapDown(accB)
        let fR = curveFactors(totals: columnTotals(accR, width: colW, bins: bins), bins: bins, gain: gain)
        let fG = curveFactors(totals: columnTotals(accG, width: colW, bins: bins), bins: bins, gain: gain)
        let fB = curveFactors(totals: columnTotals(accB, width: colW, bins: bins), bins: bins, gain: gain)

        let totalW = colW * 3
        var pixels = [UInt8](repeating: 0, count: totalW * displayRows * 4)
        for row in 0..<displayRows {
            let rowOut = row * totalW
            let rowBase = row * colW
            for bx in 0..<colW {
                let idx = rowBase + bx
                let vR = Float(curveByte(dR[idx], fR[bx]))
                let vG = Float(curveByte(dG[idx], fG[bx]))
                let vB = Float(curveByte(dB[idx], fB[bx]))
                let oR = (rowOut + (0 * colW + bx)) * 4   // R column (left)
                let oG = (rowOut + (1 * colW + bx)) * 4   // G column (mid)
                let oB = (rowOut + (2 * colW + bx)) * 4   // B column (right)
                // Alpha = the brightest channel (see `coverage`); RGB as before.
                if mono {
                    writeMono(&pixels, oR, vR, monoR, monoG, monoB)
                    writeMono(&pixels, oG, vG, monoR, monoG, monoB)
                    writeMono(&pixels, oB, vB, monoR, monoG, monoB)
                } else {
                    pixels[oR + 0] = UInt8(vR); pixels[oR + 1] = 0; pixels[oR + 2] = 0; pixels[oR + 3] = UInt8(vR)
                    pixels[oG + 0] = 0; pixels[oG + 1] = UInt8(vG); pixels[oG + 2] = 0; pixels[oG + 3] = UInt8(vG)
                    pixels[oB + 0] = 0; pixels[oB + 1] = 0; pixels[oB + 2] = UInt8(vB); pixels[oB + 3] = UInt8(vB)
                }
            }
        }
        return pixels
    }

    /// YRGB parade (0.9.5, docs/SCOPES_095_PLAN.md part 1): four columns Y | R | G | B, each `colW` wide, in one RGBA
    /// buffer of `4*colW × displayRows`.
    ///
    /// ⚠️ BUILT BY CALLING `waveformPixels` AND `paradePixels`, NOT BY COPYING THEM, AND THAT IS THE IDENTITY. Column 0 is
    /// byte-for-byte the Y waveform's image at `scopeW = colW`, and columns 1–3 the RGB parade's at the same `colW`
    /// (ScopeComputeTests). Since 2026-12-11 no column's brightness depends on any other bin (each is taken against its
    /// own column's fair share), so a bright Y never dims the channels, and a dense channel never dims Y. `y` is the waveform kernel's
    /// histogram (`[row*colW + bucket]`); `r`, `g`, `b` the parade kernel's three regions.
    ///
    /// Color: by default R, G and B are pure red, green and blue and the Y trace takes `yColor` (each 0…1). With `mono`
    /// (the RGB Parade's own monochrome setting, which YRGB follows), ALL FOUR columns take the mono color: R, G, B are
    /// the parade's mono image and Y is the waveform's image in that color, so a monochrome YRGB is one hue throughout,
    /// as a monochrome parade is. Brightness and normalization are unchanged by `mono`.
    public static func yrgbPixels(y accY: [UInt32], r accR: [UInt32], g accG: [UInt32], b accB: [UInt32],
                                  colW: Int, bins: Int, displayRows: Int, gain: Float,
                                  yColorR: Float, yColorG: Float, yColorB: Float,
                                  mono: Bool = false, monoR: Float = 1, monoG: Float = 1, monoB: Float = 1) -> [UInt8] {
        let yPix = waveformPixels(histogram: accY, scopeW: colW, bins: bins, displayRows: displayRows, gain: gain,
                                  colorR: mono ? monoR : yColorR, colorG: mono ? monoG : yColorG,
                                  colorB: mono ? monoB : yColorB)
        let rgbPix = paradePixels(r: accR, g: accG, b: accB, colW: colW, bins: bins, displayRows: displayRows,
                                  gain: gain, mono: mono, monoR: monoR, monoG: monoG, monoB: monoB)
        let yRow = colW * 4, rgbRow = colW * 3 * 4, outRow = colW * 4 * 4
        guard colW > 0, displayRows > 0, yPix.count >= yRow * displayRows,
              rgbPix.count >= rgbRow * displayRows else { return [] }
        var pixels = [UInt8](repeating: 0, count: outRow * displayRows)
        for row in 0..<displayRows {
            // Row copies only: no pixel is recomputed here.
            let o = row * outRow
            pixels.replaceSubrange(o..<(o + yRow), with: yPix[(row * yRow)..<((row + 1) * yRow)])
            pixels.replaceSubrange((o + yRow)..<(o + outRow), with: rgbPix[(row * rgbRow)..<((row + 1) * rgbRow)])
        }
        return pixels
    }

    /// Dedicated vectorscope trace multiplier, applied on top of the caller's intensity-derived gain
    /// (baseGain × perScope × global). The vectorscope is a SPARSE chroma scatter — a bars frame's
    /// saturated primaries are lone outer bins dwarfed by the central neutral pile — so it uses the
    /// same log-compressed + point-dilated build as CIE (see sparseScatterPixels), NOT the dense
    /// value-scope curve. This factor lifts genuinely-sparse content (few-pixel saturated patches in
    /// real footage) to clearly visible while keeping the central pile a small dot, not a white blob;
    /// the intensity slider still scales on top. Tuning lever: raise for more lift, lower if the
    /// center over-blooms. (CIE uses a flat 5.0; the vectorscope's bins are denser, so ~default·2 ≈
    /// 3.2 reads well — a touch below CIE.)
    public static let vectorscopeSparseGain: Float = 2.0
    /// Point-dilation radius (1 → a 3×3 soft dot), so a single outer primary bin blooms into a
    /// visible mark instead of a lone pixel. Vectorscope-only; CIE keeps its own radius (1) via its
    /// own call. (Tried radius 2 / 5×5 for smoother lines — no meaningful continuity gain on sparse
    /// bars content, so kept the tighter 3×3 dot.)
    static let vectorscopeDilation: Int = 1

    /// Vectorscope. Square `plane × plane` 2-D chroma histogram (layout `[py*plane + px]`) → RGBA
    /// buffer (NO downsample — it isn't a value histogram). Routed through the SHARED sparse-scatter
    /// build (log-compressed brightness + point-dilation), the SAME treatment CIE uses, so sparse
    /// saturated primaries render visibly instead of being crushed by the dense value-scope curve.
    public static func vectorscopePixels(histogram accum: [UInt32], plane: Int, gain: Float,
                                         colorR: Float, colorG: Float, colorB: Float) -> [UInt8] {
        return sparseScatterPixels(histogram: accum, planeW: plane, planeH: plane,
                                   gain: gain * vectorscopeSparseGain, dilation: vectorscopeDilation,
                                   colorR: colorR, colorG: colorG, colorB: colorB)
    }

    /// CIE chromaticity scatter. planeW×planeH 2-D histogram (layout `[row*planeW + col]`, the
    /// vertical axis already flipped in the kernel) → RGBA buffer (NO downsample). Overlays
    /// (spectral locus + gamut triangles) are drawn by the view's graticule Canvas, not here.
    ///
    /// DEDICATED brightness (NOT the shared value-scope LUT): the CIE scatter is FAR sparser
    /// than the value scopes — a frame's distinct chromaticities are few bins with small counts,
    /// so a linear count→brightness map reads nearly black. Instead each populated bin gets a
    /// LOG-COMPRESSED brightness (log1p(count)/log1p(max)) so a single-pixel bin still lights up,
    /// times a hardcoded `gain`, with a gentle implicit floor (log of count≥1 is already > 0).
    /// Computed inline per POPULATED bin (sparse → cheap; no giant maxCount-sized LUT).
    ///
    /// POINT-DILATION: each populated bin is splatted as a small dot (radius `dilation`, a
    /// (2r+1)² square with a soft edge falloff) via a MAX-blend, so sparse scatters read as
    /// visible points instead of lone pixels. CIE-only — the other scopes' builds are untouched.
    public static func ciePixels(histogram accum: [UInt32], planeW: Int, planeH: Int,
                                 gain: Float, dilation: Int,
                                 colorR: Float, colorG: Float, colorB: Float) -> [UInt8] {
        // CIE routes through the shared sparse-scatter build (its original body, now reusable).
        return sparseScatterPixels(histogram: accum, planeW: planeW, planeH: planeH,
                                   gain: gain, dilation: dilation,
                                   colorR: colorR, colorG: colorG, colorB: colorB)
    }

    /// Shared sparse-scatter trace-build for the 2-D chromaticity/chroma scopes (CIE + vectorscope).
    /// LOG-compressed brightness (log1p(count)/log1p(max)) so a lone outer bin isn't crushed by a
    /// dominant central pile the way a linear count/maxCount map is, times `gain`, splatted through a
    /// (2·`dilation`+1)² soft dot (MAX-blend) so single bins bloom into visible marks. Layout
    /// `[row*planeW + col]`; the vertical axis is already oriented by the kernel. NO downsample.
    static func sparseScatterPixels(histogram accum: [UInt32], planeW: Int, planeH: Int,
                                    gain: Float, dilation: Int,
                                    colorR: Float, colorG: Float, colorB: Float) -> [UInt8] {
        let count = planeW * planeH
        guard accum.count >= count, count > 0 else { return [UInt8](repeating: 0, count: max(0, count) * 4) }

        var maxCount: UInt32 = 1
        for c in accum where c > maxCount { maxCount = c }
        let logMax = log1p(Float(maxCount))   // > 0 (maxCount ≥ 1)

        var pixels = [UInt8](repeating: 0, count: count * 4)
        let rad = max(0, dilation)

        for by in 0..<planeH {
            let rowBase = by * planeW
            for bx in 0..<planeW {
                let cnt = accum[rowBase + bx]
                if cnt == 0 { continue }
                // Log-compressed, gained brightness for this bin.
                var norm = (log1p(Float(cnt)) / logMax) * gain
                if norm > 1 { norm = 1 }
                let fv = norm * 255.0
                if fv <= 0 { continue }

                // Splat a soft dot (center bright, edges dimmer) with a MAX-blend.
                let y0 = max(0, by - rad), y1 = min(planeH - 1, by + rad)
                let x0 = max(0, bx - rad), x1 = min(planeW - 1, bx + rad)
                for yy in y0...y1 {
                    let dy = yy >= by ? yy - by : by - yy
                    let outRow = yy * planeW
                    for xx in x0...x1 {
                        let dx = xx >= bx ? xx - bx : bx - xx
                        let dist = dy > dx ? dy : dx
                        let falloff: Float = dist == 0 ? 1.0 : (dist == 1 ? 0.6 : 0.3)
                        let val = fv * falloff
                        let o = (outRow + xx) * 4
                        let nr = UInt8(min(255, val * colorR))
                        let ng = UInt8(min(255, val * colorG))
                        let nb = UInt8(min(255, val * colorB))
                        if nr > pixels[o + 0] { pixels[o + 0] = nr }
                        if ng > pixels[o + 1] { pixels[o + 1] = ng }
                        if nb > pixels[o + 2] { pixels[o + 2] = nb }
                        // Alpha = the brightest channel (see `coverage`), MAX-blended like the channels, so it is
                        // the brightest of the FINAL channels. Was 255 for any touched pixel; untouched stay 0.
                        let a = coverage(nr, ng, nb)
                        if a > pixels[o + 3] { pixels[o + 3] = a }
                    }
                }
            }
        }
        return pixels
    }
}
