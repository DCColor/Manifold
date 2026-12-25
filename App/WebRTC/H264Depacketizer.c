//
//  H264Depacketizer.c
//  Manifold
//
//  RFC 6184 depacketization. See H264Depacketizer.h for the contract.
//
//  ── WHERE THE H.264 SEMANTICS WENT ─────────────────────────────────────────
//
//  Everything before the payload — header geometry, sequence and loss accounting, NACK, the
//  access-unit boundary and its completeness rule — is RTPReceiver.c, shared with HEVC. This file
//  stops at "here is one complete NAL unit". What happens next — NAL
//  type classification, SPS/PPS diversion out-of-band, AUD/filler dropping,
//  keyframe marking, AVCC length prefixing, and the emit — is
//  H264AccessUnitBuilder.c, which the SRT path shares. That includes the
//  reasoning for AVCC over Annex-B and for leaving emulation prevention bytes
//  alone; both live there now, next to the code they describe.
//
//  ── WHAT IS DELIBERATELY NOT IMPLEMENTED ───────────────────────────────────
//
//    * STAP-B (25), MTAP16 (26), MTAP24 (27), FU-B (29). These exist for
//      interleaved mode, which WebRTC never negotiates
//      (packetization-mode=1 is non-interleaved). Counted as nalUnsupported.
//

#include "H264Depacketizer.h"

#include <stdlib.h>
#include <string.h>

// Sanity cap. Exists to bound damage from a corrupt length field, not to express
// a real limit — a 4K IDR is comfortably under 4 MB. (The access-unit cap lives
// with the builder.)
#define MD_MAX_FRAGMENT_BYTES     (4u * 1024u * 1024u)

// RFC 6184 packet types
#define MD_PKT_STAP_A             24
#define MD_PKT_FU_A               28

struct ManifoldH264Depacketizer {
    /// Header geometry, sequence and loss accounting, NACK, access-unit boundaries.
    ManifoldRTPReceiver *rtp;

    // FU-A reassembly
    ManifoldH264Buffer fragment;
    bool               fragmentActive;
    uint32_t           fragmentTimestamp;   // of the start fragment

    // Access-unit assembly and every piece of H.264 state it needs (AU buffer,
    // keyframe flag, SPS/PPS slots, the handler) live here.
    ManifoldH264AccessUnitBuilder *builder;

    /// STAP-A and FU-A payloads that do not parse. Folded into rtp.packetsMalformed by CopyStats.
    uint64_t payloadsMalformed;

    /// This file's own counters. `rtp` and the builder's fields are filled in by CopyStats.
    ManifoldH264DepacketizerStats stats;
};

/// One complete NAL unit (header byte first, no start code, no length prefix)
/// into the shared builder. The RTP layer's only remaining job for a NAL is to
/// hand it over with the timestamp that would open an access unit.
static void MDHandleNAL(ManifoldH264Depacketizer *dp, const uint8_t *nal, size_t size, uint32_t timestamp) {
    ManifoldH264AccessUnitBuilderAppendNAL(dp->builder, nal, size, timestamp);
}

static uint16_t MDReadBE16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] << 8 | (uint16_t)p[1]);
}

static void MDMarkAccessUnitDamaged(void *context, ManifoldRTPDamage where) {
    ManifoldH264Depacketizer *dp = context;
    ManifoldH264AccessUnitDamage damage = ManifoldH264AccessUnitDamageInterior;
    switch (where) {
        case ManifoldRTPDamageInterior: damage = ManifoldH264AccessUnitDamageInterior; break;
        case ManifoldRTPDamageHead:     damage = ManifoldH264AccessUnitDamageHead;     break;
        case ManifoldRTPDamageTail:     damage = ManifoldH264AccessUnitDamageTail;     break;
    }
    ManifoldH264AccessUnitBuilderMarkAccessUnitDamaged(dp->builder, damage);
}

// ── RFC 6184 packet forms ─────────────────────────────────────────────────────

/// STAP-A (type 24): [STAP-A hdr][len16][NAL]…[len16][NAL]. Used by every WebRTC
/// sender to ship SPS+PPS in a single packet ahead of the IDR.
static void MDHandleSTAPA(ManifoldH264Depacketizer *dp, const uint8_t *payload, size_t size, uint32_t timestamp) {
    size_t offset = 1;   // skip the STAP-A header byte
    while (offset + 2 <= size) {
        const size_t nalSize = MDReadBE16(payload + offset);
        offset += 2;
        if (nalSize == 0 || offset + nalSize > size) { dp->payloadsMalformed++; return; }
        MDHandleNAL(dp, payload + offset, nalSize, timestamp);
        offset += nalSize;
    }
    if (offset != size) dp->payloadsMalformed++;   // trailing byte: a truncated aggregate
}

/// FU-A (type 28): [FU indicator][FU header][fragment].
/// The original NAL header is rebuilt as (indicator & 0xE0) | (fu header & 0x1F)
/// — F and NRI come from the indicator, the type from the FU header.
static void MDHandleFUA(ManifoldH264Depacketizer *dp, const uint8_t *payload, size_t size, uint32_t timestamp) {
    if (size < 3) { dp->payloadsMalformed++; return; }   // indicator + header + >=1 byte

    dp->stats.fuaPackets++;

    const uint8_t fuHeader = payload[1];
    const bool    start    = (fuHeader & 0x80u) != 0;
    const bool    end      = (fuHeader & 0x40u) != 0;

    // Every fragment states the header of the NAL unit it belongs to.
    const uint8_t nalHeader = (uint8_t)((payload[0] & 0xE0u) | (fuHeader & 0x1Fu));

    if (start) {
        if (dp->fragmentActive) dp->stats.fuaDropped++;   // previous NAL never finished
        dp->fragment.size     = 0;
        dp->fragmentActive    = true;
        dp->fragmentTimestamp = timestamp;
        if (!ManifoldH264BufferAppend(&dp->fragment, &nalHeader, 1)) {
            dp->fragmentActive = false;
            dp->stats.fuaDropped++;
            return;
        }
    } else if (!dp->fragmentActive) {
        // Middle/end fragment with no start: the start packet was lost, and the gap
        // detector has marked the access unit, or we joined mid-NAL, which leaves no gap
        // to see. Either way the slice cannot be rebuilt, and this says what it was.
        ManifoldH264AccessUnitBuilderNoteLostSlice(dp->builder, nalHeader, timestamp);
        MDMarkAccessUnitDamaged(dp, ManifoldRTPDamageInterior);
        return;
    }

    if (dp->fragment.size + (size - 2) > MD_MAX_FRAGMENT_BYTES ||
        !ManifoldH264BufferAppend(&dp->fragment, payload + 2, size - 2)) {
        dp->fragmentActive = false;
        dp->fragment.size  = 0;
        dp->stats.fuaDropped++;
        return;
    }

    if (end) {
        MDHandleNAL(dp, dp->fragment.data, dp->fragment.size, timestamp);
        dp->stats.fuaReassembled++;
        dp->fragmentActive = false;
        dp->fragment.size  = 0;
    }
}

// ── The payload format RTPReceiver calls ──────────────────────────────────────

static void MDAbandonFragment(void *context) {
    ManifoldH264Depacketizer *dp = context;
    if (!dp->fragmentActive) return;
    // Called on a gap, and RTPReceiver.c marks the access unit damaged right after it: the gap is
    // either inside this access unit or at its end.
    ManifoldH264AccessUnitBuilderNoteLostSlice(dp->builder, dp->fragment.data[0], dp->fragmentTimestamp);
    dp->fragmentActive = false;
    dp->fragment.size  = 0;
    dp->stats.fuaDropped++;
}

static void MDHandlePayload(void *context, const uint8_t *payload, size_t size, uint32_t timestamp) {
    ManifoldH264Depacketizer *dp = context;
    const uint8_t packetType = payload[0] & 0x1Fu;

    if (packetType >= 1 && packetType <= 23) {
        MDHandleNAL(dp, payload, size, timestamp);       // single NAL unit packet
    } else if (packetType == MD_PKT_STAP_A) {
        MDHandleSTAPA(dp, payload, size, timestamp);
    } else if (packetType == MD_PKT_FU_A) {
        MDHandleFUA(dp, payload, size, timestamp);
    } else {
        dp->stats.nalUnsupported++;   // STAP-B / MTAP / FU-B / reserved 0, 30, 31
    }
}

static bool MDIsAccessUnitOpen(void *context) {
    const ManifoldH264Depacketizer *dp = context;
    return ManifoldH264AccessUnitBuilderIsAccessUnitOpen(dp->builder, NULL);
}

static void MDCloseAccessUnit(void *context) {
    ManifoldH264Depacketizer *dp = context;
    ManifoldH264AccessUnitBuilderFlush(dp->builder);
}

static const ManifoldRTPPayloadFormat kMDH264PayloadFormat = {
    .handlePayload         = MDHandlePayload,
    .abandonFragment       = MDAbandonFragment,
    .isAccessUnitOpen      = MDIsAccessUnitOpen,
    .markAccessUnitDamaged = MDMarkAccessUnitDamaged,
    .closeAccessUnit       = MDCloseAccessUnit,
};

// ── Public API ────────────────────────────────────────────────────────────────

ManifoldH264Depacketizer *ManifoldH264DepacketizerCreate(void) {
    ManifoldH264Depacketizer *dp = calloc(1, sizeof(*dp));
    if (!dp) return NULL;
    dp->builder = ManifoldH264AccessUnitBuilderCreate();
    dp->rtp     = ManifoldRTPReceiverCreate(&kMDH264PayloadFormat, dp);
    if (!dp->builder || !dp->rtp) { ManifoldH264DepacketizerDestroy(dp); return NULL; }
    return dp;
}

void ManifoldH264DepacketizerDestroy(ManifoldH264Depacketizer *dp) {
    if (!dp) return;
    ManifoldRTPReceiverDestroy(dp->rtp);
    ManifoldH264BufferFree(&dp->fragment);
    ManifoldH264AccessUnitBuilderDestroy(dp->builder);
    free(dp);
}

void ManifoldH264DepacketizerSeedSignallingRttUs(ManifoldH264Depacketizer *dp, uint64_t roundTripUs) {
    if (dp) ManifoldRTPReceiverSeedSignallingRttUs(dp->rtp, roundTripUs);
}

void ManifoldH264DepacketizerSetPayloadType(ManifoldH264Depacketizer *dp, int payloadType) {
    if (dp) ManifoldRTPReceiverSetPayloadType(dp->rtp, payloadType);
}

void ManifoldH264DepacketizerSetLossPolicy(ManifoldH264Depacketizer *dp, const ManifoldRTPLossPolicy *policy) {
    if (dp) ManifoldRTPReceiverSetLossPolicy(dp->rtp, policy);
}

void ManifoldH264DepacketizerSetNackRequestHandler(ManifoldH264Depacketizer *dp,
                                                   ManifoldRTPNackRequestHandler handler, void *context) {
    if (dp) ManifoldRTPReceiverSetNackRequestHandler(dp->rtp, handler, context);
}

void ManifoldH264DepacketizerSetTimeLeftHandler(ManifoldH264Depacketizer *dp,
                                                ManifoldRTPTimeLeftHandler handler, void *context) {
    if (dp) ManifoldRTPReceiverSetTimeLeftHandler(dp->rtp, handler, context);
}

void ManifoldH264DepacketizerService(ManifoldH264Depacketizer *dp) {
    if (dp) ManifoldRTPReceiverService(dp->rtp);
}

uint64_t ManifoldH264DepacketizerServiceDelayNs(const ManifoldH264Depacketizer *dp) {
    return ManifoldRTPReceiverServiceDelayNs(dp ? dp->rtp : NULL);
}

void ManifoldH264DepacketizerSetAccessUnitHandler(ManifoldH264Depacketizer *dp,
                                                  ManifoldH264AccessUnitHandler handler,
                                                  void *context) {
    if (!dp) return;
    ManifoldH264AccessUnitBuilderSetHandler(dp->builder, handler, context);
}

void ManifoldH264DepacketizerSubmitRTP(ManifoldH264Depacketizer *dp, const uint8_t *packet, size_t size) {
    if (dp) ManifoldRTPReceiverSubmit(dp->rtp, packet, size);
}

void ManifoldH264DepacketizerFlush(ManifoldH264Depacketizer *dp) {
    if (dp) ManifoldRTPReceiverFlush(dp->rtp);
}

void ManifoldH264DepacketizerCopyReception(const ManifoldH264Depacketizer *dp, ManifoldRTPReception *out) {
    ManifoldRTPReceiverCopyReception(dp ? dp->rtp : NULL, out);
}

void ManifoldH264DepacketizerCopyStats(const ManifoldH264Depacketizer *dp,
                                       ManifoldH264DepacketizerStats *outStats) {
    if (!outStats) return;
    if (!dp) { memset(outStats, 0, sizeof(*outStats)); outStats->rtp.payloadType = -1; return; }
    *outStats = dp->stats;
    ManifoldRTPReceiverCopyStats(dp->rtp, &outStats->rtp);

    // Fold the H.264 layer's counters into the transport's, so every existing
    // reader (the 1 Hz [WHEP-RTP] line, -rtpStatsSummary) keeps seeing one
    // struct with the same fields and the same values.
    ManifoldH264AccessUnitBuilderStats au;
    ManifoldH264AccessUnitBuilderCopyStats(dp->builder, &au);
    outStats->nalSPS              = au.nalSPS;
    outStats->nalPPS              = au.nalPPS;
    outStats->nalIDR              = au.nalIDR;
    outStats->nalSlice            = au.nalSlice;
    outStats->nalSEI              = au.nalSEI;
    outStats->nalAUD              = au.nalAUD;
    outStats->nalOther            = au.nalOther;
    outStats->accessUnits         = au.accessUnits;
    outStats->keyframes           = au.keyframes;
    outStats->accessUnitsOversize = au.accessUnitsOversize;
    // The builder owns the TOTAL (it is the thing that discards the frame); RTPReceiver.c owns the
    // CAUSES (only the sequence layer knows which it was). They are folded together here so
    // the identity in the header — total == interior + head + tail — is checkable in one struct.
    outStats->accessUnitsIncomplete         = au.accessUnitsIncomplete;
    outStats->accessUnitsIncompleteInterior = au.accessUnitsIncompleteInterior;
    outStats->accessUnitsIncompleteHead     = au.accessUnitsIncompleteHead;
    outStats->accessUnitsIncompleteTail     = au.accessUnitsIncompleteTail;
    outStats->keyframesIncomplete           = au.keyframesIncomplete;
    // Reference census — measurement only; see the note in the header.
    outStats->accessUnitsReference            = au.accessUnitsReference;
    outStats->accessUnitsDisposable           = au.accessUnitsDisposable;
    outStats->accessUnitsRefUnknown           = au.accessUnitsRefUnknown;
    outStats->accessUnitsIncompleteReference  = au.accessUnitsIncompleteReference;
    outStats->accessUnitsIncompleteDisposable = au.accessUnitsIncompleteDisposable;
    outStats->accessUnitsIncompleteRefUnknown = au.accessUnitsIncompleteRefUnknown;
    outStats->spsSize             = au.spsSize;
    outStats->ppsSize             = au.ppsSize;
    outStats->rtp.packetsMalformed += dp->payloadsMalformed;
    // A zero-length NAL used to be counted as packetsMalformed at the point the
    // builder rejected it. Same number, added a layer later.
    outStats->rtp.packetsMalformed += au.nalEmpty;
}
