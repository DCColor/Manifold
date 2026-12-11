import XCTest
@testable import PictureGeometry

/// The window half of docs/BUGS.md, "iPhone clips open rotated or flipped" (2026-10-29). MEASURED by Robbie and Joey: on a
/// MacBook Air at 2048 × 1332 pt, IMG_9457.MOV (2160 × 3840 displayed) opened at 720 × 1280 and could not be made
/// smaller, taller than the visible screen.
final class WindowFitTests: XCTestCase {

    private let minContent = CGSize(width: 720, height: 460)   // ContentView().frame(minWidth: 720, minHeight: 460)
    private let chromes: [CGFloat] = [0, 64, 300]              // no chrome, the docked bar, the bar and a tray

    // A 2048 × 1332 Air: menu bar 37 pt; with the Dock hidden, and with a 70-pt Dock at the bottom.
    private let airScreens = [CGSize(width: 2048, height: 1295), CGSize(width: 2048, height: 1225)]
    private let shapes: [(String, CGSize)] = [("vertical", CGSize(width: 2160, height: 3840)),
                                              ("square", CGSize(width: 1080, height: 1080)),
                                              ("landscape 4K", CGSize(width: 3840, height: 2160)),
                                              ("landscape HD", CGSize(width: 1920, height: 1080)),
                                              ("scope", CGSize(width: 2048, height: 858)),
                                              ("2.39", CGSize(width: 4096, height: 1714))]

    /// The opening rule's request: 80% of the visible height at up to 1:1 (2× display), as `openingContentWidth` asks.
    private func openingRequest(_ s: CGSize, _ screen: CGSize) -> CGFloat {
        let aspect = s.width / s.height
        return min(s.width / 2, screen.width * 0.8, screen.height * 0.8 * aspect)
    }

    /// W1: a new window opens inside the visible frame on the Air, for every shape and chrome the tests carry.
    func testOpeningFitsAMacBookAir() {
        for screen in airScreens { for (name, s) in shapes { for chrome in chromes {
            let aspect = s.width / s.height
            let r = WindowFit.solve(pictureWidth: openingRequest(s, screen), aspect: aspect, chrome: chrome,
                                    floor: .window, minContent: minContent, maxContent: screen)
            XCTAssertLessThanOrEqual(r.content.width, screen.width, "\(name) chrome \(chrome)")
            XCTAssertLessThanOrEqual(r.content.height, screen.height, "\(name) chrome \(chrome) on \(screen)")
            XCTAssertGreaterThanOrEqual(r.content.width, minContent.width)
            XCTAssertGreaterThanOrEqual(r.content.height, minContent.height)
            // On shape: the picture's box is the picture.
            XCTAssertEqual(r.pictureWidth / aspect + chrome, r.content.height, accuracy: 1.5,
                           "\(name) chrome \(chrome): the picture is \(r.pictureWidth) wide in \(r.content)")
        }}}
    }

    /// The case that was reported, in numbers: before, 720 × 1280 on a screen 1225–1295 tall. Now inside it.
    func testIMG9457OnTheAir() {
        let r = WindowFit.solve(pictureWidth: 720, aspect: 2160.0 / 3840.0, chrome: 64, floor: .window,
                                minContent: minContent, maxContent: airScreens[1])
        XCTAssertEqual(r.content.height, 1225)
        XCTAssertEqual(r.pictureWidth, ((1225 - 64) * 2160.0 / 3840.0).rounded())
        XCTAssertEqual(r.content.width, 720)
        XCTAssertTrue(r.isPillarboxed)
    }

    /// W1: the user's floor. Asked for nothing (a drag to 1 pt), every shape lands at its picture floor: the shorter side
    /// 320, or taller where the window's own 460-pt minimum height asks for more picture. The window never goes below
    /// 720 × 460.
    func testResizeFloorForEveryShape() {
        let big = CGSize(width: 3840, height: 2100)
        for (name, s) in shapes { for chrome in chromes {
            let aspect = s.width / s.height
            let r = WindowFit.solve(pictureWidth: 1, aspect: aspect, chrome: chrome, floor: .picture,
                                    minContent: minContent, maxContent: big)
            let pictureH = r.pictureWidth / aspect
            let short = min(r.pictureWidth, pictureH)
            let fillsMinimumHeight = (minContent.height - chrome) // the growth rule's height, when it applies
            // A picture wider than 2.25:1 stops at the window's minimum width instead (short side 301 for 2.39).
            let floorShort = min(320, 720 / max(aspect, 1))
            XCTAssertGreaterThanOrEqual(short, floorShort - 0.5, "\(name) chrome \(chrome)")
            XCTAssertTrue(abs(short - floorShort) <= 1 || abs(pictureH - fillsMinimumHeight) <= 1,
                          "\(name) chrome \(chrome): picture \(r.pictureWidth)×\(pictureH)")
            XCTAssertGreaterThanOrEqual(r.content.width, 720)
            XCTAssertGreaterThanOrEqual(r.content.height, 460)
        }}
        // The vertical case in numbers, with the docked bar: 320 × 569 in a 720 × 633 window.
        let v = WindowFit.solve(pictureWidth: 1, aspect: 9.0 / 16.0, chrome: 64, floor: .picture,
                                minContent: minContent, maxContent: big)
        XCTAssertEqual(v.pictureWidth, 320)
        XCTAssertEqual(v.content, CGSize(width: 720, height: 633))
    }

    /// The window floor keeps every fresh landscape size what it was: at or above 720 wide, the solve is the old one.
    func testLandscapeUnchangedAboveTheWindowMinimum() {
        let screen = CGSize(width: 3840, height: 2100)
        for aspect in [16.0 / 9.0, 2.39, 1.33, 1.0] { for chrome in chromes {
            for w in stride(from: CGFloat(1), through: 3000, by: 37) {
                let r = WindowFit.solve(pictureWidth: w, aspect: aspect, chrome: chrome, floor: .window,
                                        minContent: minContent, maxContent: screen)
                // The pre-2026-10-29 solve, restated.
                let oldBudget = max(min(screen.width, max(screen.height - chrome, 1) * aspect), minContent.width)
                var oldW = min(max(w, minContent.width), oldBudget)
                if oldW / aspect + chrome < minContent.height {
                    oldW = min(max(oldW, (minContent.height - chrome) * aspect), oldBudget)
                }
                let old = CGSize(width: oldW.rounded(), height: max(oldW / aspect + chrome, minContent.height).rounded())
                XCTAssertEqual(r.content, old, "aspect \(aspect) chrome \(chrome) asked \(w)")
            }
        }}
    }

    /// W3: a screen too short for the picture floor still gets a window inside it: the screen cap outranks the floor.
    /// The ASUS PA147 at 1920 × 550 pt (menu bar 25).
    func testScreenCapOutranksThePictureFloor() {
        let asus = CGSize(width: 1920, height: 525)
        for (name, s) in shapes { for chrome: CGFloat in [0, 64] {
            for floor in [WindowFit.Floor.window, .picture] {
                let r = WindowFit.solve(pictureWidth: 5000, aspect: s.width / s.height, chrome: chrome, floor: floor,
                                        minContent: minContent, maxContent: asus)
                XCTAssertLessThanOrEqual(r.content.height, asus.height, "\(name) chrome \(chrome)")
                XCTAssertLessThanOrEqual(r.content.width, asus.width, "\(name) chrome \(chrome)")
            }
        }}
    }

    /// A re-solve keeps a pillarboxed picture where the user left it, and reads an ordinary window's width as its picture's.
    func testCurrentPictureWidth() {
        let pillar = WindowFit.solve(pictureWidth: 1, aspect: 9.0 / 16.0, chrome: 64, floor: .picture,
                                     minContent: minContent, maxContent: CGSize(width: 3840, height: 2100))
        XCTAssertEqual(WindowFit.currentPictureWidth(contentWidth: 720, last: pillar), 320)
        XCTAssertEqual(WindowFit.currentPictureWidth(contentWidth: 900, last: pillar), 900)   // the window moved since
        XCTAssertEqual(WindowFit.currentPictureWidth(contentWidth: 1400, last: nil), 1400)
        let full = WindowFit.solve(pictureWidth: 1400, aspect: 16.0 / 9.0, chrome: 64, floor: .window,
                                   minContent: minContent, maxContent: CGSize(width: 3840, height: 2100))
        XCTAssertFalse(full.isPillarboxed)
        XCTAssertEqual(WindowFit.currentPictureWidth(contentWidth: 1400, last: full), 1400)
    }

    // MARK: - "Same as last window" (FixedPictureArea)

    /// The four sources the feature names, in DISPLAY pixels.
    private let sameAsLastSources: [(String, CGSize)] = [("UHD", CGSize(width: 3840, height: 2160)),
                                                         ("HD", CGSize(width: 1920, height: 1080)),
                                                         ("2.39", CGSize(width: 4096, height: 1714)),
                                                         ("9:16", CGSize(width: 2160, height: 3840))]
    private let studio = CGSize(width: 3840, height: 2100)   // a large screen: no screen cap in these cases

    /// A new window opens with its picture area at the remembered size, whatever the source, and the picture
    /// aspect-fits inside it. The 9:16 picture is pillarboxed below the 320-pt picture floor: the floor is not
    /// enforced inside the area.
    func testNewWindowOpensAtTheRememberedArea() {
        let remembered = CGSize(width: 960, height: 540)
        for (name, s) in sameAsLastSources { for chrome in chromes {
            let aspect = s.width / s.height
            // What "Fit when opened" would have given this file: must NOT be used when something is remembered.
            let opening = WindowFit.solve(pictureWidth: openingRequest(s, studio), aspect: aspect, chrome: chrome,
                                          floor: .window, minContent: minContent, maxContent: studio).content
            let step = FixedPictureArea.open(remembered: remembered, openingContent: opening, chrome: chrome,
                                             minContent: minContent, maxContent: studio)
            XCTAssertEqual(step.content, CGSize(width: 960, height: 540 + chrome), "\(name) chrome \(chrome)")
            XCTAssertEqual(step.area, remembered, "\(name) chrome \(chrome)")
            XCTAssertNil(step.remember, "\(name): an existing remembered size is not rewritten by opening")
            let picture = FixedPictureArea.fittedPicture(aspect: aspect, in: step.area)
            XCTAssertLessThanOrEqual(picture.width, step.area.width + 0.01, name)
            XCTAssertLessThanOrEqual(picture.height, step.area.height + 0.01, name)
            XCTAssertEqual(picture.width / picture.height, aspect, accuracy: 0.001, name)
        }}
        let vertical = FixedPictureArea.fittedPicture(aspect: 2160.0 / 3840.0, in: remembered)
        XCTAssertEqual(vertical.height, 540, accuracy: 0.01)
        XCTAssertEqual(vertical.width, 303.75, accuracy: 0.01)                 // under the 320-pt floor, allowed
        let scope = FixedPictureArea.fittedPicture(aspect: 4096.0 / 1714.0, in: remembered)
        XCTAssertEqual(scope.width, 960, accuracy: 0.01)                        // letterboxed
        XCTAssertEqual(scope.height, 960 * 1714.0 / 4096.0, accuracy: 0.01)
    }

    /// With nothing remembered, the first window opens at today's "Fit when opened" result, and that area becomes the
    /// remembered size. A malformed stored value counts as nothing remembered.
    func testFirstWindowSeedsTheRememberedArea() {
        for (name, s) in sameAsLastSources { for chrome in chromes {
            let opening = WindowFit.solve(pictureWidth: openingRequest(s, studio), aspect: s.width / s.height,
                                          chrome: chrome, floor: .window, minContent: minContent, maxContent: studio)
            for stored in [nil, CGSize(width: 0, height: 540), CGSize(width: CGFloat.nan, height: 1)] as [CGSize?] {
                let step = FixedPictureArea.open(remembered: stored, openingContent: opening.content, chrome: chrome,
                                                 minContent: minContent, maxContent: studio)
                XCTAssertEqual(step.content, opening.content, "\(name) chrome \(chrome)")
                XCTAssertEqual(step.remember, CGSize(width: opening.content.width,
                                                     height: opening.content.height - chrome), "\(name)")
                XCTAssertEqual(step.area, step.remember)
            }
        }}
    }

    /// A remembered area larger than this screen opens inside it, shrunk on its own shape; the remembered size is
    /// not rewritten (the next window on the big screen still gets it).
    func testRememberedAreaRespectsTheScreenCap() {
        let remembered = CGSize(width: 3000, height: 1688)
        for screen in airScreens { for chrome in chromes {
            let step = FixedPictureArea.open(remembered: remembered, openingContent: .zero, chrome: chrome,
                                             minContent: minContent, maxContent: screen)
            guard let content = step.content else { return XCTFail("open must size the window") }
            XCTAssertLessThanOrEqual(content.width, screen.width)
            XCTAssertLessThanOrEqual(content.height, screen.height)
            XCTAssertEqual(step.area.width / step.area.height, 3000.0 / 1688.0, accuracy: 0.01)
            XCTAssertNil(step.remember)
        }}
    }

    /// A file change in an open window keeps the frame: whatever the new source's shape, the step leaves the content
    /// alone and the area unchanged, and the remembered size is not touched. The same step covers the nil size between
    /// a stream and a file (the 16:9 fallback) and an HLS ladder step.
    func testFileChangeKeepsTheFrame() {
        let area = CGSize(width: 1600, height: 900)
        for (name, s) in sameAsLastSources {
            let step = FixedPictureArea.sourceChanged(area: area)
            XCTAssertNil(step.content, name)
            XCTAssertEqual(step.area, area, name)
            XCTAssertNil(step.remember, name)
            let picture = FixedPictureArea.fittedPicture(aspect: s.width / s.height, in: area)
            XCTAssertTrue(abs(picture.width - area.width) < 0.01 || abs(picture.height - area.height) < 0.01,
                          "\(name) touches two edges of the area")
        }
    }

    /// ⌘2 resizes the window exactly as in every other mode (`WindowFit.solve` at half the source's width in points),
    /// and the area it leaves becomes the remembered size, which the next new window opens at.
    func testCommand2UpdatesTheRememberedArea() {
        let backingScale: CGFloat = 2
        for (name, s) in sameAsLastSources { for chrome in chromes {
            let aspect = s.width / s.height
            let request = (s.width * 0.5 / backingScale).rounded()          // `WindowSizer.rasterContentWidth`
            let solved = WindowFit.solve(pictureWidth: request, aspect: aspect, chrome: chrome, floor: .window,
                                         minContent: minContent, maxContent: studio)
            let adopted = FixedPictureArea.adopt(content: solved.content, chrome: chrome)
            XCTAssertNil(adopted.content, "\(name): adopting moves nothing; the preset already did")
            XCTAssertEqual(adopted.remember, CGSize(width: solved.content.width, height: solved.content.height - chrome))
            let next = FixedPictureArea.open(remembered: adopted.remember, openingContent: .zero, chrome: chrome,
                                             minContent: minContent, maxContent: studio)
            XCTAssertEqual(next.content, solved.content, "\(name) chrome \(chrome): the next window matches ⌘2's")
        }}
        // UHD in numbers: 1920 × 1080 points of picture on a 2× display.
        let uhd = WindowFit.solve(pictureWidth: 960, aspect: 16.0 / 9.0, chrome: 0, floor: .window,
                                  minContent: minContent, maxContent: studio)
        XCTAssertEqual(FixedPictureArea.adopt(content: uhd.content, chrome: 0).remember, CGSize(width: 960, height: 540))
    }

    /// Every other mode is unchanged: the opening rule, the presets and Fit to Screen produce today's sizes for the four
    /// sources, restated from the pre-"Same as last window" solve.
    func testOtherModesUnchanged() {
        let backingScale: CGFloat = 2
        for (name, s) in sameAsLastSources { for chrome in chromes {
            let aspect = s.width / s.height
            var requests: [(String, CGFloat)] = [("Fit when opened", openingRequest(s, studio)),
                                                 ("Fit to Screen", .greatestFiniteMagnitude)]
            for f: CGFloat in [1, 0.75, 0.5, 0.25] { requests.append(("\(f)", (s.width * f / backingScale).rounded())) }
            for (mode, w) in requests {
                let r = WindowFit.solve(pictureWidth: w, aspect: aspect, chrome: chrome, floor: .window,
                                        minContent: minContent, maxContent: studio)
                let budget = max(min(studio.width, max(studio.height - chrome, 1) * aspect), WindowFit.absoluteMinimumWidth)
                var v = min(max(w, minContent.width), budget)
                if v / aspect + chrome < minContent.height { v = min(max(v, (minContent.height - chrome) * aspect), budget) }
                let expected = CGSize(width: max(v, minContent.width).rounded(),
                                      height: max(v / aspect + chrome, minContent.height).rounded())
                XCTAssertEqual(r.content, expected, "\(name) \(mode) chrome \(chrome)")
            }
        }}
    }

    // MARK: - "Same as last window": tray, dock and the divider limit

    private let tray = CGFloat(204)       // WindowChrome.defaultTrayHeight
    private let dockedBar = CGFloat(76)   // WindowChrome.dockedControlBarHeight

    /// Opening and closing the scopes tray changes the window by the tray only; the area keeps its size, for every
    /// source shape (the picture inside it does not move either), and the remembered size is not touched.
    func testTrayOpenAndCloseKeepsTheArea() {
        let area = CGSize(width: 1600, height: 900)
        var chrome: CGFloat = 0
        var frames: [CGSize] = []
        for next in [tray, 0, tray, 0] {
            let step = FixedPictureArea.chromeChanged(area: area, chrome: next, minContent: minContent, maxContent: studio)
            XCTAssertEqual(step.area, area)
            XCTAssertNil(step.remember)
            guard let content = step.content else { return XCTFail("a chrome change sizes the window") }
            XCTAssertEqual(content.width, area.width)
            XCTAssertEqual(content.height - next, area.height, "the area above the chrome is unchanged")
            frames.append(content)
            chrome = next
        }
        XCTAssertEqual(chrome, 0)
        XCTAssertEqual(frames, [CGSize(width: 1600, height: 1104), CGSize(width: 1600, height: 900),
                                CGSize(width: 1600, height: 1104), CGSize(width: 1600, height: 900)])
        for (name, s) in sameAsLastSources {
            let aspect = s.width / s.height
            let trayOpen = FixedPictureArea.area(content: frames[0], chrome: tray)
            XCTAssertEqual(FixedPictureArea.fittedPicture(aspect: aspect, in: trayOpen),
                           FixedPictureArea.fittedPicture(aspect: aspect, in: area), "\(name): the picture holds still")
        }
    }

    /// Docking and undocking the control bar is the same event: the window grows and shrinks by the bar. With the tray
    /// open as well, the two add.
    func testDockAndUndockKeepTheArea() {
        let area = CGSize(width: 960, height: 540)
        for (chrome, height) in [(dockedBar, 616), (dockedBar + tray, 820), (tray, 744), (0, 540)] as [(CGFloat, CGFloat)] {
            let step = FixedPictureArea.chromeChanged(area: area, chrome: chrome, minContent: minContent, maxContent: studio)
            XCTAssertEqual(step.content, CGSize(width: 960, height: height), "chrome \(chrome)")
            XCTAssertEqual(step.area, area)
        }
        // A small area under the window's 720 × 460 minimum: the window keeps its minimum, the area keeps its size.
        let small = CGSize(width: 480, height: 270)
        let docked = FixedPictureArea.chromeChanged(area: small, chrome: dockedBar, minContent: minContent, maxContent: studio)
        XCTAssertEqual(docked.content, CGSize(width: 720, height: 460))
        XCTAssertEqual(docked.area, small)
    }

    /// Past the screen cap the window shows a smaller area on the same shape, and closing the tray gives the whole area
    /// back: the step keeps the area asked for.
    func testScreenCapOnTrayOpenIsGivenBack() {
        let screen = airScreens[1]                         // 2048 × 1225
        let area = CGSize(width: 1920, height: 1080)
        let open = FixedPictureArea.chromeChanged(area: area, chrome: tray + dockedBar, minContent: minContent,
                                                  maxContent: screen)
        guard let capped = open.content else { return XCTFail() }
        XCTAssertLessThanOrEqual(capped.height, screen.height)
        let shown = FixedPictureArea.area(content: capped, chrome: tray + dockedBar)
        XCTAssertEqual(shown.width / shown.height, 16.0 / 9.0, accuracy: 0.01)
        XCTAssertEqual(open.area, area)
        let closed = FixedPictureArea.chromeChanged(area: open.area, chrome: 0, minContent: minContent, maxContent: screen)
        XCTAssertEqual(closed.content, CGSize(width: 1920, height: 1080))
    }

    /// The divider's ceiling is measured against the AREA's height. At the ceiling the window is exactly the visible
    /// height and the area is whole; a point more and the screen cap takes it out of the area. For a letterboxed 2.39
    /// picture the old width ÷ aspect measure overstated the room by the letterbox bars, and a tray at that ceiling
    /// shrank the area.
    func testDividerLimitUsesTheRealArea() {
        let screen = CGSize(width: 3840, height: 2100)
        let area = CGSize(width: 2400, height: 1350)
        let ceiling = FixedPictureArea.maxChrome(area: area, maxContentHeight: screen.height)
        XCTAssertEqual(ceiling, 750)
        let atCeiling = FixedPictureArea.chromeChanged(area: area, chrome: ceiling, minContent: minContent, maxContent: screen)
        XCTAssertEqual(atCeiling.content, CGSize(width: 2400, height: 2100))
        let past = FixedPictureArea.chromeChanged(area: area, chrome: ceiling + 1, minContent: minContent, maxContent: screen)
        XCTAssertLessThan(past.content!.width, area.width, "past the ceiling the screen cap shrinks the area")

        let scopeAspect = 4096.0 / 1714.0
        let oldCeiling = screen.height - area.width / scopeAspect          // width ÷ aspect: the picture, not the area
        XCTAssertGreaterThan(oldCeiling, ceiling + 300)
        let oldStep = FixedPictureArea.chromeChanged(area: area, chrome: oldCeiling, minContent: minContent, maxContent: screen)
        XCTAssertLessThan(FixedPictureArea.area(content: oldStep.content!, chrome: oldCeiling).height, area.height - 300,
                          "the old ceiling let the tray shrink the area")
        // A screen shorter than the area: no room for chrome at all, never negative.
        XCTAssertEqual(FixedPictureArea.maxChrome(area: area, maxContentHeight: 1000), 0)
    }

    // MARK: - Stage 3: the fit scale, the title marker, and an empty window adopting the setting

    /// The fit scale is device pixels per source pixel, the app's 100%: a UHD picture filling a 1920-pt area on a 2×
    /// screen is 100%; an HD picture in the same area is 200%; a 9:16 picture pillarboxed in a 16:9 area is scaled by
    /// the area's HEIGHT.
    func testFitScaleUsesTheAppsHundredPercent() {
        let area = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(FixedPictureArea.fitScale(source: CGSize(width: 3840, height: 2160), area: area, backingScale: 2)!,
                       1.0, accuracy: 1e-9)
        XCTAssertEqual(FixedPictureArea.fitScale(source: CGSize(width: 1920, height: 1080), area: area, backingScale: 2)!,
                       2.0, accuracy: 1e-9)
        // 9:16 1080×1920 in 1920×1080 pt: 607.5 × 1080 pt → 1215 px wide of 1080 → 112.5%.
        XCTAssertEqual(FixedPictureArea.fitScale(source: CGSize(width: 1080, height: 1920), area: area, backingScale: 2)!,
                       1.125, accuracy: 1e-9)
        // 2.39 4096×1714 letterboxed: width-bound, 3840 px of 4096.
        XCTAssertEqual(FixedPictureArea.fitScale(source: CGSize(width: 4096, height: 1714), area: area, backingScale: 2)!,
                       3840.0 / 4096.0, accuracy: 1e-9)
        XCTAssertNil(FixedPictureArea.fitScale(source: .zero, area: area, backingScale: 2))
        XCTAssertNil(FixedPictureArea.fitScale(source: CGSize(width: 1920, height: 1080), area: area, backingScale: 0))
    }

    /// The title marker appears only above 100%, rounded to a whole percent: 100.4% rounds to 100 and has none.
    func testTitleMarkerOnlyAboveHundredPercent() {
        XCTAssertNil(FixedPictureArea.titlePercent(fitScale: nil))
        XCTAssertNil(FixedPictureArea.titlePercent(fitScale: 0.5))
        XCTAssertNil(FixedPictureArea.titlePercent(fitScale: 1.0))
        XCTAssertNil(FixedPictureArea.titlePercent(fitScale: 1.004))
        XCTAssertEqual(FixedPictureArea.titlePercent(fitScale: 1.006), 101)
        XCTAssertEqual(FixedPictureArea.titlePercent(fitScale: 1.4167), 142)
        XCTAssertNil(FixedPictureArea.titlePercent(fitScale: .infinity))
    }

    /// A window that has never had a source takes up "Window size for new windows" as it is when its first source
    /// arrives, not as it was when the window opened. From then on it keeps its mode, whatever the setting does, and
    /// unloading its file does not make it new again.
    func testEmptyWindowAdoptsTheSettingAtItsFirstSource() {
        // Opened empty under "Fit when opened"; the setting then changed to "Same as last window".
        var empty = FirstSourceSetting<String>()
        XCTAssertEqual(empty.mode(current: "auto", setting: "last", hasSource: false), "auto",
                       "with no source there is nothing to size; the window's own state stands")
        XCTAssertEqual(empty.mode(current: "auto", setting: "last", hasSource: true), "last",
                       "the pass that sizes the first file uses the setting as it is now")
        XCTAssertEqual(empty.sourceArrived(setting: "last"), "last")
        XCTAssertTrue(empty.hasHadSource)

        // Now showing a file: the setting no longer reaches it.
        XCTAssertEqual(empty.mode(current: "last", setting: "50", hasSource: true), "last")
        XCTAssertNil(empty.sourceArrived(setting: "50"))
        // The file unloaded and another loaded: still not a new window.
        XCTAssertEqual(empty.mode(current: "last", setting: "50", hasSource: false), "last")
        XCTAssertEqual(empty.mode(current: "last", setting: "50", hasSource: true), "last")
        XCTAssertNil(empty.sourceArrived(setting: "50"))

        // The reverse: opened empty under "Same as last window", the setting changed back to "Fit when opened".
        var other = FirstSourceSetting<String>()
        XCTAssertEqual(other.mode(current: "last", setting: "auto", hasSource: true), "auto")
        XCTAssertEqual(other.sourceArrived(setting: "auto"), "auto")
        XCTAssertEqual(other.mode(current: "auto", setting: "last", hasSource: true), "auto")

        // The window adopting "Same as last window" at its first file opens at the remembered area, like a new one.
        let remembered = CGSize(width: 2400, height: 1350)
        let step = FixedPictureArea.open(remembered: remembered, openingContent: CGSize(width: 1280, height: 720),
                                         chrome: 0, minContent: minContent, maxContent: CGSize(width: 3840, height: 2100))
        XCTAssertEqual(step.content, remembered)
        XCTAssertNil(step.remember)
    }
}
