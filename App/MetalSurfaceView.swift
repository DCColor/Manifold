import SwiftUI
import QuartzCore
import AppKit

/// Hosts a MetalVideoRenderer's CAMetalLayer. Temporary M1 test surface.
struct MetalSurfaceView: NSViewRepresentable {
    let renderer: MetalVideoRenderer

    func makeNSView(context: Context) -> MetalHostView {
        let view = MetalHostView()
        view.wantsLayer = true
        view.metalLayer = renderer.metalLayer
        view.renderer = renderer
        renderer.hostView = view
        view.layer = renderer.metalLayer
        renderer.metalLayer.frame = view.bounds
        return view
    }

    func updateNSView(_ nsView: MetalHostView, context: Context) {
        #if DEBUG
        ScopePerf.count("update.MetalSurfaceView")
        #endif
        nsView.renderer = renderer
        renderer.hostView = nsView
        renderer.metalLayer.frame = nsView.bounds
    }
}

final class MetalHostView: NSView {
    var metalLayer: CAMetalLayer?

    /// The renderer whose drawable this view's size governs. Weak: the view is owned by the view
    /// tree and the renderer by the deck, and neither outlives the window — a strong reference here
    /// would close a cycle through `renderer.metalLayer === self.layer`.
    weak var renderer: MetalVideoRenderer?

    /// KEYBOARD FOCUS (Robbie, 2026-11-15). The player view takes first responder, so that when Share Frame…'s sheet closes
    /// focus comes back here (`FrameSharer.returnFocus`) and not to the window's first control, the Open button, which then
    /// drew a focus ring. A click on the picture takes it too, as clicking an empty area of a document does. Shortcuts are
    /// unaffected: they are dispatched by `ShortcutCenter`'s event monitor before any responder sees the key, and this view
    /// is not a text field. It is not a Tab stop and draws no ring.
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { false }
    override var focusRingType: NSFocusRingType { get { .none } set {} }

    // Accessibility only: the picture is one image element named "Picture", not an unnamed view (it takes focus). The one
    // element for the picture area: the sample-buffer surface under it and a still's image view over it stay out of the tree.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { "Picture" }

    /// Colour S1: the Reference plan depends on which DISPLAY this window is on, so the renderer is
    /// told when the view arrives in a window (it then learns the screen) and re-plans if it is in
    /// Reference. Later screen moves arrive as `NSWindow.didChangeScreenNotification`.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        renderer?.hostView = self
        renderer?.hostViewDidMoveToWindow()
    }

    override func layout() {
        super.layout()
        // Keep the metal layer filling the view; account for backing scale.
        guard let metalLayer else { return }
        metalLayer.frame = bounds
        let scale = window?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale

        // ⚠️ THE VIEW'S SIZE IS WHAT SIZES THE DRAWABLE, AND THIS IS THE ONLY PLACE IT IS REPORTED.
        //
        // `metalLayer.autoResizeDrawable` is FALSE (see MetalVideoRenderer's init), so nothing else
        // derives the drawable from these bounds — if this call is lost the picture keeps rendering
        // at whatever raster it last had and Core Animation scales it, which looks like "the video
        // went slightly soft" and nothing else.
        //
        // NOT written to the layer here. `setLayoutSize` parks the value and the RENDER THREAD
        // installs it, because `drawableSize` is a CAMetalLayer property and the render thread is
        // inside `nextDrawable()` on that same layer. This is main; it hands over and touches
        // nothing. (`frame` and `contentsScale` above are ordinary layer-tree geometry that AppKit
        // owns and Core Animation serialises; `drawableSize` is neither.)
        renderer?.setLayoutSize(points: bounds.size, scale: scale)
    }
}
