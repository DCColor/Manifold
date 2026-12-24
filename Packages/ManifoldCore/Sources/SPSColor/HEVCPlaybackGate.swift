//
//  HEVCPlaybackGate.swift
//  SPSColor
//
//  Whether Manifold plays an HEVC stream received over WHEP, decided from its SPS
//  (docs/HEVC_WHEP_PLAN.md §3 F3, §4 Stage 1c). Never from the SDP: a server's `profile-id` was seen
//  to say Main for a Main 10 stream (F2). Not called by the app yet; Stage 3 wires it.
//

/// Play, or refuse with a reason.
public enum HEVCPlaybackGate: Equatable, Sendable {
    case play
    case refuse(Refusal)

    public enum Refusal: Equatable, Sendable {
        /// The SPS ended, or was out of range, before the fields this needs. It cannot be shown to be
        /// playable, so it is not played.
        case unreadableSPS
        /// More than `SPSFormat.maximumBitDepth` bits on either plane: the SRT gate's rule.
        case bitDepth(luma: Int, chroma: Int)
        /// `sps_max_num_reorder_pics` > 0: pictures arrive in a different order than they are shown in,
        /// and RTP carries only the time to show each one. WHEP's path shows them in arrival order, so
        /// this would play wrong. Refused until a reordering sender has been measured (Stage 5).
        case reordering(pictures: Int)

        /// For the log and the banner. Wording approved by Robbie, 2026-12-23.
        public var message: String {
            switch self {
            case .unreadableSPS:
                return "That stream's HEVC format can't be read. Restart the stream in the encoder, then connect again."
            case let .bitDepth(luma, chroma):
                let depth = luma == chroma ? "\(luma)-bit" : "\(luma)/\(chroma)-bit"
                return "That stream is \(depth) HEVC — Manifold plays up to \(SPSFormat.maximumBitDepth)-bit. "
                    + "Set the sender to \(SPSFormat.maximumBitDepth)-bit or less, then connect again."
            case .reordering:
                return "That stream uses B-frames — Manifold can't play HEVC with B-frames over WHEP. "
                    + "Turn off B-frames in the encoder, then connect again."
            }
        }
    }

    /// Takes what `HEVCSPSColor.format(nal:)` and `.ordering(nal:)` returned for the same SPS, nil included.
    /// Bit depth is judged first: it is what the encoder settings must change whatever the frame order.
    public static func judge(format: HEVCSPSFormat?, ordering: HEVCSPSOrdering?) -> HEVCPlaybackGate {
        guard let format else { return .refuse(.unreadableSPS) }
        switch format.neutral.verdict {
        case .refuseBitDepth:
            return .refuse(.bitDepth(luma: format.bitDepthLuma, chroma: format.bitDepthChroma))
        case .accept:
            break
        }
        guard let ordering else { return .refuse(.unreadableSPS) }
        guard ordering.maxNumReorderPics == 0 else {
            return .refuse(.reordering(pictures: ordering.maxNumReorderPics))
        }
        return .play
    }
}
