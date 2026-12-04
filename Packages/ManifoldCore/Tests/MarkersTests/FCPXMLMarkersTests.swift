import XCTest
@testable import Markers
import SMPTETimecode

/// docs/MARKER_EXPORT_PLAN.md §16: the Final Cut Pro FCPXML writer and reader.
///
/// - Golden files `Fixtures/fcpxml-*.fcpxml` are the writer's own output: they catch regressions only, and become the
///   reference once Robbie's FCP import test (F1–F6) passes. Every name and note here is synthetic.
/// - `Fixtures/fcp-reference-13.0-*.fcpxml` are FCP 13.0's own exports (reduced copies of `docs/markers/fcp-reference/`,
///   FCPXML 1.15): the reader is checked against their values. Their marker text is Robbie's own test text.
/// - Every file the writer produces in these tests is validated with `/usr/bin/xmllint` against FCP 13's
///   `FCPXMLv1_10.dtd`, read in place from the app bundle. Skipped where Final Cut Pro is not installed.
///
/// To regenerate the golden files after an intended change: `MANIFOLD_WRITE_GOLDEN=1 swift test --filter FCPXMLMarkersTests`,
/// then read the diff before committing it.
final class FCPXMLMarkersTests: XCTestCase {

    static let r2398 = 24000.0 / 1001
    static let r2997 = 30000.0 / 1001
    static let r5994 = 60000.0 / 1001
    static let date = Date(timeIntervalSince1970: 1_700_000_000)

    /// 29.97 DF from 01:00:00;00, as `mk-2997df-tc.mov`.
    static let basis2997DF = TimecodeBasis(startFrame: 107_892, nfr: 30, rate: r2997, dropFrame: true, hasTimecode: true)
    /// 59.94 DF from 00:59:59;00.
    static let basis5994DF = TimecodeBasis(startFrame: 215_784 - 60, nfr: 60, rate: r5994, dropFrame: true, hasTimecode: true)
    /// 23.976 from 10:00:00:00.
    static let basis2398 = TimecodeBasis(startFrame: 10 * 3600 * 24, nfr: 24, rate: r2398, dropFrame: false, hasTimecode: true)
    /// 25 with no timecode, start override 01:00:00:00.
    static let basis25Override = TimecodeBasis.forFile(rate: 25, timecodeStartFrame: nil, timecodeNFR: nil, dropFrame: false,
                                                       overrideLabel: "01:00:00:00")

    static let media2997 = FCPXMLMarkers.Media(url: URL(fileURLWithPath: "/fixtures/markers/mk-2997df-tc.mov"),
                                               frameCount: 2098, width: 640, height: 360)
    static let mediaSpaces = FCPXMLMarkers.Media(url: URL(fileURLWithPath: "/Volumes/Media/Clip A/shot é & co.mov"),
                                                 frameCount: 1440, width: 1920, height: 1080, audioChannels: 2,
                                                 audioSampleRate: 48000)

    static func marker(_ frame: Int, _ color: MarkerColor = .blue, duration: Int = 1, name: String = "", notes: String = "",
                       keywords: [String] = []) -> Marker {
        Marker(frame: frame, duration: duration, name: name, notes: notes, keywords: keywords, color: color, created: date)
    }

    /// B0's five, in Manifold's terms, plus a ranged marker crossing a drop-frame minute and a two-line note.
    static let b0Like: [Marker] = [
        marker(0, name: "Standard é / test"),
        marker(15, .red, name: "To do item"),
        marker(23, .green, name: "Done item"),
        marker(39, .yellow, name: "Chapter one", keywords: ["chapter"]),
        marker(1790, .purple, duration: 30, name: "Crosses 01:01:00;02", notes: "First line\nSecond line"),
        marker(2097),
    ]

    static let mixed: [Marker] = [
        marker(240, .red, duration: 48, name: #"Tom & Jerry <"quoted"> 'single'"#, notes: "a/b\r\n\tc"),
        marker(24, .green, name: "Head", keywords: ["titles", "graphics"]),
        marker(480, .yellow, notes: "First line\nSecond line", keywords: ["Chapter", "end"]),
        marker(1439, .cyan, name: "Last frame"),
    ]

    struct Golden {
        let file: String
        let markers: [Marker]
        let media: FCPXMLMarkers.Media
        let basis: TimecodeBasis
    }

    static let goldens: [Golden] = [
        Golden(file: "fcpxml-2997df-b0", markers: b0Like, media: media2997, basis: basis2997DF),
        Golden(file: "fcpxml-2398-mixed", markers: mixed, media: mediaSpaces, basis: basis2398),
        Golden(file: "fcpxml-25-override", markers: mixed, media: mediaSpaces, basis: basis25Override),
        Golden(file: "fcpxml-5994df", markers: [marker(0), marker(59, duration: 3)], media: mediaSpaces, basis: basis5994DF),
        Golden(file: "fcpxml-empty", markers: [], media: media2997, basis: basis2997DF),
    ]

    static func write(_ g: Golden) throws -> (data: Data, report: FCPXMLMarkers.ExportReport) {
        try FCPXMLMarkers.export(markers: g.markers, media: g.media, basis: g.basis,
                                 eventName: "\(g.media.url.deletingPathExtension().lastPathComponent) markers")
    }

    static func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "fcpxml", subdirectory: "Fixtures"), name)
        return try Data(contentsOf: url)
    }

    static func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name).fcpxml")
    }

    // MARK: DTD validation (FCP 13's own DTD, read in place)

    static let dtdDirectory = "/Applications/Final Cut Pro.app/Contents/Frameworks/Interchange.framework/Versions/A/Resources"

    /// Validate `data` with `/usr/bin/xmllint --dtdvalid` against FCP's `FCPXMLv<version>.dtd`. The DTD is passed as a
    /// `file://` URL: xmllint can't open the bundle's path with its spaces as a plain path. Skips without FCP or xmllint.
    func assertValid(_ data: Data, version: String = "1_10", _ label: String, file: StaticString = #filePath,
                     line: UInt = #line) throws {
        let dtd = "\(Self.dtdDirectory)/FCPXMLv\(version).dtd"
        guard FileManager.default.isReadableFile(atPath: dtd),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/xmllint") else {
            throw XCTSkip("Final Cut Pro's DTD or xmllint is not on this Mac")
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fcpxml-\(UUID().uuidString).fcpxml")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xmllint")
        p.arguments = ["--noout", "--nonet", "--dtdvalid", URL(fileURLWithPath: dtd).absoluteString, tmp.path]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = Pipe()
        try p.run()
        let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "\(label) is not valid FCPXML \(version): \(message)", file: file, line: line)
    }

    func testEveryWrittenFileValidatesAgainstFCP13DTD110() throws {
        for g in Self.goldens { try assertValid(try Self.write(g).data, g.file) }
        // And the edge cases of the other tests.
        try assertValid(try FCPXMLMarkers.export(markers: [Self.marker(0, name: "", notes: "\u{1}\u{7F}x\u{2028}y")],
                                                  media: Self.media2997, basis: Self.basis2997DF, eventName: "a\"b<c>&d").data,
                        "edge cases")
    }

    func testFCPsOwnExportsValidateAgainstTheirDTD() throws {
        for name in ["fcp-reference-13.0-project", "fcp-reference-13.0-browser-clip"] {
            try assertValid(try Self.fixture(name), version: "1_15", name)
        }
    }

    // MARK: Golden files

    func testGoldenFiles() throws {
        let regenerate = ProcessInfo.processInfo.environment["MANIFOLD_WRITE_GOLDEN"] == "1"
        for g in Self.goldens {
            let out = try Self.write(g).data
            if regenerate {
                try out.write(to: Self.fixtureURL(g.file))
                continue
            }
            XCTAssertEqual(out, try Self.fixture(g.file), "\(g.file).fcpxml differs from the writer's output")
        }
        if regenerate { throw XCTSkip("golden files rewritten; read the diff") }
    }

    // MARK: Writing

    func testShapeMatchesFCPsOwn() throws {
        let text = String(decoding: try Self.write(Self.goldens[0]).data, as: UTF8.self)
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(Array(lines.prefix(4)), [#"<?xml version="1.0" encoding="UTF-8"?>"#, "<!DOCTYPE fcpxml>", "",
                                                #"<fcpxml version="1.10">"#])
        // The asset's start is the file's own start timecode, as FCP writes it (B0: 01:00:00;00 DF).
        XCTAssertTrue(text.contains(#"<asset id="r2" name="mk-2997df-tc" start="107999892/30000s" duration="2100098/30000s""#))
        XCTAssertTrue(text.contains(#"<format id="r1" frameDuration="1001/30000s" width="640" height="360"/>"#))
        XCTAssertTrue(text.contains(#"<media-rep kind="original-media" src="file:///fixtures/markers/mk-2997df-tc.mov"/>"#))
        XCTAssertTrue(text.contains(#"<event name="mk-2997df-tc markers">"#))
        XCTAssertTrue(text.contains(#"format="r1" tcFormat="DF">"#))
        // B0's marker times on the same file: frame 855 of the trimmed clip is 36285249/10000 s. Here frame 0 is the start.
        XCTAssertTrue(text.contains(#"<marker start="107999892/30000s" duration="1001/30000s" value="Standard é / test"/>"#))
        // E1: no color becomes a to-do; nothing carries `completed`.
        XCTAssertFalse(text.contains("completed="))
        XCTAssertTrue(text.contains(#"<chapter-marker start="108038931/30000s" duration="1001/30000s" value="Chapter one"/>"#))
        XCTAssertFalse(text.contains("posterOffset"), "FB4")
        // FB1: the real duration; the keyword "chapter" made the type and is not repeated as a range.
        XCTAssertTrue(text.contains(#"duration="30030/30000s" value="Crosses 01:01:00;02" note="First line&#10;Second line"/>"#))
        XCTAssertFalse(text.contains("<keyword"))
        // An empty name is `value=""`, as FCP writes it.
        XCTAssertTrue(text.contains(#"value=""/>"#))
    }

    func testDropFrameAndRates() throws {
        XCTAssertEqual(FCPXMLMarkers.frameDuration(Self.basis2997DF), .init(1001, 30000))
        XCTAssertEqual(FCPXMLMarkers.frameDuration(Self.basis2398), .init(1001, 24000))
        XCTAssertEqual(FCPXMLMarkers.frameDuration(Self.basis5994DF), .init(1001, 60000))
        XCTAssertEqual(FCPXMLMarkers.frameDuration(rate: 25), .init(1, 25))
        XCTAssertEqual(FCPXMLMarkers.frameDuration(rate: 50), .init(1, 50))
        XCTAssertNil(FCPXMLMarkers.frameDuration(rate: 12.5))
        XCTAssertThrowsError(try FCPXMLMarkers.export(markers: [], media: Self.media2997,
                                                      basis: TimecodeBasis(startFrame: 0, nfr: 13, rate: 12.5, dropFrame: false,
                                                                           hasTimecode: false), eventName: "x"))
        // 59.94 DF: the start is a DF frame count, written as frames × 1001/60000 s; DF is only `tcFormat`.
        let text = String(decoding: try Self.write(Self.goldens[3]).data, as: UTF8.self)
        XCTAssertTrue(text.contains(#"start="\#((215_784 - 60) * 1001)/60000s""#))
        XCTAssertTrue(text.contains(#"tcFormat="DF""#))
        // 23.976 NDF.
        XCTAssertTrue(String(decoding: try Self.write(Self.goldens[1]).data, as: UTF8.self).contains(#"tcFormat="NDF""#))
        // Whole seconds are written as FCP writes them.
        XCTAssertEqual(FCPXMLMarkers.stamp(0, .init(1001, 30000)), "0s")
        XCTAssertEqual(FCPXMLMarkers.stamp(90000, .init(1, 25)), "3600s")
        XCTAssertEqual(FCPXMLMarkers.stamp(3, .init(1, 25)), "3/25s")
    }

    func testOverrideIsNotWritten() throws {
        let out = try Self.write(Self.goldens[2])
        let text = String(decoding: out.data, as: UTF8.self)
        XCTAssertTrue(out.report.overrideNotWritten)
        XCTAssertTrue(text.contains(#"start="0s" duration="1440/25s""#), "the file's own start, not the override")
        XCTAssertTrue(FCPXMLMarkers.notice(out.report, unconvertedFileMarkers: 0).contains("start override was not written"))
    }

    func testEscaping() throws {
        XCTAssertEqual(FCPXMLMarkers.escape("Standard é / test"), "Standard é / test", "raw UTF-8 and a literal /, as B0")
        XCTAssertEqual(FCPXMLMarkers.escape(#"a & b < c > d "e" 'f'"#), "a &amp; b &lt; c &gt; d &quot;e&quot; 'f'")
        XCTAssertEqual(FCPXMLMarkers.escape("a\r\nb\nc\td", keepBreaks: true), "a&#10;b&#10;c&#9;d")
        XCTAssertEqual(FCPXMLMarkers.escape("a\r\nb\tc"), "a b c")
        XCTAssertEqual(FCPXMLMarkers.escape("x\u{1}\u{7F}\u{FFFE}y 🎬"), "xy 🎬")
        XCTAssertEqual(FCPXMLMarkers.fileURL(URL(fileURLWithPath: "/Volumes/Media/Clip A/shot é & co.mov")),
                       "file:///Volumes/Media/Clip%20A/shot%20%C3%A9%20%26%20co.mov")
        let text = String(decoding: try Self.write(Self.goldens[1]).data, as: UTF8.self)
        XCTAssertTrue(text.contains(#"value="Tom &amp; Jerry &lt;&quot;quoted&quot;&gt; 'single'" note="a/b&#10;&#9;c""#))
        XCTAssertTrue(text.contains(#"src="file:///Volumes/Media/Clip%20A/shot%20%C3%A9%20%26%20co.mov""#))
        XCTAssertTrue(text.contains(#"name="shot é &amp; co""#))
        XCTAssertTrue(text.contains(#"hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000""#))
    }

    /// §16.9, F1: FCP 13.0 drops a marker that starts inside another marker's range, so the range is shortened to end on
    /// the frame before it; a chain shortens each link; a marker on the frame after a range, or a range with nothing
    /// inside, is untouched.
    func testMarkerInsideARangeShortensTheRange() throws {
        let markers = [
            Self.marker(30, duration: 30, name: "outer"),   // 30–59, with 45 inside → 30–44
            Self.marker(45, name: "inside"),
            Self.marker(210, duration: 60, name: "chain 1"), // 210–269, 225 inside → 210–224
            Self.marker(225, duration: 30, name: "chain 2"), // 225–254, 240 inside → 225–239
            Self.marker(240, name: "chain end"),
            Self.marker(300, duration: 30, name: "touching"), // 300–329; 330 is after it → untouched
            Self.marker(330, name: "after"),
            Self.marker(500, duration: 10, name: "clear"),   // nothing inside → untouched
        ]
        let nested = FCPXMLMarkers.keepNested(markers)
        XCTAssertEqual(nested.lengths, [15, 1, 15, 15, 1, 30, 1, 10])
        XCTAssertEqual(nested.shortened, 3)

        let out = try FCPXMLMarkers.export(markers: markers.shuffled(), media: Self.media2997, basis: Self.basis2997DF,
                                           eventName: "nested")
        XCTAssertEqual(out.report.shortened, 3)
        XCTAssertEqual(out.report.ranged, 5, "outer, both chain links, touching and clear: each still longer than a frame")
        let text = String(decoding: out.data, as: UTF8.self)
        func line(_ name: String) -> String { text.split(separator: "\n").first { $0.contains("value=\"\(name)\"") }.map(String.init) ?? "" }
        XCTAssertTrue(line("outer").contains("start=\"\(FCPXMLMarkers.stamp(107_892 + 30, FCPXMLMarkers.frameDuration(Self.basis2997DF)!))\" duration=\"15015/30000s\""))
        XCTAssertTrue(line("chain 1").contains("duration=\"15015/30000s\""))
        XCTAssertTrue(line("chain 2").contains("duration=\"15015/30000s\""))
        XCTAssertTrue(line("touching").contains("duration=\"30030/30000s\""))
        XCTAssertTrue(line("clear").contains("duration=\"10010/30000s\""))

        // Read back, every marker is there and none starts inside another's range.
        let back = try FCPXMLMarkers.read(out.data, fileName: "mk-2997df-tc.mov", rate: Self.r2997, lastFrame: 2097,
                                          now: Self.date).markers.sorted { $0.frame < $1.frame }
        XCTAssertEqual(back.map { $0.frame }, [30, 45, 210, 225, 240, 300, 330, 500])
        for (a, b) in zip(back, back.dropFirst()) { XCTAssertLessThanOrEqual(a.frame + a.duration, b.frame) }

        XCTAssertEqual(FCPXMLMarkers.notice(out.report, unconvertedFileMarkers: 0),
                       "Exported 8 markers to Final Cut Pro XML. "
                       + "3 ranged markers were shortened so Final Cut keeps the markers inside them.")
        var one = FCPXMLMarkers.ExportReport()
        one.markers = 2
        one.shortened = 1
        XCTAssertEqual(FCPXMLMarkers.notice(one, unconvertedFileMarkers: 0),
                       "Exported 2 markers to Final Cut Pro XML. 1 ranged marker was shortened so Final Cut keeps the "
                       + "marker inside it.")
        try assertValid(out.data, "nested")  // last: it skips without FCP
    }

    /// A marker can't be shortened below one frame: one sharing its start frame with the next is left as it is.
    func testSameStartFrameIsNotShortened() {
        let nested = FCPXMLMarkers.keepNested([Self.marker(10, duration: 20), Self.marker(10), Self.marker(40)])
        XCTAssertEqual(nested.lengths, [20, 1, 1])
        XCTAssertEqual(nested.shortened, 0)
    }

    func testReportAndNotice() throws {
        let r = try Self.write(Self.goldens[0]).report
        XCTAssertEqual(r.markers, 6)
        XCTAssertEqual(r.chapters, 1)
        XCTAssertEqual(r.ranged, 1)
        XCTAssertEqual(r.droppedColors, 3, "red, green, purple; the chapter's yellow and blue are not counted")
        XCTAssertEqual(r.notes, 1)
        XCTAssertFalse(r.overrideNotWritten)
        XCTAssertEqual(FCPXMLMarkers.notice(r, unconvertedFileMarkers: 2),
                       "Exported 6 markers to Final Cut Pro XML. 1 is a chapter marker. Final Cut has no marker colors: "
                       + "3 colors were dropped. This file’s 2 file markers were not exported; convert them first.")
        let k = try Self.write(Self.goldens[1]).report
        XCTAssertEqual(k.keywordRanges, 2)
        XCTAssertEqual(k.chapters, 1, "the keyword is matched in any case")
    }

    // MARK: Reading FCP's own export (B0)

    func testReadB0Project() throws {
        let r = try FCPXMLMarkers.read(try Self.fixture("fcp-reference-13.0-project"), fileName: "mk-2997df-tc.mov",
                                       rate: Self.r2997, lastFrame: 2097, now: Self.date)
        XCTAssertEqual(r.match, .path)
        XCTAssertEqual(r.clips, 1)
        // Source time: the trim (855 frames) and the clip's place on the timeline (0) don't move them (§16.3).
        XCTAssertEqual(r.markers.map(\.frame), [855, 870, 878, 894, 1793])
        XCTAssertEqual(r.markers.map(\.name), ["Standard é / test", "To do item", "To Do completed", "Chapter", ""])
        XCTAssertEqual(r.markers.map(\.color), [.blue, .red, .green, .yellow, .blue])
        XCTAssertEqual(r.markers.map(\.keywords), [[], [], [], ["chapter"], []])
        XCTAssertEqual(r.markers.map(\.duration), [1, 1, 1, 1, 1])
        XCTAssertEqual(r.markers.map(\.notes), ["", "", "", "", ""])
        XCTAssertEqual(r.chapters, 1)
        XCTAssertEqual([r.outside, r.rounded, r.repeated, r.elsewhere, r.retimed, r.unreadKeywordRanges], [0, 0, 0, 0, 0, 0])
    }

    func testReadB0BrowserClipHasNone() throws {
        let r = try FCPXMLMarkers.read(try Self.fixture("fcp-reference-13.0-browser-clip"), fileName: "mk-2997df-tc.mov",
                                       rate: Self.r2997, lastFrame: 2097)
        XCTAssertEqual(r.match, .path)
        XCTAssertEqual(r.clips, 1)
        XCTAssertTrue(r.markers.isEmpty)
    }

    func testReadB0AtAnotherRateIsRefused() throws {
        XCTAssertThrowsError(try FCPXMLMarkers.read(try Self.fixture("fcp-reference-13.0-project"), fileName: "mk-2997df-tc.mov",
                                                    rate: 25, lastFrame: 2097)) {
            XCTAssertEqual($0 as? FCPXMLMarkers.ReadError, .rateMismatch)
        }
    }

    func testBundleIsRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b0-\(UUID().uuidString).fcpxmld")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = try Self.fixture("fcp-reference-13.0-project")
        try data.write(to: dir.appendingPathComponent("Info.fcpxml"))
        XCTAssertEqual(try FCPXMLMarkers.document(at: dir), data)
        XCTAssertTrue(FCPXMLMarkers.looksLikeFCPXML(data))
        XCTAssertFalse(FCPXMLMarkers.looksLikeFCPXML(Data("<?xml version=\"1.0\"?><xmeml/>".utf8)))
    }

    // MARK: Round trip

    func testRoundTrip() throws {
        for g in Self.goldens.dropLast() {
            let data = try Self.write(g).data
            let r = try FCPXMLMarkers.read(data, fileName: g.media.url.lastPathComponent, rate: g.basis.rate,
                                           lastFrame: g.media.frameCount - 1, now: Self.date)
            let sorted = g.markers.sorted { $0.frame < $1.frame }
            XCTAssertEqual(r.match, .path, g.file)
            XCTAssertEqual(r.markers.map(\.frame), sorted.map(\.frame), g.file)
            XCTAssertEqual(r.markers.map(\.name), sorted.map { Marker.singleLine($0.name) }, g.file)
            XCTAssertEqual(r.markers.map(\.notes), sorted.map {
                $0.notes.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }, g.file)
            XCTAssertEqual(r.markers.map(\.duration), sorted.map(\.duration), "\(g.file): FB1, real durations")
            // Types: chapters come back as Yellow with the keyword; everything else as a standard marker, Blue (FC1).
            for (got, sent) in zip(r.markers, sorted) {
                let chapter = sent.keywords.contains { $0.lowercased() == "chapter" }
                XCTAssertEqual(got.color, chapter ? .yellow : .blue, g.file)
                XCTAssertEqual(Set(got.keywords.map { $0.lowercased() }), Set(sent.keywords.map { $0.lowercased() }), g.file)
            }
            XCTAssertEqual(r.unreadKeywordRanges, 0, g.file)
        }
    }

    // MARK: Times in any spelling

    func testTimeParse() {
        typealias T = FCPXMLMarkers.Time
        XCTAssertEqual(T.parse("1001/30000s"), T(1001, 30000))
        XCTAssertEqual(T.parse("36285249/10000s"), T(108_855_747, 30000), "reduced and unreduced are the same time")
        XCTAssertEqual(T.parse("0s"), T(0))
        XCTAssertEqual(T.parse("3600s"), T(3600))
        XCTAssertEqual(T.parse("3628.5249s"), T(36_285_249, 10000))
        XCTAssertEqual(T.parse("-0.5s"), T(-1, 2))
        XCTAssertEqual(T.parse(" 5 "), T(5))
        XCTAssertNil(T.parse("1/0s"))
        XCTAssertNil(T.parse("01:00:00:00"))
        XCTAssertNil(T.parse(""))
        XCTAssertEqual(T(36_285_249, 10000).string, "36285249/10000s")
        XCTAssertEqual(T(6, 2).string, "3s")
        XCTAssertEqual((T(36_285_249, 10000) - T(107_999_892, 30000)).frames(of: T(1001, 30000)).frames, 855)
    }

    /// A hand-made document: the same frame in four spellings, a rounded time, a marker outside, a marker on a gap, a
    /// retimed use, a second use repeating a marker, a nested asset-clip, a keyword range, and a note.
    static func synthetic(fileName: String = "clip.mov", otherAssetMarkers: Bool = false) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.13">
          <resources>
            <format id="f25" frameDuration="1/25s" width="1920" height="1080"/>
            <asset id="a1" name="clip" start="3600s" duration="60s" format="f25">
              <media-rep kind="original-media" src="file:///Volumes/X/\(fileName)"/>
            </asset>
            <asset id="a2" name="other" start="0s" duration="60s" format="f25">
              <media-rep kind="original-media" src="file:///Volumes/X/other.mov"/>
            </asset>
          </resources>
          <library><event name="e">
            <asset-clip ref="a1" start="3600s" duration="60s">
              <marker start="3601s" duration="1/25s" value="one"/>
              <marker start="90026/25s" duration="2/25s" value="two" note="line 1&#10;line 2"/>
              <marker start="3602.04s" duration="0.08s" value="three" completed="0"/>
              <marker start="3603.01s" duration="1/25s" value="rounded"/>
              <marker start="3700s" value="outside"/>
              <keyword start="90026/25s" duration="2/25s" value="alpha, beta"/>
              <keyword start="3650s" duration="1s" value="loose"/>
            </asset-clip>
            <project name="p"><sequence format="f25" tcStart="0s"><spine>
              <gap offset="0s" duration="5s"><marker start="1s" value="on a gap"/></gap>
              <asset-clip ref="a1" offset="5s" start="3601s" duration="10s">
                <marker start="3601s" duration="1/25s" value="one"/>
                <asset-clip ref="a1" lane="1" offset="3602s" start="3610s" duration="2s">
                  <marker start="3610s" value="nested"/>
                </asset-clip>
              </asset-clip>
              <asset-clip ref="a1" offset="15s" start="3620s" duration="10s">
                <timeMap><timept time="0s" value="0s"/></timeMap>
                <marker start="3621s" value="retimed"/>
              </asset-clip>
              \(otherAssetMarkers ? #"<asset-clip ref="a2" offset="25s" start="0s" duration="5s"><marker start="1s" value="x"/></asset-clip>"# : "")
            </spine></sequence></project>
          </event></library>
        </fcpxml>
        """.utf8)
    }

    func testAnyDenominatorAndEdgeCases() throws {
        let r = try FCPXMLMarkers.read(Self.synthetic(), fileName: "clip.mov", rate: 25, lastFrame: 1499, now: Self.date)
        XCTAssertEqual(r.match, .path)
        XCTAssertEqual(r.clips, 3, "the browser clip, the project use, the nested use; the retimed one is not read")
        XCTAssertEqual(r.markers.map(\.frame), [25, 26, 51, 75, 250])
        XCTAssertEqual(r.markers.map(\.name), ["one", "two", "three", "rounded", "nested"])
        XCTAssertEqual(r.markers.map(\.duration), [1, 2, 2, 1, 1])
        XCTAssertEqual(r.markers[1].notes, "line 1\nline 2")
        XCTAssertEqual(r.markers[1].keywords, ["alpha", "beta"])
        XCTAssertEqual(r.markers[2].color, .red)
        XCTAssertEqual(r.rounded, 1)
        XCTAssertEqual(r.outside, 1)
        XCTAssertEqual(r.repeated, 1, "the project use repeats `one`")
        XCTAssertEqual(r.elsewhere, 1, "the gap's marker")
        XCTAssertEqual(r.retimed, 1)
        XCTAssertEqual(r.unreadKeywordRanges, 1)
    }

    func testClipMatching() throws {
        // By asset name when no media-rep names the file.
        XCTAssertEqual(try FCPXMLMarkers.read(Self.synthetic(fileName: "renamed.mov"), fileName: "clip.mxf", rate: 25,
                                              lastFrame: 1499).match, .name)
        // Neither: the only asset with markers.
        XCTAssertEqual(try FCPXMLMarkers.read(Self.synthetic(fileName: "renamed.mov"), fileName: "graded.mov", rate: 25,
                                              lastFrame: 1499).match, .onlyAsset)
        // Two assets with markers and neither is the file: refused, naming them.
        XCTAssertThrowsError(try FCPXMLMarkers.read(Self.synthetic(fileName: "renamed.mov", otherAssetMarkers: true),
                                                    fileName: "graded.mov", rate: 25, lastFrame: 1499)) {
            XCTAssertEqual($0 as? FCPXMLMarkers.ReadError, .noMatchingClip(["clip", "other"]))
        }
        // The file's own clip is chosen; the other asset's marker is counted as elsewhere.
        let r = try FCPXMLMarkers.read(Self.synthetic(otherAssetMarkers: true), fileName: "CLIP.mov", rate: 25, lastFrame: 1499)
        XCTAssertEqual(r.match, .path)
        XCTAssertEqual(r.elsewhere, 2)
        // Not FCPXML.
        XCTAssertThrowsError(try FCPXMLMarkers.read(Data("<xmeml/>".utf8), fileName: "clip.mov", rate: 25, lastFrame: 10)) {
            XCTAssertEqual($0 as? FCPXMLMarkers.ReadError, .notFCPXML)
        }
    }
}
