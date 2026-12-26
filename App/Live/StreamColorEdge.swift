//
//  StreamColorEdge.swift
//  Manifold
//
//  One change of a stream's color, carried by the frames it applies to (docs/BUGS.md, "WHEP and HLS draw their first frames before…").
//
//  Every live source knows a frame's color when it decodes the frame, and the renderer's color can only be set on the main thread. The
//  source makes one of these at each change and passes the same object with every frame until the next
//  (`MetalVideoRenderer.enqueue(_:color:)`). The renderer runs `apply` on main as the change's first frame nears the head of its queue,
//  holds that frame until it has run, and installs the result in the tick that draws the frame (`FrameColorGate`). The window, the
//  scopes and the SDI tag then change with the picture, whatever the clock does. Nothing here is a time.
//

import Foundation

final class StreamColorEdge {
    /// Larger than every earlier change's, across all sources.
    let id: UInt64
    /// MAIN. States the color, through `setSourceColorSpace`. Does nothing if its stream has gone.
    let apply: () -> Void

    init(apply: @escaping () -> Void) {
        Self.lock.lock()
        Self.last += 1
        id = Self.last
        Self.lock.unlock()
        self.apply = apply
    }

    private static let lock = NSLock()
    private static var last: UInt64 = 0
}
