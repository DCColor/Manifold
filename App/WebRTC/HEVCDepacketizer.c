//
//  HEVCDepacketizer.c
//  Manifold
//
//  RFC 7798 depacketization. See HEVCDepacketizer.h for the contract, RTPReceiver.c for everything that
//  is not about the payload, and HEVCAccessUnitBuilder.c for what happens to a NAL unit after this.
//
//  ── A LOST NAL UNIT WITH NO SEQUENCE GAP ───────────────────────────────────
//
//  RTPReceiver finds a hole by sequence number. Some NAL units are lost with every packet present: a PACI
//  packet this file does not unpack, a payload that does not parse, a fragment that is too big or never
//  ends, or a session joined mid-fragment. The access unit is just as short, so each of those marks it
//  damaged here. (H264Depacketizer.c does not: its behavior is unchanged by the split.)
//
//  ── WHAT IS DELIBERATELY NOT IMPLEMENTED ───────────────────────────────────
//
//    * PACI (50): counted, dropped. None was seen in Stage 0 (HEVC_WHEP_PLAN.md §2.2).
//    * Reordering by DON. DONL and DOND are read and removed; NAL units go on in arrival order, and
//      `donOutOfOrder` says when that was wrong.
//

#include "HEVCDepacketizer.h"

#include <stdlib.h>
#include <string.h>

// Bounds damage from a stream whose fragments never end, as in H264Depacketizer.c.
#define MD_HEVC_MAX_FRAGMENT_BYTES  (4u * 1024u * 1024u)

// RFC 7798 §4.4: packet types, in the NAL unit header's type field.
#define MD_HEVC_PKT_AP              48
#define MD_HEVC_PKT_FU              49
#define MD_HEVC_PKT_PACI            50

#define MD_HEVC_HEADER_BYTES        2u    // the payload header has the NAL unit header's layout
#define MD_HEVC_DONL_BYTES          2u
#define MD_HEVC_DOND_BYTES          1u

struct ManifoldHEVCDepacketizer {
    ManifoldRTPReceiver           *rtp;
    ManifoldHEVCAccessUnitBuilder *builder;

    ManifoldH264Buffer fragment;
    bool               fragmentActive;
    uint32_t           fragmentTimestamp;   // of the start fragment

    /// A single NAL unit packet with its DONL removed. Not `fragment`: a late packet may arrive while a
    /// fragment is part-way through.
    ManifoldH264Buffer unwrapped;

    bool     donPresent;               // sprop-max-don-diff > 0
    bool     haveDON;
    uint16_t lastDON;

    uint64_t payloadsMalformed;
    ManifoldHEVCDepacketizerStats stats;   // this file's own counters; CopyStats fills in the rest
};

static uint16_t MDReadBE16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] << 8 | (uint16_t)p[1]);
}

static void MDMarkAccessUnitDamaged(void *context, ManifoldRTPDamage where) {
    ManifoldHEVCDepacketizer *dp = context;
    ManifoldH264AccessUnitDamage damage = ManifoldH264AccessUnitDamageInterior;
    switch (where) {
        case ManifoldRTPDamageInterior: damage = ManifoldH264AccessUnitDamageInterior; break;
        case ManifoldRTPDamageHead:     damage = ManifoldH264AccessUnitDamageHead;     break;
        case ManifoldRTPDamageTail:     damage = ManifoldH264AccessUnitDamageTail;     break;
    }
    ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(dp->builder, damage);
}

/// A payload that does not parse. Whatever NAL units it held are gone.
static void MDRejectPayload(ManifoldHEVCDepacketizer *dp) {
    dp->payloadsMalformed++;
    MDMarkAccessUnitDamaged(dp, ManifoldRTPDamageInterior);
}

static void MDAbandonFragment(void *context) {
    ManifoldHEVCDepacketizer *dp = context;
    if (!dp->fragmentActive) return;
    // What the slice was. Every caller marks the access unit damaged: RTPReceiver.c right after a gap,
    // MDLoseFragment and MDRejectPayload here.
    if (dp->fragment.size >= MD_HEVC_HEADER_BYTES) {
        ManifoldHEVCAccessUnitBuilderNoteLostSlice(dp->builder, dp->fragment.data, dp->fragmentTimestamp);
    }
    dp->fragmentActive = false;
    dp->fragment.size  = 0;
    dp->stats.fuDropped++;
}

/// A fragmented NAL unit that will never be complete although no packet is missing.
static void MDLoseFragment(ManifoldHEVCDepacketizer *dp) {
    MDAbandonFragment(dp);
    MDMarkAccessUnitDamaged(dp, ManifoldRTPDamageInterior);
}

static void MDNoteDON(ManifoldHEVCDepacketizer *dp, uint16_t don) {
    if (dp->haveDON && (int16_t)(don - dp->lastDON) <= 0) dp->stats.donOutOfOrder++;
    dp->haveDON = true;
    dp->lastDON = don;
}

// ── RFC 7798 packet forms ─────────────────────────────────────────────────────

/// §4.4.1: [NAL header][DONL, conditional][NAL payload]. The DONL is INSIDE the NAL unit, so removing it
/// takes a copy.
static void MDHandleSingleNAL(ManifoldHEVCDepacketizer *dp, const uint8_t *payload, size_t size, uint32_t timestamp) {
    dp->stats.singleNALPackets++;
    if (!dp->donPresent) {
        ManifoldHEVCAccessUnitBuilderAppendNAL(dp->builder, payload, size, timestamp);
        return;
    }
    const size_t rest = MD_HEVC_HEADER_BYTES + MD_HEVC_DONL_BYTES;
    if (size < rest) { MDRejectPayload(dp); return; }
    MDNoteDON(dp, MDReadBE16(payload + MD_HEVC_HEADER_BYTES));
    dp->unwrapped.size = 0;
    if (!ManifoldH264BufferAppend(&dp->unwrapped, payload, MD_HEVC_HEADER_BYTES) ||
        !ManifoldH264BufferAppend(&dp->unwrapped, payload + rest, size - rest)) {
        MDMarkAccessUnitDamaged(dp, ManifoldRTPDamageInterior);
        return;
    }
    ManifoldHEVCAccessUnitBuilderAppendNAL(dp->builder, dp->unwrapped.data, dp->unwrapped.size, timestamp);
}

/// §4.4.2: [payload header]([DONL first, DOND after][len16][NAL])…
static void MDHandleAP(ManifoldHEVCDepacketizer *dp, const uint8_t *payload, size_t size, uint32_t timestamp) {
    dp->stats.aggregationPackets++;
    size_t offset = MD_HEVC_HEADER_BYTES;
    uint16_t don = 0;
    bool first = true;
    do {
        const size_t donBytes = !dp->donPresent ? 0 : first ? MD_HEVC_DONL_BYTES : MD_HEVC_DOND_BYTES;
        if (offset + donBytes + 2 > size) { MDRejectPayload(dp); return; }
        if (dp->donPresent) {
            don = first ? MDReadBE16(payload + offset) : (uint16_t)(don + payload[offset] + 1u);
            offset += donBytes;
        }
        const size_t nalSize = MDReadBE16(payload + offset);
        offset += 2;
        if (nalSize == 0 || offset + nalSize > size) { MDRejectPayload(dp); return; }
        if (dp->donPresent) MDNoteDON(dp, don);
        ManifoldHEVCAccessUnitBuilderAppendNAL(dp->builder, payload + offset, nalSize, timestamp);
        offset += nalSize;
        first = false;
    } while (offset < size);
}

/// §4.4.3: [payload header][FU header: S E type6][DONL, conditional, on the START fragment only][fragment].
/// The NAL unit header is the payload header with its type replaced by the FU header's: F, the layer id
/// and the temporal id are kept.
static void MDHandleFU(ManifoldHEVCDepacketizer *dp, const uint8_t *payload, size_t size, uint32_t timestamp) {
    dp->stats.fuPackets++;
    size_t offset = MD_HEVC_HEADER_BYTES + 1u;
    if (size < offset) { MDRejectPayload(dp); return; }
    const uint8_t fuHeader = payload[2];
    const bool    start    = (fuHeader & 0x80u) != 0;
    const bool    end      = (fuHeader & 0x40u) != 0;
    const bool    hasDONL  = start && dp->donPresent;
    const uint8_t header[MD_HEVC_HEADER_BYTES] = {
        (uint8_t)((payload[0] & 0x81u) | ((fuHeader & 0x3Fu) << 1)), payload[1]
    };
    if (hasDONL) offset += MD_HEVC_DONL_BYTES;
    if (size <= offset) {                       // no fragment data
        MDAbandonFragment(dp);
        MDRejectPayload(dp);
        return;
    }

    if (start) {
        if (dp->fragmentActive) MDLoseFragment(dp);   // the previous one never ended
        if (hasDONL) MDNoteDON(dp, MDReadBE16(payload + MD_HEVC_HEADER_BYTES + 1u));
        dp->fragment.size     = 0;
        dp->fragmentActive    = true;
        dp->fragmentTimestamp = timestamp;
        if (!ManifoldH264BufferAppend(&dp->fragment, header, sizeof header)) { MDLoseFragment(dp); return; }
    } else if (!dp->fragmentActive) {
        // The start is gone: lost, already counted by the gap that took it, or before this session began.
        // This fragment still says what the slice was.
        ManifoldHEVCAccessUnitBuilderNoteLostSlice(dp->builder, header, timestamp);
        MDMarkAccessUnitDamaged(dp, ManifoldRTPDamageInterior);
        return;
    }

    if (dp->fragment.size + (size - offset) > MD_HEVC_MAX_FRAGMENT_BYTES ||
        !ManifoldH264BufferAppend(&dp->fragment, payload + offset, size - offset)) {
        MDLoseFragment(dp);
        return;
    }
    if (end) {
        ManifoldHEVCAccessUnitBuilderAppendNAL(dp->builder, dp->fragment.data, dp->fragment.size, timestamp);
        dp->stats.fuReassembled++;
        dp->fragmentActive = false;
        dp->fragment.size  = 0;
    }
}

// ── The payload format RTPReceiver calls ──────────────────────────────────────

static void MDHandlePayload(void *context, const uint8_t *payload, size_t size, uint32_t timestamp) {
    ManifoldHEVCDepacketizer *dp = context;
    if (size < MD_HEVC_HEADER_BYTES) { MDRejectPayload(dp); return; }
    const uint8_t type = (payload[0] >> 1) & 0x3Fu;
    if (type < MD_HEVC_PKT_AP) {
        MDHandleSingleNAL(dp, payload, size, timestamp);
    } else if (type == MD_HEVC_PKT_AP) {
        MDHandleAP(dp, payload, size, timestamp);
    } else if (type == MD_HEVC_PKT_FU) {
        MDHandleFU(dp, payload, size, timestamp);
    } else if (type == MD_HEVC_PKT_PACI) {
        dp->stats.paciDropped++;
        MDMarkAccessUnitDamaged(dp, ManifoldRTPDamageInterior);
    } else {
        dp->stats.packetsUnsupported++;   // nothing says it held picture data, so no damage
    }
}

static bool MDIsAccessUnitOpen(void *context) {
    const ManifoldHEVCDepacketizer *dp = context;
    return ManifoldHEVCAccessUnitBuilderIsAccessUnitOpen(dp->builder);
}

static void MDCloseAccessUnit(void *context) {
    ManifoldHEVCDepacketizer *dp = context;
    if (dp->fragmentActive) MDLoseFragment(dp);   // the access unit is over and its last NAL unit is not
    ManifoldHEVCAccessUnitBuilderFlush(dp->builder);
}

static const ManifoldRTPPayloadFormat kMDHEVCPayloadFormat = {
    .handlePayload         = MDHandlePayload,
    .abandonFragment       = MDAbandonFragment,
    .isAccessUnitOpen      = MDIsAccessUnitOpen,
    .markAccessUnitDamaged = MDMarkAccessUnitDamaged,
    .closeAccessUnit       = MDCloseAccessUnit,
};

// ── Public API ────────────────────────────────────────────────────────────────

ManifoldHEVCDepacketizer *ManifoldHEVCDepacketizerCreate(void) {
    ManifoldHEVCDepacketizer *dp = calloc(1, sizeof(*dp));
    if (!dp) return NULL;
    dp->builder = ManifoldHEVCAccessUnitBuilderCreate();
    dp->rtp     = ManifoldRTPReceiverCreate(&kMDHEVCPayloadFormat, dp);
    if (!dp->builder || !dp->rtp) { ManifoldHEVCDepacketizerDestroy(dp); return NULL; }
    return dp;
}

void ManifoldHEVCDepacketizerDestroy(ManifoldHEVCDepacketizer *dp) {
    if (!dp) return;
    ManifoldRTPReceiverDestroy(dp->rtp);
    ManifoldHEVCAccessUnitBuilderDestroy(dp->builder);
    ManifoldH264BufferFree(&dp->fragment);
    ManifoldH264BufferFree(&dp->unwrapped);
    free(dp);
}

ManifoldRTPReceiver *ManifoldHEVCDepacketizerReceiver(ManifoldHEVCDepacketizer *dp) {
    return dp ? dp->rtp : NULL;
}

void ManifoldHEVCDepacketizerSetMaxDONDiff(ManifoldHEVCDepacketizer *dp, unsigned int maxDONDiff) {
    if (dp) dp->donPresent = maxDONDiff > 0;
}

void ManifoldHEVCDepacketizerSetAccessUnitHandler(ManifoldHEVCDepacketizer *dp,
                                                  ManifoldHEVCAccessUnitHandler handler, void *context) {
    if (dp) ManifoldHEVCAccessUnitBuilderSetHandler(dp->builder, handler, context);
}

void ManifoldHEVCDepacketizerCopyStats(const ManifoldHEVCDepacketizer *dp,
                                       ManifoldHEVCDepacketizerStats *outStats) {
    if (!outStats) return;
    if (!dp) { memset(outStats, 0, sizeof(*outStats)); outStats->rtp.payloadType = -1; return; }
    *outStats = dp->stats;
    ManifoldRTPReceiverCopyStats(dp->rtp, &outStats->rtp);
    outStats->rtp.packetsMalformed += dp->payloadsMalformed;
    ManifoldHEVCAccessUnitBuilderCopyStats(dp->builder, &outStats->builder);
}
