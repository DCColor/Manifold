//
//  rtp_depacketizer_test.c
//  Manifold — C harness for App/WebRTC's RTP receiver and its two payload formats, RFC 6184 (H.264) and
//  RFC 7798 (HEVC). docs/HEVC_WHEP_PLAN.md §4, Stages 1 and 2. Run by scripts/ctest/run.sh under ASan and UBSan.
//
//  Synthetic packets, so every case states exactly what it feeds. Each payload is copied into its own
//  heap block of exactly its size before it is submitted: an overread is an ASan failure, not luck.
//  Time is virtual (run.sh renames clock_gettime_nsec_np), so the NACK cases do not sleep.
//

#include "H264Depacketizer.h"
#include "HEVCDepacketizer.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int failures = 0, checks = 0;
#define CHECK(cond, ...) do { checks++; if (!(cond)) { failures++; \
    fprintf(stderr, "FAIL %s:%d: ", __func__, __LINE__); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)
#define EQ(got, want) do { const long long g_ = (long long)(got), w_ = (long long)(want); \
    CHECK(g_ == w_, "%s: got %lld, want %lld", #got, g_, w_); } while (0)

static uint64_t virtualNow = 1000000000ull;
uint64_t ManifoldTestNow(clockid_t clock);
uint64_t ManifoldTestNow(clockid_t clock) { (void)clock; return virtualNow; }

// ── Packets ────────────────────────────────────────────────────────────────────────────────

typedef struct { uint8_t bytes[8192]; size_t size; } Buf;

static void put(Buf *b, const void *p, size_t n) { memcpy(b->bytes + b->size, p, n); b->size += n; }
static void put8(Buf *b, unsigned v) { const uint8_t x = (uint8_t)v; put(b, &x, 1); }
static void put16(Buf *b, unsigned v) { put8(b, v >> 8); put8(b, v); }

enum { PT = 96, SSRC = 0x11223344 };

/// Submits to either codec's receiver.
typedef struct {
    ManifoldH264Depacketizer *h264;
    ManifoldHEVCDepacketizer *hevc;
} Target;

static void submitRaw(Target t, const uint8_t *packet, size_t size) {
    uint8_t *exact = malloc(size ? size : 1);
    memcpy(exact, packet, size);
    if (t.h264) ManifoldH264DepacketizerSubmitRTP(t.h264, exact, size);
    if (t.hevc) ManifoldRTPReceiverSubmit(ManifoldHEVCDepacketizerReceiver(t.hevc), exact, size);
    free(exact);
}

static void header(Buf *b, unsigned seq, unsigned ts, bool marker) {
    put8(b, 0x80); put8(b, (marker ? 0x80 : 0) | PT); put16(b, seq);
    put16(b, ts >> 16); put16(b, ts); put16(b, SSRC >> 16); put16(b, SSRC & 0xFFFF);
}

static void submit(Target t, unsigned seq, unsigned ts, bool marker, const Buf *payload) {
    Buf p = { .size = 0 };
    header(&p, seq, ts, marker);
    put(&p, payload->bytes, payload->size);
    submitRaw(t, p.bytes, p.size);
}

/// `n` bytes of picture data that differ from byte to byte and from `seed` to `seed`.
static void body(Buf *b, unsigned seed, size_t n) { for (size_t i = 0; i < n; i++) put8(b, 0x40 + (seed * 31 + i * 7) % 0xB0); }

/// True when `run` (4-byte length prefixes) holds exactly these NAL units.
static bool holds(const Buf *run, const Buf *const *nals, int count) {
    size_t at = 0;
    for (int i = 0; i < count; i++) {
        if (at + 4 + nals[i]->size > run->size) return false;
        const uint8_t *p = run->bytes + at;
        if ((((size_t)p[0] << 24) | ((size_t)p[1] << 16) | ((size_t)p[2] << 8) | p[3]) != nals[i]->size) return false;
        if (memcmp(p + 4, nals[i]->bytes, nals[i]->size)) return false;
        at += 4 + nals[i]->size;
    }
    return at == run->size;
}
#define HOLDS(run, ...) holds(run, (const Buf *const[]){ __VA_ARGS__ }, \
                              (int)(sizeof((const Buf *const[]){ __VA_ARGS__ }) / sizeof(Buf *)))

// ── H.264 ──────────────────────────────────────────────────────────────────────────────────

typedef struct { int count; Buf data; uint32_t ts; bool keyframe; size_t spsSize, ppsSize; } H264Sink;

static void onH264(const ManifoldH264AccessUnit *au, void *context) {
    H264Sink *s = context;
    s->count++; s->data.size = 0; put(&s->data, au->data, au->size);
    s->ts = au->rtpTimestamp; s->keyframe = au->keyframe; s->spsSize = au->spsSize; s->ppsSize = au->ppsSize;
}

static Target makeH264(H264Sink *sink) {
    memset(sink, 0, sizeof *sink);
    Target t = { ManifoldH264DepacketizerCreate(), NULL };
    ManifoldH264DepacketizerSetPayloadType(t.h264, PT);
    ManifoldH264DepacketizerSetAccessUnitHandler(t.h264, onH264, sink);
    return t;
}

static ManifoldH264DepacketizerStats h264Stats(Target t) {
    ManifoldH264DepacketizerStats s; ManifoldH264DepacketizerCopyStats(t.h264, &s); return s;
}

static Buf h264NAL(unsigned type, unsigned seed, size_t n) {
    Buf b = { .size = 0 }; put8(&b, 0x60 | type); body(&b, seed, n); return b;
}

/// Fragment `i` of `count` of a NAL unit, as FU-A.
static Buf h264FU(const Buf *nal, int i, int count) {
    Buf b = { .size = 0 };
    const size_t rest = nal->size - 1, from = rest * (size_t)i / (size_t)count, to = rest * (size_t)(i + 1) / (size_t)count;
    put8(&b, (nal->bytes[0] & 0xE0) | 28);
    put8(&b, (i == 0 ? 0x80 : 0) | (i == count - 1 ? 0x40 : 0) | (nal->bytes[0] & 0x1F));
    put(&b, nal->bytes + 1 + from, to - from);
    return b;
}

static void testH264PacketForms(void) {
    H264Sink s; Target t = makeH264(&s);
    const Buf sps = h264NAL(7, 1, 10), pps = h264NAL(8, 2, 4), idr = h264NAL(5, 3, 900), p = h264NAL(1, 4, 60);
    // STAP-A(SPS, PPS), then an IDR in three FU-A.
    Buf stap = { .size = 0 };
    put8(&stap, 0x78); put16(&stap, (unsigned)sps.size); put(&stap, sps.bytes, sps.size);
    put16(&stap, (unsigned)pps.size); put(&stap, pps.bytes, pps.size);
    submit(t, 100, 9000, false, &stap);
    for (int i = 0; i < 3; i++) { const Buf fu = h264FU(&idr, i, 3); submit(t, 101 + (unsigned)i, 9000, i == 2, &fu); }
    EQ(s.count, 1); EQ(s.ts, 9000); EQ(s.keyframe, 1); EQ(s.spsSize, sps.size); EQ(s.ppsSize, pps.size);
    CHECK(HOLDS(&s.data, &idr), "the IDR is rebuilt byte for byte");
    submit(t, 104, 12000, true, &p);
    EQ(s.count, 2); EQ(s.keyframe, 0);
    CHECK(HOLDS(&s.data, &p), "a single NAL unit packet");

    ManifoldH264DepacketizerStats st = h264Stats(t);
    EQ(st.fuaPackets, 3); EQ(st.fuaReassembled, 1); EQ(st.fuaDropped, 0); EQ(st.nalSPS, 1); EQ(st.nalPPS, 1);
    EQ(st.rtp.packetsReceived, 5); EQ(st.rtp.packetsAccepted, 5); EQ(st.rtp.packetsMalformed, 0); EQ(st.accessUnitsIncomplete, 0);

    // A truncated STAP-A, a FU-A with no data, and types this file does not implement.
    stap.size -= 1; submit(t, 105, 15000, false, &stap);
    Buf bad = { .size = 0 }; put8(&bad, 0x7C); put8(&bad, 0x85); submit(t, 106, 15000, false, &bad);
    bad.size = 0; put8(&bad, 0x7D); put16(&bad, 0); submit(t, 107, 15000, false, &bad);
    st = h264Stats(t);
    EQ(st.rtp.packetsMalformed, 2); EQ(st.nalUnsupported, 1); EQ(s.count, 2);
    ManifoldH264DepacketizerDestroy(t.h264);
}

static void testH264Loss(void) {
    H264Sink s; Target t = makeH264(&s);
    const Buf big = h264NAL(1, 5, 1200), a = h264NAL(1, 6, 50), b = h264NAL(1, 7, 50), c = h264NAL(1, 8, 50);
    // Mid-fragment: fragment 2 of 4 lost. The access unit is skipped, the next one is not.
    for (int i = 0; i < 4; i++) if (i != 1) { const Buf fu = h264FU(&big, i, 4); submit(t, 10 + (unsigned)i, 1000, i == 3, &fu); }
    ManifoldH264DepacketizerStats st = h264Stats(t);
    EQ(s.count, 0); EQ(st.fuaDropped, 1); EQ(st.fuaReassembled, 0);
    submit(t, 14, 4000, true, &a);
    EQ(s.count, 1); CHECK(HOLDS(&s.data, &a), "the frame after the loss is intact");
    // A whole slice lost between two others: nothing but the sequence number says so.
    submit(t, 15, 7000, false, &a); submit(t, 17, 7000, true, &c);
    EQ(s.count, 1); st = h264Stats(t); EQ(st.accessUnitsIncompleteInterior, 2);
    // The marker's packet lost: that frame is skipped, the next one is provably whole.
    submit(t, 18, 10000, false, &a); submit(t, 20, 13000, true, &b);
    EQ(s.count, 2); CHECK(HOLDS(&s.data, &b), "the frame after a lost marker is intact");
    st = h264Stats(t);
    EQ(st.accessUnitsIncompleteTail, 1); EQ(st.rtp.accessUnitsByTimestamp, 1); EQ(st.rtp.seqGaps, 3); EQ(st.rtp.packetsLost, 3);
    // Two or more lost across a boundary: the new frame is skipped too.
    submit(t, 23, 16000, true, &a);
    EQ(s.count, 2); st = h264Stats(t); EQ(st.accessUnitsIncompleteHead, 1);
    // A sender with no marker bits: every frame closed by the next one's timestamp is complete.
    submit(t, 24, 19000, false, &a); submit(t, 25, 22000, false, &b); submit(t, 26, 25000, false, &c);
    EQ(s.count, 4); EQ(s.ts, 22000);
    // End of stream: the open frame cannot be shown to be complete.
    ManifoldH264DepacketizerFlush(t.h264);
    EQ(s.count, 4); st = h264Stats(t);
    EQ(st.accessUnitsIncomplete, st.accessUnitsIncompleteInterior + st.accessUnitsIncompleteHead + st.accessUnitsIncompleteTail);
    ManifoldH264DepacketizerDestroy(t.h264);
}

/// A keyframe sent as ONE slice that loses any of its fragments is counted, once, and never submitted.
static void testH264LostSingleSliceKeyframe(void) {
    const Buf sps = h264NAL(7, 1, 10), idr = h264NAL(5, 3, 1200), p = h264NAL(1, 4, 60), sei = h264NAL(6, 2, 20);
    for (int lost = 0; lost < 4; lost++) {
        H264Sink s; Target t = makeH264(&s);
        submit(t, 1, 1000, true, &p); submit(t, 2, 4000, false, &sps);
        for (int i = 0; i < 4; i++) if (i != lost) { const Buf fu = h264FU(&idr, i, 4); submit(t, 3 + (unsigned)i, 4000, i == 3, &fu); }
        submit(t, 7, 7000, true, &p);
        ManifoldH264DepacketizerStats st = h264Stats(t);
        EQ(s.count, 2); EQ(s.ts, 7000); CHECK(HOLDS(&s.data, &p), "the frame after is intact (fragment %d lost)", lost);
        EQ(st.keyframesIncomplete, 1); EQ(st.keyframes, 0); EQ(st.accessUnitsIncomplete, 1);
        EQ(st.accessUnitsIncompleteInterior, lost < 3); EQ(st.accessUnitsIncompleteTail, lost == 3); EQ(st.accessUnitsIncompleteReference, 1);
        // The lost fragment comes back after its frame closed: not a second lost keyframe.
        const Buf late = h264FU(&idr, lost, 4); submit(t, 3 + (unsigned)lost, 4000, lost == 3, &late);
        submit(t, 8, 10000, true, &p);
        st = h264Stats(t); EQ(st.keyframesIncomplete, 1); EQ(st.accessUnitsIncompleteReference, st.accessUnitsIncomplete);
        ManifoldH264DepacketizerDestroy(t.h264);
    }
    // Joined in the middle of one: no gap to see, and the fragments say what it was.
    H264Sink s; Target t = makeH264(&s);
    for (int i = 1; i < 3; i++) { const Buf fu = h264FU(&idr, i, 3); submit(t, 10 + (unsigned)i, 1000, i == 2, &fu); }
    EQ(s.count, 0); EQ(h264Stats(t).keyframesIncomplete, 1);
    // Opened by an SEI, then the slice cut: a keyframe. The next is not one, and is not called one.
    submit(t, 13, 4000, false, &sei);
    for (int i = 0; i < 3; i += 2) { const Buf fu = h264FU(&idr, i, 3); submit(t, 14 + (unsigned)i, 4000, i == 2, &fu); }
    for (int i = 0; i < 3; i += 2) { const Buf fu = h264FU(&p, i, 3); submit(t, 17 + (unsigned)i, 7000, i == 2, &fu); }
    ManifoldH264DepacketizerStats st = h264Stats(t);
    EQ(s.count, 0); EQ(st.keyframesIncomplete, 2); EQ(st.accessUnitsIncomplete, 3); EQ(st.accessUnitsIncompleteRefUnknown, 0);
    // A cut SEI says nothing about a picture.
    const Buf big = h264NAL(6, 9, 300), first = h264FU(&big, 0, 3), last = h264FU(&big, 2, 3);
    submit(t, 20, 10000, false, &first); submit(t, 22, 10000, true, &last);
    st = h264Stats(t); EQ(st.accessUnitsIncomplete, 3);
    submit(t, 23, 13000, true, &p); EQ(s.count, 1);
    // Skipped at the end of the stream too.
    const Buf open = h264FU(&idr, 0, 3); submit(t, 24, 16000, false, &open); ManifoldH264DepacketizerFlush(t.h264);
    st = h264Stats(t); EQ(st.keyframesIncomplete, 3); EQ(st.accessUnitsIncompleteTail, 1); EQ(s.count, 1);
    ManifoldH264DepacketizerDestroy(t.h264);
}

// ── The receiver, through the H.264 format ─────────────────────────────────────────────────

typedef struct { int calls; uint16_t seqs[64]; unsigned count; uint32_t ssrc; } NackSink;
static void onNack(const uint16_t *seqs, unsigned int count, uint32_t ssrc, void *context) {
    NackSink *n = context; n->calls++; n->count = count; n->ssrc = ssrc; memcpy(n->seqs, seqs, count * sizeof *seqs);
}

static void testReceiver(void) {
    H264Sink s; Target t = makeH264(&s);
    const Buf nal = h264NAL(1, 9, 40);
    // CSRCs, a header extension and padding are all removed.
    Buf p = { .size = 0 };
    header(&p, 65534, 1000, true); p.bytes[0] = 0x80 | 0x20 | 0x10 | 2;
    put16(&p, 1); put16(&p, 1); put16(&p, 2); put16(&p, 2);          // two CSRCs
    put16(&p, 0xBEDE); put16(&p, 1); put16(&p, 7); put16(&p, 7);     // one extension word
    put(&p, nal.bytes, nal.size); put8(&p, 0); put8(&p, 0); put8(&p, 3);
    submitRaw(t, p.bytes, p.size);
    EQ(s.count, 1); CHECK(HOLDS(&s.data, &nal), "the payload alone");
    // Rejected: short, wrong version, padding past the start, RTCP, another payload type, another SSRC.
    submitRaw(t, p.bytes, 11);
    Buf q = p; q.bytes[0] = 0x40; submitRaw(t, q.bytes, q.size);
    q = p; q.bytes[q.size - 1] = 0xFF; submitRaw(t, q.bytes, q.size);
    q = p; q.bytes[1] = 72; submitRaw(t, q.bytes, q.size);
    q = p; q.bytes[1] = 97; submitRaw(t, q.bytes, q.size);
    q = p; q.bytes[8] ^= 1; submitRaw(t, q.bytes, q.size);
    ManifoldH264DepacketizerStats st = h264Stats(t);
    EQ(st.rtp.packetsMalformed, 3); EQ(st.rtp.packetsRTCP, 1); EQ(st.rtp.packetsWrongPayloadType, 1);
    EQ(st.rtp.packetsWrongSSRC, 1); EQ(st.rtp.packetsAccepted, 1); EQ(s.count, 1);

    // Across the sequence wrap: 65535 and 0 lost, 1 arrives. Both are asked for, in order.
    ManifoldRTPLossPolicy policy = ManifoldRTPDefaultLossPolicy();
    policy.controlGroupPerMille = 0;
    ManifoldH264DepacketizerSetLossPolicy(t.h264, &policy);
    NackSink n; memset(&n, 0, sizeof n);
    ManifoldH264DepacketizerSetNackRequestHandler(t.h264, onNack, &n);
    submit(t, 1, 4000, true, &nal);
    EQ(n.calls, 1); EQ(n.count, 2); EQ(n.seqs[0], 65535); EQ(n.seqs[1], 0); EQ(n.ssrc, SSRC);
    // One comes back in time, the other never does.
    virtualNow += 20000000ull; submit(t, 65535, 2000, true, &nal);
    st = h264Stats(t); EQ(st.rtp.packetsRecovered, 1); EQ(st.rtp.packetsOutstanding, 1); EQ(st.rtp.askedRecoveredUsMax, 20000);
    virtualNow += 500000000ull;
    for (unsigned i = 0; i < 64; i++) submit(t, 2 + i, 7000 + i * 3000, true, &nal);   // enough to sweep the table
    st = h264Stats(t);
    EQ(st.rtp.packetsStillMissing, 1); EQ(st.rtp.packetsOutstanding, 0);
    EQ(st.rtp.packetsLost, st.rtp.packetsRecovered + st.rtp.packetsStillMissing + st.rtp.packetsOutstanding);
    ManifoldRTPReception rx; ManifoldH264DepacketizerCopyReception(t.h264, &rx);
    EQ(rx.extendedHighestSeq, 65536 + 65); EQ(rx.expected, 65536 + 65 - 65534 + 1); EQ(rx.cumulativeLost, 1);
    // An outage is written off whole and never asked for.
    const int calls = n.calls;
    submit(t, 66 + 200, 900000, true, &nal);
    st = h264Stats(t); EQ(st.rtp.nackGapsTooLarge, 1); EQ(n.calls, calls);
    ManifoldH264DepacketizerDestroy(t.h264);

    const ManifoldRTPPayloadFormat partial = { .handlePayload = NULL };
    CHECK(ManifoldRTPReceiverCreate(&partial, NULL) == NULL, "a format with a function missing is refused");
}

// ── HEVC ───────────────────────────────────────────────────────────────────────────────────

typedef struct {
    int count;                          // complete access units only: a damaged one never gets here
    Buf data; uint32_t ts; bool keyframe; uint8_t irap; size_t vps, sps; unsigned pps;
} HEVCSink;

static void onHEVC(const ManifoldHEVCAccessUnit *au, void *context) {
    HEVCSink *s = context;
    s->count++;
    s->data.size = 0; put(&s->data, au->contents.data, au->contents.size);
    s->ts = au->rtpTimestamp; s->keyframe = au->keyframe; s->irap = au->contents.randomAccessType;
    s->vps = au->contents.vpsSize; s->sps = au->contents.spsSize; s->pps = au->contents.ppsCount;
}

static Target makeHEVC(HEVCSink *sink, unsigned maxDONDiff) {
    memset(sink, 0, sizeof *sink);
    Target t = { NULL, ManifoldHEVCDepacketizerCreate() };
    ManifoldRTPReceiverSetPayloadType(ManifoldHEVCDepacketizerReceiver(t.hevc), PT);
    ManifoldHEVCDepacketizerSetMaxDONDiff(t.hevc, maxDONDiff);
    ManifoldHEVCDepacketizerSetAccessUnitHandler(t.hevc, onHEVC, sink);
    return t;
}

static ManifoldHEVCDepacketizerStats hevcStats(Target t) {
    ManifoldHEVCDepacketizerStats s; ManifoldHEVCDepacketizerCopyStats(t.hevc, &s); return s;
}

/// Access units emitted, then skipped by where the hole was. Checks the totals add up too.
static void expectHEVC(int line, Target t, const HEVCSink *s, int emitted, int interior, int head, int tail) {
    const ManifoldHEVCAccessUnitBuilderStats b = hevcStats(t).builder;
    const int got[] = { s->count, (int)b.accessUnitsIncompleteInterior, (int)b.accessUnitsIncompleteHead, (int)b.accessUnitsIncompleteTail };
    const int want[] = { emitted, interior, head, tail };
    CHECK(!memcmp(got, want, sizeof got), "line %d: emitted/interior/head/tail %d/%d/%d/%d, want %d/%d/%d/%d", line,
          got[0], got[1], got[2], got[3], want[0], want[1], want[2], want[3]);
    EQ(b.accessUnits, s->count);
    EQ(b.accessUnitsIncomplete, interior + head + tail);
    EQ(b.accessUnitsIncomplete, b.accessUnitsIncompleteReference + b.accessUnitsIncompleteDisposable + b.accessUnitsIncompleteRefUnknown);
    EQ(b.accessUnits, b.accessUnitsReference + b.accessUnitsDisposable);
}
#define EXPECT(...) expectHEVC(__LINE__, t, &s, __VA_ARGS__)

/// The two-byte header: type, nuh_layer_id, nuh_temporal_id_plus1.
static void hevcHeader(Buf *b, unsigned type, unsigned layer, unsigned tid1) {
    put8(b, type << 1 | layer >> 5); put8(b, (layer & 31) << 3 | tid1);
}
static Buf hevcNAL(unsigned type, unsigned layer, unsigned tid1, unsigned seed, size_t n) {
    Buf b = { .size = 0 }; hevcHeader(&b, type, layer, tid1); body(&b, seed, n); return b;
}

/// Fragment `i` of `count`, as an FU. `don` below 0: no DONL. The payload header copies the NAL unit's
/// layer and temporal id, as §4.4.3 requires.
static Buf hevcFU(const Buf *nal, int i, int count, int don) {
    Buf b = { .size = 0 };
    const size_t rest = nal->size - 2, from = rest * (size_t)i / (size_t)count, to = rest * (size_t)(i + 1) / (size_t)count;
    put8(&b, (nal->bytes[0] & 0x81) | 49 << 1); put8(&b, nal->bytes[1]);
    put8(&b, (i == 0 ? 0x80 : 0) | (i == count - 1 ? 0x40 : 0) | ((nal->bytes[0] >> 1) & 0x3F));
    if (i == 0 && don >= 0) put16(&b, (unsigned)don);
    put(&b, nal->bytes + 2 + from, to - from);
    return b;
}
/// A single NAL unit packet carrying a DONL.
static Buf hevcSingle(const Buf *nal, unsigned don) {
    Buf b = { .size = 0 }; put(&b, nal->bytes, 2); put16(&b, don); put(&b, nal->bytes + 2, nal->size - 2); return b;
}
/// An aggregation packet. `don` below 0: no DONL. Each later unit's DON is one more: DOND 0.
static Buf hevcAP(const Buf *const *nals, int count, int don) {
    Buf b = { .size = 0 }; hevcHeader(&b, 48, 0, 1);
    for (int i = 0; i < count; i++) {
        if (don >= 0) { if (i == 0) put16(&b, (unsigned)don); else put8(&b, 0); }
        put16(&b, (unsigned)nals[i]->size); put(&b, nals[i]->bytes, nals[i]->size);
    }
    return b;
}

/// VPS, SPS and PPS aggregated, an IDR in fragments, then a trailing picture: with and without DONL.
static void testHEVCPacketForms(void) {
    const Buf vps = hevcNAL(32, 0, 1, 1, 20), sps = hevcNAL(33, 0, 1, 2, 40);
    Buf pps = hevcNAL(34, 0, 1, 3, 4); pps.bytes[2] = 0xC1;                 // ue '1': id 0
    const Buf idr = hevcNAL(19, 0, 1, 4, 2000), trail = hevcNAL(1, 0, 2, 5, 70), slice2 = hevcNAL(1, 0, 2, 6, 90);
    const Buf *const sets[] = { &vps, &sps, &pps }, *const slices[] = { &trail, &slice2 };
    for (int donl = 0; donl <= 1; donl++) {
        HEVCSink s; Target t = makeHEVC(&s, donl ? 1 : 0);
        unsigned seq = 65533;                                             // the wrap falls inside the IDR
#define DON(d) (donl ? (int)((d) & 0xFFFF) : -1)
        const Buf ap = hevcAP(sets, 3, DON(65534));                       // DONs 65534, 65535, 0
        submit(t, seq++ & 0xFFFF, 1000, false, &ap);
        for (int i = 0; i < 4; i++) { const Buf fu = hevcFU(&idr, i, 4, DON(1)); submit(t, seq++ & 0xFFFF, 1000, i == 3, &fu); }
        EQ(s.count, 1); EQ(s.keyframe, 1); EQ(s.irap, 19); EQ(s.ts, 1000);
        EQ(s.vps, vps.size); EQ(s.sps, sps.size); EQ(s.pps, 1);
        CHECK(HOLDS(&s.data, &idr), "the IDR is rebuilt byte for byte, header included (donl %d)", donl);
        const Buf single = donl ? hevcSingle(&trail, 2) : trail;
        submit(t, seq++ & 0xFFFF, 4000, true, &single);
        EQ(s.count, 2); EQ(s.keyframe, 0); EQ(s.ts, 4000);
        CHECK(HOLDS(&s.data, &trail), "a single NAL unit packet, temporal id kept (donl %d)", donl);
        const Buf two = hevcAP(slices, 2, DON(3));
        submit(t, seq++ & 0xFFFF, 7000, true, &two);
        EQ(s.count, 3); CHECK(HOLDS(&s.data, &trail, &slice2), "two slices from one aggregation packet (donl %d)", donl);
        const ManifoldHEVCDepacketizerStats st = hevcStats(t);
        EQ(st.aggregationPackets, 2); EQ(st.fuPackets, 4); EQ(st.fuReassembled, 1); EQ(st.fuDropped, 0); EQ(st.singleNALPackets, 1);
        EQ(st.donOutOfOrder, 0); EXPECT(3, 0, 0, 0); EQ(st.rtp.packetsMalformed, 0); EQ(st.rtp.seqGaps, 0);
        ManifoldHEVCDepacketizerDestroy(t.hevc);
    }
}

static void testHEVCDON(void) {
    HEVCSink s; Target t = makeHEVC(&s, 2);
    const Buf a = hevcNAL(1, 0, 1, 1, 30), b = hevcNAL(1, 0, 1, 2, 30);
    const Buf *const both[] = { &a, &b };
    const Buf late = hevcSingle(&a, 6), early = hevcSingle(&b, 5);
    submit(t, 1, 1000, false, &late); submit(t, 2, 1000, true, &early);
    EQ(s.count, 1); EQ(hevcStats(t).donOutOfOrder, 1);
    // DOND counts from the previous unit: DON 10, then 10 + 4 + 1 = 15. So 15 again is not an advance, 16 is.
    Buf ap = hevcAP(both, 2, 10);
    ap.bytes[2 + 2 + 2 + a.size] = 4;
    submit(t, 3, 4000, true, &ap); EQ(hevcStats(t).donOutOfOrder, 1);
    const Buf same = hevcSingle(&a, 15), next = hevcSingle(&a, 16);
    submit(t, 4, 7000, true, &same); EQ(hevcStats(t).donOutOfOrder, 2);
    submit(t, 5, 10000, true, &next); EQ(hevcStats(t).donOutOfOrder, 2);
    // Too short for the DONL it must carry: the frame's NAL unit is gone, and nothing is read past the end.
    Buf cut = { .size = 0 }; put(&cut, late.bytes, 3); submit(t, 6, 13000, false, &cut);
    EQ(s.count, 4); submit(t, 7, 13000, true, &next);
    EXPECT(4, 1, 0, 0); EQ(hevcStats(t).rtp.packetsMalformed, 1);
    ManifoldHEVCDepacketizerDestroy(t.hevc);
}

static void testHEVCLoss(void) {
    const Buf big = hevcNAL(1, 0, 1, 7, 1500), a = hevcNAL(1, 0, 1, 8, 50), b = hevcNAL(1, 0, 1, 9, 50);
    for (int donl = 0; donl <= 1; donl++) {
        const Buf pa = donl ? hevcSingle(&a, 100) : a, pb = donl ? hevcSingle(&b, 101) : b;
        for (int lost = 0; lost < 4; lost++) {                       // each fragment of four in turn
            HEVCSink s; Target t = makeHEVC(&s, donl ? 1 : 0);
            submit(t, 1, 1000, true, &pa);
            submit(t, 2, 4000, false, &pa);                          // a whole slice, then the fragmented one
            for (int i = 0; i < 4; i++) if (i != lost) { const Buf fu = hevcFU(&big, i, 4, donl ? 7 : -1); submit(t, 3 + (unsigned)i, 4000, i == 3, &fu); }
            submit(t, 7, 7000, true, &pb);
            EXPECT(2, lost < 3, 0, lost == 3);                       // the last one carried the marker
            CHECK(HOLDS(&s.data, &b), "the frame after is intact (fragment %d lost)", lost); EQ(s.ts, 7000);
            const ManifoldHEVCDepacketizerStats st = hevcStats(t);
            EQ(st.fuReassembled, 0); EQ(st.fuDropped, lost == 0 ? 0 : 1); EQ(st.rtp.packetsLost, 1);
            ManifoldHEVCDepacketizerDestroy(t.hevc);
        }
    }
    // Where the hole was: interior, tail, head.
    HEVCSink s; Target t = makeHEVC(&s, 0);
    submit(t, 1, 1000, false, &a); submit(t, 3, 1000, true, &b);
    EXPECT(0, 1, 0, 0);
    submit(t, 4, 4000, false, &a); submit(t, 6, 7000, false, &b);
    EXPECT(0, 1, 0, 1);
    submit(t, 7, 7000, true, &a);                                    // only the marker's packet was lost
    EXPECT(1, 1, 0, 1); EQ(s.ts, 7000); CHECK(HOLDS(&s.data, &b, &a), "the frame after a lost marker is intact");
    submit(t, 10, 10000, true, &a);
    EXPECT(1, 1, 1, 1);
    // A sender with no marker bits: every frame closed by the next one's timestamp is complete.
    submit(t, 11, 13000, false, &a); submit(t, 12, 16000, false, &b); submit(t, 13, 19000, false, &a);
    EXPECT(3, 1, 1, 1); EQ(s.ts, 16000);
    ManifoldHEVCDepacketizerDestroy(t.hevc);
}

/// A skipped keyframe is counted as one when any part of a slice of it survived.
static void testHEVCSkippedKeyframe(void) {
    const Buf sps = hevcNAL(33, 0, 1, 2, 40), whole = hevcNAL(21, 0, 1, 3, 60), cut = hevcNAL(21, 0, 1, 4, 900), trail = hevcNAL(1, 0, 1, 5, 70);
    HEVCSink s; Target t = makeHEVC(&s, 0);
    // Two slices, the second short of its middle fragment.
    submit(t, 1, 1000, false, &sps); submit(t, 2, 1000, false, &whole);
    for (int i = 0; i < 3; i += 2) { const Buf fu = hevcFU(&cut, i, 3, -1); submit(t, 3 + (unsigned)i, 1000, i == 2, &fu); }
    EXPECT(0, 1, 0, 0); EQ(hevcStats(t).builder.randomAccessUnitsIncomplete, 1);
    submit(t, 6, 4000, true, &trail);
    EXPECT(1, 1, 0, 0); EQ(s.sps, sps.size); EQ(s.keyframe, 0);      // its SPS was kept
    // ONE slice, short of a fragment: the fragments that arrived say what it was. Never submitted.
    for (int i = 0; i < 3; i += 2) { const Buf fu = hevcFU(&cut, i, 3, -1); submit(t, 7 + (unsigned)i, 7000, i == 2, &fu); }
    EXPECT(1, 2, 0, 0); EQ(hevcStats(t).builder.randomAccessUnitsIncomplete, 2); EQ(hevcStats(t).fuDropped, 2);
    submit(t, 10, 10000, true, &trail);
    EXPECT(2, 2, 0, 0); EQ(s.ts, 10000);
    ManifoldHEVCDepacketizerDestroy(t.hevc);

    // Every type and every fragment position, one slice each. Only the random-access types are keyframes.
    const unsigned types[] = { 16, 19, 20, 21, 1, 8 };
    for (unsigned k = 0; k < 6; k++) for (int lost = 0; lost < 4; lost++) {
        const Buf one = hevcNAL(types[k], 0, 1, 6, 1200);
        t = makeHEVC(&s, 0);
        submit(t, 1, 1000, true, &trail);
        for (int i = 0; i < 4; i++) if (i != lost) { const Buf fu = hevcFU(&one, i, 4, -1); submit(t, 2 + (unsigned)i, 4000, i == 3, &fu); }
        submit(t, 6, 7000, true, &trail);
        EXPECT(2, lost == 1 || lost == 2, lost == 0, lost == 3); EQ(s.ts, 7000);
        EQ(hevcStats(t).builder.randomAccessUnitsIncomplete, types[k] >= 16); EQ(hevcStats(t).builder.accessUnitsIncompleteRefUnknown, 0);
        const uint64_t disposable = hevcStats(t).builder.accessUnitsIncompleteDisposable;
        EQ(disposable, types[k] == 8);
        const Buf late = hevcFU(&one, lost, 4, -1); submit(t, 2 + (unsigned)lost, 4000, lost == 3, &late);
        submit(t, 7, 10000, true, &trail);
        EQ(hevcStats(t).builder.randomAccessUnitsIncomplete, types[k] >= 16);   // late: not counted again
        ManifoldHEVCDepacketizerDestroy(t.hevc);
    }
    // An enhancement layer's cut keyframe is not one of ours.
    t = makeHEVC(&s, 0);
    const Buf upper = hevcNAL(19, 1, 1, 6, 900), base = hevcFU(&upper, 0, 3, -1), end = hevcFU(&upper, 2, 3, -1);
    submit(t, 1, 1000, false, &base); submit(t, 3, 1000, true, &end);
    EXPECT(0, 0, 0, 0); EQ(hevcStats(t).builder.randomAccessUnitsIncomplete, 0);
    ManifoldHEVCDepacketizerDestroy(t.hevc);
}

/// NAL units lost although every packet arrived: the access unit must still be skipped.
static void testHEVCLossWithoutAGap(void) {
    const Buf big = hevcNAL(1, 0, 1, 10, 900), a = hevcNAL(1, 0, 1, 11, 50), b = hevcNAL(1, 0, 1, 12, 50);
    const Buf f0 = hevcFU(&big, 0, 3, -1), f1 = hevcFU(&big, 1, 3, -1), f2 = hevcFU(&big, 2, 3, -1);
    HEVCSink s; Target t = makeHEVC(&s, 0);
    // Joined mid-fragment.
    submit(t, 1, 1000, false, &f1); submit(t, 2, 1000, false, &f2); submit(t, 3, 1000, true, &a);
    EXPECT(0, 1, 0, 0); EQ(hevcStats(t).fuDropped, 0);
    // PACI.
    Buf paci = { .size = 0 }; hevcHeader(&paci, 50, 0, 1); body(&paci, 1, 30);
    submit(t, 4, 4000, false, &a); submit(t, 5, 4000, true, &paci);
    EXPECT(0, 2, 0, 0); EQ(hevcStats(t).paciDropped, 1);
    // A second start before the first ended.
    submit(t, 6, 7000, false, &f0); submit(t, 7, 7000, false, &f0); submit(t, 8, 7000, false, &f1); submit(t, 9, 7000, true, &f2);
    EXPECT(0, 3, 0, 0); EQ(hevcStats(t).fuDropped, 1); EQ(hevcStats(t).fuReassembled, 1);
    // The marker on a fragment that is not the last. The leftover must not join the next frame's.
    submit(t, 10, 10000, false, &a); submit(t, 11, 10000, true, &f0);
    EXPECT(0, 4, 0, 0); EQ(hevcStats(t).fuDropped, 2);
    submit(t, 12, 13000, false, &a); submit(t, 13, 13000, true, &b);
    EXPECT(1, 4, 0, 0); CHECK(HOLDS(&s.data, &a, &b), "clean again");
    // A type RFC 7798 does not define: counted, and no reason to condemn the frame.
    Buf odd = { .size = 0 }; hevcHeader(&odd, 55, 0, 1); body(&odd, 1, 9);
    submit(t, 14, 16000, false, &odd); submit(t, 15, 16000, true, &a);
    EXPECT(2, 4, 0, 0); EQ(hevcStats(t).packetsUnsupported, 1);
    // Malformed: one byte; an aggregation packet with nothing in it, cut short, and with a stray byte; an
    // FU with no FU header, and one with no data.
    const Buf *const both[] = { &a, &b };
    Buf bad[6]; memset(bad, 0, sizeof bad);
    put8(&bad[0], 2);
    hevcHeader(&bad[1], 48, 0, 1);
    bad[2] = hevcAP(both, 2, -1); bad[2].size -= 1;
    bad[3] = hevcAP(both, 2, -1); put8(&bad[3], 0);
    hevcHeader(&bad[4], 49, 0, 1);
    hevcHeader(&bad[5], 49, 0, 1); put8(&bad[5], 0x81);
    for (unsigned i = 0; i < 6; i++) {
        submit(t, 16 + 2 * i, 20000 + 3000 * i, false, &bad[i]); submit(t, 17 + 2 * i, 20000 + 3000 * i, true, &a);
        EXPECT(2, 5 + (int)i, 0, 0); EQ(hevcStats(t).rtp.packetsMalformed, i + 1);
    }
    // Damage with nothing left to skip does not reach the next frame.
    submit(t, 28, 50000, true, &paci); EXPECT(2, 10, 0, 0);
    submit(t, 29, 53000, true, &a); EXPECT(3, 10, 0, 0); EQ(s.ts, 53000);
    ManifoldHEVCDepacketizerDestroy(t.hevc);
}

/// A fragment that never ends stops at the cap; the memory is not the sender's to choose.
static void testHEVCOversizeFragment(void) {
    HEVCSink s; Target t = makeHEVC(&s, 0);
    const Buf nal = hevcNAL(1, 0, 1, 13, 6000), a = hevcNAL(1, 0, 1, 14, 20);
    const Buf start = hevcFU(&nal, 0, 3, -1);
    Buf middle = start; middle.bytes[2] &= 0x3F;
    submit(t, 0, 1000, false, &start);
    unsigned seq = 1;
    for (; seq < 2200; seq++) submit(t, seq, 1000, false, &middle);       // 2,200 × 2,000 bytes > 4 MB
    EQ(hevcStats(t).fuDropped, 1);
    submit(t, seq++, 1000, true, &a); EXPECT(0, 1, 0, 0);
    submit(t, seq++, 4000, true, &a); EXPECT(1, 1, 0, 0);
    ManifoldHEVCDepacketizerDestroy(t.hevc);
}

/// nuh_layer_id > 0 is dropped however it was packed, and is not damage.
static void testHEVCLayers(void) {
    HEVCSink s; Target t = makeHEVC(&s, 0);
    const Buf base = hevcNAL(1, 0, 1, 15, 60), l1 = hevcNAL(1, 1, 1, 16, 60), l33 = hevcNAL(33, 33, 1, 17, 600);
    const Buf *const mixed[] = { &base, &l1 };
    const Buf ap = hevcAP(mixed, 2, -1);
    submit(t, 1, 1000, false, &ap); submit(t, 2, 1000, false, &l1);
    for (int i = 0; i < 2; i++) { const Buf fu = hevcFU(&l33, i, 2, -1); submit(t, 3 + (unsigned)i, 1000, i == 1, &fu); }
    EXPECT(1, 0, 0, 0); CHECK(HOLDS(&s.data, &base), "the base layer only"); EQ(s.sps, 0);
    EQ(hevcStats(t).builder.nalHigherLayer, 3);
    // End of stream mid-frame, as for H.264.
    submit(t, 5, 4000, false, &base);
    ManifoldRTPReceiverFlush(ManifoldHEVCDepacketizerReceiver(t.hevc));
    EXPECT(1, 0, 0, 1);
    ManifoldHEVCDepacketizerDestroy(t.hevc);
}

// ── Holding for a repair (docs/HEVC_WHEP_PLAN.md, Stage 3b), through both formats ──────────

static uint64_t dueNs;                  // when the frame with the hole is due; 0 = not known
static uint32_t askedAbout; static int askedClock;
static int64_t timeLeft(uint32_t ts, void *context) {
    (void)context; askedAbout = ts; askedClock++;
    return dueNs ? (int64_t)(dueNs - virtualNow) : 0;
}
static void ms(unsigned n) { virtualNow += n * 1000000ull; }

typedef struct { H264Sink a; HEVCSink b; NackSink n; bool hevc; } HoldSink;
static Target makeHold(HoldSink *h, bool hevc) {
    memset(h, 0, sizeof *h); h->hevc = hevc;
    Target t = hevc ? makeHEVC(&h->b, 0) : makeH264(&h->a);
    if (hevc) {
        ManifoldRTPReceiverSetTimeLeftHandler(ManifoldHEVCDepacketizerReceiver(t.hevc), timeLeft, NULL);
        ManifoldRTPReceiverSetNackRequestHandler(ManifoldHEVCDepacketizerReceiver(t.hevc), onNack, &h->n);
    } else {
        ManifoldH264DepacketizerSetTimeLeftHandler(t.h264, timeLeft, NULL);
        ManifoldH264DepacketizerSetNackRequestHandler(t.h264, onNack, &h->n);
    }
    dueNs = virtualNow + 280000000ull; askedClock = 0;
    return t;
}
static ManifoldRTPReceiverStats rtp(Target t) { return t.h264 ? h264Stats(t).rtp : hevcStats(t).rtp; }
static uint64_t skippedFrames(Target t) { return t.h264 ? h264Stats(t).accessUnitsIncomplete : hevcStats(t).builder.accessUnitsIncomplete; }
static uint64_t delay(Target t) {
    return t.h264 ? ManifoldH264DepacketizerServiceDelayNs(t.h264) : ManifoldRTPReceiverServiceDelayNs(ManifoldHEVCDepacketizerReceiver(t.hevc));
}
static void service(Target t) {
    if (t.h264) ManifoldH264DepacketizerService(t.h264); else ManifoldRTPReceiverService(ManifoldHEVCDepacketizerReceiver(t.hevc));
}
static void endHold(Target t) {
    const ManifoldRTPReceiverStats r = rtp(t);
    EQ(r.packetsLost, r.packetsRecovered + r.packetsStillMissing + r.packetsOutstanding);
    EQ(r.holdWaits, r.holdWaitsFilled + r.holdWaitsExpired);
    if (t.h264) ManifoldH264DepacketizerDestroy(t.h264); else ManifoldHEVCDepacketizerDestroy(t.hevc);
}
/// Packet `seq` of frames of three, frame k stamped 1000 + 3000k. `key`: that frame is a keyframe.
static void part(Target t, unsigned seq, int key) {
    const unsigned k = seq / 3, i = seq % 3, type = (int)k == key;
    const Buf nal = t.h264 ? h264NAL(type ? 5 : 1, k, 300) : hevcNAL(type ? 19 : 1, 0, 1, k, 300);
    const Buf f = t.h264 ? h264FU(&nal, (int)i, 3) : hevcFU(&nal, (int)i, 3, -1);
    submit(t, seq, 1000 + 3000 * k, i == 2, &f);
}
static int got(const HoldSink *h) { return h->hevc ? h->b.count : h->a.count; }
/// The last frame out is frame `k`, whole.
static bool lastIs(const HoldSink *h, unsigned k) {
    const Buf nal = h->hevc ? hevcNAL(1, 0, 1, k, 300) : h264NAL(1, k, 300);
    return (h->hevc ? h->b.ts : h->a.ts) == 1000 + 3000 * k && HOLDS(h->hevc ? &h->b.data : &h->a.data, &nal);
}

static void testHold(bool hevc) {
    HoldSink h; Target t;

    // Nothing missing: nothing held, and the clock is never asked.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 30; s++) { part(t, s, -1); EQ(got(&h), (int)(s + 1) / 3); EQ(delay(t), 0); }
    service(t); EQ(askedClock, 0); EQ(rtp(t).holdPacketsMax, 0); EQ(skippedFrames(t), 0);
    endHold(t);

    // One packet, repaired in time: asked for at once, everything behind it waits, then comes out whole and in order.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 9; s++) if (s != 4) part(t, s, -1);
    EQ(got(&h), 1); EQ(h.n.calls, 1); EQ(h.n.seqs[0], 4); EQ(askedAbout, 4000); CHECK(delay(t) > 0, "a timer is wanted");
    ms(25); part(t, 4, -1);
    EQ(got(&h), 3); CHECK(lastIs(&h, 2), "whole"); EQ(skippedFrames(t), 0); EQ(delay(t), 0);
    EQ(rtp(t).holdWaitsFilled, 1); EQ(rtp(t).holdFilledUsMax, 25000); EQ(rtp(t).holdPacketsMax, 4);
    part(t, 4, -1); EQ(got(&h), 3); EQ(rtp(t).packetsTooLateToPlace, 1);        // the late original, after its repair
    endHold(t);

    // A burst, repaired out of order, with a second hole behind it: each hole is its own wait.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 18; s++) if ((s < 4 || s > 7) && s != 13) part(t, s, -1);
    EQ(got(&h), 1);
    part(t, 7, -1); part(t, 5, -1); EQ(got(&h), 1); part(t, 4, -1); EQ(got(&h), 2);
    part(t, 6, -1); EQ(got(&h), 4); CHECK(lastIs(&h, 3), "up to the second hole");
    part(t, 13, -1); EQ(got(&h), 6); CHECK(lastIs(&h, 5), "whole"); EQ(skippedFrames(t), 0);
    EQ(rtp(t).holdWaits, 2); EQ(rtp(t).holdWaitsFilled, 2);
    endHold(t);

    // Reordering, no loss: put back in order.
    t = makeHold(&h, hevc);
    const unsigned order[] = { 0, 2, 1, 4, 5, 3, 8, 7, 6 };
    for (int i = 0; i < 9; i++) part(t, order[i], -1);
    EQ(got(&h), 3); CHECK(lastIs(&h, 2), "whole"); EQ(skippedFrames(t), 0);
    endHold(t);

    // Never repaired: held until the frame is due and no longer. That frame is skipped, the ones behind it are not, and
    // the repair that arrives afterwards is dropped.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 12; s++) if (s != 4) part(t, s, -1);
    ms(279); service(t); EQ(got(&h), 1); EQ(delay(t), 1000000);
    ms(1); service(t); EQ(got(&h), 3); CHECK(lastIs(&h, 3), "the frames behind it"); EQ(skippedFrames(t), 1);
    EQ(rtp(t).holdWaitsExpired, 1); EQ(rtp(t).holdExpiredUsMax, 280000); EQ(delay(t), 0);
    const int asks = h.n.calls;
    part(t, 4, -1); EQ(got(&h), 3); EQ(rtp(t).packetsTooLateToPlace, 1);
    ms(50); part(t, 12, -1); EQ(h.n.calls, asks);                                // and it is not asked for again
    endHold(t);

    // The same with the next packet, not the timer, finding the wait over.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 6; s++) if (s != 4) part(t, s, -1);
    ms(281); part(t, 6, -1); EQ(got(&h), 1); EQ(skippedFrames(t), 1);
    part(t, 7, -1); part(t, 8, -1); EQ(got(&h), 2);
    endHold(t);

    // A deadline that moves is followed: the clock is asked again each time.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 6; s++) if (s != 4) part(t, s, -1);
    dueNs -= 200000000ull; ms(81); service(t); EQ(rtp(t).holdWaitsExpired, 1); EQ(skippedFrames(t), 1);
    endHold(t);

    // Half a burst comes back: the wait is not over, and at the deadline the frame is lost.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 9; s++) if (s != 3 && s != 4) part(t, s, -1);
    EQ(askedAbout, 4000);                                                        // the first held: the last one had closed
    ms(20); part(t, 4, -1); EQ(got(&h), 1);
    ms(260); service(t); EQ(got(&h), 2); CHECK(lastIs(&h, 2), "whole"); EQ(skippedFrames(t), 1);
    endHold(t);

    // A lost keyframe packet, repaired, then one that is not.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 9; s++) if (s != 3) part(t, s, 1);
    part(t, 3, 1); EQ(got(&h), 3); EQ(skippedFrames(t), 0);
    EQ(hevc ? hevcStats(t).builder.randomAccessUnits : h264Stats(t).keyframes, 1);
    dueNs = virtualNow + 100000000ull;
    for (unsigned s = 9; s < 15; s++) if (s != 10) part(t, s, 3);
    ms(100); service(t); EQ(got(&h), 4);
    EQ(hevc ? hevcStats(t).builder.randomAccessUnitsIncomplete : h264Stats(t).keyframesIncomplete, 1);
    endHold(t);

    // No due time, or already due: not held, exactly as with no handler.
    t = makeHold(&h, hevc); dueNs = 0;
    for (unsigned s = 0; s < 9; s++) if (s != 4) part(t, s, -1);
    EQ(got(&h), 2); EQ(skippedFrames(t), 1); EQ(rtp(t).holdWaits, 0); EQ(rtp(t).holdGapsNotWaited, 1); EQ(delay(t), 0);
    endHold(t);

    // An outage was never asked for, so it is not waited for.
    t = makeHold(&h, hevc);
    part(t, 0, -1); part(t, 1, -1); part(t, 2, -1); part(t, 90, -1); part(t, 91, -1); part(t, 92, -1);
    part(t, 93, -1); part(t, 94, -1); part(t, 95, -1);
    EQ(rtp(t).holdWaits, 0); EQ(delay(t), 0); EQ(got(&h), 2); EQ(rtp(t).nackGapsTooLarge, 1);
    endHold(t);

    // Never longer than the recovery window, whatever the clock says.
    t = makeHold(&h, hevc); dueNs = virtualNow + 5000000000ull;
    for (unsigned s = 0; s < 9; s++) if (s != 4) part(t, s, -1);
    ms(399); service(t); EQ(got(&h), 1); ms(1); service(t); EQ(got(&h), 2);
    endHold(t);

    // Out of room (2,048): the hole is given up and nothing behind it is lost.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 2106; s++) if (s != 4) part(t, s, -1);
    EQ(got(&h), 701); EQ(skippedFrames(t), 1); EQ(rtp(t).holdWaitsExpired, 1); CHECK(rtp(t).holdPacketsMax <= 2048, "bounded");
    endHold(t);

    // The end of the stream while holding: what is whole comes out.
    t = makeHold(&h, hevc);
    for (unsigned s = 0; s < 9; s++) if (s != 4) part(t, s, -1);
    if (hevc) ManifoldRTPReceiverFlush(ManifoldHEVCDepacketizerReceiver(t.hevc)); else ManifoldH264DepacketizerFlush(t.h264);
    EQ(got(&h), 2); EQ(delay(t), 0); EQ(skippedFrames(t), 1);
    endHold(t);
}

/// Across the sequence wrap; a sender that restarts its numbering; and one that sets no marker bits.
static void testHoldNumbering(void) {
    HoldSink h; const Buf nal = h264NAL(1, 1, 60);
    Target t = makeHold(&h, false);
    submit(t, 65534, 1000, true, &nal); submit(t, 0, 7000, true, &nal); submit(t, 1, 10000, true, &nal); EQ(got(&h), 1);
    submit(t, 65535, 4000, true, &nal); EQ(got(&h), 4); EQ(skippedFrames(t), 0);
    endHold(t);

    t = makeHold(&h, false);
    for (unsigned s = 0; s < 4; s++) submit(t, 30000 + s, 1000 + 3000 * s, true, &nal);
    for (unsigned s = 0; s < 4; s++) submit(t, 5000 + s, 90000 + 3000 * s, true, &nal);
    // The first packet cannot be told from a stray one, and the second starts mid-order: two frames, then all of them.
    EQ(got(&h), 6); EQ(rtp(t).packetsTooLateToPlace, 1);
    endHold(t);

    t = makeHold(&h, false);
    for (unsigned s = 0; s < 6; s++) if (s != 2) submit(t, s, 1000 + 3000 * s, false, &nal);
    EQ(got(&h), 1); submit(t, 2, 7000, false, &nal); EQ(got(&h), 5); EQ(skippedFrames(t), 0);
    endHold(t);
}

/// Every missing packet is asked for unless a control group is asked for.
static void testNoControlGroup(void) {
    EQ(ManifoldRTPDefaultLossPolicy().controlGroupPerMille, 0);
    HoldSink h; Target t = makeHold(&h, false); const Buf nal = h264NAL(1, 1, 60);
    submit(t, 0, 1000, true, &nal);
    for (unsigned i = 1; i <= 40; i++) { ms(100); dueNs = virtualNow + 1; submit(t, 2 * i, 1000 + 3000 * i, true, &nal); }
    EQ(rtp(t).nacksSent, 40); EQ(rtp(t).controlRecovered + rtp(t).controlStillMissing, 0);
    ManifoldH264DepacketizerDestroy(t.h264);
}

int main(void) {
    testH264PacketForms();
    testH264Loss();
    testH264LostSingleSliceKeyframe();
    testReceiver();
    testHEVCPacketForms();
    testHEVCDON();
    testHEVCLoss();
    testHEVCSkippedKeyframe();
    testHEVCLossWithoutAGap();
    testHEVCOversizeFragment();
    testHEVCLayers();
    testHold(false);
    testHold(true);
    testHoldNumbering();
    testNoControlGroup();
    printf("rtp_depacketizer_test: %d checks, %d failed\n", checks, failures);
    return failures ? 1 : 0;
}
