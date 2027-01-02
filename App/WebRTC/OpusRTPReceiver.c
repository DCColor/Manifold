//
//  OpusRTPReceiver.c
//  Manifold
//
//  See OpusRTPReceiver.h.
//

#include "OpusRTPReceiver.h"

#include <stdlib.h>

struct ManifoldOpusRTPReceiver {
    ManifoldRTPReceiver      *core;
    ManifoldOpusPacketHandler handler;
    void                     *context;
    unsigned int              lostBefore;
    uint64_t                  givenUp;
};

static void handlePayload(void *context, const uint8_t *payload, size_t size, uint32_t timestamp) {
    ManifoldOpusRTPReceiver *r = context;
    const unsigned int lost = r->lostBefore;
    r->lostBefore = 0;
    r->handler(payload, size, timestamp, lost, r->context);
}

static void packetsGivenUp(void *context, unsigned int count) {
    ManifoldOpusRTPReceiver *r = context;
    r->lostBefore += count;
    r->givenUp    += count;
}

// An Opus packet is whole on its own, so there is no access unit to open, damage or close.
static void nothing(void *context) { (void)context; }
static bool never(void *context) { (void)context; return false; }
static void noDamage(void *context, ManifoldRTPDamage where) { (void)context; (void)where; }

ManifoldOpusRTPReceiver *ManifoldOpusRTPReceiverCreate(ManifoldOpusPacketHandler handler, void *context) {
    if (!handler) return NULL;
    ManifoldOpusRTPReceiver *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->handler = handler;
    r->context = context;
    const ManifoldRTPPayloadFormat format = {
        .handlePayload = handlePayload, .abandonFragment = nothing, .isAccessUnitOpen = never,
        .markAccessUnitDamaged = noDamage, .closeAccessUnit = nothing, .packetsGivenUp = packetsGivenUp,
    };
    r->core = ManifoldRTPReceiverCreate(&format, r);
    if (!r->core) { free(r); return NULL; }
    return r;
}

void ManifoldOpusRTPReceiverDestroy(ManifoldOpusRTPReceiver *r) {
    if (!r) return;
    ManifoldRTPReceiverDestroy(r->core);
    free(r);
}

ManifoldRTPReceiver *ManifoldOpusRTPReceiverCore(ManifoldOpusRTPReceiver *r) { return r ? r->core : NULL; }

uint64_t ManifoldOpusRTPReceiverGivenUp(const ManifoldOpusRTPReceiver *r) { return r ? r->givenUp : 0; }
