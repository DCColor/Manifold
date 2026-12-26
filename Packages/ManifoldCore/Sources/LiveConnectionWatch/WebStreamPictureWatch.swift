//
//  WebStreamPictureWatch.swift
//  Manifold — why a web stream (WHEP) that is connected shows no moving picture (docs/HEVC_WHEP_PLAN.md §4, Stage 4).
//
//  Four different silences, which need different words:
//    * nothing has arrived since the connection came up;
//    * video is arriving, but none of it can be shown until the sender's next keyframe, at the start;
//    * the same, after a loss mid-stream. VideoToolbox refuses every HEVC picture whose reference is missing;
//    * video was playing and has stopped arriving: the sender has gone.
//
//  Only the last ends the session. Until Stage 4 no new picture for 15 seconds ended it, even while video kept arriving
//  behind a missing keyframe, and called that the sender having stopped.
//
//  No imports, so `swift test` reaches it.
//

public struct WebStreamPictureWatch: Equatable, Sendable {

    public enum State: Equatable, Sendable {
        case fine
        case noVideoYet
        case waitingForFirstPicture
        case waitingForNextPicture
        case stopped

        /// The banner, while this lasts. nil for `.fine`.
        public var message: String? {
            switch self {
            case .fine:
                return nil
            case .noVideoYet:   // SRT's sentence (`SRTClient.tick`)
                return "Connected, but no video is arriving from the sender."
            case .waitingForFirstPicture:   // SRT's sentence, then the advice
                return "Connected, but waiting for the sender’s first full picture. If this takes long every time, set the sender’s keyframe interval to 1 second."
            case .waitingForNextPicture:
                return "Part of the stream was lost. The picture will continue at the sender’s next keyframe. For shorter pauses, set the sender’s keyframe interval to 1 second."
            case .stopped:
                return "The stream stopped sending video (the broadcaster may have ended it). Connect again when the broadcast is back."
            }
        }
    }

    /// Video arriving, no new picture. Longer than two keyframe intervals of a sender at the common 1 or 2 seconds, so it is
    /// not raised for a wait that is about to end.
    public static let keyframeGrace: Double = 5
    /// From one raising of `.waitingForNextPicture` to the next. A link that keeps losing pictures says so once a minute, not at
    /// every hold; one that is still held when the minute is up says so then.
    public static let nextPictureRepeat: Double = 60
    /// Nothing arriving at all since the connection came up: SRT's first-picture grace.
    public static let noVideoGrace: Double = 12
    /// Nothing arriving, after pictures had been.
    public static let stoppedGrace: Double = 15

    private var pictures = 0
    private var arrivals = 0
    /// When the current wait for a picture began: the connection, or the last new picture.
    private var pictureSince: Double?
    private var arrivalSince: Double?
    /// When `.waitingForNextPicture` was last raised, and whether it still is.
    private var nextPictureRaised: Double?
    private var nextPictureShowing = false

    public init() {}

    /// Once a second from when the connection is up. `arrivals` counts frames of video received, `pictures` those decoded.
    public mutating func observe(arrivals newArrivals: Int, pictures newPictures: Int, now: Double) -> State {
        let state = reading(arrivals: newArrivals, pictures: newPictures, now: now)
        guard state == .waitingForNextPicture else {
            nextPictureShowing = false
            return state
        }
        if !nextPictureShowing {
            if let nextPictureRaised, now - nextPictureRaised < Self.nextPictureRepeat { return .fine }
            nextPictureRaised = now
            nextPictureShowing = true
        }
        return state
    }

    private mutating func reading(arrivals newArrivals: Int, pictures newPictures: Int, now: Double) -> State {
        let arrived = newArrivals > arrivals
        if arrived || arrivalSince == nil { arrivalSince = now }
        arrivals = newArrivals
        if newPictures > pictures || pictureSince == nil { pictureSince = now }
        pictures = newPictures
        guard let pictureSince, let arrivalSince else { return .fine }

        let quiet = now - arrivalSince
        if pictures > 0, quiet >= Self.stoppedGrace { return .stopped }
        // No picture yet and nothing arriving, whether or not a little arrived first.
        if pictures == 0, quiet >= Self.noVideoGrace { return .noVideoYet }
        if arrivals == 0 { return .fine }
        // A sender that has just gone quiet is not waiting for a keyframe: `.stopped` will say so if it stays quiet.
        guard now - pictureSince >= Self.keyframeGrace, quiet < Self.keyframeGrace else { return .fine }
        return pictures == 0 ? .waitingForFirstPicture : .waitingForNextPicture
    }
}
