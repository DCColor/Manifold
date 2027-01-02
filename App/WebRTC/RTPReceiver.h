//
//  RTPReceiver.h
//  Manifold
//
//  The codec-neutral half of WHEP's video depacketizer: RTP packets in, payloads out, with every
//  decision that is about RTP rather than about the codec. RFC 6184 (H264Depacketizer.c) and
//  RFC 7798 (HEVCDepacketizer.c) are payload formats plugged into it, so there is ONE loss
//  implementation and the NACK measurements (docs/WHEP_LOADED_NETWORK_FINDINGS.md §12) describe
//  both codecs. docs/HEVC_WHEP_PLAN.md §4, Stage 1.
//
//  WHAT IS HERE. Header geometry; payload type and SSRC latching; sequence and loss accounting; the
//  NACK requester and its control arm; the wait that lets a repair be used (HOLDING FOR A REPAIR in
//  the .c); what a Receiver Report says; and the access-unit boundary
//  (marker bit, or an RTP-timestamp change as the safety net for a lost one) with the completeness
//  rule. WHAT IS NOT: anything that reads a payload byte.
//
//  PURE C, NO libdatachannel, Foundation or VideoToolbox. THREADING: not thread-safe, by design;
//  see H264Depacketizer.h.
//

#ifndef MANIFOLD_RTP_RECEIVER_H
#define MANIFOLD_RTP_RECEIVER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque receiver state. One per inbound video track, owned by its payload format.
typedef struct ManifoldRTPReceiver ManifoldRTPReceiver;

// ── The payload format ────────────────────────────────────────────────────────

/// Where the receiver found the hole in an access unit. See AU COMPLETENESS in the .c, and
/// ManifoldH264AccessUnitDamage for what each one means to the builder.
typedef enum {
    ManifoldRTPDamageInterior = 0,
    ManifoldRTPDamageHead,
    ManifoldRTPDamageTail,
} ManifoldRTPDamage;

/// What a codec supplies. Every function is required unless it says otherwise, is called on the producer thread from inside
/// Submit or Flush with the context given to Create, and must not block or call back into the receiver.
typedef struct {
    /// One accepted packet's payload: header, extension and padding removed. `size` is at least 1.
    void (*handlePayload)(void *context, const uint8_t *payload, size_t size, uint32_t timestamp);
    /// Sequence numbers are missing: a NAL unit part-way through reassembly can never be completed.
    void (*abandonFragment)(void *context);
    /// Whether an access unit is under construction.
    bool (*isAccessUnitOpen)(void *context);
    /// The access unit being built, OR THE NEXT ONE if none has opened yet, is missing a packet.
    /// Must stay armed until closeAccessUnit.
    void (*markAccessUnitDamaged)(void *context, ManifoldRTPDamage where);
    /// The access unit is over. Called at EVERY boundary, open or not, and must clear the damage mark
    /// either way.
    void (*closeAccessUnit)(void *context);
    /// OPTIONAL, may be NULL. `count` packets just before the next payload will never be handed over: their repair did not
    /// come in time.
    void (*packetsGivenUp)(void *context, unsigned int count);
} ManifoldRTPPayloadFormat;

// ── Counters ──────────────────────────────────────────────────────────────────

/// Where the round-trip figure driving retransmit attribution came from. REPORTED, ALWAYS —
/// two diagnostics exports from different testers are not comparable without it.
///
/// ── WHY THERE IS NO MEASURED-RTT MEMBER, WHICH IS THE ONE YOU WANT ──────────────────────────
///
/// Three routes were tried. All three are closed on this transport:
///
///   1. RTCP SR/DLSR. The arithmetic runs SENDER→RECEIVER and cannot be turned around. LSR and
///      DLSR live in a RECEPTION REPORT BLOCK, which describes a source the reporter RECEIVES
///      RTP FROM. We compute them and put them in the RR we send, and the SERVER learns OUR
///      round trip. A WHEP receiver sends no RTP, so no conforming sender will ever emit a
///      report block about us. This is the shape of the protocol, not a library gap.
///
///   2. RTCP XR (RFC 3611) RRTR + DLRR, which exists precisely for receive-only endpoints.
///      VERIFIED ABSENT from the vendored libdatachannel — rtp.hpp defines SR, RR, SDES, REMB,
///      PLI, FIR and NACK and no XR of any kind.
///
///   3. NACKing a packet WE ALREADY HOLD and timing the duplicate back. MEASURED IN THE FIELD:
///      73 probes sent, 73 timed out, 0 answered. SRTP replay protection (RFC 3711 §3.3.2)
///      rejects it — a retransmit of an already-received packet has the same SSRC and sequence
///      number, so it computes to the same SRTP packet index and `srtp_unprotect` drops it as a
///      replay before libdatachannel's callback, let alone ours. The vendored libsrtp2 exports
///      `srtp_rdbx_check`; libdatachannel carries the string "Incoming SRTP packet is a replay".
///      An SFU that believes the packet was delivered has no reason to resend it either, so the
///      idea was doubly dead. DO NOT REVIVE IT.
///
/// What WOULD work is RTX (RFC 4588): retransmissions on a separate SSRC with their own
/// sequence-number space, which sidesteps replay AND makes a retransmit self-identifying, so
/// attribution would need no floor at all. We do not offer it (see kManifoldWHEPVideoMSection).
/// Until we do, the honest position is that this app cannot measure a media round trip, and the
/// signalling POST — labelled COARSE wherever it appears — is the only figure available.
typedef enum {
    /// No measurement of any kind. ⚠️ ATTRIBUTION IS SUSPENDED — recoveries go to
    /// `recoveredUnattributed` rather than being guessed into a bucket.
    ManifoldRttSourceNone = 0,
    /// The WHEP signalling POST round trip, discounted. A real measurement of a DIFFERENT PATH:
    /// TCP+TLS to an HTTP endpoint including the server's SDP work. Always an overestimate of
    /// the UDP media path, and never to be reported without the word COARSE next to it.
    ManifoldRttSourceSignalling,
} ManifoldRttSource;

/// The transport counters, the same for every codec: whether the NETWORK is the reason a NAL unit
/// came out malformed. Monotonic; snapshot and diff for rates.
typedef struct {
    // ── Packets ──────────────────────────────────────────────────────────────
    uint64_t packetsReceived;          ///< Everything handed to Submit, including rejects below.
    uint64_t packetsAccepted;          ///< Passed PT/SSRC/header validation and was depacketized.
    uint64_t packetsRTCP;              ///< PT 72–76: RTCP the bridge failed to intercept. Expected to be 0.
    uint64_t packetsWrongPayloadType;  ///< Not the negotiated PT — RTX, audio, a second codec.
    uint64_t packetsWrongSSRC;         ///< A different source than the one we latched (RTX/simulcast).
    uint64_t packetsMalformed;         ///< Truncated, bad version, or a header that overruns the packet.

    // ── Sequence numbers (RFC 3550 §5.1) ─────────────────────────────────────
    uint64_t seqGaps;                  ///< Discontinuity EVENTS (one per gap, not per lost packet).
    uint64_t packetsLost;              ///< Packets implied missing by those gaps.
    uint64_t packetsReordered;         ///< Arrived with seq <= the highest seen: late or duplicate.

    // ── Loss reconciliation ──────────────────────────────────────────────────
    //
    // ⚠️ `packetsLost` ABOVE MEANS "DECLARED MISSING AT GAP-DETECTION TIME", and it keeps that
    // meaning. It is a zero-lookahead observation made at a well-defined instant and never
    // revisited. It is NOT a count of genuine loss — `packetsStillMissing` is.
    //
    // These four reconcile it, and the identity below is exact at every snapshot:
    //
    //       packetsLost == packetsRecovered + packetsStillMissing + packetsOutstanding
    //
    // Read the LOSS ACCOUNTING note in RTPReceiver.c before changing any of them; the
    // reason the identity is stated as an identity, rather than left to the reader, is that the
    // previous generation of these counters (`lost` vs `reorder`) had to be audited against the
    // source before anyone could tell what they meant.
    uint64_t packetsRecovered;         ///< Declared missing, then ARRIVED inside the recovery window.
    uint64_t packetsStillMissing;      ///< Declared missing, window closed, never arrived. GENUINE LOSS.
    uint64_t packetsOutstanding;       ///< Declared missing, window still open at snapshot time.
    uint64_t outstandingOverflow;      ///< Missing seqs never tracked (table full). Counted in StillMissing.

    // Declaration→arrival delay for recovered packets. With no retransmission in the stack these
    // measure ORDINARY REORDERING; once something retransmits they measure retransmit latency,
    // which is the number that says whether a recovered packet beat its display deadline.
    uint64_t recoveryLatencyUsTotal;   ///< Sum of delays, microseconds. Divide by packetsRecovered.
    uint64_t recoveryLatencyUsMax;     ///< Worst single delay, microseconds.

    // ── WHICH RECOVERIES OUR NACK CAN ACTUALLY TAKE CREDIT FOR ───────────────
    //
    // ⚠️ `packetsRecovered` ABOVE COUNTS ARRIVALS, NOT REPAIRS, AND THE TWO ARE NOT THE SAME
    // THING ONCE THE LINK IS CONGESTED. A retransmit arrives on the same SSRC bearing the same
    // sequence number as the original, so the packet itself carries NO evidence of which it is.
    // Under saturation — which is the condition the NACK work was measured under — packets are
    // delayed rather than dropped, so a sequence number we declared missing is frequently a
    // packet that was already in flight. It then arrives, and the old code counted it as a
    // recovery indistinguishable from a genuine retransmit.
    //
    // The tell was a 245 MICROSECOND recovery on a quiet wired run. Nothing makes a round trip
    // to an edge server in 245 µs; that arrival was a late original, and it was being folded
    // into the same mean and max that the latency presets are sized from.
    //
    // These three partition `packetsRecovered` exactly:
    //
    //   packetsRecovered == recoveredUnrequested + recoveredBeforeFloor
    //                       + recoveredAttributable + recoveredUnattributed
    //
    // and only the third can contain retransmits caused by us. The first two are LOWER BOUNDS on
    // late originals, not estimates: each is established by a fact, not by a threshold on the
    // aggregate. The third is an UPPER bound on genuine retransmits — it is what remains after
    // the arrivals we can prove were not retransmits have been removed, and it certainly still
    // contains late originals that happened to arrive slowly.
    uint64_t recoveredUnrequested;     ///< NO NACK WAS EVER SENT for this seq (`asks == 0`).
                                       ///< Cannot be a response to a request that does not exist.
                                       ///< Arises from gapsTooWide, the rate governor, firstAskDelay,
                                       ///< and arrival before the service loop's next pass.
    uint64_t recoveredBeforeFloor;     ///< Asked for, but arrived less than `attributionFloorUs`
                                       ///< after the FIRST ask went out — faster than any plausible
                                       ///< round trip, so the reply cannot have caused it.
    uint64_t recoveredAttributable;    ///< Asked for, and arrived at or after the floor. THE ONLY
                                       ///< ONES A RETRANSMIT EXPLANATION FITS. Size presets from
                                       ///< these, not from `recoveryLatencyUs*`.

    /// Asked for, arrived, AND WE HAD NO ROUND-TRIP MEASUREMENT AT THE TIME, so there was no
    /// floor to test against and no honest bucket to put it in.
    ///
    /// ⚠️ THIS COUNTER EXISTS SO THAT "WE DO NOT KNOW" HAS SOMEWHERE TO GO. The alternative —
    /// defaulting to attributable, or to below-floor, whenever RTT is unknown — would put a
    /// guess into a number whose entire purpose is to be a bound, and it would do it silently.
    /// A session that never gets an RTT reads `unattributed=N` and is instantly recognisable as
    /// uninterpretable, instead of quietly reporting a confident wrong answer. Expect a handful
    /// at the very start of every session, before the first probe lands.
    uint64_t recoveredUnattributed;

    /// Declaration→arrival latency for `recoveredAttributable` ONLY. Same clock and same origin as
    /// `recoveryLatencyUs*` above so the two are directly comparable — the difference between them
    /// is precisely the skew the late originals were contributing.
    uint64_t attributableLatencyUsTotal;
    uint64_t attributableLatencyUsMax;

    /// FIRST-ASK→arrival latency for the attributable ones. A different and better question than
    /// the one above: declaration→arrival includes `firstAskDelayMs` and the service-loop pass,
    /// which are our own scheduling and not the network's doing. This is the closest thing we have
    /// to a measured retransmit round trip.
    ///
    /// ⚠️ `sinceAskUsMin` IS THE MOST INFORMATIVE NUMBER HERE and the reason it is a min rather
    /// than a mean: it is an empirical CEILING on the true path RTT. Some attributable arrival is
    /// the fastest one, and whatever it is, the real round trip is no slower than that. If it ever
    /// comes back below `attributionFloorUs` the floor is set too high and is discarding genuine
    /// retransmits; if it sits far above, the floor is too permissive and late originals are still
    /// leaking into the attributable bucket. Either way it is the calibration signal.
    uint64_t sinceAskUsTotal;
    uint64_t sinceAskUsMax;
    uint64_t sinceAskUsMin;            ///< UINT64_MAX until the first attributable recovery.

    // ── THE CONTROLLED EXPERIMENT: DOES ASKING ACTUALLY HELP? ────────────────
    //
    // ⚠️ EVERYTHING ELSE IN THIS FILE MEASURES WHAT ARRIVED. ONLY THIS MEASURES WHETHER WE
    // CAUSED IT. That distinction is the entire reason these counters exist, and it went
    // unnoticed for the whole NACK arc: `packetsRecovered` rising after we started sending NACKs
    // is consistent with the server retransmitting, and equally consistent with it ignoring us
    // while a congested queue delivers late. A 245 MICROSECOND "recovery" on a quiet wired link
    // — far faster than any round trip — is direct evidence that at least some of them were
    // never retransmits at all.
    //
    // One declared-missing sequence number in ten is therefore NEVER REQUESTED. Its recoveries
    // are late originals BY CONSTRUCTION: nothing was sent that could have caused them. Compare
    // the two rates:
    //
    //     askedRecovered/askedDeclared  ≈  controlRecovered/controlDeclared
    //         → asking achieves NOTHING MEASURABLE. Say so plainly; do not go looking for a
    //           kinder reading. It would mean the NACK arc has produced no demonstrated benefit.
    //
    //     askedRecovered/askedDeclared  >  controlRecovered/controlDeclared
    //         → retransmission is real, and the DIFFERENCE is the measured benefit.
    //
    // Each arm's declarations are conserved:
    //     askedDeclared   == askedRecovered   + askedStillMissing   + (asked, still outstanding)
    //     controlDeclared == controlRecovered + controlStillMissing + (control, still outstanding)
    //
    // ⚠️ THE TWO ARMS DO NOT SUM TO `packetsLost`, AND EXPECTING THEM TO WILL SEND SOMEONE
    // HUNTING A BUG THAT IS NOT THERE. A gap wider than `maxGapToRequest` is written off whole
    // in the receive path and never reaches MDDeclareMissing, so it joins neither arm:
    //
    //     askedDeclared + controlDeclared == packetsLost - <packets inside too-wide gaps>
    //
    // That is correct, not a leak — an outage is not a loss event either arm could have been
    // asked about. `nackGapsTooLarge` counts the events; the top-level identity still balances
    // because both `packetsLost` and `packetsStillMissing` move together there.
    //
    // ⚠️ THE CONTROL ARM COSTS THE VIEWER SOMETHING REAL — a tenth of recoverable losses go
    // unrequested. That is the price of knowing whether the other nine tenths are doing
    // anything, and it is only worth paying while the question is open. Once the comparison has
    // an answer on enough links, set `controlGroupPerMille` to 0.
    uint64_t askedDeclared;
    uint64_t askedRecovered;
    uint64_t askedStillMissing;
    uint64_t controlDeclared;
    uint64_t controlRecovered;
    uint64_t controlStillMissing;

    /// Declaration→arrival latency, per arm, microseconds. The control arm's distribution IS the
    /// reordering-delay distribution of this link, measured rather than assumed — which is the
    /// other thing the NACK work needed and never had. `…Min` are UINT64_MAX until first use.
    uint64_t askedRecoveredUsTotal;
    uint64_t askedRecoveredUsMax;
    uint64_t askedRecoveredUsMin;
    uint64_t controlRecoveredUsTotal;
    uint64_t controlRecoveredUsMax;
    uint64_t controlRecoveredUsMin;

    // ── THE FULL ARRIVAL-LATENCY DISTRIBUTION, UNFILTERED BY ANY FLOOR ───────
    //
    // ⚠️ THE REASON THIS EXISTS IS THAT A MEAN OVER A FLOOR-FILTERED SET IS NOT A MEAN, IT IS A
    // TAIL, AND IT WAS ABOUT TO BE USED TO SIZE THE LATENCY PRESETS.
    //
    // `recoveredAttributable` counts only arrivals ABOVE the attribution floor. With the floor
    // derived from the signalling round trip it sat at ~89 ms, which is several times any
    // plausible round trip to a Cloudflare edge — so every arrival that looked like a real
    // retransmit (a few tens of ms) was binned `recoveredBeforeFloor`, and the "attributable"
    // average was computed over what was left: the slow tail. That produced 330 ms and it is an
    // artefact of the cut, not a measurement of retransmission.
    //
    // These histograms are taken BEFORE any floor is applied and cannot be distorted by one.
    // Read them as a pair, because the pair is the experiment:
    //
    //   * the CONTROL arm was never asked, so its histogram IS this link's reordering-delay
    //     distribution — what late originals look like here, measured rather than assumed;
    //   * the ASKED arm contains the same reordering plus any retransmits we caused.
    //
    // A mode in the asked arm that the control arm does not have is retransmission, and WHERE
    // that mode sits is the retransmit latency — the number the presets actually want. If the two
    // histograms have the same shape, asking changed nothing and no summary statistic will
    // rescue that.
    //
    // Bucket upper bounds in milliseconds, last bucket unbounded:
    //     [0] <2   [1] <5   [2] <10  [3] <20  [4] <40
    //     [5] <80  [6] <160 [7] <320 [8] >=320
    // Log-spaced with fine resolution at the bottom deliberately: a real retransmit on a
    // same-metro edge lands between 10 and 60 ms, and linear buckets would smear that flat.
    uint32_t askedLatencyHistogram[9];
    uint32_t controlLatencyHistogram[9];

    // ── Round trip ───────────────────────────────────────────────────────────
    //
    // ⚠️ NOT MEASURED ON THE MEDIA PATH, AND THE ONLY HONEST SOURCE IS COARSE. See
    // `ManifoldRttSource` for the three routes that are closed and why. `rttUsMin` is whatever
    // the discounted signalling POST gave us, or UINT64_MAX if even that is missing.
    //
    // ⚠️ THE PER-ARM LATENCIES ABOVE DELIBERATELY DO NOT FEED THIS, and must never be wired to.
    // The floor is derived from the round trip, and a late original arriving 245 µs after a
    // request would drag `rttUsMin` down to 245 µs, the floor to 122 µs, and then classify
    // essentially every subsequent late original as attributable. The instrument would eat
    // itself, and it would look like a sharpening rather than a collapse.
    uint64_t rttUsMin;
    uint64_t rttUsMax;
    uint64_t rttUsLast;
    uint64_t rttUsTotal;

    int      rttSource;                ///< A `ManifoldRttSource`. Int for C-ABI stability.
    uint64_t attributionFloorUsInUse;  ///< 0 when attribution is suspended.

    // ── WHEN THE WINDOW IS THE LIMIT, RATHER THAN THE NETWORK ────────────────
    //
    // A packet that arrives after we have already written it off is not the network failing to
    // deliver it. It is `recoveryWindowMs` being set tighter than this path's round trip — we
    // asked, the answer came, and we had already stopped listening. That distinction is the
    // entire reason the latency presets exist, and without a counter for it a user on the
    // shortest cushion sees a picture breaking up with loss counters identical to a genuinely
    // lossy link.
    //
    // ⚠️ A SUBSET OF `packetsStillMissing`, NOT A NEW TERM IN THE IDENTITY. These were counted
    // as still-missing when the window closed, and they are NOT subtracted back out when they
    // turn up. Two reasons, both the same ones the identity note above gives: the verdict must
    // be knowable at the instant it is made, and a counter that revises itself later cannot be
    // compared against the Run A–D baselines.
    uint64_t packetsLateAfterGiveUp;   ///< Written off, then arrived anyway. The WINDOW was short.
    uint64_t lateAfterGiveUpUsTotal;   ///< Sum of their declaration→arrival delays, microseconds.
    uint64_t lateAfterGiveUpUsMax;     ///< The worst one: `recoveryWindowMs` had to exceed this.

    // ── NACK requester ───────────────────────────────────────────────────────
    //
    // `nacksSent` is the INDEPENDENT evidence that the requester works. `packetsRecovered` and
    // `packetsReordered` are the same arrival counted twice from two sides — they cross-check
    // each other and neither can confirm that anything left this machine. This one can.
    uint64_t nacksSent;                ///< RTCP feedback packets handed to the sink (one per call).
    uint64_t nackSeqsRequested;        ///< Sequence numbers asked for, retries included.
    uint64_t nackSeqsSuppressedByRate; ///< Due to be asked for; the rate governor was empty. Never asked.
    uint64_t nackGapsTooLarge;         ///< Gap EVENTS too wide to be worth asking for. See BURSTS in the .c.

    // ── Holding for a repair (HOLDING FOR A REPAIR in the .c) ────────────────
    //
    // One wait is one hole the packets behind it waited at. When none is open:
    //     holdWaits == holdWaitsFilled + holdWaitsExpired
    uint64_t holdWaits;                ///< Holes that packets were held behind.
    uint64_t holdWaitsFilled;          ///< Every missing packet arrived in time: no frame lost to it.
    uint64_t holdWaitsExpired;         ///< The frame came due, or nothing was coming, or no room was left.
    uint64_t holdGapsNotWaited;        ///< Holes given up at once: no due time, already due, or too wide.
    uint64_t holdFilledUsTotal;        ///< Sum of the filled waits, microseconds.
    uint64_t holdFilledUsMax;
    uint64_t holdExpiredUsMax;         ///< The longest wait that ended without its repair.
    uint64_t holdPacketsMax;           ///< Most packets held at once.
    uint64_t packetsTooLateToPlace;    ///< Arrived after their place in the order had passed. Dropped.
    uint64_t packetsRepairedInTime;    ///< Declared missing, then arrived while their place was still open. Used.

    // ── Access-unit boundary ─────────────────────────────────────────────────
    uint64_t accessUnitsByTimestamp;   ///< AUs closed by an RTP-timestamp change, i.e. a LOST marker bit.

    // ── Latched state ────────────────────────────────────────────────────────
    int      payloadType;              ///< Negotiated (or latched) payload type; -1 if unknown.
    uint32_t ssrc;                     ///< The SSRC we locked onto.
    uint32_t lastRTPTimestamp;         ///< 90 kHz. Becomes the PTS basis in step 3b.
} ManifoldRTPReceiverStats;

/// Allocates a receiver that hands payloads to `format` (copied) with `formatContext` (borrowed: it
/// must outlive the receiver). NULL on allocation failure or a missing function.
ManifoldRTPReceiver *ManifoldRTPReceiverCreate(const ManifoldRTPPayloadFormat *format, void *formatContext);

void ManifoldRTPReceiverDestroy(ManifoldRTPReceiver *receiver);

/// Seed the round trip from the WHEP signalling POST, for the window before the first probe
/// lands. Recorded as `ManifoldRttSourceSignalling` and REPORTED AS SUCH; the first answered
/// probe supersedes it and the source never falls back.
///
/// ⚠️ PASS THE RAW MEASURED ROUND TRIP. The receiver applies its own discount for the fact
/// that an HTTPS POST overestimates a UDP media path — doing it at the call site too would
/// double-discount and put the floor under the truth.
void ManifoldRTPReceiverSeedSignallingRttUs(ManifoldRTPReceiver *receiver,
                                                 uint64_t roundTripUs);

/// Sets the negotiated payload type; packets with any other PT are counted
/// and ignored. Pass -1 (the default) to latch onto the first non-RTCP PT seen —
/// a fallback, not a plan: it will happily latch onto RTX if RTX arrives first.
void ManifoldRTPReceiverSetPayloadType(ManifoldRTPReceiver *receiver, int payloadType);

/// ── THE LOSS-RECOVERY POLICY, IN ONE STRUCT ──────────────────────────────────────────
///
/// ⚠️ THIS IS THE LEVER THE LATENCY PRESETS OWN. Every one of these is a parameter rather than
/// a constant on purpose, and they are gathered into one struct rather than left as six setters
/// so that a preset is a single assignment that can be read, logged, and diffed as a unit.
///
/// They are not independent of the render cushion. `recoveryWindowMs` is the time a missing
/// packet is worth waiting for, and waiting is only free while the frame it belongs to has not
/// been displayed — so the window must be sized against WHEPFrameRouter.targetDepth, not chosen
/// beside it. They no longer agree: trial L1 (2026-10-28) lowered targetDepth to 300 ms and left this
/// window at 400 ms, so a retransmit landing 300–400 ms late is "recovered" but shows as an underrun.
/// None did in the trial (no loss on either server). The preset work is what should make one derive
/// from the other.
typedef struct {
    /// How long a declared-missing sequence number stays outstanding before it is written off as
    /// genuine loss. A packet arriving after its frame's display deadline is not a recovery in
    /// any useful sense. Zero is refused, not honoured (see the .c).
    unsigned int recoveryWindowMs;

    /// Delay between declaring a sequence number missing and the FIRST request for it.
    ///
    /// Default 0 — ask at once — and that default is provisional. Run C (`reorder=0`) is a
    /// regime where a hold-off buys nothing; Run B (`lost=95 reorder=94`) is one where asking
    /// immediately wastes almost every request on packets already on their way. The number that
    /// settles it is the reordering delay distribution, which `recoveryLatencyUs avg/max`
    /// measures directly whenever this is 0. SET IT FROM A MEASUREMENT, not from a guess.
    unsigned int firstAskDelayMs;

    /// Gap between repeat requests for a sequence number still outstanding.
    unsigned int retryIntervalMs;

    /// Repeats after the first request. 2 → up to three asks per missing packet.
    /// Asking stops early when a reply could no longer arrive inside the window.
    unsigned int maxRetries;

    /// ── THE RETRANSMIT ATTRIBUTION FLOOR, AS A FRACTION OF THE MEASURED ROUND TRIP ────────
    ///
    /// The floor is `rttUsMin / attributionFloorRttDivisor` — with the default 2, half the round
    /// trip. An arrival sooner than that after our first request cannot be a reply to it, because
    /// the request had not finished travelling.
    ///
    /// ⚠️ A FIXED MILLISECOND THRESHOLD WAS TRIED FIRST AND IS WRONG AT BOTH ENDS. 5 ms would
    /// throw away genuine retransmits on a LAN or a same-metro edge, where the whole round trip
    /// is under that; the same 5 ms would wave through late originals on a transatlantic path
    /// where 5 ms is a rounding error against a 90 ms round trip. Only a fraction of the MEASURED
    /// round trip is right on both, which is the property that matters the moment a tester in
    /// another country runs this.
    ///
    /// ⚠️ DERIVED FROM `rttUsMin`, NOT THE MEAN, AND THAT IS DELIBERATE. The minimum observed
    /// round trip is the best available estimate of the path's floor. A mean rises under exactly
    /// the congestion this instrument is meant to see through, and a floor that rises with load
    /// would start reclassifying genuine retransmits as late originals precisely when the
    /// question is live. The minimum is stable and biases the test toward UNDER-claiming late
    /// originals, which is the safe direction for a bound.
    ///
    /// Half is a judgement, not a derivation: a reply cannot beat one full round trip, so any
    /// divisor above 1 is conservative, and 2 leaves room for the fact that `rttUsMin` is itself
    /// a sample. Zero is refused (see the .c).
    unsigned int attributionFloorRttDivisor;

    /// Per-mille of declared-missing sequence numbers withheld from the requester as a control
    /// arm. 0 disables the experiment, and is the default since 2026-12-24: the question was answered
    /// (docs/HEVC_WHEP_PLAN.md, Stage 3b), and with packets held for their repair each withheld request
    /// costs a frame. The app turns it on only from the environment. See the note on the counters above.
    unsigned int controlGroupPerMille;

    /// A single gap wider than this is treated as an OUTAGE rather than as loss: it is counted,
    /// but it is neither tracked nor requested. See BURSTS AND STORMS in the .c for why
    /// retransmission is the wrong tool above this width, and what happens instead.
    unsigned int maxGapToRequest;

    /// Ceiling on sequence numbers requested per second, retries included — the anti-storm
    /// governor. Sized ABOVE the measured worst case so that it never shapes an ordinary loss
    /// event and only bites on pathology. Requests refused by it are counted, never silently
    /// dropped.
    unsigned int budgetSeqsPerSecond;
} ManifoldRTPLossPolicy;

/// The defaults, as documented above. Take this and modify what a preset needs.
ManifoldRTPLossPolicy ManifoldRTPDefaultLossPolicy(void);

/// Applies a policy. Fields that would disable the instrument rather than tune it (a zero
/// window) are refused individually; the rest are taken as given.
void ManifoldRTPReceiverSetLossPolicy(ManifoldRTPReceiver *receiver,
                                           const ManifoldRTPLossPolicy *policy);

/// Where a NACK request goes. `seqs` holds `count` sequence numbers in ASCENDING order and is
/// BORROWED — valid only for the duration of the call.
///
/// Called from inside ManifoldRTPReceiverSubmit, on the producer thread, exactly once
/// per RTCP feedback packet that should go out. The implementation owns the RFC 4585 encoding
/// and the sending; this file deliberately knows nothing about RTCP, which is what keeps it
/// pure C with no libdatachannel in it. MUST NOT BLOCK.
typedef void (*ManifoldRTPNackRequestHandler)(const uint16_t *seqs, unsigned int count,
                                               uint32_t ssrc, void *context);

/// Installs the NACK sink. With no sink installed the outstanding table still runs and every
/// counter above still means what it says — the requester is what is switched on here, not the
/// measurement. Leave it unset when the server did not agree to `a=rtcp-fb:<pt> nack`.
void ManifoldRTPReceiverSetNackRequestHandler(ManifoldRTPReceiver *receiver,
                                                   ManifoldRTPNackRequestHandler handler,
                                                   void *context);

/// Nanoseconds left before the frame stamped `rtpTimestamp` must be handed over to be shown on time. Zero
/// or less: it is due, or its due time is not known, and there is no point in waiting for it.
///
/// Called from inside Submit and Service, on the caller's thread, and ONLY while a packet is missing. MUST
/// NOT BLOCK beyond a short lock, and must not call back into the receiver.
typedef int64_t (*ManifoldRTPTimeLeftHandler)(uint32_t rtpTimestamp, void *context);

/// Installs the deadline that packets behind a hole are held to. With none installed nothing is ever held:
/// a missing packet costs its frame at once.
void ManifoldRTPReceiverSetTimeLeftHandler(ManifoldRTPReceiver *receiver,
                                           ManifoldRTPTimeLeftHandler handler, void *context);

/// For a stream that stops while packets are held: ends the wait if it is over, and sends any request that is
/// due. Same thread rules as Submit. Harmless when nothing is held.
void ManifoldRTPReceiverService(ManifoldRTPReceiver *receiver);

/// Nanoseconds until Service should be called if no packet arrives first. 0 when nothing is held, which is
/// always the case without loss. Never 0 while something is.
uint64_t ManifoldRTPReceiverServiceDelayNs(const ManifoldRTPReceiver *receiver);

/// Feeds ONE RTP packet — the complete packet including its 12-byte header, as
/// libdatachannel delivers it. Never blocks, never logs, and never allocates in the
/// steady state (buffers grow once and are reused; a held packet's buffer is too).
///
/// The payload format is called in SEQUENCE ORDER, which with a packet missing is not arrival order: one
/// call may hand over nothing, or everything that was waiting.
void ManifoldRTPReceiverSubmit(ManifoldRTPReceiver *receiver,
                                       const uint8_t *packet, size_t size);

/// Emits any access unit still open (i.e. whose marker bit never arrived).
/// Call at end of stream. Producer thread only.
void ManifoldRTPReceiverFlush(ManifoldRTPReceiver *receiver);

/// What a Receiver Report says about this source (RFC 3550 §6.4.1), read from the sequence and
/// loss accounting the NACK requester already keeps — no second tracker.
typedef struct {
    bool     haveSSRC;
    uint32_t ssrc;
    bool     haveSeq;
    uint32_t extendedHighestSeq;   ///< Wrap cycles in the high 16 bits (RFC 3550 A.1).
    uint32_t expected;             ///< RFC 3550 A.3: extended highest − base + 1. 0 before any packet.
    int32_t  cumulativeLost;       ///< packetsLost − packetsRecovered − packetsLateAfterGiveUp.
    uint32_t jitter;               ///< RFC 3550 A.8, 90 kHz units.
} ManifoldRTPReception;

/// Cheap: a handful of fields, not the whole stats struct. Caller must serialize against the
/// producer thread, as for CopyStats.
void ManifoldRTPReceiverCopyReception(const ManifoldRTPReceiver *receiver,
                                           ManifoldRTPReception *out);

/// Copies the counters out. Caller must serialize against the producer thread.
void ManifoldRTPReceiverCopyStats(const ManifoldRTPReceiver *receiver, ManifoldRTPReceiverStats *outStats);

#ifdef __cplusplus
}
#endif

#endif /* MANIFOLD_RTP_RECEIVER_H */
