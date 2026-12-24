//
//  hevc_access_unit_builder_test.c
//  Manifold — C harness for App/H264/HEVCAccessUnitBuilder (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10,
//  Stage 3, decision 9). Run by scripts/ctest/run.sh, which compiles it with the real scanner, both
//  builders and the SRT reader, under ASan and UBSan.
//
//  Synthetic NAL units, built header-first, so every case states exactly what it feeds. Everything
//  goes through the path the app uses: Annex-B bytes → ManifoldSRTAccessUnitReaderSubmitPacket →
//  the HEVC builder → the reader's access unit. The random-access gate is the C state machine the
//  decoder calls. The push path, which only WHEP uses, is fed directly.
//

#include "SRTAccessUnitReader.h"
#include "HEVCAccessUnitBuilder.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0, checks = 0;
#define CHECK(cond, ...) do { checks++; if (!(cond)) { failures++; \
    fprintf(stderr, "FAIL %s:%d: ", __func__, __LINE__); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

// ── NAL construction ───────────────────────────────────────────────────────────────────────

typedef struct { uint8_t bytes[4096]; size_t size; } Buf;

static void put(Buf *b, const uint8_t *p, size_t n) { memcpy(b->bytes + b->size, p, n); b->size += n; }

/// Appends a 4-byte start code, then a NAL: the two-byte header for `type` at `layer`, temporal id 0,
/// then `payload`.
static void nal(Buf *b, uint8_t type, uint8_t layer, const uint8_t *payload, size_t n) {
    static const uint8_t sc[4] = { 0, 0, 0, 1 };
    put(b, sc, 4);
    const uint8_t header[2] = { (uint8_t)((type << 1) | (layer >> 5)), (uint8_t)(((layer & 0x1F) << 3) | 1) };
    put(b, header, 2);
    put(b, payload, n);
}

/// The same with a 3-byte start code.
static void nal3(Buf *b, uint8_t type, const uint8_t *payload, size_t n) {
    static const uint8_t sc[3] = { 0, 0, 1 };
    put(b, sc, 3);
    const uint8_t header[2] = { (uint8_t)(type << 1), 1 };
    put(b, header, 2);
    put(b, payload, n);
}

// A slice payload: first_slice_segment_in_pic_flag set, then filler bits. Contents beyond the flag
// do not matter to the builder.
static const uint8_t SLICE[]  = { 0xAF, 0x11, 0x22, 0x33 };
static const uint8_t SLICE2[] = { 0x2F, 0x44, 0x55 };                 // a second slice segment
static const uint8_t ESCAPED[] = { 0xAF, 0x00, 0x00, 0x03, 0x01, 0x7E }; // 00 00 03 inside
static const uint8_t VPS_A[] = { 0x0C, 0x01, 0xFF, 0xFF };
static const uint8_t SPS_A[] = { 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90 };
static const uint8_t SPS_B[] = { 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x91 };
static const uint8_t PPS_0[] = { 0xC1, 0x72, 0xB4 };                  // ue(0) = '1' → id 0
static const uint8_t PPS_0b[] = { 0xC1, 0x72, 0xB5 };                 // id 0, different bytes
static const uint8_t PPS_1[] = { 0x41, 0x72 };                        // ue '010' → id 1
static const uint8_t PPS_5[] = { 0x31, 0x72 };                        // ue '00110' → id 5
static const uint8_t PPS_64[] = { 0x01, 0x04, 0x80 };                 // ue '0000001000001' → 64: out of range
static const uint8_t SEI[]   = { 0x89, 0x04, 0x01, 0x02, 0x03, 0x04, 0x80 };

// ── The reader under test, and what it handed out ──────────────────────────────────────────

typedef struct {
    int count;
    ManifoldSRTAccessUnit last;
    uint8_t data[4096]; size_t dataSize;
    uint8_t ppsList[4096]; size_t ppsListSize;
    uint8_t sps[1024]; size_t spsSize;
} Sink;

static void handler(const ManifoldSRTAccessUnit *au, void *context) {
    Sink *sink = context;
    sink->count++;
    sink->last = *au;
    memcpy(sink->data, au->data, au->size); sink->dataSize = au->size;
    sink->ppsListSize = au->ppsListSize;
    if (au->ppsList) memcpy(sink->ppsList, au->ppsList, au->ppsListSize);
    sink->spsSize = au->spsSize;
    if (au->sps) memcpy(sink->sps, au->sps, au->spsSize);
}

static ManifoldSRTAccessUnitReader *make(Sink *sink) {
    memset(sink, 0, sizeof(*sink));
    ManifoldSRTAccessUnitReader *r = ManifoldSRTAccessUnitReaderCreate(ManifoldSRTVideoCodecHEVC);
    ManifoldSRTAccessUnitReaderSetHandler(r, handler, sink);
    return r;
}

static void submit(ManifoldSRTAccessUnitReader *r, const Buf *b, int64_t pts) {
    ManifoldSRTAccessUnitReaderSubmitPacket(r, b->bytes, b->size, pts, pts - 3600);
}

/// The n-th length-prefixed NAL of a run: its type and size, or -1.
static int nth(const uint8_t *run, size_t size, int n, size_t *outSize, const uint8_t **outNal) {
    size_t at = 0;
    for (int i = 0; at + 4 <= size; i++) {
        const size_t len = ((size_t)run[at] << 24) | ((size_t)run[at+1] << 16) | ((size_t)run[at+2] << 8) | run[at+3];
        if (at + 4 + len > size) return -1;
        if (i == n) { if (outSize) *outSize = len; if (outNal) *outNal = run + at + 4; return (run[at+4] >> 1) & 0x3F; }
        at += 4 + len;
    }
    return -1;
}

static int count(const uint8_t *run, size_t size) { int n = 0; while (nth(run, size, n, NULL, NULL) >= 0) n++; return n; }

// ── Cases ──────────────────────────────────────────────────────────────────────────────────

// ── HDR10 SEI (Stage 5, decision 6) ────────────────────────────────────────────────────────

// x265 4.2's own prefix SEI NALs from `hdr10=1` (master-display G(8500,39850)B(6550,2300)R(35400,14600)
// WP(15635,16450)L(10000000,1), max-cll 1000,400), NAL header stripped. The MDCV carries an emulation
// prevention byte inside min luminance (00 00 03 00 01 = 00 00 00 01).
static const uint8_t X265_CLL[]  = { 0x90, 0x04, 0x03, 0xe8, 0x01, 0x90, 0x80 };
static const uint8_t X265_MDCV[] = { 0x89, 0x18, 0x21, 0x34, 0x9b, 0xaa, 0x19, 0x96, 0x08, 0xfc, 0x8a, 0x48,
                                     0x39, 0x08, 0x3d, 0x13, 0x40, 0x42, 0x00, 0x98, 0x96, 0x80, 0x00, 0x00,
                                     0x03, 0x00, 0x01, 0x80 };

/// The 24 MDCV bytes for a P3-D65 display, 1000 / 0.0001 nits: G(13250,34500) B(7500,3000) R(34000,16000).
static const uint8_t P3_MDCV_PAYLOAD[24] = { 0x33, 0xC2, 0x86, 0xC4,  0x1D, 0x4C, 0x0B, 0xB8,  0x84, 0xD0, 0x3E, 0x80,
                                             0x3D, 0x13, 0x40, 0x42,  0x00, 0x98, 0x96, 0x80,  0x00, 0x00, 0x00, 0x01 };

/// Escapes an RBSP into NAL payload bytes (emulation prevention after two zero bytes).
static size_t escape(const uint8_t *in, size_t n, uint8_t *out) {
    size_t o = 0; int zeros = 0;
    for (size_t i = 0; i < n; i++) {
        if (zeros >= 2 && in[i] <= 3) { out[o++] = 0x03; zeros = 0; }
        out[o++] = in[i];
        zeros = in[i] == 0 ? zeros + 1 : 0;
    }
    return o;
}

/// An access unit: parameter sets, then whatever SEI the caller put in `sei`, then an IDR slice.
static void hdr10AU(ManifoldSRTAccessUnitReader *r, const Buf *sei, int64_t pts) {
    Buf b = { .size = 0 };
    nal(&b, 32, 0, VPS_A, sizeof VPS_A);
    nal(&b, 33, 0, SPS_A, sizeof SPS_A);
    nal(&b, 34, 0, PPS_0, sizeof PPS_0);
    if (sei) put(&b, sei->bytes, sei->size);
    nal(&b, 19, 0, SLICE, sizeof SLICE);
    submit(r, &b, pts);
}

static ManifoldHEVCAccessUnitBuilderStats hevcStats(ManifoldSRTAccessUnitReader *r) {
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldSRTAccessUnitReaderCopyHEVCBuilderStats(r, &st); return st;
}

/// x265's two real NALs: read in G, B, R order, raw units, through the emulation prevention; the NALs
/// themselves still reach the access unit byte-for-byte; the values persist into an AU without SEI.
static void testHDR10RealX265(void) {
    Sink s; ManifoldSRTAccessUnitReader *r = make(&s);
    Buf sei = { .size = 0 };
    nal(&sei, 39, 0, X265_CLL, sizeof X265_CLL);
    nal(&sei, 39, 0, X265_MDCV, sizeof X265_MDCV);
    hdr10AU(r, &sei, 90000);
    CHECK(s.count == 1 && s.last.hdr10SEI != NULL, "an AU with HDR10 SEI");
    // The pointer is only valid inside the callback; the harness reads the builder's copy through the
    // next AU instead (below) — and checks the values via a second callback-time snapshot here.
    const ManifoldHEVCAccessUnitBuilderStats st = hevcStats(r);
    CHECK(st.seiMDCV == 1 && st.seiCLL == 1 && st.seiMalformed == 0, "one MDCV, one CLL, none malformed");
    size_t n; const uint8_t *p;
    CHECK(nth(s.data, s.dataSize, 0, &n, &p) == 39 && n == 2 + sizeof X265_CLL && memcmp(p + 2, X265_CLL, sizeof X265_CLL) == 0,
          "the CLL SEI passed through unchanged");
    CHECK(nth(s.data, s.dataSize, 1, &n, &p) == 39 && n == 2 + sizeof X265_MDCV && memcmp(p + 2, X265_MDCV, sizeof X265_MDCV) == 0,
          "the MDCV SEI passed through unchanged, emulation prevention included");
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// Snapshot of the SEI the handler saw, copied INSIDE the callback (the pointer's lifetime).
typedef struct { Sink sink; bool have; ManifoldHEVCHDR10SEI hdr10; int seen; } HDRSink;
static void hdrHandler(const ManifoldSRTAccessUnit *au, void *context) {
    HDRSink *h = context;
    handler(au, &h->sink);
    h->seen++;
    h->have = au->hdr10SEI != NULL;
    if (au->hdr10SEI) h->hdr10 = *au->hdr10SEI;
}
static ManifoldSRTAccessUnitReader *makeHDR(HDRSink *h) {
    memset(h, 0, sizeof *h);
    ManifoldSRTAccessUnitReader *r = ManifoldSRTAccessUnitReaderCreate(ManifoldSRTVideoCodecHEVC);
    ManifoldSRTAccessUnitReaderSetHandler(r, hdrHandler, h);
    return r;
}

static void testHDR10Values(void) {
    HDRSink h; ManifoldSRTAccessUnitReader *r = makeHDR(&h);
    Buf sei = { .size = 0 };
    nal(&sei, 39, 0, X265_CLL, sizeof X265_CLL);
    nal(&sei, 39, 0, X265_MDCV, sizeof X265_MDCV);
    hdr10AU(r, &sei, 90000);
    const ManifoldHEVCHDR10SEI *v = &h.hdr10;
    CHECK(h.have && v->hasMDCV && v->hasCLL, "both read");
    CHECK(v->displayPrimariesX[0] == 8500 && v->displayPrimariesY[0] == 39850, "c=0 is GREEN, kept raw (%u, %u)",
          v->displayPrimariesX[0], v->displayPrimariesY[0]);
    CHECK(v->displayPrimariesX[1] == 6550 && v->displayPrimariesY[1] == 2300, "c=1 is BLUE");
    CHECK(v->displayPrimariesX[2] == 35400 && v->displayPrimariesY[2] == 14600, "c=2 is RED");
    CHECK(v->whitePointX == 15635 && v->whitePointY == 16450, "white point");
    CHECK(v->maxDisplayMasteringLuminance == 10000000, "max luminance 1000 nits in 0.0001 units");
    CHECK(v->minDisplayMasteringLuminance == 1, "min luminance through the emulation prevention byte (%u)",
          v->minDisplayMasteringLuminance);
    CHECK(v->maxContentLightLevel == 1000 && v->maxPicAverageLightLevel == 400, "MaxCLL / MaxFALL");
    // An AU with no SEI still reports the stream's latest.
    hdr10AU(r, NULL, 93754);
    CHECK(h.seen == 2 && h.have && h.hdr10.maxContentLightLevel == 1000, "latest values persist");
    // Both messages in ONE NAL, a different display: replaces the values.
    uint8_t rbsp[64]; size_t k = 0;
    rbsp[k++] = 137; rbsp[k++] = 24; memcpy(rbsp + k, P3_MDCV_PAYLOAD, 24); k += 24;
    rbsp[k++] = 144; rbsp[k++] = 4; rbsp[k++] = 0x03; rbsp[k++] = 0x20; rbsp[k++] = 0x00; rbsp[k++] = 0xC8;  // 800, 200
    rbsp[k++] = 0x80;
    uint8_t esc[96]; const size_t e = escape(rbsp, k, esc);
    Buf one = { .size = 0 }; nal(&one, 39, 0, esc, e);
    hdr10AU(r, &one, 97508);
    CHECK(h.hdr10.displayPrimariesX[0] == 13250 && h.hdr10.displayPrimariesX[2] == 34000, "P3 from one NAL");
    CHECK(h.hdr10.maxContentLightLevel == 800 && h.hdr10.maxPicAverageLightLevel == 200, "CLL from the same NAL");
    CHECK(h.hdr10.minDisplayMasteringLuminance == 1, "min luminance escaped by the harness, read back");
    const ManifoldHEVCAccessUnitBuilderStats st = hevcStats(r);
    CHECK(st.seiMDCV == 2 && st.seiCLL == 2 && st.seiMalformed == 0, "counts (%llu %llu %llu)",
          (unsigned long long)st.seiMDCV, (unsigned long long)st.seiCLL, (unsigned long long)st.seiMalformed);
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// One malformed SEI NAL payload (header excluded): never a crash, never a value, counted; the NAL
/// still reaches the access unit unchanged.
static void malformedCase(const char *what, uint8_t type, const uint8_t *payload, size_t n,
                          bool expectMalformed) {
    HDRSink h; ManifoldSRTAccessUnitReader *r = makeHDR(&h);
    Buf sei = { .size = 0 }; nal(&sei, type, 0, payload, n);
    hdr10AU(r, &sei, 90000);
    const ManifoldHEVCAccessUnitBuilderStats st = hevcStats(r);
    CHECK(h.seen == 1, "%s: the access unit still emitted", what);
    CHECK(!h.have, "%s: no HDR10 values", what);
    CHECK(st.seiMalformed == (expectMalformed ? 1u : 0u), "%s: malformed count %llu", what,
          (unsigned long long)st.seiMalformed);
    size_t len; const uint8_t *p;
    CHECK(nth(h.sink.data, h.sink.dataSize, 0, &len, &p) == type && len == 2 + n && memcmp(p + 2, payload, n) == 0,
          "%s: the NAL passed through unchanged", what);
    ManifoldSRTAccessUnitReaderDestroy(r);
}

static void testHDR10Malformed(void) {
    malformedCase("MDCV of 4 bytes", 39, SEI, sizeof SEI, true);            // the builder test's own SEI: 137, size 4
    uint8_t tooLong[2 + 30 + 1] = { 137, 30 }; tooLong[32] = 0x80;
    malformedCase("MDCV of 30 bytes", 39, tooLong, sizeof tooLong, true);
    const uint8_t pastEnd[] = { 137, 24, 0x21, 0x34, 0x9b, 0xaa, 0x19, 0x96, 0x08, 0xfc, 0x8a, 0x48 };
    malformedCase("MDCV truncated mid-payload", 39, pastEnd, sizeof pastEnd, true);
    const uint8_t cllShort[] = { 144, 4, 0x03, 0xe8 };
    malformedCase("CLL truncated", 39, cllShort, sizeof cllShort, true);
    const uint8_t cllWrong[] = { 144, 2, 0x03, 0xe8, 0x80 };
    malformedCase("CLL of 2 bytes", 39, cllWrong, sizeof cllWrong, true);
    const uint8_t typeRun[] = { 0xFF, 0xFF, 0xFF };
    malformedCase("payload type running off the end", 39, typeRun, sizeof typeRun, true);
    const uint8_t sizeRun[] = { 137, 0xFF, 0xFF };
    malformedCase("payload size running off the end", 39, sizeRun, sizeof sizeRun, true);
    const uint8_t typeOnly[] = { 137 };
    malformedCase("a 1-byte SEI: type, no size", 39, typeOnly, sizeof typeOnly, true);
    const uint8_t otherPastEnd[] = { 5, 200, 0x11, 0x22 };
    malformedCase("another payload past the end", 39, otherPastEnd, sizeof otherPastEnd, true);
    const uint8_t trailingOnly[] = { 0x80 };
    malformedCase("rbsp trailing bits only", 39, trailingOnly, sizeof trailingOnly, false);
    malformedCase("137 in a SUFFIX SEI is not read", 40, X265_MDCV, sizeof X265_MDCV, false);

    // A good MDCV, then a malformed one: the good values stand, nothing half-written.
    HDRSink h; ManifoldSRTAccessUnitReader *r = makeHDR(&h);
    Buf a = { .size = 0 }; nal(&a, 39, 0, X265_MDCV, sizeof X265_MDCV);
    hdr10AU(r, &a, 90000);
    Buf bad = { .size = 0 }; nal(&bad, 39, 0, pastEnd, sizeof pastEnd);
    hdr10AU(r, &bad, 93754);
    CHECK(h.have && h.hdr10.displayPrimariesX[2] == 35400 && h.hdr10.maxDisplayMasteringLuminance == 10000000,
          "a malformed MDCV after a good one leaves the good values");
    CHECK(hevcStats(r).seiMalformed == 1 && hevcStats(r).seiMDCV == 1, "one good, one malformed");
    // Another payload (5, user data) skipped, then a CLL in the same NAL.
    uint8_t rbsp[] = { 5, 3, 0xAA, 0xBB, 0xCC, 144, 4, 0x03, 0xE8, 0x01, 0x90, 0x80 };
    Buf mixed = { .size = 0 }; nal(&mixed, 39, 0, rbsp, sizeof rbsp);
    hdr10AU(r, &mixed, 97508);
    CHECK(h.hdr10.hasCLL && h.hdr10.maxContentLightLevel == 1000 && h.hdr10.maxPicAverageLightLevel == 400,
          "user data skipped, CLL read after it");
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// NAL splitting: 3- and 4-byte start codes mixed, AUD dropped, both SEI kept, parameter sets out of
/// band, lengths exact, emulation prevention untouched.
static void testSplitting(void) {
    Sink s; ManifoldSRTAccessUnitReader *r = make(&s);
    Buf b = {0};
    const uint8_t aud[] = { 0x50 };
    nal(&b, 35, 0, aud, 1);                    // AUD
    nal(&b, 32, 0, VPS_A, sizeof VPS_A);
    nal3(&b, 33, SPS_A, sizeof SPS_A);
    nal(&b, 34, 0, PPS_0, sizeof PPS_0);
    nal3(&b, 39, SEI, sizeof SEI);             // prefix SEI
    nal(&b, 19, 0, ESCAPED, sizeof ESCAPED);   // IDR_W_RADL, first segment, escaped payload
    nal3(&b, 19, SLICE2, sizeof SLICE2);       // second segment
    nal(&b, 40, 0, SEI, sizeof SEI);           // suffix SEI
    const uint8_t pad[2] = { 0, 0 }; put(&b, pad, 2);   // trailing zero padding
    submit(r, &b, 90000);

    CHECK(s.count == 1, "one access unit, got %d", s.count);
    CHECK(s.last.codec == ManifoldSRTVideoCodecHEVC, "codec");
    CHECK(count(s.data, s.dataSize) == 4, "4 NALs in the AU (SEI, slice, slice, SEI), got %d", count(s.data, s.dataSize));
    size_t n; const uint8_t *p;
    CHECK(nth(s.data, s.dataSize, 0, &n, NULL) == 39 && n == 2 + sizeof SEI, "prefix SEI first, length %zu", n);
    CHECK(nth(s.data, s.dataSize, 1, &n, &p) == 19 && n == 2 + sizeof ESCAPED, "IDR slice, length %zu", n);
    CHECK(memcmp(p + 2, ESCAPED, sizeof ESCAPED) == 0, "emulation prevention left in");
    CHECK(nth(s.data, s.dataSize, 2, &n, NULL) == 19 && n == 2 + sizeof SLICE2, "second segment");
    CHECK(nth(s.data, s.dataSize, 3, &n, NULL) == 40, "suffix SEI last");
    CHECK(s.last.keyframe && s.last.randomAccessType == 19, "IDR is random access (type %d)", s.last.randomAccessType);
    CHECK(!s.last.rasl, "not RASL");
    CHECK(s.last.vpsSize == 2 + sizeof VPS_A && s.last.spsSize == 2 + sizeof SPS_A, "VPS and SPS out of band");
    CHECK(s.last.ppsCount == 1 && s.last.ppsListSize == 4 + 2 + sizeof PPS_0, "one PPS, packed");
    CHECK(s.last.pps == NULL && s.last.ppsSize == 0, "H.264's pps field unused on HEVC");
    CHECK(s.last.parameterSetsChanged, "first parameter sets are a change");
    CHECK(s.last.pts == 90000 && s.last.dts == 90000 - 3600, "timestamps through");
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldSRTAccessUnitReaderCopyHEVCBuilderStats(r, &st);
    CHECK(st.nalAUD == 1 && st.nalVPS == 1 && st.nalSPS == 1 && st.nalPPS == 1 && st.nalSEI == 2 && st.nalIDR == 2,
          "NAL counts AUD %llu VPS %llu SPS %llu PPS %llu SEI %llu IDR %llu",
          st.nalAUD, st.nalVPS, st.nalSPS, st.nalPPS, st.nalSEI, st.nalIDR);
    ManifoldH264AccessUnitBuilderStats h264; ManifoldSRTAccessUnitReaderCopyBuilderStats(r, &h264);
    CHECK(h264.accessUnits == 0 && h264.nalSPS == 0, "no H.264 builder on an HEVC reader");
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// The two-byte header: a TRAIL_R (type 1) is 0x02 0x01, which H.264's one-byte read would call type
/// 2. And every random-access type is a keyframe; nothing else is.
static void testTwoByteHeader(void) {
    Sink s; ManifoldSRTAccessUnitReader *r = make(&s);
    for (int type = 0; type <= 31; type++) {
        Buf b = {0};
        nal(&b, (uint8_t)type, 0, SLICE, sizeof SLICE);
        submit(r, &b, 1000 * type);
        const bool irap = type >= 16 && type <= 23;
        CHECK(s.last.keyframe == irap, "type %d keyframe %d", type, s.last.keyframe);
        CHECK(s.last.randomAccessType == (irap ? type : 0), "type %d randomAccessType %d", type, s.last.randomAccessType);
        CHECK(s.last.rasl == (type == 8 || type == 9), "type %d rasl %d", type, s.last.rasl);
    }
    CHECK(s.count == 32, "32 access units, got %d", s.count);
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldSRTAccessUnitReaderCopyHEVCBuilderStats(r, &st);
    CHECK(st.nalBLA == 3 && st.nalIDR == 2 && st.nalCRA == 1 && st.nalReservedIRAP == 2 && st.nalRASL == 2 &&
          st.nalRADL == 2 && st.nalTrailing == 20, "VCL classes BLA %llu IDR %llu CRA %llu rsv %llu RASL %llu RADL %llu trail %llu",
          st.nalBLA, st.nalIDR, st.nalCRA, st.nalReservedIRAP, st.nalRASL, st.nalRADL, st.nalTrailing);
    CHECK(st.randomAccessUnits == 8 && st.raslAccessUnits == 2, "AU classes");
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// Parameter sets: repeats are not a change; a changed PPS is; two ids are both held in id order; a
/// new SPS clears the PPS table; an out-of-range id is ignored, counted.
static void testParameterSets(void) {
    Sink s; ManifoldSRTAccessUnitReader *r = make(&s);
    Buf b = {0};
    nal(&b, 32, 0, VPS_A, sizeof VPS_A); nal(&b, 33, 0, SPS_A, sizeof SPS_A); nal(&b, 34, 0, PPS_0, sizeof PPS_0);
    nal(&b, 21, 0, SLICE, sizeof SLICE);
    submit(r, &b, 0);
    CHECK(s.last.parameterSetsChanged, "first: changed");

    submit(r, &b, 3600);                       // the same parameter sets again (every IRAP)
    CHECK(!s.last.parameterSetsChanged, "repeat: not a change");

    Buf c = {0};
    nal(&c, 34, 0, PPS_0b, sizeof PPS_0b); nal(&c, 1, 0, SLICE, sizeof SLICE);
    submit(r, &c, 7200);
    CHECK(s.last.parameterSetsChanged, "changed PPS bytes: a change");
    CHECK(s.last.ppsCount == 1, "still one id");

    Buf d = {0};
    nal(&d, 34, 0, PPS_5, sizeof PPS_5); nal(&d, 34, 0, PPS_1, sizeof PPS_1); nal(&d, 1, 0, SLICE, sizeof SLICE);
    submit(r, &d, 10800);
    CHECK(s.last.parameterSetsChanged && s.last.ppsCount == 3, "ids 0, 1, 5 held: %u", s.last.ppsCount);
    // In id order: 0 (PPS_0b), 1, 5.
    size_t n; const uint8_t *p;
    nth(s.ppsList, s.ppsListSize, 0, &n, &p); CHECK(n == 2 + sizeof PPS_0b && memcmp(p + 2, PPS_0b, sizeof PPS_0b) == 0, "id 0 first");
    nth(s.ppsList, s.ppsListSize, 1, &n, &p); CHECK(n == 2 + sizeof PPS_1 && memcmp(p + 2, PPS_1, sizeof PPS_1) == 0, "id 1 second");
    nth(s.ppsList, s.ppsListSize, 2, &n, &p); CHECK(n == 2 + sizeof PPS_5 && memcmp(p + 2, PPS_5, sizeof PPS_5) == 0, "id 5 third");

    Buf e = {0};
    nal(&e, 34, 0, PPS_64, sizeof PPS_64); nal(&e, 1, 0, SLICE, sizeof SLICE);
    submit(r, &e, 14400);
    CHECK(!s.last.parameterSetsChanged && s.last.ppsCount == 3, "id 64 ignored");

    // A new SPS: the old PPS go; the encoder's re-sent one comes straight after.
    Buf f = {0};
    nal(&f, 33, 0, SPS_B, sizeof SPS_B); nal(&f, 34, 0, PPS_0, sizeof PPS_0); nal(&f, 21, 0, SLICE, sizeof SLICE);
    submit(r, &f, 18000);
    CHECK(s.last.parameterSetsChanged && s.last.ppsCount == 1, "new SPS clears the PPS table: %u", s.last.ppsCount);
    CHECK(s.spsSize == 2 + sizeof SPS_B && memcmp(s.sps + 2, SPS_B, sizeof SPS_B) == 0, "new SPS held");

    ManifoldHEVCAccessUnitBuilderStats st; ManifoldSRTAccessUnitReaderCopyHEVCBuilderStats(r, &st);
    CHECK(st.ppsIdUnreadable == 1 && st.ppsIdsMax == 3 && st.ppsIdsHeld == 1 && st.spsChanges == 1,
          "unreadable %llu max %u held %u spsChanges %llu", st.ppsIdUnreadable, st.ppsIdsMax, st.ppsIdsHeld, st.spsChanges);

    // A packet of parameter sets alone is no access unit, and the change rides on the next one.
    Buf g = {0};
    nal(&g, 34, 0, PPS_0b, sizeof PPS_0b);
    const int before = s.count;
    submit(r, &g, 21600);
    CHECK(s.count == before, "parameter sets alone: nothing emitted");
    Buf h = {0}; nal(&h, 1, 0, SLICE, sizeof SLICE);
    submit(r, &h, 25200);
    CHECK(s.last.parameterSetsChanged, "the change survives to the next access unit");
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// Decision 8: nuh_layer_id > 0 is dropped — a layer-1 SPS does not replace the base one, a layer-1
/// slice is not in the access unit, and a layer-1 IRAP does not make a keyframe.
static void testBaseLayerOnly(void) {
    Sink s; ManifoldSRTAccessUnitReader *r = make(&s);
    Buf b = {0};
    nal(&b, 32, 0, VPS_A, sizeof VPS_A); nal(&b, 33, 0, SPS_A, sizeof SPS_A); nal(&b, 34, 0, PPS_0, sizeof PPS_0);
    nal(&b, 33, 1, SPS_B, sizeof SPS_B);       // layer 1 SPS
    nal(&b, 34, 1, PPS_1, sizeof PPS_1);       // layer 1 PPS
    nal(&b, 1, 0, SLICE, sizeof SLICE);        // base-layer trailing picture
    nal(&b, 21, 1, SLICE, sizeof SLICE);       // layer-1 CRA
    nal(&b, 1, 63, SLICE, sizeof SLICE);       // the largest layer id
    submit(r, &b, 0);
    CHECK(s.count == 1, "one AU");
    CHECK(count(s.data, s.dataSize) == 1, "only the base slice, got %d NALs", count(s.data, s.dataSize));
    CHECK(!s.last.keyframe, "a layer-1 CRA is not a keyframe");
    CHECK(s.spsSize == 2 + sizeof SPS_A && memcmp(s.sps + 2, SPS_A, sizeof SPS_A) == 0, "base SPS kept");
    CHECK(s.last.ppsCount == 1, "layer-1 PPS not held");
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldSRTAccessUnitReaderCopyHEVCBuilderStats(r, &st);
    CHECK(st.nalHigherLayer == 4, "4 higher-layer NALs dropped, got %llu", st.nalHigherLayer);

    // A packet of only higher-layer NALs is no access unit.
    Buf c = {0}; nal(&c, 1, 1, SLICE, sizeof SLICE);
    submit(r, &c, 3600);
    CHECK(s.count == 1, "layer-1-only packet: nothing emitted");
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// Malformed and dropped NALs, and SEI-only packets.
static void testMalformedAndDropped(void) {
    Sink s; ManifoldSRTAccessUnitReader *r = make(&s);
    ManifoldHEVCAccessUnitBuilder *direct = ManifoldHEVCAccessUnitBuilderCreate();
    const uint8_t one[1] = { 0x02 };
    ManifoldHEVCAccessUnitBuilderAppendNAL(direct, one, 1, 0);                     // 1-byte header
    const uint8_t forbidden[4] = { 0x82, 0x01, 0xAF, 0x00 };
    ManifoldHEVCAccessUnitBuilderAppendNAL(direct, forbidden, 4, 0);               // forbidden_zero_bit
    ManifoldHEVCAccessUnitBuilderAppendNAL(direct, one, 0, 0);                     // empty
    ManifoldHEVCAccessUnitContents contents;
    CHECK(!ManifoldHEVCAccessUnitBuilderCopyAccessUnitContents(direct, &contents), "malformed opens no AU");
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldHEVCAccessUnitBuilderCopyStats(direct, &st);
    CHECK(st.nalMalformed == 2 && st.nalEmpty == 1, "malformed %llu empty %llu", st.nalMalformed, st.nalEmpty);
    ManifoldHEVCAccessUnitBuilderDestroy(direct);

    Buf b = {0};
    nal(&b, 39, 0, SEI, sizeof SEI);
    submit(r, &b, 0);
    CHECK(s.count == 0, "SEI alone is no access unit");
    Buf c = {0};
    nal(&c, 38, 0, SLICE, sizeof SLICE);   // filler
    nal(&c, 41, 0, SLICE, sizeof SLICE);   // reserved
    nal(&c, 62, 0, SLICE, sizeof SLICE);   // unspecified
    nal(&c, 1, 0, SLICE, sizeof SLICE);
    nal(&c, 36, 0, SLICE, sizeof SLICE);   // EOS — kept
    submit(r, &c, 3600);
    CHECK(s.count == 1 && count(s.data, s.dataSize) == 2, "slice and EOS only, got %d", count(s.data, s.dataSize));
    ManifoldHEVCAccessUnitBuilderStats rs; ManifoldSRTAccessUnitReaderCopyHEVCBuilderStats(r, &rs);
    CHECK(rs.nalDroppedReserved == 2, "reserved/unspecified dropped %llu", rs.nalDroppedReserved);
    ManifoldSRTAccessUnitReaderDestroy(r);
}

/// The 8 MB cap: an oversize AU is discarded and counted, and the next one is fine.
static void testOversize(void) {
    ManifoldHEVCAccessUnitBuilder *ab = ManifoldHEVCAccessUnitBuilderCreate();
    const size_t big = 3u * 1024u * 1024u;
    uint8_t *slice = calloc(1, big);
    slice[0] = 0x02; slice[1] = 0x01; slice[2] = 0xAF;
    for (int i = 0; i < 3; i++) ManifoldHEVCAccessUnitBuilderAppendNAL(ab, slice, big, 0);   // 9 MB
    ManifoldHEVCAccessUnitContents c;
    CHECK(!ManifoldHEVCAccessUnitBuilderCopyAccessUnitContents(ab, &c), "oversize: no contents");
    ManifoldHEVCAccessUnitBuilderFlush(ab);
    ManifoldHEVCAccessUnitBuilderAppendNAL(ab, slice, 64, 0);
    CHECK(ManifoldHEVCAccessUnitBuilderCopyAccessUnitContents(ab, &c) && c.size == 68, "next AU fine");
    ManifoldHEVCAccessUnitBuilderFlush(ab);
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldHEVCAccessUnitBuilderCopyStats(ab, &st);
    CHECK(st.accessUnitsOversize == 1 && st.accessUnits == 1, "oversize %llu, emitted %llu", st.accessUnitsOversize, st.accessUnits);
    free(slice);
    ManifoldHEVCAccessUnitBuilderDestroy(ab);
}

// ── The random-access gate (decision 5) ────────────────────────────────────────────────────

typedef struct { uint8_t type; bool rasl; ManifoldHEVCGateVerdict expect; } Step;

static void run(const char *name, const Step *steps, size_t n) {
    ManifoldHEVCRandomAccessGate g = {0};
    for (size_t i = 0; i < n; i++) {
        if (steps[i].type == 255) { ManifoldHEVCRandomAccessGateClose(&g); continue; }   // loss
        const ManifoldHEVCGateVerdict v = ManifoldHEVCRandomAccessGateAdmit(&g, steps[i].type, steps[i].rasl);
        CHECK(v == steps[i].expect, "%s step %zu (type %u rasl %d): verdict %d, expected %d",
              name, i, steps[i].type, steps[i].rasl, v, steps[i].expect);
    }
}
#define RUN(name, ...) do { const Step s[] = { __VA_ARGS__ }; run(name, s, sizeof s / sizeof s[0]); } while (0)
#define D ManifoldHEVCGateDecode
#define W ManifoldHEVCGateDropAwaitingRandomAccess
#define R ManifoldHEVCGateDropRASL
#define LOSS { 255, false, D }

static void testGate(void) {
    // x265's shape joined mid-GOP: trailing pictures, then a CRA and its 4 RASL, then trailing; the
    // next CRA's RASL are decodable because decoding did not start there.
    RUN("join at CRA",
        { 1, false, W }, { 0, false, W }, { 1, false, W },
        { 21, false, D }, { 8, true, R }, { 8, true, R }, { 9, true, R }, { 8, true, R },
        { 1, false, D }, { 0, false, D },
        { 21, false, D }, { 8, true, D }, { 9, true, D }, { 1, false, D });
    // Starting on an IDR: no RASL can follow it; a later CRA's RASL decode.
    RUN("start at IDR", { 19, false, D }, { 1, false, D }, { 21, false, D }, { 8, true, D }, { 20, false, D });
    // RADL pictures are decodable from their IRAP, always.
    RUN("RADL kept", { 21, false, D }, { 7, false, D }, { 6, false, D }, { 8, true, R }, { 1, false, D });
    // A BLA's RASL are dropped even with the gate open.
    RUN("BLA", { 19, false, D }, { 1, false, D }, { 16, false, D }, { 8, true, R }, { 1, false, D },
        { 17, false, D }, { 9, true, R }, { 18, false, D }, { 1, false, D });
    // The next random-access picture ends the skipping, whatever it is.
    RUN("skip ends", { 21, false, D }, { 8, true, R }, { 19, false, D }, { 8, true, D });
    // Loss re-closes the gate; the rule starts over (the same rule after loss).
    RUN("after loss", { 19, false, D }, { 1, false, D }, LOSS, { 1, false, W }, { 8, true, W },
        { 21, false, D }, { 8, true, R }, { 1, false, D });
    // Reserved IRAP types read as a CRA.
    RUN("reserved IRAP", { 22, false, D }, { 8, true, R }, { 23, false, D }, { 8, true, D });
    // Closed: a RASL before any random access is "awaiting", not "RASL".
    RUN("closed RASL", { 8, true, W }, { 9, true, W });

    CHECK(strcmp(ManifoldHEVCRandomAccessName(21), "CRA") == 0 && strcmp(ManifoldHEVCRandomAccessName(19), "IDR") == 0 &&
          strcmp(ManifoldHEVCRandomAccessName(17), "BLA") == 0 && strcmp(ManifoldHEVCRandomAccessName(0), "none") == 0,
          "names");
}

// ── The push path, the skip rule and the census (HEVC_WHEP_PLAN.md §4, Stage 2) ────────────

typedef struct {
    int count; uint32_t ts; bool keyframe, rasl, changed; uint8_t irap, dataFirst; size_t size, vps, sps, ppsList; unsigned pps;
    ManifoldHEVCRandomAccessGate gate; int decoded, raslDropped, waiting;
} Pushed;

static void onPush(const ManifoldHEVCAccessUnit *au, void *context) {
    Pushed *p = context;
    p->count++; p->ts = au->rtpTimestamp; p->keyframe = au->keyframe;
    p->rasl = au->contents.rasl; p->changed = au->contents.parameterSetsChanged; p->irap = au->contents.randomAccessType;
    p->size = au->contents.size; p->dataFirst = au->contents.data[4];
    p->vps = au->contents.vpsSize; p->sps = au->contents.spsSize; p->pps = au->contents.ppsCount; p->ppsList = au->contents.ppsListSize;
    switch (ManifoldHEVCRandomAccessGateAdmit(&p->gate, au->contents.randomAccessType, au->contents.rasl)) {
        case ManifoldHEVCGateDecode:   p->decoded++; break;
        case ManifoldHEVCGateDropRASL: p->raslDropped++; break;
        default:                       p->waiting++; break;
    }
}

static ManifoldHEVCAccessUnitBuilder *makePush(Pushed *p) {
    memset(p, 0, sizeof *p);
    ManifoldHEVCAccessUnitBuilder *ab = ManifoldHEVCAccessUnitBuilderCreate();
    ManifoldHEVCAccessUnitBuilderSetHandler(ab, onPush, p);
    return ab;
}

static void add(ManifoldHEVCAccessUnitBuilder *ab, uint8_t type, const uint8_t *payload, size_t n, uint32_t ts) {
    uint8_t *exact = malloc(n + 2);                                  // an overread is an ASan failure
    exact[0] = (uint8_t)(type << 1); exact[1] = 1; memcpy(exact + 2, payload, n);
    ManifoldHEVCAccessUnitBuilderAppendNAL(ab, exact, n + 2, ts);
    free(exact);
}
static void slice(ManifoldHEVCAccessUnitBuilder *ab, uint8_t type, uint32_t ts) { add(ab, type, SLICE, sizeof SLICE, ts); }
static ManifoldHEVCAccessUnitBuilderStats pushStats(const ManifoldHEVCAccessUnitBuilder *ab) {
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldHEVCAccessUnitBuilderCopyStats(ab, &st); return st;
}

static void testPush(void) {
    Pushed p; ManifoldHEVCAccessUnitBuilder *ab = makePush(&p);
    // VPS, SPS, every PPS, the random-access type; the timestamp is the opening NAL unit's.
    add(ab, 32, VPS_A, sizeof VPS_A, 1); add(ab, 33, SPS_A, sizeof SPS_A, 2);
    add(ab, 34, PPS_0, sizeof PPS_0, 3); add(ab, 34, PPS_5, sizeof PPS_5, 4);
    ManifoldHEVCAccessUnitBuilderFlush(ab);
    CHECK(p.count == 0, "parameter sets alone are no access unit");
    slice(ab, 21, 9000); slice(ab, 21, 9999);
    CHECK(p.count == 0, "nothing before the boundary");
    ManifoldHEVCAccessUnitBuilderFlush(ab);
    CHECK(p.count == 1 && p.ts == 9000 && p.irap == 21 && p.keyframe && !p.rasl && p.changed, "a CRA is a keyframe");
    CHECK(p.vps == sizeof VPS_A + 2 && p.sps == sizeof SPS_A + 2 && p.pps == 2 &&
          p.ppsList == 8 + 4 + sizeof PPS_0 + sizeof PPS_5, "VPS, SPS and both PPS");
    CHECK(p.size == 2 * (4 + 2 + sizeof SLICE), "both slices, no parameter sets");
    ManifoldHEVCAccessUnitBuilderFlush(ab);
    CHECK(p.count == 1, "closing twice emits once");
    slice(ab, 8, 12000); ManifoldHEVCAccessUnitBuilderFlush(ab);
    CHECK(p.count == 2 && p.rasl && !p.keyframe && !p.changed, "a RASL picture; the change was delivered");
    add(ab, 39, SEI, sizeof SEI, 15000); ManifoldHEVCAccessUnitBuilderFlush(ab);
    CHECK(p.count == 2, "SEI alone is not pushed");
    for (uint8_t type = 0; type <= 31; type++) {                     // the keyframe stamp is any IRAP
        slice(ab, type, type); ManifoldHEVCAccessUnitBuilderFlush(ab);
        CHECK(p.keyframe == (type >= 16 && type <= 23) && p.ts == type, "keyframe stamp, type %u", type);
    }
    ManifoldHEVCAccessUnitBuilderDestroy(ab);
}

static void testSkipDamaged(void) {
    const ManifoldH264AccessUnitDamage where[] = { ManifoldH264AccessUnitDamageInterior, ManifoldH264AccessUnitDamageHead,
                                                   ManifoldH264AccessUnitDamageTail };
    for (int w = 0; w < 3; w++) for (int before = 0; before <= 1; before++) {
        Pushed p; ManifoldHEVCAccessUnitBuilder *ab = makePush(&p);
        slice(ab, 1, 1); ManifoldHEVCAccessUnitBuilderFlush(ab);
        // Marked before the access unit opens, or once it has. The second reason is ignored. It also holds a
        // new SPS and PPS, which must still be announced with the next access unit that gets through.
        if (before) ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ab, where[w]);
        add(ab, 33, SPS_B, sizeof SPS_B, 2); add(ab, 34, PPS_1, sizeof PPS_1, 2);
        slice(ab, 19, 2);
        if (!before) ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ab, where[w]);
        ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ab, where[(w + 1) % 3]);
        ManifoldHEVCAccessUnitContents c;
        CHECK(!ManifoldHEVCAccessUnitBuilderCopyAccessUnitContents(ab, &c), "the accessor path skips it too");
        ManifoldHEVCAccessUnitBuilderFlush(ab);
        CHECK(p.count == 1, "skipped");
        slice(ab, 1, 3); ManifoldHEVCAccessUnitBuilderFlush(ab);
        CHECK(p.count == 2 && p.ts == 3 && p.changed && p.pps == 1, "the next one is not, and carries the change");
        const ManifoldHEVCAccessUnitBuilderStats st = pushStats(ab);
        CHECK(st.accessUnits == 2 && st.accessUnitsIncomplete == 1 && st.randomAccessUnitsIncomplete == 1 &&
              st.randomAccessUnits == 0 && st.accessUnitsIncompleteReference == 1, "counted once, as a keyframe");
        CHECK(st.accessUnitsIncompleteInterior == (w == 0) && st.accessUnitsIncompleteHead == (w == 1) &&
              st.accessUnitsIncompleteTail == (w == 2), "under the first reason");
        ManifoldHEVCAccessUnitBuilderDestroy(ab);
    }
    Pushed p; ManifoldHEVCAccessUnitBuilder *ab = makePush(&p);
    // Damage in packets that open nothing is forgotten at the boundary.
    ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ab, ManifoldH264AccessUnitDamageHead);
    add(ab, 34, PPS_0, sizeof PPS_0, 1); ManifoldHEVCAccessUnitBuilderFlush(ab);
    slice(ab, 1, 2); ManifoldHEVCAccessUnitBuilderFlush(ab);
    CHECK(p.count == 1 && pushStats(ab).accessUnitsIncomplete == 0, "not inherited");
    // Every slice lost, the SEI kept: skipped, and what it was is unknown.
    add(ab, 39, SEI, sizeof SEI, 3); ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ab, ManifoldH264AccessUnitDamageTail);
    ManifoldHEVCAccessUnitBuilderFlush(ab);
    CHECK(p.count == 1 && pushStats(ab).accessUnitsIncompleteRefUnknown == 1, "no slice to ask");
    ManifoldHEVCAccessUnitBuilderDestroy(ab);
}

/// Joined at a CRA, through the push path into the gate the decoder uses. `lose` skips that access unit.
static void testPushIntoGate(void) {
    static const uint8_t gop[] = { 1, 21, 8, 9, 1, 21, 8, 9, 1 };    // joined mid-GOP; CRA, 2 RASL, trailing; again
    static const struct { int lose, decoded, rasl, waiting; } cases[] = {
        { -1, 6, 2, 1 },    // the first CRA's RASL are dropped, the second's decode
        {  1, 2, 2, 4 },    // the first CRA is lost: wait for the second, whose RASL are then the undecodable ones
        {  2, 6, 1, 1 },    // a lost RASL costs itself
        {  5, 3, 4, 1 },    // the second is lost: the gate stays open (§13), and that CRA's RASL are still dropped
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        Pushed p; ManifoldHEVCAccessUnitBuilder *ab = makePush(&p);
        for (int k = 0; k < (int)sizeof gop; k++) {
            slice(ab, gop[k], (uint32_t)k);
            if (k == cases[i].lose) ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ab, ManifoldH264AccessUnitDamageInterior);
            ManifoldHEVCAccessUnitBuilderFlush(ab);
        }
        CHECK(p.decoded == cases[i].decoded && p.raslDropped == cases[i].rasl && p.waiting == cases[i].waiting,
              "losing %d: decoded %d, RASL dropped %d, waiting %d", cases[i].lose, p.decoded, p.raslDropped, p.waiting);
        ManifoldHEVCAccessUnitBuilderDestroy(ab);
    }
}

/// Every VCL type, then a hierarchical-B GOP with one picture of each kind skipped.
static void testReferenceCensus(void) {
    for (uint8_t type = 0; type <= 31; type++) {
        Pushed p; ManifoldHEVCAccessUnitBuilder *ab = makePush(&p);
        slice(ab, type, 0); ManifoldHEVCAccessUnitBuilderFlush(ab);
        const bool disposable = type <= 14 && type % 2 == 0;
        const ManifoldHEVCAccessUnitBuilderStats st = pushStats(ab);
        CHECK(st.accessUnitsDisposable == disposable && st.accessUnitsReference == !disposable, "type %u", type);
        ManifoldHEVCAccessUnitBuilderDestroy(ab);
    }
    static const uint8_t gop[] = { 19, 1, 1, 0, 0, 1, 1, 0, 0, 21, 9, 8, 8 };
    Pushed p; ManifoldHEVCAccessUnitBuilder *ab = makePush(&p);
    for (int k = 0; k < (int)sizeof gop; k++) {
        slice(ab, gop[k], (uint32_t)k); slice(ab, gop[k], (uint32_t)k);
        if (k == 2 || k == 3 || k == 9) ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ab, ManifoldH264AccessUnitDamageInterior);
        ManifoldHEVCAccessUnitBuilderFlush(ab);
    }
    ManifoldHEVCAccessUnitBuilderStats st = pushStats(ab);
    CHECK(st.accessUnitsReference == 5 && st.accessUnitsDisposable == 5, "emitted: %llu reference, %llu disposable",
          st.accessUnitsReference, st.accessUnitsDisposable);
    CHECK(st.accessUnitsIncompleteReference == 2 && st.accessUnitsIncompleteDisposable == 1 &&
          st.accessUnitsIncompleteRefUnknown == 0 && st.randomAccessUnitsIncomplete == 1, "skipped, by kind");
    // A picture whose slices disagree is read the safe way, whichever comes first.
    slice(ab, 0, 90); slice(ab, 1, 90); ManifoldHEVCAccessUnitBuilderFlush(ab);
    slice(ab, 1, 91); slice(ab, 0, 91); ManifoldHEVCAccessUnitBuilderFlush(ab);
    st = pushStats(ab);
    CHECK(st.accessUnitsReference == 7 && st.accessUnitsDisposable == 5, "any reference slice makes it a reference");
    ManifoldHEVCAccessUnitBuilderDestroy(ab);
}

/// The H.264 reader is unchanged: one IDR access unit through a reader created for H.264.
static void testH264Unchanged(void) {
    Sink s; memset(&s, 0, sizeof s);
    ManifoldSRTAccessUnitReader *r = ManifoldSRTAccessUnitReaderCreate(ManifoldSRTVideoCodecH264);
    ManifoldSRTAccessUnitReaderSetHandler(r, handler, &s);
    const uint8_t annexB[] = { 0,0,0,1, 0x67, 0x64, 0x00, 0x1F,   0,0,0,1, 0x68, 0xEE, 0x3C,
                               0,0,0,1, 0x09, 0xF0,               0,0,1, 0x65, 0x88, 0x84 };
    ManifoldSRTAccessUnitReaderSubmitPacket(r, annexB, sizeof annexB, 9000, 9000);
    CHECK(s.count == 1 && s.last.codec == ManifoldSRTVideoCodecH264 && s.last.keyframe, "H.264 IDR AU");
    CHECK(s.last.spsSize == 4 && s.last.ppsSize == 3 && s.last.vps == NULL && s.last.ppsList == NULL && s.last.ppsCount == 0,
          "H.264 parameter sets in sps/pps, HEVC fields empty");
    CHECK(s.dataSize == 4 + 3, "AUD dropped, IDR kept");
    CHECK(s.last.hdr10SEI == NULL, "no HDR10 SEI on H.264");
    ManifoldHEVCAccessUnitBuilderStats st; ManifoldSRTAccessUnitReaderCopyHEVCBuilderStats(r, &st);
    CHECK(st.accessUnits == 0, "no HEVC builder on an H.264 reader");
    ManifoldSRTAccessUnitReaderDestroy(r);
}

int main(void) {
    testSplitting();
    testTwoByteHeader();
    testParameterSets();
    testBaseLayerOnly();
    testMalformedAndDropped();
    testOversize();
    testGate();
    testPush();
    testSkipDamaged();
    testPushIntoGate();
    testReferenceCensus();
    testH264Unchanged();
    testHDR10RealX265();
    testHDR10Values();
    testHDR10Malformed();
    printf("hevc_access_unit_builder_test: %d checks, %d failed\n", checks, failures);
    return failures ? 1 : 0;
}
