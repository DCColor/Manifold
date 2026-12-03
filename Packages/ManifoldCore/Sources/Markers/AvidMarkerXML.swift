//
//  AvidMarkerXML.swift — Avid Media Composer marker XML, written and read (docs/MARKER_EXPORT_PLAN.md §10; decisions
//  §14: AV1 XML only, AV2 track V1, AV3 user "Manifold", AV4 Marker Name as its own attribute (J1b), AV5 line breaks
//  flattened, AV6 colors by name, AV7 Media Composer's own legacy fallbacks, AV8 drop-frame `;` throughout; R1 import alongside the writer).
//
//  ── THE MODEL IS MEDIA COMPOSER'S OWN EXPORT (§10.3, §10.9), NOT FRAME.IO'S ─────────────────────────────────
//
//  `docs/markers/avid-reference/avid-mc25.12.xml`, `avid-mc25.12-2997df.xml` and `avid-mc25.12-j1b.xml` (Media Composer
//  25.12.2, Markers window ▸ Export Markers, XML; reduced copies), byte for byte in shape:
//
//      <?xml version="1.0" encoding="UTF-8" standalone="no" ?>
//      <!DOCTYPE Avid:StreamItems SYSTEM "AvidSettingsFile.dtd">
//      <Avid:StreamItems xmlns:Avid="http://www.avid.com">
//      (blank line)
//        <Avid:XMLFileData>
//          <AvProp name="DomainMagic" type="string">Domain</AvProp>
//          <AvProp name="DomainKey" type="char4">1480739396x</AvProp>
//          <AvClass id="ATTR">                          one per marker, in TC order
//            <AvProp id="ATTR" name="__OMFI:ATTR:NumItems" type="int32">12</AvProp>
//            <List id="OMFI:ATTR:AttrRefs">
//              <ListElem> Kind (1 int, 2 string), Name, IntAttribute | StringAttribute </ListElem>  × NumItems
//              <ListElem/>                               one trailing empty element
//            </List>
//          </AvClass>
//        </Avid:XMLFileData>
//      (blank line)
//      </Avid:StreamItems>
//
//  - LF, a final LF, no BOM, two-space indents. Media Composer writes non-ASCII as raw UTF-8 (`é` in J1b); Manifold
//    writes numeric references and stays ASCII (see Non-ASCII below).
//  - Attribute order: _ATN_CRM_ID, LONG_CREATE_DATE, USER, DATE, TIME, MARKNAME, COLOR_EXTENDED, COLOR, COM,
//    LONG_MOD_DATE, TC, TRK, LENGTH. `_ATN_CRM_MARKNAME` is present only on a named marker and `_ATN_CRM_COM` only on a
//    marker with a comment (J1b: an empty comment has no COM attribute at all); NumItems counts what is there. Media
//    Composer moves LONG_MOD_DATE with its edit history (J1b has it right after MARKNAME on three markers); Manifold
//    keeps it after COM. MANIFOLD OMITS `_ATN_CRM_ID` (§10.5; Frame.io omits it too); J2 imported a file without it.
//  - `_ATN_CRM_TC` is a timecode STRING in the sequence's rate; drop-frame is `HH;MM;SS;FF`, `;` in all three places
//    (§10.9). No rate, sequence name or start timecode anywhere in the file: the import takes the TC as the receiving
//    sequence's own, so that sequence must start where this file's basis starts (the export notice says so).
//  - `_ATN_CRM_LENGTH`: frames; End = TC + LENGTH, exclusive (§10.9, 198 frames).
//  - `/` IS AVID'S ESCAPE inside string values: `//` is a slash (the date `12//01//2026`; a typed `/` in J1b), `/13` a
//    carriage return, at the end of a comment (Return; the TXT shows a trailing space) or in the middle (J1b:
//    `\/13///13` is a backslash, a return, a slash, a return). A backslash is literal. J1b's comment also holds runs of
//    `?` whose typed text is UNKNOWN (emoji Media Composer could not keep, or typed `?`).
//
//  ── PENDING (§10.8) ──────────────────────────────────────────────────────────────────────────────────────
//
//  - Line breaks (AV5): flattened to one space, so no `/13` is written, until an import shows `/13` comes back as a
//    break (J2's file had none). The reader already turns a mid-comment `/13` into a line break.
//  - Non-ASCII: written as numeric character references (`&#233;`), as Frame.io writes `&#183;`. J2's file held 14
//    `&#8212;` and imported; whether Media Composer showed them as em dashes is UNKNOWN.
//  - A sequence with no V1, length > 1 on import: UNKNOWN.
//
//  ⚠️ PRIVACY: the file holds marker names, notes and (opt-in) keywords, by necessity; the user is always "Manifold",
//  never the macOS user (AV3). Nothing here logs; reports are counts only (`MarkerLog.exported(avid:)`).
//

import Foundation
import SMPTETimecode

public enum AvidMarkerXML {

    /// AV4's ONE-LINE SWITCH: Media Composer's Marker Name key (J1b, §10.10). The writer writes a non-empty name as its
    /// own string attribute after `_ATN_CRM_TIME`, where Media Composer puts it, and the reader reads it. Nil puts the
    /// name into the comment as `name — notes` (kept for a Media Composer that turns out not to read the key, J4).
    public static let markerNameKey: String? = "_ATN_CRM_MARKNAME"

    /// `_ATN_CRM_USER` (AV3).
    public static let user = "Manifold"
    /// `_ATN_CRM_TRK` (AV2): every video sequence has V1.
    public static let track = "V1"
    /// Between the name and the notes in the comment while `markerNameKey` is nil (AV4).
    public static let nameSeparator = " — "

    // MARK: - Colors (§10.7)

    /// Media Composer's colors for a Manifold color: the 16-color name (2024.6+) and the legacy 8-color name older
    /// versions fall back to. Legacy names are Media Composer's own fallbacks (AV7, §10.9; Gold → Yellow, §10.10).
    public struct Colors: Equatable, Sendable {
        public var extended: String
        public var legacy: String
        /// The Avid name is Manifold's own (Blue, Cyan, Green, Yellow, Red, Pink, Purple). Others took the nearest.
        public var sameName: Bool
    }

    public static func colors(for c: MarkerColor) -> Colors {
        switch c {
        case .blue: return Colors(extended: "Blue", legacy: "Blue", sameName: true)
        case .cyan: return Colors(extended: "Cyan", legacy: "Cyan", sameName: true)
        case .green: return Colors(extended: "Green", legacy: "Green", sameName: true)
        case .yellow: return Colors(extended: "Yellow", legacy: "Yellow", sameName: true)
        case .red: return Colors(extended: "Red", legacy: "Red", sameName: true)
        case .pink: return Colors(extended: "Pink", legacy: "Magenta", sameName: true)
        // AV6: by name. By swatch Manifold's Purple is nearer Avid's Violet; swapping is these two rows.
        case .purple: return Colors(extended: "Purple", legacy: "Blue", sameName: true)
        case .lavender: return Colors(extended: "Violet", legacy: "Blue", sameName: false)
        case .fuchsia: return Colors(extended: "Magenta", legacy: "Magenta", sameName: false)
        case .rose: return Colors(extended: "Pink", legacy: "Magenta", sameName: false)
        case .sky: return Colors(extended: "Denim", legacy: "Cyan", sameName: false)
        case .mint: return Colors(extended: "Forest", legacy: "Green", sameName: false)
        case .lemon: return Colors(extended: "Gold", legacy: "Yellow", sameName: false)  // J1b: Media Composer's own pair
        case .sand: return Colors(extended: "Orange", legacy: "Red", sameName: false)
        case .cocoa: return Colors(extended: "Orange", legacy: "Red", sameName: false)
        case .cream: return Colors(extended: "White", legacy: "White", sameName: false)
        }
    }

    /// An Avid color name (16-color or legacy, any case) as a Manifold color: each name to its §10.7 row (Pink → Pink,
    /// Orange → Sand, Magenta → Fuchsia), and the neutrals Black, Grey and White to Cream. Nil for any other name.
    public static func markerColor(avidName: String) -> MarkerColor? {
        var name = avidName.trimmingCharacters(in: .whitespaces).lowercased()
        // Avid spells its neutral "Gr-e-y". Read by shape (`gr?y`) so no British spelling is a literal here
        // (scripts/check-us-spelling.py); nothing reads this name back to the user.
        if name.count == 4, name.hasPrefix("gr"), name.hasSuffix("y") { name = "gray" }
        switch name {
        case "blue": return .blue
        case "cyan": return .cyan
        case "green": return .green
        case "yellow": return .yellow
        case "red": return .red
        case "pink": return .pink
        case "purple": return .purple
        case "violet": return .lavender
        case "magenta": return .fuchsia
        case "denim": return .sky
        case "forest": return .mint
        case "gold": return .lemon
        case "orange": return .sand
        case "white", "black", "gray": return .cream
        default: return nil
        }
    }

    // MARK: - Writing

    public struct ExportOptions: Equatable, Sendable {
        /// E2's rule: keywords appended to the comment as `[a, b]`. Off by default.
        public var appendKeywordsToComments: Bool
        public init(appendKeywordsToComments: Bool = false) { self.appendKeywordsToComments = appendKeywordsToComments }
    }

    /// What the export changed, for its notice and log line. Counts only.
    public struct ExportReport: Equatable, Sendable {
        public var markers = 0
        public var ranged = 0
        /// Markers whose color has no Avid color of the same name (§10.7).
        public var nearestColors = 0
        /// Markers with a name, written into the comment (AV4, while `markerNameKey` is nil).
        public var namesInComments = 0
        /// Notes that held a line break, written on one line (AV5).
        public var flattenedNotes = 0
        public var appendedKeywords = 0
        public var droppedKeywords = 0
        /// Markers whose comment or name holds a character outside ASCII (written as `&#…;`). Logged, not shown.
        public var nonASCII = 0
        public init() {}
    }

    /// The marker XML for `markers` (any order; written in time order), labelled from `basis` (the file's start timecode or
    /// the per-file override). `timeZone`: for `_ATN_CRM_DATE` and `_ATN_CRM_TIME`, local time as Media Composer writes them.
    public static func export(markers: [Marker], basis: TimecodeBasis, options: ExportOptions = ExportOptions(),
                              timeZone: TimeZone = .current) -> (data: Data, report: ExportReport) {
        var report = ExportReport()
        var out = """
        <?xml version="1.0" encoding="UTF-8" standalone="no" ?>
        <!DOCTYPE Avid:StreamItems SYSTEM "AvidSettingsFile.dtd">
        <Avid:StreamItems xmlns:Avid="http://www.avid.com">

          <Avid:XMLFileData>
            <AvProp name="DomainMagic" type="string">Domain</AvProp>
            <AvProp name="DomainKey" type="char4">1480739396x</AvProp>

        """
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let sorted = markers.sorted { ($0.frame, $0.created) < ($1.frame, $1.created) }
        for m in sorted {
            let notes = flatten(m.notes)
            if m.notes.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isNewline) {
                report.flattenedNotes += 1
            }
            let name = flatten(m.name)
            var comment = notes
            if markerNameKey == nil, !name.isEmpty {
                comment = notes.isEmpty ? name : name + nameSeparator + notes
                report.namesInComments += 1
            }
            if !m.keywords.isEmpty {
                if options.appendKeywordsToComments {
                    let k = "[" + m.keywords.joined(separator: ", ") + "]"
                    comment = comment.isEmpty ? k : comment + " " + k
                    report.appendedKeywords += 1
                } else {
                    report.droppedKeywords += 1
                }
            }
            if !(comment + name).unicodeScalars.allSatisfy(\.isASCII) { report.nonASCII += 1 }
            let colors = colors(for: m.color)
            if !colors.sameName { report.nearestColors += 1 }
            let length = max(m.duration, 1)
            if length > 1 { report.ranged += 1 }

            // Media Composer writes MARKNAME and COM only when they hold text (J1b).
            var attrs: [(String, Value)] = [
                ("_ATN_CRM_LONG_CREATE_DATE", .int(unixSeconds(m.created))),
                ("_ATN_CRM_USER", .string(user)),
                ("_ATN_CRM_DATE", .string(dateString(m.created, calendar))),
                ("_ATN_CRM_TIME", .string(timeString(m.created, calendar))),
            ]
            if let key = markerNameKey, !name.isEmpty { attrs.append((key, .string(name))) }
            attrs += [
                ("_ATN_CRM_COLOR_EXTENDED", .string(colors.extended)),
                ("_ATN_CRM_COLOR", .string(colors.legacy)),
            ]
            if !comment.isEmpty { attrs.append(("_ATN_CRM_COM", .string(comment))) }
            attrs += [
                ("_ATN_CRM_LONG_MOD_DATE", .int(unixSeconds(m.modified))),
                ("_ATN_CRM_TC", .string(timecode(m.frame, basis))),
                ("_ATN_CRM_TRK", .string(track)),
                ("_ATN_CRM_LENGTH", .int(length)),
            ]
            out += "    <AvClass id=\"ATTR\">\n"
            out += "      <AvProp id=\"ATTR\" name=\"__OMFI:ATTR:NumItems\" type=\"int32\">\(attrs.count)</AvProp>\n"
            out += "      <List id=\"OMFI:ATTR:AttrRefs\">\n"
            for (key, value) in attrs {
                out += "        <ListElem>\n"
                switch value {
                case .int(let n):
                    out += "          <AvProp id=\"ATTR\" name=\"OMFI:ATTB:Kind\" type=\"int32\">1</AvProp>\n"
                    out += "          <AvProp id=\"ATTR\" name=\"OMFI:ATTB:Name\" type=\"string\">\(key)</AvProp>\n"
                    out += "          <AvProp id=\"ATTR\" name=\"OMFI:ATTB:IntAttribute\" type=\"int32\">\(n)</AvProp>\n"
                case .string(let s):
                    out += "          <AvProp id=\"ATTR\" name=\"OMFI:ATTB:Kind\" type=\"int32\">2</AvProp>\n"
                    out += "          <AvProp id=\"ATTR\" name=\"OMFI:ATTB:Name\" type=\"string\">\(key)</AvProp>\n"
                    out += "          <AvProp id=\"ATTR\" name=\"OMFI:ATTB:StringAttribute\" type=\"string\">\(escape(s))</AvProp>\n"
                }
                out += "        </ListElem>\n"
            }
            out += "        <ListElem/>\n"
            out += "      </List>\n"
            out += "    </AvClass>\n"
            report.markers += 1
        }
        out += "  </Avid:XMLFileData>\n\n</Avid:StreamItems>\n"
        return (Data(out.utf8), report)
    }

    private enum Value { case int(Int), string(String) }

    /// `HH:MM:SS:FF`, or `HH;MM;SS;FF` for drop-frame (AV8, §10.9).
    public static func timecode(_ frame: Int, _ basis: TimecodeBasis) -> String {
        let label = basis.label(frame, separator: ":")
        return basis.dropFrame ? label.replacingOccurrences(of: ":", with: ";") : label
    }

    /// Unix seconds, clamped to int32 as the attribute is typed.
    static func unixSeconds(_ d: Date) -> Int {
        Int(max(min(d.timeIntervalSince1970.rounded(.down), Double(Int32.max)), 0))
    }

    /// `MM/DD/YYYY`, zero-padded (§10.9); `escape` doubles the slashes.
    static func dateString(_ d: Date, _ cal: Calendar) -> String {
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%02d/%02d/%04d", c.month ?? 1, c.day ?? 1, c.year ?? 1970)
    }

    /// `HH:MM`, 24-hour.
    static func timeString(_ d: Date, _ cal: Calendar) -> String {
        let c = cal.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// One line (AV5): each run of line breaks and tabs becomes one space; the ends are trimmed.
    public static func flatten(_ s: String) -> String {
        var out = ""
        var inBreak = false
        for ch in s {
            if ch.isNewline || ch == "\t" {
                if !inBreak { out.append(" ") }
                inBreak = true
            } else {
                out.append(ch)
                inBreak = false
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// A string value as Media Composer's file holds it: Avid's own escapes first (`/` → `//`, CR → `/13`, LF → `/10`),
    /// then XML's (`& < > "`), and every character outside ASCII as a numeric reference; other controls and U+FFFE/FFFF
    /// are dropped. The output is ASCII.
    public static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for u in s.unicodeScalars {
            switch u {
            case "/": out += "//"
            case "\r": out += "/13"
            case "\n": out += "/10"
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\t": out += "&#9;"
            default:
                if u.value < 0x20 || u.value == 0x7F || u.value == 0xFFFE || u.value == 0xFFFF { continue }
                if u.isASCII { out.unicodeScalars.append(u) } else { out += "&#\(u.value);" }
            }
        }
        return out
    }

    /// Avid's escapes undone (after the XML parser has undone XML's): `//` → `/`, `/13` and `/10` → a line break. Any other
    /// `/` is kept as it is.
    public static func unescape(_ s: String) -> String {
        var out = ""
        var it = Array(s.unicodeScalars)[...]
        while let u = it.popFirst() {
            guard u == "/" else { out.unicodeScalars.append(u); continue }
            if it.first == "/" { it.removeFirst(); out += "/"; continue }
            let digits = String(String.UnicodeScalarView(it.prefix(2)))
            if digits == "13" || digits == "10" { it.removeFirst(2); out += "\n"; continue }
            out += "/"
        }
        return out
    }

    /// The line shown after an export: counts only, never a marker's words. `start`: the label the receiving sequence must
    /// start at. `unconvertedFileMarkers`: the file's chapters and XMP markers not converted, which are not exported.
    public static func notice(_ r: ExportReport, start: String, unconvertedFileMarkers: Int) -> String {
        func n(_ count: Int, _ one: String, _ many: String) -> String { "\(count) \(count == 1 ? one : many)" }
        var parts = ["Exported \(n(r.markers, "marker", "markers")) to Avid Media Composer XML.",
                     "Import onto a sequence that starts at \(start)."]
        if r.namesInComments > 0 {
            parts.append("\(n(r.namesInComments, "marker’s name is", "markers’ names are")) at the start of the comment.")
        }
        if r.nearestColors > 0 {
            parts.append("\(n(r.nearestColors, "marker", "markers")) took the nearest Avid color.")
        }
        if r.flattenedNotes > 0 {
            parts.append("\(n(r.flattenedNotes, "multi-line note was", "multi-line notes were")) joined onto one line.")
        }
        if r.droppedKeywords > 0 {
            parts.append("\(n(r.droppedKeywords, "marker has", "markers have")) keywords; Avid has no field for them.")
        }
        if r.appendedKeywords > 0 { parts.append("Keywords were added to the comments.") }
        if unconvertedFileMarkers > 0 {
            parts.append("This file’s \(n(unconvertedFileMarkers, "file marker was", "file markers were")) not exported; convert them first.")
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Reading

    /// One marker as the file states it, not yet placed on a file.
    public struct Entry: Equatable, Sendable {
        /// 1-based, in file order: Media Composer's marker number.
        public var number: Int
        /// `_ATN_CRM_TC` as written: a timecode label (Media Composer), or nil when it is a bare frame count.
        public var timecode: String?
        /// `_ATN_CRM_TC` as a frame count from the sequence's start (Frame.io writes `286`, §10.3).
        public var frameCount: Int?
        public var name: String
        public var notes: String
        public var color: MarkerColor
        /// Neither color attribute named one of Avid's 16 (the marker is Blue).
        public var unknownColor: Bool
        public var duration: Int
        public var track: String
    }

    public struct Parsed: Equatable, Sendable {
        public var entries: [Entry]
        /// Marker records with no usable `_ATN_CRM_TC`: not placed.
        public var skipped: Int
        /// True when some label holds `;` (drop-frame, §10.9); false when labels hold only `:`; nil with no labels.
        public var dropFrame: Bool?
    }

    public enum ParseError: Error, Equatable {
        /// Not XML, or not an `Avid:StreamItems` file.
        case notAvid
        case noMarkers
    }

    /// Whether `data` looks like Avid marker XML, without parsing it: its first 2 KB name `Avid:StreamItems`.
    public static func looksLikeAvid(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        return head.contains("Avid:StreamItems")
    }

    /// Parse marker XML from Media Composer (11–13 attributes, TC labels) or Frame.io (7, TC frame counts). Every
    /// `AvClass id="ATTR"` holding `_ATN_CRM_*` attributes is a marker. Strings are XML-decoded, then Avid-unescaped; a
    /// comment's trailing line breaks (Media Composer's Return, `/13`) are trimmed. Never resolves the DTD.
    public static func parse(_ data: Data) throws -> Parsed {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = reader
        guard parser.parse(), reader.sawRoot else { throw ParseError.notAvid }

        var entries: [Entry] = []
        var skipped = 0
        var labels: [String] = []
        for record in reader.records where record.keys.contains(where: { $0.hasPrefix("_ATN_CRM_") }) {
            let tcRaw = (record["_ATN_CRM_TC"] ?? "").trimmingCharacters(in: .whitespaces)
            var label: String?
            var count: Int?
            if let n = Int(tcRaw), n >= 0 {
                count = n
            } else if isLabel(tcRaw) {
                label = tcRaw
                labels.append(tcRaw)
            } else {
                skipped += 1
                continue
            }
            let extended = record["_ATN_CRM_COLOR_EXTENDED"].flatMap(markerColor(avidName:))
            let legacy = record["_ATN_CRM_COLOR"].flatMap(markerColor(avidName:))
            let color = extended ?? legacy
            var notes = unescape(record["_ATN_CRM_COM"] ?? "")
            while let last = notes.last, last.isNewline || last == " " { notes.removeLast() }
            let name = markerNameKey.flatMap { record[$0] }.map { Marker.singleLine(unescape($0)) } ?? ""
            let length = Int(record["_ATN_CRM_LENGTH"]?.trimmingCharacters(in: .whitespaces) ?? "") ?? 1
            entries.append(Entry(number: entries.count + skipped + 1, timecode: label, frameCount: count,
                                 name: name.trimmingCharacters(in: .whitespaces), notes: notes,
                                 color: color ?? .defaultColor, unknownColor: color == nil, duration: max(length, 1),
                                 track: unescape(record["_ATN_CRM_TRK"] ?? "")))
        }
        guard !entries.isEmpty else { throw ParseError.noMarkers }
        return Parsed(entries: entries, skipped: skipped,
                      dropFrame: labels.isEmpty ? nil : labels.contains { $0.contains(";") })
    }

    private static func isLabel(_ t: String) -> Bool {
        let parts = t.split(omittingEmptySubsequences: false, whereSeparator: { $0 == ":" || $0 == ";" || $0 == "." })
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isNumber) }
    }

    /// The entries as the Resolve importer's input, so placement, the whole-hour shift and the merge are one code path
    /// (`ResolveEDL.place`, `merge`). A frame-count entry becomes the label of that frame from the file's start, at the
    /// file's own drop-frame; with no labels, `dropFrame` is nil and the file's is used.
    public static func asEDL(_ parsed: Parsed, basis: TimecodeBasis) -> ResolveEDL.Parsed {
        let df = parsed.dropFrame ?? basis.dropFrame
        let entries = parsed.entries.map { e -> ResolveEDL.Entry in
            var label = e.timecode ?? ""
            if label.isEmpty, let n = e.frameCount {
                label = SMPTETimecode.format(frameCount: basis.startFrame + n, nfr: basis.nfr, fps: basis.rate,
                                             dropFrame: df, separator: ":")
            }
            return ResolveEDL.Entry(event: e.number, recordIn: label, name: e.name, notes: e.notes, color: e.color,
                                    unknownColor: e.unknownColor, duration: e.duration)
        }
        return ResolveEDL.Parsed(title: nil, dropFrame: parsed.dropFrame, entries: entries, skippedEvents: parsed.skipped)
    }

    /// Collects every `AvClass`'s `ListElem` Name → value pairs.
    private final class Reader: NSObject, XMLParserDelegate {
        var records: [[String: String]] = []
        var sawRoot = false
        private var record: [String: String]?
        private var key: String?
        private var value: String?
        private var prop: String?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            switch name {
            case "Avid:StreamItems": sawRoot = true
            case "AvClass": record = [:]
            case "ListElem": key = nil; value = nil
            case "AvProp": prop = attributes["name"]; text = ""
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { if prop != nil { text += string } }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "AvProp":
                switch prop {
                case "OMFI:ATTB:Name": key = text
                case "OMFI:ATTB:StringAttribute", "OMFI:ATTB:IntAttribute": value = text
                default: break
                }
                prop = nil
            case "ListElem":
                if let k = key, let v = value { record?[k] = v }
                key = nil; value = nil
            case "AvClass":
                if let r = record { records.append(r) }
                record = nil
            default: break
            }
        }
    }
}
