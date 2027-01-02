//
//  DataChannelBridge.h
//  Manifold
//
//  Swift-visible seam onto libdatachannel (the WebRTC transport for WHEP).
//
//  Same discipline as DeckLinkBridge.h and NDIBridge.h: this header is PURE
//  Objective-C/C and pulls in NO libdatachannel headers, so `rtc/rtc.h` never
//  reaches Swift or the bridging header's module scan. The .m file owns all of it.
//
//  STEP 1 OF 4 (WHEP): a link smoke test, proving the static library was present,
//  initialized and callable beside the DeckLink C++. It was removed in test-hook
//  batch B (docs/TEST_HOOK_AUDIT.md §11): the session path below now proves the same
//  thing on every WHEP connect.
//
//  STEP 2 OF 4 (WHEP): the HANDSHAKE — `ManifoldWHEPSession`, below. A recvonly
//  PeerConnection, a non-trickle SDP offer, a remote answer, and ICE/DTLS coming up.
//  Still no RTP depacketization and no decode: step 2 succeeds when the transport
//  connects. Signalling (the HTTP POST) is NOT here — it lives in Swift/URLSession.
//
//  STEP 3a OF 4 (WHEP): RECEIVE + DEPACKETIZE. libdatachannel does not depacketize
//  inbound media — it hands us raw RTP on the recvonly track — so the session now
//  attaches a message callback to the video track and drives an RFC 6184 H.264
//  depacketizer (H264Depacketizer.h, pure C, no libdatachannel in it). Output is
//  NAL units grouped into access units; nothing is decoded and nothing is drawn.
//  The checkpoint is the 1 Hz `[WHEP-RTP]` line: correctly typed NAL counts.
//
//  STEP 3b OF 4 (WHEP): DECODE. Completed access units are handed OFF the network
//  thread onto `decodeQueue` and delivered to `onVideoAccessUnit`. The decoder
//  itself is Swift (WHEPVideoDecoder) — this file only owns the handoff, because
//  "never block libdatachannel's thread" is a property of this seam, not of the
//  decoder. Still nothing on screen: that is step 4.
//

#import <Foundation/Foundation.h>

#import "HEVCAccessUnitBuilder.h"   // ManifoldHEVCHDR10SEI (pure C, no libdatachannel)

NS_ASSUME_NONNULL_BEGIN

/// Turns this file's per-second lines on (`[WHEP-RTP] +Ns`, `[WHEP-AUDIO] rtp`, the per-SR
/// `[WHEP-SR] a#… v#…`). Off by default; the app sets it once at launch from
/// MANIFOLD_LIVE_VERBOSE=1 (LiveDiagnostics, test-hook batch B). Events always log.
void ManifoldWebRTCSetLiveVerbose(BOOL verbose);

#pragma mark - WHEP session (step 2: the handshake)

/// PeerConnection state. Values mirror libdatachannel's `rtcState` one-for-one, so the
/// mapping is a cast — but Swift never sees an `rtc*` type.
typedef NS_ENUM(int32_t, ManifoldWHEPConnectionState) {
    ManifoldWHEPConnectionStateNew          = 0,
    ManifoldWHEPConnectionStateConnecting   = 1,
    ManifoldWHEPConnectionStateConnected    = 2,  ///< DTLS is up. Step 2's success condition.
    ManifoldWHEPConnectionStateDisconnected = 3,
    ManifoldWHEPConnectionStateFailed       = 4,
    ManifoldWHEPConnectionStateClosed       = 5,
};

/// ICE transport state. Values mirror libdatachannel's `rtcIceState` one-for-one.
typedef NS_ENUM(int32_t, ManifoldWHEPIceState) {
    ManifoldWHEPIceStateNew          = 0,
    ManifoldWHEPIceStateChecking     = 1,
    ManifoldWHEPIceStateConnected    = 2,
    ManifoldWHEPIceStateCompleted    = 3,
    ManifoldWHEPIceStateFailed       = 4,
    ManifoldWHEPIceStateDisconnected = 5,
    ManifoldWHEPIceStateClosed       = 6,
};

/// One RTCP Sender Report (RFC 3550 §6.4.1) for this session's audio or video SSRC, with the raw RTP
/// timestamps the receivers rebase to zero — T_a0 (the first audio packet handed to the sink) and
/// T_v0 (the first access unit handed off) — once each has been seen. `ntp` is the 32.32 wire value.
typedef struct {
    BOOL     isAudio;
    uint64_t ntp;
    uint32_t rtp;
    BOOL     haveAudioOrigin;
    uint32_t audioOrigin;
    BOOL     haveVideoOrigin;
    uint32_t videoOrigin;
} ManifoldWHEPSenderReport;

/// The codec the server is sending, decided from the first video RTP packet's payload type.
typedef NS_ENUM(int32_t, ManifoldWHEPVideoCodec) {
    ManifoldWHEPVideoCodecUndecided = 0,   ///< No video packet of either codec has arrived yet.
    ManifoldWHEPVideoCodecH264      = 1,
    ManifoldWHEPVideoCodecHEVC      = 2,
};

/// One payload type the server may send video on: its codec, and what the server agreed to for it.
/// `WHEPVideoAnswer` reads these from the raw answer.
@interface ManifoldWHEPVideoFormat : NSObject
@property (nonatomic, readonly) uint8_t payloadType;
@property (nonatomic, readonly) ManifoldWHEPVideoCodec codec;
/// The server resends lost packets when asked (`a=rtcp-fb:<pt> nack`).
@property (nonatomic, readonly) BOOL acceptsNack;
/// HEVC's `sprop-max-don-diff`; 0 for none.
@property (nonatomic, readonly) NSUInteger maxDONDiff;
- (instancetype)initWithPayloadType:(uint8_t)payloadType
                              codec:(ManifoldWHEPVideoCodec)codec
                        acceptsNack:(BOOL)acceptsNack
                         maxDONDiff:(NSUInteger)maxDONDiff NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// One complete HEVC access unit, copied out of the depacketizer. The H.264 callback's fields, and the
/// ones HEVC adds (HEVCAccessUnitBuilder.h describes each).
@interface ManifoldWHEPHEVCAccessUnit : NSObject
/// Length-prefixed (4-byte big-endian) NAL units, without the parameter sets.
@property (nonatomic, readonly) NSData *data;
@property (nonatomic, readonly, nullable) NSData *vps;
@property (nonatomic, readonly, nullable) NSData *sps;
/// Every PPS the stream holds, in id order. Empty until one has arrived.
@property (nonatomic, readonly) NSArray<NSData *> *ppsList;
@property (nonatomic, readonly) BOOL parameterSetsChanged;
/// Any random-access picture (16–23), not only an IDR.
@property (nonatomic, readonly) BOOL keyframe;
@property (nonatomic, readonly) uint8_t randomAccessType;
@property (nonatomic, readonly) BOOL rasl;
@property (nonatomic, readonly) uint32_t rtpTimestamp;
/// The stream's latest HDR10 SEI. All zero (`hasMDCV`, `hasCLL` false) when none has been read.
@property (nonatomic, readonly) ManifoldHEVCHDR10SEI hdr10SEI;
@end

/// One WHEP playback session's WebRTC half: a receive-only PeerConnection that produces an
/// offer and consumes an answer. It does NO networking of its own beyond ICE/DTLS — the
/// SDP exchange is plain HTTP and belongs to the caller (see WHEPClient.swift).
///
/// This is a spec-compliant WHEP *receiver*, not a client for any particular server: the
/// offer it builds is standard recvonly SDP per draft-ietf-wish-whep.
///
/// THREADING. libdatachannel raises callbacks on its own internal Processor threads. This
/// class absorbs that: every block it vends is invoked on the MAIN queue, already marshaled.
/// In exchange, the caller must drive it from the main queue too — in particular `close`,
/// which must never run on a libdatachannel callback thread (tearing a PeerConnection down
/// from inside its own callback deadlocks against the Processor it is draining).
@interface ManifoldWHEPSession : NSObject

/// Creates the PeerConnection and immediately adds the recvonly video + audio m-sections,
/// so the "transceivers before the offer" ordering is structural rather than a convention
/// a future caller could get wrong.
///
/// @param stunServer A STUN URL (e.g. `stun:stun.example.org:19302`), or nil for none.
///                   nil is a legitimate configuration, not a degraded one: a WHEP server
///                   returns its own candidates in the answer, and on many networks host
///                   candidates plus those are sufficient. Try nil first; add a STUN server
///                   if ICE fails to find a working pair.
///
/// The offer is H.265 and H.264 video, and whichever the server sends is taken, and Opus audio.
+ (nullable instancetype)sessionWithStunServer:(nullable NSString *)stunServer
                                         error:(NSString *_Nullable *_Nullable)outError;

/// Fires on the MAIN queue for every PeerConnection state transition.
@property (nonatomic, copy, nullable) void (^onConnectionState)(ManifoldWHEPConnectionState state,
                                                                NSString *name);

/// Fires on the MAIN queue for every ICE transport state transition.
@property (nonatomic, copy, nullable) void (^onIceState)(ManifoldWHEPIceState state, NSString *name);

/// Generates the offer and gathers ICE candidates NON-TRICKLE: `completion` is not called
/// until gathering reaches complete, so the SDP it hands back already carries every
/// `a=candidate` line and is ready to POST as-is. Reading the description any earlier
/// yields a candidate-less offer that negotiates and then never connects.
///
/// `completion` runs on the MAIN queue, exactly once — with an SDP, or with an error if
/// gathering fails or `timeout` elapses first. Call once per session.
- (void)generateRecvOnlyOfferWithTimeout:(NSTimeInterval)timeout
                              completion:(void (^)(NSString *_Nullable offerSDP,
                                                   NSString *_Nullable error))completion;

/// Applies the WHEP server's SDP answer, which starts ICE connectivity checks and then DTLS.
/// Progress arrives via `onIceState` / `onConnectionState`.
///
/// @param videoFormats What the answer says about video, first the answer's own payload types in its order.
- (BOOL)setRemoteAnswer:(NSString *)answerSDP
           videoFormats:(NSArray<ManifoldWHEPVideoFormat *> *)videoFormats
                  error:(NSString *_Nullable *_Nullable)outError;

/// The nominated ICE candidate pair, once connected — the "which path did it pick" line that
/// webrtc-internals shows. nil before connection.
- (nullable NSString *)selectedCandidatePair;

#pragma mark - Inbound video (step 3a: RTP → NAL units)

/// The serial queue every access unit is delivered on, and the ONLY queue the decoder may
/// be touched from. Exposed so teardown can be ordered behind the work already queued:
/// `session.decodeQueue.async { decoder.invalidate() }` runs after the last in-flight frame,
/// which tearing the decoder down from main would not.
///
/// Created with an autorelease pool (a CMSampleBuffer per frame) at user-initiated QoS.
@property (nonatomic, readonly) dispatch_queue_t decodeQueue;

/// Fires on `decodeQueue`, once per complete access unit, in arrival order.
///
/// `avcc` is one frame's VCL NALs, each prefixed with its 4-byte big-endian length — the
/// layout CMBlockBuffer/VTDecompressionSession want. Parameter sets are NOT in it: `sps`
/// and `pps` carry the latest ones separately, which is what
/// CMVideoFormatDescriptionCreateFromH264ParameterSets requires. They are supplied with
/// EVERY access unit so a decoder attached mid-stream is never left without them;
/// `parameterSetsChanged` is YES only when the bytes actually differ from the previous
/// pair, so it can drive rebuild-on-change directly.
///
/// SET THIS BEFORE -setRemoteAnswer:. The property is atomic (unlike the others here)
/// because it is read from libdatachannel's network thread.
@property (copy, nullable) void (^onVideoAccessUnit)(NSData *avcc,
                                                     NSData *_Nullable sps,
                                                     NSData *_Nullable pps,
                                                     BOOL parameterSetsChanged,
                                                     BOOL keyframe,
                                                     uint32_t rtpTimestamp);

/// `onVideoAccessUnit` for an HEVC stream: same queue, same order, same rules. Only one of the two ever
/// fires in a session. SET THIS BEFORE -setRemoteAnswer:, for the same reason. Atomic, likewise.
@property (copy, nullable) void (^onHEVCAccessUnit)(ManifoldWHEPHEVCAccessUnit *accessUnit);

/// Nanoseconds left before the frame with this RTP timestamp must be handed over to be on screen on time; zero or less
/// if it is due, or if its due time is not known. How long packets behind a missing one wait for its repair
/// (docs/HEVC_WHEP_PLAN.md, Stage 3b); unset, they never wait. Asked only while a packet is missing, on the network
/// thread or the session's timer queue with a lock held: it must not block, or call the session. Atomic.
/// SET THIS BEFORE -setRemoteAnswer:.
@property (copy, nullable) int64_t (^timeLeftForFrame)(uint32_t rtpTimestamp);

/// Fires once on the MAIN queue, when the first video packet decides the codec.
@property (nonatomic, copy, nullable) void (^onVideoCodec)(ManifoldWHEPVideoCodec codec);

/// Fires on the MAIN queue when the server starts sending the other codec, `codec`. The session does not follow it:
/// nothing more is decoded, so the caller should close it.
@property (nonatomic, copy, nullable) void (^onVideoCodecChange)(ManifoldWHEPVideoCodec codec);

#pragma mark - Inbound audio (RTP → Opus packets)

/// Whether the answer agreed to resend lost audio packets (`WHEPAudioAnswer`). SET THIS BEFORE -setRemoteAnswer:.
@property (nonatomic) BOOL audioAcceptsNack;

/// Fires once per Opus packet, in SEQUENCE order: packets behind a missing one wait for it, until the sound before it has nearly
/// run out (`timeLeftForAudio`).
///
/// `opus` is ONE Opus packet — the RTP payload with the header stripped and nothing else done to
/// it. RFC 7587 puts exactly one Opus packet in each RTP payload with no fragmentation and no
/// payload descriptor, so unlike H.264 there is no reassembly stage: strip the header and the
/// remainder IS the codec packet. `rtpTimestamp` is the raw 32-bit RTP timestamp at the Opus
/// clock rate (48 kHz), still wrapped — the receiver unwraps it.
///
/// `lostBefore`: packets given up just before this one; the consumer hides them. `heldBack`: this one arrived earlier and waited
/// behind a missing packet, so what it finds in the sound queue says nothing about the network.
///
/// ⚠️ THE CALLBACK RUNS ON THE NETWORK THREAD OR A TIMER QUEUE, WITH A LOCK HELD, and must not block or call the session: the
/// Processor is serialized per PeerConnection, so time spent here delays every subsequent callback on this connection,
/// VIDEO INCLUDED. Copy what you need and get off.
///
/// SET THIS BEFORE -setRemoteAnswer:. Atomic, for the same reason `onVideoAccessUnit` is.
@property (copy, nullable) void (^onAudioPacket)(NSData *opus,
                                                 uint32_t rtpTimestamp,
                                                 NSUInteger lostBefore,
                                                 BOOL heldBack);

/// `timeLeftForFrame`'s counterpart for the sound: nanoseconds until whoever plays it first (the computer or SDI) needs the
/// packet after the last one delivered. Zero or less ends the wait. Asked only while a packet is missing, with a lock held: it
/// must not block, or call the session. Atomic.
@property (copy, nullable) int64_t (^timeLeftForAudio)(void);

/// Fires on EVERY RTCP Sender Report for this session's audio or video SSRC (selected by SSRC, not
/// by position in the compound packet), with the stream's NTP/RTP pair and the two rebase origins
/// seen so far. Step 4e-2 fits the audio↔video line from these (docs/AUDIO_RESAMPLER_DESIGN.md
/// §2.6); the first pair also opens the first audio anchor's gate (§2.7).
///
/// ⚠️ NETWORK THREAD — the audio track's or the video track's, which are different threads — like
/// `onAudioPacket`; must not block. An SR that arrives before a block is set is not replayed: the
/// next one, a second later, carries the same information.
@property (copy, nullable) void (^onSenderReport)(ManifoldWHEPSenderReport report);

/// Fires about once a second per track with that second's least-delayed RTP packet: the one that came earliest for its
/// timestamp. `hostNs` is a steady clock, the same for both tracks. The SR line checks the reports against it, and uses it
/// when they do not describe the session's timestamps (`ArrivalLine`). NETWORK THREAD, like `onSenderReport`.
@property (copy, nullable) void (^onEarliestPacket)(BOOL isAudio, uint32_t rtp, uint64_t hostNs);

/// Whether the negotiated answer actually accepted the audio m-section — i.e. whether audio can
/// be expected at all on this connection. NO means the server declined it (port 0, or the section
/// absent), and a receiver should say "this stream carries no audio" rather than wait forever.
/// Valid only after -setRemoteAnswer: returns YES.
@property (nonatomic, readonly) BOOL audioNegotiated;

/// What became of the packets that went missing. `missing` = `inTime` + `givenUp` + those still being waited for.
typedef struct {
    uint64_t gaps, missing;
    uint64_t inTime;      ///< Came while their place was open, resent or only out of order, and were played.
    uint64_t givenUp;     ///< Still missing when they had to play. Hidden by `WHEPAudioReceiver`.
    uint64_t tooLate;     ///< Arrived after that, or twice. Dropped.
    uint64_t asked;       ///< Sequence numbers requested, repeats included.
    uint64_t malformed;
    uint64_t waitUsMax;   ///< The longest wait that got its packet.
} ManifoldWHEPAudioLoss;

@property (nonatomic, readonly) ManifoldWHEPAudioLoss audioLoss;

/// Human-readable audio counters — packets, bytes, loss, and whether any arrived at all.
/// nil if the audio track was never negotiated.
- (nullable NSString *)audioStatsSummary;

/// One cumulative, human-readable line of depacketizer counters — the same numbers the
/// session logs each second under `[WHEP-RTP]`, totalled since the answer was applied.
/// Intended for the teardown summary. nil if no video has been received.
- (nullable NSString *)rtpStatsSummary;

/// The measured round trip to the media server, and where the figure came from, on one line.
///
/// Separate from `rtpStatsSummary` because it is the number a reader needs FIRST: a 37 ms
/// recovery next to a router and a 229 ms recovery on a loaded transatlantic link are not
/// evidence about different code, and without the round trip there is nothing in the export that
/// says so. nil when no WHEP session is up.
- (nullable NSString *)roundTripSummary;

/// The controlled comparison — recovery rate for losses we asked about versus losses we
/// deliberately did not. The only figure in the app that speaks to whether NACK achieves
/// anything, rather than to what arrived. nil when no WHEP session is up, or with no control group, which is every
/// launch without MANIFOLD_WHEP_NACK_CONTROL_PER_MILLE.
- (nullable NSString *)nackBenefitSummary;

/// Arrival-latency histograms for asked vs never-asked losses, taken before any attribution floor
/// is applied. The pair is what shows whether retransmission is happening and at what latency.
- (nullable NSString *)arrivalLatencySummary;

/// How many of the frames we SKIPPED as incomplete were reference pictures, and how many were
/// disposable — plus the same split over every frame the session emitted.
///
/// ⚠️ MEASUREMENT ONLY. NO BEHAVIOUR ANYWHERE DEPENDS ON IT, AND THE QUESTION IT SETTLED IS
/// CLOSED — docs/WHEP_LOADED_NETWORK_FINDINGS.md §13. Skipping an incomplete frame leaves a hole
/// in the reference chain, and later pictures that reference it decode to plausible-but-wrong
/// output — visible tearing, with NO decode error, because nothing fails. Manifold ships that
/// tearing deliberately: the remedy (hold the picture until a keyframe repairs the chain) was
/// rejected because this platform's sender emits no disposable pictures, which makes it
/// "request a keyframe on every loss".
///
/// This line is kept as the EVIDENCE for that decision and as its REOPEN TRIPWIRE — it says so
/// itself when it sees a sender that emits disposable pictures.
///
/// Separate from `rtpStatsSummary` for the same reason `roundTripSummary` is: it answers a
/// question a reader has to answer FIRST, and it would be unfindable inside that line.
///
/// nil when no WHEP session is up. Reports "NO VERDICT" until a frame has actually been skipped.
- (nullable NSString *)referenceCensusSummary;

/// Sends a Picture Loss Indication, asking the sender for an IDR.
///
/// Called automatically (a few times, then it gives up) if slices are arriving but no
/// keyframe has been seen — the normal cause is joining a stream mid-GOP. Exposed so a
/// debug binding can force one. Main queue.
/// Hand the session a round trip the signalling layer MEASURED, so the retransmit attribution
/// floor can be sharpened from a fact instead of resting on its unarguable-but-weak default.
///
/// Call after the WHEP POST completes and before media flows. Ignored if non-positive. See the
/// implementation for why the value is divided rather than used raw.
- (void)setMeasuredSignallingRoundTripMs:(double)ms;

- (BOOL)requestKeyframe;

/// Closes and destroys the PeerConnection. Main queue only; safe to call twice.
- (void)close;

@end

NS_ASSUME_NONNULL_END
