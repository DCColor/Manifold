//
//  LibavReadTracker.swift — what one libav pump has read since its last seek, and how the read ended (docs/BUGS.md, "a file
//  that stops decoding partway"). Holds no libav object, so its rules are tested without a file. One per pump, used only on
//  that pump's queue.
//
//  MEASURED (2026-12-23, the vendored FFmpeg on ProRes and DNxHR MXF and a rerouted `.mov`):
//    • A truncated file ends in AVERROR_EOF, exactly as a whole one does. Only the position tells them apart.
//    • A damaged packet fails in `avcodec_send_packet`, and the next good one decodes. The picture holds for the bad
//      packets and goes on: that is a recovery, so it is logged and never a banner.
//

import Foundation

public struct LibavReadTracker: Sendable {

    public struct Failure: Equatable, Sendable {
        /// For the log: libav's code, and where the read stopped against what the file declares.
        public let detail: String
        /// The last good frame's time, nil when this read gave none.
        public let lastFrame: Double?
    }

    /// Where the file says this stream ends, in seconds from its start; nil when it doesn't say (or libav only guessed from
    /// the bit rate). Without it a clean EOF is never called a failure.
    public var declaredEnd: Double?
    /// The file is known to have its end (`MXFWholeFile`), so a clean EOF after good packets is the end, whatever the times say.
    public var wholeFile = false
    /// One frame, for the tolerance. 0 when unknown, and for sound.
    public var frameDuration: Double

    private var start = 0.0
    private var lastFrame: Double?
    private var lastEnd: Double?
    private var endCode: Int32?
    private var badPackets = 0
    private var badCode: Int32 = 0
    private var recoveriesLogged = 0

    /// A file with bad packets all through it must not write a line for each one.
    static let recoveryLineLimit = 20

    public init(declaredEnd: Double? = nil, frameDuration: Double = 0, wholeFile: Bool = false) {
        self.declaredEnd = declaredEnd
        self.wholeFile = wholeFile
        self.frameDuration = frameDuration
    }

    /// A seek: a new read from `seconds`.
    public mutating func begin(at seconds: Double) {
        start = seconds
        lastFrame = nil; lastEnd = nil; endCode = nil
        badPackets = 0
    }

    /// `avcodec_send_packet` refused a packet. The pump carries on, as it always has.
    public mutating func packetFailed(_ code: Int32) {
        badPackets += 1
        badCode = code
    }

    /// A frame came out. Returns a log line when it follows bad packets: libav recovered.
    public mutating func frame(at seconds: Double, duration: Double) -> String? {
        defer {
            lastFrame = seconds
            lastEnd = seconds + (duration.isFinite && duration > 0 ? duration : frameDuration)
            badPackets = 0
        }
        guard badPackets > 0, recoveriesLogged < Self.recoveryLineLimit else { return nil }
        recoveriesLogged += 1
        let from = lastFrame.map { String(format: "after %.3f s", $0) } ?? String(format: "from %.3f s", start)
        return "\(badPackets) packet\(badPackets == 1 ? "" : "s") could not be decoded \(from) (libav \(badCode)); "
            + String(format: "reading goes on at %.3f s", seconds)
            + (recoveriesLogged == Self.recoveryLineLimit ? " (no more of these lines for this file)" : "")
    }

    /// `av_read_frame` or `avcodec_receive_frame` ended the read. The first code that isn't the end of the file is kept: the
    /// drain that follows a read error ends in EOF, which would hide it.
    public mutating func ended(_ code: Int32) {
        if endCode == nil || endCode == VideoReadEnd.libavEOF { endCode = code }
    }

    /// Asked once the pump has no more frames: nil for a file read to its end.
    public func failure() -> Failure? {
        guard let endCode, !(wholeFile && endCode == VideoReadEnd.libavEOF && badPackets == 0),
              VideoReadEnd(libavCode: endCode, reached: reached, declaredEnd: declaredEnd,
                           frameDuration: frameDuration) == .failed else { return nil }
        return Failure(detail: endDetail(endCode), lastFrame: lastFrame)
    }

    /// For the log only: the read got to the end of the file, but not cleanly (a bad packet or a read error in the last
    /// moments, inside the tolerance). nil after a clean end, and when `failure()` has the answer.
    public func endNote() -> String? {
        guard let endCode, endCode != VideoReadEnd.libavEOF || badPackets > 0, failure() == nil else { return nil }
        return endDetail(endCode)
    }

    private var reached: Double { max(lastEnd ?? start, start) }

    private func endDetail(_ endCode: Int32) -> String {
        var detail = endCode == VideoReadEnd.libavEOF ? "libav end of file" : "libav \(endCode)"
        if let declaredEnd { detail += String(format: " at %.3f s of a declared %.3f s", reached, declaredEnd) }
        if badPackets > 0 { detail += ", after \(badPackets) packet\(badPackets == 1 ? "" : "s") that could not be decoded (libav \(badCode))" }
        return detail
    }
}
