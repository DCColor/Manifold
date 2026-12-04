//
//  MarkerFileIO.swift — File ▸ Export Markers… and File ▸ Import Markers… (docs/MARKERS_PLAN.md §6, §7 v1).
//
//  Export: Resolve marker EDL, CSV, plain text, Premiere Pro XML, Avid Media Composer marker XML
//  (docs/MARKER_EXPORT_PLAN.md §10), Final Cut Pro XML (§16), or a chapter list for ffmpeg or a YouTube description
//  (docs/CHAPTER_MARKERS_PLAN.md §15), chosen in the save panel. Import: a Resolve marker EDL, Avid marker XML (§14 R1)
//  or Final Cut Pro XML (§16.5), merged into the window's markers (D9). The EDL and Avid imports share `ResolveEDL.place`
//  and offer the whole-hour shift, never applied unasked (§6.4); FCPXML places by exact source time, so it needs none.
//  All three share the merge.
//
//  ⚠️ Logs through `MarkerLog` only (counts). The panels and alerts show the user's own words to the user; nothing
//  here writes them anywhere else.
//

import AppKit
import Markers
import UniformTypeIdentifiers

@MainActor
enum MarkerFileIO {

    /// Stored by raw value in `formatKey`: NEW CASES GO AT THE END, so a saved choice keeps its meaning
    /// (docs/MARKER_EXPORT_PLAN.md §5). The chapter lists took 4 and 5 (CHAPTER_MARKERS_PLAN §15), Avid 6, Final Cut 7.
    enum Format: Int, CaseIterable {
        case resolveEDL, csv, text, premiereXML, ffmeta, youtube, avidXML, fcpxml
        var title: String {
            switch self {
            case .resolveEDL: return "DaVinci Resolve Marker EDL (.edl)"
            case .csv: return "CSV (.csv)"
            case .text: return "Plain Text (.txt)"
            case .premiereXML: return "Premiere Pro (XML)"
            case .ffmeta: return "Chapter List — ffmpeg (.ffmeta)"
            case .youtube: return "Chapter List — YouTube (.txt)"
            case .avidXML: return "Avid Media Composer (XML)"
            case .fcpxml: return "Final Cut Pro (FCPXML)"
            }
        }
        var ext: String { ["edl", "csv", "txt", "xml", "ffmeta", "txt", "xml", "fcpxml"][rawValue] }
        /// Uses the comment keywords checkbox (E2's rule) rather than the EDL's notes checkbox.
        var keywordsInComments: Bool { self == .premiereXML || self == .avidXML }
        var type: UTType {
            if self == .premiereXML || self == .avidXML { return .xml }
            // FCP declares `com.apple.FinalCutPro.xml` (conforms to public.xml); without FCP the extension still names it.
            if self == .fcpxml { return UTType(filenameExtension: ext, conformingTo: .xml) ?? .xml }
            // No system type claims .ffmeta: a dynamic one would grey out the name field's extension, so plain text, which
            // `nameFieldStringValue` then names .ffmeta.
            if self == .ffmeta { return UTType(filenameExtension: ext, conformingTo: .plainText) ?? .plainText }
            return UTType(filenameExtension: ext) ?? .plainText
        }
    }

    private static let formatKey = "manifold.markers.exportFormat"
    private static let keywordsKey = "manifold.markers.edlKeywordsInNotes"
    /// E2 (§8): Premiere's own checkbox, off by default, kept apart from the EDL's so turning one on never turns on the other.
    private static let premiereKeywordsKey = "manifold.markers.premiereKeywordsInComments"
    /// Avid's own, for the same reason.
    private static let avidKeywordsKey = "manifold.markers.avidKeywordsInComments"

    // MARK: Export

    static func export(from model: MarkerModel, window: NSWindow?) {
        guard model.isActive, let basis = model.basis else { NSSound.beep(); return }
        guard !model.markers.isEmpty else {
            model.show("No markers to export.")
            NSSound.beep()
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Markers"
        panel.prompt = "Export"
        let accessory = ExportAccessory(format: Format(rawValue: UserDefaults.standard.integer(forKey: formatKey)) ?? .resolveEDL,
                                        keywords: UserDefaults.standard.bool(forKey: keywordsKey),
                                        premiereKeywords: UserDefaults.standard.bool(forKey: premiereKeywordsKey),
                                        avidKeywords: UserDefaults.standard.bool(forKey: avidKeywordsKey))
        panel.accessoryView = accessory.view
        panel.isExtensionHidden = false
        func applyFormat() {
            panel.allowedContentTypes = [accessory.format.type]
            panel.nameFieldStringValue = "\(model.clipName) markers.\(accessory.format.ext)"
        }
        accessory.onChange = { applyFormat() }
        applyFormat()

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                UserDefaults.standard.set(accessory.format.rawValue, forKey: formatKey)
                UserDefaults.standard.set(accessory.keywords, forKey: keywordsKey)
                UserDefaults.standard.set(accessory.premiereKeywords, forKey: premiereKeywordsKey)
                UserDefaults.standard.set(accessory.avidKeywords, forKey: avidKeywordsKey)
                let keywords: Bool
                switch accessory.format {
                case .premiereXML: keywords = accessory.premiereKeywords
                case .avidXML: keywords = accessory.avidKeywords
                default: keywords = accessory.keywords
                }
                write(model: model, basis: basis, format: accessory.format, keywordsInNotes: keywords, to: url)
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    private static func write(model: MarkerModel, basis: TimecodeBasis, format: Format, keywordsInNotes: Bool, to url: URL) {
        let markers = model.markers
        do {
            switch format {
            case .resolveEDL:
                let out = ResolveEDL.export(markers: markers, title: model.clipName, basis: basis,
                                            options: .init(appendKeywordsToNotes: keywordsInNotes))
                try Data(out.text.utf8).write(to: url, options: .atomic)
                NSLog("%@", MarkerLog.exported(.edl, report: out.report))
                var parts = ["Exported \(out.report.markers) marker\(out.report.markers == 1 ? "" : "s") to a Resolve EDL."]
                if out.report.multiLineNotes > 0 {
                    parts.append("\(out.report.multiLineNotes) multi-line note\(out.report.multiLineNotes == 1 ? " keeps its" : "s keep their") line breaks (Resolve’s own EDL export flattens them).")
                }
                if out.report.droppedBlankLines > 0 {
                    parts.append("\(out.report.droppedBlankLines) blank line\(out.report.droppedBlankLines == 1 ? " was" : "s were") left out of notes: an EDL cannot hold one.")
                }
                if out.report.droppedKeywords > 0 {
                    parts.append("\(out.report.droppedKeywords) marker\(out.report.droppedKeywords == 1 ? " has" : "s have") keywords; the EDL has no field for them (CSV and text keep them).")
                }
                if out.report.appendedKeywords > 0 { parts.append("Keywords were added to the notes.") }
                if out.report.replacedBars > 0 { parts.append("“|” became “/” in \(out.report.replacedBars).") }
                model.show(parts.joined(separator: " "))
            case .csv:
                try MarkerCSV.export(markers: markers, basis: basis).write(to: url, options: .atomic)
                NSLog("%@", MarkerLog.exported(.csv, count: markers.count))
                model.show("Exported \(markers.count) markers to CSV.")
            case .text:
                try Data(MarkerPlainText.export(markers: markers, fileName: model.fileName, basis: basis).utf8)
                    .write(to: url, options: .atomic)
                NSLog("%@", MarkerLog.exported(.text, count: markers.count))
                model.show("Exported \(markers.count) markers to text.")
            case .premiereXML:
                // User markers only: the file's chapters and XMP markers are exported after Convert (D-C5, §4.4).
                guard let media = model.premiereMedia else { NSSound.beep(); return }
                let unconverted = model.unconvertedChapters.count
                let out: (data: Data, report: PremiereXML.ExportReport)
                do {
                    out = try PremiereXML.export(markers: markers, sequenceName: model.clipName, media: media, basis: basis,
                                                 sequenceUUID: UUID(),
                                                 options: .init(appendKeywordsToComments: keywordsInNotes))
                } catch {
                    NSLog("%@", MarkerLog.exportRefusedRate())
                    model.show("Premiere Pro XML can’t state this file’s frame rate (\(basis.rateLabel) fps). Nothing was written.")
                    NSSound.beep()
                    return
                }
                try out.data.write(to: url, options: .atomic)
                NSLog("%@", MarkerLog.exported(xmeml: out.report, audioChannels: media.audioChannels,
                                               unconvertedFileMarkers: unconverted))
                model.show(PremiereXML.notice(out.report, unconvertedFileMarkers: unconverted))
            case .avidXML:
                // User markers only, as Premiere's (D-C5). No rate in the file: any rate is written (§10.3).
                let unconverted = model.unconvertedChapters.count
                let out = AvidMarkerXML.export(markers: markers, basis: basis,
                                               options: .init(appendKeywordsToComments: keywordsInNotes))
                try out.data.write(to: url, options: .atomic)
                NSLog("%@", MarkerLog.exported(avid: out.report, unconvertedFileMarkers: unconverted))
                model.show(AvidMarkerXML.notice(out.report, start: AvidMarkerXML.timecode(0, basis),
                                                unconvertedFileMarkers: unconverted))
            case .fcpxml:
                // User markers only (D-C5). One clip in an event, FCPXML 1.10 (§16.4); the media's path is in the file.
                guard let media = model.premiereMedia else { NSSound.beep(); return }
                let unconverted = model.unconvertedChapters.count
                let out: (data: Data, report: FCPXMLMarkers.ExportReport)
                do {
                    out = try FCPXMLMarkers.export(markers: markers, media: media, basis: basis,
                                                   eventName: "\(model.clipName) markers")
                } catch {
                    NSLog("%@", MarkerLog.exportRefusedRate(.fcpxml))
                    model.show("Final Cut Pro XML can’t state this file’s frame rate (\(basis.rateLabel) fps). Nothing was written.")
                    NSSound.beep()
                    return
                }
                try out.data.write(to: url, options: .atomic)
                NSLog("%@", MarkerLog.exported(fcpxml: out.report, unconvertedFileMarkers: unconverted))
                model.show(FCPXMLMarkers.notice(out.report, unconvertedFileMarkers: unconverted))
            case .ffmeta, .youtube:
                // Markers only, in elapsed time from the first frame (CHAPTER_MARKERS_PLAN §15.2-§15.3); the file's own
                // chapters after Convert (D-C5). `lastFrame + 1` frames, as Premiere's media takes it.
                let unconverted = model.unconvertedChapters.count
                let frameCount = model.lastFrame + 1
                let logFormat: MarkerLog.Format = format == .ffmeta ? .ffmeta : .youtube
                if format == .ffmeta, let out = MarkerFFMetadata.export(markers: markers, rate: basis.rate, frameCount: frameCount) {
                    try Data(out.text.utf8).write(to: url, options: .atomic)
                    NSLog("%@", MarkerLog.exported(ffmeta: out.report, unconvertedFileMarkers: unconverted))
                    var parts = ["Exported \(out.report.markers) chapter\(out.report.markers == 1 ? "" : "s") to ffmpeg metadata."]
                    if let line = MarkerChapterList.unconvertedNotice(unconverted) { parts.append(line) }
                    model.show(parts.joined(separator: " "))
                } else if format == .youtube, let out = MarkerYouTube.export(markers: markers, basis: basis, frameCount: frameCount) {
                    try Data(out.text.utf8).write(to: url, options: .atomic)
                    NSLog("%@", MarkerLog.exported(youtube: out.report, unconvertedFileMarkers: unconverted))
                    model.show(MarkerYouTube.notice(out.report, unconvertedFileMarkers: unconverted))
                } else {
                    NSLog("%@", MarkerLog.exportRefusedRate(logFormat))
                    model.show("A chapter list can’t state this file’s frame rate (\(basis.rateLabel) fps). Nothing was written.")
                    NSSound.beep()
                }
            }
        } catch {
            model.show("The markers couldn’t be written there. Choose another folder and try again.")
            NSSound.beep()
        }
    }

    // MARK: Import

    static func importMarkers(into model: MarkerModel, window: NSWindow?) {
        guard model.isActive else { NSSound.beep(); return }
        let panel = NSOpenPanel()
        panel.title = "Import Markers"
        panel.prompt = "Import"
        panel.message = "Choose a DaVinci Resolve marker EDL (.edl), an Avid Media Composer marker file (.xml) or a Final "
            + "Cut Pro XML file (.fcpxml, .fcpxmld)."
        // ⚠️ NO `allowedContentTypes`: the panel enables files by EXTENSION through its delegate (`.edl`, `.xml`, `.fcpxml`,
        // `.fcpxmld`, any case), whatever
        // type macOS has given the file. With content types, Frame.io's EDL was greyed out while Resolve's own could be
        // chosen (Robbie, 2026-11-15; docs/MARKERS_PLAN.md §16). The parser decides whether it holds markers.
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let filter = EDLPanelFilter()
        panel.delegate = filter
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            MainActor.assumeIsolated {
                withExtendedLifetime(filter) {}   // the panel holds its delegate weakly
                guard response == .OK, let url = panel.url else { return }
                // After the panel has gone, so an alert can take the window.
                DispatchQueue.main.async { MainActor.assumeIsolated { read(url, into: model, window: window) } }
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    private static func read(_ url: URL, into model: MarkerModel, window: NSWindow?) {
        guard let basis = model.basis else { return }
        // Final Cut's file by extension (a `.fcpxmld` bundle is a folder) or by content (an FCPXML saved as `.xml`).
        let ext = url.pathExtension.lowercased()
        if ext == "fcpxml" || ext == "fcpxmld"
            || (try? Data(contentsOf: url)).map(FCPXMLMarkers.looksLikeFCPXML) == true {
            readFCPXML(url, into: model, basis: basis, window: window)
            return
        }
        let parsed: ResolveEDL.Parsed
        // Avid's file is told apart by its content, not its extension: an `.xml` that isn't Avid's is refused below.
        var avid = false
        do {
            let data = try Data(contentsOf: url)
            if AvidMarkerXML.looksLikeAvid(data) || url.pathExtension.lowercased() == "xml" {
                avid = true
                let a = try AvidMarkerXML.parse(data)
                parsed = AvidMarkerXML.asEDL(a, basis: basis)
            } else {
                parsed = try ResolveEDL.parse(data)
            }
        } catch {
            NSLog("%@", MarkerLog.importFailed(avid ? .avid : .edl))
            alert(window, "No markers in that file.",
                  "Manifold imports Resolve marker EDLs (Timeline ▸ Export ▸ Timeline Markers to EDL), Avid Media "
                  + "Composer marker files (Markers window ▸ Export Markers, as XML) and Final Cut Pro XML (File ▸ Export XML).")
            return
        }
        var placement = ResolveEDL.place(parsed, basis: basis, lastFrame: model.lastFrame)
        var shift = 0
        if let h = placement.suggestedShiftHours {
            let sign = h < 0 ? "−" : "+"
            let amount = String(format: "%02d:00:00:00", abs(h))
            let a = NSAlert()
            a.messageText = "\(placement.outside.count) of \(parsed.entries.count) markers fall outside this file."
            a.informativeText = "This file starts at \(basis.label(0)). Shifted by \(sign)\(amount), every marker fits: "
                + "the \(avid ? "markers were" : "EDL was") probably made on a \(avid ? "sequence" : "timeline") starting at a "
                + "different hour (many tools assume 01:00:00:00)."
            a.addButton(withTitle: "Shift by \(sign)\(amount)")
            a.addButton(withTitle: "Import As Is")
            a.addButton(withTitle: "Cancel")
            let r = a.runModal()
            if r == .alertThirdButtonReturn { return }
            if r == .alertFirstButtonReturn {
                shift = h
                placement = ResolveEDL.place(parsed, basis: basis, lastFrame: model.lastFrame, shiftHours: h)
            }
        }
        let result = model.importMarkers(placement.markers)
        NSLog("%@", MarkerLog.imported(avid ? .avid : .edl, added: result.added.count, duplicates: result.identical, occupied: result.occupied,
                                       outside: placement.outside.count,
                                       unknownColors: placement.unknownColors, shiftHours: shift,
                                       dropFrameMismatch: placement.dropFrameMismatch))
        let added = result.added.count
        // Avid's file states no rate: its timecodes are read at this file's (§12).
        var lines = ["Imported \(added) marker\(added == 1 ? "" : "s")\(avid ? ", read at this file’s \(basis.rateLabel) fps" : "")."]
        if result.identical > 0 { lines.append("\(result.identical) already here, skipped.") }
        if result.occupied > 0 { lines.append("\(result.occupied) skipped: frame already has a marker.") }
        if !placement.outside.isEmpty {
            let list = placement.outside.prefix(12).map { String(format: "%03d", $0) }.joined(separator: ", ")
            let noun = avid ? "marker" : "event"
            lines.append("\(placement.outside.count) outside this file, skipped (\(noun)\(placement.outside.count == 1 ? "" : "s") \(list)\(placement.outside.count > 12 ? ", …" : "")).")
        }
        if placement.unknownColors > 0 { lines.append("\(placement.unknownColors) with an unknown color are Blue.") }
        if placement.dropFrameMismatch, avid {
            lines.append("The markers are in \(parsed.dropFrame == true ? "drop" : "non-drop") frame timecode and this file is \(basis.dropFrame ? "drop" : "non-drop") frame; timecodes were read as the markers state them.")
        } else if placement.dropFrameMismatch {
            lines.append("The EDL says \(parsed.dropFrame == true ? "drop" : "non-drop") frame and this file is \(basis.dropFrame ? "drop" : "non-drop") frame; timecodes were read as the EDL states them.")
        }
        if let title = parsed.title, !title.isEmpty, title != model.clipName, title != model.fileName {
            lines.append("The EDL is titled “\(title)”, not this file’s name.")
        }
        if lines.count > 1 {
            alert(window, lines[0], lines.dropFirst().joined(separator: "\n"))
        } else {
            model.show(lines[0])
        }
    }

    /// Final Cut Pro XML (docs/MARKER_EXPORT_PLAN.md §16.5, route A): the markers on every use of this file's clip, in the
    /// browser or in a project, placed by source time. Types become colors (standard Blue, to-do Red, completed Green,
    /// chapter Yellow + the "chapter" keyword).
    private static func readFCPXML(_ url: URL, into model: MarkerModel, basis: TimecodeBasis, window: NSWindow?) {
        let result: FCPXMLMarkers.ReadResult
        do {
            let data = try FCPXMLMarkers.document(at: url)
            result = try FCPXMLMarkers.read(data, fileName: model.fileName, rate: basis.rate, lastFrame: model.lastFrame)
        } catch FCPXMLMarkers.ReadError.noMatchingClip(let names) {
            NSLog("%@", MarkerLog.importRefused(fcpxml: "no clip of this file (\(names.count) clips with markers)"))
            let list = names.prefix(8).map { "“\($0)”" }.joined(separator: ", ")
            alert(window, "None of the clips in that file is this file.",
                  "It holds markers on \(list)\(names.count > 8 ? ", …" : ""). Open the file one of those clips uses, "
                  + "then import again.")
            return
        } catch FCPXMLMarkers.ReadError.rateMismatch {
            NSLog("%@", MarkerLog.importRefused(fcpxml: "frame rate differs"))
            alert(window, "That clip’s frame rate isn’t this file’s.",
                  "This file is \(basis.rateLabel) fps. Nothing was imported.")
            return
        } catch {
            NSLog("%@", MarkerLog.importRefused(fcpxml: "not FCPXML"))
            alert(window, "No markers in that file.",
                  "Manifold imports Final Cut Pro XML exported with File ▸ Export XML (.fcpxml or .fcpxmld).")
            return
        }
        let merged = model.importMarkers(result.markers)
        NSLog("%@", MarkerLog.imported(fcpxml: result, added: merged.added.count, duplicates: merged.identical,
                                       occupied: merged.occupied))
        let added = merged.added.count
        if result.markers.isEmpty && result.outside == 0 && result.retimed == 0 && result.repeated == 0 {
            // B0: markers added in a project are on the project's clip, so a browser clip exported alone has none (§16.2).
            alert(window, "No markers for this file in that file.",
                  "Markers added to a clip in a Final Cut project belong to that project: export the project, not the "
                  + "browser clip."
                  + (result.elsewhere > 0 ? " \(result.elsewhere) marker\(result.elsewhere == 1 ? " is" : "s are") on other clips or items." : ""))
            return
        }
        var lines = ["Imported \(added) marker\(added == 1 ? "" : "s") from Final Cut Pro."]
        if result.match == .onlyAsset { lines.append("No clip in the file is named for this file; the only clip with markers was used.") }
        if result.chapters > 0 { lines.append("Chapter markers are Yellow with the keyword “chapter”; to-dos are Red, completed to-dos Green.") }
        if merged.identical > 0 { lines.append("\(merged.identical) already here, skipped.") }
        if merged.occupied > 0 { lines.append("\(merged.occupied) skipped: frame already has a marker.") }
        if result.outside > 0 { lines.append("\(result.outside) outside this file, skipped.") }
        if result.rounded > 0 { lines.append("\(result.rounded) not on a frame, moved to the nearest.") }
        if result.retimed > 0 { lines.append("\(result.retimed) on a retimed use of the clip, not read.") }
        if result.elsewhere > 0 { lines.append("\(result.elsewhere) on other clips or items, not read.") }
        if result.unreadKeywordRanges > 0 {
            lines.append("\(result.unreadKeywordRanges) keyword range\(result.unreadKeywordRanges == 1 ? "" : "s") not at a marker, not read.")
        }
        if lines.count > 1 {
            alert(window, lines[0], lines.dropFirst().joined(separator: "\n"))
        } else {
            model.show(lines[0])
        }
    }

    private static func alert(_ window: NSWindow?, _ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        if let window { a.beginSheetModal(for: window) } else { a.runModal() }
    }
}

/// The save panel's format pop-up, the EDL's keywords checkbox, and, for Premiere Pro XML only, its own keywords
/// checkbox and a one-line note (docs/MARKER_EXPORT_PLAN.md §5).
@MainActor
private final class ExportAccessory: NSObject {
    let view: NSView
    private let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let checkbox = NSButton(checkboxWithTitle: "Add keywords to notes", target: nil, action: nil)
    private let premiereCheckbox = NSButton(checkboxWithTitle: "Add keywords to comments", target: nil, action: nil)
    private let premiereNote = NSTextField(labelWithString:
        "The file contains the media’s full path. Markers arrive in Premiere as Comment markers.")
    private let avidCheckbox = NSButton(checkboxWithTitle: "Add keywords to comments", target: nil, action: nil)
    private let avidNote = NSTextField(labelWithString:
        "Import onto a sequence that starts at this file’s start timecode.")
    private let fcpNote = NSTextField(labelWithString:
        "Imports into Final Cut as a new event holding this clip. Final Cut has no marker colors.")
    var onChange: (() -> Void)?

    var format: MarkerFileIO.Format { MarkerFileIO.Format(rawValue: popup.indexOfSelectedItem) ?? .resolveEDL }
    var keywords: Bool { checkbox.state == .on }
    var premiereKeywords: Bool { premiereCheckbox.state == .on }
    var avidKeywords: Bool { avidCheckbox.state == .on }

    init(format: MarkerFileIO.Format, keywords: Bool, premiereKeywords: Bool, avidKeywords: Bool) {
        let label = NSTextField(labelWithString: "Format:")
        popup.addItems(withTitles: MarkerFileIO.Format.allCases.map(\.title))
        popup.selectItem(at: format.rawValue)
        checkbox.state = keywords ? .on : .off
        checkbox.toolTip = "An EDL has no keyword field. On: keywords are added to the end of the note as [a, b]."
        premiereCheckbox.state = premiereKeywords ? .on : .off
        premiereCheckbox.toolTip = "Premiere markers have no keyword field. On: keywords are added to the end of the comment as [a, b]."
        premiereNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        premiereNote.textColor = .secondaryLabelColor
        avidCheckbox.state = avidKeywords ? .on : .off
        avidCheckbox.toolTip = "Avid markers have no keyword field. On: keywords are added to the end of the comment as [a, b]."
        avidNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        avidNote.textColor = .secondaryLabelColor
        fcpNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        fcpNote.textColor = .secondaryLabelColor
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        let stack = NSStackView(views: [row, checkbox, premiereCheckbox, premiereNote, avidCheckbox, avidNote, fcpNote])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        view = stack
        super.init()
        popup.target = self
        popup.action = #selector(changed)
        changed()
    }

    @objc private func changed() {
        let premiere = format == .premiereXML
        let avid = format == .avidXML
        checkbox.isEnabled = format == .resolveEDL
        // One keywords checkbox at a time; Final Cut keeps keywords as keyword ranges, so it has none.
        checkbox.isHidden = format.keywordsInComments || format == .fcpxml
        premiereCheckbox.isHidden = !premiere
        premiereNote.isHidden = !premiere
        avidCheckbox.isHidden = !avid
        avidNote.isHidden = !avid
        fcpNote.isHidden = format != .fcpxml
        onChange?()
    }
}

/// Enables `.edl`, `.xml`, `.fcpxml` and `.fcpxmld` files (any case) and folders in Import Markers…'s panel, by extension
/// alone (`ResolveEDL.isImportCandidate`, `.xml` for Avid, the two FCPXML forms for Final Cut). Which kind a file is, the
/// reader decides. A `.fcpxmld` is a package where Final Cut is installed, so it is chosen as a file; elsewhere it is a
/// folder, opened to reach its `Info.fcpxml`.
private final class EDLPanelFilter: NSObject, NSOpenSavePanelDelegate {
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        // Final Cut's bundle first: where FCP is installed it is a package, which the folder rule below would disable.
        if url.pathExtension.lowercased() == "fcpxmld" { return true }
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            // A folder can be opened; a package (an .app, a library) is a file here, and not an EDL.
            return !((try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false)
        }
        return ResolveEDL.isImportCandidate(url) || ["xml", "fcpxml", "fcpxmld"].contains(url.pathExtension.lowercased())
    }
}

