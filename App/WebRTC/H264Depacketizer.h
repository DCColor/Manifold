//
//  H264Depacketizer.h
//  Manifold
//
//  RFC 6184 H.264 RTP depacketizer — RTP packets in, complete NAL units out,
//  grouped into access units.
//
//  SCOPE. This file is the RFC 6184 payload format only: STAP-A and FU-A reassembly. Everything that
//  is about RTP rather than H.264 — header geometry, PT/SSRC latching, sequence and loss accounting,
//  NACK, the access-unit boundary — is RTPReceiver.h, shared with HEVCDepacketizer.h. Everything
//  downstream of "here is one complete NAL unit" — type classification, SPS/PPS extraction, AVCC
//  assembly — lives in H264AccessUnitBuilder.h, which the SRT path shares. ManifoldH264AccessUnit
//  and its handler typedef are defined there and re-exported through this header.
//
//  WHY THIS EXISTS. libdatachannel does NOT depacketize INBOUND media. Its
//  media handlers are packetizers (rtcSetH264Packetizer & co.) for the send
//  direction; on a recvonly track the message callback hands us RAW RTP, one
//  packet per callback, exactly as it came off the wire (post-SRTP-decrypt).
//  Turning that back into NAL units is our job, and this is it.
//
//  PURE C, NO DEPENDENCIES. Nothing here knows about libdatachannel,
//  Foundation, or VideoToolbox. It is a byte-in/byte-out state machine, which
//  keeps it trivially testable and keeps the linkage discipline of
//  DataChannelBridge.m (a `.m`, never a `.mm`) intact.
//
//  THREADING. NOT thread-safe, by design. One instance is owned by exactly one
//  producer — libdatachannel's per-track Processor thread, which is serialized
//  per track — so it needs no internal locking. Any OTHER thread reading stats
//  (the 1 Hz logger) must serialize against the producer externally; see
//  ManifoldWHEPSession, which holds an os_unfair_lock over both.
//

#ifndef MANIFOLD_H264_DEPACKETIZER_H
#define MANIFOLD_H264_DEPACKETIZER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// ManifoldH264AccessUnit + ManifoldH264AccessUnitHandler: the output contract,
// shared with every other transport. Included rather than redeclared so existing
// consumers (DataChannelBridge.m) need no change.
#include "H264AccessUnitBuilder.h"
#include "RTPReceiver.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque depacketizer state. One per inbound video track.
typedef struct ManifoldH264Depacketizer ManifoldH264Depacketizer;

/// The transport's counters plus everything about the H.264 in it. Monotonic; snapshot and diff
/// for rates.
typedef struct {
    /// The transport's counters (RTPReceiver.h). `packetsMalformed` there also counts the STAP-A and
    /// FU-A payloads this file rejects, and zero-length NAL units.
    ManifoldRTPReceiverStats rtp;

    // ── NAL units emitted, by nal_unit_type (RFC 6184 §1.3 / H.264 Table 7-1) ─
    // Counted by the access-unit builder and folded in by CopyStats; the values
    // and their meanings are unchanged.
    uint64_t nalSPS;                   ///< 7
    uint64_t nalPPS;                   ///< 8
    uint64_t nalIDR;                   ///< 5  — coded slice of an IDR picture
    uint64_t nalSlice;                 ///< 1  — coded slice, non-IDR
    uint64_t nalSEI;                   ///< 6
    uint64_t nalAUD;                   ///< 9  — access unit delimiter (dropped from output)
    uint64_t nalOther;                 ///< Any other single-NAL type we understood but do not classify.
    uint64_t nalUnsupported;           ///< Packet types we deliberately do not implement (see .c).

    // ── Fragmentation (FU-A, type 28) ────────────────────────────────────────
    uint64_t fuaPackets;               ///< FU-A packets seen (all fragments).
    uint64_t fuaReassembled;           ///< Complete NALs rebuilt from fragments (start…end).
    uint64_t fuaDropped;               ///< Fragments abandoned: loss mid-NAL, missing start, or oversize.

    // ── Access units ─────────────────────────────────────────────────────────
    uint64_t accessUnits;              ///< Frames emitted (non-empty AUs).
    uint64_t keyframes;                ///< AUs containing an IDR slice.
    uint64_t accessUnitsOversize;      ///< AUs that blew the sanity cap and were discarded.

    // ── INCOMPLETE ACCESS UNITS: FRAMES SKIPPED BEFORE THE DECODER SAW THEM ──
    //
    // ⚠️ THESE ARE NOT ERRORS AND MUST NOT BE READ AS ANY. Every one of them is a frame we
    // KNEW was short a packet and therefore never submitted. The alternative — which is what
    // this code used to do — is to submit it, have VideoToolbox reject it with
    // kVTVideoDecoderBadDataErr, and have the decoder's resync gate then drop every frame until
    // the next IDR: ONE lost packet cost roughly a SECOND of video. Now it costs one frame.
    //
    // The rule that decides completeness is a SEQUENCE rule and is stated in full in the
    // AU-COMPLETENESS block in RTPReceiver.c. In one line: an access unit is complete only if the
    // RTP packets carrying it form an unbroken run of sequence numbers, and the run is closed
    // either by a marker bit or by a directly-adjacent packet bearing the next timestamp.
    //
    // The identity is exact — the three causes partition the total:
    //
    //     accessUnitsIncomplete == …Interior + …Head + …Tail
    //
    // and they say DIFFERENT things about the link, which is why they are three counters:
    //
    //   * INTERIOR — a hole between two packets we DID receive of the same frame. This is the
    //     defect's headline case: a slice arriving as a LONE unfragmented packet, lost, with
    //     nothing left behind to notice it by. It is also every mid-NAL FU-A loss.
    //   * HEAD — packets were lost across a frame boundary and could have been this frame's
    //     opening. See the over-drop note in AU COMPLETENESS: when a burst straddles a boundary
    //     BOTH frames are skipped, because the missing packets took their own timestamps with
    //     them and there is no way to tell which frame they belonged to.
    //   * TAIL — the frame's last packets, including the one carrying its marker bit, never
    //     arrived; it was closed by the arrival of a NON-ADJACENT packet bearing the next
    //     timestamp. Every one of these is also an `accessUnitsByTimestamp`, but the reverse is
    //     NOT true: a sender that omits marker bits entirely closes every AU by timestamp with a
    //     perfectly adjacent packet and produces ZERO tail losses. That distinction is the whole
    //     reason completeness is tested by ADJACENCY rather than by "did a marker arrive".
    //
    // ⚠️ ONE TAIL LOSS PER SESSION IS EXPECTED AND IS NOT THE NETWORK. Teardown flushes whatever
    // frame was mid-arrival, and a frame caught mid-arrival is genuinely incomplete. Subtract
    // one before reading these as a loss rate on a short session.
    uint64_t accessUnitsIncomplete;         ///< Frames SKIPPED, never submitted. See above.
    uint64_t accessUnitsIncompleteInterior; ///< …a packet BETWEEN two of its own was missing.
    uint64_t accessUnitsIncompleteHead;     ///< …its opening may have been in a boundary-straddling gap.
    uint64_t accessUnitsIncompleteTail;     ///< …its final packet(s) never arrived.
    // ── REFERENCE CENSUS ─────────────────────────────────────────────────────
    //
    // ⚠️ MEASUREMENT ONLY — NOTHING BRANCHES ON THESE, AND THE QUESTION THEY SETTLED IS CLOSED.
    // See docs/WHEP_LOADED_NETWORK_FINDINGS.md §13 before acting on them.
    //
    // A skipped REFERENCE picture poisons every later picture that references it — visible
    // tearing, and NO decode error, because nothing fails — while a skipped DISPOSABLE one costs
    // only itself. The remedy (hold the picture until a keyframe repairs the chain) was measured
    // and REJECTED: this platform's sender emits NO disposable pictures, so it degenerates into
    // "request a keyframe on every loss". Manifold ships the tearing on purpose.
    //
    // ⚠️ THE ANSWER IS A PROPERTY OF THE ENCODER, NOT THE NETWORK. A sender using temporal layers
    // or B-frames emits many disposable pictures; a plain low-latency WebRTC encoder emits none.
    // The emitted triple is here as well as the skipped one precisely so the encoder's structure
    // is measured over EVERY frame of the session rather than over the handful that were lost —
    // a few hundred skips is a thin sample to decide a behaviour change on.
    //
    // THESE ARE KEPT AS THE EVIDENCE FOR §13 AND AS ITS REOPEN TRIPWIRE. A non-zero
    // `accessUnitsDisposable` against a new endpoint — a different SFU, or Cloudflare's B-frame
    // handling changing — is what makes reference-skipping cheap again and puts the decision back
    // on the table. Nothing else does; reopen on the counter, not on the argument.
    //
    // Full definitions and the two exact identities: H264AccessUnitBuilder.h.
    uint64_t accessUnitsReference;            ///< Emitted; something can reference it.
    uint64_t accessUnitsDisposable;           ///< Emitted; nal_ref_idc == 0, nothing ever will.
    uint64_t accessUnitsRefUnknown;           ///< Emitted; no surviving slice to read it from.
    uint64_t accessUnitsIncompleteReference;  ///< SKIPPED, and something would have referenced it.
    uint64_t accessUnitsIncompleteDisposable; ///< SKIPPED, and nothing would have.
    uint64_t accessUnitsIncompleteRefUnknown; ///< SKIPPED with no surviving slice to ask.

    /// Of `accessUnitsIncomplete`, the ones that would have been KEYFRAMES. Its own counter
    /// because a skipped IDR is the one skip that costs more than a frame: everything after it
    /// references a picture the decoder never received, so the keyframe has to be re-requested.
    uint64_t keyframesIncomplete;

    // ── Parameter sets held ──────────────────────────────────────────────────
    size_t   spsSize;                  ///< Bytes of SPS held (0 = none yet).
    size_t   ppsSize;                  ///< Bytes of PPS held (0 = none yet).
} ManifoldH264DepacketizerStats;

/// Allocates a depacketizer. Returns NULL only on allocation failure.
ManifoldH264Depacketizer *ManifoldH264DepacketizerCreate(void);

void ManifoldH264DepacketizerDestroy(ManifoldH264Depacketizer *depacketizer);

// The next seven are the receiver underneath. See the ManifoldRTPReceiver function each one names.
void ManifoldH264DepacketizerSeedSignallingRttUs(ManifoldH264Depacketizer *depacketizer, uint64_t roundTripUs);
void ManifoldH264DepacketizerSetPayloadType(ManifoldH264Depacketizer *depacketizer, int payloadType);
void ManifoldH264DepacketizerSetLossPolicy(ManifoldH264Depacketizer *depacketizer, const ManifoldRTPLossPolicy *policy);
void ManifoldH264DepacketizerSetNackRequestHandler(ManifoldH264Depacketizer *depacketizer,
                                                   ManifoldRTPNackRequestHandler handler,
                                                   void *context);

void ManifoldH264DepacketizerSetTimeLeftHandler(ManifoldH264Depacketizer *depacketizer,
                                                ManifoldRTPTimeLeftHandler handler, void *context);
void ManifoldH264DepacketizerService(ManifoldH264Depacketizer *depacketizer);
uint64_t ManifoldH264DepacketizerServiceDelayNs(const ManifoldH264Depacketizer *depacketizer);

/// Installs the access-unit sink. Step 3b's decoder hangs here.
void ManifoldH264DepacketizerSetAccessUnitHandler(ManifoldH264Depacketizer *depacketizer,
                                                  ManifoldH264AccessUnitHandler handler,
                                                  void *context);

/// Feeds ONE RTP packet — the complete packet including its 12-byte header, as
/// libdatachannel delivers it. Never blocks, never allocates in the steady state
/// (buffers grow once and are reused), never logs.
void ManifoldH264DepacketizerSubmitRTP(ManifoldH264Depacketizer *depacketizer,
                                       const uint8_t *packet, size_t size);

/// Emits any access unit still open (i.e. whose marker bit never arrived).
/// Call at end of stream. Producer thread only.
void ManifoldH264DepacketizerFlush(ManifoldH264Depacketizer *depacketizer);

/// What a Receiver Report says about this source. Caller must serialize against the producer thread.
void ManifoldH264DepacketizerCopyReception(const ManifoldH264Depacketizer *depacketizer,
                                           ManifoldRTPReception *out);

/// Copies the counters out. Caller must serialize against the producer thread.
void ManifoldH264DepacketizerCopyStats(const ManifoldH264Depacketizer *depacketizer,
                                       ManifoldH264DepacketizerStats *outStats);

#ifdef __cplusplus
}
#endif

#endif /* MANIFOLD_H264_DEPACKETIZER_H */
