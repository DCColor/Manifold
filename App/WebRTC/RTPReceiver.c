//
//  RTPReceiver.c
//  Manifold
//
//  The codec-neutral half of WHEP's video depacketizer. See RTPReceiver.h for the contract.
//
//  Split out of H264Depacketizer.c (docs/HEVC_WHEP_PLAN.md §4, Stage 1a). Packets behind a missing one are
//  held for its repair since Stage 3b: HOLDING FOR A REPAIR, below.
//
//  ── NACK, AND WHAT IS DELIBERATELY NOT IMPLEMENTED ─────────────────────────
//
//    * NACK lives here. libdatachannel has no receive-side NACK
//      generator in any version — rtcpnackresponder.hpp is the SEND side, and
//      there is no rtcpnackrequester.hpp on master either — so the decision of
//      WHICH sequence numbers to ask for, WHEN, and when to stop is made in
//      this file, against the outstanding table below. The RFC 4585 encoding
//      and the sending are the caller's: see the sink typedef in the header,
//      which is what keeps this file pure C with no libdatachannel in it.
//
//      NO RTX UNWRAPPING, deliberately. The server retransmits on the ORIGINAL
//      SSRC with the ORIGINAL sequence number, so a recovered packet arrives as
//      an ordinary out-of-order packet and is claimed by the `delta <= 0` branch
//      like any other late arrival. Nothing on the receive side needed changing
//      to accept one.
//

#include "RTPReceiver.h"
#include "RTCPWire.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

// RTP header, RFC 3550 §5.1
#define MD_RTP_HEADER_BYTES       12u

// ── LOSS ACCOUNTING ──────────────────────────────────────────────────────────────────
//
// `packetsLost` is incremented at gap-detection time with zero lookahead and is NEVER
// revisited. That was already true before this table existed, and it is deliberately still
// true — but on its own it is not a count of genuine loss, and the previous generation of
// counters got into trouble by letting people read it as one.
//
// So a declared-missing sequence number is now TRACKED until one of two things happens:
//
//     it arrives   → packetsRecovered++      (and its delay is accumulated)
//     it ages out  → packetsStillMissing++   ← THIS is genuine loss
//
// and until either happens it is counted in `packetsOutstanding`. The identity
//
//     packetsLost == packetsRecovered + packetsStillMissing + packetsOutstanding
//
// therefore holds at EVERY snapshot, which is what makes the totals line self-checking: if it
// does not balance, this file is wrong, and nobody has to audit the source to find out what a
// counter meant.
//
// ⚠️ WHY `packetsLost` KEEPS ITS OLD MEANING RATHER THAN BECOMING "STILL LOST".
// Two reasons, and the second is the load-bearing one:
//   1. It is knowable at the instant it is observed. "Still lost" is only knowable once the
//      window closes, so a counter with that meaning necessarily LAGS — a 1 Hz window line
//      would report a value for a second that has not finished being decided, and a session
//      total would be wrong by whatever was still outstanding at teardown.
//   2. Runs A–D are baselines. Run C's `lost=203` is the number the NACK work is measured
//      against. Silently redefining the counter that produced it would make every historical
//      figure in docs/WHEP_LOADED_NETWORK_FINDINGS.md incomparable with anything measured
//      afterwards — the numbers would still print, and would quietly mean something else.
//
// The old "lost − reorder is the closer estimate of genuine loss" relationship is now
// OBSOLETE and should not be used: it was an estimate built by subtracting two independently
// kept tallies, and it silently included duplicates. `packetsStillMissing` measures the same
// thing directly. `packetsReordered` is unchanged and still counts every `seq <= highestSeq`
// arrival, so `packetsRecovered` is a SUBSET of it — the remainder being duplicates and
// stragglers we were no longer waiting for.

// ── BURSTS AND STORMS ────────────────────────────────────────────────────────────────
//
// The measured worst seconds on the Wi-Fi path were `lost=43` and `lost=48` (Run C; see
// docs/WHEP_LOADED_NETWORK_FINDINGS.md §8). Forty-eight missing sequence numbers at once is the
// case that decides the shape of a requester, because the naive answer — one request per missing
// packet, retried — puts a burst of new traffic onto a link that has just demonstrated it cannot
// carry the traffic it already had. What follows is DELIBERATE, not emergent.
//
// THREE MECHANISMS, IN INCREASING ORDER OF SEVERITY.
//
// 1. COALESCE, ALWAYS. A request carries a LIST, not a packet. RFC 4585's Generic NACK encodes a
//    16-bit PID plus a 16-bit bitmask of the sixteen sequence numbers after it, so seventeen
//    consecutive missing packets cost ONE four-byte field. A contiguous burst of 48 is three
//    fields — one small RTCP packet, not 48 packets. The encoding itself belongs to the caller
//    (see the sink typedef in the header); what this file guarantees is that everything due at
//    the same instant is handed over in ONE call, in ascending sequence order, so that it CAN be
//    packed that way. MD_NACK_SEQS_PER_SERVICE bounds a single call; the remainder goes out on
//    the next packet, which at a few hundred packets a second is microseconds later.
//
// 2. A RATE CEILING, for the pathological case. `budgetSeqsPerSecond` is a token bucket over
//    sequence numbers requested, retries included. The default of 200/s sits deliberately ABOVE
//    the measured worst case — 48 lost in a second, asked at most three times each, is 144 — so
//    it does not shape an ordinary loss event. It exists to bound an unbounded feedback loop on
//    a link that is failing. Refusals are counted in `nackSeqsSuppressedByRate`, never silent.
//
// 3. A WIDTH CEILING, above which retransmission is simply the WRONG TOOL. A single gap wider
//    than `maxGapToRequest` (default 64 — roughly four frames at the measured packet rate) is
//    not a loss event, it is an OUTAGE. Asking for three hundred packets back from a link that
//    has just failed to deliver three hundred packets is precisely the storm this policy exists
//    to prevent, and the access units they belong to are unreconstructable either way. Such a
//    gap is counted (`nackGapsTooLarge`), written off immediately, and left to the keyframe
//    path: a PLI costs one request and one intra frame, whatever the width of the hole.
//
//    That ceiling also bounds the WORK done here. Without it, a 30 000-wide gap would walk the
//    declare loop 30 000 times, each iteration scanning a full table for a victim to evict —
//    tens of millions of operations on libdatachannel's receive thread, for a frame that cannot
//    be rebuilt. The gap is now recognised for what it is BEFORE the loop, not survived by it.

// ── TOMBSTONES: TELLING A SHORT WINDOW FROM A LOSSY LINK ──────────────────────────────
//
// A slot is not freed the moment its packet is written off. It is kept, marked, for one further
// window, so that if the packet does turn up after all we can say so — `packetsLateAfterGiveUp`.
//
// That distinction is not cosmetic and it is not for us. A packet that arrives 420 ms after it
// was declared missing, against a 400 ms window, was never lost: we asked for it, it came, and
// we had stopped listening. The remedy is a larger cushion, which is a SETTING, and the user is
// the one who chose it. Without this counter that user sees a picture breaking up with loss
// numbers indistinguishable from a genuinely lossy link, and no reason to suspect the preset.
//
// A tombstone does NOT revise `packetsStillMissing` back down — see the header for why.

// ── AU COMPLETENESS: WHICH FRAMES ARE SAFE TO SUBMIT ─────────────────────────────────
//
// ⚠️ THIS IS THE FIX FOR "ONE LOST PACKET COSTS A SECOND OF VIDEO". Until it existed, a frame
// missing a slice was assembled anyway and handed to VideoToolbox, which rejected it with
// kVTVideoDecoderBadDataErr; the decoder then treated its reference state as poisoned, armed its
// wait-for-IDR gate, and dropped EVERY frame until the next keyframe. 0.45% packet loss produced
// 17% frame loss. The cost was never the lost packet — it was the rejected submission.
//
// TWO HOLES HAD TO BE CLOSED, AND ONLY ONE OF THEM WAS EVEN VISIBLE.
//
//   1. THE FRAGMENTED CASE, which LOOKED handled. A gap mid-NAL calls abandonFragment, which
//      throws away the partial NAL and counts `fuaDropped`. But abandoning the FRAGMENT is not
//      abandoning the ACCESS UNIT: the AU stayed open, kept whatever slices had already been
//      appended, and was emitted at the marker bit — short one slice and structurally valid.
//      The fragment counter moved, so it read as handled. It was not.
//
//   2. THE UNFRAGMENTED CASE, WHICH LEFT NO TRACE AT ALL. A slice small enough to fit one RTP
//      packet is sent as a single-NAL packet. Lose it and there is no fragment to abandon, no
//      counter to move, and nothing anywhere in this file that knew the frame was short. This is
//      the common case for P-frames, and it is the one the defect was actually about.
//
// THE RULE. Both are the same question — is this frame's packet run intact? — so both get the
// same answer, and it is a SEQUENCE question, which means it belongs here and not in the
// builder. The builder sees complete NAL units and cannot tell two slices from three-minus-one;
// a slice header carries `first_mb_in_slice` but no count of the slices that were sent.
//
// A TIMESTAMP GROUP is every packet sharing one RTP timestamp — one frame's worth, parameter-set
// packets included. RFC 3550 sends a group's packets consecutively, so:
//
//     A frame is COMPLETE iff its packets form an UNBROKEN sequence-number run, and that run is
//     closed either by a MARKER BIT, or by the immediately-adjacent packet bearing the next
//     timestamp.
//
// Anything else and the frame is marked damaged and DISCARDED — see
// ManifoldH264AccessUnitBuilderMarkAccessUnitDamaged for why discarding beats submitting.
//
// ⚠️ ADJACENCY, NOT "DID A MARKER ARRIVE". The obvious test — treat every AU closed by a
// timestamp change as a lost marker — is wrong, and wrong in the catastrophic direction: a
// sender that simply does not set marker bits closes EVERY AU that way and would have 100% of
// its frames discarded. Testing whether the closing packet directly follows the group's last
// packet is correct for both senders, and needs no heuristic about which kind we are talking to.
//
// ⚠️ A NON-ADJACENT GROUP START DAMAGES THE NEW GROUP TOO, and that is deliberate over-drop.
// When packets are missing between two groups we cannot tell whether they were the old group's
// tail, the new group's head, or whole frames in between — the packets are missing, so their
// timestamps are missing with them. Both ends are marked. The cost when the guess is wrong is
// ONE extra skipped frame, and it can only be wrong when a loss burst aligns exactly with frame
// boundaries; the cost of guessing the other way is a submitted partial frame, which is the
// second of video this whole block exists to stop. Cheap insurance, bought knowingly.
//
// ⚠️ THIS RULE SEES PACKETS IN SEQUENCE ORDER, NOT ARRIVAL ORDER. What reaches it has been through
// HOLDING FOR A REPAIR, below, so a hole here is one that was waited for and never filled. A packet
// that arrives after its place has passed is not shown to it at all: NAL units appended out of order
// are forbidden by main and high profile, and VideoToolbox rejects them.

// ── HOLDING FOR A REPAIR ─────────────────────────────────────────────────────────────
//
// Until Stage 3b (docs/HEVC_WHEP_PLAN.md §4) a missing packet condemned its frame on the spot. The
// repair then arrived 11 to 27 ms later on average, into a stream with some 280 ms still in hand, and
// was thrown away: `packetsRecovered` climbed while frames were skipped.
//
// Now the packets behind a hole WAIT, in order, until one of these ends the wait:
//
//   1. the missing packet arrives: everything up to the next hole is released;
//   2. the frame with the hole is DUE (`ManifoldRTPTimeLeftHandler`). This is the only deadline that
//      matters, and it is not a constant: it is asked for again on every packet;
//   3. nothing is coming: the hole is too wide to have been asked for, or `recoveryWindowMs` has
//      written its packets off;
//   4. there is no room (MD_HOLD_CAP).
//
// 2, 3 and 4 give the hole up: that frame is skipped by the rule above, its packets are not asked for
// again, and what was behind it is released.
//
// WITH NOTHING MISSING THIS IS ONE COMPARISON. The next expected packet goes straight through, without
// being copied and without the clock being asked anything.
//
// WHICH FRAME HAS THE HOLE. The missing packets took their timestamps with them. If the last frame
// released is still open, the hole starts in it. If it had closed, the hole is taken to belong to the
// first frame held: a frame missing altogether was due earlier than that, but it is still worth having
// late, because the ones after it are decoded from it.

#define MD_HOLD_CAP               2048u  // packets, a power of two. 300 ms at about 65 Mb/s
/// A packet this far behind, never declared missing, and followed by its successor, is a sender that
/// restarted its numbering (RFC 3550 A.1's MAX_MISORDER and its two-in-sequence test).
#define MD_RESTART_DISTANCE       100

#define MD_OUTSTANDING_CAP        512u   // fixed; the receive path never allocates
#define MD_OUTSTANDING_SWEEP      8u     // slots aged per packet — bounds the per-packet cost
#define MD_NACK_SEQS_PER_SERVICE  64u    // sequence numbers handed to the sink in one call

// Policy defaults. Stated here once and nowhere else; the header documents what each one means
// and why it is a parameter rather than a constant.
#define MD_DEFAULT_RECOVERY_MS    400u
#define MD_DEFAULT_FIRST_ASK_MS   0u
#define MD_DEFAULT_RETRY_MS       40u
#define MD_DEFAULT_MAX_RETRIES    2u
#define MD_DEFAULT_MAX_GAP        64u
#define MD_DEFAULT_BUDGET_PER_SEC 200u

/// Attribution floor = rttUsMin / 2. See the note on `attributionFloorRttDivisor` in the header
/// for why a fraction of a MEASURED round trip rather than a fixed millisecond threshold, and
/// why the minimum rather than the mean.
#define MD_DEFAULT_FLOOR_RTT_DIVISOR 2u

/// The control group, declared-missing sequence numbers deliberately NOT requested, is OFF. See
/// MDDeclareMissing for the experiment. It ran at 100 until 2026-12-24, when a withheld request cost
/// nothing because a repair could not be used anyway. It can now, so each one would cost a frame.
#define MD_DEFAULT_CONTROL_PER_MILLE 0u

/// The signalling POST is TCP+TLS to an HTTP endpoint including the server's SDP work, so it
/// OVERSTATES the UDP media round trip. Quartered before use: still far above any real floor,
/// still well under a plausible media RTT, and biased the safe way (a floor that is too low
/// admits late originals; one that is too high discards genuine retransmits).
#define MD_SIGNALLING_RTT_DISCOUNT 4u

/// `nextAskNs` sentinel: this sequence number will never be asked for again.
#define MD_NEVER_ASK              UINT64_MAX

enum {
    MD_SLOT_FREE = 0,        ///< calloc leaves every slot here, which is why FREE must be zero
    MD_SLOT_OUTSTANDING,     ///< declared missing, window open — the identity's third term
    MD_SLOT_WRITTEN_OFF,     ///< window closed; kept as a tombstone so a late arrival is visible
};

typedef struct {
    uint64_t declaredNs;     ///< When the gap that implied this sequence number was detected.
    uint64_t nextAskNs;      ///< Earliest time it may be requested again; MD_NEVER_ASK when done.
    /// When the FIRST request for this sequence number was handed to the sink; 0 = never asked.
    ///
    /// ⚠️ NOT DERIVABLE FROM `nextAskNs`, which is why it is stored separately at the cost of
    /// eight bytes a slot: `nextAskNs` is overwritten by every retry and by MD_NEVER_ASK, so by
    /// the time an arrival is classified the moment of the first ask is long gone. Without it
    /// the only available origin is `declaredNs`, which includes `firstAskDelayMs` and the
    /// service-loop pass — our own scheduling, charged to the network.
    uint64_t firstAskNs;
    uint16_t seq;
    uint8_t  asks;           ///< Requests sent for it so far.
    uint8_t  state;          ///< MD_SLOT_*
    /// Deliberately withheld from the requester as a control observation. DISTINCT FROM
    /// `asks == 0`, which also covers a request the rate governor swallowed or one the hold-off
    /// has not reached yet — those are accidents, this is the experiment.
    uint8_t  control;
} MDOutstanding;

/// One packet waiting behind a hole, in the slot its sequence number names.
typedef struct {
    uint8_t *data;               ///< The payload alone. Buffers move between slots; see MDHold.
    size_t   capacity;
    size_t   size;
    uint64_t arrivedNs;
    uint32_t timestamp;
    bool     marker;
    bool     held;
} MDHeld;

struct ManifoldRTPReceiver {
    int      payloadType;          // -1 = latch the first one seen
    uint32_t ssrc;
    bool     haveSSRC;

    bool     haveSeq;
    uint16_t highestSeq;           // highest sequence number seen (RFC 3550 s_max)
    /// RFC 3550 A.1 `cycles`: sequence-number wraps, SHIFTED (a multiple of 65536), so the extended
    /// highest sequence number is `seqCycles + highestSeq`. Advanced only where `highestSeq` moves
    /// forward — a late packet from before a wrap must not count one.
    uint32_t seqCycles;
    uint16_t baseSeq;              // RFC 3550 A.1 base_seq: the first sequence number seen
    /// RFC 3550 A.8 interarrival jitter, for the Receiver Report. See ManifoldRTCPJitterUpdate.
    ManifoldRTCPJitter jitter;

    // Declared-missing sequence numbers awaiting a verdict. See LOSS ACCOUNTING above.
    MDOutstanding outstanding[MD_OUTSTANDING_CAP];
    unsigned int  outstandingCount;   // MD_SLOT_OUTSTANDING only
    unsigned int  tombstoneCount;     // MD_SLOT_WRITTEN_OFF only
    unsigned int  sweepCursor;
    uint64_t      nextServiceNs;      // earliest nextAskNs in the table; MD_NEVER_ASK = nothing due

    // Anti-storm token bucket. See BURSTS AND STORMS, mechanism 2.
    uint64_t      budgetTokens;
    uint64_t      budgetRefilledNs;

    /// Counts declarations so every Nth can be withheld as a control. See MDDeclareMissing.
    uint64_t      declareCounter;

    // The policy, plus the three durations pre-multiplied into nanoseconds so the receive path
    // never divides or multiplies to compare a deadline.
    ManifoldRTPLossPolicy policy;
    uint64_t      recoveryWindowNs;
    uint64_t      firstAskDelayNs;
    uint64_t      retryIntervalNs;

    ManifoldRTPNackRequestHandler nackHandler;
    void                      *nackContext;

    // ── Holding for a repair (see HOLDING FOR A REPAIR above) ────────────────
    bool     haveNext;
    uint16_t nextSeq;              // the next one to release; anything past it waits
    MDHeld   hold[MD_HOLD_CAP];    // indexed by seq % MD_HOLD_CAP; only seqs past nextSeq are held
    unsigned int heldCount;
    /// Buffers of released packets, kept for the next ones: a stack of slots with a buffer and no packet.
    uint8_t *spare[MD_HOLD_CAP];
    size_t   spareCapacity[MD_HOLD_CAP];
    unsigned int spareCount;
    bool     waiting;              // the hole at nextSeq is being waited at
    uint16_t waitBehind;           // the first packet held behind it when the wait began
    uint64_t waitSinceNs;
    uint64_t waitUntilNs;
    bool     restartSuspected;
    uint16_t restartSeq;
    ManifoldRTPTimeLeftHandler timeLeftHandler;
    void                      *timeLeftContext;

    // ── AU completeness (see AU COMPLETENESS above) ──────────────────────────
    // The packet run of the timestamp group currently arriving. `tsRunNextSeq` is the sequence
    // number the group's next packet must carry; anything else is a hole. Three fields and two
    // comparisons per packet — this test costs nothing on the receive path.
    bool     tsRunValid;
    uint32_t tsRunTimestamp;
    uint16_t tsRunNextSeq;
    /// This group already sent its marker bit, so its frame is CLOSED. Any further packet
    /// bearing the same timestamp is a straggler, and the access unit it would reopen could only
    /// ever be a fragment of a frame already emitted. See the guard in the sameGroup branch.
    bool     tsRunClosedByMarker;

    // Everything that depends on the codec: payload parsing, fragments, and the access unit.
    ManifoldRTPPayloadFormat format;
    void                    *formatContext;

    ManifoldRTPReceiverStats stats;
};

/// Monotonic nanoseconds. Never allocates, never blocks — safe on the receive path.
static uint64_t MDNowNs(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

/// Release a slot outright, keeping the two censuses correct whatever state it was in.
static void MDFreeSlot(ManifoldRTPReceiver *dp, unsigned int i) {
    if (dp->outstanding[i].state == MD_SLOT_OUTSTANDING)      dp->outstandingCount--;
    else if (dp->outstanding[i].state == MD_SLOT_WRITTEN_OFF) dp->tombstoneCount--;
    dp->outstanding[i].state = MD_SLOT_FREE;
}

/// The window closed with no arrival: GENUINE LOSS. The slot becomes a tombstone rather than
/// being freed, so that an arrival after this moment can still be told apart from one that never
/// came at all. See TOMBSTONES above.
static void MDWriteOffSlot(ManifoldRTPReceiver *dp, unsigned int i) {
    dp->outstanding[i].state     = MD_SLOT_WRITTEN_OFF;
    dp->outstanding[i].nextAskNs = MD_NEVER_ASK;
    dp->outstandingCount--;
    dp->tombstoneCount++;
    dp->stats.packetsStillMissing++;
    // Charged to whichever arm declared it, so each arm's recovery RATE is computable:
    //   rate = <arm>Recovered / <arm>Declared, with the remainder written off here.
    if (dp->outstanding[i].control) dp->stats.controlStillMissing++;
    else                            dp->stats.askedStillMissing++;
}

/// Age a bounded number of slots. Called once per packet, so the cost per packet is O(SWEEP)
/// rather than O(CAP) — the whole table is still swept every CAP/SWEEP packets, which at any
/// realistic packet rate is far inside the recovery window.
static void MDSweepOutstanding(ManifoldRTPReceiver *dp, uint64_t now) {
    if (dp->outstandingCount == 0 && dp->tombstoneCount == 0) return;
    for (unsigned int n = 0; n < MD_OUTSTANDING_SWEEP; n++) {
        const unsigned int i = dp->sweepCursor;
        dp->sweepCursor = (dp->sweepCursor + 1u) % MD_OUTSTANDING_CAP;
        MDOutstanding *slot = &dp->outstanding[i];
        const uint64_t age = now - slot->declaredNs;
        if (slot->state == MD_SLOT_OUTSTANDING) {
            if (age >= dp->recoveryWindowNs) MDWriteOffSlot(dp, i);
        } else if (slot->state == MD_SLOT_WRITTEN_OFF) {
            // A tombstone lives one FURTHER window: long enough that a retransmit which merely
            // missed the deadline is still recognised, short enough that the table stays mostly
            // free for the live entries that need the slots.
            if (age >= 2u * dp->recoveryWindowNs) MDFreeSlot(dp, i);
        }
    }
}

/// Record `seq` as declared missing. `ask` is false when the gap was too wide to be worth
/// requesting — the sequence number is still tracked to a verdict, it is simply never asked for.
static void MDDeclareMissing(ManifoldRTPReceiver *dp, uint16_t seq, uint64_t now, bool ask) {
    if (dp->outstandingCount + dp->tombstoneCount >= MD_OUTSTANDING_CAP) {
        // Evict the oldest TOMBSTONE by preference: it has already reached a verdict, so losing
        // it costs only the ability to notice a very late arrival. Only when there are none does
        // a live entry get written off early — that is what `outstandingOverflow` counts.
        const uint8_t wanted = dp->tombstoneCount > 0 ? MD_SLOT_WRITTEN_OFF : MD_SLOT_OUTSTANDING;
        unsigned int victim = MD_OUTSTANDING_CAP;
        uint64_t oldest = UINT64_MAX;
        for (unsigned int i = 0; i < MD_OUTSTANDING_CAP; i++) {
            if (dp->outstanding[i].state != wanted) continue;
            if (dp->outstanding[i].declaredNs < oldest) { oldest = dp->outstanding[i].declaredNs; victim = i; }
        }
        if (victim == MD_OUTSTANDING_CAP) return;    // unreachable while the counts are correct
        if (wanted == MD_SLOT_OUTSTANDING) {
            MDWriteOffSlot(dp, victim);
            dp->stats.outstandingOverflow++;
        }
        MDFreeSlot(dp, victim);
    }
    for (unsigned int n = 0; n < MD_OUTSTANDING_CAP; n++) {
        const unsigned int i = (seq + n) % MD_OUTSTANDING_CAP;   // seq-keyed, linear probe
        MDOutstanding *slot = &dp->outstanding[i];
        if (slot->state != MD_SLOT_FREE) continue;
        // ── THE CONTROL GROUP ───────────────────────────────────────────────────────────────
        //
        // ⚠️ WITHOUT THIS, "THE PACKET CAME BACK AFTER WE ASKED" IS NOT EVIDENCE OF ANYTHING.
        // A retransmit and a late original arrive identically — same SSRC, same sequence number,
        // no marker of any kind — so a recovery rate measured only on packets we asked for is
        // consistent with the server retransmitting everything and equally consistent with it
        // ignoring us entirely while a congested queue delivers late.
        //
        // So, when `controlGroupPerMille` is set, that share of the declared-missing sequence numbers
        // (it was one in ten) is NEVER REQUESTED. Those recoveries
        // are late originals BY CONSTRUCTION — nothing was sent that could have caused them. The
        // comparison is then a controlled one:
        //
        //     recovery rate(asked) ≈ recovery rate(control)  →  our NACKs are achieving nothing
        //     recovery rate(asked) >  recovery rate(control)  →  retransmission is real, and the
        //                                                        excess IS the measured benefit
        //
        // DETERMINISTIC, NOT RANDOM: a fixed stride of declarations, counted. A receive path has no
        // business holding an RNG, and a fixed stride makes a session reproducible and the
        // arithmetic checkable by hand. The stride is uncorrelated with anything about the
        // network — loss events do not arrive in tens — so it does not bias the sample.
        bool control = false;
        if (dp->policy.controlGroupPerMille > 0) {
            dp->declareCounter++;
            control = (dp->declareCounter * dp->policy.controlGroupPerMille) / 1000u
                    != ((dp->declareCounter - 1) * dp->policy.controlGroupPerMille) / 1000u;
        }

        slot->declaredNs = now;
        slot->seq        = seq;
        slot->asks       = 0;
        slot->firstAskNs = 0;
        slot->control    = control ? 1u : 0u;
        if (control) {
            dp->stats.controlDeclared++;
            ask = false;                 // the whole point: it is never requested
        } else {
            dp->stats.askedDeclared++;
        }
        slot->state      = MD_SLOT_OUTSTANDING;
        slot->nextAskNs  = ask ? now + dp->firstAskDelayNs : MD_NEVER_ASK;
        dp->outstandingCount++;
        if (slot->nextAskNs < dp->nextServiceNs) dp->nextServiceNs = slot->nextAskNs;
        return;
    }
}

// Round-trip probe and attribution floor. Defined below, beside MDServiceNacks where the rest of
// the request machinery lives, but used by MDClaimLate above it — declared here rather than moved
// so the probe reads next to the requester it borrows.
static uint64_t MDAttributionFloorUs(const ManifoldRTPReceiver *dp);
static unsigned int MDLatencyBucket(uint64_t us);

/// A packet arrived with a sequence number at or below the highest seen. If it is one we had
/// declared missing, reach a verdict on it — and distinguish the two ways it can be too late.
/// True if it was one of those.
static bool MDClaimLate(ManifoldRTPReceiver *dp, uint16_t seq, uint64_t now) {
    for (unsigned int n = 0; n < MD_OUTSTANDING_CAP; n++) {
        const unsigned int i = (seq + n) % MD_OUTSTANDING_CAP;
        MDOutstanding *slot = &dp->outstanding[i];
        if (slot->state == MD_SLOT_FREE) return false;   // a free slot ends the probe run
        if (slot->seq != seq) continue;

        const uint64_t delay = now - slot->declaredNs;
        const uint64_t us    = delay / 1000u;
        if (slot->state == MD_SLOT_WRITTEN_OFF || delay >= dp->recoveryWindowNs) {
            // ARRIVED, BUT AFTER WE STOPPED WAITING — the WINDOW was the limit, not the network.
            // A slot still marked outstanding here only means the lazy sweep had not reached it
            // yet; the verdict is identical, and `packetsStillMissing` takes it here instead.
            if (slot->state == MD_SLOT_OUTSTANDING) dp->stats.packetsStillMissing++;
            dp->stats.packetsLateAfterGiveUp++;
            dp->stats.lateAfterGiveUpUsTotal += us;
            if (us > dp->stats.lateAfterGiveUpUsMax) dp->stats.lateAfterGiveUpUsMax = us;
        } else {
            dp->stats.packetsRecovered++;
            dp->stats.recoveryLatencyUsTotal += us;
            if (us > dp->stats.recoveryLatencyUsMax) dp->stats.recoveryLatencyUsMax = us;

            // ── THE CONTROLLED COMPARISON ──
            //
            // Recorded before the attribution below and independently of it. This pair of
            // distributions is the ONLY thing in this file that can answer "does asking help?",
            // because the control arm's recoveries are late originals by construction. The
            // attribution buckets below are a finer question asked of the treated arm alone.
            if (slot->control) {
                dp->stats.controlRecovered++;
                dp->stats.controlLatencyHistogram[MDLatencyBucket(us)]++;
                dp->stats.controlRecoveredUsTotal += us;
                if (us > dp->stats.controlRecoveredUsMax) dp->stats.controlRecoveredUsMax = us;
                if (us < dp->stats.controlRecoveredUsMin) dp->stats.controlRecoveredUsMin = us;
            } else {
                dp->stats.askedRecovered++;
                // ⚠️ RECORDED HERE, BEFORE THE ATTRIBUTION BRANCH BELOW, AND THAT POSITION IS THE
                // WHOLE POINT — nothing downstream can filter it.
                dp->stats.askedLatencyHistogram[MDLatencyBucket(us)]++;
                dp->stats.askedRecoveredUsTotal += us;
                if (us > dp->stats.askedRecoveredUsMax) dp->stats.askedRecoveredUsMax = us;
                if (us < dp->stats.askedRecoveredUsMin) dp->stats.askedRecoveredUsMin = us;
            }

            // ── ATTRIBUTION: could OUR request have caused this arrival? ──
            //
            // Three outcomes, and the first two are settled by fact rather than by threshold.
            // See the note on these counters in the header before changing the order: the
            // `asks == 0` test MUST come first, because a packet never asked for has no
            // first-ask time to measure against and would otherwise divide by a zero origin.
            if (slot->control) {
                // Withheld on purpose. It is a late original by construction, and saying so is
                // the point of the arm — it is not an accident of the requester's scheduling.
                dp->stats.recoveredUnrequested++;
            } else if (slot->asks == 0) {
                // Never requested — nothing was sent that this could be a reply to. The commonest
                // sources are a gap too wide to ask about, the rate governor, and simple speed:
                // with firstAskDelayMs at 0 the service loop still runs on the NEXT packet, so a
                // reordered packet arriving in the same breath is recovered before we ask.
                dp->stats.recoveredUnrequested++;
            } else {
                const uint64_t sinceAsk   = now - slot->firstAskNs;
                const uint64_t sinceAskUs = sinceAsk / 1000u;
                const uint64_t floorUs    = MDAttributionFloorUs(dp);
                if (floorUs == 0) {
                    // No round trip measured yet — no floor, so no verdict. Parking it here is
                    // the whole point: see `recoveredUnattributed` in the header.
                    dp->stats.recoveredUnattributed++;
                } else if (sinceAskUs < floorUs) {
                    // Arrived faster than the request could have reached the server. Physically
                    // cannot be a retransmit of it; it was already in flight.
                    dp->stats.recoveredBeforeFloor++;
                } else {
                    dp->stats.recoveredAttributable++;
                    dp->stats.attributableLatencyUsTotal += us;
                    if (us > dp->stats.attributableLatencyUsMax) dp->stats.attributableLatencyUsMax = us;
                    dp->stats.sinceAskUsTotal += sinceAskUs;
                    if (sinceAskUs > dp->stats.sinceAskUsMax) dp->stats.sinceAskUsMax = sinceAskUs;
                    if (sinceAskUs < dp->stats.sinceAskUsMin) dp->stats.sinceAskUsMin = sinceAskUs;
                }
            }
        }
        MDFreeSlot(dp, i);
        return true;
    }
    return false;
}

/// This one's place has been given up: a repair could no longer be used, so stop asking.
static void MDStopAsking(ManifoldRTPReceiver *dp, uint16_t seq) {
    for (unsigned int n = 0; n < MD_OUTSTANDING_CAP; n++) {
        MDOutstanding *slot = &dp->outstanding[(seq + n) % MD_OUTSTANDING_CAP];
        if (slot->state == MD_SLOT_FREE) return;
        if (slot->seq != seq) continue;
        slot->nextAskNs = MD_NEVER_ASK;
        return;
    }
}

/// Token bucket over sequence numbers requested per second. Burst capacity is one second's
/// worth, and the sub-token remainder is carried rather than discarded.
static void MDRefillBudget(ManifoldRTPReceiver *dp, uint64_t now) {
    const uint64_t rate = dp->policy.budgetSeqsPerSecond;
    if (rate == 0) { dp->budgetTokens = 0; return; }
    if (dp->budgetRefilledNs == 0) { dp->budgetRefilledNs = now; dp->budgetTokens = rate; return; }
    const uint64_t gained = (now - dp->budgetRefilledNs) * rate / 1000000000ull;
    if (gained == 0) return;
    dp->budgetTokens += gained;
    if (dp->budgetTokens > rate) dp->budgetTokens = rate;
    dp->budgetRefilledNs += gained * 1000000000ull / rate;
}

/// Ascending sequence order, wrap-aware, so the caller can pack the list into RFC 4585 bitmask
/// fields. Every outstanding sequence number is at or behind `highestSeq`, so
/// `age = highestSeq - seq` is a small unsigned value that orders them correctly ACROSS the
/// 16-bit wrap, where a plain numeric compare would not. Descending age is ascending sequence.
/// Insertion sort: `count` is bounded by MD_NACK_SEQS_PER_SERVICE and the input is nearly sorted.
static void MDSortBySeqAscending(uint16_t *seqs, unsigned int count, uint16_t highestSeq) {
    for (unsigned int i = 1; i < count; i++) {
        const uint16_t v    = seqs[i];
        const uint16_t vAge = (uint16_t)(highestSeq - v);
        unsigned int j = i;
        while (j > 0 && (uint16_t)(highestSeq - seqs[j - 1]) < vAge) { seqs[j] = seqs[j - 1]; j--; }
        seqs[j] = v;
    }
}

/// Which histogram bucket a latency falls in. Bounds mirror the comment on the counters.
static unsigned int MDLatencyBucket(uint64_t us) {
    const uint64_t ms = us / 1000u;
    if (ms <   2u) return 0;
    if (ms <   5u) return 1;
    if (ms <  10u) return 2;
    if (ms <  20u) return 3;
    if (ms <  40u) return 4;
    if (ms <  80u) return 5;
    if (ms < 160u) return 6;
    if (ms < 320u) return 7;
    return 8;
}

/// The floor currently in force, or 0 when there is no round-trip measurement and attribution is
/// therefore SUSPENDED. Zero is the "we do not know" signal and callers must branch on it.
static uint64_t MDAttributionFloorUs(const ManifoldRTPReceiver *dp) {
    if (dp->stats.rttUsMin == UINT64_MAX) return 0;

    // ⚠️ ONLY A ROUND TRIP MEASURED ON THE MEDIA PATH MAY DERIVE A FLOOR. THE SIGNALLING
    // MEASUREMENT MAY NOT, AND LETTING IT DO SO PRODUCED A WRONG ANSWER IN THE FIELD.
    //
    // The signalling POST is HTTPS to an HTTP endpoint including the server's SDP work. On a
    // real session it came back at ~716 ms; quartered and halved that put the floor at ~89 ms,
    // several times any plausible round trip to a Cloudflare edge. Every arrival that looked
    // like an actual retransmit — tens of milliseconds — was therefore binned
    // `recoveredBeforeFloor`, and the average of what survived the cut was reported as the
    // retransmit latency. It read 330 ms. It was the reordering tail with a confident name on it,
    // and it was within one step of being used to size the latency presets.
    //
    // A bad floor is worse than no floor: no floor puts arrivals in `recoveredUnattributed`,
    // which is visibly a non-answer, whereas a bad floor puts them in a bucket that LOOKS like an
    // answer. So until something measures the media path — RTX (RFC 4588) is the route, see
    // `ManifoldRttSource` — this returns 0 and attribution stays suspended. The signalling figure
    // is still reported, because knowing roughly how far away the server is remains useful; it
    // simply no longer classifies anything.
    switch ((ManifoldRttSource)dp->stats.rttSource) {
        case ManifoldRttSourceNone:        return 0;
        case ManifoldRttSourceSignalling:  return 0;
    }
    return 0;
}

/// Fold one measured round trip in and promote the source if this is a better one.
///
/// ⚠️ THE SOURCE ONLY EVER IMPROVES. A probe supersedes the signalling seed and nothing demotes
/// it back — a later timeout means we failed to measure, not that the path became unmeasurable,
/// and dropping to a coarser source would silently move the floor and with it the classification
/// of every subsequent arrival.
static void MDRecordRtt(ManifoldRTPReceiver *dp, uint64_t rttUs, int source) {
    if (rttUs == 0) return;
    if (source < dp->stats.rttSource) return;
    dp->stats.rttSource = source;
    dp->stats.rttUsLast = rttUs;
    if (rttUs < dp->stats.rttUsMin) dp->stats.rttUsMin = rttUs;
    dp->stats.attributionFloorUsInUse = MDAttributionFloorUs(dp);
}

/// Decide which outstanding sequence numbers are due to be asked for, and hand them over in one
/// call. Runs on the receive path, once per packet, and returns immediately in the common case
/// where nothing is outstanding — `nextServiceNs` is the gate that makes the O(CAP) scan below
/// cost nothing on a clean link.
static void MDServiceNacks(ManifoldRTPReceiver *dp, uint64_t now) {
    if (!dp->nackHandler || dp->outstandingCount == 0) return;
    if (now < dp->nextServiceNs) return;

    MDRefillBudget(dp, now);

    uint16_t due[MD_NACK_SEQS_PER_SERVICE];
    unsigned int count = 0;
    uint64_t nextService = MD_NEVER_ASK;

    for (unsigned int i = 0; i < MD_OUTSTANDING_CAP; i++) {
        MDOutstanding *slot = &dp->outstanding[i];
        if (slot->state != MD_SLOT_OUTSTANDING || slot->nextAskNs == MD_NEVER_ASK) continue;

        if (now < slot->nextAskNs) {
            if (slot->nextAskNs < nextService) nextService = slot->nextAskNs;
            continue;
        }

        // ⚠️ STOP ASKING FOR WHAT COULD NO LONGER ARRIVE IN TIME.
        //
        // One retry interval stands in for the round trip, because a receiver cannot derive an
        // RTT from sender reports alone — the DLSR arithmetic in RFC 3550 §6.4.1 runs the other
        // way. If even that optimistic estimate lands past the window, the reply would arrive
        // after the frame's display deadline: the request would be pure added traffic on a link
        // that is already losing packets, in exchange for a packet nobody can use.
        if (now + dp->retryIntervalNs > slot->declaredNs + dp->recoveryWindowNs) {
            slot->nextAskNs = MD_NEVER_ASK;
            continue;
        }

        if (dp->budgetTokens == 0) {
            dp->stats.nackSeqsSuppressedByRate++;
            slot->nextAskNs = MD_NEVER_ASK;
            continue;
        }
        if (count == MD_NACK_SEQS_PER_SERVICE) {
            nextService = now;               // the remainder goes out on the next packet
            continue;
        }

        dp->budgetTokens--;
        due[count++] = slot->seq;
        if (slot->asks == 0) slot->firstAskNs = now;   // stamped once; retries do not move it
        slot->asks++;
        if (slot->asks >= 1u + dp->policy.maxRetries) {
            slot->nextAskNs = MD_NEVER_ASK;
        } else {
            slot->nextAskNs = now + dp->retryIntervalNs;
            if (slot->nextAskNs < nextService) nextService = slot->nextAskNs;
        }
    }

    dp->nextServiceNs = nextService;
    if (count == 0) return;

    MDSortBySeqAscending(due, count, dp->highestSeq);
    dp->stats.nacksSent++;
    dp->stats.nackSeqsRequested += count;
    dp->nackHandler(due, count, dp->ssrc, dp->nackContext);
}

static uint16_t MDReadBE16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] << 8 | (uint16_t)p[1]);
}

static uint32_t MDReadBE32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | (uint32_t)p[3];
}

/// Pre-multiplies the three durations the receive path compares against, so that a deadline
/// test is a subtraction and never a multiply.
static void MDApplyPolicy(ManifoldRTPReceiver *dp) {
    dp->recoveryWindowNs = (uint64_t)dp->policy.recoveryWindowMs * 1000000ull;
    dp->firstAskDelayNs  = (uint64_t)dp->policy.firstAskDelayMs  * 1000000ull;
    dp->retryIntervalNs  = (uint64_t)dp->policy.retryIntervalMs  * 1000000ull;
    dp->stats.attributionFloorUsInUse = MDAttributionFloorUs(dp);
}

// ── Public API ────────────────────────────────────────────────────────────────

ManifoldRTPReceiver *ManifoldRTPReceiverCreate(const ManifoldRTPPayloadFormat *format, void *formatContext) {
    if (!format || !format->handlePayload || !format->abandonFragment || !format->isAccessUnitOpen ||
        !format->markAccessUnitDamaged || !format->closeAccessUnit) return NULL;
    ManifoldRTPReceiver *dp = calloc(1, sizeof(*dp));
    if (!dp) return NULL;
    dp->format            = *format;
    dp->formatContext     = formatContext;
    dp->payloadType       = -1;
    dp->stats.payloadType = -1;
    dp->nextServiceNs     = MD_NEVER_ASK;
    // ⚠️ calloc leaves this ZERO, and zero is the identity for a MINIMUM — every comparison
    // would fail and the field would read 0 forever, which looks exactly like "we measured a
    // 0 µs round trip". The sentinel has to be the maximum, and the reader has to know that a
    // UINT64_MAX here means "no attributable recovery yet", not "infinitely slow".
    dp->stats.sinceAskUsMin = UINT64_MAX;
    dp->stats.rttUsMin        = UINT64_MAX;   // same sentinel argument as sinceAskUsMin above
    dp->stats.rttSource       = ManifoldRttSourceNone;
    dp->stats.askedRecoveredUsMin   = UINT64_MAX;
    dp->stats.controlRecoveredUsMin = UINT64_MAX;
    dp->policy            = ManifoldRTPDefaultLossPolicy();
    MDApplyPolicy(dp);
    return dp;
}

void ManifoldRTPReceiverDestroy(ManifoldRTPReceiver *dp) {
    if (!dp) return;
    for (unsigned int i = 0; i < MD_HOLD_CAP; i++) free(dp->hold[i].data);
    for (unsigned int i = 0; i < dp->spareCount; i++) free(dp->spare[i]);
    free(dp);
}

void ManifoldRTPReceiverSeedSignallingRttUs(ManifoldRTPReceiver *dp, uint64_t roundTripUs) {
    if (!dp || roundTripUs == 0) return;
    const uint64_t discounted = roundTripUs / MD_SIGNALLING_RTT_DISCOUNT;
    if (discounted == 0) return;
    MDRecordRtt(dp, discounted, ManifoldRttSourceSignalling);
}

void ManifoldRTPReceiverSetPayloadType(ManifoldRTPReceiver *dp, int payloadType) {
    if (!dp) return;
    dp->payloadType       = payloadType;
    dp->stats.payloadType = payloadType;
}

ManifoldRTPLossPolicy ManifoldRTPDefaultLossPolicy(void) {
    ManifoldRTPLossPolicy policy;
    policy.recoveryWindowMs    = MD_DEFAULT_RECOVERY_MS;
    policy.attributionFloorRttDivisor = MD_DEFAULT_FLOOR_RTT_DIVISOR;
    policy.controlGroupPerMille = MD_DEFAULT_CONTROL_PER_MILLE;
    policy.firstAskDelayMs     = MD_DEFAULT_FIRST_ASK_MS;
    policy.retryIntervalMs     = MD_DEFAULT_RETRY_MS;
    policy.maxRetries          = MD_DEFAULT_MAX_RETRIES;
    policy.maxGapToRequest     = MD_DEFAULT_MAX_GAP;
    policy.budgetSeqsPerSecond = MD_DEFAULT_BUDGET_PER_SEC;
    return policy;
}

void ManifoldRTPReceiverSetLossPolicy(ManifoldRTPReceiver *dp,
                                           const ManifoldRTPLossPolicy *policy) {
    if (!dp || !policy) return;
    ManifoldRTPLossPolicy applied = *policy;

    // Two fields are refused at zero rather than honoured, because zero DISABLES the instrument
    // instead of tuning it and the symptom is indistinguishable from a broken requester:
    //
    //   * a zero window writes every gap off on the next sweep, making `packetsRecovered`
    //     structurally zero — which reads exactly like "retransmission is not working";
    //   * a zero retry interval puts every retry on the very next packet, which is a storm by
    //     construction and would also make the can-it-still-arrive test above always true.
    //
    // There is no UPPER clamp on anything here. A preset asking for a long window is stating a
    // latency budget, and this file is not the place to overrule it.
    if (applied.recoveryWindowMs == 0) applied.recoveryWindowMs = dp->policy.recoveryWindowMs;
    if (applied.retryIntervalMs  == 0) applied.retryIntervalMs  = dp->policy.retryIntervalMs;
    // A zero floor is refused for the same class of reason: it does not tune the attribution
    // test, it DELETES it — every arrival becomes attributable and `recoveredBeforeFloor` goes
    // structurally to zero, which reads as "no late originals" when it means "not looking".
    // A zero divisor would divide by zero; a zero timeout would time every probe out before it
    // could be answered and strand us on `ManifoldRttSourceNone` forever. Both are refused for
    // the same reason as the two above: they disable the instrument rather than tune it.
    // `rttProbeIntervalSec == 0` IS honoured — that one legitimately means "do not probe", and
    // its consequence (attribution suspends) is visible in `recoveredUnattributed`.
    if (applied.attributionFloorRttDivisor == 0)
        applied.attributionFloorRttDivisor = dp->policy.attributionFloorRttDivisor;


    dp->policy = applied;
    MDApplyPolicy(dp);
}

void ManifoldRTPReceiverSetNackRequestHandler(ManifoldRTPReceiver *dp,
                                              ManifoldRTPNackRequestHandler handler, void *context) {
    if (!dp) return;
    dp->nackHandler = handler;
    dp->nackContext = context;
}

void ManifoldRTPReceiverSetTimeLeftHandler(ManifoldRTPReceiver *dp,
                                           ManifoldRTPTimeLeftHandler handler, void *context) {
    if (!dp) return;
    dp->timeLeftHandler = handler;
    dp->timeLeftContext = context;
}

/// One packet, in its turn. `seq` is `nextSeq`, or past it when the packets between were given up.
static void MDReleasePacket(ManifoldRTPReceiver *dp, uint16_t seq, uint32_t timestamp, bool marker,
                            const uint8_t *payload, size_t payloadSize) {
    // ── AU COMPLETENESS: IS THIS PACKET THE NEXT ONE OF THE GROUP IT JOINS? ──────────────
    //
    // Both questions are answered by the SAME two comparisons, taken here, BEFORE anything
    // below mutates the run — the timestamp-change flush needs `contiguous` measured against the
    // group that is ENDING, and the append below needs it measured against the group this packet
    // JOINS. They are the same reading. See AU COMPLETENESS at the top of this file.
    const bool sameGroup  = dp->tsRunValid && timestamp == dp->tsRunTimestamp;
    const bool contiguous = dp->tsRunValid && seq == dp->tsRunNextSeq;
    /// How many sequence numbers are missing immediately before this packet: the hole that was given
    /// up. Wrap-correct; after a sender restarts its numbering it is meaningless and enormous, which
    /// marks the damage it should.
    const uint16_t missingBefore = dp->tsRunValid ? (uint16_t)(seq - dp->tsRunNextSeq) : 0;

    if (sameGroup) {
        // A STRAGGLER AFTER THE MARKER BIT. This group's frame has already been emitted, so a
        // further packet carrying its timestamp opens a SECOND access unit that can only hold a
        // fragment of it. Condemn that fragment. (Reachable via a duplicate or a reordered
        // packet; SRTP replay protection makes it rare, which is not the same as impossible.)
        if (dp->tsRunClosedByMarker) {
            dp->format.markAccessUnitDamaged(dp->formatContext, ManifoldRTPDamageInterior);
        }
        // INTERIOR LOSS: a hole between two packets of the SAME frame. This is the case no
        // counter in this file could previously see — a lone unfragmented slice packet leaves
        // nothing behind when it is lost — and it is also every gap inside a fragmented NAL.
        //
        // Marked on the BUILDER rather than on a local flag because the access unit may not have
        // opened yet: a group's parameter-set packet arrives before its first slice, so a hole
        // between the two must be recorded somewhere that survives until the AU exists. The
        // builder's flag is armed independently of whether an AU is open, precisely for this.
        if (!contiguous) {
            dp->format.markAccessUnitDamaged(dp->formatContext, ManifoldRTPDamageInterior);
        }
    } else {
        // ── A GROUP BOUNDARY ────────────────────────────────────────────────────────────────
        //
        // A new timestamp means the previous access unit is over. This is the SAFETY NET for a
        // lost marker bit; the marker at the foot of this function is the primary signal. Both
        // boundaries stay here in the RTP layer — the builder only closes when told.
        const bool auWasOpen = dp->format.isAccessUnitOpen(dp->formatContext);
        if (auWasOpen) {
            // TAIL LOSS. The frame is being closed by a packet that does NOT directly follow its
            // last one, so the packets in between — including whichever carried its marker bit —
            // never arrived. ADJACENCY is the test, not the absence of a marker: a sender that
            // never sets marker bits closes every frame here with a perfectly adjacent packet
            // and is correctly judged complete. See AU COMPLETENESS.
            if (!contiguous) {
                dp->format.markAccessUnitDamaged(dp->formatContext, ManifoldRTPDamageTail);
            }
            dp->stats.accessUnitsByTimestamp++;
        }
        // UNCONDITIONAL, including when nothing is open. Flush is a no-op for a closed AU but it
        // is also what CLEARS the damage flag, and the flag has to be cleared at every group
        // boundary — otherwise a group that reported damage and then produced no access unit at
        // all (every slice lost, only its parameter sets received) would leave the flag armed and
        // condemn the NEXT, undamaged frame.
        dp->format.closeAccessUnit(dp->formatContext);

        // HEAD LOSS. This group's first packet does not directly follow the previous group's
        // last one, so something was lost across the boundary and we cannot tell which side it
        // belonged to — the packets are missing, so their timestamps are missing with them. Both
        // ends are marked: the old one just above, the new one here. Deliberate over-drop; see
        // AU COMPLETENESS for why it is the cheap direction.
        //
        // `dp->tsRunValid` excludes the first packet of the session, which has no predecessor to
        // be adjacent to and is not evidence of anything.
        //
        // ⚠️ ONE CASE IS PROVABLE AND IS EXEMPTED, BECAUSE IT IS THE COMMONEST ONE. An access
        // unit still OPEN at a boundary means the previous frame's marker packet was never
        // received — a marker would have flushed it. The missing run is contiguous and starts at
        // `tsRunNextSeq`, the immediate successor of that frame's last received packet, so its
        // FIRST element is that missing marker. If it is the ONLY element, every packet after it
        // arrived, the packet in hand IS the new frame's first, and the new frame is INTACT.
        //
        // That is a proof, not a heuristic, and without it every ordinary tail loss would take
        // the following frame down with it — doubling the cost of the single most common way a
        // frame gets damaged. With two or more missing the run can straddle the boundary and the
        // ambiguity is real again, so both ends are marked.
        const bool provablyOnlyTheMarker = auWasOpen && missingBefore == 1;
        if (dp->tsRunValid && !contiguous && !provablyOnlyTheMarker) {
            dp->format.markAccessUnitDamaged(dp->formatContext, ManifoldRTPDamageHead);
        }
        dp->tsRunValid          = true;
        dp->tsRunTimestamp      = timestamp;
        dp->tsRunClosedByMarker = false;
    }
    dp->tsRunNextSeq = (uint16_t)(seq + 1u);

    dp->format.handlePayload(dp->formatContext, payload, payloadSize, timestamp);

    if (marker) {
        dp->format.closeAccessUnit(dp->formatContext);
        dp->tsRunClosedByMarker = true;   // this frame is finished; see the straggler guard above
    }
}

/// The packets from `nextSeq` to just before `seq` will not be used, whether or not they still arrive.
static void MDGiveUpHole(ManifoldRTPReceiver *dp, uint16_t seq, uint64_t now) {
    const uint16_t missing = (uint16_t)(seq - dp->nextSeq);
    if (missing == 0) return;
    if (missing <= dp->policy.maxGapToRequest) {
        for (uint16_t k = 0; k < missing; k++) MDStopAsking(dp, (uint16_t)(dp->nextSeq + k));
    }
    if (dp->waiting) {
        const uint64_t us = (now - dp->waitSinceNs) / 1000u;
        dp->stats.holdWaitsExpired++;
        if (us > dp->stats.holdExpiredUsMax) dp->stats.holdExpiredUsMax = us;
        dp->waiting = false;
    } else {
        dp->stats.holdGapsNotWaited++;
    }
    // A gap mid-NAL means the reassembled NAL would be silently corrupt.
    dp->format.abandonFragment(dp->formatContext);
    if (dp->format.packetsGivenUp) dp->format.packetsGivenUp(dp->formatContext, missing);
    dp->nextSeq = seq;
}

/// How many are missing before the first packet held. Only with something held.
static uint16_t MDHoleWidth(const ManifoldRTPReceiver *dp) {
    uint16_t width = 0;
    while (width < MD_HOLD_CAP && !dp->hold[(uint16_t)(dp->nextSeq + width) % MD_HOLD_CAP].held) width++;
    return width;
}

/// Releases the first packet held, giving up the hole before it if there is one. Only with something held.
static void MDReleaseNext(ManifoldRTPReceiver *dp, uint64_t now) {
    const uint16_t seq = (uint16_t)(dp->nextSeq + MDHoleWidth(dp));
    MDGiveUpHole(dp, seq, now);
    MDHeld *slot = &dp->hold[seq % MD_HOLD_CAP];
    MDReleasePacket(dp, seq, slot->timestamp, slot->marker, slot->data, slot->size);
    dp->spare[dp->spareCount]           = slot->data;
    dp->spareCapacity[dp->spareCount++] = slot->capacity;
    memset(slot, 0, sizeof *slot);
    dp->heldCount--;
    dp->nextSeq = (uint16_t)(seq + 1u);
}

/// Keeps a copy of a packet that is not the next one. False only when there is no memory for it.
static bool MDHold(ManifoldRTPReceiver *dp, uint16_t seq, uint32_t timestamp, bool marker,
                   const uint8_t *payload, size_t size, uint64_t now) {
    MDHeld *slot = &dp->hold[seq % MD_HOLD_CAP];
    if (slot->held) return true;                       // a duplicate of one already held
    uint8_t *data = NULL;
    size_t capacity = 0;
    if (dp->spareCount > 0) { data = dp->spare[--dp->spareCount]; capacity = dp->spareCapacity[dp->spareCount]; }
    if (capacity < size) {
        const size_t wanted = size > 1500u ? size : 1500u;
        uint8_t *grown = realloc(data, wanted);
        if (!grown) { free(data); return false; }
        data = grown;
        capacity = wanted;
    }
    memcpy(data, payload, size);
    *slot = (MDHeld){ .data = data, .capacity = capacity, .size = size, .arrivedNs = now,
                      .timestamp = timestamp, .marker = marker, .held = true };
    dp->heldCount++;
    if (dp->heldCount > dp->stats.holdPacketsMax) dp->stats.holdPacketsMax = dp->heldCount;
    return true;
}

/// Whether the hole at `nextSeq` is still worth waiting at. Begins the wait if so, and moves its deadline.
static bool MDKeepWaiting(ManifoldRTPReceiver *dp, uint16_t missing, uint64_t now) {
    if (!dp->timeLeftHandler || missing > dp->policy.maxGapToRequest) return false;
    const uint16_t behind = (uint16_t)(dp->nextSeq + missing);
    const MDHeld  *first  = &dp->hold[behind % MD_HOLD_CAP];

    // The first of these packets was missed when the one behind them arrived, and written off this long after.
    const uint64_t since     = dp->waiting ? dp->waitSinceNs : first->arrivedNs;
    const uint64_t writeOff  = since + dp->recoveryWindowNs;
    if (now >= writeOff) return false;

    const bool open = dp->tsRunValid && !dp->tsRunClosedByMarker;
    const int64_t left = dp->timeLeftHandler(open ? dp->tsRunTimestamp : first->timestamp, dp->timeLeftContext);
    if (left <= 0) return false;

    if (!dp->waiting) {
        dp->waiting     = true;
        dp->waitSinceNs = since;
        dp->waitBehind  = behind;
        dp->stats.holdWaits++;
    }
    dp->waitUntilNs = (uint64_t)left < writeOff - now ? now + (uint64_t)left : writeOff;
    return true;
}

/// Releases everything that is in order, and every hole whose wait is over. Leaves nothing held, or a hole
/// that is being waited at.
static void MDReleaseWhatIsReady(ManifoldRTPReceiver *dp, uint64_t now) {
    for (;;) {
        // The packet the wait began behind has had its turn, or it is next: nothing before it is missing.
        if (dp->waiting && (int16_t)(dp->nextSeq - dp->waitBehind) >= 0) {
            const uint64_t us = (now - dp->waitSinceNs) / 1000u;
            dp->waiting = false;
            dp->stats.holdWaitsFilled++;
            dp->stats.holdFilledUsTotal += us;
            if (us > dp->stats.holdFilledUsMax) dp->stats.holdFilledUsMax = us;
        }
        if (dp->heldCount == 0) return;
        const uint16_t missing = MDHoleWidth(dp);
        if (missing > 0 && MDKeepWaiting(dp, missing, now)) return;
        MDReleaseNext(dp, now);
    }
}

void ManifoldRTPReceiverSubmit(ManifoldRTPReceiver *dp, const uint8_t *packet, size_t size) {
    if (!dp || !packet) return;

    dp->stats.packetsReceived++;

    if (size < MD_RTP_HEADER_BYTES)  { dp->stats.packetsMalformed++; return; }
    if ((packet[0] >> 6) != 2)       { dp->stats.packetsMalformed++; return; }   // version must be 2

    const uint8_t payloadType = packet[1] & 0x7Fu;

    // RTCP multiplexed onto the same 5-tuple (RFC 5761 §4 reserves 64–95 for the
    // RTCP packet types 200–206 mapped down). The bridge takes the video track's
    // RTCP in -ingestRTP: before it reaches this function (step 4e-1: no
    // RtcpReceivingSession is chained any more) — so a non-zero count here means
    // that interception has been bypassed.
    if (payloadType >= 72 && payloadType <= 76) { dp->stats.packetsRTCP++; return; }

    if (dp->payloadType < 0) {
        dp->payloadType       = payloadType;
        dp->stats.payloadType = payloadType;
    }
    if (payloadType != dp->payloadType) { dp->stats.packetsWrongPayloadType++; return; }

    const bool     marker    = (packet[1] & 0x80u) != 0;
    const uint16_t seq       = MDReadBE16(packet + 2);
    const uint32_t timestamp = MDReadBE32(packet + 4);
    const uint32_t ssrc      = MDReadBE32(packet + 8);

    // First SSRC wins. A second one is RTX or a simulcast layer we did not ask
    // for; mixing it into the same reassembly state would corrupt every NAL.
    if (!dp->haveSSRC) {
        dp->haveSSRC   = true;
        dp->ssrc       = ssrc;
        dp->stats.ssrc = ssrc;
    } else if (ssrc != dp->ssrc) {
        dp->stats.packetsWrongSSRC++;
        return;
    }

    // ── Header geometry: CSRCs, then the optional extension, then padding ────
    size_t offset = MD_RTP_HEADER_BYTES + 4u * (size_t)(packet[0] & 0x0Fu);
    if (size < offset) { dp->stats.packetsMalformed++; return; }

    if (packet[0] & 0x10u) {                       // X bit: one extension header
        if (size < offset + 4) { dp->stats.packetsMalformed++; return; }
        const size_t words = MDReadBE16(packet + offset + 2);
        offset += 4 + 4 * words;
        if (size < offset) { dp->stats.packetsMalformed++; return; }
    }

    size_t end = size;
    if (packet[0] & 0x20u) {                       // P bit: last byte is the pad count
        const uint8_t padding = packet[size - 1];
        if (padding == 0 || (size_t)padding > size - offset) { dp->stats.packetsMalformed++; return; }
        end = size - padding;
    }
    if (end <= offset) { dp->stats.packetsMalformed++; return; }

    // ── Sequence accounting, on arrival: what is missing is asked for at once ──
    bool wasMissing = false;
    const uint64_t nowNs = MDNowNs();
    MDSweepOutstanding(dp, nowNs);
    // RFC 3550 A.8, per received packet of this source, 90 kHz (RFC 6184 §8.2.1 and RFC 7798 §7.1
    // fix the clock for H.264 and HEVC). Arrival is the monotonic clock scaled into the same units;
    // only differences are used, so its origin is irrelevant.
    ManifoldRTCPJitterUpdate(&dp->jitter, (uint32_t)(nowNs * 9u / 100000u), timestamp);
    if (!dp->haveSeq) {
        dp->haveSeq    = true;
        dp->highestSeq = seq;
        dp->baseSeq    = seq;
    } else {
        const int16_t delta = (int16_t)(seq - dp->highestSeq);   // wraps correctly at 65535
        if (delta > 1) {
            const unsigned int missing = (unsigned int)(delta - 1);
            dp->stats.seqGaps++;
            dp->stats.packetsLost += missing;
            if (missing > dp->policy.maxGapToRequest) {
                // AN OUTAGE, NOT A LOSS EVENT. Written off whole, never tracked and never asked
                // for; the keyframe path is the recovery mechanism for a hole this wide. See
                // BURSTS AND STORMS, mechanism 3 — this branch is also what keeps the declare
                // loop below from walking a gap of tens of thousands of sequence numbers.
                //
                // The identity still balances: both terms move by the same `missing`.
                dp->stats.nackGapsTooLarge++;
                dp->stats.packetsStillMissing += missing;
            } else {
                // Each implied-missing seq is tracked until it arrives or ages out — see the
                // LOSS ACCOUNTING note — and requested in the meantime if a sink is installed.
                for (int16_t k = 1; k < delta; k++) {
                    MDDeclareMissing(dp, (uint16_t)(dp->highestSeq + (uint16_t)k), nowNs, true);
                }
            }
            if (seq < dp->highestSeq) dp->seqCycles += 65536u;   // advanced across the wrap
            dp->highestSeq = seq;
        } else if (delta <= 0) {
            dp->stats.packetsReordered++;
            // Was this one we had given up on? `packetsRecovered` is derived HERE — from the
            // outstanding table — and not from `packetsReordered`, which also counts
            // duplicates and stragglers we were never waiting for.
            wasMissing = MDClaimLate(dp, seq, nowNs);
            // Deliberately NOT rewinding highestSeq: this packet is late or a
            // duplicate. Whether it is still of use is decided below, by its place in the order.
        } else {
            if (seq < dp->highestSeq) dp->seqCycles += 65536u;   // advanced across the wrap
            dp->highestSeq = seq;
        }
    }

    // AFTER the sequence accounting, never before: servicing sorts by distance behind
    // `highestSeq`, and a request built from a stale highest would order the list wrongly across
    // the 16-bit wrap. Costs one comparison per packet when nothing is outstanding.
    MDServiceNacks(dp, nowNs);

    dp->stats.packetsAccepted++;
    dp->stats.lastRTPTimestamp = timestamp;

    const uint8_t *payload     = packet + offset;
    const size_t   payloadSize = end - offset;

    // ── ORDER ─ see HOLDING FOR A REPAIR at the top of this file ─────────────────────────
    if (!dp->haveNext) { dp->haveNext = true; dp->nextSeq = seq; }
    int16_t ahead = (int16_t)(seq - dp->nextSeq);

    if (ahead < 0) {
        const bool restarted = !wasMissing && -(int)ahead > MD_RESTART_DISTANCE
                            && dp->restartSuspected && seq == dp->restartSeq;
        if (!restarted) {
            // Its place has passed: a repair that lost the race, or a duplicate.
            dp->restartSuspected = !wasMissing && -(int)ahead > MD_RESTART_DISTANCE;
            dp->restartSeq       = (uint16_t)(seq + 1u);
            dp->stats.packetsTooLateToPlace++;
            return;
        }
        while (dp->heldCount > 0) MDReleaseNext(dp, nowNs);
        dp->nextSeq = seq;
        ahead       = 0;
    }
    dp->restartSuspected = false;
    if (wasMissing) dp->stats.packetsRepairedInTime++;

    if (ahead == 0) {
        MDReleasePacket(dp, seq, timestamp, marker, payload, payloadSize);
        dp->nextSeq = (uint16_t)(seq + 1u);
    } else {
        // Out of room: the oldest hole is given up, and the next, until this packet has a slot.
        while ((uint16_t)(seq - dp->nextSeq) >= MD_HOLD_CAP) {
            if (dp->heldCount == 0) { MDGiveUpHole(dp, seq, nowNs); break; }
            MDReleaseNext(dp, nowNs);
        }
        if (seq == dp->nextSeq || !MDHold(dp, seq, timestamp, marker, payload, payloadSize, nowNs)) {
            // Its turn after all, or no memory to keep it in.
            while (dp->heldCount > 0 && dp->nextSeq != seq) MDReleaseNext(dp, nowNs);
            if (dp->nextSeq != seq) MDGiveUpHole(dp, seq, nowNs);
            MDReleasePacket(dp, seq, timestamp, marker, payload, payloadSize);
            dp->nextSeq = (uint16_t)(seq + 1u);
        }
    }
    MDReleaseWhatIsReady(dp, nowNs);
}

void ManifoldRTPReceiverService(ManifoldRTPReceiver *dp) {
    if (!dp || dp->heldCount == 0) return;
    const uint64_t nowNs = MDNowNs();
    MDSweepOutstanding(dp, nowNs);
    MDServiceNacks(dp, nowNs);
    MDReleaseWhatIsReady(dp, nowNs);
}

uint64_t ManifoldRTPReceiverServiceDelayNs(const ManifoldRTPReceiver *dp) {
    if (!dp || dp->heldCount == 0) return 0;
    uint64_t at = dp->waitUntilNs;
    if (dp->nackHandler && dp->outstandingCount > 0 && dp->nextServiceNs < at) at = dp->nextServiceNs;
    const uint64_t nowNs = MDNowNs();
    return at > nowNs ? at - nowNs : 1u;
}

void ManifoldRTPReceiverFlush(ManifoldRTPReceiver *dp) {
    if (!dp) return;
    const uint64_t nowNs = MDNowNs();
    while (dp->heldCount > 0) MDReleaseNext(dp, nowNs);   // nothing more is coming
    dp->waiting  = false;
    dp->haveNext = false;
    dp->format.abandonFragment(dp->formatContext);
    // END OF STREAM. An access unit still open here never saw its marker bit and never saw the
    // next timestamp either, so by the rule above it is UNVERIFIABLE — and a frame caught
    // mid-arrival by teardown genuinely is incomplete. Marked, so the invariant "nothing partial
    // is ever emitted" holds at every exit and not merely on the steady-state path.
    //
    // ⚠️ THIS IS WHY A CLEAN SESSION STILL REPORTS ONE TAIL LOSS. Teardown lands at an arbitrary
    // instant, and at any given instant a frame is usually part-way through arriving. Subtract
    // one before reading `accessUnitsTailLoss` as a loss rate on a short session.
    if (dp->format.isAccessUnitOpen(dp->formatContext)) {
        dp->format.markAccessUnitDamaged(dp->formatContext, ManifoldRTPDamageTail);
    }
    dp->format.closeAccessUnit(dp->formatContext);
    dp->tsRunValid          = false;
    dp->tsRunClosedByMarker = false;
}

void ManifoldRTPReceiverCopyReception(const ManifoldRTPReceiver *dp, ManifoldRTPReception *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!dp) return;
    out->haveSSRC = dp->haveSSRC;
    out->ssrc     = dp->ssrc;
    out->haveSeq  = dp->haveSeq;
    out->extendedHighestSeq = dp->seqCycles + dp->highestSeq;
    out->expected = dp->haveSeq ? out->extendedHighestSeq - dp->baseSeq + 1u : 0;
    // RFC 3550's expected − received, from the loss accounting this file already keeps: every
    // sequence number declared missing, less the ones that turned up — inside the recovery window
    // or after it. Outstanding ones count as lost until they arrive, exactly as they would in A.3.
    const int64_t lost = (int64_t)dp->stats.packetsLost
                       - (int64_t)dp->stats.packetsRecovered
                       - (int64_t)dp->stats.packetsLateAfterGiveUp;
    out->cumulativeLost = lost > INT32_MAX ? INT32_MAX : (lost < INT32_MIN ? INT32_MIN : (int32_t)lost);
    out->jitter = ManifoldRTCPJitterValue(&dp->jitter);
}

void ManifoldRTPReceiverCopyStats(const ManifoldRTPReceiver *dp, ManifoldRTPReceiverStats *outStats) {
    if (!outStats) return;
    if (!dp) { memset(outStats, 0, sizeof(*outStats)); outStats->payloadType = -1; return; }
    *outStats = dp->stats;
    // Snapshot-time value, not a running tally: how many declared-missing seqs are still inside
    // the recovery window and so have no verdict yet. This is the term that makes
    //     packetsLost == packetsRecovered + packetsStillMissing + packetsOutstanding
    // balance at any instant. In a session total it should be small; a large value means the
    // session ended with a burst still in flight.
    outStats->packetsOutstanding = dp->outstandingCount;
}
