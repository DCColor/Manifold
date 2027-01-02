//
//  opus_rtp_receiver_test.c
//  Manifold — C harness for WHEP's audio packets: App/WebRTC/OpusRTPReceiver.c over RTPReceiver.c (docs/BUGS.md, "a lost Opus
//  packet plays as 20 ms of digital silence"). Run by scripts/ctest/run.sh under ASan and UBSan. Time is virtual.
//

#include "OpusRTPReceiver.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int failures = 0, checks = 0;
#define EQ(got, want) do { const long long g_ = (long long)(got), w_ = (long long)(want); checks++; \
    if (g_ != w_) { failures++; fprintf(stderr, "FAIL %s:%d: %s: got %lld, want %lld\n", __func__, __LINE__, #got, g_, w_); } } while (0)

static uint64_t now = 1000000000ull, dueNs;
uint64_t ManifoldTestNow(clockid_t clock);
uint64_t ManifoldTestNow(clockid_t clock) { (void)clock; return now; }
static void ms(unsigned n) { now += n * 1000000ull; }

typedef struct {
    int count, asks; unsigned asked;
    unsigned seq[4096], lost[4096]; uint32_t ts[4096];
} Out;
static void onOpus(const uint8_t *opus, size_t size, uint32_t ts, unsigned lost, void *context) {
    Out *o = context; EQ(size, 3); EQ(opus[0], 0xFC);
    o->seq[o->count] = (unsigned)(opus[1] << 8 | opus[2]); o->ts[o->count] = ts; o->lost[o->count++] = lost;
}
static void onNack(const uint16_t *seqs, unsigned count, uint32_t ssrc, void *context) {
    Out *o = context; (void)ssrc; o->asks++; o->asked += count; (void)seqs;
}
static int64_t timeLeft(uint32_t ts, void *context) { (void)ts; (void)context; return (int64_t)(dueNs - now); }

static ManifoldOpusRTPReceiver *make(Out *o, bool nack) {
    memset(o, 0, sizeof *o);
    ManifoldOpusRTPReceiver *r = ManifoldOpusRTPReceiverCreate(onOpus, o);
    ManifoldRTPReceiver *core = ManifoldOpusRTPReceiverCore(r);
    ManifoldRTPReceiverSetPayloadType(core, 111);
    ManifoldRTPLossPolicy p = ManifoldRTPDefaultLossPolicy();
    if (!nack) p.recoveryWindowMs = 100;
    ManifoldRTPReceiverSetLossPolicy(core, &p);
    ManifoldRTPReceiverSetNackRequestHandler(core, nack ? onNack : NULL, o);
    ManifoldRTPReceiverSetTimeLeftHandler(core, timeLeft, NULL);
    dueNs = now + 200000000ull;
    return r;
}
static void send_(ManifoldOpusRTPReceiver *r, unsigned seq, uint32_t ts) {
    const uint8_t p[] = { 0x80, 111, (uint8_t)(seq >> 8), (uint8_t)seq, (uint8_t)(ts >> 24), (uint8_t)(ts >> 16), (uint8_t)(ts >> 8),
                          (uint8_t)ts, 1, 2, 3, 4, 0xFC, (uint8_t)(seq >> 8), (uint8_t)seq };
    uint8_t *exact = malloc(sizeof p); memcpy(exact, p, sizeof p);
    ManifoldRTPReceiverSubmit(ManifoldOpusRTPReceiverCore(r), exact, sizeof p);
    free(exact);
}
static void packet(ManifoldOpusRTPReceiver *r, unsigned seq) { send_(r, seq & 0xFFFF, 960u * seq); }
static void service(ManifoldOpusRTPReceiver *r) { ManifoldRTPReceiverService(ManifoldOpusRTPReceiverCore(r)); }
static ManifoldRTPReceiverStats stats(ManifoldOpusRTPReceiver *r) {
    ManifoldRTPReceiverStats s; ManifoldRTPReceiverCopyStats(ManifoldOpusRTPReceiverCore(r), &s); return s;
}
/// Every packet out is newer than the one before it, and the packets out and the ones given up add up to the range.
static void whole(const Out *o, unsigned first, unsigned last) {
    unsigned lost = 0;
    for (int i = 0; i < o->count; i++) {
        lost += o->lost[i];
        EQ((uint16_t)(o->seq[i] - first), (unsigned)i + lost);
        EQ((uint16_t)(o->ts[i] / 960), o->seq[i]);
    }
    EQ((unsigned)o->count + lost, last - first + 1);
}

int main(void) {
    Out *o = malloc(sizeof *o); ManifoldOpusRTPReceiver *r;

    // Nothing lost: each packet straight through, nothing held.
    r = make(o, true);
    for (unsigned s = 0; s < 50; s++) { packet(r, s); EQ(o->count, s + 1); ms(20); }
    EQ(o->asks, 0); EQ(ManifoldOpusRTPReceiverGivenUp(r), 0); EQ(stats(r).holdWaits, 0); whole(o, 0, 49);
    ManifoldOpusRTPReceiverDestroy(r);

    // 1, 2 and 3 lost in a row, resent in time: asked for at once, played in order, none given up.
    for (unsigned n = 1; n <= 3; n++) {
        r = make(o, true);
        for (unsigned s = 0; s < 10; s++) if (s < 4 || s >= 4 + n) packet(r, s);
        EQ(o->count, 4); EQ(o->asked, n);
        ms(30);
        for (unsigned k = n; k-- > 0;) packet(r, 4 + k);
        EQ(o->count, 10); whole(o, 0, 9); EQ(ManifoldOpusRTPReceiverGivenUp(r), 0);
        EQ(stats(r).packetsLost, n); EQ(stats(r).packetsRepairedInTime, n);
        ManifoldOpusRTPReceiverDestroy(r);

        // Not resent: held until they have to play and no longer. The next packet says how many went.
        r = make(o, true);
        for (unsigned s = 0; s < 10; s++) if (s < 4 || s >= 4 + n) packet(r, s);
        ms(199); service(r); EQ(o->count, 4);
        ms(1); service(r); EQ(o->count, 10 - n); EQ(o->lost[4], n); EQ(o->seq[4], 4 + n); whole(o, 0, 9);
        EQ(ManifoldOpusRTPReceiverGivenUp(r), n); EQ(stats(r).packetsRepairedInTime, 0);
        // And what arrives after that is dropped, not played late.
        packet(r, 4); EQ(o->count, 10 - n); EQ(stats(r).packetsTooLateToPlace, 1); EQ(stats(r).packetsRepairedInTime, 0);
        packet(r, 10); EQ(o->lost[o->count - 1], 0);
        ManifoldOpusRTPReceiverDestroy(r);
    }

    // Half of a gap comes back: two separate holes, each counted where it is.
    r = make(o, true);
    for (unsigned s = 0; s < 10; s++) if (s < 4 || s > 6) packet(r, s);
    packet(r, 5); ms(200); service(r);
    EQ(o->seq[4], 5); EQ(o->lost[4], 1); EQ(o->seq[5], 7); EQ(o->lost[5], 1); whole(o, 0, 9);
    EQ(stats(r).packetsRepairedInTime, 1); EQ(ManifoldOpusRTPReceiverGivenUp(r), 2);
    ManifoldOpusRTPReceiverDestroy(r);

    // Out of order, from a server that does not resend: put right, and nothing is asked for.
    r = make(o, false);
    const unsigned order[] = { 0, 2, 1, 5, 4, 3, 6, 6, 7 };
    for (int i = 0; i < 9; i++) { packet(r, order[i]); ms(5); }
    EQ(o->count, 8); EQ(o->asks, 0); whole(o, 0, 7); EQ(ManifoldOpusRTPReceiverGivenUp(r), 0);
    ManifoldOpusRTPReceiverDestroy(r);

    // The same server, a real loss: 100 ms, not the whole queue, and it is never asked.
    r = make(o, false);
    for (unsigned s = 0; s < 6; s++) if (s != 2) packet(r, s);
    ms(99); service(r); EQ(o->count, 2); ms(1); service(r); EQ(o->count, 5); EQ(o->lost[2], 1);
    EQ(o->asks, 0); EQ(stats(r).nackSeqsRequested, 0);
    ManifoldOpusRTPReceiverDestroy(r);

    // Nothing left in the queue: no wait.
    r = make(o, true); dueNs = now;
    for (unsigned s = 0; s < 6; s++) if (s != 2) packet(r, s);
    EQ(o->count, 5); EQ(o->lost[2], 1); whole(o, 0, 5);
    ManifoldOpusRTPReceiverDestroy(r);

    // Across the sequence wrap.
    r = make(o, true);
    for (unsigned s = 65530; s < 65545; s++) if (s != 65535 && s != 65536) packet(r, s);
    packet(r, 65536); ms(200); service(r); EQ(o->count, 14); whole(o, 65530, 65544);
    EQ(ManifoldOpusRTPReceiverGivenUp(r), 1);
    ManifoldOpusRTPReceiverDestroy(r);

    // A silent sender (the time jumps, the numbering does not) is not a loss.
    r = make(o, true);
    send_(r, 1, 960); send_(r, 2, 1920); send_(r, 3, 48000); EQ(o->count, 3); EQ(o->lost[2], 0); EQ(o->asks, 0);
    ManifoldOpusRTPReceiverDestroy(r);

    // An outage: nothing to wait for, and the count still adds up.
    r = make(o, true);
    packet(r, 0); packet(r, 200); EQ(o->count, 2); EQ(o->lost[1], 199); whole(o, 0, 200);
    ManifoldOpusRTPReceiverDestroy(r);

    // 1% random loss, half of it resent 40 ms later, 4,000 packets at 20 ms: in order, and every packet accounted for.
    r = make(o, true);
    uint32_t x = 12345; unsigned back[4000] = {0}, lost = 0, resent = 0;
    for (unsigned s = 0; s < 4000; s++) {
        dueNs = now + 200000000ull;
        x = x * 1103515245u + 12345u;
        const bool drop = s > 0 && s < 3980 && (x >> 16) % 100 == 0;
        if (drop) { lost++; if ((x >> 8) & 1) { back[s + 2] = s; resent++; } } else packet(r, s);
        if (back[s]) packet(r, back[s]);
        ms(20); service(r);
    }
    whole(o, 0, 3999); EQ(stats(r).packetsLost, lost); EQ(stats(r).packetsRepairedInTime, resent);
    EQ(ManifoldOpusRTPReceiverGivenUp(r), lost - resent);
    ManifoldOpusRTPReceiverDestroy(r);

    printf("opus_rtp_receiver_test: %d checks, %d failures\n", checks, failures);
    free(o);
    return failures != 0;
}
