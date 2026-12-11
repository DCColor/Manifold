//
//  FixedPictureArea.swift
//  PictureGeometry
//
//  "SAME AS LAST WINDOW" WINDOW SIZING (Settings ▸ Windows ▸ Window size for new windows). In that mode a window's
//  PICTURE AREA, the box below the title bar and above the chrome, has a fixed size in points, and the picture
//  aspect-fits inside it over black (`.aspectRatio(.fit)` in `ContentView`). The window is sized to the area, not to
//  the picture. The area is remembered across windows and launches (`PictureAreaMemory` in the app).
//
//  `WindowSizer` holds the state and applies the frames. This file is the arithmetic, so `swift test` can check it:
//
//    * A NEW WINDOW opens with its area at the remembered size, whatever the source's shape. With nothing remembered
//      yet, the area is today's "Fit when opened" result for the first file, and that becomes the remembered size.
//    * A FILE CHANGE in an open window leaves the frame alone: a new shape, a nil size between a stream and a file,
//      and an HLS ladder step are all the same event here.
//    * ⌘1–⌘4 and ⌘0 resize the window by `WindowFit.solve`, exactly as in every other mode; the area the window then
//      holds becomes the remembered size (`adopt`).
//
//  ⚠️ THE 320-PT PICTURE FLOOR DOES NOT APPLY INSIDE THE AREA. A 9:16 picture in a 16:9 area is as small as the area
//  makes it. The window's own minimum content size still holds, and so does the screen cap.
//

import CoreGraphics

public enum FixedPictureArea {

    /// What `WindowSizer` does to the window for one event in this mode.
    public struct Step: Equatable, Sendable {
        /// The window's new content size, or nil to leave the frame exactly where it is.
        public let content: CGSize?
        /// The picture area the window holds after the step.
        public let area: CGSize
        /// The area to write to the remembered size, or nil to leave the remembered size alone.
        public let remember: CGSize?
    }

    /// The window's content size for a picture area with chrome below it: the area plus the chrome, padded to the
    /// window's minimum. Past the screen cap the AREA shrinks, on its own shape, so the window stays inside the
    /// visible frame (the same rule `WindowFit.solve` applies to the picture).
    public static func content(area: CGSize, chrome: CGFloat, minContent: CGSize, maxContent: CGSize) -> CGSize {
        let chrome = max(chrome, 0)
        let w = max(area.width, 1), h = max(area.height, 1)
        let scale = min(1, maxContent.width / w, max(maxContent.height - chrome, 1) / h)
        return CGSize(width: max(w * scale, minContent.width).rounded(),
                      height: max(h * scale + chrome, minContent.height).rounded())
    }

    /// The picture area a window of this content size holds: everything above the chrome.
    public static func area(content: CGSize, chrome: CGFloat) -> CGSize {
        CGSize(width: content.width, height: max(content.height - max(chrome, 0), 1))
    }

    /// The picture's size inside the area, aspect-fitted (what `.aspectRatio(.fit)` lays out). No floor.
    public static func fittedPicture(aspect: CGFloat, in area: CGSize) -> CGSize {
        let aspect = max(aspect, 0.01)
        let w = min(area.width, area.height * aspect)
        return CGSize(width: w, height: w / aspect)
    }

    /// A new window's first source. `openingContent` is what the window would open at under "Fit when opened"
    /// (`WindowSizer.sizeToSource`'s solve, at the same chrome); it is used only when nothing is remembered yet, and
    /// its area then becomes the remembered size.
    public static func open(remembered: CGSize?, openingContent: CGSize, chrome: CGFloat,
                            minContent: CGSize, maxContent: CGSize) -> Step {
        let wanted = valid(remembered) ?? area(content: openingContent, chrome: chrome)
        let content = content(area: wanted, chrome: chrome, minContent: minContent, maxContent: maxContent)
        // The remembered size is written only when there was none: a window opened on a smaller screen holds a
        // smaller area, and that is the screen's doing, not a size the user chose.
        return Step(content: content, area: area(content: content, chrome: chrome),
                    remember: valid(remembered) == nil ? wanted : nil)
    }

    /// A new source in an open window (a file, a stream's first frame, a ladder step, the nil between two sources).
    /// The frame does not change.
    public static func sourceChanged(area: CGSize) -> Step {
        Step(content: nil, area: area, remember: nil)
    }

    /// The window was resized by something that chose a size (a raster preset, Fit to Screen, an edge drag, zoom):
    /// the area it now holds is the window's, and the remembered size.
    public static func adopt(content: CGSize, chrome: CGFloat) -> Step {
        let a = area(content: content, chrome: chrome)
        return Step(content: nil, area: a, remember: a)
    }

    /// The chrome below the picture changed (the scopes tray opened, closed or was dragged; the control bar docked or
    /// undocked). The window changes by the chrome only: the area keeps its size and the remembered size is not
    /// touched. Past the screen cap the window shows a smaller area on the same shape, but the step's `area` stays the
    /// one asked for, so closing the tray again gives the window back its whole area.
    public static func chromeChanged(area: CGSize, chrome: CGFloat, minContent: CGSize, maxContent: CGSize) -> Step {
        Step(content: content(area: area, chrome: chrome, minContent: minContent, maxContent: maxContent),
             area: area, remember: nil)
    }

    /// The scope divider's ceiling: the tallest total chrome the window can grow to hold under this area before the
    /// screen cap would start taking it out of the area. Measured against the AREA's height, not width ÷ aspect: a
    /// letterboxed picture is shorter than its area, and that overstates the room and lets the tray shrink the area.
    public static func maxChrome(area: CGSize, maxContentHeight: CGFloat) -> CGFloat {
        max(maxContentHeight - area.height, 0)
    }

    /// THE FIT SCALE, by the app's own 100% definition: device pixels drawn per source pixel, so 1.0 is "100%" and a
    /// UHD picture filling a 1920-pt-wide area on a Retina screen is exactly that. `source` is the source's DISPLAY
    /// size in pixels (`FrameEngine.displaySize`), `area` the window's picture area in points, `backingScale` the
    /// window's. nil for a size with nothing to scale. The raster readout and the title marker both read this.
    public static func fitScale(source: CGSize, area: CGSize, backingScale: CGFloat) -> CGFloat? {
        guard source.width > 0, source.height > 0, valid(area) != nil, backingScale > 0 else { return nil }
        return fittedPicture(aspect: source.width / source.height, in: area).width * backingScale / source.width
    }

    /// The title marker's percentage: the fit scale rounded to a whole percent, or nil at 100% and below.
    public static func titlePercent(fitScale: CGFloat?) -> Int? {
        guard let fitScale, fitScale.isFinite else { return nil }
        let percent = Int((fitScale * 100).rounded())
        return percent > 100 ? percent : nil
    }

    /// A remembered size worth using: finite and positive.
    public static func valid(_ size: CGSize?) -> CGSize? {
        guard let size, size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1 else { return nil }
        return size
    }
}

/// A WINDOW THAT HAS NEVER HAD A SOURCE TAKES UP THE CURRENT "Window size for new windows" SETTING WHEN ITS FIRST ONE
/// ARRIVES. An empty window is a new window in every way that matters to sizing: nothing has been sized yet, so a
/// setting changed in Settings after it opened should hold for it. From the first source on, the window keeps the mode
/// it then took, as every window that already shows a file does (Settings does not reach those).
///
/// Generic so `swift test` can drive it; the app's `WindowChrome` holds one over `RasterSize`.
public struct FirstSourceSetting<Mode: Equatable>: Equatable {
    /// The window has shown a source (a file, or a live stream's first frame) at some point in its life.
    public private(set) var hasHadSource = false

    public init() {}

    /// The mode sizing uses now. `current` is the window's own state; `setting` is what Settings holds now. While the
    /// window is getting its FIRST source (`hasSource` true, never had one before), the setting; otherwise its own.
    public func mode(current: Mode, setting: Mode, hasSource: Bool) -> Mode {
        hasSource && !hasHadSource ? setting : current
    }

    /// The first source arrived: returns the setting for the window to adopt. nil on every later source.
    public mutating func sourceArrived(setting: Mode) -> Mode? {
        guard !hasHadSource else { return nil }
        hasHadSource = true
        return setting
    }
}
