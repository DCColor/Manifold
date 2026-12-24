//
//  HEVCDepacketizer.h
//  Manifold
//
//  RFC 7798 H.265 RTP depacketizer: the HEVC payload format for RTPReceiver.h, producing access units
//  through HEVCAccessUnitBuilder. The sibling of H264Depacketizer.h.
//
//  NOT WIRED TO THE APP YET. Nothing creates one: docs/HEVC_WHEP_PLAN.md §4, Stage 1b. Stage 3 wires
//  it to the bridge.
//
//  Everything about RTP itself — payload type, loss, NACK, Receiver Report figures, submitting a packet —
//  is done on the receiver underneath: see ManifoldHEVCDepacketizerReceiver.
//
//  PURE C, NO DEPENDENCIES, NOT THREAD-SAFE: same discipline as H264Depacketizer.h.
//

#ifndef MANIFOLD_HEVC_DEPACKETIZER_H
#define MANIFOLD_HEVC_DEPACKETIZER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "HEVCAccessUnitBuilder.h"
#include "RTPReceiver.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ManifoldHEVCDepacketizer ManifoldHEVCDepacketizer;

/// One access unit as it came off RTP.
typedef struct {
    ManifoldHEVCAccessUnitContents contents;   ///< Borrowed: valid ONLY for the duration of the callback.
    uint32_t rtpTimestamp;                     ///< 90 kHz sender clock. Raw: it wraps.
    /// ⚠️ PART OF THIS ACCESS UNIT IS MISSING: IT MUST NOT BE DECODED. Handed out marked, rather than
    /// skipped, until the skip rule moves into HEVCAccessUnitBuilder as it is for H.264 (Stage 2).
    bool damaged;
    ManifoldRTPDamage damage;                  ///< The first hole found. Meaningful only when `damaged`.
} ManifoldHEVCRTPAccessUnit;

/// Fires on the PRODUCER thread, inline, once per access unit. Copy anything you keep.
typedef void (*ManifoldHEVCRTPAccessUnitHandler)(const ManifoldHEVCRTPAccessUnit *accessUnit, void *context);

/// Monotonic; snapshot and diff for rates.
typedef struct {
    /// The transport's counters. `packetsMalformed` there also counts the payloads this file rejects.
    ManifoldRTPReceiverStats rtp;
    /// The builder's counters: NAL units by type, layers dropped, parameter sets.
    ManifoldHEVCAccessUnitBuilderStats builder;

    uint64_t singleNALPackets;         ///< RFC 7798 §4.4.1
    uint64_t aggregationPackets;       ///< §4.4.2, type 48
    uint64_t fuPackets;                ///< §4.4.3, type 49 (all fragments)
    uint64_t fuReassembled;            ///< Complete NAL units rebuilt from fragments.
    uint64_t fuDropped;                ///< Fragmented NAL units abandoned: loss, no end, or oversize.
    uint64_t paciDropped;              ///< §4.4.4, type 50. Not implemented; its picture data is lost.
    uint64_t packetsUnsupported;       ///< Types 51–63, which RFC 7798 does not define.
    /// NAL units whose decoding order number did not advance. DONL is read and removed, but NAL units
    /// are NOT put back in decoding order, so a non-zero count (with no loss or reordering) means the
    /// sender interleaves and its pictures are being assembled wrongly.
    uint64_t donOutOfOrder;
    uint64_t accessUnitsDamaged;       ///< Handed out marked `damaged`.
} ManifoldHEVCDepacketizerStats;

/// NULL only on allocation failure.
ManifoldHEVCDepacketizer *ManifoldHEVCDepacketizerCreate(void);
void ManifoldHEVCDepacketizerDestroy(ManifoldHEVCDepacketizer *depacketizer);

/// The receiver this payload format is plugged into: submit packets to it, flush it, and set its payload
/// type, loss policy and NACK sink. Owned by the depacketizer.
ManifoldRTPReceiver *ManifoldHEVCDepacketizerReceiver(ManifoldHEVCDepacketizer *depacketizer);

/// `sprop-max-don-diff` from the ANSWER's fmtp (RFC 7798 §7.1); 0, the default, when absent. Above 0,
/// every packet carries decoding order numbers that must be removed. Set it before the first packet.
void ManifoldHEVCDepacketizerSetMaxDONDiff(ManifoldHEVCDepacketizer *depacketizer, unsigned int maxDONDiff);

void ManifoldHEVCDepacketizerSetAccessUnitHandler(ManifoldHEVCDepacketizer *depacketizer,
                                                  ManifoldHEVCRTPAccessUnitHandler handler, void *context);

/// Caller must serialize against the producer thread.
void ManifoldHEVCDepacketizerCopyStats(const ManifoldHEVCDepacketizer *depacketizer,
                                       ManifoldHEVCDepacketizerStats *outStats);

#ifdef __cplusplus
}
#endif

#endif /* MANIFOLD_HEVC_DEPACKETIZER_H */
