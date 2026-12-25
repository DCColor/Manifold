//
//  HEVCDepacketizer.h
//  Manifold
//
//  RFC 7798 H.265 RTP depacketizer: the HEVC payload format for RTPReceiver.h, producing access units
//  through HEVCAccessUnitBuilder. The sibling of H264Depacketizer.h.
//
//  Created by the bridge (DataChannelBridge.m) when a connection offered H.265 and the first video packet
//  carries it: docs/HEVC_WHEP_PLAN.md §4, Stage 3. Until Stage 4 that needs MANIFOLD_WHEP_HEVC=1.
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

/// Monotonic; snapshot and diff for rates.
typedef struct {
    /// The transport's counters. `packetsMalformed` there also counts the payloads this file rejects.
    ManifoldRTPReceiverStats rtp;
    /// The builder's counters: NAL units by type, layers dropped, parameter sets, access units emitted and
    /// SKIPPED (`accessUnitsIncomplete`), the reference census.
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

/// Called with each COMPLETE access unit. One that is missing any part is skipped and counted.
void ManifoldHEVCDepacketizerSetAccessUnitHandler(ManifoldHEVCDepacketizer *depacketizer,
                                                  ManifoldHEVCAccessUnitHandler handler, void *context);

/// Caller must serialize against the producer thread.
void ManifoldHEVCDepacketizerCopyStats(const ManifoldHEVCDepacketizer *depacketizer,
                                       ManifoldHEVCDepacketizerStats *outStats);

#ifdef __cplusplus
}
#endif

#endif /* MANIFOLD_HEVC_DEPACKETIZER_H */
