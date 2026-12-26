//
//  ScopeColorFeed.swift — the scope headers' source colour, for ONE window.
//
//  The scope MATHS has always read the renderer's source codes (`computeWaveformGPU`,
//  `computeVectorscopeGPU`, `computeCIEGPU`). The scope HEADERS — the matrix labels, the waveform and
//  parade AUTO ruler (SDR code values vs PQ nits vs HLG), the vectorscope's source-primaries boxes and
//  the CIE header text — read six fields on the scope models, and until 2026-10-06 those were written
//  per transport: from the file's metadata, from NDI's colour info, from SRT's colorimetry. WHEP and
//  HLS never wrote them, nothing reset them when a source ended, and opening the tray during a live
//  stream reloaded them from the window's last FILE. So the headers routinely described a source
//  that had gone — an NDI PQ override left the waveform on a PQ (nits) ruler over a WHEP 709 picture.
//
//  This is now the ONLY writer of those six fields, and it reads only the renderer: the codes and the
//  provenance every source already states through `setSourceColorSpace`, announced by
//  `sourceColorStateDidChange`. A new transport, or a colorimetry override, reaches the headers by
//  reaching the renderer — there is nothing per transport to wire and therefore nothing to forget.
//  CLAUDE.md states the rule.
//
//  COLOUR S6, L2 (§6.11 D3): the headers and the maths describe the PICTURE — the renderer's `picture*Code`s,
//  which are its source codes unless a LUT states its output space. A LUT reaches the headers the same way a
//  source does: through the renderer (`setInterpretationLUT`), announced on the same notification. The CIE
//  header's tier then reads "LUT output" rather than the source's provenance, since the source did not say it.
//
//  ⚠️ NO `.onChange` IN `ContentView` — that body is at the type-checker's limit (§6.7). This binds
//  from the `.onAppear` that already exists, and observes NotificationCenter, exactly as
//  `DisplayChainModel.bind` does.
//

import AppKit
import SwiftUI
import ManifoldCore
import ColorimetryModel   // SourceColorProvenance

@MainActor
final class ScopeColorFeed: ObservableObject {

    private weak var deck: WindowDeck?
    private weak var waveform: WaveformScopeModel?
    private weak var parade: ParadeScopeModel?
    private weak var yrgb: YRGBScopeModel?
    private weak var vectorscope: VectorscopeScopeModel?
    private weak var cie: CIEScopeModel?
    private var observers: [NSObjectProtocol] = []

    /// What was last written to the models. A post that changes none of it — a range-only
    /// announcement, a re-assert — writes and logs nothing.
    private struct Written: Equatable {
        let primaries: Int?
        let transfer: Int?
        let matrix: Int?
        let provenance: SourceColorProvenance
        let statedByLUT: Bool
        let sourcePresent: Bool
        /// A still's own caveat, said on every header. Nil for everything else.
        var note: String? = nil
        var isStill = false
    }
    private var written: Written?

    // MARK: Binding

    /// Attach to a window's deck and its scope models. Idempotent: a second `.onAppear` must not
    /// stack observers.
    ///
    /// ⚠️ OBSERVES UNFILTERED AND COMPARES THE RENDERER IN THE HANDLER — `DisplayChainModel.bind`'s
    /// reasoning: `deck.renderer` is a plain stored property populated by `WindowDeckRegistrar`, not
    /// necessarily in place when `.onAppear` runs, so it is resolved at delivery time.
    func bind(deck: WindowDeck, waveform: WaveformScopeModel, parade: ParadeScopeModel, yrgb: YRGBScopeModel,
              vectorscope: VectorscopeScopeModel, cie: CIEScopeModel) {
        self.deck = deck
        self.waveform = waveform
        self.parade = parade
        self.yrgb = yrgb
        self.vectorscope = vectorscope
        self.cie = cie
        guard observers.isEmpty else { refresh(trigger: "bind"); return }

        observers.append(NotificationCenter.default.addObserver(
            forName: MetalVideoRenderer.sourceColorStateDidChange, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let r = note.object as? MetalVideoRenderer,
                      r === self.deck?.renderer else { return }
                self.refresh(trigger: "source")
            }
        })
        // The live source has gone: blank the traces. Its colour was cleared just before this, so
        // the headers already read the cleared state. The models stay active and resume when the
        // next source renders — `clear()`'s own contract.
        observers.append(NotificationCenter.default.addObserver(
            forName: MetalVideoRenderer.liveSourceDidRelease, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let r = note.object as? MetalVideoRenderer,
                      r === self.deck?.renderer else { return }
                self.waveform?.clear()
                self.parade?.clear()
                self.yrgb?.clear()
                self.vectorscope?.clear()
                self.cie?.clear()
                NSLog("[SCOPE-COLOR] released: traces blanked")
            }
        })
        refresh(trigger: "bind")
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: Write

    /// Write the six scope fields from the renderer's picture colour (its source colour unless a LUT states one). Called on every colour
    /// announcement, on bind, and by `updateScopeSampling` when a scope (re)starts.
    func refresh(trigger: String = "reseed") {
        guard let deck, let renderer = deck.renderer else { return }
        // Colour S6, L3: with no source there is no picture to describe. The renderer's picture codes are then
        // a LUT's stated space if one is loaded (the LUT stays across sources), so the cleared SOURCE codes are
        // written instead, and the header says "no source" rather than naming that space. With a source: the
        // picture codes, as since L2.
        // `hasPicture`, not `hasSource`: an audio-only file is a source with no picture for a scope to describe.
        // A still reaches the scopes without reaching the picture codes: its file's codes, from the renderer that holds
        // its frame, because the picture codes would name a loaded LUT the still never went through.
        let present = deck.hasPicture
        let now = renderer.stillScopeColor.map {
            Written(primaries: $0.primaries, transfer: $0.transfer, matrix: $0.matrix, provenance: .tagged,
                    statedByLUT: false, sourcePresent: true, note: $0.note, isStill: true)
        } ?? (present
            ? Written(primaries: renderer.picturePrimariesCode, transfer: renderer.pictureTransferCode,
                      matrix: renderer.pictureMatrixCode, provenance: renderer.sourceColorProvenance,
                      statedByLUT: renderer.pictureStatedByLUT, sourcePresent: true)
            : Written(primaries: renderer.sourcePrimariesCode, transfer: renderer.sourceTransferCode,
                      matrix: renderer.sourceMatrixCode, provenance: renderer.sourceColorProvenance,
                      statedByLUT: false, sourcePresent: false))
        guard now != written else { return }
        written = now

        waveform?.sourceMatrixCode = now.matrix
        waveform?.sourceTransferCode = now.transfer
        parade?.sourceTransferCode = now.transfer
        // YRGB: the waveform's matrix (its Y is the waveform's Y) and the value scopes' transfer.
        yrgb?.sourceMatrixCode = now.matrix
        yrgb?.sourceTransferCode = now.transfer
        vectorscope?.sourceMatrixCode = now.matrix
        vectorscope?.sourcePrimariesCode = now.primaries
        waveform?.headerNote = now.note
        parade?.headerNote = now.note
        yrgb?.headerNote = now.note
        vectorscope?.headerNote = now.note
        waveform?.sourcePresent = now.sourcePresent
        parade?.sourcePresent = now.sourcePresent
        yrgb?.sourcePresent = now.sourcePresent
        vectorscope?.sourcePresent = now.sourcePresent
        let header = now.note ?? (now.sourcePresent
            ? Self.cieHeader(primaries: now.primaries, transfer: now.transfer,
                             provenance: now.provenance, statedByLUT: now.statedByLUT)
            : ScopeHeaderText.noSource)
        cie?.spaceReadout = header

        func code(_ c: Int?) -> String { c.map(String.init) ?? "–" }
        NSLog("[SCOPE-COLOR] %@: %@  (CICP %@-%@-%@)", trigger, header,
              code(now.primaries), code(now.transfer), code(now.matrix))
    }

    /// The CIE header: the chain readout's names for the curve the renderer is USING (an absent
    /// axis prints its resolved 709, not a dash — §6.8's rule) plus the one tier word the chain
    /// readout prints. "Rec. 2020 · PQ (ST 2084) — overridden". Per-axis provenance is not carried:
    /// the renderer's tier is per source (accepted 2026-10-06).
    /// Colour S6, L2: "— LUT output" when a LUT's stated output space supplied the codes.
    static func cieHeader(primaries: Int?, transfer: Int?,
                          provenance: SourceColorProvenance, statedByLUT: Bool = false) -> String {
        "\(MediaInspector.primariesName(forCode: primaries ?? 1)) · "
            + "\(MediaInspector.transferName(forCode: transfer ?? 1)) — \(statedByLUT ? "LUT output" : provenance.label)"
    }
}
