//
//  FCPXMLMarkers.swift — Final Cut Pro markers as FCPXML, written and read (docs/MARKER_EXPORT_PLAN.md §16; decisions
//  §14 FC1 colors dropped and counted, FC2 one asset-clip in an event, FC3 FCPXML 1.10; §16.7 FB1–FB6; E1 no color
//  becomes a to-do).
//
//  ── THE MODEL IS FINAL CUT'S OWN EXPORT (B0, §16), VALIDATED AGAINST ITS 1.10 DTD ───────────────────────────
//
//  `docs/markers/fcp-reference/fcp13.0-1.15-project.fcpxml` (FCP 13.0, File ▸ Export XML; a reduced copy) holds every
//  marker type FCP has, in this shape:
//
//      <marker start="36285249/10000s" duration="1001/30000s" value="Standard é / test"/>
//      <marker start="…" duration="1001/30000s" value="To do item" completed="0"/>
//      <marker start="…" duration="1001/30000s" value="To Do completed" completed="1"/>
//      <chapter-marker start="…" duration="1001/30000s" value="Chapter" posterOffset="11/30s"/>
//      <marker start="…" duration="1001/30000s" value=""/>
//
//  - TIMES ARE RATIONAL SECONDS. FCP writes an asset's or a browser clip's times as frames × frameDuration unreduced
//    (`107999892/30000s`) and a marker's reduced (`36285249/10000s`), `0s` for zero: the reader takes any `n/ds`, `ns` or
//    decimal. The writer writes every time FCP's first way (`stamp`): visibly a whole number of frames.
//  - A MARKER'S `start` IS IN ITS CLIP'S SOURCE TIME, the media's own: the asset's `start` is the media's start
//    timecode as a frame count × frameDuration (01:00:00;00 DF = 107892 × 1001/30000 s), and a marker on a trimmed clip
//    in a project keeps its source time. So frame in the file = (marker start − asset start) / frameDuration, whether the
//    clip is in the browser or in a project, trimmed or not (§16.3).
//  - Drop frame is `tcFormat="DF"` only: no time in the file is a label.
//  - Names are raw UTF-8 (`é` as C3 A9), `/` literal; an empty name is `value=""`, as FCP writes it.
//  - `posterOffset` is relative to the chapter marker's start (§16.3). Not written (FB4); ignored on read.
//
//  ── WRITING (§16.4) ─────────────────────────────────────────────────────────────────────────────────────
//
//  FCPXML 1.10: `resources` (one `format`, one `asset` with a `media-rep`) → `event` → one `asset-clip` holding the
//  markers. Every element and attribute written is in FCP 13.0's `FCPXMLv1_10.dtd`; the tests validate every golden file
//  against it with xmllint, read in place from the app bundle, and skip where FCP is absent.
//
//  - A marker with the keyword "chapter" (any case: Convert's, CHAPTER_MARKERS_PLAN D-C4) is a `chapter-marker`; every
//    other marker a standard `marker` with no `completed` (E1). Colors are dropped (FC1) and counted.
//  - The asset's `start` is the FILE'S OWN start timecode, never the per-file override: FCP reads the media's own (E4
//    deferred, F2 UNKNOWN). With an override in force the notice says it was not written.
//  - Durations: the marker's own (FB1), switchable to one frame by `writesRealDurations` if F3 shows FCP truncates or
//    refuses longer ones.
//  - Keywords other than "chapter": one `keyword` range over the marker's span, comma-separated.
//  - FCP 13.0 DROPS A MARKER THAT STARTS INSIDE ANOTHER MARKER'S RANGE on import (§16.9, F1). The writer shortens such a
//    ranged marker to end on the frame before the next marker (`keepNested`) and the notice counts it.
//
//  ── PENDING (§16, F1–F6) ─────────────────────────────────────────────────────────────────────────────────
//
//  FCP 13.0 imports 1.10, a nameless `format`, and a marker longer than a frame (§16.9, F1 and F3). Still UNKNOWN: a
//  two-line note (F3), whether a marker on the frame right after a range is kept (test-c2), and what FCP does with audio
//  attributes that disagree with the media (F4).
//
//  ⚠️ PRIVACY: the file holds marker names, notes, keywords and the media's full path, by necessity. Nothing here logs;
//  reports are counts only (`MarkerLog.exported(fcpxml:)`, `MarkerLog.imported`).
//

import Foundation
import SMPTETimecode

public enum FCPXMLMarkers {

    /// FB1's ONE-LINE SWITCH: true writes each marker's own duration; false writes one frame, as FCP's own export does.
    public static let writesRealDurations = true

    /// The version written (FC3).
    public static let version = "1.10"

    /// The keyword that makes a marker a chapter, and that a chapter-marker brings back (§4.3).
    public static let chapterKeyword = "chapter"

    /// The media the clip refers to. Premiere's description serves both: url, frames, picture size, audio.
    public typealias Media = PremiereXML.Media

    // MARK: - Rational time

    /// Seconds as an exact fraction, as FCPXML writes times.
    public struct Time: Equatable, Hashable, Sendable, Comparable {
        public var num: Int
        public var den: Int

        public init(_ num: Int, _ den: Int = 1) {
            precondition(den != 0)
            let sign = den < 0 ? -1 : 1
            let g = Self.gcd(abs(num), abs(den))
            self.num = sign * num / max(g, 1)
            self.den = sign * den / max(g, 1)
        }

        static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }

        /// `n/ds`, or `ns` when the denominator is 1 (`0s`, `3600s`), reduced: FCP's own spelling.
        public var string: String { den == 1 ? "\(num)s" : "\(num)/\(den)s" }

        public static func * (t: Time, n: Int) -> Time { Time(t.num * n, t.den) }
        public static func + (a: Time, b: Time) -> Time { Time(a.num * b.den + b.num * a.den, a.den * b.den) }
        public static func - (a: Time, b: Time) -> Time { Time(a.num * b.den - b.num * a.den, a.den * b.den) }
        public static func < (a: Time, b: Time) -> Bool { a.num * b.den < b.num * a.den }

        /// `self / unit`, rounded to the nearest whole number (halves away from zero), and whether it was exact.
        public func frames(of unit: Time) -> (frames: Int, exact: Bool) {
            let n = num * unit.den, d = den * unit.num
            let q = Double(n) / Double(d)
            return (Int(q.rounded()), n % d == 0)
        }

        /// Parse a time attribute: `1001/30000s`, `5s`, `0s`, `1.5s`; the `s` may be missing. Nil for anything else.
        public static func parse(_ raw: String) -> Time? {
            var t = raw.trimmingCharacters(in: .whitespaces)
            if t.hasSuffix("s") { t.removeLast() }
            if let slash = t.firstIndex(of: "/") {
                guard let n = Int(t[..<slash]), let d = Int(t[t.index(after: slash)...]), d != 0 else { return nil }
                return Time(n, d)
            }
            if let n = Int(t) { return Time(n) }
            let parts = t.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[1].count <= 9, parts[1].allSatisfy(\.isNumber),
                  let whole = Int(parts[0].isEmpty ? "0" : String(parts[0])), let frac = Int(parts[1].isEmpty ? "0" : String(parts[1]))
            else { return nil }
            let scale = Int(pow(10, Double(parts[1].count)))
            let negative = parts[0].hasPrefix("-")
            return Time(whole * scale + (negative ? -frac : frac), scale)
        }
    }

    /// One frame at `basis`'s rate: `1/n` for an integer rate, `1001/(n·1000)s` for an NTSC one. Nil for any other rate:
    /// never guessed (the same rule as Premiere's xmeml).
    public static func frameDuration(_ basis: TimecodeBasis) -> Time? {
        frameDuration(rate: basis.rate)
    }

    public static func frameDuration(rate r: Double) -> Time? {
        guard r > 0, r.isFinite else { return nil }
        let n = Int(r.rounded())
        if n > 0, abs(r - Double(n)) < 0.0005 { return Time(1, n) }
        let ntsc = Int((r * 1001 / 1000).rounded())
        if ntsc > 0, abs(r - Double(ntsc) * 1000 / 1001) < 0.0005 { return Time(1001, ntsc * 1000) }
        return nil
    }

    // MARK: - Writing

    public enum ExportError: Error, Equatable {
        /// The rate is neither an integer rate nor an NTSC one: FCPXML's frameDuration can't state it exactly.
        case unsupportedRate
    }

    /// What the export changed, for its notice and log line. Counts only.
    public struct ExportReport: Equatable, Sendable {
        public var markers = 0
        public var chapters = 0
        public var ranged = 0
        /// Ranged markers shortened to end before a marker that starts inside them, which FCP would drop (§16.9).
        public var shortened = 0
        /// Standard markers whose color is not Blue, FCP's own color for one: their color is lost (FC1).
        public var droppedColors = 0
        /// Markers whose keywords other than "chapter" became a keyword range.
        public var keywordRanges = 0
        public var notes = 0
        /// A per-file start override was in force: the asset carries the file's own start instead (§16.4).
        public var overrideNotWritten = false
        public init() {}
    }

    /// `frames` × `fd` as FCP writes an asset's start: the numerator unreduced over frameDuration's denominator
    /// (`107999892/30000s`), or whole seconds when it divides (`0s`, `3600s`).
    public static func stamp(_ frames: Int, _ fd: Time) -> String {
        let n = frames * fd.num
        return n % fd.den == 0 ? "\(n / fd.den)s" : "\(n)/\(fd.den)s"
    }

    /// The FCPXML for `markers` (any order; written in time order) on one clip of `media`, in an event named
    /// `eventName`. `basis` gives the rate and the file's own start timecode.
    public static func export(markers: [Marker], media: Media, basis: TimecodeBasis, eventName: String) throws
        -> (data: Data, report: ExportReport) {
        guard let fd = frameDuration(basis) else { throw ExportError.unsupportedRate }
        var report = ExportReport()
        let ownStart = basis.fileStartFrame ?? 0
        report.overrideNotWritten = basis.source == .override
        let dropFrame = basis.fileStartFrame != nil && basis.dropFrame
        let start = stamp(ownStart, fd)
        let duration = stamp(media.frameCount, fd)
        let fileName = media.url.lastPathComponent
        let clipName = (fileName as NSString).deletingPathExtension

        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>

        <fcpxml version="\(version)">
            <resources>

        """
        out += "        <format id=\"r1\" frameDuration=\"\(fd.string)\" width=\"\(media.width)\" height=\"\(media.height)\"/>\n"
        var asset = "        <asset id=\"r2\" name=\"\(escape(clipName))\" start=\"\(start)\" duration=\"\(duration)\""
            + " hasVideo=\"1\" format=\"r1\" videoSources=\"1\""
        if media.audioChannels > 0 {
            asset += " hasAudio=\"1\" audioSources=\"1\" audioChannels=\"\(media.audioChannels)\" audioRate=\"\(media.audioSampleRate)\""
        }
        out += asset + ">\n"
        out += "            <media-rep kind=\"original-media\" src=\"\(escape(fileURL(media.url)))\"/>\n"
        out += "        </asset>\n"
        out += "    </resources>\n"
        out += "    <event name=\"\(escape(eventName))\">\n"
        out += "        <asset-clip ref=\"r2\" name=\"\(escape(clipName))\" start=\"\(start)\" duration=\"\(duration)\""
            + " format=\"r1\" tcFormat=\"\(dropFrame ? "DF" : "NDF")\">\n"

        let sorted = markers.sorted { ($0.frame, $0.created) < ($1.frame, $1.created) }
        let nested = keepNested(sorted)
        let lengths = nested.lengths
        if writesRealDurations { report.shortened = nested.shortened }
        for (m, length) in zip(sorted, lengths) {
            let chapter = m.keywords.contains { $0.caseInsensitiveCompare(chapterKeyword) == .orderedSame }
            let keywords = m.keywords.filter { $0.caseInsensitiveCompare(chapterKeyword) != .orderedSame }
            if length > 1 { report.ranged += 1 }
            let at = stamp(ownStart + m.frame, fd)
            let span = stamp(writesRealDurations ? length : 1, fd)
            var line = "            <\(chapter ? "chapter-marker" : "marker") start=\"\(at)\" duration=\"\(span)\""
                + " value=\"\(escape(Marker.singleLine(m.name)))\""
            let note = m.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty {
                line += " note=\"\(escape(note, keepBreaks: true))\""
                report.notes += 1
            }
            out += line + "/>\n"
            if !keywords.isEmpty {
                out += "            <keyword start=\"\(at)\" duration=\"\(stamp(length, fd))\""
                    + " value=\"\(escape(keywords.joined(separator: ",")))\"/>\n"
                report.keywordRanges += 1
            }
            if chapter { report.chapters += 1 } else if m.color != .blue { report.droppedColors += 1 }
            report.markers += 1
        }
        out += "        </asset-clip>\n"
        out += "    </event>\n"
        out += "</fcpxml>\n"
        return (Data(out.utf8), report)
    }

    /// Each marker's length in frames, for `sorted` (time order). FCP 13.0 drops, on import, a marker that starts inside
    /// another marker's range (§16.9, F1: test-c1 and the round trip). So a ranged marker with a later marker starting
    /// inside it is shortened to end on the frame before that one; marker by marker in time order, which also shortens a
    /// chain of ranged markers. A marker sharing its start frame with the next is left as it is: it can't be shortened
    /// below one frame. The lengths also span the keyword ranges. With `writesRealDurations` off, every marker is written
    /// one frame long, so nothing is reported shortened.
    static func keepNested(_ sorted: [Marker]) -> (lengths: [Int], shortened: Int) {
        var lengths = sorted.map { max($0.duration, 1) }
        var shortened = 0
        for i in sorted.indices where lengths[i] > 1 {
            guard let next = sorted[(i + 1)...].first(where: { $0.frame > sorted[i].frame }) else { continue }
            let gap = next.frame - sorted[i].frame
            if gap < lengths[i] {
                lengths[i] = gap
                shortened += 1
            }
        }
        return (lengths, shortened)
    }

    /// `file://` + the absolute path in NFC, each byte outside RFC 2396's unreserved set and "/" percent-escaped, as FCP
    /// writes `media-rep src` (`file:///Users/…/Original%20Media/…`, B0).
    public static func fileURL(_ url: URL) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()/".utf8)
        var out = "file://"
        for b in url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.utf8 {
            if allowed.contains(b) { out.append(Character(Unicode.Scalar(b))) } else { out += String(format: "%%%02X", b) }
        }
        return out
    }

    /// An attribute value: `& < > "` escaped, everything else raw UTF-8 as FCP writes it (`é`, `/`, B0). With `keepBreaks`
    /// (a note), each line break is `&#10;` (CRLF counts once) and a tab `&#9;`; otherwise both become a space. Other
    /// characters XML 1.0 cannot hold are dropped.
    public static func escape(_ s: String, keepBreaks: Bool = false) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        var lastCR = false
        for u in s.unicodeScalars {
            defer { lastCR = u == "\r" }
            switch u {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\r": out += keepBreaks ? "&#10;" : " "
            case "\n":
                if lastCR { continue }
                out += keepBreaks ? "&#10;" : " "
            case "\u{2028}", "\u{2029}", "\u{85}": out += keepBreaks ? "&#10;" : " "
            case "\t": out += keepBreaks ? "&#9;" : " "
            default:
                if u.value < 0x20 || u.value == 0x7F || u.value == 0xFFFE || u.value == 0xFFFF { continue }
                out.unicodeScalars.append(u)
            }
        }
        return out
    }

    /// The line shown after an export: counts only, never a marker's words.
    public static func notice(_ r: ExportReport, unconvertedFileMarkers: Int) -> String {
        func n(_ count: Int, _ one: String, _ many: String) -> String { "\(count) \(count == 1 ? one : many)" }
        var parts = ["Exported \(n(r.markers, "marker", "markers")) to Final Cut Pro XML."]
        if r.chapters > 0 { parts.append("\(n(r.chapters, "is a chapter marker", "are chapter markers")).") }
        if r.shortened > 0 {
            parts.append(r.shortened == 1
                ? "1 ranged marker was shortened so Final Cut keeps the marker inside it."
                : "\(r.shortened) ranged markers were shortened so Final Cut keeps the markers inside them.")
        }
        if r.droppedColors > 0 {
            parts.append("Final Cut has no marker colors: \(n(r.droppedColors, "color was", "colors were")) dropped.")
        }
        if r.overrideNotWritten {
            parts.append("Final Cut reads the file’s own timecode; the start override was not written.")
        }
        if unconvertedFileMarkers > 0 {
            parts.append("This file’s \(n(unconvertedFileMarkers, "file marker was", "file markers were")) not exported; convert them first.")
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Reading

    /// FCP's marker types (§16.3).
    public enum Kind: Equatable, Sendable {
        case standard, toDo, completed, chapter

        /// §16.5, FB2: FCP's blue, red, green; orange has no Manifold color, so a chapter is Yellow (nearest).
        public var color: MarkerColor {
            switch self {
            case .standard: return .blue
            case .toDo: return .red
            case .completed: return .green
            case .chapter: return .yellow
            }
        }
    }

    public enum ReadError: Error, Equatable {
        /// Not XML, or not an `fcpxml` document.
        case notFCPXML
        /// No asset in the file is the open file, and more than one asset carries markers. Their names, for the alert.
        case noMatchingClip([String])
        /// The matching asset's frame duration is not the open file's.
        case rateMismatch
    }

    /// How the asset was told to be the open file.
    public enum Match: Equatable, Sendable {
        /// Its `media-rep` names the open file.
        case path
        /// Its `name` is the open file's name, with or without the extension.
        case name
        /// Nothing named the open file; the only asset with markers was used.
        case onlyAsset
        /// No asset carries markers (a browser clip exported with none).
        case none
    }

    public struct ReadResult: Equatable, Sendable {
        public var markers: [Marker]
        public var match: Match
        /// Asset-clips of the matching asset that were read (one per use in the browser or a project).
        public var clips: Int
        /// Markers that fall outside the open file.
        public var outside: Int
        /// Markers whose time was not on a frame of the file's rate (rounded to the nearest).
        public var rounded: Int
        /// The same marker on more than one use of the clip, read once.
        public var repeated: Int
        /// Markers on anything else: other clips, compound or multicam containers, gaps, titles.
        public var elsewhere: Int
        /// Markers on a retimed use of the clip (`timeMap`, `conform-rate`): not read.
        public var retimed: Int
        /// Keyword ranges that don't start where a marker starts: not read.
        public var unreadKeywordRanges: Int
        public var chapters: Int
    }

    /// Whether `data` looks like FCPXML, without parsing it: its first 2 KB hold an `<fcpxml` element.
    public static func looksLikeFCPXML(_ data: Data) -> Bool {
        String(decoding: data.prefix(2048), as: UTF8.self).contains("<fcpxml")
    }

    /// The document at `url`: the file itself, or a `.fcpxmld` bundle's `Info.fcpxml` (FCP 10.6+ exports bundles).
    public static func document(at url: URL) throws -> Data {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return try Data(contentsOf: url.appendingPathComponent("Info.fcpxml"))
        }
        return try Data(contentsOf: url)
    }

    /// Read the markers on every use of the open file's clip, placed on its frames (§16.5, route A).
    /// `fileName`: the open file's name with its extension. `rate`: its frame rate. `lastFrame`: its last frame's index.
    public static func read(_ data: Data, fileName: String, rate: Double, lastFrame: Int, now: Date = Date()) throws
        -> ReadResult {
        let doc = Reader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = doc
        guard parser.parse(), doc.sawRoot else { throw ReadError.notFCPXML }

        func norm(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
        let wanted = norm(fileName)
        let wantedStem = norm((fileName as NSString).deletingPathExtension)
        let withMarkers = Set(doc.clips.filter { !$0.markers.isEmpty }.map(\.ref))

        var match = Match.none
        var chosen: Set<String> = []
        let byPath = doc.assets.values.filter { a in a.sources.contains { norm(srcFileName($0)) == wanted } }
        let byName = doc.assets.values.filter { a in a.name.map { norm($0) == wanted || norm($0) == wantedStem } ?? false }
        if !byPath.isEmpty {
            match = .path; chosen = Set(byPath.map(\.id))
        } else if !byName.isEmpty {
            match = .name; chosen = Set(byName.map(\.id))
        } else if withMarkers.count == 1 {
            match = .onlyAsset; chosen = withMarkers
        } else if withMarkers.count > 1 {
            throw ReadError.noMatchingClip(withMarkers.compactMap { doc.assets[$0]?.name }.sorted())
        }

        var result = ReadResult(markers: [], match: match, clips: 0, outside: 0, rounded: 0, repeated: 0, elsewhere: 0,
                                retimed: 0, unreadKeywordRanges: 0, chapters: 0)
        result.elsewhere = doc.markersElsewhere
        if chosen.isEmpty { return result }

        struct Key: Hashable { var frame: Int; var name: String; var notes: String; var kind: String }
        var seen = Set<Key>()
        for clip in doc.clips {
            guard chosen.contains(clip.ref), let asset = doc.assets[clip.ref] else {
                result.elsewhere += clip.markers.count
                continue
            }
            if clip.retimed { result.retimed += clip.markers.count; continue }
            let formatID = asset.format ?? clip.format
            guard let fd = formatID.flatMap({ doc.formats[$0] }) ?? frameDuration(rate: rate) else { throw ReadError.rateMismatch }
            if let own = frameDuration(rate: rate), own != fd { throw ReadError.rateMismatch }
            result.clips += 1
            let origin = asset.start ?? Time(0)
            var markerStarts = Set<Time>()
            for m in clip.markers {
                markerStarts.insert(m.start)
                let (frame, exact) = (m.start - origin).frames(of: fd)
                if !exact { result.rounded += 1 }
                let length = max((m.duration ?? fd).frames(of: fd).frames, 1)
                guard frame >= 0, frame <= lastFrame else { result.outside += 1; continue }
                let ranges = clip.keywords.filter { $0.start == m.start }
                var keywords = ranges.flatMap { $0.value.split(separator: ",").map(String.init) }
                if m.kind == .chapter { keywords.insert(chapterKeyword, at: 0) }
                let key = Key(frame: frame, name: m.value, notes: m.note, kind: "\(m.kind)")
                if !seen.insert(key).inserted { result.repeated += 1; continue }
                if m.kind == .chapter { result.chapters += 1 }
                result.markers.append(Marker(frame: frame, duration: min(length, lastFrame - frame + 1), name: m.value,
                                             notes: m.note, keywords: keywords, color: m.kind.color, created: now))
            }
            result.unreadKeywordRanges += clip.keywords.filter { k in !markerStarts.contains(k.start ?? Time(-1)) }.count
        }
        result.markers.sort { $0.frame < $1.frame }
        return result
    }

    /// The file name a `media-rep src` URL ends in, percent-decoded.
    static func srcFileName(_ src: String) -> String {
        let last = src.split(separator: "/").last.map(String.init) ?? src
        return last.removingPercentEncoding ?? last
    }

    struct ParsedMarker {
        var start: Time
        var duration: Time?
        var value: String
        var note: String
        var kind: Kind
    }

    struct ParsedKeyword {
        var start: Time?
        var value: String
    }

    struct ParsedClip {
        var ref: String
        var format: String?
        var retimed = false
        var markers: [ParsedMarker] = []
        var keywords: [ParsedKeyword] = []
    }

    struct ParsedAsset {
        var id: String
        var name: String?
        var start: Time?
        var format: String?
        var sources: [String] = []
    }

    /// Collects formats, assets, and every `asset-clip` with the markers and keyword ranges that are its direct children.
    /// A marker whose parent is anything else is counted, not read.
    private final class Reader: NSObject, XMLParserDelegate {
        var sawRoot = false
        var formats: [String: Time] = [:]
        var assets: [String: ParsedAsset] = [:]
        var clips: [ParsedClip] = []
        var markersElsewhere = 0
        /// Open elements; an asset-clip's index into `clips` rides with it.
        private var stack: [(name: String, clip: Int?)] = []
        private var asset: ParsedAsset?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes a: [String: String] = [:]) {
            let parent = stack.last
            var clipIndex: Int?
            switch name {
            case "fcpxml": sawRoot = true
            case "format":
                if let id = a["id"], let fd = a["frameDuration"].flatMap(Time.parse), fd.num > 0 { formats[id] = fd }
            case "asset":
                if let id = a["id"] {
                    asset = ParsedAsset(id: id, name: a["name"], start: a["start"].flatMap(Time.parse), format: a["format"])
                }
            case "media-rep":
                if let src = a["src"] { asset?.sources.append(src) }
            case "asset-clip":
                if let ref = a["ref"] {
                    clips.append(ParsedClip(ref: ref, format: a["format"]))
                    clipIndex = clips.count - 1
                }
            case "timeMap", "conform-rate":
                if let i = parent?.clip { clips[i].retimed = true }
            case "marker", "chapter-marker":
                guard let start = a["start"].flatMap(Time.parse) else { break }
                guard let i = parent?.clip else { markersElsewhere += 1; break }
                let kind: Kind
                if name == "chapter-marker" { kind = .chapter } else {
                    switch a["completed"]?.trimmingCharacters(in: .whitespaces) {
                    case "0": kind = .toDo
                    case "1": kind = .completed
                    default: kind = .standard
                    }
                }
                let note = (a["note"] ?? "").replacingOccurrences(of: "\r\n", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                clips[i].markers.append(ParsedMarker(start: start, duration: a["duration"].flatMap(Time.parse),
                                                     value: Marker.singleLine(a["value"] ?? ""), note: note, kind: kind))
            case "keyword":
                if let i = parent?.clip, let v = a["value"] {
                    clips[i].keywords.append(ParsedKeyword(start: a["start"].flatMap(Time.parse), value: v))
                }
            default: break
            }
            stack.append((name, clipIndex))
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "asset", let a = asset { assets[a.id] = a; asset = nil }
            if !stack.isEmpty { stack.removeLast() }
        }
    }
}
