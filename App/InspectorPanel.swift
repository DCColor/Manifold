import SwiftUI
import ManifoldCore
import FileScan   // FieldView — the Window View row (interlaced I4); FileNameText — the File Name row
import PictureGeometry   // the Orientation row (docs/BUGS.md, iPhone clips, 2026-10-29)
import ColorimetryModel   // DolbyVisionConfig — the Dolby Vision row (0.9.1)
import AudioFileInfo      // AudioCardText — the audio-only rows
import StillImageInfo     // a still's rows
import Markers            // StartTimecodeSource — the Start TC row's source (CHAPTER_MARKERS_PLAN §13)
import AudioStats         // the audio stats' words and numbers (docs/AUDIO_STATS_PLAN.md §8)
import CoreAudio          // AudioChannelLabel, for the stats' channel names

/// A floating, translucent panel showing the loaded clip's technical metadata.
struct InspectorPanel: View {
    let metadata: VideoMetadata?
    @ObservedObject var engine: FrameEngine
    /// This window's chrome, for the Window View row (interlaced I4).
    @ObservedObject var chrome: WindowChrome
    /// This window's markers, for the Chapters row: the same libav reader and mapping the Markers list uses, on every
    /// route (docs/CHAPTER_MARKERS_PLAN.md §2.5). Observed by that row alone, so a marker edit does not redraw the panel.
    let markers: MarkerModel
    /// This window's audio stats. Observed only by the stats' own rows (`AudioStatsControl`, `AudioStatsChannelLines`,
    /// `AudioStatsFooter`), so a progress tick does not redraw the panel.
    let audioStats: AudioStatsModel
    /// The Range override's setter: `WindowDeck.setRangeOverride`, which also puts " — Range: Full (set)" in the title.
    let setRangeOverride: (RangeOverride) -> Void

    /// Range as displayed: the file's tag, annotated when the user is asserting
    /// an override (honest that it's an assertion, not read from the file). The override's words are
    /// `RangeOverride.setLabel` ("Full (set)"), the same ones the title and the file name overlay use (Robbie, 2026-11-28).
    private func rangeValue(_ m: VideoMetadata) -> String {
        guard let set = engine.rangeOverride.setLabel else { return m.colorRange }
        return "\(m.colorRange) → \(set)"
    }

    /// The content's own height, measured, so the scroll view below is never taller than what it holds.
    @State private var contentHeight: CGFloat = 0

    var body: some View {
#if DEBUG
        let _ = ScopePerf.count("body.InspectorPanel")
#endif
        // ⚠️ SCROLLS ONLY WHEN IT HAS TO (docs/AUDIO_STATS_PLAN.md §8, Q3). A ScrollView takes every point of height it is
        // offered, so it is capped at the measured content height: a panel that fits keeps exactly the size it had, and one
        // taller than the window (a 16-track MXF, more so with audio stats) stops at the window's edge and scrolls.
        ScrollView(.vertical) {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 280)
        .frame(maxHeight: contentHeight)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Inspector")
                .font(.system(.caption, design: .default).weight(.semibold))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.bottom, 8)

            if let still = engine.stillInfo {
                stillRows(still)
            } else if let m = metadata, engine.mediaKind == .audioOnly {
                audioOnlyRows(m)
            } else if let m = metadata {
                SectionHeader("File Name")
                FileNameValue(name: m.fileName)

                Divider().overlay(.white.opacity(0.15)).padding(.bottom, 6)

                MetadataRow(label: "Codec", value: m.codecName)
                // ⚠️ THE STANDING STATEMENT THAT THE PICTURE IS WRONG, AND IT SITS DIRECTLY UNDER
                // THE CODEC BECAUSE THAT IS WHAT IT IS ABOUT. Shown only when non-nil, so it never
                // appears on a file we decode correctly — including every 4:4:4 file on a machine
                // where the plug-in decoder took it.
                //
                // Read off the ENGINE, not the metadata: this is a fact about how the file is
                // being decoded ON THIS MACHINE, not a property of the file. Same reason
                // `rangeValue` above consults `engine.rangeOverride`.
                //
                // Orange, not red: nothing has failed and the user has done nothing wrong. It is
                // the same "attention, and here is what to install" register the Preferences rows
                // use for a missing runtime.
                if let caveat = engine.pictureCaveat {
                    MetadataRow(label: "Picture", value: caveat)
                        .foregroundStyle(.orange)
                }
                // ⚠️ WHAT THE FILE DECLARES FIRST, THEN WHAT IS BEING DONE ABOUT IT. "Resolution" is
                // the ENCODED raster; the two rows below are the transforms, each shown only where
                // it says something. This used to be one `naturalSize` number that was neither —
                // clean aperture applied, pixel aspect ignored — which is ambiguous the moment a
                // desqueeze exists, because the reader cannot tell which of the three it is.
                MetadataRow(label: "Resolution", value: m.resolutionString)
                // The file's matrix as APPLIED: "Rotated 90° clockwise" for an iPhone held upright. Resolution above stays
                // the STORED raster; Display Size below is the turned one. Only when there is a turn: an unturned file
                // has nothing to report, like an aperture that crops nothing.
                if !m.orientation.isIdentity {
                    MetadataRow(label: "Orientation", value: m.orientation.description)
                }
                // Only when it actually crops: a `clap` equal to the encoded raster declares that
                // nothing is cropped, which is not news.
                if m.cleanApertureCrops {
                    MetadataRow(label: "Clean aperture", value: m.cleanAperture.displayString)
                    // ⚠️ WHERE AN INEXACT CROP BECOMES VISIBLE. The renderer crops the offscreen to
                    // the aperture, and the rect has to sit on the 2-px chroma grid to stay
                    // bit-exact — so a declaration that does not already sit there is ROUNDED onto
                    // it (see `CleanApertureCrop`). This row is the promise that the rounding is
                    // never silent: it appears only when the applied rect differs from what the
                    // file declared, and it states what was actually used.
                    if let crop = m.activeCrop, !crop.isExact {
                        MetadataRow(label: "Crop Applied", value: crop.displayString + " (rounded)")
                    }
                }
                // ALWAYS SHOWN, three-state. "Not declared" and "1:1 (square, declared)" are
                // different facts and this is the row where that distinction lives — see
                // `DeclaredPixelAspect`. It is the one row a squeezed picture sends you to, so it
                // does not hide on the files where the answer is boring.
                MetadataRow(label: "Pixel Aspect", value: m.pixelAspect.displayString)
                // What is on screen, once both transforms are applied — shown only when it differs
                // from the encoded raster, i.e. when there is a second number to reconcile.
                if m.displayDiffersFromEncoded {
                    MetadataRow(label: "Display Size", value: m.displaySizeString)
                }
                // That row's shape, said out loud: 1.78, 2.39. Derived from `displaySize` — the
                // number with the clean aperture and the pixel aspect ALREADY IN IT — and NOT from
                // `width`/`height`, which on any file declaring either would give the encoded
                // aspect instead (2944×2160 reads 1.36; the picture is 2.67). Those are the only
                // files anyone consults a DAR row about, so the encoded division would be wrong
                // exactly where it is asked.
                //
                // NOT under `displayDiffersFromEncoded`, unlike the row above: "Display Size" hides
                // when it merely repeats the resolution, but a plain 3200×1800 ProRes still has a
                // DAR worth reading — 1.78 — and nothing else on the panel states it. It hides only
                // when there is no display size to divide, which is the libav/MXF path (nil there;
                // see `displayAspectRatioString`), and an absent row is the honest report of that.
                if let dar = m.displayAspectRatioString {
                    MetadataRow(label: "Display Aspect", value: dar)
                }
                MetadataRow(label: "Frame Rate", value: m.frameRateString)
                // Progressive or interlaced, the field order, and the source that said so; a container that
                // disagrees with the bitstream is named after it (docs/INTERLACED_FINDINGS.md §10, I1).
                MetadataRow(label: "Scan", value: m.scanString, isFact: m.scanIsStated)
                // Interlaced I4 (docs/INTERLACED_FINDINGS.md §14.2 decision 9): how this window shows the fields, while the
                // file offers the views. Display only, and the row says so.
                if chrome.fieldViewOffered {
                    MetadataRow(label: "Window View", value: chrome.fieldView.inspectorText(chrome.fieldOrder))
                }
                // The engine's start timecode, the one the transport readout shows (CHAPTER_MARKERS_PLAN §13): its value
                // and, when it is not a tmcd track, its source. The metadata string is the fallback.
                if let tc = engine.tcInfo {
                    MetadataRow(label: "Start TC", value: tc.source.inspectorNote.map { "\(tc.timecode) · \($0)" } ?? tc.timecode)
                } else if let tc = m.startTimecode {
                    MetadataRow(label: "Start TC", value: tc)
                }
                MetadataRow(label: "Data Rate", value: m.videoDataRateString)
                MetadataRow(label: "Container", value: m.container)

                Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)

                MetadataRow(label: "Primaries", value: m.labeled(m.colorPrimaries, m.colorPrimariesCode))
                MetadataRow(label: "Transfer", value: m.labeled(m.transferFunction, m.transferFunctionCode))
                MetadataRow(label: "Matrix", value: m.labeled(m.colorMatrix, m.colorMatrixCode))
                // Yellow while set: the app's colour for an override, an assertion the user is making (the Color
                // control, COMPARING).
                MetadataRow(label: "Range", value: rangeValue(m),
                            tint: engine.rangeOverride == .auto ? nil : Color.appYellow)
                RangeOverrideRow(
                    selection: Binding(
                        get: { engine.rangeOverride },
                        set: { setRangeOverride($0) }
                    )
                )
                // Active full-range chroma convention — readout only (no control).
                // Only meaningful when the effective range is Full; "—" otherwise.
                MetadataRow(label: "Full Chroma",
                            value: engine.effectiveIsFullRange ? engine.fullRangeChromaConvention.label : "—")
                MetadataRow(label: "Color tags (nclc)", value: m.nclcTriple)
                // The file's Dolby Vision configuration, and what of it reaches the screen: the base layer only.
                // Absent when the file carries no DOVI record. Orange when there is no base layer Manifold can show,
                // the same register as the Picture row.
                if let dv = m.dolbyVision?.inspectorText {
                    MetadataRow(label: "Dolby Vision", value: dv.text)
                        .foregroundStyle(dv.isWarning ? Color.orange : Color.primary)
                }

                // HDR10 static metadata. Shown when the clip is HDR (PQ/HLG) — where the
                // presence OR absence of this metadata is a fact worth reporting — or
                // whenever a file carries it regardless of transfer (an SDR-tagged file
                // with an MDCV box is itself worth seeing). Hidden on plain SDR clips,
                // where "no HDR10 metadata" is not news.
                if m.isHDRTransfer || m.hdr10.hasAny {
                    Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)
                    SectionHeader("HDR10 Static Metadata")
                    MasteringDisplaySection(hdr10: m.hdr10, transferCode: m.transferFunctionCode)
                    ContentLightSection(hdr10: m.hdr10, transferCode: m.transferFunctionCode)
                }

                audioSection(m)

                if !m.textTracks.isEmpty {
                    Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)
                    SectionHeader(m.textTracks.count == 1 ? "Subtitles" : "Subtitles (\(m.textTracks.count))")
                    ForEach(Array(m.textTracks.enumerated()), id: \.offset) { _, track in
                        TextTrackRow(track: track)
                    }
                }

                InspectorChaptersRow(model: markers)

                fileSection(m)
            } else {
                Text("No media loaded")
                    .font(.system(.caption, design: .default))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
    }

    /// An audio-only file: no raster, rate, scan or colour rows, because each of them would be a dash (docs/STILLS_AND_AUDIO_ONLY_PLAN.md
    /// §5.2). The format and the card's other words come from `AudioOnlyFacts`, so the two agree.
    @ViewBuilder private func audioOnlyRows(_ m: VideoMetadata) -> some View {
        SectionHeader("File Name")
        FileNameValue(name: m.fileName)

        Divider().overlay(.white.opacity(0.15)).padding(.bottom, 6)

        if let facts = AudioOnlyFacts(engine: engine) {
            MetadataRow(label: "Format", value: facts.format)
        }
        MetadataRow(label: "Duration", value: AudioCardText.duration(engine.duration))
        MetadataRow(label: "Container", value: m.container)

        // Timecode only when the file states a rate, else Time Reference: `bext` carries no frame rate.
        if let rows = m.broadcastWave?.inspectorRows(fallbackSampleRate: m.audioTracks.first?.sampleRate ?? 0), !rows.isEmpty {
            Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)
            SectionHeader("Broadcast Wave")
            ForEach(rows, id: \.label) { row in
                MetadataRow(label: row.label, value: row.value)
            }
        }

        audioSection(m)
        fileSection(m)
    }

    /// A still's rows (docs/STILLS_AND_AUDIO_ONLY_PLAN.md §4.3). GPS, camera serial and owner tags are never read into them.
    @ViewBuilder private func stillRows(_ still: StillImageInfo) -> some View {
        SectionHeader("File Name")
        FileNameValue(name: still.fileName)

        Divider().overlay(.white.opacity(0.15)).padding(.bottom, 6)

        ForEach(still.inspectorRows, id: \.label) { row in
            MetadataRow(label: row.label, value: row.value)
        }

        if still.fileCreated != nil || still.fileModified != nil {
            Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)
            SectionHeader("File")
            if still.fileCreated != nil {
                MetadataRow(label: "Added to Disk", value: VideoMetadata.dateString(still.fileCreated))
            }
            if still.fileModified != nil {
                MetadataRow(label: "Modified", value: VideoMetadata.dateString(still.fileModified))
            }
        }
    }

    @ViewBuilder private func audioSection(_ m: VideoMetadata) -> some View {
        if !m.audioTracks.isEmpty || engine.audioCaveat != nil {
            Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(m.audioTracks.count <= 1 ? "Audio" : "Audio (\(m.audioTracks.count))")
                Spacer(minLength: 8)
                if !m.audioTracks.isEmpty { AudioStatsControl(model: audioStats) }
            }
            // ⚠️ THE STANDING STATEMENT THAT NOTHING IS BEING HEARD, the audio twin of the "Picture" row: the
            // banner says it once and goes after 9 s, and this stays for as long as the file is open. Read
            // off the ENGINE — a fact about this decode, not about the file, which is fine. Orange for the
            // same reason as "Picture": attention, not an error the user made.
            if let caveat = engine.audioCaveat {
                MetadataRow(label: "Playback", value: caveat)
                    .foregroundStyle(.orange)
            }
            ForEach(Array(m.audioTracks.enumerated()), id: \.offset) { index, track in
                // Second entry point for the SAME state the control bar's selector drives —
                // the tracks are already described here, so making the description clickable
                // is a shorter path than reading it here and then going to the toolbar.
                // `selectable` is gated on the ENGINE's count, not the inspector's: the
                // inspector enumerates the asset and is complete even on paths where the
                // engine cannot honour a switch, and a row that looks clickable and does
                // nothing is worse than one that plainly isn't.
                AudioTrackRow(index: index, track: track,
                              showIndex: m.audioTracks.count > 1,
                              isMonitored: engine.audioTrackCount > 0
                                           && index == engine.selectedAudioTrackIndex,
                              selectable: engine.audioTrackCount > 1,
                              select: { engine.selectAudioTrack(index) })
                AudioStatsChannelLines(model: audioStats, trackIndex: index, track: track,
                                       trackCount: m.audioTracks.count)
            }
            if !m.audioTracks.isEmpty { AudioStatsFooter(model: audioStats, trackCount: m.audioTracks.count) }
        }
    }

    @ViewBuilder private func fileSection(_ m: VideoMetadata) -> some View {
        if hasFileInfo(m) {
            Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)
            SectionHeader("File")
            if let s = m.software { MetadataRow(label: "Software", value: s) }
            if let c = m.creator { MetadataRow(label: "Creator", value: c) }
            if m.creationDate != nil {
                MetadataRow(label: "Encoded", value: VideoMetadata.dateString(m.creationDate))
            }
            if m.fileCreatedDate != nil {
                MetadataRow(label: "Added to Disk", value: VideoMetadata.dateString(m.fileCreatedDate))
            }
            if m.fileModifiedDate != nil {
                MetadataRow(label: "Modified", value: VideoMetadata.dateString(m.fileModifiedDate))
            }
        }
    }

    private func hasFileInfo(_ m: VideoMetadata) -> Bool {
        m.software != nil || m.creator != nil || m.creationDate != nil
            || m.fileCreatedDate != nil || m.fileModifiedDate != nil
    }
}

/// The File Name row's value: the whole name, wrapping at any character and NEVER HYPHENATED (docs/BUGS.md, 0.9.6 UI
/// polish batch 4 item 1). SwiftUI hyphenated a wrapped name ("Stere-o_Textless"), a name the file does not have; the
/// zero-width break opportunities from `FileNameText` leave it nothing to hyphenate. VoiceOver reads the plain name.
private struct FileNameValue: View {
    let name: String

    var body: some View {
        Text(FileNameText.wrappable(name))
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.white.opacity(0.92))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 8)
            .accessibilityLabel(name)
    }
}

private struct SectionHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(.caption2, design: .default).weight(.semibold))
            .foregroundStyle(.white.opacity(0.45))
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct MetadataRow: View {
    let label: String
    let value: String
    /// False when the value is not a declared fact but a statement ABOUT its absence
    /// ("Not declared", "Not applicable (HLG)"). Rendered muted + italic — the same
    /// convention `AudioTrackRow` uses for inferred/undeclared layouts — so a non-value
    /// can never be misread as something the file actually said.
    var isFact: Bool = true
    /// The value's colour when it says something is set by the user (the Range override), else nil.
    var tint: Color? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(.caption, design: .default))
                .foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 16)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(tint ?? .white.opacity(isFact ? 0.92 : 0.5))
                .italic(!isFact)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 3)
    }
}

/// One caption or subtitle service: what it is, which service, in what language — and, where
/// something counted, whether it is actually carrying anything.
///
/// ⚠️ A PLAIN READOUT, AND NOT A BUTTON — deliberately unlike `AudioTrackRow`. Nothing in the app
/// can select or display an embedded caption service: the Aa control and `CaptionController` are
/// an SRT-sidecar feature and know nothing about these rows. `AudioTrackRow` only grows an
/// affordance where the engine can honour one, and here it cannot honour any, so this row stays
/// inert. A clickable caption row would promise a feature that does not exist.
private struct TextTrackRow: View {
    let track: TextTrackInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline) {
                Text(track.kind)
                    .font(.system(.caption, design: .default))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer(minLength: 16)
                Text(track.summary)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.trailing)
            }
            // Absent when nothing was measured — a row that cannot speak to data presence says
            // nothing about it, rather than implying health by staying quiet in the same shape a
            // healthy row uses.
            if let statement = track.dataPresence.statement {
                HStack(alignment: .firstTextBaseline) {
                    Spacer(minLength: 0)
                    Text(statement)
                        .font(.system(.caption2, design: .monospaced))
                        // A DECLARED SERVICE CARRYING NOTHING IS THE FINDING THIS ROW EXISTS FOR,
                        // so it is the state that gets colour; a healthy service stays as quiet as
                        // the audio rows' second line. Amber, not red: the file is not malformed —
                        // every packet is valid and correctly timed — it is a question for whoever
                        // cut it, which is exactly the register QC wants.
                        .foregroundStyle(track.dataPresence.carriesData
                                         ? Color.white.opacity(0.5)
                                         : Color.orange.opacity(0.9))
                }
            }
        }
        .padding(.vertical, 3)
    }
}

/// Mastering Display Color Volume (ST 2086) — the display the content was graded on.
/// Read-only: Manifold shows what the file declares and does not tone-map from it.
private struct MasteringDisplaySection: View {
    let hdr10: HDR10StaticMetadata
    let transferCode: Int?

    var body: some View {
        let presence = hdr10.mdcvPresence(transferCode: transferCode)
        let m = hdr10.mastering

        // Absent (or declared-but-empty): one honest row saying so, and nothing that
        // could pass for a value.
        if let m, m.hasPrimaries || m.hasLuminance {
            if m.hasPrimaries {
                MetadataRow(label: "Mastering", value: m.primariesName)
                // The coordinates themselves — the only way "Custom" means anything, and
                // the receipt behind the named case.
                PrimaryRow(channel: "R", xy: m.red)
                PrimaryRow(channel: "G", xy: m.green)
                PrimaryRow(channel: "B", xy: m.blue)
                MetadataRow(label: "White Point", value: whitePointValue(m))
            } else {
                MetadataRow(label: "Mastering", value: "Primaries not declared", isFact: false)
            }

            if m.hasLuminance {
                MetadataRow(label: "Max Luminance",
                            value: HDR10StaticMetadata.nitsString(m.maxLuminance))
                MetadataRow(label: "Min Luminance",
                            value: HDR10StaticMetadata.nitsString(m.minLuminance))
            } else {
                MetadataRow(label: "Luminance", value: "Not declared", isFact: false)
            }
        } else {
            MetadataRow(label: "Mastering", value: presence.label, isFact: presence.isFact)
        }
    }

    private func whitePointValue(_ m: MasteringDisplayInfo) -> String {
        guard let name = m.whitePointName else { return m.whitePoint.string }
        return "\(m.whitePoint.string) · \(name)"
    }
}

/// Content Light Level (CTA-861.3) — MaxCLL/MaxFALL, plain nits. A separate block from
/// the mastering display, in different units, about a different subject: kept apart.
private struct ContentLightSection: View {
    let hdr10: HDR10StaticMetadata
    let transferCode: Int?

    var body: some View {
        let presence = hdr10.clliPresence(transferCode: transferCode)

        if let c = hdr10.contentLight {
            MetadataRow(label: "MaxCLL",
                        value: lightValue(c.maxCLL, unspecified: c.maxCLLIsUnspecified),
                        isFact: !c.maxCLLIsUnspecified)
                .help("Maximum content light level: the brightest pixel in the program, in nits")
            MetadataRow(label: "MaxFALL",
                        value: lightValue(c.maxFALL, unspecified: c.maxFALLIsUnspecified),
                        isFact: !c.maxFALLIsUnspecified)
                .help("Maximum frame-average light level: the brightest frame on average, in nits")
        } else {
            MetadataRow(label: "Content Light", value: presence.label, isFact: presence.isFact)
        }
    }

    /// CTA-861.3 defines 0 as "unknown", not as zero nits — so a 0 is reported as the
    /// non-declaration it is rather than printed as a measurement.
    private func lightValue(_ v: Int, unspecified: Bool) -> String {
        unspecified ? "Unspecified (0)" : "\(v) nits"
    }
}

/// One mastering-display primary's xy coordinate — the small monospaced detail line,
/// styled like `AudioTrackRow`'s secondary row.
private struct PrimaryRow: View {
    let channel: String
    let xy: CIExy

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(channel)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.white.opacity(0.35))
            Spacer(minLength: 16)
            Text(xy.string)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.vertical, 1)
    }
}

/// Segmented Auto / Full / Legal control for asserting a clip's color range,
/// placed under the Range row so the user can correct an untagged/mistagged file
/// right where its tag state is shown.
private struct RangeOverrideRow: View {
    @Binding var selection: RangeOverride

    var body: some View {
        HStack(alignment: .center) {
            Text("Override")
                .font(.system(.caption, design: .default))
                .foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 16)
            Picker("", selection: $selection) {
                ForEach(RangeOverride.allCases, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.mini)
            .fixedSize()
            .accessibilityLabel("Range Override")
        }
        .padding(.vertical, 3)
    }
}

private struct AudioTrackRow: View {
    let index: Int
    let track: AudioTrackInfo
    let showIndex: Bool
    /// This is the track feeding the speakers, the meters and SDI right now.
    var isMonitored: Bool = false
    /// The engine can actually honour a switch (more than one selectable track).
    var selectable: Bool = false
    var select: () -> Void = {}

    /// Declared layouts read at full confidence; inferred/undeclared are muted
    /// so a guess never looks like a fact.
    private var layoutOpacity: Double {
        track.layoutConfidence == .declared ? 0.92 : 0.5
    }

    var body: some View {
        // The row stays a plain readout unless a switch is genuinely available — the inspector's
        // job is to report what things ARE, and it should only grow an affordance where that
        // affordance works.
        if selectable {
            Button(action: select) { rowBody }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .help(isMonitored ? "Monitoring this track"
                                  : "Monitor this track — speakers, meters and SDI all follow")
                // The speaker icon and its yellow are the only sign of which track is monitored: say it as a value.
                .accessibilityValue(isMonitored ? "Monitored" : "Not monitored")
                .accessibilityAddTraits(isMonitored ? .isSelected : [])
        } else {
            rowBody
        }
    }

    private var rowBody: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline) {
                // The monitored track is marked rather than merely highlighted: with three rows of
                // near-identical shape, a brightness difference alone is not a reliable read. Only
                // drawn where a choice exists — a single-track file has nothing to distinguish, and
                // the marker would just indent a row that reads fine as it is.
                if selectable {
                    Image(systemName: isMonitored ? "speaker.wave.2.fill" : "speaker")
                        .font(.system(size: 9))
                        .foregroundStyle(isMonitored ? Color.appYellow : .white.opacity(0.3))
                        .accessibilityHidden(true)
                }
                Text(showIndex ? "Track \(index + 1)" : "Track")
                    .font(.system(.caption, design: .default))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer(minLength: 16)
                (
                    Text("\(track.codecName) · ")
                        .foregroundStyle(.white.opacity(0.92))
                    + Text(track.layoutName)
                        .foregroundStyle(.white.opacity(layoutOpacity))
                        .italic(track.layoutConfidence != .declared)
                )
                .font(.system(.caption, design: .monospaced))
            }
            HStack(alignment: .firstTextBaseline) {
                Spacer(minLength: 0)
                Text("\(track.sampleRateString) · \(track.bitDepthString) · \(track.dataRateString)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.vertical, 3)
    }
}

/// The file's embedded chapters, counted (renamed from "Markers", which named real markers once they existed;
/// docs/CHAPTER_MARKERS_PLAN.md §0). Hidden when the file has none. Chapters starting after the file's end are dropped
/// from the list and said here.
private struct InspectorChaptersRow: View {
    @ObservedObject var model: MarkerModel

    var body: some View {
        let n = model.chapterCount, past = model.chaptersPastEnd
        if n > 0 || past > 0 {
            Divider().overlay(.white.opacity(0.15)).padding(.vertical, 6)
            MetadataRow(label: "Chapters", value: past > 0 ? "\(n) · \(past) after the end" : "\(n)")
        }
    }
}

// MARK: - Audio stats (docs/AUDIO_STATS_PLAN.md §8)

/// The section header's control: Scan Audio, or the progress bar and Cancel while a scan runs. Nothing once results are
/// shown: Scan Again is in the footer, beside the date and the silence rule.
private struct AudioStatsControl: View {
    @ObservedObject var model: AudioStatsModel

    var body: some View {
        switch model.state {
        case .idle, .failed:
            Button("Scan Audio") { model.scan() }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Measure every channel of every audio track in this file: peak, RMS, and whether it is silent")
        case .scanning(let f):
            HStack(spacing: 6) {
                ProgressView(value: f)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .frame(width: 60)
                Text("\(Int((f * 100).rounded(.down)))%")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.6))
                Button("Cancel") { model.cancel() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            .help("Scanning the audio in the background")
        case .unavailable, .done:
            EmptyView()
        }
    }
}

/// One track's measurements, a line per channel, under that track's row. Shown only for a finished scan whose track count
/// matches the Inspector's (otherwise the footer says why there are none).
private struct AudioStatsChannelLines: View {
    @ObservedObject var model: AudioStatsModel
    let trackIndex: Int
    let track: AudioTrackInfo
    let trackCount: Int

    var body: some View {
        if case .done(let r) = model.state, r.tracks.count == trackCount, trackIndex < r.tracks.count {
            let t = r.tracks[trackIndex]
            VStack(alignment: .leading, spacing: 1) {
                if let u = t.unmeasurable {
                    Text(AudioStatsText.unmeasurable(u, codecName: track.codecName))
                        .font(.system(.caption2))
                        .foregroundStyle(.orange)
                } else {
                    if trackIndex == 0 { columnHeads }
                    let names = AudioStatsNames.names(t.naming, count: t.channels.count)
                    ForEach(Array(t.channels.enumerated()), id: \.offset) { c, ch in
                        line(name: names[c], ch)
                    }
                    if t.decodeErrors > 0 {
                        Text("\(t.decodeErrors) packet\(t.decodeErrors == 1 ? "" : "s") couldn\u{2019}t be decoded and were skipped")
                            .font(.system(.caption2))
                            .foregroundStyle(.orange)
                    }
                }
            }
            .padding(.leading, 10)
            .padding(.bottom, 4)
        }
    }

    private var columnHeads: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Text("Peak").frame(width: 52, alignment: .trailing).help(AudioStatsText.peakHelp)
            Text("RMS").frame(width: 52, alignment: .trailing).help(AudioStatsText.rmsHelp)
        }
        .font(.system(.caption2))
        .foregroundStyle(.white.opacity(0.4))
    }

    /// Silent channels keep their peak, dimmed (Q6): digital zero (−∞) and low noise read differently.
    private func line(name: String, _ ch: ChannelStats) -> some View {
        HStack(spacing: 0) {
            Text(name)
                .frame(width: 40, alignment: .leading)
                .foregroundStyle(.white.opacity(0.55))
            Text(ch.isSilent ? "Silent" : "Present")
                .foregroundStyle(.white.opacity(ch.isSilent ? 0.4 : 0.8))
            Spacer(minLength: 4)
            Text(AudioStatsText.dbfs(ch.peakDBFS))
                .frame(width: 52, alignment: .trailing)
                .foregroundStyle(.white.opacity(ch.isSilent ? 0.4 : 0.92))
            Text(ch.isSilent ? "" : AudioStatsText.dbfs(ch.rmsDBFS))
                .frame(width: 52, alignment: .trailing)
                .foregroundStyle(.white.opacity(0.92))
        }
        .font(.system(.caption2, design: .monospaced))
    }
}

/// Under the tracks: when the stats were made, the silence rule in words every time, and Scan Again; or why there are
/// no stats.
private struct AudioStatsFooter: View {
    @ObservedObject var model: AudioStatsModel
    let trackCount: Int

    var body: some View {
        switch model.state {
        case .done(let r):
            VStack(alignment: .leading, spacing: 2) {
                if r.tracks.count != trackCount {
                    Text("The scan found \(r.tracks.count) audio track\(r.tracks.count == 1 ? "" : "s"), not \(trackCount), so it isn\u{2019}t shown against them.")
                        .foregroundStyle(.orange)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("Scanned \(r.scannedAt.formatted(date: .abbreviated, time: .shortened)) \u{00B7} \(AudioStatsText.silenceRule)")
                        .foregroundStyle(.white.opacity(0.45))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Scan Again") { model.scan() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }
            .font(.system(.caption2))
            .padding(.top, 2)
        case .failed(let words):
            Text(words)
                .font(.system(.caption2))
                .foregroundStyle(.orange)
                .padding(.top, 2)
        default:
            EmptyView()
        }
    }
}

/// A channel's name for the stats lines, from what its decoder decoded (`ChannelNaming`), through the app's one table
/// (`AudioChannelLayoutBridge`). Never from position: Apple decodes AAC 5.1 center-first. Unnamed reads "Ch n".
enum AudioStatsNames {
    static func names(_ naming: ChannelNaming?, count: Int) -> [String] {
        let fallback = (1...max(count, 1)).map { "Ch \($0)" }
        guard let naming, naming.count == count, count > 0 else { return Array(fallback.prefix(count)) }
        let labels: [AudioChannelLabel]?
        switch naming {
        case .coreAudio(let raw):
            // Apple's reader labels a WAVE 5.1's back pair Rear Surround (33/34) where the track declares Left/Right
            // Surround (5/6). Alone, a rear pair IS the surround pair, and reads Ls/Rs as `roleNames` reads a lone 5/6.
            // Names only: the samples are untouched (the reader no longer asks for the track's layout, S3).
            var l = raw.map { AudioChannelLabel($0) }
            let lone = !l.contains(where: { [kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
                                             kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect].contains($0) })
            if lone {
                l = l.map { $0 == kAudioChannelLabel_RearSurroundLeft ? kAudioChannelLabel_LeftSurround
                          : $0 == kAudioChannelLabel_RearSurroundRight ? kAudioChannelLabel_RightSurround : $0 }
            }
            labels = l
        case .ffmpeg(let ids):
            let mapped = ids.map { id in AudioChannelLayoutBridge.positions.first { $0.ffmpegBit == Int(id) }?.label }
            labels = mapped.contains(where: { $0 == nil }) ? nil : mapped.map { $0! }
        }
        guard let labels else { return Array(fallback.prefix(count)) }
        let roles = AudioChannelLayoutBridge.roleNames(for: labels)
        // A role the bridge cannot name ("?", "?(n)", "—") is no name: the channel's number instead.
        return roles.enumerated().map { i, r in r.isEmpty || r.hasPrefix("?") || r == "\u{2014}" ? "Ch \(i + 1)" : r }
    }
}
