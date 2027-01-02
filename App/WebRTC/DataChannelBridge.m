//
//  DataChannelBridge.m
//  Manifold
//
//  Implementation of the libdatachannel seam.
//
//  NOTE THE EXTENSION: this is `.m` (Objective-C), NOT `.mm`. libdatachannel's
//  public C API (`rtc/rtc.h`) is `extern "C"` and includes only <stdbool.h> and
//  <stdint.h>, so no C++ is needed on our side at all. That is deliberate and is
//  the core linkage-hazard mitigation:
//
//    * This translation unit parses ZERO libdatachannel C++, so no template or
//      inline entity is instantiated across the boundary — regardless of what
//      either side's flags say.
//    * The C++ runtime the archive needs (libc++) is already linked into the app
//      by DeckLinkBridge.mm and DeckLinkAPIDispatch.cpp, and it is the SAME libc++.
//
//  Separately, the dialects are now pinned identical on both sides: project.yml
//  sets CLANG_CXX_LANGUAGE_STANDARD: c++17, and scripts/build_libdatachannel.sh builds
//  with CMAKE_CXX_STANDARD=17 + CMAKE_CXX_EXTENSIONS=OFF, which emits -std=c++17.
//  Keep the C seam anyway — it costs nothing and survives either side drifting.
//

#import "DataChannelBridge.h"
#import <AppKit/AppKit.h>          // Manifold-Swift.h declares AppKit subclasses; it needs this first
#import "Manifold-Swift.h"         // MFPrivacyLog — the log redaction rules (privacy P1)

#import "H264Depacketizer.h"
#import "HEVCDepacketizer.h"
#import "RTCPNack.h"
#import "OpusRTPReceiver.h"
#import "RTCPWire.h"

#import <os/lock.h>
#include <stdatomic.h>

// RTC_STATIC makes rtc.h's RTC_C_EXPORT expand to nothing (no dllimport). It is a
// no-op on Darwin, but the static build also sets it as a PUBLIC compile
// definition, so we match it here rather than rely on the platform accident.
// It is also set in project.yml's GCC_PREPROCESSOR_DEFINITIONS; belt and braces.
#ifndef RTC_STATIC
#define RTC_STATIC
#endif

#include <rtc/rtc.h>

#if DEBUG
#import "WHEPDropRelay.h"          // MANIFOLD_WHEP_DROP_PLAN only (docs/TEST_HOOK_AUDIT.md §5.3)
#endif

static void ManifoldRTCLog(rtcLogLevel level, const char *message) {
    // Any address libdatachannel/libjuice names (a candidate, a binding) is withheld before it
    // reaches the log (privacy P1).
    NSString *text = message ? @(message) : @"";
    NSLog(@"[WEBRTC] (%d) %@", (int)level, [MFPrivacyLog withholdingIPAddresses:text]);
}

/// One-time library init, before the first session. Both calls are idempotent; the dispatch_once
/// keeps it to one.
static void ManifoldWebRTCEnsureInitialized(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rtcInitLogger(RTC_LOG_INFO, ManifoldRTCLog);
        rtcPreload();
    });
}

/// MANIFOLD_LIVE_VERBOSE=1, set once at launch by the app (ManifoldWebRTCSetLiveVerbose).
static atomic_bool ManifoldWebRTCLiveVerbose = false;

void ManifoldWebRTCSetLiveVerbose(BOOL verbose) {
    atomic_store(&ManifoldWebRTCLiveVerbose, verbose ? true : false);
}

static inline bool ManifoldWebRTCIsLiveVerbose(void) {
    return atomic_load_explicit(&ManifoldWebRTCLiveVerbose, memory_order_relaxed);
}

#pragma mark - WHEP session

// ── Session lookup for the C callbacks ───────────────────────────────────────────────
//
// libdatachannel hands every callback a `void *` user pointer, and the obvious move is to
// stash an unretained `self` there. That is a use-after-free waiting to happen: callbacks
// are ENQUEUED on a Processor (see impl/peerconnection.cpp, `mProcessor.enqueue`) and can
// be dequeued after the Obj-C object is gone. A WEAK table keyed by PeerConnection id
// closes the hole — a callback that loses the race finds nil and returns.
//
// (The C API also skips any callback whose user-pointer entry has been erased, which
// `rtcDeletePeerConnection` does. That is a second layer, not the one relied on here.)

@interface ManifoldWHEPSession ()
@property (nonatomic, copy, nullable) void (^offerCompletion)(NSString *_Nullable, NSString *_Nullable);
- (void)handleGatheringComplete;

// Inbound video (step 3a). Declared here rather than left to same-@implementation lookup so
// that -snapshotStats in particular has a visible prototype: it returns a struct by value.
- (void)ingestRTP:(const uint8_t *)packet length:(size_t)length;
- (void)ingestAudioRTP:(const uint8_t *)packet length:(size_t)length;
- (void)deliverOpus:(const uint8_t *)opus length:(size_t)length timestamp:(uint32_t)timestamp lostBefore:(unsigned int)lostBefore;
- (void)requestAudioSequences:(const uint16_t *)seqs count:(unsigned int)count ssrc:(uint32_t)ssrc;
- (void)enqueueAccessUnit:(const ManifoldH264AccessUnit *)accessUnit;
- (void)enqueueHEVCAccessUnit:(const ManifoldHEVCAccessUnit *)accessUnit;
- (BOOL)admitAccessUnitWithTimestamp:(uint32_t)timestamp keyframe:(BOOL)keyframe;
- (void)decideCodec:(ManifoldWHEPVideoCodec)codec payloadType:(uint8_t)payloadType;
- (void)usePayloadType:(uint8_t)payloadType;
- (void)noteOtherCodec:(ManifoldWHEPVideoCodec)codec payloadType:(uint8_t)payloadType;
- (void)copyReceptionLocked:(ManifoldRTPReception *)rx;
- (void)sendNackForSequences:(const uint16_t *)seqs count:(unsigned int)count ssrc:(uint32_t)ssrc;
- (void)configureReceiversWithFormats:(NSArray<ManifoldWHEPVideoFormat *> *)formats;
- (void)resolveAudioNegotiationFromAnswer:(NSString *)answerSDP;
- (void)logAudioTrackBinding;
- (void)startRTPStatsTimer;
- (void)logRTPStatsTick;
- (void)ingestVideoRTCP:(const uint8_t *)packet length:(size_t)length;
- (void)sendReceiverReportForSR:(const ManifoldRTCPSenderReport *)sr
                      reception:(const ManifoldRTPReception *)rx
                    srArrivalNs:(uint64_t)srArrivalNs;
- (void)resolvePendingPli;
- (void)logVideoRTCPSummary;
- (ManifoldH264DepacketizerStats)snapshotStats;
@end

static NSMapTable *ManifoldWHEPMakeWeakTable(void) {
    return [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsStrongMemory |
                                              NSPointerFunctionsObjectPersonality
                                 valueOptions:NSPointerFunctionsWeakMemory |
                                              NSPointerFunctionsObjectPersonality];
}

static NSMapTable<NSNumber *, ManifoldWHEPSession *> *ManifoldWHEPSessions(void) {
    static NSMapTable *sessions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sessions = ManifoldWHEPMakeWeakTable(); });
    return sessions;
}

/// The same weak-table discipline, keyed by TRACK id rather than PeerConnection id:
/// track callbacks (in particular the per-RTP-packet message callback) are handed the
/// track's id, not the connection's.
static NSMapTable<NSNumber *, ManifoldWHEPSession *> *ManifoldWHEPTrackSessions(void) {
    static NSMapTable *sessions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sessions = ManifoldWHEPMakeWeakTable(); });
    return sessions;
}

static NSLock *ManifoldWHEPSessionsLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
    return lock;
}

/// Returns a STRONG reference (ARC retains the weak read), so the session cannot die
/// underneath a callback that is already running.
static ManifoldWHEPSession *ManifoldWHEPLookup(int pc) {
    NSLock *lock = ManifoldWHEPSessionsLock();
    [lock lock];
    ManifoldWHEPSession *session = [ManifoldWHEPSessions() objectForKey:@(pc)];
    [lock unlock];
    return session;
}

/// As above, for track callbacks. This one runs PER RTP PACKET — a few thousand times a
/// second at 1080p — so it is worth knowing what it costs: an uncontended NSLock plus a
/// weak read is tens of nanoseconds, against ~1200 bytes of memcpy in the depacketizer
/// behind it. Using `rtcSetUserPointer` instead would save that and reintroduce the
/// use-after-free this table exists to prevent. Not a trade worth making.
static ManifoldWHEPSession *ManifoldWHEPTrackLookup(int tr) {
    NSLock *lock = ManifoldWHEPSessionsLock();
    [lock lock];
    ManifoldWHEPSession *session = [ManifoldWHEPTrackSessions() objectForKey:@(tr)];
    [lock unlock];
    return session;
}

/// HEVC's counters in the shape every reader of this file already takes, so the loss lines, the PLI triggers
/// and the diagnostics export are the same code on both codecs. "IDR" is then any random-access picture, "slice"
/// any other, and `ppsSize` how many PPS are held, not bytes.
static ManifoldH264DepacketizerStats ManifoldWHEPStatsFromHEVC(const ManifoldHEVCDepacketizerStats *h) {
    const ManifoldHEVCAccessUnitBuilderStats *b = &h->builder;
    return (ManifoldH264DepacketizerStats){
        .rtp                             = h->rtp,
        .nalSPS                          = b->nalSPS,
        .nalPPS                          = b->nalPPS,
        .nalIDR                          = b->nalIDR + b->nalCRA + b->nalBLA + b->nalReservedIRAP,
        .nalSlice                        = b->nalTrailing + b->nalRASL + b->nalRADL,
        .nalSEI                          = b->nalSEI,
        .nalAUD                          = b->nalAUD,
        .nalOther                        = b->nalVPS + b->nalOther + b->nalDroppedReserved + b->nalHigherLayer,
        .nalUnsupported                  = h->paciDropped + h->packetsUnsupported,
        .fuaPackets                      = h->fuPackets,
        .fuaReassembled                  = h->fuReassembled,
        .fuaDropped                      = h->fuDropped,
        .accessUnits                     = b->accessUnits,
        .keyframes                       = b->randomAccessUnits,
        .accessUnitsOversize             = b->accessUnitsOversize,
        .accessUnitsIncomplete           = b->accessUnitsIncomplete,
        .accessUnitsIncompleteInterior   = b->accessUnitsIncompleteInterior,
        .accessUnitsIncompleteHead       = b->accessUnitsIncompleteHead,
        .accessUnitsIncompleteTail       = b->accessUnitsIncompleteTail,
        .accessUnitsReference            = b->accessUnitsReference,
        .accessUnitsDisposable           = b->accessUnitsDisposable,
        .accessUnitsIncompleteReference  = b->accessUnitsIncompleteReference,
        .accessUnitsIncompleteDisposable = b->accessUnitsIncompleteDisposable,
        .accessUnitsIncompleteRefUnknown = b->accessUnitsIncompleteRefUnknown,
        .keyframesIncomplete             = b->randomAccessUnitsIncomplete,
        .spsSize                         = b->spsSize,
        .ppsSize                         = b->ppsIdsHeld,
    };
}

static NSString *ManifoldWHEPStateName(rtcState state) {
    switch (state) {
        case RTC_NEW:          return @"new";
        case RTC_CONNECTING:   return @"connecting";
        case RTC_CONNECTED:    return @"connected";
        case RTC_DISCONNECTED: return @"disconnected";
        case RTC_FAILED:       return @"failed";
        case RTC_CLOSED:       return @"closed";
    }
    return @"unknown";
}

static NSString *ManifoldWHEPIceStateName(rtcIceState state) {
    switch (state) {
        case RTC_ICE_NEW:          return @"new";
        case RTC_ICE_CHECKING:     return @"checking";
        case RTC_ICE_CONNECTED:    return @"connected";
        case RTC_ICE_COMPLETED:    return @"completed";
        case RTC_ICE_FAILED:       return @"failed";
        case RTC_ICE_DISCONNECTED: return @"disconnected";
        case RTC_ICE_CLOSED:       return @"closed";
    }
    return @"unknown";
}

// ── The recvonly media the offer advertises ──────────────────────────────────────────
//
// Handed to `rtcAddTrack` as raw m-sections rather than built with `rtcAddTrackEx`,
// deliberately: rtcAddTrackEx ALWAYS calls Description::Media::addSSRC (capi.cpp), which
// stamps an `a=ssrc:` attribute onto the m-line — with a zeroed init, a literal `a=ssrc:0`.
// A receive-only section has no outgoing stream, so advertising an SSRC there is wrong,
// browsers do not do it, and a strict WHEP server may reject it. There is no C API to
// remove the attribute afterward. The raw-SDP path emits exactly these lines.
//
// Three things to know before editing these strings:
//   * The port MUST be non-zero. libdatachannel reads port 0 as "section removed"
//     (description.cpp) and silently drops the m-line from the BUNDLE group. 9 is the
//     conventional placeholder.
//   * `a=rtcp-mux` is deliberately ABSENT — libdatachannel appends it to every media
//     section itself, so listing it here would duplicate it.
//   * Line endings are "\n", not "\r\n". Only the first line is consumed without being
//     trimmed, so a CR there would leak into the parsed payload-type list. libdatachannel
//     regenerates the SDP with proper CRLF on output regardless.
//
// The codec set is a general receiver set, not tuned to any particular server. mids "0"
// and "1" produce `a=group:BUNDLE 0 1`, matching normal browser output.
// ONLY WHAT MANIFOLD PLAYS. H.265 first, because the order states a preference (RFC 3264 §6.1), as both of its profiles:
// Main 10 (100) is what says a 10-bit stream is welcome (RFC 7798 §7.1), and a server that knows only Main (101) keeps
// that one. Cloudflare did, for a Main 10 stream too (docs/HEVC_WHEP_PLAN.md §3 F2), so neither line says whether a
// stream plays: its SPS does. VP8 and VP9 were offered until Stage 4 with nothing here to decode them.
//
// The numbers are only what we suggest: the answer's are read by WHEPVideoAnswer.
static const char *const kManifoldWHEPVideoMSection =
    "m=video 9 UDP/TLS/RTP/SAVPF 101 100 96\n"
    "a=mid:0\n"
    "a=recvonly\n"
    "a=rtpmap:101 H265/90000\n"
    "a=fmtp:101 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST\n"
    "a=rtcp-fb:101 nack\n"
    "a=rtcp-fb:101 nack pli\n"
    "a=rtcp-fb:101 goog-remb\n"
    "a=rtpmap:100 H265/90000\n"
    "a=fmtp:100 level-id=180;profile-id=2;tier-flag=0;tx-mode=SRST\n"
    "a=rtcp-fb:100 nack\n"
    "a=rtcp-fb:100 nack pli\n"
    "a=rtcp-fb:100 goog-remb\n"
    "a=rtpmap:96 H264/90000\n"
    "a=fmtp:96 profile-level-id=42e01f;packetization-mode=1;level-asymmetry-allowed=1\n"
    "a=rtcp-fb:96 nack\n"
    "a=rtcp-fb:96 nack pli\n"
    "a=rtcp-fb:96 goog-remb\n";

static const char *const kManifoldWHEPAudioMSection =
    "m=audio 9 UDP/TLS/RTP/SAVPF 111\n"
    "a=mid:1\n"
    "a=recvonly\n"
    "a=rtpmap:111 opus/48000/2\n"
    "a=rtcp-fb:111 nack\n"
    "a=fmtp:111 minptime=10;useinbandfec=1\n";

// ── C callbacks. Called on libdatachannel's Processor threads. ───────────────────────
//
// Each one does the minimum — look the session up, copy anything borrowed — then hops to
// main. Nothing below touches Obj-C state on the calling thread, and nothing below calls
// back into libdatachannel: the Processor is serialized per PeerConnection, so blocking
// here would stall every subsequent callback for this connection.

static void ManifoldWHEPStateChanged(int pc, rtcState state, void *ptr) {
    (void)ptr;
    ManifoldWHEPSession *session = ManifoldWHEPLookup(pc);
    if (!session) return;
    NSString *name = ManifoldWHEPStateName(state);
    ManifoldWHEPConnectionState mapped = (ManifoldWHEPConnectionState)state;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session.onConnectionState) session.onConnectionState(mapped, name);
    });
}

static void ManifoldWHEPIceStateChanged(int pc, rtcIceState state, void *ptr) {
    (void)ptr;
    ManifoldWHEPSession *session = ManifoldWHEPLookup(pc);
    if (!session) return;
    NSString *name = ManifoldWHEPIceStateName(state);
    ManifoldWHEPIceState mapped = (ManifoldWHEPIceState)state;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session.onIceState) session.onIceState(mapped, name);
    });
}

static void ManifoldWHEPGatheringStateChanged(int pc, rtcGatheringState state, void *ptr) {
    (void)ptr;
    ManifoldWHEPSession *session = ManifoldWHEPLookup(pc);
    if (!session) return;
    if (state != RTC_GATHERING_COMPLETE) {
        NSLog(@"[WHEP-BRIDGE] gathering state %d", (int)state);
        return;
    }
    // Complete: the local description now carries every candidate. Read it on main —
    // rtcGetLocalDescription takes libdatachannel's own locks, and reading it from inside
    // the callback thread is needless risk when the hop costs nothing.
    dispatch_async(dispatch_get_main_queue(), ^{ [session handleGatheringComplete]; });
}

// ── Inbound media callbacks (step 3a) ────────────────────────────────────────────────
//
// THE HOT PATH. ManifoldWHEPTrackMessage runs once per RTP packet on libdatachannel's
// per-track thread, and unlike the state callbacks above it does NOT hop to main: a
// dispatch_async per packet would be more expensive than the depacketization itself, and
// would put frame reassembly behind the main run loop, which is where the UI lives.
//
// What runs here is bounded and allocation-free in the steady state: parse the 12-byte
// header, memcpy the payload into a reused buffer, bump counters. Everything that could
// block — logging, decode, the format description — happens elsewhere.

static void ManifoldWHEPTrackMessage(int tr, const char *message, int size, void *ptr) {
    (void)ptr;
    // libdatachannel's C API signals a STRING message with a negative size (the payload is
    // NUL-terminated). Media tracks only ever deliver binary, so a negative size here means
    // something we do not understand — not RTP.
    if (size <= 0 || !message) return;

    ManifoldWHEPSession *session = ManifoldWHEPTrackLookup(tr);
    if (!session) return;
    [session ingestRTP:(const uint8_t *)message length:(size_t)size];
}

/// Receives the audio track's RTP, strips the header, and hands one Opus packet up.
///
/// This replaced a callback that discarded every packet. That callback still had to EXIST — a
/// libdatachannel Channel with no message callback queues its messages for an `rtcReceiveMessage`
/// that never comes, growing a buffer for the whole session — so the choice was always between
/// discarding explicitly and consuming. This consumes.
///
/// ⚠️ RTCP ARRIVES HERE TOO, and must be distinguished rather than parsed as RTP. `rtcp-mux`
/// puts both on one transport, and no media handler is chained on either track to absorb it
/// (the video track's RtcpReceivingSession was removed in step 4e-1). RTP payload types
/// 72–76 are the RTCP range as seen through the RTP header's PT field, which is the standard
/// demultiplexing rule (RFC 5761 §4). Counted separately so the stats line cannot mistake RTCP
/// for audio that arrived.
static void ManifoldWHEPAudioMessage(int tr, const char *message, int size, void *ptr) {
    (void)ptr;
    // Same guard as the video callback: a negative size is libdatachannel signalling a STRING
    // message, which a media track never legitimately delivers.
    if (size <= 0 || !message) return;
    ManifoldWHEPSession *session = ManifoldWHEPTrackLookup(tr);
    if (!session) return;
    [session ingestAudioRTP:(const uint8_t *)message length:(size_t)size];
}

/// Fires INSIDE ManifoldH264DepacketizerSubmitRTP, on the network thread, with `_rtpLock`
/// held — so `context` is safe to use unretained: -ingestRTP already holds a strong
/// reference for the duration, and -close cannot free the depacketizer out from under it
/// without first taking the same lock.
static void ManifoldWHEPAccessUnitReady(const ManifoldH264AccessUnit *accessUnit, void *context) {
    ManifoldWHEPSession *session = (__bridge ManifoldWHEPSession *)context;
    [session enqueueAccessUnit:accessUnit];
}

/// The HEVC sibling, inside ManifoldRTPReceiverSubmit. Same contract.
static void ManifoldWHEPHEVCAccessUnitReady(const ManifoldHEVCAccessUnit *accessUnit, void *context) {
    ManifoldWHEPSession *session = (__bridge ManifoldWHEPSession *)context;
    [session enqueueHEVCAccessUnit:accessUnit];
}

/// Fires INSIDE ManifoldH264DepacketizerSubmitRTP, on the network thread, with `_rtpLock` held.
/// Same contract as ManifoldWHEPAccessUnitReady above; `seqs` is borrowed for the call only.
static void ManifoldWHEPNackReady(const uint16_t *seqs, unsigned int count,
                                  uint32_t ssrc, void *context) {
    ManifoldWHEPSession *session = (__bridge ManifoldWHEPSession *)context;
    [session sendNackForSequences:seqs count:count ssrc:ssrc];
}

/// Fires inside Submit or Service, `_rtpLock` held, only while a packet is missing.
static int64_t ManifoldWHEPTimeLeft(uint32_t rtpTimestamp, void *context) {
    ManifoldWHEPSession *session = (__bridge ManifoldWHEPSession *)context;
    int64_t (^timeLeft)(uint32_t) = session.timeLeftForFrame;   // atomic property
    return timeLeft ? timeLeft(rtpTimestamp) : 0;
}

/// Inside ManifoldRTPReceiverSubmit or Service on the audio's receiver, `_audioLock` held. The three below.
static void ManifoldWHEPOpusReady(const uint8_t *opus, size_t size, uint32_t rtpTimestamp, unsigned int lostBefore, void *context) {
    ManifoldWHEPSession *session = (__bridge ManifoldWHEPSession *)context;
    [session deliverOpus:opus length:size timestamp:rtpTimestamp lostBefore:lostBefore];
}

static void ManifoldWHEPAudioNackReady(const uint16_t *seqs, unsigned int count, uint32_t ssrc, void *context) {
    ManifoldWHEPSession *session = (__bridge ManifoldWHEPSession *)context;
    [session requestAudioSequences:seqs count:count ssrc:ssrc];
}

/// Only while a packet is missing. The timestamp is not needed: what matters is how much sound is left to play before the hole.
static int64_t ManifoldWHEPAudioTimeLeft(uint32_t rtpTimestamp, void *context) {
    (void)rtpTimestamp;
    ManifoldWHEPSession *session = (__bridge ManifoldWHEPSession *)context;
    int64_t (^timeLeft)(void) = session.timeLeftForAudio;   // atomic property
    return timeLeft ? timeLeft() : 0;
}

/// The default loss policy, with the NACK control group if the environment asks for one (docs/TEST_HOOK_AUDIT.md §5.3).
/// It is never on otherwise: with packets held for their repair, every request withheld costs a frame.
static ManifoldRTPLossPolicy ManifoldWHEPLossPolicy(void) {
    ManifoldRTPLossPolicy policy = ManifoldRTPDefaultLossPolicy();
#if DEBUG
    const char *control = getenv("MANIFOLD_WHEP_NACK_CONTROL_PER_MILLE");
    const int perMille = control ? atoi(control) : 0;
    if (perMille > 0 && perMille <= 1000) policy.controlGroupPerMille = (unsigned int)perMille;
#endif
    return policy;
}

static void ManifoldWHEPTrackOpen(int tr, void *ptr) {
    (void)ptr;
    NSLog(@"[WHEP-BRIDGE] video track %d open — RTP will start arriving", tr);
}

static void ManifoldWHEPTrackClosed(int tr, void *ptr) {
    (void)ptr;
    NSLog(@"[WHEP-BRIDGE] video track %d closed", tr);
}

/// Renders the round trip for a log line or a diagnostics export.
///
/// ⚠️ THE SOURCE IS PART OF THE NUMBER AND IS NEVER PRINTED WITHOUT IT. The only source this app
/// currently has is the signalling POST, which measures a DIFFERENT PATH — so it is always
/// rendered with the word COARSE, and a reader comparing two testers' exports can see instantly
/// that neither figure is a media round trip. See `ManifoldRttSource` for the three routes that
/// are closed and why.
static NSString *ManifoldWHEPDescribeRtt(const ManifoldH264DepacketizerStats *s) {
    switch ((ManifoldRttSource)s->rtp.rttSource) {
        case ManifoldRttSourceNone:
            return @"NOT MEASURED — ATTRIBUTION SUSPENDED, recoveries counted as `unattributed` "
                   @"rather than sorted into a bucket on a guess";
        case ManifoldRttSourceSignalling:
            return [NSString stringWithFormat:
                    @"~%llu us COARSE (signaling POST, discounted — an HTTPS round trip, NOT the "
                    @"media path). ⚠️ NO FLOOR DERIVED FROM IT: it measures the wrong path and "
                    @"binning by it reported the reordering tail as retransmit latency. "
                    @"Attribution suspended; read the arrival-latency histograms instead.",
                    s->rtp.rttUsMin == UINT64_MAX ? 0 : s->rtp.rttUsMin];
    }
    return @"(unknown source)";
}

/// Renders the two arrival-latency histograms, one line each, aligned so they can be read as a
/// pair by eye.
///
/// ⚠️ THE PAIR IS THE MEASUREMENT. The control row is this link's reordering-delay distribution
/// (those packets were never asked for). The asked row is that same reordering PLUS anything our
/// NACKs recovered. A bump in the asked row that the control row does not have is retransmission,
/// and where the bump sits is the retransmit latency. Identical shapes mean asking changed
/// nothing — and no average computed over either row can tell you that, which is why this is a
/// histogram and not two more scalars.
static NSString *ManifoldWHEPDescribeLatencyHistograms(const ManifoldH264DepacketizerStats *s) {
    static const char *const kLabels[9] = {
        "<2ms", "<5", "<10", "<20", "<40", "<80", "<160", "<320", ">=320"
    };
    NSMutableString *asked   = [NSMutableString stringWithString:@"asked  "];
    NSMutableString *control = [NSMutableString stringWithString:@"control"];
    for (unsigned i = 0; i < 9; i++) {
        [asked   appendFormat:@" %s:%u", kLabels[i], s->rtp.askedLatencyHistogram[i]];
        [control appendFormat:@" %s:%u", kLabels[i], s->rtp.controlLatencyHistogram[i]];
    }
    return [NSString stringWithFormat:@"%@ | %@", asked, control];
}

/// Renders the controlled comparison: does asking actually recover anything that would not have
/// arrived anyway?
///
/// ⚠️ WRITTEN TO BE READABLE BY SOMEONE WHO IS NOT LOOKING FOR A GOOD RESULT. If the two rates
/// match, the line says so in as many words. A NACK requester that demonstrably achieves nothing
/// is a finding, not a failure to find one, and burying it behind raw counters that the reader
/// has to divide in their head is how it would get missed.
/// The reference census. ⚠️ THE CALL HAS ALREADY BEEN MADE — docs/WHEP_LOADED_NETWORK_FINDINGS.md
/// §13 — so this is worded to state the STANDING DECISION and to shout when the one condition
/// that would reopen it turns up. See the header for why nothing branches on it.
static NSString *ManifoldWHEPDescribeReferenceCensus(const ManifoldH264DepacketizerStats *s) {
    const uint64_t emitted = s->accessUnitsReference + s->accessUnitsDisposable + s->accessUnitsRefUnknown;
    const uint64_t skipped = s->accessUnitsIncompleteReference + s->accessUnitsIncompleteDisposable +
                             s->accessUnitsIncompleteRefUnknown;

    // The encoder half is reportable on its own, and is the LARGER sample — a session emits
    // thousands of frames and skips a handful, so the emitted split is the sounder basis for a
    // statement about how this encoder codes. It is also available on a clean link, where the
    // skipped split is structurally empty.
    NSString *encoder = emitted == 0
        ? @"no frames emitted"
        : [NSString stringWithFormat:
           @"%llu reference, %llu disposable (%.2f%%), %llu unknown, of %llu emitted",
           s->accessUnitsReference, s->accessUnitsDisposable,
           (double)s->accessUnitsDisposable * 100.0 / (double)emitted,
           s->accessUnitsRefUnknown, emitted];

    if (skipped == 0) {
        return [NSString stringWithFormat:
                @"reference census — encoder: %@ | skipped: NO VERDICT, no frame was skipped this "
                @"session. %@",
                encoder,
                emitted == 0
                    ? @"Run it against loss before reading anything into the skipped split."
                    : (s->accessUnitsDisposable == 0
                        ? @"This encoder emits NO disposable pictures, which is the census the "
                          @"reference-skip decision was made on: every frame a lossy link costs us "
                          @"is a reference picture that poisons the frames after it, and requesting "
                          @"a keyframe for each one degenerates into asking on every loss. Tearing "
                          @"is shipped deliberately — see WHEP_LOADED_NETWORK_FINDINGS.md §13."
                        : @"⚠️ THIS SENDER EMITS DISPOSABLE PICTURES. That is the condition that "
                          @"REOPENS the reference-skip decision (§13.6): skipping those frames is "
                          @"free, so holding the picture only for REFERENCE skips becomes affordable "
                          @"again. Worth re-deciding against this endpoint.")];
    }

    return [NSString stringWithFormat:
            @"reference census — encoder: %@ | SKIPPED %llu frame(s): %llu REFERENCE (%.1f%%) — "
            @"each one costs every later picture that references it until the next keyframe (H.264 "
            @"shows them damaged, with no decode error; HEVC fails the decode and waits) — "
            @"%llu DISPOSABLE (%.1f%%) which cost only themselves, %llu unknown. %@",
            encoder, skipped,
            s->accessUnitsIncompleteReference,
            (double)s->accessUnitsIncompleteReference * 100.0 / (double)skipped,
            s->accessUnitsIncompleteDisposable,
            (double)s->accessUnitsIncompleteDisposable * 100.0 / (double)skipped,
            s->accessUnitsIncompleteRefUnknown,
            s->accessUnitsIncompleteDisposable * 4 >= skipped
                ? @"⚠️ A SUBSTANTIAL SHARE ARE DISPOSABLE — the condition that REOPENS the "
                  @"reference-skip decision (WHEP_LOADED_NETWORK_FINDINGS.md §13.6). Holding the "
                  @"picture only for REFERENCE skips would be affordable against this sender."
                : @"Almost all are reference pictures, which is what §13 rejected the "
                  @"hold-for-a-keyframe remedy on: it would fire on essentially every loss. The "
                  @"tearing these frames cause is shipped deliberately."];
}

/// What waiting for repairs achieved, from the start of the session.
static NSString *ManifoldWHEPDescribeHold(const ManifoldRTPReceiverStats *r) {
    return [NSString stringWithFormat:
            @"waits=%llu (repaired=%llu, avg %llu ms, max %llu ms | gave up=%llu, max %llu ms) notWaitedFor=%llu "
            @"mostHeld=%llu tooLateOrDuplicate=%llu",
            r->holdWaits, r->holdWaitsFilled,
            r->holdWaitsFilled ? r->holdFilledUsTotal / r->holdWaitsFilled / 1000 : 0, r->holdFilledUsMax / 1000,
            r->holdWaitsExpired, r->holdExpiredUsMax / 1000, r->holdGapsNotWaited, r->holdPacketsMax,
            r->packetsTooLateToPlace];
}

static NSString *ManifoldWHEPDescribeNackBenefit(const ManifoldH264DepacketizerStats *s) {
    const uint64_t askedDone   = s->rtp.askedRecovered + s->rtp.askedStillMissing;
    const uint64_t controlDone = s->rtp.controlRecovered + s->rtp.controlStillMissing;
    if (askedDone == 0 || controlDone == 0) {
        return [NSString stringWithFormat:
                @"NO VERDICT YET — asked arm %llu resolved, control arm %llu resolved. Both arms "
                @"need loss events before asking can be compared with not asking; a clean link "
                @"cannot answer this question at all.",
                askedDone, controlDone];
    }
    const double askedRate   = (double)s->rtp.askedRecovered   * 100.0 / (double)askedDone;
    const double controlRate = (double)s->rtp.controlRecovered * 100.0 / (double)controlDone;
    return [NSString stringWithFormat:
            @"asked %llu/%llu recovered (%.1f%%) vs control %llu/%llu (%.1f%%) — %@ | "
            @"latency asked min=%@ avg=%llu max=%llu us, control min=%@ avg=%llu max=%llu us",
            s->rtp.askedRecovered, askedDone, askedRate,
            s->rtp.controlRecovered, controlDone, controlRate,
            askedRate > controlRate + 5.0
                ? @"asking recovers MORE: retransmission is real and the gap is the benefit"
                : (askedRate + 5.0 < controlRate
                    ? @"⚠️ control recovers MORE — unexpected; suspect too few samples"
                    : @"⚠️ NO MEASURED BENEFIT: asking recovers no more than not asking"),
            s->rtp.askedRecoveredUsMin == UINT64_MAX ? @"n/a" : [NSString stringWithFormat:@"%llu", s->rtp.askedRecoveredUsMin],
            s->rtp.askedRecovered ? s->rtp.askedRecoveredUsTotal / s->rtp.askedRecovered : 0,
            s->rtp.askedRecoveredUsMax,
            s->rtp.controlRecoveredUsMin == UINT64_MAX ? @"n/a" : [NSString stringWithFormat:@"%llu", s->rtp.controlRecoveredUsMin],
            s->rtp.controlRecovered ? s->rtp.controlRecoveredUsTotal / s->rtp.controlRecovered : 0,
            s->rtp.controlRecoveredUsMax];
}

#pragma mark - TEMPORARY INSTRUMENT: RTCP sender-report validation

// ═══════════════════════════════════════════════════════════════════════════════════════
// ⚠️⚠️  EVERYTHING UNDER `[WHEP-SR]` IS AN INSTRUMENT, NOT A FEATURE.  ⚠️⚠️
//
// It answers one question before any fix is designed around the answer: do a WHEP server's
// audio and video Sender Reports behave as ONE sender clock? If they do, the per-session
// lip-sync error recorded in docs/BUGS.md ("WHEP lip-sync is ARBITRARY PER SESSION") is
// fixable by mapping both SSRCs onto the SRs' common NTP axis. If they do not, it is not,
// and the fix would need something else.
//
// IT CHANGES NO PRESENTATION. Delta is computed and logged and is never applied: audio PTS
// is still `senderSeconds` as WHEPAudioReceiver has always stamped it. A log-only run is
// the whole point — a behaviour change measured at the same time as the measurement that
// justifies it is not evidence of anything.
//
// BOTH HALVES ARE NOW PERMANENT (step 4e-1):
//
//   * AUDIO: RTCP already landed in our audio callback and was counted and dropped; the SRs in it
//     are now parsed.
//
//   * VIDEO: libdatachannel's RtcpReceivingSession is NO LONGER CHAINED on the video track, so its
//     RTCP reaches -ingestRTP: like the audio track's does. It used to be the only way to get a PLI
//     onto the wire and it sent our Receiver Reports, and unchaining it for the original six-session
//     diagnostic cost both. Manifold now sends both itself (RTCPWire: PLI per RFC 4585 §6.3.1, RR
//     per RFC 3550 §6.4.2), so owning the video RTCP costs nothing, and the video SR is read on
//     every session. In v0.24.5 RtcpReceivingSession sent exactly three things: an RR per received
//     SR, a PLI per rtcRequestKeyframe, and a REMB only after rtcRequestBitrate — which Manifold
//     has never called. Nothing it did is lost.
//
// Both halves select the SR BY SSRC (ManifoldRTCPFindSenderReport): under BUNDLE a compound packet
// carrying both streams' SRs is delivered whole to both tracks, so "the first SR in the packet"
// could be the other stream's.
// ═══════════════════════════════════════════════════════════════════════════════════════

#define MANIFOLD_WHEP_SR_PROBE 1

// ⚠️ NO LONGER ONLY AN INSTRUMENT (step 4e-2). The SR parse, T_a0 and T_v0 now feed the SR line that
// sets WHEP's audio target (`-deliverSenderReport:isAudio:`), in every configuration. What stays
// instrument is the `[WHEP-SR]` logging, which is behind MD_SR_LOG. Turning this macro off would
// silently remove the fit's input, so it cannot be.
#if !MANIFOLD_WHEP_SR_PROBE
#error "Step 4e-2 applies the SR line: the SR parse and T_a0/T_v0 are behaviour, not a probe."
#endif

// ── THE LOGGING GATE ────────────────────────────────────────────────────────────────────
//
// `[WHEP-SR]` output is a diagnostic and must not reach a shipping build. It goes through this
// macro rather than NSLog directly.
//
// ⚠️ THIS FILE HAD NO SUCH GATE BEFORE, AND THAT IS WORTH KNOWING RATHER THAN COPYING. The
// bridge's existing `[WHEP-RTP]` / `[WHEP-AUDIO]` heartbeats are unconditional NSLog and DO ship
// in Release. That is a pre-existing question about those lines, not a licence for new ones —
// and it is the same shape as the `[LIVECLOCK]`-in-Release finding recorded in ManifoldCore's
// Package.swift, which was fixed with a runtime gate after it had already shipped.
//
// DEBUG reaches this file in Debug and Profile and is absent in Release (project.yml sets
// GCC_PREPROCESSOR_DEFINITIONS `DEBUG=1` for those two configs only). MANIFOLD_TELEMETRY is the
// package's switch and is not defined for the app target, so it is here for symmetry with the
// Swift side's condition rather than because it currently fires.
#if DEBUG || MANIFOLD_TELEMETRY
#define MD_SR_LOG(...) NSLog(__VA_ARGS__)
#else
#define MD_SR_LOG(...) do { } while (0)
#endif

// `[WHEP-PLI]` / `[WHEP-RR]` — the video track's own feedback (step 4e-1). Same gate, same reason.
#if DEBUG || MANIFOLD_TELEMETRY
#define MD_RTCP_LOG(...) NSLog(__VA_ARGS__)
#else
#define MD_RTCP_LOG(...) do { } while (0)
#endif

/// Monotonic nanoseconds, the same clock RTPReceiver.c stamps arrivals with.
static uint64_t ManifoldWHEPNowNs(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

/// A track's earliest packet of the second so far, for its timestamp (`onEarliestPacket`).
typedef struct { BOOL have; uint32_t rtp; uint64_t hostNs, startNs; } ManifoldWHEPEarliest;

/// The RTP timestamp of a packet of at least 12 bytes.
static uint32_t ManifoldWHEPTimestamp(const uint8_t *packet) {
    return ((uint32_t)packet[4] << 24) | ((uint32_t)packet[5] << 16) | ((uint32_t)packet[6] << 8) | (uint32_t)packet[7];
}

#if MANIFOLD_WHEP_SR_PROBE

/// 32.32 NTP as it appears on the wire -> a readable wall clock, for the one line per SSRC
/// that prints it in full. The NTP epoch is 1900; Unix is 1970, 2208988800 s later.
///
/// Behind the logging gate with its only caller — otherwise it is an unused function in Release,
/// which the compiler says out loud and which is the right complaint.
#if DEBUG || MANIFOLD_TELEMETRY
static NSString *ManifoldWHEPFormatNTP(uint64_t ntp) {
    const double secs = (double)(ntp >> 32) + (double)(ntp & 0xFFFFFFFFu) / 4294967296.0;
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:secs - 2208988800.0];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm:ss.SSS";
    return [f stringFromDate:date];
}
#endif

// ── [WHEP-SR-RAW] (pre-ship removal, docs/BUGS.md) ─────────────────────────────────────────
//
// Every Sender Report matched to our SSRC, per track: NTP, RTP timestamp, and the local receive
// time on the wall clock and on host time. DEBUG ONLY — deliberately not MD_SR_LOG, whose gate also
// admits MANIFOLD_TELEMETRY.
//
// WHY THE WALL CLOCK. On a same-machine relay (MediaMTX on this Mac) the server's NTP and this
// clock are one clock, so `ntp − rx_wall` is readable directly. It equals the SR's NTP minus the
// local arrival of the last media packet sent before it: an RFC 3550 sender extrapolates both
// fields from that packet by the same interval, and the SR shares the media's 5-tuple (rtcp-mux).
// Constant per track → the SR tracks capture; walking or stepping per track → it tracks arrival.
// The `[WHEP-SR]` lines cannot answer this: they print the raw NTP for SR #1 only
// (AUDIO_RESAMPLER_DESIGN.md §18.21).
//
// Integer nanoseconds throughout: NTP-since-1970 in a double keeps ~0.2 µs, which is enough, but
// the log is read by scripts and exact integers leave nothing to argue about.
#if DEBUG
static uint64_t ManifoldWHEPWallNs(void) { return clock_gettime_nsec_np(CLOCK_REALTIME); }
/// Host time on the same clock as CACurrentMediaTime(), which the other `host=` lines use.
static uint64_t ManifoldWHEPHostNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void ManifoldWHEPLogSRRaw(BOOL isAudio, const ManifoldRTCPSenderReport *sr,
                                 uint64_t rxWallNs, uint64_t rxHostNs) {
    const int64_t ntpUnixNs = ((int64_t)(sr->ntp >> 32) - 2208988800LL) * 1000000000LL
                            + (int64_t)(((sr->ntp & 0xFFFFFFFFull) * 1000000000ull) >> 32);
    NSLog(@"[WHEP-SR-RAW] %@ ssrc=%u ntp=0x%016llx ntp_unix_ns=%lld rtp=%u rx_wall_ns=%llu "
          @"rx_host=%.6f ntp−rx_wall=%+.3f ms",
          isAudio ? @"AUDIO" : @"VIDEO", sr->ssrc, sr->ntp, ntpUnixNs, sr->rtp, rxWallNs,
          (double)rxHostNs / 1e9, (double)(ntpUnixNs - (int64_t)rxWallNs) / 1e6);
}
#endif

#endif // MANIFOLD_WHEP_SR_PROBE

@implementation ManifoldWHEPVideoFormat

- (instancetype)initWithPayloadType:(uint8_t)payloadType
                              codec:(ManifoldWHEPVideoCodec)codec
                        acceptsNack:(BOOL)acceptsNack
                         maxDONDiff:(NSUInteger)maxDONDiff {
    if ((self = [super init])) {
        _payloadType = payloadType; _codec = codec; _acceptsNack = acceptsNack; _maxDONDiff = maxDONDiff;
    }
    return self;
}

@end

@implementation ManifoldWHEPHEVCAccessUnit

- (instancetype)initWithAccessUnit:(const ManifoldHEVCAccessUnit *)accessUnit {
    if (!(self = [super init])) return nil;
    const ManifoldHEVCAccessUnitContents *c = &accessUnit->contents;
    _data = [NSData dataWithBytes:c->data length:c->size];
    _vps  = c->vps ? [NSData dataWithBytes:c->vps length:c->vpsSize] : nil;
    _sps  = c->sps ? [NSData dataWithBytes:c->sps length:c->spsSize] : nil;
    // Packed as `data` is: a 4-byte big-endian length, then the NAL unit.
    NSMutableArray<NSData *> *ppsList = [NSMutableArray arrayWithCapacity:c->ppsCount];
    for (size_t at = 0; at + 4 <= c->ppsListSize; ) {
        const uint8_t *p = c->ppsList + at;
        const size_t n = (size_t)p[0] << 24 | (size_t)p[1] << 16 | (size_t)p[2] << 8 | (size_t)p[3];
        at += 4;
        if (n == 0 || n > c->ppsListSize - at) break;
        [ppsList addObject:[NSData dataWithBytes:p + 4 length:n]];
        at += n;
    }
    _ppsList = ppsList;
    _parameterSetsChanged = c->parameterSetsChanged;
    _keyframe             = accessUnit->keyframe;
    _randomAccessType     = c->randomAccessType;
    _rasl                 = c->rasl;
    _rtpTimestamp         = accessUnit->rtpTimestamp;
    if (c->hdr10SEI) _hdr10SEI = *c->hdr10SEI;
    return self;
}

@end

@implementation ManifoldWHEPSession {
    int  _pc;
    BOOL _closed;

    // ── Inbound video (step 3a) ──────────────────────────────────────────────────────
    int _videoTrack;

    // ── Inbound audio (Opus) ─────────────────────────────────────────────────────────
    int _audioTrack;
    BOOL _audioNegotiated;
    /// Counters. Written on the network thread, read by the 1 Hz logger on main. Plain
    /// non-atomic ints: every one is a monotonically-increasing statistic where a torn read
    /// costs a wrong log line and nothing else, which is the same trade the video counters make.
    uint64_t _audioPackets, _audioBytes, _audioRTCP, _audioMalformed;
    uint64_t _previousAudioPackets;   ///< For the per-second rate in the stats tick.
    // Under `_audioLock`: the audio track's thread and `_audioTimer`'s queue. Never taken with `_rtpLock`.
    os_unfair_lock _audioLock;
    ManifoldOpusRTPReceiver *_audioReceiver;
    uint32_t _audioReceiverSSRC;
    BOOL     _audioReceiverHasSource;
    unsigned int _audioOtherSourceRun;
    BOOL     _audioHeldBack;                // the packets being handed over waited behind a missing one
    NSMutableArray<NSData *> *_audioRequests;
    uint64_t _audioNacksSent, _audioNacksRefused;
    ManifoldWHEPAudioLoss _audioLossBefore;   // earlier sources'
    dispatch_source_t _audioTimer;          // one shot, set only while packets are held
    uint64_t _audioTimerAtNs;               // when it will fire; 0 = not set
    ManifoldWHEPAudioLoss _previousAudioLoss;  // the stats tick's

    /// Owned by the session, mutated ONLY under `_rtpLock`. The depacketizer itself is
    /// single-threaded by contract; the lock exists because the 1 Hz logger on main reads
    /// its counters while the network thread is writing them, and because `close` frees it
    /// while a callback may be in flight.
    ManifoldH264Depacketizer *_depacketizer;
    os_unfair_lock _rtpLock;

    /// Same ownership and lock as `_depacketizer`. Both exist until the first video packet says which codec it is; the
    /// other one then stays empty.
    ManifoldHEVCDepacketizer *_hevcDepacketizer;
    /// Each payload type's codec, Undecided for one that is neither's. Main fills it, under `_rtpLock`, before any media.
    ManifoldWHEPVideoCodec _codecOfPayloadType[128];
    ManifoldWHEPVideoCodec _videoCodec;     // under `_rtpLock`
    uint8_t  _videoPayloadType;             // the one in use, once decided. Under `_rtpLock`
    uint64_t _packetsBeforeCodec;           // of a payload type that is neither codec's. Under `_rtpLock`
    unsigned int _otherCodecRun;            // packets of the other codec since the last of ours. Under `_rtpLock`
    BOOL _loggedUndecidedCodec;             // main

    dispatch_queue_t _decodeQueue;

    /// Access units in flight between the network thread and the decode queue. Incremented
    /// on the network thread, decremented on the decode queue, so it must be atomic.
    _Atomic(int) _pendingAccessUnits;
    uint64_t _accessUnitsHandedOff;      // network thread, under _rtpLock
    uint64_t _accessUnitsDroppedBusy;    // network thread, under _rtpLock

    // ── The wait for a repair (Stage 3b), all under `_rtpLock` ──
    dispatch_source_t _holdTimer;        // one shot, set only while packets are held
    uint64_t _holdTimerAtNs;             // when it will fire; 0 = not set
    int      _accessUnitsThisCall;       // completed by the packet (or timer) being handled
    int      _releasedTogether;          // the decode queue's allowance for frames released from one wait
    NSMutableArray<NSData *> *_deferredNacks;   // non-nil only while the timer is being serviced

    dispatch_source_t _statsTimer;
    ManifoldH264DepacketizerStats _previousStats;
    uint64_t _previousHandedOff;
    uint64_t _previousDroppedBusy;
    NSDate *_rtpStartedAt;
    int _quietTicks;
    int _audioQuietTicks;
    int _pliRequests;                    // main thread only: log counter for PLIs actually sent
    NSTimeInterval _lastPliRequestedAt;  // main thread only: shared PLI throttle, 0 until first send
    BOOL _loggedOffMainPli;              // main thread only: one-shot guard for the off-main warning
    BOOL _loggedFirstPacket;
    BOOL _loggedParameterSets;
    BOOL _loggedFirstKeyframe;
    BOOL _loggedPayloadTypeMismatch;

    // ── NACK requester (network thread, under _rtpLock) ──
    uint64_t _nacksSentToWire;              // rtcSendMessage accepted it
    uint64_t _nackSendFailures;             // rtcSendMessage refused it
    unsigned int _consecutiveNackSendFailures;
    BOOL     _nackSendGivenUp;              // stop calling after a run of refusals; logged once
    BOOL     _loggedFirstNack;

    // ── Video RTCP, ours since step 4e-1 (see the block above @implementation) ──────────
    //
    // Video track thread only, written without a lock — plain statistics, read on main at close,
    // the same trade the counters above make. The RR interval priors are read and written on that
    // thread alone.
    uint64_t _videoRTCPSeen;                // every RTCP packet the video track delivered
    uint64_t _videoSRMatched;               // an SR for the video SSRC was in it
    uint64_t _videoSRNotOurs;               // SR(s) present, none for the video SSRC (audio's, via BUNDLE)
    uint64_t _videoSRBeforeSSRC;            // SR(s) present before any RTP latched the video SSRC
    uint32_t _rrExpectedPrior;              // RFC 3550 A.3 expected_prior
    int32_t  _rrLostPrior;                  // cumulative lost at the previous RR
    uint64_t _rrSent, _rrSendFailures;
    BOOL     _loggedFirstRR;

    // PLI — main thread only, like the throttle it sits behind — except `_lastKeyframeAtNs`,
    // which the network thread stamps when a keyframe access unit is emitted.
    uint64_t _pliSendFailures, _pliAnswered, _pliUnanswered;
    uint64_t _pliPendingSinceNs;            // 0 = no PLI awaiting its IDR
    int      _pliPendingNumber;
    uint64_t _pliAnswerMsMax, _pliAnswerMsTotal;
    _Atomic(uint64_t) _lastKeyframeAtNs;

#if DEBUG
    // ⚠️ DEBUG-ONLY VERIFICATION CONTROL — REMOVE BEFORE SHIP. MANIFOLD_DEBUG_PLI_EVERY_S=<n> in the
    // environment sends a PLI every n seconds from the stats tick, through -requestKeyframe (so the
    // 1 s throttle and the real send path are what is exercised). 0 / unset = off.
    int _debugPliEverySeconds;
    int _debugPliTicks;

    // NULL unless MANIFOLD_WHEP_DROP_PLAN is set. Main sets it before any media and clears it after the PeerConnection is gone.
    ManifoldWHEPDropRelay *_dropRelay;
#endif

    // Audio track thread only: the SSRC the audio SRs are matched against, latched from the first
    // audio RTP packet exactly as the depacketizer latches video's.
    uint32_t _audioSSRC;
    BOOL     _audioHaveSSRC;
    uint64_t _audioSRNotOurs;

#if MANIFOLD_WHEP_SR_PROBE
    // ── TEMPORARY INSTRUMENT: RTCP SR validation. See the block above @implementation. ──
    //
    // Written from libdatachannel's track threads (audio and video are DIFFERENT threads)
    // and read on main at close, so unlike the plain statistic counters above this state
    // genuinely needs a lock: the delta arithmetic reads six fields that must agree with
    // each other, and a torn read there produces a plausible wrong number rather than a
    // wrong log line.
    os_unfair_lock _srLock;
    BOOL     _srHaveAudio, _srHaveVideo;
    uint32_t _srAudioSSRC, _srVideoSSRC;
    uint64_t _srAudioNTP,  _srVideoNTP;        // 32.32 fixed point, wire format
    uint32_t _srAudioRTP,  _srVideoRTP;
    char     _srAudioCNAME[256], _srVideoCNAME[256];
    BOOL     _srAudioHaveCNAME, _srVideoHaveCNAME;
    uint64_t _srAudioCount, _srVideoCount;

    // T_a0 / T_v0 — the RAW RTP timestamps the two Swift unwrappers rebase to zero. They are
    // what makes delta expressible: video PTS 0 is T_v0 and audio PTS 0 is T_a0, so the
    // sender-clock distance between those two instants IS the per-session A/V offset.
    BOOL     _srHaveTa0, _srHaveTv0;
    uint32_t _srTa0, _srTv0;
    ManifoldWHEPEarliest _audioEarliest, _videoEarliest;   ///< Each on its own track's thread only.

    BOOL     _srFirstPairLogged;
    double   _srDeltaFirst;                    // delta at the first SR pair, seconds
    // Residual = delta(now) - delta(first pair). Zero if the two SRs share one clock.
    uint64_t _srResidualCount;
    double   _srResidualMin, _srResidualMax, _srResidualSum;
#endif
}

@synthesize decodeQueue = _decodeQueue;

+ (nullable instancetype)sessionWithStunServer:(nullable NSString *)stunServer
                                         error:(NSString *_Nullable *_Nullable)outError {
    ManifoldWebRTCEnsureInitialized();

    rtcConfiguration config;
    memset(&config, 0, sizeof(config));

    // No STUN server is a valid configuration: a WHEP server supplies its own candidates in
    // the answer, and host candidates plus those often suffice. Only populate the array when
    // one was actually configured. rtcCreatePeerConnection copies the strings, so the
    // autoreleased UTF8String backing only has to outlive the call below.
    const char *iceServers[1] = { NULL };
    if (stunServer.length > 0) {
        iceServers[0] = stunServer.UTF8String;
        config.iceServers = iceServers;
        config.iceServersCount = 1;
    }

    // We drive negotiation by hand — add both m-sections, then one explicit offer. This
    // only suppresses libdatachannel's *automatic re-offer* on returning to a stable
    // signaling state; addTrack never negotiates on its own. Belt and braces.
    config.disableAutoNegotiation = true;

    // NOTE ON BUNDLE: there is no bundle-policy setting to configure, at either API level.
    // libdatachannel has no un-bundled mode — Description::generateSdp always emits a single
    // `a=group:BUNDLE` over every m-line, always emits `a=rtcp-mux` per section, and always
    // runs one ICE transport. That is max-bundle behaviour, which is what a modern WHEP
    // server expects; it just isn't expressed as a knob. Do not go looking for one.

    int pc = rtcCreatePeerConnection(&config);
    if (pc <= 0) {
        if (outError) *outError = [NSString stringWithFormat:@"rtcCreatePeerConnection failed (%d)", pc];
        return nil;
    }

    ManifoldWHEPSession *session = [[self alloc] init];
    session->_pc = pc;
    session->_rtpLock = OS_UNFAIR_LOCK_INIT;
    session->_videoCodec = ManifoldWHEPVideoCodecUndecided;
#if DEBUG
    {
        const char *every = getenv("MANIFOLD_DEBUG_PLI_EVERY_S");
        session->_debugPliEverySeconds = every ? atoi(every) : 0;
        if (session->_debugPliEverySeconds > 0) {
            NSLog(@"[WHEP-PLI] ⚠️ DEBUG PLI TRIGGER ON — a PLI every %d s (MANIFOLD_DEBUG_PLI_EVERY_S). "
                  @"Verification control; remove before ship.", session->_debugPliEverySeconds);
        }
    }
#endif
#if MANIFOLD_WHEP_SR_PROBE
    session->_srLock = OS_UNFAIR_LOCK_INIT;
    session->_srResidualMin =  INFINITY;
    session->_srResidualMax = -INFINITY;
#endif

    NSLock *lock = ManifoldWHEPSessionsLock();
    [lock lock];
    [ManifoldWHEPSessions() setObject:session forKey:@(pc)];
    [lock unlock];

    rtcSetStateChangeCallback(pc, ManifoldWHEPStateChanged);
    rtcSetIceStateChangeCallback(pc, ManifoldWHEPIceStateChanged);
    rtcSetGatheringStateChangeCallback(pc, ManifoldWHEPGatheringStateChanged);
    // Deliberately NO rtcSetLocalCandidateCallback: this is a non-trickle client, and
    // trickling candidates out one at a time is exactly what we are avoiding.

    // Recvonly media goes on NOW, before any offer can be generated. Doing it here rather
    // than in generateRecvOnlyOffer… makes the ordering structural: there is no code path
    // that produces an offer without media lines.
    int videoTrack = rtcAddTrack(pc, kManifoldWHEPVideoMSection);
    int audioTrack = rtcAddTrack(pc, kManifoldWHEPAudioMSection);
    if (videoTrack <= 0 || audioTrack <= 0) {
        if (outError) *outError = [NSString stringWithFormat:
            @"failed to add recvonly media (video %d, audio %d)", videoTrack, audioTrack];
        [session close];
        return nil;
    }

    // ── Inbound video plumbing (step 3a) ─────────────────────────────────────────────
    session->_videoTrack = videoTrack;

    // NO MEDIA HANDLER IS CHAINED ON THIS TRACK, deliberately and permanently (step 4e-1).
    //
    // libdatachannel's RtcpReceivingSession used to be, for two jobs: absorbing the video RTCP
    // that rtcp-mux delivers here, and being the only route `rtcRequestKeyframe` had to the wire.
    // It absorbed the video SRs along with everything else, with no C API to read them. Manifold
    // now owns this track's RTCP: -ingestRTP: takes it before the depacketizer, reads the video SR,
    // and answers it with a Receiver Report; -requestKeyframe sends its own PLI. Both go out
    // through rtcSendMessage, the NACK's door. See the block above @implementation.
    // ⚠️ STATE THE WHOLE CHAIN, INCLUDING WHAT IS NOT IN IT.
    //
    // This line exists because "is NACK actually installed?" has been asked of a diagnostics
    // export three times and the export could not answer it. It can now.
    //
    // There is still no receive-side NACK generator to CHAIN. VERIFIED against the vendored
    // v0.24.5 headers and symbol table, and against upstream master: rtcpnackresponder.hpp is the
    // SEND side (it stores outgoing packets and replays them when a remote peer NACKs us), and no
    // rtcpnackrequester.hpp exists in any version. The five chainable handlers are
    // RtcpReceivingSession, RtcpSrReporter, RtcpNackResponder, PliHandler, RembHandler.
    //
    // The requester Manifold uses is therefore its own: the decision of what to ask for lives in
    // RTPReceiver.c, the RFC 4585 encoding in RTCPNack.c, and the arming
    // in -configureReceiversWithFormats:, which prints its own policy line once
    // the answer says whether the server agreed to `nack` at all.
    NSLog(@"[WHEP-BRIDGE] RTCP on track %d: no media handler chained — Manifold owns the video "
          @"RTCP | SR: read, matched by SSRC | RR: Manifold's own, one per video SR (RFC 3550 "
          @"§6.4.2) | PLI: Manifold's own (RFC 4585 §6.3.1) | NACK generator: Manifold's own "
          @"(libdatachannel has no receive-side requester to chain in any version)", videoTrack);

    session->_depacketizer = ManifoldH264DepacketizerCreate();
    if (!session->_depacketizer) {
        if (outError) *outError = @"failed to allocate the H.264 depacketizer";
        [session close];
        return nil;
    }
    // ── The network-thread → decode-queue handoff (step 3b) ─────────────────────────
    //
    // SERIAL, and that is the whole design: H.264 without B-frames decodes strictly in
    // order, so one queue both preserves order and gives the decoder a single thread it
    // never has to lock against. WITH_AUTORELEASE_POOL because each frame creates a
    // CMBlockBuffer + CMSampleBuffer, and a queue without a pool would hold every one of
    // them until the thread happened to drain.
    //
    // USER_INITIATED, not USER_INTERACTIVE: decode must keep up with the stream but must
    // not outrank the render thread it will eventually feed.
    dispatch_queue_attr_t decodeAttr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL, QOS_CLASS_USER_INITIATED, 0);
    session->_decodeQueue = dispatch_queue_create("com.graviton.manifold.whep.decode", decodeAttr);

    // For a stream that stops while packets are held: their deadline must not wait for the next packet. STRICT, because
    // a timer allowed to coalesce would spend the wait's margin.
    session->_holdTimer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT,
        dispatch_queue_create("com.graviton.manifold.whep.hold",
                              dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)));
    __weak ManifoldWHEPSession *weakSession = session;
    dispatch_source_set_event_handler(session->_holdTimer, ^{ [weakSession serviceHeldPackets]; });
    dispatch_source_set_timer(session->_holdTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(session->_holdTimer);

    session->_audioLock     = OS_UNFAIR_LOCK_INIT;
    session->_audioReceiver = ManifoldOpusRTPReceiverCreate(ManifoldWHEPOpusReady, (__bridge void *)session);
    session->_audioTimer    = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT,
        dispatch_queue_create("com.graviton.manifold.whep.audio-hold", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)));
    dispatch_source_set_event_handler(session->_audioTimer, ^{ [weakSession serviceHeldAudio]; });
    dispatch_source_set_timer(session->_audioTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(session->_audioTimer);

    ManifoldH264DepacketizerSetTimeLeftHandler(session->_depacketizer, ManifoldWHEPTimeLeft, (__bridge void *)session);
    ManifoldH264DepacketizerSetAccessUnitHandler(session->_depacketizer,
                                                 ManifoldWHEPAccessUnitReady,
                                                 (__bridge void *)session);
    session->_hevcDepacketizer = ManifoldHEVCDepacketizerCreate();
    if (!session->_hevcDepacketizer) {
        if (outError) *outError = @"failed to allocate the HEVC depacketizer";
        [session close];
        return nil;
    }
    ManifoldRTPReceiverSetTimeLeftHandler(ManifoldHEVCDepacketizerReceiver(session->_hevcDepacketizer),
                                          ManifoldWHEPTimeLeft, (__bridge void *)session);
    ManifoldHEVCDepacketizerSetAccessUnitHandler(session->_hevcDepacketizer, ManifoldWHEPHEVCAccessUnitReady,
                                                 (__bridge void *)session);
    NSLog(@"[WHEP-BRIDGE] offering H.265 (Main and Main 10) and H.264 — the first video packet's payload type decides "
          @"which one this session decodes");

    [lock lock];
    [ManifoldWHEPTrackSessions() setObject:session forKey:@(videoTrack)];
    // ⚠️ THE AUDIO TRACK MUST BE IN THIS TABLE TOO, and the failure mode if it is not is
    // maximally confusing: ManifoldWHEPAudioMessage would fire for every Opus packet, find no
    // session for its track id, and return — so audio would be silently discarded while the
    // logs said "audio accepted — expecting Opus on track N". The symptom reads as "the server
    // is not sending audio", which is the one conclusion that would send you to the wrong end
    // of the wire. Registered under the SAME lock acquisition as the video track so a callback
    // cannot observe one present and the other missing.
    [ManifoldWHEPTrackSessions() setObject:session forKey:@(audioTrack)];
    [lock unlock];

    rtcSetOpenCallback(videoTrack, ManifoldWHEPTrackOpen);
    rtcSetClosedCallback(videoTrack, ManifoldWHEPTrackClosed);
    rtcSetMessageCallback(videoTrack, ManifoldWHEPTrackMessage);

    session->_audioTrack = audioTrack;
    rtcSetMessageCallback(audioTrack, ManifoldWHEPAudioMessage);

    NSLog(@"[WHEP-BRIDGE] pc %d created — recvonly video (tr %d) + audio (tr %d), stun: %@",
          pc, videoTrack, audioTrack, stunServer.length > 0 ? stunServer : @"none");
    return session;
}

- (void)generateRecvOnlyOfferWithTimeout:(NSTimeInterval)timeout
                              completion:(void (^)(NSString *_Nullable, NSString *_Nullable))completion {
    NSAssert(NSThread.isMainThread, @"ManifoldWHEPSession must be driven from the main queue");
    if (_closed || _pc <= 0) { completion(nil, @"session is closed"); return; }
    if (self.offerCompletion) { completion(nil, @"an offer is already being generated"); return; }

    // Stored BEFORE setLocalDescription: gathering runs on another thread and can complete
    // before that call even returns.
    self.offerCompletion = completion;

    // This is the createOffer + setLocalDescription equivalent in one call, and it also
    // kicks off candidate gathering (auto-gathering is on by default).
    int rc = rtcSetLocalDescription(_pc, "offer");
    if (rc < 0) {
        self.offerCompletion = nil;
        completion(nil, [NSString stringWithFormat:@"rtcSetLocalDescription failed (%d)", rc]);
        return;
    }

    // Gathering can stall indefinitely — an unreachable STUN server being the usual cause.
    // Fail loudly instead of hanging with no output.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        void (^pending)(NSString *_Nullable, NSString *_Nullable) = strongSelf.offerCompletion;
        if (!pending) return;   // already delivered
        strongSelf.offerCompletion = nil;
        pending(nil, [NSString stringWithFormat:
            @"ICE gathering did not complete within %.0fs", timeout]);
    });
}

- (void)handleGatheringComplete {
    NSAssert(NSThread.isMainThread, @"gathering completion must be marshaled to main");
    if (_closed || _pc <= 0) return;

    void (^completion)(NSString *_Nullable, NSString *_Nullable) = self.offerCompletion;
    if (!completion) return;    // timed out, or no offer in flight
    self.offerCompletion = nil;

    // Two-pass read: a NULL buffer returns the size needed, including the terminator.
    int needed = rtcGetLocalDescription(_pc, NULL, 0);
    if (needed <= 0) {
        completion(nil, [NSString stringWithFormat:@"rtcGetLocalDescription size query failed (%d)", needed]);
        return;
    }
    char *buffer = malloc((size_t)needed);
    if (!buffer) { completion(nil, @"out of memory reading local description"); return; }

    int rc = rtcGetLocalDescription(_pc, buffer, needed);
    if (rc <= 0) {
        free(buffer);
        completion(nil, [NSString stringWithFormat:@"rtcGetLocalDescription failed (%d)", rc]);
        return;
    }
    NSString *sdp = [NSString stringWithUTF8String:buffer];
    free(buffer);

    if (sdp.length == 0) { completion(nil, @"local description was empty"); return; }
#if DEBUG
    if (ManifoldWHEPDropWanted()) sdp = ManifoldWHEPDropOffer(sdp);
#endif
    completion(sdp, nil);
}

- (BOOL)setRemoteAnswer:(NSString *)answerSDP
           videoFormats:(NSArray<ManifoldWHEPVideoFormat *> *)videoFormats
                  error:(NSString *_Nullable *_Nullable)outError {
    NSAssert(NSThread.isMainThread, @"ManifoldWHEPSession must be driven from the main queue");
    if (_closed || _pc <= 0) {
        if (outError) *outError = @"session is closed";
        return NO;
    }
    // Before the answer is applied: media can arrive the instant DTLS completes.
    [self configureReceiversWithFormats:videoFormats];
    os_unfair_lock_lock(&_audioLock);
    if (_audioReceiver) [self configureAudioReceiverLocked];
    os_unfair_lock_unlock(&_audioLock);
    NSLog(@"[WHEP-AUDIO] lost packets: resend requests %@; one still missing when it has to play is hidden",
          self.audioAcceptsNack ? @"ON (the server agreed)" : @"off (the server did NOT agree to `nack` for audio)");
#if DEBUG
    if (ManifoldWHEPDropWanted() && !_dropRelay) _dropRelay = ManifoldWHEPDropStart(&answerSDP, _codecOfPayloadType);
#endif
    int rc = rtcSetRemoteDescription(_pc, answerSDP.UTF8String, "answer");
    if (rc < 0) {
        if (outError) *outError = [NSString stringWithFormat:@"rtcSetRemoteDescription failed (%d)", rc];
        return NO;
    }

    [self resolveAudioNegotiationFromAnswer:answerSDP];
    [self startRTPStatsTimer];
    return YES;
}

#pragma mark - Inbound audio

/// Decide from the ANSWER whether audio will actually arrive, and dump the audio m-section.
///
/// ⚠️ THE VERBATIM DUMP IS HALF THE POINT. Until now the answer's audio section was never logged
/// anywhere — the Swift side dumps only `m=video` — so "is the server sending Opus?" could not be
/// answered from a diagnostics export at all, and the honest answer to it was "unknown". It is
/// logged here, next to the decision it drives, so the two cannot disagree.
///
/// A section is REJECTED when its port is 0 (RFC 3264 §6: the answerer zeroes the port to decline
/// an offered stream) or when it is absent from the answer entirely. `a=inactive` is also treated
/// as no audio: the server has agreed the section exists but will send nothing on it.
///
/// Parsed with componentsSeparatedByString:@"\n" rather than Swift's `.newlines`, deliberately:
/// NSString splits on UTF-16 code units, which is immune to the grapheme-cluster bug that made
/// the Swift-side dump report "0 line(s)" against an answer that plainly had content.
- (void)resolveAudioNegotiationFromAnswer:(NSString *)answerSDP {
    _audioNegotiated = NO;
    if (_audioTrack <= 0) return;

    NSMutableArray<NSString *> *section = [NSMutableArray array];
    BOOL inAudio = NO, sawSection = NO, portZero = NO, inactive = NO;
    for (NSString *raw in [answerSDP componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0) continue;
        if ([line hasPrefix:@"m="]) {
            inAudio = [line hasPrefix:@"m=audio"];
            if (!inAudio) continue;
            sawSection = YES;
            [section addObject:line];
            // "m=audio <port> ..." — a zero port is the answerer declining the stream.
            NSArray<NSString *> *parts = [line componentsSeparatedByString:@" "];
            if (parts.count >= 2 && [parts[1] isEqualToString:@"0"]) portZero = YES;
            continue;
        }
        if (!inAudio) continue;
        if ([line hasPrefix:@"a=inactive"]) inactive = YES;
        // Session-level secrets live above the first m=; these are the only per-section ones.
        if ([line hasPrefix:@"a=ice-ufrag"] || [line hasPrefix:@"a=ice-pwd"] ||
            [line hasPrefix:@"a=fingerprint"]) {
            NSRange colon = [line rangeOfString:@":"];
            [section addObject:[NSString stringWithFormat:@"%@:<redacted>",
                                colon.location == NSNotFound ? line
                                                             : [line substringToIndex:colon.location]]];
            continue;
        }
        [section addObject:line];
    }

    if (!sawSection) {
        NSLog(@"[WHEP-AUDIO] answer has NO m=audio section — this stream carries no audio");
        return;
    }
    NSLog(@"[WHEP-AUDIO] answer audio m-section, verbatim (%lu line(s)):\n  %@",
          (unsigned long)section.count, [section componentsJoinedByString:@"\n  "]);

    if (portZero || inactive) {
        NSLog(@"[WHEP-AUDIO] server DECLINED audio (%@) — this stream carries no audio",
              portZero ? @"port 0" : @"a=inactive");
        return;
    }
    _audioNegotiated = YES;
    NSLog(@"[WHEP-AUDIO] audio accepted — expecting Opus on track %d", _audioTrack);
    [self logAudioTrackBinding];
}

/// What libdatachannel ACTUALLY bound to the audio track after negotiation, read back from the
/// library rather than assumed from the m-section we offered.
///
/// ⚠️ THERE IS NO SETTER TO CONFIRM. libdatachannel exposes only
/// `rtcGetTrackPayloadTypesForCodec` — a GETTER. Payload types are not registered by an API call
/// on our side at all: they come from the SDP, and ours is the literal string
/// `kManifoldWHEPAudioMSection` ("a=rtpmap:111 opus/48000/2"), handed to `rtcAddTrack` verbatim.
/// So the question "did the binding call succeed" has no referent; the answerable question is
/// "what did the library end up with", which is what this logs.
///
/// If the PT list comes back empty, or the direction is not recvonly, the track exists but nothing
/// will route to it — and that is the distinction this line is here to make visible.
- (void)logAudioTrackBinding {
    if (_audioTrack <= 0) return;

    int pts[16] = {0};
    const int n = rtcGetTrackPayloadTypesForCodec(_audioTrack, "opus", pts, 16);
    NSMutableString *list = [NSMutableString string];
    for (int i = 0; i < n && i < 16; i++) [list appendFormat:@"%@%d", i ? @"," : @"", pts[i]];
    NSLog(@"[WHEP-AUDIO] track %d binding — rtcGetTrackPayloadTypesForCodec(\"opus\") → %d "
          @"(%@)", _audioTrack, n, n > 0 ? list : @"NONE — nothing will route to this track");

    char mid[64] = {0};
    if (rtcGetTrackMid(_audioTrack, mid, sizeof(mid)) >= 0) {
        NSLog(@"[WHEP-AUDIO] track %d mid=%s", _audioTrack, mid);
    }
    rtcDirection dir = RTC_DIRECTION_UNKNOWN;
    if (rtcGetTrackDirection(_audioTrack, &dir) >= 0) {
        NSLog(@"[WHEP-AUDIO] track %d direction=%d (2=recvonly)", _audioTrack, (int)dir);
    }
    char desc[2048] = {0};
    if (rtcGetTrackDescription(_audioTrack, desc, sizeof(desc)) >= 0) {
        NSLog(@"[WHEP-AUDIO] track %d NEGOTIATED description:\n  %@", _audioTrack,
              [[NSString stringWithUTF8String:desc]
                  stringByReplacingOccurrencesOfString:@"\n" withString:@"\n  "]);
    }
}

#pragma mark - Inbound video (step 3a)

/// Which codec each payload type is, and whether each codec's lost packets may be asked for, as the server's answer has
/// it (`WHEPVideoAnswer`). Main, before media.
///
/// ⚠️ NEVER FROM `rtcGetTrackDescription`, which is our own offer even after the answer is applied (docs/HEVC_WHEP_PLAN.md
/// §3 F4). Until Stage 4 this read it: the requester was armed whatever the server said, and H.264 on any number but the
/// one we offered was discarded.
///
/// ⚠️ NOTHING HERE CHOOSES THE CODEC. A server's answer was seen to be the same whichever codec it then sent (§3 F1).
- (void)configureReceiversWithFormats:(NSArray<ManifoldWHEPVideoFormat *> *)formats {
    const ManifoldRTPLossPolicy policy = ManifoldWHEPLossPolicy();
    ManifoldWHEPVideoFormat *h264 = nil, *hevc = nil;   // the first of each: the answer's own come before our numbers
    os_unfair_lock_lock(&_rtpLock);
    for (ManifoldWHEPVideoFormat *format in formats) {
        if (format.payloadType > 127) continue;
        _codecOfPayloadType[format.payloadType] = format.codec;
        if (format.codec == ManifoldWHEPVideoCodecHEVC) hevc = hevc ?: format; else h264 = h264 ?: format;
    }
    // ARM THE REQUESTER ONLY IF THE SERVER AGREED TO IT. `nack` and `nack pli` are different agreements and only the
    // first licenses this. With no sink installed the outstanding table still runs and every loss counter still means what
    // it says: what is switched on here is the ASKING, not the measurement.
    //
    // The payload type is set when the first packet names it (-decideCodec:payloadType:).
    if (_depacketizer) {
        ManifoldH264DepacketizerSetLossPolicy(_depacketizer, &policy);
        ManifoldH264DepacketizerSetNackRequestHandler(_depacketizer, h264.acceptsNack ? ManifoldWHEPNackReady : NULL,
                                                      (__bridge void *)self);
    }
    if (_hevcDepacketizer) {
        ManifoldRTPReceiver *receiver = ManifoldHEVCDepacketizerReceiver(_hevcDepacketizer);
        ManifoldRTPReceiverSetLossPolicy(receiver, &policy);
        ManifoldRTPReceiverSetNackRequestHandler(receiver, hevc.acceptsNack ? ManifoldWHEPNackReady : NULL,
                                                 (__bridge void *)self);
        ManifoldHEVCDepacketizerSetMaxDONDiff(_hevcDepacketizer, (unsigned int)hevc.maxDONDiff);
    }
    os_unfair_lock_unlock(&_rtpLock);

    // The whole loss-recovery policy on one line, because a diagnostics export that reports
    // `recovered=0` is unreadable without knowing what was asked for and how long we waited.
    NSString *(^nack)(ManifoldWHEPVideoFormat *) = ^(ManifoldWHEPVideoFormat *f) {
        return !f ? @"not in the answer" : f.acceptsNack ? @"ARMED (server agreed)" : @"off (server did NOT agree to `nack`)";
    };
    NSLog(@"[WHEP-RTP] loss recovery: nack if H.264 %@, if H.265 %@ | window %ums, first ask +%ums, "
          @"retry %ums ×%u, gaps >%u packets not requested, budget %u seq/s",
          nack(h264), nack(hevc),
          policy.recoveryWindowMs, policy.firstAskDelayMs,
          policy.retryIntervalMs, policy.maxRetries,
          policy.maxGapToRequest, policy.budgetSeqsPerSecond);

    // Stated separately from the policy line above because it describes the INSTRUMENT, not the
    // behaviour: changing it alters what we report about recovery, never what we do about it.
    NSLog(@"[WHEP-RTP] retransmit attribution: floor = RTT / %u. No MEDIA round trip is "
          @"obtainable on this transport (SR/DLSR runs the wrong way, libdatachannel has no RTCP "
          @"XR, and SRTP replay kills a self-probe) — the only source is the signaling POST, "
          @"always labeled COARSE. Without one there is NO floor and recoveries are counted as "
          @"`unattributed` rather than guessed into a bucket.",
          policy.attributionFloorRttDivisor);
    if (policy.controlGroupPerMille > 0)
    NSLog(@"[WHEP-RTP] ⚠️ NACK control arm ON (MANIFOLD_WHEP_NACK_CONTROL_PER_MILLE): %u per mille of declared-missing sequence numbers are "
          @"deliberately NOT requested. Their recoveries are late originals by construction, so "
          @"comparing the two arms' recovery rates is the only thing here that can show whether "
          @"asking achieves anything. Each one costs a frame.",
          policy.controlGroupPerMille);
}

/// Seed the round trip from the WHEP signalling POST, for the window before the first probe lands.
///
/// ⚠️ THE RAW MEASUREMENT IS PASSED THROUGH. The depacketizer owns the discount that accounts for
/// an HTTPS POST overstating a UDP media path; discounting here as well would double it.
- (void)setMeasuredSignallingRoundTripMs:(double)ms {
    if (ms <= 0 || !_depacketizer) return;
    os_unfair_lock_lock(&_rtpLock);
    ManifoldH264DepacketizerSeedSignallingRttUs(_depacketizer, (uint64_t)(ms * 1000.0));
    ManifoldRTPReceiverSeedSignallingRttUs(ManifoldHEVCDepacketizerReceiver(_hevcDepacketizer), (uint64_t)(ms * 1000.0));
    os_unfair_lock_unlock(&_rtpLock);
    NSLog(@"[WHEP-RTP] RTT seeded at %.1f ms from the signaling POST (COARSE — an HTTPS round "
          @"trip overstates the media path, and nothing better is obtainable — see "
          @"ManifoldRttSource).", ms);
}

- (void)sendNackForSequences:(const uint16_t *)seqs count:(unsigned int)count ssrc:(uint32_t)ssrc {
    // Network thread or the hold timer's queue, `_rtpLock` held, called from inside the depacketizer. Build and
    // hand off; no logging beyond the two one-shots below, and nothing that can block.
    if (_nackSendGivenUp || _videoTrack <= 0 || count == 0) return;
#if DEBUG
    if (_dropRelay) ManifoldWHEPDropNoteAsked(_dropRelay, ManifoldWHEPDropVideo, seqs, count);
#endif

    uint8_t packet[MANIFOLD_RTCP_NACK_MAX_BYTES];
    const size_t size = ManifoldRTCPBuildNack(packet, sizeof(packet), ssrc, seqs, count);
    if (size == 0) return;
    if (_deferredNacks) {   // the timer's: sent once the lock is released, see -serviceHeldPackets
        [_deferredNacks addObject:[NSData dataWithBytes:packet length:size]];
        return;
    }

    // ⚠️ REENTRANCY: this calls INTO libdatachannel from one of its own track callbacks, which
    // the note above the callbacks in this file warns against. It is safe here, and the reason is
    // specific rather than general: libdatachannel's RtcpReceivingSession, chained here until
    // step 4e-1, did exactly this — its `incoming` pushed RR and PLI straight to the transport
    // from inside the receive path, on this same thread. Our own RR (-sendReceiverReportFor…)
    // now reenters the same door the same way.
    const int rc = rtcSendMessage(_videoTrack, (const char *)packet, (int)size);

    if (rc >= 0) {
        _nacksSentToWire++;
        _consecutiveNackSendFailures = 0;
        if (!_loggedFirstNack) {
            _loggedFirstNack = YES;
            NSLog(@"[WHEP-RTP] first NACK accepted by the transport — %zu bytes, %u sequence "
                  @"number(s), ssrc 0x%08x. THIS is the evidence that a request left the "
                  @"machine; `recovered` and `reorder` are the same arrival counted twice and "
                  @"cannot establish it.", size, count, ssrc);
        }
        return;
    }

    _nackSendFailures++;
    _consecutiveNackSendFailures++;
    if (!_loggedFirstNack) {
        _loggedFirstNack = YES;
        // ⚠️ NOT THE RECVONLY GUARD ANY MORE. impl::Track::outgoing (src/impl/track.cpp) refuses a
        // message on a RecvOnly track unless it is typed Message::Control, and stock v0.24.5 types
        // outgoing RTCP that way only when NO media handler is chained. Until step 4e-1 one was
        // (RtcpReceivingSession, for PLI), which is what scripts/patches/libdatachannel-recvonly-
        // rtcp.patch exists to work around. Since 4e-1 the video track has no handler, so even an
        // unpatched archive passes NACK, RR and PLI. A refusal here now means the track or its
        // DTLS-SRTP transport is not open — rtcSendMessage's own failure, not the direction rule.
        NSLog(@"[WHEP-RTP] NACK REFUSED BY THE TRANSPORT (rc %d). No media handler is chained on "
              @"the video track, so libdatachannel's recvonly rule does not apply; the track or its "
              @"transport is not open. The requester and every counter below keep measuring; "
              @"nothing is reaching the wire.", rc);
    }

    // A requester that cannot reach the wire should cost one log line, not one refused call per
    // missing packet for the rest of the session.
    static const unsigned int kMaxConsecutiveNackSendFailures = 8;
    if (_consecutiveNackSendFailures >= kMaxConsecutiveNackSendFailures && !_nackSendGivenUp) {
        _nackSendGivenUp = YES;
        NSLog(@"[WHEP-RTP] NACK sending disabled after %u consecutive refusals — the loss "
              @"counters keep running, the requests stop.", _consecutiveNackSendFailures);
    }
}

#if MANIFOLD_WHEP_SR_PROBE

/// One Sender Report, from either track's network thread. Records it, and once BOTH SSRCs
/// have reported and both rebase origins are known, computes the per-session A/V offset.
///
///     delta = [ ntp_a + (T_a0 - rtp_a)/48000 ] - [ ntp_v + (T_v0 - rtp_v)/90000 ]
///
/// In words: the sender-clock time of the first audio packet minus the sender-clock time of
/// the first video frame. Those two instants are what the receiver currently treats as
/// simultaneous — `RTPTimestampUnwrapper` rebases video to zero at its first access unit and
/// `WHEPAudioReceiver.unwrap` rebases audio to zero at its first packet — so delta IS the
/// error, and nothing in the app measures it today.
///
/// ⚠️ NOT APPLIED. Logged only. See the block above @implementation.
///
/// ⚠️ THE NTP DIFFERENCE IS TAKEN IN FIXED POINT, BEFORE ANY CONVERSION TO DOUBLE. NTP
/// seconds-since-1900 is ~3.9e9; a double holds that with about 1 us of resolution left, so
/// converting each value first and subtracting afterwards would put microseconds of noise
/// into the very residual this probe exists to read at sub-millisecond scale. Subtracted as
/// int64 in the wire's own 32.32 format the difference is exact.
///
/// ⚠️ THE TWO SRs ARE PAIRED "LATEST OF EACH", NOT BY ARRIVAL. They arrive a few hundred
/// milliseconds apart and each one re-states its own stream's mapping, so pairing the newest
/// of each is correct for a sender whose two RTP clocks are one clock — which is exactly the
/// hypothesis under test. If the residual walks, that is the finding, not a pairing artefact:
/// a pairing artefact would be bounded by the inter-SR gap and would not accumulate.
- (void)srProbeNoteSR:(const ManifoldRTCPSenderReport *)info isAudio:(BOOL)isAudio {
    os_unfair_lock_lock(&_srLock);

    if (isAudio) {
        _srAudioSSRC = info->ssrc; _srAudioNTP = info->ntp; _srAudioRTP = info->rtp;
        _srAudioCount++;
        if (info->haveCNAME && !_srAudioHaveCNAME) {
            strlcpy(_srAudioCNAME, info->cname, sizeof(_srAudioCNAME));
            _srAudioHaveCNAME = YES;
        }
    } else {
        _srVideoSSRC = info->ssrc; _srVideoNTP = info->ntp; _srVideoRTP = info->rtp;
        _srVideoCount++;
        if (info->haveCNAME && !_srVideoHaveCNAME) {
            strlcpy(_srVideoCNAME, info->cname, sizeof(_srVideoCNAME));
            _srVideoHaveCNAME = YES;
        }
    }

    if (!isAudio) _srHaveVideo = YES; else _srHaveAudio = YES;

    const BOOL ready = _srHaveAudio && _srHaveVideo && _srHaveTa0 && _srHaveTv0;
    double delta = 0, residual = 0;

    // ── LOG-ONLY SNAPSHOT ──────────────────────────────────────────────────────────────
    //
    // Everything below to the matching #endif exists solely to feed the lines at the bottom of
    // this method, so it is compiled out with them. Declaring these unconditionally cost 15
    // -Wunused-variable warnings in Release, which is the compiler correctly pointing out that
    // the work had no consumer.
    //
    // It is taken UNDER THE LOCK on purpose: the other track's thread can overwrite its half
    // between here and the log call, and the one line that documents how Δ was derived must show
    // the values Δ was actually derived from.
#if DEBUG || MANIFOLD_TELEMETRY
    const BOOL     firstForThisSSRC = isAudio ? (_srAudioCount == 1) : (_srVideoCount == 1);
    const uint64_t aCount  = _srAudioCount, vCount = _srVideoCount;
    const uint32_t ssrc    = info->ssrc,    rtp    = info->rtp;
    const uint64_t ntp     = info->ntp;
    const BOOL     haveTa0 = _srHaveTa0,    haveTv0 = _srHaveTv0;
    const uint32_t aSSRC = _srAudioSSRC, vSSRC = _srVideoSSRC;
    const uint32_t aRTP  = _srAudioRTP,  vRTP  = _srVideoRTP;
    const uint64_t aNTP  = _srAudioNTP,  vNTP  = _srVideoNTP;
    const uint32_t Ta0   = _srTa0,       Tv0   = _srTv0;
    char   aCname[256] = {0}, vCname[256] = {0};
    BOOL   aHaveCname = _srAudioHaveCNAME, vHaveCname = _srVideoHaveCNAME;
    strlcpy(aCname, _srAudioCNAME, sizeof(aCname));
    strlcpy(vCname, _srVideoCNAME, sizeof(vCname));
    BOOL   firstPair = NO;
#endif

    if (ready) {
        const int64_t ntpDiffFixed = (int64_t)(_srAudioNTP - _srVideoNTP);
        const double  ntpDiff = (double)ntpDiffFixed / 4294967296.0;
        const double  aOff = (double)(int32_t)(_srTa0 - _srAudioRTP) / 48000.0;
        const double  vOff = (double)(int32_t)(_srTv0 - _srVideoRTP) / 90000.0;
        delta = ntpDiff + aOff - vOff;

        if (!_srFirstPairLogged) {
            _srFirstPairLogged = YES;
            _srDeltaFirst = delta;
#if DEBUG || MANIFOLD_TELEMETRY
            firstPair = YES;
#endif
        } else {
            residual = delta - _srDeltaFirst;
            _srResidualCount++;
            _srResidualSum += residual;
            if (residual < _srResidualMin) _srResidualMin = residual;
            if (residual > _srResidualMax) _srResidualMax = residual;
        }
    }
    os_unfair_lock_unlock(&_srLock);

#if DEBUG || MANIFOLD_TELEMETRY
    if (firstForThisSSRC) {
        MD_SR_LOG(@"[WHEP-SR] %@ SR #1 — ssrc=%u  ntp=0x%016llx (%@)  rtp=%u  cname=%@",
              isAudio ? @"AUDIO" : @"VIDEO", ssrc, ntp, ManifoldWHEPFormatNTP(ntp), rtp,
              info->haveCNAME ? [NSString stringWithFormat:@"\"%s\"", info->cname]
                              : @"(absent — legal under a=rtcp-rsize)");
    }

    if (firstPair) {
        MD_SR_LOG(@"[WHEP-SR] ✅ FIRST PAIR — Δ = %+.3f ms   ⚠️ COMPUTED, NOT APPLIED (presentation "
              @"unchanged). This is how far the first audio packet sits from the first video "
              @"frame on the SENDER's clock, i.e. the per-session lip-sync error.",
              delta * 1000.0);
        MD_SR_LOG(@"[WHEP-SR]    audio ssrc=%u T_a0=%u rtp_a=%u ntp_a=0x%016llx | "
              @"video ssrc=%u T_v0=%u rtp_v=%u ntp_v=0x%016llx",
              aSSRC, Ta0, aRTP, aNTP, vSSRC, Tv0, vRTP, vNTP);
        MD_SR_LOG(@"[WHEP-SR]    cnames: audio=%@ video=%@ → %@",
              aHaveCname ? [NSString stringWithFormat:@"\"%s\"", aCname] : @"(none)",
              vHaveCname ? [NSString stringWithFormat:@"\"%s\"", vCname] : @"(none)",
              (aHaveCname && vHaveCname)
                  ? (strcmp(aCname, vCname) == 0
                        ? @"SAME — RFC 3550 declares these two streams synchronizable"
                        : @"DIFFERENT — the sender does NOT declare these synchronizable")
                  : @"UNKNOWN (no SDES seen; reduced-size RTCP)");
    } else if (ready && ManifoldWebRTCIsLiveVerbose()) {
        // Per SR pair: MANIFOLD_LIVE_VERBOSE=1 only (batch B). The residual is still accumulated above, and
        // the session verdict reports its min/mean/max.
        MD_SR_LOG(@"[WHEP-SR] a#%llu v#%llu  Δ = %+.3f ms  residual = %+.3f ms vs first pair",
              aCount, vCount, delta * 1000.0, residual * 1000.0);
    } else if (!haveTa0 || !haveTv0) {
        MD_SR_LOG(@"[WHEP-SR] %@ SR #%llu — holding: %@ not seen yet",
              isAudio ? @"AUDIO" : @"VIDEO", isAudio ? aCount : vCount,
              !haveTa0 ? (!haveTv0 ? @"T_a0 and T_v0" : @"T_a0") : @"T_v0");
    }
#endif
}

/// Session verdict, printed on the way out. This is the line the probe exists to produce.
- (void)srProbeLogSummary {
    // Logging end to end: in a configuration that cannot emit, there is nothing here to do and
    // the lock is not taken at all.
#if DEBUG || MANIFOLD_TELEMETRY
    os_unfair_lock_lock(&_srLock);
    const uint64_t aCount = _srAudioCount, vCount = _srVideoCount, n = _srResidualCount;
    const double   first  = _srDeltaFirst;
    const double   rmin   = _srResidualMin, rmax = _srResidualMax;
    const double   rmean  = n ? _srResidualSum / (double)n : 0.0;
    const BOOL     paired = _srFirstPairLogged;
    const uint64_t vRtcp  = _videoRTCPSeen;
    char aCname[256] = {0}, vCname[256] = {0};
    strlcpy(aCname, _srAudioCNAME, sizeof(aCname));
    strlcpy(vCname, _srVideoCNAME, sizeof(vCname));
    const BOOL bothCnames = _srAudioHaveCNAME && _srVideoHaveCNAME;
    os_unfair_lock_unlock(&_srLock);

    if (aCount == 0 && vCount == 0) {
        MD_SR_LOG(@"[WHEP-SR] session summary — NO SENDER REPORTS SEEN AT ALL (audio 0, video 0). "
              @"That is the finding, not a missing instrument.");
        return;
    }
    if (!paired) {
        MD_SR_LOG(@"[WHEP-SR] session summary — %llu audio SR, %llu video SR (video RTCP packets "
              @"seen: %llu), but NEVER A PAIR with both rebase origins known, so no Δ was "
              @"computable.", aCount, vCount, vRtcp);
        return;
    }
    const double spread = (n ? (rmax - rmin) : 0.0) * 1000.0;
    MD_SR_LOG(@"[WHEP-SR] session summary — Δ(first pair) = %+.3f ms | %llu audio SR, %llu video SR "
          @"(video RTCP packets seen: %llu) | residual over %llu later pair(s): "
          @"min %+.3f max %+.3f mean %+.3f ms, SPREAD %.3f ms | cnames %@ | VERDICT: %@",
          first * 1000.0, aCount, vCount, vRtcp, n,
          n ? rmin * 1000.0 : 0.0, n ? rmax * 1000.0 : 0.0, rmean * 1000.0, spread,
          bothCnames ? (strcmp(aCname, vCname) == 0 ? @"SAME" : @"DIFFERENT") : @"unknown",
          n == 0 ? @"NOT ENOUGH PAIRS — one pair cannot show drift"
                 : (spread < 1.0
                        ? @"the two SRs behave as ONE SENDER CLOCK (spread < 1 ms) — an "
                           "NTP-based alignment is sound on this server"
                        : @"⚠️ the two SRs DO NOT hold a common clock at sub-millisecond scale — "
                           "an NTP-based alignment would drift; read the per-pair lines"));
#endif
}

/// One media packet of a track, on that track's thread. Reports the previous second's earliest packet when a new second starts.
- (void)notePacketArrival:(ManifoldWHEPEarliest *)e rtp:(uint32_t)rtp clock:(int64_t)clock isAudio:(BOOL)isAudio {
    const uint64_t now = ManifoldWHEPNowNs();
    if (e->have && now - e->startNs >= NSEC_PER_SEC) {
        void (^sink)(BOOL, uint32_t, uint64_t) = self.onEarliestPacket;   // atomic read
        if (sink) sink(isAudio, e->rtp, e->hostNs);
        e->have = NO;
    }
    // Earlier for its timestamp than the earliest so far: it came less later than its timestamp is.
    const int64_t later = (int64_t)(now - e->hostNs), stamped = (int64_t)(int32_t)(rtp - e->rtp) * (int64_t)NSEC_PER_SEC / clock;
    if (!e->have) *e = (ManifoldWHEPEarliest){ .have = YES, .rtp = rtp, .hostNs = now, .startNs = now };
    else if (later < stamped) { e->rtp = rtp; e->hostNs = now; }
}

/// Every SR matched to our SSRC, to the Swift fit (step 4e-2). The origins are read under the probe's
/// lock — they are written on the two track threads — and the block is called outside it.
- (void)deliverSenderReport:(const ManifoldRTCPSenderReport *)info isAudio:(BOOL)isAudio {
    void (^sink)(ManifoldWHEPSenderReport) = self.onSenderReport;   // atomic read
    if (!sink) return;
    ManifoldWHEPSenderReport report = { .isAudio = isAudio, .ntp = info->ntp, .rtp = info->rtp };
    os_unfair_lock_lock(&_srLock);
    report.haveAudioOrigin = _srHaveTa0; report.audioOrigin = _srTa0;
    report.haveVideoOrigin = _srHaveTv0; report.videoOrigin = _srTv0;
    os_unfair_lock_unlock(&_srLock);
    sink(report);
}

#endif // MANIFOLD_WHEP_SR_PROBE

/// One video RTCP packet, on the video track thread. Reads the SR for OUR SSRC, answers it with a
/// Receiver Report, and feeds the log-only Δ probe. Everything else in the packet (the server's
/// own RR, SDES, BYE, feedback) is counted with it and otherwise ignored, as RtcpReceivingSession
/// ignored it.
- (void)ingestVideoRTCP:(const uint8_t *)packet length:(size_t)length {
    const uint64_t arrivalNs = ManifoldWHEPNowNs();
#if DEBUG && MANIFOLD_WHEP_SR_PROBE
    const uint64_t rxWallNs = ManifoldWHEPWallNs(), rxHostNs = ManifoldWHEPHostNs();
#endif
    _videoRTCPSeen++;

    ManifoldRTPReception rx;
    os_unfair_lock_lock(&_rtpLock);
    [self copyReceptionLocked:&rx];
    os_unfair_lock_unlock(&_rtpLock);

    ManifoldRTCPSenderReport sr;
    if (!rx.haveSSRC) {
        // Nothing to match against until the first RTP packet latches the SSRC. Counted, not
        // guessed: taking an unmatched SR here is exactly the "first SR wins" bug.
        ManifoldRTCPFindSenderReport(packet, length, 0, &sr);
        if (sr.senderReportsSeen > 0) _videoSRBeforeSSRC++;
        return;
    }
    if (!ManifoldRTCPFindSenderReport(packet, length, rx.ssrc, &sr)) {
        if (sr.senderReportsSeen > 0) _videoSRNotOurs++;
        return;
    }
    _videoSRMatched++;

    [self sendReceiverReportForSR:&sr reception:&rx srArrivalNs:arrivalNs];

#if MANIFOLD_WHEP_SR_PROBE
    // Deliberately after the RR: the probe logs, and the RR's DLSR should not include a log call.
#if DEBUG
    ManifoldWHEPLogSRRaw(NO, &sr, rxWallNs, rxHostNs);
#endif
    [self srProbeNoteSR:&sr isAudio:NO];
    [self deliverSenderReport:&sr isAudio:NO];
#endif
}

/// RFC 3550 §6.4.2, one report block about the video source, sent through rtcSendMessage.
///
/// CADENCE MATCHES WHAT libdatachannel DID: one RR per received video SR, sent immediately.
/// RtcpReceivingSession::incoming called pushRR on every SR it saw — which, on a BUNDLEd track,
/// included the AUDIO SRs a compound packet carried, reported against whichever SSRC it had
/// latched last. This sends one per SR for the video SSRC only.
///
/// What changed in the block itself, field by field, against the library's:
///   * extended highest seq — real (cycles + highest). The library wrote 0 into the sequence
///     field and its `mMaxSeq` into the cycles field.
///   * cumulative lost / fraction — from the depacketizer's loss accounting. The library's base
///     sequence number stayed 0 unless its probation path ran, which it never entered.
///   * jitter — RFC 3550 A.8 at 90 kHz. The library sent 0.
///   * LSR — middle 32 bits of this SR's NTP, as before. DLSR — measured. The library sent 0.
- (void)sendReceiverReportForSR:(const ManifoldRTCPSenderReport *)sr
                      reception:(const ManifoldRTPReception *)rx
                    srArrivalNs:(uint64_t)srArrivalNs {
    if (_videoTrack <= 0 || !rx->haveSeq) return;

    // RFC 3550 A.3, interval since the previous RR.
    const uint32_t expectedInterval = rx->expected - _rrExpectedPrior;
    const int64_t  lostInterval     = (int64_t)rx->cumulativeLost - (int64_t)_rrLostPrior;
    _rrExpectedPrior = rx->expected;
    _rrLostPrior     = rx->cumulativeLost;

    ManifoldRTCPReportBlock block = {
        .ssrc               = rx->ssrc,
        .fractionLost       = ManifoldRTCPFractionLost(expectedInterval, lostInterval),
        .cumulativeLost     = rx->cumulativeLost,
        .extendedHighestSeq = rx->extendedHighestSeq,
        .jitter             = rx->jitter,
        .lastSR             = ManifoldRTCPCompactNTP(sr->ntp),
        .delaySinceLastSR   = 0,
    };
    uint8_t rr[MANIFOLD_RTCP_RR_ONE_BLOCK_BYTES];
    // DLSR last, as close to the send as the build allows.
    block.delaySinceLastSR = ManifoldRTCPDelaySinceSR(ManifoldWHEPNowNs() - srArrivalNs);
    const size_t size = ManifoldRTCPBuildReceiverReport(rr, sizeof(rr), rx->ssrc, &block);
    if (size == 0) return;

    // Reentrancy: the same door, and the same reasoning, as -sendNackForSequences:.
    const int rc = rtcSendMessage(_videoTrack, (const char *)rr, (int)size);
    if (rc >= 0) _rrSent++; else _rrSendFailures++;

    if (!_loggedFirstRR) {
        _loggedFirstRR = YES;
        MD_RTCP_LOG(@"[WHEP-RR] first Receiver Report %@ — ssrc 0x%08x, ext seq %u, lost %d "
                    @"(fraction %u/256), jitter %u (90 kHz), LSR 0x%08x, DLSR %u/65536 s%@",
                    rc >= 0 ? @"sent" : @"REFUSED", rx->ssrc, block.extendedHighestSeq,
                    block.cumulativeLost, block.fractionLost, block.jitter, block.lastSR,
                    block.delaySinceLastSR,
                    rc >= 0 ? @"" : [NSString stringWithFormat:@" (rc %d)", rc]);
    }
}

- (void)ingestRTP:(const uint8_t *)packet length:(size_t)length {
    // THE VIDEO TRACK'S RTCP, taken before the depacketizer (which would count it in
    // `packetsRTCP` and drop it). RFC 5761 §4: PT 72–76 in the RTP header position is RTCP.
    if (length >= 2 && (packet[0] >> 6) == 2) {
        const uint8_t pt = packet[1] & 0x7Fu;
        if (pt >= 72 && pt <= 76) {
            [self ingestVideoRTCP:packet length:length];
            return;
        }
    }
    // libdatachannel's track thread. See the callback comment above: no hop, no logging.
    if (length >= 12 && (packet[0] >> 6) == 2 && _codecOfPayloadType[packet[1] & 0x7Fu] != ManifoldWHEPVideoCodecUndecided) {
        [self notePacketArrival:&_videoEarliest rtp:ManifoldWHEPTimestamp(packet) clock:90000 isAudio:NO];
    }
    os_unfair_lock_lock(&_rtpLock);
    _accessUnitsThisCall = 0;
    if (length >= 12 && (packet[0] >> 6) == 2) {
        const uint8_t pt = packet[1] & 0x7Fu;
        const ManifoldWHEPVideoCodec codec = _codecOfPayloadType[pt];
        if (_videoCodec == ManifoldWHEPVideoCodecUndecided) {
            // A payload type that is neither codec's (a retransmission or padding stream) decides nothing.
            if (codec == ManifoldWHEPVideoCodecUndecided) _packetsBeforeCodec++; else [self decideCodec:codec payloadType:pt];
        } else if (pt == _videoPayloadType) {
            _otherCodecRun = 0;
        } else if (codec != ManifoldWHEPVideoCodecUndecided) {
            [self noteOtherCodec:codec payloadType:pt];
        }
    }
    if (_videoCodec == ManifoldWHEPVideoCodecHEVC) {
        ManifoldRTPReceiverSubmit(ManifoldHEVCDepacketizerReceiver(_hevcDepacketizer), packet, length);
    } else if (_videoCodec == ManifoldWHEPVideoCodecH264 && _depacketizer) {
        ManifoldH264DepacketizerSubmitRTP(_depacketizer, packet, length);
    }
    [self setHoldTimerLocked];
    os_unfair_lock_unlock(&_rtpLock);
}

/// Sets the timer for the held packets' deadline, or the next request for a missing one. `_rtpLock` held. Does nothing
/// when nothing is held, which without loss is always; a timer already set for sooner is left to look again.
- (void)setHoldTimerLocked {
    const uint64_t delay = _videoCodec == ManifoldWHEPVideoCodecHEVC
        ? ManifoldRTPReceiverServiceDelayNs(ManifoldHEVCDepacketizerReceiver(_hevcDepacketizer))
        : ManifoldH264DepacketizerServiceDelayNs(_depacketizer);
    if (delay == 0) return;
    const uint64_t at = ManifoldWHEPNowNs() + delay;
    if (_holdTimerAtNs != 0 && _holdTimerAtNs <= at) return;
    _holdTimerAtNs = at;
    dispatch_source_set_timer(_holdTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay), DISPATCH_TIME_FOREVER, 0);
}

/// The hold timer's queue. Requests made here are sent after the lock is released: this is not libdatachannel's thread,
/// so holding our lock while taking one of its own could meet its thread doing the opposite.
- (void)serviceHeldPackets {
    NSMutableArray<NSData *> *requests = [NSMutableArray array];
    os_unfair_lock_lock(&_rtpLock);
    _holdTimerAtNs       = 0;
    _accessUnitsThisCall = 0;
    _deferredNacks       = requests;
    if (_videoCodec == ManifoldWHEPVideoCodecHEVC) {
        ManifoldRTPReceiverService(ManifoldHEVCDepacketizerReceiver(_hevcDepacketizer));
    } else {
        ManifoldH264DepacketizerService(_depacketizer);
    }
    _deferredNacks = nil;
    [self setHoldTimerLocked];
    const int track = _depacketizer ? _videoTrack : 0;   // closed: nothing left to ask
    os_unfair_lock_unlock(&_rtpLock);

    if (track <= 0 || requests.count == 0) return;
    uint64_t sent = 0;
    for (NSData *request in requests) {
        if (rtcSendMessage(track, (const char *)request.bytes, (int)request.length) >= 0) sent++;
    }
    os_unfair_lock_lock(&_rtpLock);
    _nacksSentToWire  += sent;
    _nackSendFailures += requests.count - sent;
    os_unfair_lock_unlock(&_rtpLock);
}

/// Network thread, `_rtpLock` held: the first video packet whose payload type is a codec's.
- (void)decideCodec:(ManifoldWHEPVideoCodec)codec payloadType:(uint8_t)payloadType {
    _videoCodec = codec;
    [self usePayloadType:payloadType];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_closed) return;
        NSLog(@"[WHEP-RTP] codec: %@ — the first video packet is payload type %d",
              codec == ManifoldWHEPVideoCodecHEVC ? @"HEVC" : @"H.264", payloadType);
        if (strongSelf.onVideoCodec) strongSelf.onVideoCodec(codec);
    });
}

/// Network thread, `_rtpLock` held: the active receiver takes this payload type and drops every other.
- (void)usePayloadType:(uint8_t)payloadType {
    _videoPayloadType = payloadType;
    _otherCodecRun    = 0;
    if (_videoCodec == ManifoldWHEPVideoCodecHEVC) {
        ManifoldRTPReceiverSetPayloadType(ManifoldHEVCDepacketizerReceiver(_hevcDepacketizer), payloadType);
    } else {
        ManifoldH264DepacketizerSetPayloadType(_depacketizer, payloadType);
    }
}

/// Network thread, `_rtpLock` held: a packet with another payload type that is also a codec's, which the receiver will
/// count and drop. A run of them with none of ours between is the sender having changed, not a stray.
- (void)noteOtherCodec:(ManifoldWHEPVideoCodec)codec payloadType:(uint8_t)payloadType {
    static const unsigned int kRun = 8;
    if (++_otherCodecRun != kRun) return;
    const BOOL same = codec == _videoCodec;
    if (same) [self usePayloadType:payloadType];   // the same codec under another of its numbers: nothing to restart
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_closed) return;
        NSLog(@"[WHEP-RTP] the sender moved to %@ on payload type %d mid-session%@",
              codec == ManifoldWHEPVideoCodecHEVC ? @"HEVC" : @"H.264", payloadType, same ? @" — following it" : @"");
        if (!same && strongSelf.onVideoCodecChange) strongSelf.onVideoCodecChange(codec);
    });
}

/// The active codec's reception. `_rtpLock` held.
- (void)copyReceptionLocked:(ManifoldRTPReception *)rx {
    if (_videoCodec == ManifoldWHEPVideoCodecHEVC) {
        ManifoldRTPReceiverCopyReception(ManifoldHEVCDepacketizerReceiver(_hevcDepacketizer), rx);
    } else {
        ManifoldH264DepacketizerCopyReception(_depacketizer, rx);
    }
}

/// The audio track's thread; no hop, no logging. Sender Reports are taken here; media goes through OpusRTPReceiver, which
/// hands the packets back in order (-deliverOpus:…).
- (void)ingestAudioRTP:(const uint8_t *)packet length:(size_t)length {
    if (length < 12) { _audioMalformed++; return; }

    const uint8_t version = (packet[0] >> 6) & 0x03;
    if (version != 2) { _audioMalformed++; return; }

    // RFC 5761 §4: RTCP multiplexed onto the same transport is told apart by the payload-type
    // field falling in 72–76. No media handler is chained on this track to absorb it, so it lands
    // here and must be counted separately rather than parsed as a media packet.
    const uint8_t payloadType = packet[1] & 0x7F;
    if (payloadType >= 72 && payloadType <= 76) {
        _audioRTCP++;
#if MANIFOLD_WHEP_SR_PROBE
        // Previously this line was the end of the road for every Sender Report the server
        // sent us — counted, and dropped unparsed. The counter is kept (the stats line reads
        // it); what is new is that the SR's contents now reach the probe.
        //
        // MATCHED BY SSRC (step 4e-1). Under BUNDLE a compound carrying the video SR reaches this
        // callback too, and before 4e-1 the first SR in the packet was taken whatever its SSRC.
        // Until the first audio RTP packet latches the SSRC there is nothing to match, and the SR
        // is skipped: RFC 3550 senders only report after sending, so that is a reordering case.
#if DEBUG
        const uint64_t rxWallNs = ManifoldWHEPWallNs(), rxHostNs = ManifoldWHEPHostNs();
#endif
        ManifoldRTCPSenderReport info;
        if (!_audioHaveSSRC) return;
        if (!ManifoldRTCPFindSenderReport(packet, length, _audioSSRC, &info)) {
            if (info.senderReportsSeen > 0) _audioSRNotOurs++;
            return;
        }
#if DEBUG
        ManifoldWHEPLogSRRaw(YES, &info, rxWallNs, rxHostNs);
#endif
        [self srProbeNoteSR:&info isAudio:YES];
        // To the SR line (step 4e-2), whose first pair opens the anchor gate's SR half (§2.7).
        // Behaviour, not logging, so it is outside the telemetry gate: compiled into Release.
        [self deliverSenderReport:&info isAudio:YES];
#endif
        return;
    }

    const uint32_t ssrc = ((uint32_t)packet[8] << 24) | ((uint32_t)packet[9] << 16)
                        | ((uint32_t)packet[10] << 8) | (uint32_t)packet[11];
    if (!_audioHaveSSRC) {
        // First SSRC wins, as for video. It is the key the audio SRs are matched against.
        _audioSSRC = ssrc;
        _audioHaveSSRC = YES;
    }

    [self notePacketArrival:&_audioEarliest rtp:ManifoldWHEPTimestamp(packet) clock:48000 isAudio:YES];

    // Order, loss, requests and the wait for a repair are RTPReceiver's, as for video (OpusRTPReceiver.h).
    NSMutableArray<NSData *> *requests = nil;
    os_unfair_lock_lock(&_audioLock);
    if (_audioReceiver) {
        // The receiver keeps to one source and one payload type. The sound has always followed a sender that changes either: two
        // packets in a row from a new source (RFC 3550 §6.2.1's probation, shortened) start a new receiver.
        if (!_audioReceiverHasSource) { _audioReceiverSSRC = ssrc; _audioReceiverHasSource = YES; }
        if (ssrc == _audioReceiverSSRC) {
            _audioOtherSourceRun = 0;
        } else if (++_audioOtherSourceRun >= 2) {
            [self restartAudioReceiverForSSRC:ssrc];
        }
        ManifoldRTPReceiver *core = ManifoldOpusRTPReceiverCore(_audioReceiver);
        ManifoldRTPReceiverSetPayloadType(core, payloadType);
        _audioHeldBack = ManifoldRTPReceiverServiceDelayNs(core) != 0;
        ManifoldRTPReceiverSubmit(core, packet, length);
        _audioHeldBack = NO;
        requests = [self finishAudioPassLocked];
    }
    os_unfair_lock_unlock(&_audioLock);
    [self sendAudioRequests:requests];
}

/// `_audioLock` held: a new source, so nothing held for the old one is coming. Its counts are kept.
- (void)restartAudioReceiverForSSRC:(uint32_t)ssrc {
    ManifoldRTPReceiverFlush(ManifoldOpusRTPReceiverCore(_audioReceiver));
    _audioLossBefore = [self audioLossLocked];
    ManifoldOpusRTPReceiver *fresh = ManifoldOpusRTPReceiverCreate(ManifoldWHEPOpusReady, (__bridge void *)self);
    if (!fresh) return;
    ManifoldOpusRTPReceiverDestroy(_audioReceiver);
    _audioReceiver       = fresh;
    _audioReceiverSSRC   = ssrc;
    _audioOtherSourceRun = 0;
    [self configureAudioReceiverLocked];
}

/// `_audioLock` held. How long a missing packet can be waited for is decided by when it has to play (`timeLeftForAudio`).
- (void)configureAudioReceiverLocked {
    ManifoldRTPReceiver *core = ManifoldOpusRTPReceiverCore(_audioReceiver);
    ManifoldRTPLossPolicy policy = ManifoldRTPDefaultLossPolicy();
    // A server that does not resend can still deliver out of order, but nothing else is coming: 100 ms, not the whole queue.
    if (!self.audioAcceptsNack) policy.recoveryWindowMs = 100;
    ManifoldRTPReceiverSetLossPolicy(core, &policy);
    ManifoldRTPReceiverSetNackRequestHandler(core, self.audioAcceptsNack ? ManifoldWHEPAudioNackReady : NULL,
                                             (__bridge void *)self);
    ManifoldRTPReceiverSetTimeLeftHandler(core, ManifoldWHEPAudioTimeLeft, (__bridge void *)self);
}

/// Inside Submit or Service, `_audioLock` held: one packet in its turn.
- (void)deliverOpus:(const uint8_t *)opus length:(size_t)length timestamp:(uint32_t)timestamp lostBefore:(unsigned int)lostBefore {
    _audioPackets++; _audioBytes += length;
    void (^sink)(NSData *, uint32_t, NSUInteger, BOOL) = self.onAudioPacket;   // atomic read
    if (!sink) return;
#if MANIFOLD_WHEP_SR_PROBE
    // T_a0 — captured HERE, past the `!sink` guard, because this is the first packet the
    // Swift receiver will actually see and therefore the one its unwrapper rebases to zero.
    // Capturing before the guard would latch a packet that never reached the axis it defines.
    if (!_srHaveTa0) {
        os_unfair_lock_lock(&_srLock);
        if (!_srHaveTa0) { _srTa0 = timestamp; _srHaveTa0 = YES; }
        os_unfair_lock_unlock(&_srLock);
    }
#endif
    sink([NSData dataWithBytes:opus length:length], timestamp, lostBefore, _audioHeldBack);
}

/// Inside Submit or Service, `_audioLock` held. Kept, and sent once the lock is released (-sendAudioRequests:).
- (void)requestAudioSequences:(const uint16_t *)seqs count:(unsigned int)count ssrc:(uint32_t)ssrc {
#if DEBUG
    if (_dropRelay) ManifoldWHEPDropNoteAsked(_dropRelay, ManifoldWHEPDropAudio, seqs, count);
#endif
    uint8_t packet[MANIFOLD_RTCP_NACK_MAX_BYTES];
    const size_t size = ManifoldRTCPBuildNack(packet, sizeof(packet), ssrc, seqs, count);
    if (size == 0) return;
    if (!_audioRequests) _audioRequests = [NSMutableArray array];
    [_audioRequests addObject:[NSData dataWithBytes:packet length:size]];
}

/// `_audioLock` held, after Submit or Service: the requests it made, with the timer set for what is still held.
- (nullable NSMutableArray<NSData *> *)finishAudioPassLocked {
    const uint64_t delay = ManifoldRTPReceiverServiceDelayNs(ManifoldOpusRTPReceiverCore(_audioReceiver));
    if (delay != 0) {
        const uint64_t at = ManifoldWHEPNowNs() + delay;
        if (_audioTimerAtNs == 0 || at < _audioTimerAtNs) {
            _audioTimerAtNs = at;
            dispatch_source_set_timer(_audioTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay), DISPATCH_TIME_FOREVER, 0);
        }
    }
    NSMutableArray<NSData *> *requests = _audioRequests;
    _audioRequests = nil;
    return requests;
}

/// The audio timer's queue: a wait that is over, or a request that is due, with no packet to bring it about.
- (void)serviceHeldAudio {
    os_unfair_lock_lock(&_audioLock);
    _audioTimerAtNs = 0;
    NSMutableArray<NSData *> *requests = nil;
    if (_audioReceiver) {
        _audioHeldBack = YES;
        ManifoldRTPReceiverService(ManifoldOpusRTPReceiverCore(_audioReceiver));
        _audioHeldBack = NO;
        requests = [self finishAudioPassLocked];
    }
    os_unfair_lock_unlock(&_audioLock);
    [self sendAudioRequests:requests];
}

/// No lock held. libdatachannel lets RTCP out on a receive-only track, as it does the video's.
- (void)sendAudioRequests:(nullable NSArray<NSData *> *)requests {
    const int track = _audioTrack;
    if (track <= 0 || requests.count == 0) return;
    uint64_t sent = 0;
    for (NSData *request in requests) {
        if (rtcSendMessage(track, (const char *)request.bytes, (int)request.length) >= 0) sent++;
    }
    os_unfair_lock_lock(&_audioLock);
    _audioNacksSent    += sent;
    _audioNacksRefused += requests.count - sent;
    os_unfair_lock_unlock(&_audioLock);
}

- (BOOL)audioNegotiated { return _audioNegotiated; }

/// `_audioLock` held.
- (ManifoldWHEPAudioLoss)audioLossLocked {
    ManifoldWHEPAudioLoss loss = _audioLossBefore;
    if (!_audioReceiver) return loss;
    ManifoldRTPReceiverStats stats;
    ManifoldRTPReceiverCopyStats(ManifoldOpusRTPReceiverCore(_audioReceiver), &stats);
    loss.gaps      += stats.seqGaps;
    loss.missing   += stats.packetsLost;
    loss.inTime    += stats.packetsRepairedInTime;
    loss.givenUp   += ManifoldOpusRTPReceiverGivenUp(_audioReceiver);
    loss.tooLate   += stats.packetsTooLateToPlace;
    loss.asked     += stats.nackSeqsRequested;
    loss.malformed += stats.packetsMalformed;
    loss.waitUsMax  = MAX(loss.waitUsMax, stats.holdFilledUsMax);
    return loss;
}

- (ManifoldWHEPAudioLoss)audioLoss {
    os_unfair_lock_lock(&_audioLock);
    const ManifoldWHEPAudioLoss loss = [self audioLossLocked];
    os_unfair_lock_unlock(&_audioLock);
    return loss;
}

- (nullable NSString *)audioStatsSummary {
    if (!_audioNegotiated) return _audioTrack > 0 ? @"audio: m-section not accepted by the server — stream carries no audio" : nil;
    const ManifoldWHEPAudioLoss loss = [self audioLoss];
    return [NSString stringWithFormat:
            @"audio: %llu packet(s), %llu byte(s), %llu seq gap(s), %llu RTCP, %llu malformed · %llu missing = %llu came in time "
            @"(longest wait %.0f ms) + %llu given up + %lld pending · %llu too late or twice, dropped · resend requests %@, "
            @"%llu sent for %llu packet(s), %llu refused",
            _audioPackets, _audioBytes, loss.gaps, _audioRTCP, _audioMalformed + loss.malformed,
            loss.missing, loss.inTime, (double)loss.waitUsMax / 1000.0, loss.givenUp,
            (long long)(loss.missing - loss.inTime - loss.givenUp), loss.tooLate,
            self.audioAcceptsNack ? @"on" : @"OFF (the server did not agree to them)",
            _audioNacksSent, loss.asked, _audioNacksRefused];
}

/// Network thread, `_rtpLock` held, called from inside the depacketizer. Everything here is
/// a copy and a dispatch — no decode, no CoreMedia, no logging.
- (void)enqueueAccessUnit:(const ManifoldH264AccessUnit *)accessUnit {
    void (^handler)(NSData *, NSData *_Nullable, NSData *_Nullable, BOOL, BOOL, uint32_t) =
        self.onVideoAccessUnit;   // atomic property: safe to read from this thread
    if (!handler || accessUnit->size == 0) return;

    if (![self admitAccessUnitWithTimestamp:accessUnit->rtpTimestamp keyframe:accessUnit->keyframe]) return;

    NSData *avcc = [NSData dataWithBytes:accessUnit->data length:accessUnit->size];
    NSData *sps  = accessUnit->sps ? [NSData dataWithBytes:accessUnit->sps length:accessUnit->spsSize] : nil;
    NSData *pps  = accessUnit->pps ? [NSData dataWithBytes:accessUnit->pps length:accessUnit->ppsSize] : nil;
    const BOOL     changed   = accessUnit->parameterSetsChanged;
    const BOOL     keyframe  = accessUnit->keyframe;
    const uint32_t timestamp = accessUnit->rtpTimestamp;

    // The block retains `handler`, so a decoder torn down mid-flight stays alive until the
    // last queued frame has run. That is deliberate: the alternative is a use-after-free.
    dispatch_async(_decodeQueue, ^{
        handler(avcc, sps, pps, changed, keyframe, timestamp);
        atomic_fetch_sub_explicit(&self->_pendingAccessUnits, 1, memory_order_relaxed);
    });
}

/// The same for HEVC. Network thread, `_rtpLock` held.
- (void)enqueueHEVCAccessUnit:(const ManifoldHEVCAccessUnit *)accessUnit {
    void (^handler)(ManifoldWHEPHEVCAccessUnit *) = self.onHEVCAccessUnit;   // atomic, likewise
    if (!handler || accessUnit->contents.size == 0) return;
    if (![self admitAccessUnitWithTimestamp:accessUnit->rtpTimestamp keyframe:accessUnit->keyframe]) return;

    ManifoldWHEPHEVCAccessUnit *copy = [[ManifoldWHEPHEVCAccessUnit alloc] initWithAccessUnit:accessUnit];
    dispatch_async(_decodeQueue, ^{
        handler(copy);
        atomic_fetch_sub_explicit(&self->_pendingAccessUnits, 1, memory_order_relaxed);
    });
}

/// What both codecs do before an access unit goes to the decode queue: shed it if the queue is behind, and
/// otherwise stamp it. NO means shed. A YES has counted it as pending: the caller must dispatch it.
- (BOOL)admitAccessUnitWithTimestamp:(uint32_t)timestamp keyframe:(BOOL)keyframe {
    // BACKPRESSURE. dispatch_async has no bound, so a decoder that falls behind would grow
    // the queue until memory ran out. Shed non-keyframes instead — a dropped P-frame costs
    // one glitch, a dropped IDR costs everything until the next one, so keyframes always go
    // through however deep the backlog is.
    //
    // Frames released together from a wait are not a backlog the decoder caused, so they are allowed on top, until
    // the queue is back under the limit.
    static const int kMaxPendingAccessUnits = 8;
    const int pending = atomic_load_explicit(&_pendingAccessUnits, memory_order_relaxed);
    if (++_accessUnitsThisCall > 1) _releasedTogether++;
    else if (pending < kMaxPendingAccessUnits) _releasedTogether = 0;
    if (pending >= kMaxPendingAccessUnits + _releasedTogether && !keyframe) {
        _accessUnitsDroppedBusy++;
        return NO;
    }
    if (keyframe) atomic_store_explicit(&_lastKeyframeAtNs, ManifoldWHEPNowNs(), memory_order_relaxed);

#if MANIFOLD_WHEP_SR_PROBE
    // T_v0 — the first access unit HANDED OFF, not the first RTP packet seen. The Swift
    // unwrapper rebases on what it receives, and the shed above can discard an access unit
    // before it ever gets there, so this is the only point where the two agree.
    if (!_srHaveTv0) {
        os_unfair_lock_lock(&_srLock);
        if (!_srHaveTv0) { _srTv0 = timestamp; _srHaveTv0 = YES; }
        os_unfair_lock_unlock(&_srLock);
    }
#endif

    _accessUnitsHandedOff++;
    atomic_fetch_add_explicit(&_pendingAccessUnits, 1, memory_order_relaxed);
    return YES;
}

- (ManifoldH264DepacketizerStats)snapshotStats {
    ManifoldH264DepacketizerStats stats;
    os_unfair_lock_lock(&_rtpLock);
    if (_videoCodec == ManifoldWHEPVideoCodecHEVC) {
        ManifoldHEVCDepacketizerStats hevc;
        ManifoldHEVCDepacketizerCopyStats(_hevcDepacketizer, &hevc);
        stats = ManifoldWHEPStatsFromHEVC(&hevc);
    } else {
        ManifoldH264DepacketizerCopyStats(_depacketizer, &stats);
    }
    os_unfair_lock_unlock(&_rtpLock);
    return stats;
}

- (void)startRTPStatsTimer {
    NSAssert(NSThread.isMainThread, @"stats timer must be created on main");
    if (_statsTimer || _closed) return;

    _rtpStartedAt = [NSDate date];
    _statsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_statsTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                              NSEC_PER_SEC, NSEC_PER_SEC / 10);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_statsTimer, ^{ [weakSelf logRTPStatsTick]; });
    dispatch_resume(_statsTimer);
}

/// The step-3a checkpoint, once a second on main. Counts are per-interval; the cumulative
/// totals go out at teardown via -rtpStatsSummary.
- (void)logRTPStatsTick {
    NSAssert(NSThread.isMainThread, @"stats logging must run on main");
    const ManifoldH264DepacketizerStats now = [self snapshotStats];
    const ManifoldH264DepacketizerStats was = _previousStats;
    _previousStats = now;

    // Before the early return below: a PLI's verdict must not wait for video to resume.
    [self resolvePendingPli];
#if DEBUG
    if (_dropRelay) ManifoldWHEPDropLog(_dropRelay, false);
    // ⚠️ DEBUG-ONLY VERIFICATION CONTROL — REMOVE BEFORE SHIP. See `_debugPliEverySeconds`.
    if (_debugPliEverySeconds > 0 && ++_debugPliTicks % _debugPliEverySeconds == 0) {
        if ([self requestKeyframe]) {
            NSLog(@"[WHEP-PLI] DEBUG trigger — PLI #%d requested (MANIFOLD_DEBUG_PLI_EVERY_S=%d)",
                  _pliRequests, _debugPliEverySeconds);
        }
    }
#endif

    // ── STAGE 1 OF THE AUDIO CHAIN: ARE OPUS PACKETS ARRIVING AT ALL? ────────────────────
    //
    // ⚠️ LOGGED BEFORE THE VIDEO EARLY-RETURN BELOW, DELIBERATELY. That return fires whenever no
    // VIDEO arrived this tick, and audio is a different question on a different m-line — gating
    // one on the other is how "is the server sending Opus?" became unanswerable.
    //
    // Unconditional, including the zero case: `audio: 0 packet(s)` is the single most useful line
    // in this whole path, because it separates "never arrived" from "arrived and died downstream"
    // in one glance. `audioStatsSummary` existed for exactly this and was never called from
    // anywhere, so none of these counters had ever reached a log.
    //
    // Batch B (docs/TEST_HOOK_AUDIT.md §11): every second with MANIFOLD_LIVE_VERBOSE=1. Without it, only
    // the zero case logs, every 5 s while it lasts, like `no RTP` below: that is the line that matters.
    if (_audioTrack > 0 || _audioNegotiated) {
        const uint64_t audioDelta = _audioPackets - _previousAudioPackets;
        _previousAudioPackets = _audioPackets;
        _audioQuietTicks = audioDelta == 0 ? _audioQuietTicks + 1 : 0;
        if (ManifoldWebRTCIsLiveVerbose() || (_audioQuietTicks > 0 && _audioQuietTicks % 5 == 0)) {
            NSLog(@"[WHEP-AUDIO] rtp — %llu pkt/s · %@", audioDelta, [self audioStatsSummary]);
        }
        // In every build, and only when a packet went missing: what became of each one.
        const ManifoldWHEPAudioLoss loss = [self audioLoss], was = _previousAudioLoss;
        if (loss.missing != was.missing || loss.inTime != was.inTime || loss.givenUp != was.givenUp || loss.tooLate != was.tooLate) {
            NSLog(@"[WHEP-AUDIO] loss — %+lld missing, %+lld came in time, %+lld given up, %+lld too late · session: %llu missing, "
                  @"%llu in time, %llu given up, %llu too late",
                  (long long)(loss.missing - was.missing), (long long)(loss.inTime - was.inTime),
                  (long long)(loss.givenUp - was.givenUp), (long long)(loss.tooLate - was.tooLate),
                  loss.missing, loss.inTime, loss.givenUp, loss.tooLate);
            _previousAudioLoss = loss;
        }
    }

    os_unfair_lock_lock(&_rtpLock);
    const uint64_t handedOff = _accessUnitsHandedOff, droppedBusy = _accessUnitsDroppedBusy;
    const BOOL hevc = _videoCodec == ManifoldWHEPVideoCodecHEVC;
    const uint64_t undecidedPackets = _videoCodec == ManifoldWHEPVideoCodecUndecided ? _packetsBeforeCodec : 0;
    os_unfair_lock_unlock(&_rtpLock);
    if (undecidedPackets > 0 && !_loggedUndecidedCodec) {
        _loggedUndecidedCodec = YES;
        NSLog(@"[WHEP-RTP] WARNING: %llu video packet(s) and none of H.265's or H.264's payload type — "
              @"no codec decided, so nothing is decoded yet", undecidedPackets);
    }
    const uint64_t handedOffDelta = handedOff - _previousHandedOff;
    const uint64_t droppedBusyDelta = droppedBusy - _previousDroppedBusy;
    _previousHandedOff = handedOff;
    _previousDroppedBusy = droppedBusy;

#define MD_DELTA(field) (now.field - was.field)

    if (MD_DELTA(rtp.packetsReceived) == 0) {
        // Silence is a result too, but it does not need a line every second.
        if (++_quietTicks % 5 == 0) {
            NSLog(@"[WHEP-RTP] no RTP for %ds — transport is up but the server is not sending "
                  @"(or the video m-line was rejected)", _quietTicks);
        }
        return;
    }
    _quietTicks = 0;

    if (!_loggedFirstPacket) {
        _loggedFirstPacket = YES;
        NSLog(@"[WHEP-RTP] first RTP packet after %.2fs — ssrc 0x%08x, pt %d",
              [NSDate.date timeIntervalSinceDate:_rtpStartedAt], now.rtp.ssrc, now.rtp.payloadType);
    }
    if (!_loggedParameterSets && now.spsSize > 0 && now.ppsSize > 0) {
        _loggedParameterSets = YES;
        if (hevc) {
            NSLog(@"[WHEP-RTP] HEVC parameter sets captured — SPS %zu bytes, %zu PPS", now.spsSize, now.ppsSize);
        } else {
            NSLog(@"[WHEP-RTP] parameter sets captured — SPS %zu bytes, PPS %zu bytes "
                  @"(held out-of-band for the format description in step 3b)", now.spsSize, now.ppsSize);
        }
    }
    if (!_loggedFirstKeyframe && now.keyframes > 0) {
        _loggedFirstKeyframe = YES;
        NSLog(@"[WHEP-RTP] first keyframe access unit assembled");
    }
    if (!_loggedPayloadTypeMismatch && MD_DELTA(rtp.packetsWrongPayloadType) > 0 && MD_DELTA(rtp.packetsAccepted) == 0) {
        _loggedPayloadTypeMismatch = YES;
        NSLog(@"[WHEP-RTP] WARNING: every packet this interval had an unexpected payload type. "
              @"Expected %d. The answer probably selected a codec we are not depacketizing.",
              now.rtp.payloadType);
    }

    // The per-second line: MANIFOLD_LIVE_VERBOSE=1 only (batch B). Every line below it is an event and always logs.
    if (ManifoldWebRTCIsLiveVerbose()) NSLog(@"[WHEP-RTP] +%.0fs  frames=%llu (key=%llu, skipped=%llu)  NALs: SPS=%llu PPS=%llu IDR=%llu slice=%llu "
          @"SEI=%llu  |  pkts=%llu seqGaps=%llu declaredLost=%llu reorder=%llu  |  "
          @"recovered=%llu stillMissing=%llu outstanding=%llu  |  "
          @"nacks=%llu (seqs=%llu)  |  "
          @"FU-A rx=%llu reassembled=%llu dropped=%llu  |  handoff=%llu shed=%llu",
          [NSDate.date timeIntervalSinceDate:_rtpStartedAt],
          MD_DELTA(accessUnits), MD_DELTA(keyframes), MD_DELTA(accessUnitsIncomplete),
          MD_DELTA(nalSPS), MD_DELTA(nalPPS), MD_DELTA(nalIDR), MD_DELTA(nalSlice), MD_DELTA(nalSEI),
          MD_DELTA(rtp.packetsReceived), MD_DELTA(rtp.seqGaps), MD_DELTA(rtp.packetsLost), MD_DELTA(rtp.packetsReordered),
          MD_DELTA(rtp.packetsRecovered), MD_DELTA(rtp.packetsStillMissing), now.rtp.packetsOutstanding,
          MD_DELTA(rtp.nacksSent), MD_DELTA(rtp.nackSeqsRequested),
          MD_DELTA(fuaPackets), MD_DELTA(fuaReassembled), MD_DELTA(fuaDropped),
          handedOffDelta, droppedBusyDelta);

    // A repair that was waited for and used, or not. Seconds with no loss say nothing.
    if (MD_DELTA(rtp.holdWaitsFilled) || MD_DELTA(rtp.holdWaitsExpired) || MD_DELTA(rtp.holdGapsNotWaited)) {
        NSLog(@"[WHEP-RTP]   repairs: %llu gap(s) filled in time (avg %llu ms), %llu given up when the frame came due, "
              @"%llu not waited for", MD_DELTA(rtp.holdWaitsFilled),
              MD_DELTA(rtp.holdWaitsFilled) ? MD_DELTA(rtp.holdFilledUsTotal) / MD_DELTA(rtp.holdWaitsFilled) / 1000 : 0,
              MD_DELTA(rtp.holdWaitsExpired), MD_DELTA(rtp.holdGapsNotWaited));
    }

    // ── THE WINDOW WAS THE LIMIT, NOT THE LINK ───────────────────────────────────────
    //
    // Its own line, and worded for whoever reads a support export rather than for us. A packet
    // counted here was asked for, was sent, and ARRIVED — after we had already given up on it.
    // That is a setting being too tight, and the user is the one who picked the setting. Without
    // this line the only symptom is a picture breaking up with loss counters identical to a link
    // that genuinely dropped the packets, and no reason at all to suspect the latency preset.
    if (MD_DELTA(rtp.packetsLateAfterGiveUp) > 0) {
        NSLog(@"[WHEP-RTP]   WINDOW TOO TIGHT: %llu packet(s) arrived AFTER being written off "
              @"(worst %llu ms late so far, against a %u ms recovery window). These were not "
              @"lost — they came back and we had stopped waiting. A longer cushion catches them; "
              @"a shorter one loses more.",
              MD_DELTA(rtp.packetsLateAfterGiveUp), now.rtp.lateAfterGiveUpUsMax / 1000,
              ManifoldRTPDefaultLossPolicy().recoveryWindowMs);
    }

    // ── FRAMES WE KNEW WERE SHORT AND DID NOT SUBMIT ─────────────────────────────────
    //
    // Its own line, and worded for whoever reads a support export. These are NOT errors and the
    // line says so explicitly, because the counter sits next to `errors=` in the decode log and
    // will otherwise be read as one. The frame was skipped BEFORE the decoder saw it, on the
    // evidence of a sequence gap; the picture holds for one extra tick and nothing else happens.
    if (MD_DELTA(accessUnitsIncomplete) > 0) {
        NSLog(@"[WHEP-RTP]   SKIPPED %llu incomplete frame(s) (%llu interior, %llu head, %llu tail; "
              @"%llu would have been keyframes). NOT decode errors — these were never submitted. "
              @"A frame missing a slice decodes to a visibly wrong band, which in a color review "
              @"tool is worse than no frame at all, so the previous frame is held instead.",
              MD_DELTA(accessUnitsIncomplete), MD_DELTA(accessUnitsIncompleteInterior),
              MD_DELTA(accessUnitsIncompleteHead), MD_DELTA(accessUnitsIncompleteTail),
              MD_DELTA(keyframesIncomplete));
    }

    // A SKIPPED KEYFRAME is the one skip that costs more than a frame: every picture after it
    // references an IDR the decoder never received. Ask for another. Same shared 1 s floor as
    // every other trigger, and raised HERE, on the main-thread stats tick, so requestKeyframe's
    // main-only invariant holds without a hop. Non-key skips deliberately do NOT ask — the
    // decoder's own error path is what decides whether the reference chain actually broke, and
    // a PLI per loss event would force a keyframe roughly once a second on a lossy link.
    if (MD_DELTA(keyframesIncomplete) > 0) {
        if ([self requestKeyframe]) {
            NSLog(@"[WHEP-RTP]   %llu keyframe(s) skipped as incomplete — PLI %d sent to replace them",
                  MD_DELTA(keyframesIncomplete), _pliRequests);
        }
    }

    // A gap too wide to be worth requesting is handed to the keyframe path by design — see
    // BURSTS AND STORMS, mechanism 3. The hand-off happens HERE, on the 1 Hz tick, rather than
    // from the depacketizer, so that the main-thread-only invariant on requestKeyframe holds.
    if (MD_DELTA(rtp.nackGapsTooLarge) > 0) {
        if ([self requestKeyframe]) {
            NSLog(@"[WHEP-RTP]   %llu gap(s) too wide to be worth requesting — PLI %d sent instead",
                  MD_DELTA(rtp.nackGapsTooLarge), _pliRequests);
        }
    }

    if (MD_DELTA(rtp.nackSeqsSuppressedByRate) > 0 || MD_DELTA(rtp.outstandingOverflow) > 0) {
        NSLog(@"[WHEP-RTP]   requester governors bit: %llu sequence number(s) never asked for "
              @"(rate ceiling), %llu tracking slot(s) lost to overflow",
              MD_DELTA(rtp.nackSeqsSuppressedByRate), MD_DELTA(rtp.outstandingOverflow));
    }

    if (droppedBusyDelta > 0) {
        NSLog(@"[WHEP-RTP]   BACKPRESSURE: shed %llu access unit(s) — the decode queue is not "
              @"keeping up with the stream", droppedBusyDelta);
    }

    // Anything below is an anomaly, not a rate, so it only prints when it happens.
    if (MD_DELTA(rtp.packetsMalformed) || MD_DELTA(nalUnsupported) || MD_DELTA(rtp.packetsRTCP) ||
        MD_DELTA(rtp.packetsWrongSSRC) || MD_DELTA(rtp.accessUnitsByTimestamp) || MD_DELTA(accessUnitsOversize)) {
        NSLog(@"[WHEP-RTP]   anomalies: malformed=%llu unsupportedPacketType=%llu rtcpInRtp=%llu "
              @"otherSsrc=%llu auClosedByTimestamp=%llu auOversize=%llu",
              MD_DELTA(rtp.packetsMalformed), MD_DELTA(nalUnsupported), MD_DELTA(rtp.packetsRTCP),
              MD_DELTA(rtp.packetsWrongSSRC), MD_DELTA(rtp.accessUnitsByTimestamp), MD_DELTA(accessUnitsOversize));
    }

    // Joining mid-GOP is the normal case for a live stream: slices decode into nothing until
    // an IDR arrives. Ask for one. No lifetime cap now — the shared throttle in requestKeyframe
    // bounds the rate, and a cap here would go silent for the rest of the session after an early
    // burst. requestKeyframe owns the _pliRequests count and logs its own failures, so we only
    // announce an actual send (a throttled request returns NO and stays quiet).
    //
    // BEHAVIOR CHANGE, DELIBERATE: dropping the old `_pliRequests < 3` cap means that on a
    // connection where a keyframe NEVER arrives, this now retries indefinitely (once per 1 s
    // tick, while slices keep coming) instead of giving up after three attempts. That is
    // correct: a sender that starts its keyframe late, or an SFU slow to forward the PLI
    // upstream, should still be served rather than left frozen forever. The 250 ms throttle in
    // requestKeyframe bounds the worst case — combined with the client's ~0.5 Hz backstop the
    // steady-state ask is ~1.5 PLI/s, and the throttle caps it at 4 PLI/s no matter how the
    // triggers overlap.
    if (now.keyframes == 0 && now.nalSlice > 0) {
        if ([self requestKeyframe]) {
            NSLog(@"[WHEP-RTP] slices but no keyframe yet — PLI request %d sent", _pliRequests);
        }
    }

#undef MD_DELTA
}

- (BOOL)requestKeyframe {
    // INVARIANT: main thread only, and it is load-bearing. Every PLI trigger funnels here — the
    // two 1 Hz stats-timer triggers already run on main, and the new decode-error trigger
    // (WHEPVideoDecoder.onNeedsKeyframe, which fires on the decode queue) hops to main via
    // DispatchQueue.main.async before calling. That single-thread invariant is what lets the
    // throttle state below be a plain ivar with no lock, and lets the _closed / _videoTrack
    // reads observe the same teardown state -close writes on main.
    //
    // NOT enforced with NSAssert: Profile and Release do NOT define NS_BLOCK_ASSERTIONS (see
    // project.yml GCC_PREPROCESSOR_DEFINITIONS), so an assert would be live in both the build we
    // measure on and the build testers run. The thing being guarded — a PLI request off main —
    // is benign (at worst a torn read of the throttle timestamp or a redundant PLI), and
    // trapping to prevent it would crash a live review session. So the check is non-fatal:
    // warn once, then proceed.
    if (!NSThread.isMainThread && !_loggedOffMainPli) {
        _loggedOffMainPli = YES;
        NSLog(@"[WHEP] WARNING: requestKeyframe called off the main thread — proceeding, but the "
              @"PLI throttle expects main-only access (see the invariant in DataChannelBridge.m)");
    }
    if (_closed || _videoTrack <= 0) return NO;

    // ── ONE shared time-based throttle for ALL PLI paths ─────────────────────────────────
    // A minimum interval between PLIs, NOT a lifetime cap. The old policy (_pliRequests < 3
    // here, keyframeRequests < 5 in the client) reset only at connect, so after a couple of
    // mid-session freezes it was permanently exhausted and no PLI could ever be sent again.
    // Time-based instead: a burst of decode errors (23 were seen in one freeze) collapses to
    // ONE PLI, and a freeze ten minutes later still gets one. _pliRequests now only counts
    // sends for the log; it never gates.
    //
    // ── 0.250 → 1.0: ONE REQUEST, THEN WAIT ──────────────────────────────────────────────
    //
    // 250 ms was a STORM BRAKE, and it did that job: it stopped a burst of decode errors from
    // becoming a burst of PLIs. It was never a suppression window, because it is shorter than the
    // answer takes — our RTCP out, the SFU forwarding it upstream, the encoder emitting an IDR,
    // and that IDR arriving back. At 250 ms we asked four times per second for a keyframe that
    // was already on its way, and every one of those was pure added traffic on a link that had
    // just demonstrated it was losing packets.
    //
    // One second covers the whole round with headroom (see the WHY ONE SECOND note in
    // LiveVideoDecoder.swift, which reasons about the same interval from the decoder's side) and
    // matches the 1 Hz cadence this file's stats timer and the client's backstop already run at.
    // Every PLI trigger in the app now agrees on one rate instead of racing at three.
    //
    // ⚠️ NOT REDUNDANT WITH THE DECODER'S OWN WINDOW. That one suppresses the decoder's
    // per-access-unit triggers at the source, before they cost a queue hop. This one is the
    // CROSS-PATH floor: it is what stops the decoder's request, the gap-too-wide hand-off, and
    // the no-keyframe-yet backstop from landing on top of each other within the same second.
    static const NSTimeInterval kMinPliInterval = 1.0;
    const NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;   // monotonic
    if (_lastPliRequestedAt > 0 && (now - _lastPliRequestedAt) < kMinPliInterval) {
        return NO;   // a recent PLI is still outstanding — suppress this one
    }
    // The media source is the SSRC the depacketizer latched. Before the first RTP packet there is
    // nothing to name in the PLI — and nothing to be missing a keyframe of either.
    ManifoldRTPReception rx;
    os_unfair_lock_lock(&_rtpLock);
    [self copyReceptionLocked:&rx];
    os_unfair_lock_unlock(&_rtpLock);
    if (!rx.haveSSRC) return NO;

    _lastPliRequestedAt = now;
    _pliRequests++;

    // RFC 4585 §6.3.1, through rtcSendMessage — the NACK's door. Until step 4e-1 this was
    // `rtcRequestKeyframe`, which needs a chained media handler; there is none any more.
    uint8_t pli[MANIFOLD_RTCP_PLI_BYTES];
    const size_t size = ManifoldRTCPBuildPli(pli, sizeof(pli), rx.ssrc, rx.ssrc);
    const int rc = size ? rtcSendMessage(_videoTrack, (const char *)pli, (int)size) : -1;
    if (rc < 0) {
        _pliSendFailures++;
        NSLog(@"[WHEP] PLI request %d FAILED — rtcSendMessage rejected it (rc %d)", _pliRequests, rc);
        return NO;
    }

    const uint64_t sentNs = ManifoldWHEPNowNs();
    if (_pliPendingSinceNs) {
        // Throttle passed but the last one never saw an IDR: it is unanswered, not merged.
        _pliUnanswered++;
        MD_RTCP_LOG(@"[WHEP-PLI] PLI #%d UNANSWERED — no IDR in %.0f ms; superseded by PLI #%d",
                    _pliPendingNumber, (double)(sentNs - _pliPendingSinceNs) / 1e6, _pliRequests);
    }
    _pliPendingSinceNs = sentNs;
    _pliPendingNumber  = _pliRequests;
    MD_RTCP_LOG(@"[WHEP-PLI] PLI #%d sent — %zu bytes, media ssrc 0x%08x", _pliRequests, size, rx.ssrc);
    return YES;
}

/// Main, from the 1 Hz tick: pair the outstanding PLI with the first keyframe emitted after it.
/// The network thread only stamps `_lastKeyframeAtNs`; the verdict and the log line are made here.
///
/// ⚠️ PAIRING IS BY TIME, NOT CAUSE. A sender's periodic IDR landing after the PLI counts as its
/// answer. Against a sender with a GOP of a second or two that says little; verify with a long GOP.
- (void)resolvePendingPli {
    if (!_pliPendingSinceNs) return;
    static const uint64_t kPliAnswerTimeoutNs = 3000000000ull;
    const uint64_t keyframeNs = atomic_load_explicit(&_lastKeyframeAtNs, memory_order_relaxed);
    // Inside the window only. The tick runs at 1 Hz, so a keyframe landing between the 3 s mark and
    // the next tick would otherwise be counted as an answer it is too late to be.
    if (keyframeNs >= _pliPendingSinceNs && keyframeNs - _pliPendingSinceNs < kPliAnswerTimeoutNs) {
        const uint64_t ms = (keyframeNs - _pliPendingSinceNs) / 1000000u;
        _pliAnswered++;
        _pliAnswerMsTotal += ms;
        if (ms > _pliAnswerMsMax) _pliAnswerMsMax = ms;
        MD_RTCP_LOG(@"[WHEP-PLI] PLI #%d answered — IDR emitted %llu ms after the PLI was sent",
                    _pliPendingNumber, ms);
        _pliPendingSinceNs = 0;
        return;
    }
    if (ManifoldWHEPNowNs() - _pliPendingSinceNs >= kPliAnswerTimeoutNs) {
        _pliUnanswered++;
        MD_RTCP_LOG(@"[WHEP-PLI] PLI #%d UNANSWERED — no IDR within 3 s", _pliPendingNumber);
        _pliPendingSinceNs = 0;
    }
}

/// Session totals for the video track's own RTCP, printed at close.
- (void)logVideoRTCPSummary {
    MD_RTCP_LOG(@"[WHEP-RTCP] session summary — video RTCP packets %llu | SR for our ssrc %llu, "
                @"SR for another ssrc only %llu, SR before ssrc known %llu | RR sent %llu, refused "
                @"%llu | PLI sent %d, refused %llu, answered by IDR %llu (avg %llu ms, max %llu ms), "
                @"unanswered %llu%@ | audio SR for another ssrc only %llu",
                _videoRTCPSeen, _videoSRMatched, _videoSRNotOurs, _videoSRBeforeSSRC,
                _rrSent, _rrSendFailures, _pliRequests - (int)_pliSendFailures, _pliSendFailures,
                _pliAnswered, _pliAnswered ? _pliAnswerMsTotal / _pliAnswered : 0, _pliAnswerMsMax,
                _pliUnanswered, _pliPendingSinceNs ? @" (+1 pending at close)" : @"",
                _audioSRNotOurs);
}

- (nullable NSString *)arrivalLatencySummary {
    if (!_depacketizer) return nil;
    const ManifoldH264DepacketizerStats stats = [self snapshotStats];
    return ManifoldWHEPDescribeLatencyHistograms(&stats);
}

- (nullable NSString *)nackBenefitSummary {
    if (!_depacketizer) return nil;
    if (ManifoldWHEPLossPolicy().controlGroupPerMille == 0) return nil;
    const ManifoldH264DepacketizerStats stats = [self snapshotStats];
    return ManifoldWHEPDescribeNackBenefit(&stats);
}

- (nullable NSString *)referenceCensusSummary {
    if (!_depacketizer) return nil;
    const ManifoldH264DepacketizerStats stats = [self snapshotStats];
    if (stats.rtp.packetsReceived == 0) return nil;
    return ManifoldWHEPDescribeReferenceCensus(&stats);
}

- (nullable NSString *)roundTripSummary {
    if (!_depacketizer) return nil;
    const ManifoldH264DepacketizerStats stats = [self snapshotStats];
    return ManifoldWHEPDescribeRtt(&stats);
}

- (nullable NSString *)rtpStatsSummary {
    const ManifoldH264DepacketizerStats stats = [self snapshotStats];
    if (stats.rtp.packetsReceived == 0) return nil;

    os_unfair_lock_lock(&_rtpLock);
    const uint64_t handedOff = _accessUnitsHandedOff, droppedBusy = _accessUnitsDroppedBusy;
    const uint64_t nacksToWire = _nacksSentToWire, nacksRefused = _nackSendFailures;
    os_unfair_lock_unlock(&_rtpLock);

    return [NSString stringWithFormat:
            @"%llu pkts (%llu accepted) → %llu frames (%llu key) | "
            @"SPS=%llu PPS=%llu IDR=%llu slice=%llu SEI=%llu | "
            @"seqGaps=%llu declaredLost=%llu (=recovered %llu + stillMissing %llu + outstanding %llu) | "
            @"overflow=%llu | hold: %@ | "
            @"RTT %@ | %@arrival latency (UNFILTERED, no floor): %@ | "
            @"attribution: attributable=%llu tooFastToBeOurs=%llu neverAsked=%llu unattributed=%llu "
            @"(recoveryUs[attributable] avg=%llu max=%llu | sinceAsk min=%@ avg=%llu max=%llu) | "
            @"allArrivalsUs avg=%llu max=%llu (legacy, pre-attribution baselines) | "
            @"lateAfterGiveUp=%llu (worst %llu ms; a SUBSET of stillMissing) | "
            @"nacks built=%llu seqs=%llu toWire=%llu refused=%llu rateSuppressed=%llu gapsTooWide=%llu | "
            @"skippedIncomplete=%llu (interior=%llu head=%llu tail=%llu; keyframes=%llu; """
            @"ref=%llu disposable=%llu refUnknown=%llu) | """
            @"emittedByRef(ref=%llu disposable=%llu unknown=%llu) | """
            @"reorder=%llu malformed=%llu | "
            @"FU-A rx=%llu reassembled=%llu dropped=%llu | "
            @"auClosedByTimestamp=%llu wrongPt=%llu wrongSsrc=%llu rtcpInRtp=%llu | "
            @"handedOffToDecoder=%llu shedForBackpressure=%llu",
            stats.rtp.packetsReceived, stats.rtp.packetsAccepted, stats.accessUnits, stats.keyframes,
            stats.nalSPS, stats.nalPPS, stats.nalIDR, stats.nalSlice, stats.nalSEI,
            stats.rtp.seqGaps, stats.rtp.packetsLost,
            stats.rtp.packetsRecovered, stats.rtp.packetsStillMissing, stats.rtp.packetsOutstanding,
            stats.rtp.outstandingOverflow,
            ManifoldWHEPDescribeHold(&stats.rtp), ManifoldWHEPDescribeRtt(&stats),
            ManifoldWHEPLossPolicy().controlGroupPerMille == 0 ? @""
                : [NSString stringWithFormat:@"NACK benefit: %@ | ", ManifoldWHEPDescribeNackBenefit(&stats)],
            ManifoldWHEPDescribeLatencyHistograms(&stats),
            stats.rtp.recoveredAttributable, stats.rtp.recoveredBeforeFloor,
            stats.rtp.recoveredUnrequested, stats.rtp.recoveredUnattributed,
            stats.rtp.recoveredAttributable ? stats.rtp.attributableLatencyUsTotal / stats.rtp.recoveredAttributable : 0,
            stats.rtp.attributableLatencyUsMax,
            // The sentinel has to be rendered as a word. Printing UINT64_MAX would read as a
            // measurement, and printing 0 would read as an impossibly fast round trip.
            stats.rtp.sinceAskUsMin == UINT64_MAX ? @"n/a" : [NSString stringWithFormat:@"%llu", stats.rtp.sinceAskUsMin],
            stats.rtp.recoveredAttributable ? stats.rtp.sinceAskUsTotal / stats.rtp.recoveredAttributable : 0,
            stats.rtp.sinceAskUsMax,
            stats.rtp.packetsRecovered ? stats.rtp.recoveryLatencyUsTotal / stats.rtp.packetsRecovered : 0,
            stats.rtp.recoveryLatencyUsMax,
            stats.rtp.packetsLateAfterGiveUp, stats.rtp.lateAfterGiveUpUsMax / 1000,
            stats.rtp.nacksSent, stats.rtp.nackSeqsRequested, nacksToWire, nacksRefused,
            stats.rtp.nackSeqsSuppressedByRate, stats.rtp.nackGapsTooLarge,
            stats.accessUnitsIncomplete, stats.accessUnitsIncompleteInterior,
            stats.accessUnitsIncompleteHead, stats.accessUnitsIncompleteTail,
            stats.keyframesIncomplete,
            stats.accessUnitsIncompleteReference, stats.accessUnitsIncompleteDisposable,
            stats.accessUnitsIncompleteRefUnknown,
            stats.accessUnitsReference, stats.accessUnitsDisposable, stats.accessUnitsRefUnknown,
            stats.rtp.packetsReordered, stats.rtp.packetsMalformed,
            stats.fuaPackets, stats.fuaReassembled, stats.fuaDropped,
            stats.rtp.accessUnitsByTimestamp, stats.rtp.packetsWrongPayloadType, stats.rtp.packetsWrongSSRC,
            stats.rtp.packetsRTCP, handedOff, droppedBusy];
}

- (nullable NSString *)selectedCandidatePair {
    if (_closed || _pc <= 0) return nil;
    char local[512] = {0}, remote[512] = {0};
    int rc = rtcGetSelectedCandidatePair(_pc, local, (int)sizeof(local), remote, (int)sizeof(remote));
    if (rc < 0) return nil;
    return [NSString stringWithFormat:@"%s  ->  %s", local, remote];
}

- (void)close {
    // Main queue only. Destroying a PeerConnection from inside one of its own callbacks
    // deadlocks: the destructor waits for the Processor that the callback is running on.
    NSAssert(NSThread.isMainThread, @"ManifoldWHEPSession must be closed on the main queue");
    if (_closed) return;
    _closed = YES;
    self.offerCompletion = nil;
    self.onConnectionState = nil;
    self.onIceState = nil;

    if (_statsTimer) {
        dispatch_source_cancel(_statsTimer);
        _statsTimer = nil;
    }

    [self resolvePendingPli];
    [self logVideoRTCPSummary];
#if MANIFOLD_WHEP_SR_PROBE
    // Before the tracks are torn down, while the counters still mean something.
    [self srProbeLogSummary];
#endif

    if (_videoTrack > 0) {
        // Unregister BEFORE freeing anything the callbacks touch.
        rtcSetMessageCallback(_videoTrack, NULL);
        rtcSetOpenCallback(_videoTrack, NULL);
        rtcSetClosedCallback(_videoTrack, NULL);

        NSLock *trackLock = ManifoldWHEPSessionsLock();
        [trackLock lock];
        [ManifoldWHEPTrackSessions() removeObjectForKey:@(_videoTrack)];
        [trackLock unlock];
        _videoTrack = 0;
    }

    // Audio, torn down the same way and for the same reason. Symmetry is the point: the audio
    // track is registered beside the video one at creation, so it must be unregistered beside it
    // here, BEFORE `onAudioPacket` is cleared below. Order matters — detaching the C callback
    // first means no new packet can enter, and the table removal then closes the window on one
    // already in flight.
    if (_audioTrack > 0) {
        rtcSetMessageCallback(_audioTrack, NULL);

        NSLock *audioLock = ManifoldWHEPSessionsLock();
        [audioLock lock];
        [ManifoldWHEPTrackSessions() removeObjectForKey:@(_audioTrack)];
        [audioLock unlock];
        _audioTrack = 0;
    }

    // Stop new work reaching the decode queue. Frames ALREADY queued still run — their
    // blocks hold the handler, and by extension the decoder — which is why the Swift side
    // tears the decoder down with `decodeQueue.async`, behind them, rather than inline.
    self.onVideoAccessUnit = nil;
    self.onHEVCAccessUnit = nil;
    self.onVideoCodec = nil;
    self.onVideoCodecChange = nil;
    self.onAudioPacket = nil;   // same reason: the network thread must not reach a torn-down sink
    self.onSenderReport = nil;
    self.onEarliestPacket = nil;
    self.timeLeftForFrame = nil;
    self.timeLeftForAudio = nil;
    if (_holdTimer) dispatch_source_cancel(_holdTimer);   // one already running finds NULL below
    if (_audioTimer) dispatch_source_cancel(_audioTimer);

    // As for the video receiver just below: a callback already running finishes first, or finds NULL.
    os_unfair_lock_lock(&_audioLock);
    ManifoldOpusRTPReceiver *audioReceiver = _audioReceiver;
    _audioLossBefore = [self audioLossLocked];
    _audioReceiver = NULL;
    os_unfair_lock_unlock(&_audioLock);
    ManifoldOpusRTPReceiverDestroy(audioReceiver);

    // A message callback may be running RIGHT NOW on the track thread, already past the
    // unregister above. Detach the depacketizer under the lock so that callback either
    // completes first or finds NULL, then free it once no one can reach it.
    os_unfair_lock_lock(&_rtpLock);
    ManifoldH264Depacketizer *depacketizer = _depacketizer;
    _depacketizer = NULL;
    ManifoldHEVCDepacketizer *hevcDepacketizer = _hevcDepacketizer;
    _hevcDepacketizer = NULL;
    os_unfair_lock_unlock(&_rtpLock);
    if (depacketizer) {
        ManifoldH264DepacketizerFlush(depacketizer);
        ManifoldH264DepacketizerDestroy(depacketizer);
    }
    if (hevcDepacketizer) {
        ManifoldRTPReceiverFlush(ManifoldHEVCDepacketizerReceiver(hevcDepacketizer));
        ManifoldHEVCDepacketizerDestroy(hevcDepacketizer);
    }

    if (_pc > 0) {
        // Unregister callbacks first so nothing new is enqueued during teardown.
        rtcSetStateChangeCallback(_pc, NULL);
        rtcSetIceStateChangeCallback(_pc, NULL);
        rtcSetGatheringStateChangeCallback(_pc, NULL);
        rtcClosePeerConnection(_pc);
        rtcDeletePeerConnection(_pc);

        NSLock *lock = ManifoldWHEPSessionsLock();
        [lock lock];
        [ManifoldWHEPSessions() removeObjectForKey:@(_pc)];
        [lock unlock];

        NSLog(@"[WHEP-BRIDGE] pc %d closed and deleted", _pc);
        _pc = 0;
    }
#if DEBUG
    if (_dropRelay) {
        ManifoldWHEPDropLog(_dropRelay, true);
        ManifoldWHEPDropStop(_dropRelay);
        _dropRelay = NULL;
    }
#endif
}

- (void)dealloc {
    // Should not happen — callers close explicitly — but leaking a PeerConnection is worse
    // than a warning, and the weak table means callbacks are already safe by this point.
    if (!_closed && _pc > 0) {
        NSLog(@"[WHEP-BRIDGE] WARNING: pc %d deallocated without -close", _pc);
        if (_videoTrack > 0) rtcSetMessageCallback(_videoTrack, NULL);
        rtcSetStateChangeCallback(_pc, NULL);
        rtcSetIceStateChangeCallback(_pc, NULL);
        rtcSetGatheringStateChangeCallback(_pc, NULL);
        rtcDeletePeerConnection(_pc);
    }
    if (_statsTimer) dispatch_source_cancel(_statsTimer);
    if (_holdTimer) dispatch_source_cancel(_holdTimer);
    if (_audioTimer) dispatch_source_cancel(_audioTimer);
    ManifoldOpusRTPReceiverDestroy(_audioReceiver);
    if (_depacketizer) ManifoldH264DepacketizerDestroy(_depacketizer);
    if (_hevcDepacketizer) ManifoldHEVCDepacketizerDestroy(_hevcDepacketizer);
}

@end
