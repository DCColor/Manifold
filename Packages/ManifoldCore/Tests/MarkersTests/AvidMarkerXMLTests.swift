import XCTest
@testable import Markers
import SMPTETimecode

/// docs/MARKER_EXPORT_PLAN.md §10, §14: the Avid Media Composer marker XML writer and reader.
///
/// - Golden files `Fixtures/avid-*.xml` are the writer's own output: they catch regressions only, and become the reference
///   once J2 imports them into Media Composer. Every name and note here is synthetic.
/// - `Fixtures/avid-reference-mc25.12*.xml` are Media Composer 25.12.2's own exports (reduced copies of
///   `docs/markers/avid-reference/`): the writer is checked against their STRUCTURE, and the reader against their values.
///   `-j1b` holds Marker Names, a Gold marker, an empty comment and a comment with `\`, `/`, `é` and mid-comment returns.
///
/// To regenerate the golden files after an intended change: `MANIFOLD_WRITE_GOLDEN=1 swift test --filter AvidMarkerXMLTests`,
/// then read the diff before committing it.
final class AvidMarkerXMLTests: XCTestCase {

    static let r2398 = 24000.0 / 1001
    static let r2997 = 30000.0 / 1001
    static let utc = TimeZone(identifier: "UTC")!
    /// 2023-11-14 22:13:20 UTC.
    static let date = Date(timeIntervalSince1970: 1_700_000_000)

    /// 29.97 DF from 01:00:00;00.
    static let basis2997DF = TimecodeBasis(startFrame: 107_892, nfr: 30, rate: r2997, dropFrame: true, hasTimecode: true)
    /// 23.976 from 10:00:00:00.
    static let basis2398 = TimecodeBasis(startFrame: 10 * 3600 * 24, nfr: 24, rate: r2398, dropFrame: false, hasTimecode: true)
    /// 25 with no timecode, start override 01:00:00:00.
    static let basis25Override = TimecodeBasis.forFile(rate: 25, timecodeStartFrame: nil, timecodeNFR: nil, dropFrame: false,
                                                       overrideLabel: "01:00:00:00")

    static func marker(_ frame: Int, _ color: MarkerColor = .blue, duration: Int = 1, name: String = "", notes: String = "",
                       keywords: [String] = []) -> Marker {
        Marker(frame: frame, duration: duration, name: name, notes: notes, keywords: keywords, color: color, created: date,
               modified: date.addingTimeInterval(5))
    }

    /// One marker per Manifold color, plus XML and Avid specials, an accent, an emoji, CRLF, a ranged marker crossing a
    /// drop-frame minute, an empty name and notes.
    static let allColors: [Marker] = MarkerColor.allCases.enumerated().map { i, c in
        switch i {
        case 0: return marker(0, c)
        case 1: return marker(100, c, name: #"Tom & Jerry <"quoted"> 'single'"#, notes: "a/b // c\r\n\r\nd")
        case 2: return marker(1790, c, duration: 30, name: "Crosses 01:01:00;02", notes: "\nleading\n\ntrailing\n")
        case 3: return marker(305, c, name: "Café", notes: "naïve 🎬 tab\there")
        default: return marker(200 + i * 10, c, name: c.name)
        }
    }

    static let mixed: [Marker] = [
        marker(240, .red, duration: 48, name: "Ranged shot", notes: "Hold for the whole move"),
        marker(24, .green, name: "Head"),
        marker(480, .yellow, notes: "First line\nSecond line", keywords: ["titles", "graphics"]),
        marker(1439, .cyan, name: "Last frame", keywords: ["end"]),
    ]

    struct Golden {
        let file: String
        let markers: [Marker]
        let basis: TimecodeBasis
        let keywords: Bool
    }

    static let goldens: [Golden] = [
        Golden(file: "avid-2997df-colors", markers: allColors, basis: basis2997DF, keywords: false),
        Golden(file: "avid-2398-mixed", markers: mixed, basis: basis2398, keywords: false),
        Golden(file: "avid-25-override-keywords", markers: mixed, basis: basis25Override, keywords: true),
        Golden(file: "avid-empty", markers: [], basis: basis2398, keywords: false),
    ]

    static func write(_ g: Golden) -> (data: Data, report: AvidMarkerXML.ExportReport) {
        AvidMarkerXML.export(markers: g.markers, basis: g.basis, options: .init(appendKeywordsToComments: g.keywords),
                             timeZone: utc)
    }

    static func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "xml", subdirectory: "Fixtures"), name)
        return try Data(contentsOf: url)
    }

    static func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name).xml")
    }

    // MARK: Golden files

    func testGoldenFiles() throws {
        let regenerate = ProcessInfo.processInfo.environment["MANIFOLD_WRITE_GOLDEN"] == "1"
        for g in Self.goldens {
            let out = Self.write(g).data
            if regenerate {
                try out.write(to: Self.fixtureURL(g.file))
                continue
            }
            XCTAssertEqual(out, try Self.fixture(g.file), "\(g.file).xml differs from the writer's output")
        }
        if regenerate { throw XCTSkip("golden files rewritten; read the diff") }
    }

    // MARK: Structure against Media Composer's own export

    /// Per marker: the attribute names, kinds and value types, in order; the `NumItems`; the trailing `<ListElem/>`.
    struct Shape: Equatable {
        var numItems: Int
        var attrs: [String]
        var trailingEmpty: Bool
    }

    static func shapes(_ data: Data) throws -> (head: [String], tail: [String], markers: [Shape]) {
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let lines = text.components(separatedBy: "\n")
        let firstClass = lines.firstIndex { $0.contains("<AvClass") } ?? lines.count
        let lastClass = lines.lastIndex { $0.contains("</AvClass>") } ?? -1
        var shapes: [Shape] = []
        var current: Shape?
        var pending: [String] = []
        for l in lines {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t == "<AvClass id=\"ATTR\">" { current = Shape(numItems: 0, attrs: [], trailingEmpty: false) }
            if t.contains("__OMFI:ATTR:NumItems"), let n = Int(t.components(separatedBy: ">")[1].components(separatedBy: "<")[0]) {
                current?.numItems = n
            }
            if t.contains("OMFI:ATTB:") {
                // Name attribute, type, and for Kind/Name its value: everything but the free value of an attribute.
                let name = t.components(separatedBy: "name=\"")[1].components(separatedBy: "\"")[0]
                let type = t.components(separatedBy: "type=\"")[1].components(separatedBy: "\"")[0]
                var item = "\(name):\(type)"
                if name == "OMFI:ATTB:Kind" || name == "OMFI:ATTB:Name" {
                    item += "=" + t.components(separatedBy: ">")[1].components(separatedBy: "<")[0]
                }
                pending.append(item)
            }
            if t == "</ListElem>" { current?.attrs.append(pending.joined(separator: " ")); pending = [] }
            if t == "<ListElem/>" { current?.trailingEmpty = true }
            if t == "</AvClass>", let c = current { shapes.append(c); current = nil }
        }
        return (Array(lines[..<firstClass]), Array(lines[(lastClass + 1)...]), shapes)
    }

    static let references = ["avid-reference-mc25.12", "avid-reference-mc25.12-2997df", "avid-reference-mc25.12-j1b"]

    /// An attribute line's key (`=_ATN_CRM_TC`).
    static func key(_ attr: String) -> String {
        attr.components(separatedBy: "OMFI:ATTB:Name:string=")[1].components(separatedBy: " ")[0]
    }

    /// Every marker shape Media Composer wrote (named or not, with or without a comment) is one Manifold writes, minus
    /// `_ATN_CRM_ID` (§10.5), with `_ATN_CRM_LONG_MOD_DATE` compared by presence: Media Composer moves it with the
    /// marker's edit history (J1b).
    func testStructureMatchesMediaComposer() throws {
        let ourShapes = try Self.goldens.prefix(3).flatMap { try Self.shapes(Self.write($0).data).markers }
        let head = try Self.shapes(Self.write(Self.goldens[0]).data)
        func normalized(_ s: Shape) -> Shape {
            Shape(numItems: s.numItems, attrs: s.attrs.filter { !$0.contains("=_ATN_CRM_LONG_MOD_DATE ") }, trailingEmpty: s.trailingEmpty)
        }
        let ours = Set(ourShapes.map { normalized($0).attrs })
        for o in ourShapes {
            XCTAssertEqual(o.numItems, o.attrs.count)
            XCTAssertTrue(o.trailingEmpty)
            XCTAssertEqual(o.attrs.filter { $0.contains("=_ATN_CRM_LONG_MOD_DATE ") }.count, 1)
        }
        var seen = Set<[String]>()
        for ref in Self.references {
            let theirs = try Self.shapes(try Self.fixture(ref))
            XCTAssertEqual(head.head, theirs.head, "\(ref): envelope")
            XCTAssertEqual(head.tail, theirs.tail, "\(ref): closing lines")
            XCTAssertFalse(theirs.markers.isEmpty)
            for t in theirs.markers {
                XCTAssertEqual(t.attrs.first.map { $0.contains("=_ATN_CRM_ID ") }, true, "\(ref): ID comes first")
                XCTAssertEqual(t.numItems, t.attrs.count, ref)
                XCTAssertTrue(t.trailingEmpty, ref)
                let expected = normalized(Shape(numItems: t.numItems - 1, attrs: t.attrs.filter { !$0.contains("=_ATN_CRM_ID ") },
                                                trailingEmpty: true))
                XCTAssertTrue(ours.contains(expected.attrs),
                              "\(ref): no Manifold marker has Media Composer's shape \(expected.attrs.map(Self.key))")
                seen.insert(expected.attrs)
            }
        }
        XCTAssertEqual(seen.count, 3, "MC wrote three shapes: comment only, name only, name and comment")
        XCTAssertTrue(ours.isSuperset(of: seen))
    }

    func testBytes() throws {
        let data = Self.write(Self.goldens[0]).data
        XCTAssertNotEqual(Array(data.prefix(3)), [0xEF, 0xBB, 0xBF], "no BOM")
        XCTAssertTrue(data.allSatisfy { $0 < 0x80 }, "ASCII only")
        XCTAssertFalse(data.contains(0x0D), "LF only")
        XCTAssertEqual(data.last, 0x0A, "a final LF")
        let p = XMLParser(data: data)
        p.shouldResolveExternalEntities = false
        XCTAssertTrue(p.parse(), "parses as XML")
    }

    // MARK: Fields

    func values(_ data: Data, _ key: String) throws -> [String] {
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let parts = text.components(separatedBy: ">\(key)</AvProp>\n").dropFirst()
        return parts.map { $0.components(separatedBy: "\">")[1].components(separatedBy: "</AvProp>")[0] }
    }

    func testFieldsInTimeOrder() throws {
        let data = Self.write(Self.goldens[1]).data
        XCTAssertEqual(try values(data, "_ATN_CRM_TC"), ["10:00:01:00", "10:00:10:00", "10:00:20:00", "10:00:59:23"])
        XCTAssertEqual(try values(data, "_ATN_CRM_LENGTH"), ["1", "48", "1", "1"])
        XCTAssertEqual(try values(data, "_ATN_CRM_USER"), Array(repeating: "Manifold", count: 4))
        XCTAssertEqual(try values(data, "_ATN_CRM_TRK"), Array(repeating: "V1", count: 4))
        XCTAssertEqual(try values(data, "_ATN_CRM_COLOR_EXTENDED"), ["Green", "Red", "Yellow", "Cyan"])
        XCTAssertEqual(try values(data, "_ATN_CRM_MARKNAME"), ["Head", "Ranged shot", "Last frame"])
        XCTAssertEqual(try values(data, "_ATN_CRM_COM"), ["Hold for the whole move", "First line Second line"],
                       "no COM when the comment is empty (J1b)")
        XCTAssertEqual(try values(data, "_ATN_CRM_DATE"), Array(repeating: "11//14//2023", count: 4))
        XCTAssertEqual(try values(data, "_ATN_CRM_TIME"), Array(repeating: "22:13", count: 4))
        XCTAssertEqual(try values(data, "_ATN_CRM_LONG_CREATE_DATE"), Array(repeating: "1700000000", count: 4))
        XCTAssertEqual(try values(data, "_ATN_CRM_LONG_MOD_DATE"), Array(repeating: "1700000005", count: 4))
        XCTAssertEqual(AvidMarkerXML.markerNameKey, "_ATN_CRM_MARKNAME", "AV4, J1b")
        XCTAssertEqual(Self.write(Self.goldens[1]).report.namesInComments, 0)
    }

    func testDropFrameLabelsUseSemicolonsThroughout() throws {
        let b = Self.basis2997DF
        XCTAssertEqual(AvidMarkerXML.timecode(0, b), "01;00;00;00")
        XCTAssertEqual(AvidMarkerXML.timecode(1799, b), "01;00;59;29")
        XCTAssertEqual(AvidMarkerXML.timecode(1800, b), "01;01;00;02", "dropped numbers at the minute")
        XCTAssertEqual(AvidMarkerXML.timecode(17982, b), "01;10;00;00", "no drop at the tenth minute")
        XCTAssertEqual(AvidMarkerXML.timecode(107_892, b), "02;00;00;00", "an hour")
        XCTAssertEqual(AvidMarkerXML.timecode(48, Self.basis25Override), "01:00:01:23")
    }

    func testNameOwnAttributeAndKeywordsInComment() throws {
        let out = Self.write(Self.goldens[2])
        XCTAssertEqual(try values(out.data, "_ATN_CRM_MARKNAME"), ["Head", "Ranged shot", "Last frame"])
        XCTAssertEqual(try values(out.data, "_ATN_CRM_COM"),
                       ["Hold for the whole move", "First line Second line [titles, graphics]", "[end]"])
        XCTAssertEqual(out.report.namesInComments, 0)
        XCTAssertEqual(out.report.appendedKeywords, 2)
        XCTAssertEqual(out.report.droppedKeywords, 0)
        XCTAssertEqual(out.report.flattenedNotes, 1)
        XCTAssertEqual(out.report.ranged, 1)
        XCTAssertEqual(Self.write(Self.goldens[1]).report.droppedKeywords, 2)
    }

    // MARK: Escaping

    func testEscape() {
        XCTAssertEqual(AvidMarkerXML.escape("a/b"), "a//b")
        XCTAssertEqual(AvidMarkerXML.escape("x\ry\nz"), "x/13y/10z")
        XCTAssertEqual(AvidMarkerXML.escape(#"& < > " '"#), #"&amp; &lt; &gt; &quot; '"#)
        XCTAssertEqual(AvidMarkerXML.escape("é 🎬 —"), "&#233; &#127916; &#8212;")
        XCTAssertEqual(AvidMarkerXML.escape("a\u{0}b\u{7}c\u{FFFE}"), "abc")
        XCTAssertEqual(AvidMarkerXML.escape("\t"), "&#9;")
        XCTAssertEqual(AvidMarkerXML.flatten(" \na\r\n\r\nb\tc\n "), "a b c")
    }

    func testUnescape() {
        XCTAssertEqual(AvidMarkerXML.unescape("12//01//2026"), "12/01/2026")
        XCTAssertEqual(AvidMarkerXML.unescape("blue/13"), "blue\n")
        XCTAssertEqual(AvidMarkerXML.unescape("one/13two/10three"), "one\ntwo\nthree")
        XCTAssertEqual(AvidMarkerXML.unescape("a///13"), "a/\n")
        XCTAssertEqual(AvidMarkerXML.unescape(#"x \/13///13?é"#), "x \\\n/\n?é", "J1b: backslash literal, mid-comment /13")
        XCTAssertEqual(AvidMarkerXML.unescape("1/2 /x /"), "1/2 /x /", "any other / is kept")
        for s in ["a/b", "//", "x/13y", "é/🎬", "/", "1/1"] {
            XCTAssertEqual(AvidMarkerXML.unescape(AvidMarkerXML.escape(s).replacingOccurrences(of: "&#233;", with: "é")
                .replacingOccurrences(of: "&#127916;", with: "🎬")), s.replacingOccurrences(of: "\r", with: "\n"))
        }
    }

    // MARK: Colors (§10.7)

    func testColorTable() {
        let table: [MarkerColor: (String, String)] = [
            .blue: ("Blue", "Blue"), .cyan: ("Cyan", "Cyan"), .green: ("Green", "Green"), .yellow: ("Yellow", "Yellow"),
            .red: ("Red", "Red"), .pink: ("Pink", "Magenta"), .purple: ("Purple", "Blue"), .fuchsia: ("Magenta", "Magenta"),
            .rose: ("Pink", "Magenta"), .lavender: ("Violet", "Blue"), .sky: ("Denim", "Cyan"), .mint: ("Forest", "Green"),
            .lemon: ("Gold", "Yellow"), .sand: ("Orange", "Red"), .cocoa: ("Orange", "Red"), .cream: ("White", "White"),
        ]
        for c in MarkerColor.allCases {
            let a = AvidMarkerXML.colors(for: c)
            XCTAssertEqual(a.extended, table[c]?.0, c.name)
            XCTAssertEqual(a.legacy, table[c]?.1, c.name)
        }
        XCTAssertEqual(Set(MarkerColor.allCases.map { AvidMarkerXML.colors(for: $0).extended }).count, 14)
        XCTAssertEqual(MarkerColor.allCases.filter { AvidMarkerXML.colors(for: $0).sameName }.count, 7)
        XCTAssertEqual(Self.write(Self.goldens[0]).report.nearestColors, 9)
    }

    /// J1b: Media Composer's own Gold, its spelling and its legacy fallback.
    func testGoldIsMediaComposersPair() throws {
        let text = try XCTUnwrap(String(data: try Self.fixture("avid-reference-mc25.12-j1b"), encoding: .utf8))
        let ext = try values(Data(text.utf8), "_ATN_CRM_COLOR_EXTENDED")
        let leg = try values(Data(text.utf8), "_ATN_CRM_COLOR")
        let i = try XCTUnwrap(ext.firstIndex(of: "Gold"))
        XCTAssertEqual(leg[i], "Yellow")
        XCTAssertEqual(AvidMarkerXML.colors(for: .lemon), .init(extended: "Gold", legacy: "Yellow", sameName: false))
        XCTAssertEqual(AvidMarkerXML.markerColor(avidName: "Gold"), .lemon)
    }

    /// Media Composer's own pairings in J1 (§10.9): its legacy fallback for each 16-color name.
    func testLegacyColumnIsMediaComposersFallback() throws {
        for ref in ["avid-reference-mc25.12-2997df", "avid-reference-mc25.12-j1b"] {
            let parsed = try AvidMarkerXML.parse(try Self.fixture(ref))
            let text = try XCTUnwrap(String(data: try Self.fixture(ref), encoding: .utf8))
            let ext = try values(Data(text.utf8), "_ATN_CRM_COLOR_EXTENDED")
            let leg = try values(Data(text.utf8), "_ATN_CRM_COLOR")
            XCTAssertEqual(ext.count, parsed.entries.count)
            for (e, l) in zip(ext, leg) {
                for c in MarkerColor.allCases where AvidMarkerXML.colors(for: c).extended == e {
                    XCTAssertEqual(AvidMarkerXML.colors(for: c).legacy, l, "\(ref): \(c.name) → \(e)")
                }
            }
        }
    }

    func testReverseColors() {
        for c in MarkerColor.allCases where ![.rose, .cocoa, .cream].contains(c) {
            XCTAssertEqual(AvidMarkerXML.markerColor(avidName: AvidMarkerXML.colors(for: c).extended), c, c.name)
        }
        XCTAssertEqual(AvidMarkerXML.markerColor(avidName: "Pink"), .pink)
        XCTAssertEqual(AvidMarkerXML.markerColor(avidName: "orange"), .sand)
        for n in ["White", "Black", "Grey", "gray"] { XCTAssertEqual(AvidMarkerXML.markerColor(avidName: n), .cream) }
        XCTAssertNil(AvidMarkerXML.markerColor(avidName: "Teal"))
    }

    // MARK: Reading

    func testParseMediaComposerFirstExport() throws {
        let p = try AvidMarkerXML.parse(try Self.fixture("avid-reference-mc25.12"))
        XCTAssertEqual(p.entries.count, 4)
        XCTAssertEqual(p.dropFrame, false)
        XCTAssertEqual(p.entries.map(\.track), ["TC1", "V1", "V2", "A1"])
        XCTAssertTrue(p.entries.allSatisfy { $0.duration == 1 && !$0.unknownColor && $0.name.isEmpty && $0.frameCount == nil })
        XCTAssertTrue(p.entries.allSatisfy { !$0.notes.hasSuffix(" ") && !$0.notes.contains("\n") },
                      "a trailing /13 (Return) is trimmed")
        XCTAssertEqual(p.entries.map(\.color), [.green, .green, .yellow, .red])
    }

    func testParseMediaComposerDropFrameExport() throws {
        let p = try AvidMarkerXML.parse(try Self.fixture("avid-reference-mc25.12-2997df"))
        XCTAssertEqual(p.entries.count, 17)
        XCTAssertEqual(p.dropFrame, true)
        XCTAssertEqual(p.entries[0].timecode, "01;00;00;10")
        XCTAssertEqual(p.entries[0].duration, 198)
        XCTAssertEqual(p.entries[0].notes, "duration marker spanning othjer markers")
        XCTAssertEqual(p.entries.map(\.notes).dropFirst(),
                       ["red", "green", "blue", "cyan", "magenta", "yello", "blasck", "white", "pink", "forest", "denim",
                        "violet", "purple", "orange", "grey", "gold"])
        XCTAssertEqual(p.entries.map(\.color).dropFirst(),
                       [.red, .green, .blue, .cyan, .fuchsia, .yellow, .cream, .cream, .pink, .mint, .sky, .lavender,
                        .purple, .sand, .cream, .red])
        let placed = ResolveEDL.place(AvidMarkerXML.asEDL(p, basis: Self.basis2997DF), basis: Self.basis2997DF, lastFrame: 299)
        XCTAssertEqual(placed.markers.map(\.frame).prefix(3), [10, 11, 18])
        XCTAssertEqual(placed.markers.last?.frame, 6 * 30 + 17)
        XCTAssertFalse(placed.dropFrameMismatch)
        XCTAssertTrue(placed.outside.isEmpty)
    }

    /// J1b (§10.10): Marker Names read as names, Gold as Lemon, an empty comment (no COM) as empty notes, and a comment's
    /// mid-comment returns kept as line breaks, its `\` literal, its `//` a slash, its raw UTF-8 `é` as is.
    func testParseMediaComposerJ1b() throws {
        let p = try AvidMarkerXML.parse(try Self.fixture("avid-reference-mc25.12-j1b"))
        XCTAssertEqual(p.entries.count, 4)
        XCTAssertEqual(p.dropFrame, true)
        XCTAssertEqual(p.entries.map(\.timecode), ["01;00;07;10", "01;00;09;18", "01;00;10;18", "01;00;12;10"])
        XCTAssertEqual(p.entries.map(\.name), ["name", "gold", "empty comment", "wierd chars"])
        XCTAssertEqual(p.entries.map(\.color), [.red, .lemon, .red, .red])
        XCTAssertEqual(p.entries.map(\.notes).prefix(3), ["", "", ""])
        XCTAssertEqual(p.entries[3].notes, "dsfads \\\n/\n?é\n???????????")
        XCTAssertTrue(p.entries.allSatisfy { $0.duration == 1 && !$0.unknownColor && $0.track == "V3" })
    }

    /// Frame.io's form (§10.3): 7 attributes, `_ATN_CRM_TC` a frame count, legacy color only. Read from docs/, which holds
    /// it; skipped if absent.
    func testParseFrameIOForm() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../docs/markers/frameio-reference/Offset_Ep066_Sofrware_Copying_Avid.xml")
            .standardizedFileURL
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("Frame.io reference not found") }
        let p = try AvidMarkerXML.parse(data)
        XCTAssertNil(p.dropFrame)
        XCTAssertEqual(p.entries.first?.frameCount, 286)
        XCTAssertNil(p.entries.first?.timecode)
        XCTAssertTrue(p.entries.allSatisfy { !$0.unknownColor })
        XCTAssertTrue(p.entries.contains { $0.notes.contains("·") }, "&#183; decoded")
        let basis = TimecodeBasis.forFile(rate: 24, timecodeStartFrame: nil, timecodeNFR: nil, dropFrame: false,
                                          overrideLabel: nil)
        let placed = ResolveEDL.place(AvidMarkerXML.asEDL(p, basis: basis), basis: basis, lastFrame: 100_000)
        XCTAssertEqual(placed.markers.first?.frame, 286, "a frame count is counted from the file's first frame")
    }

    func testParseRefusals() {
        XCTAssertThrowsError(try AvidMarkerXML.parse(Data("TITLE: x\nFCM: NON-DROP FRAME\n".utf8))) {
            XCTAssertEqual($0 as? AvidMarkerXML.ParseError, .notAvid)
        }
        XCTAssertThrowsError(try AvidMarkerXML.parse(Data("<?xml version=\"1.0\"?><xmeml version=\"4\"/>".utf8))) {
            XCTAssertEqual($0 as? AvidMarkerXML.ParseError, .notAvid)
        }
        XCTAssertThrowsError(try AvidMarkerXML.parse(Self.write(Self.goldens[3]).data)) {
            XCTAssertEqual($0 as? AvidMarkerXML.ParseError, .noMarkers)
        }
        XCTAssertTrue(AvidMarkerXML.looksLikeAvid(Self.write(Self.goldens[3]).data))
        XCTAssertFalse(AvidMarkerXML.looksLikeAvid(Data("TITLE: x\n".utf8)))
    }

    // MARK: Round trip

    func testRoundTrip() throws {
        for g in Self.goldens.prefix(3) {
            let p = try AvidMarkerXML.parse(Self.write(g).data)
            let placed = ResolveEDL.place(AvidMarkerXML.asEDL(p, basis: g.basis), basis: g.basis, lastFrame: 10_000)
            let sorted = g.markers.sorted { $0.frame < $1.frame }
            XCTAssertEqual(placed.markers.map(\.frame), sorted.map(\.frame), g.file)
            XCTAssertEqual(placed.markers.map(\.duration), sorted.map(\.duration), g.file)
            XCTAssertEqual(placed.markers.map(\.color), sorted.map { AvidMarkerXML.markerColor(avidName:
                AvidMarkerXML.colors(for: $0.color).extended)! }, g.file)
            XCTAssertFalse(placed.dropFrameMismatch, g.file)
            for (m, s) in zip(placed.markers, sorted) {
                var expected = AvidMarkerXML.flatten(s.notes)
                if g.keywords, !s.keywords.isEmpty {
                    let k = "[" + s.keywords.joined(separator: ", ") + "]"
                    expected = expected.isEmpty ? k : expected + " " + k
                }
                XCTAssertEqual(m.notes, expected, g.file)
                XCTAssertEqual(m.name, Marker.singleLine(AvidMarkerXML.flatten(s.name)), "AV4: the name comes back as a name")
            }
        }
    }

    // MARK: Log and notice

    func testLogAndNoticeAreCountsOnly() {
        let out = Self.write(Self.goldens[0])
        let line = MarkerLog.exported(avid: out.report, unconvertedFileMarkers: 2)
        XCTAssertEqual(line, "[MARKERS] export avid n=16 ranged=1 nearest-colors=9 names-in-comments=0 flattened-notes=2 "
                       + "non-ascii=1 dropped-keywords=0 keywords-in-comments=0 unconverted-file-markers=2")
        let notice = AvidMarkerXML.notice(out.report, start: "01;00;00;00", unconvertedFileMarkers: 0)
        XCTAssertTrue(notice.hasPrefix("Exported 16 markers to Avid Media Composer XML. Import onto a sequence that starts at 01;00;00;00."))
        for m in Self.allColors where !m.name.isEmpty { XCTAssertFalse(line.contains(m.name)); XCTAssertFalse(notice.contains(m.name)) }
        XCTAssertEqual(MarkerLog.imported(.avid, added: 1, duplicates: 0, outside: 0, unknownColors: 0, shiftHours: 0,
                                          dropFrameMismatch: false),
                       "[MARKERS] import avid added=1 duplicates=0 occupied=0 outside=0 unknown-colors=0 shift=0h df-mismatch=no")
    }
}
