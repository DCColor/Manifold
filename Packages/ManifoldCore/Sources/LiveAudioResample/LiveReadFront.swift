//
//  LiveReadFront.swift
//  LiveAudioResample
//
//  How far SDI has read into the sound (`AudioTapBuffer.read`), so a caller can tell how long a missing packet can be waited
//  for. Here rather than in the tap so `swift test` reaches it.
//

public struct LiveReadFront: Sendable {
    /// The card reads in steps, and reads again what it has just scheduled (a rewrite), so what counts is the furthest ahead of
    /// the clock it has read: the largest `end − host` of this span and the one before. A jump back is followed within two.
    public static let span = 0.125
    private var lead = -Double.infinity, previousLead = -Double.infinity
    private var spanStart = -Double.infinity
    private var lastRead = -Double.infinity

    public init() {}

    /// A read up to source time `end`, now.
    public mutating func note(end: Double, host: Double) {
        if host - spanStart >= Self.span {
            previousLead = host - spanStart < 2 * Self.span ? lead : -.infinity
            lead = -.infinity
            spanStart = host
        }
        lead = max(lead, end - host)
        lastRead = host
    }

    /// Until reading at normal speed gets to `written`, the end of what is there. nil when nothing is reading.
    public func seconds(until written: Double, host: Double) -> Double? {
        guard host - lastRead < 2 * Self.span else { return nil }
        return written - (max(lead, previousLead) + host)
    }
}
