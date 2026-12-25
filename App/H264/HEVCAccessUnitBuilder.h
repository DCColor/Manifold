//
//  HEVCAccessUnitBuilder.h
//  Manifold
//
//  Complete HEVC NAL units in, complete ACCESS UNITS out. The H.265 sibling of
//  H264AccessUnitBuilder, which says why it had to be a second builder rather than a flag in that
//  one: a TWO-byte NAL header with the type in bits 1–6 of the first byte, VPS/SPS/PPS at 32/33/34,
//  and random access spread across eight types (16–23) instead of H.264's one IDR.
//
//  TWO WAYS OUT, as on H.264:
//    * the ACCESSOR path (SRT, SRTAccessUnitReader.c): append one access unit's NAL units, read it back
//      with CopyAccessUnitContents, dispatch your own type, then Flush.
//    * the PUSH path (WHEP, HEVCDepacketizer.c): install a
//      handler, and Flush hands it each finished access unit with the timestamp it opened on.
//  Both share one definition of an access unit worth handing out, and one skip rule: an access unit
//  the transport marked damaged is counted and never handed out (HEVC_WHEP_PLAN.md §4, Stage 2).
//
//  ── WHAT IT DOES TO EACH NAL (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, Stage 3) ──────────
//
//    * nuh_layer_id > 0 → DROPPED, counted (decision 8: the base layer only). A layer-1 SPS must
//      not replace the base layer's, and VideoToolbox decodes the base layer.
//    * VPS (32), SPS (33) → out of band, the latest of each held. The PPS table is cleared when the
//      SPS bytes change: a PPS refers to an SPS by id, and the encoder re-sends its PPS right after.
//    * PPS (34) → out of band, held BY ID, all 64 (pps_pic_parameter_set_id is 0…63). A stream with
//      more than one PPS id needs every one of them in the format description, or the slices that
//      name the others fail to decode. 64 slots of 1 KB is cheap.
//    * AUD (35), filler (38) → dropped, as on H.264.
//    * prefix (39) and suffix (40) SEI → passed through UNCHANGED. A prefix SEI is also READ on the way
//      past (Stage 5, decision 6): payload 137 (mastering display colour volume) and 144 (content
//      light level) are kept, latest values only, in ManifoldHEVCHDR10SEI. Log only: nothing decodes
//      or renders from them. Malformed SEI is counted and ignored.
//    * reserved and unspecified non-VCL types (41–63) → dropped, counted. A decoder ignores them by
//      the standard's own rule, so dropping them cannot change a picture.
//    * every VCL type (0–31), and EOS/EOB (36, 37) → appended with a 4-byte big-endian length.
//
//  EMULATION PREVENTION IS LEFT IN, for the reason H264AccessUnitBuilder.c gives: it is the
//  decoder's job, and it is what keeps the Annex-B start-code scan exact.
//
//  ── RANDOM ACCESS (decision 5) ──────────────────────────────────────────────────────────
//
//  The access unit reports the type of its random-access picture (16–23, or 0) and whether it is
//  RASL (8, 9). The RULE that acts on those — open on any random-access picture, skip the RASL
//  pictures that cannot be decoded — is ManifoldHEVCRandomAccessGate below, in this file so the C
//  harness tests the same code the decoder runs.
//
//  PURE C, NO DEPENDENCIES, NOT THREAD-SAFE: one builder per stream, owned by one producer thread.
//  Same discipline as the H.264 builder, whose ManifoldH264Buffer it shares.
//

#ifndef MANIFOLD_HEVC_ACCESS_UNIT_BUILDER_H
#define MANIFOLD_HEVC_ACCESS_UNIT_BUILDER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "H264AccessUnitBuilder.h"   // ManifoldH264Buffer, the shared grow-once byte buffer

#ifdef __cplusplus
extern "C" {
#endif

/// pps_pic_parameter_set_id is ue(v) in 0…63 (H.265 §7.4.3.3.1).
#define MANIFOLD_HEVC_MAX_PPS_COUNT 64

/// HDR10 static metadata as the stream's prefix SEI last stated it (H.265 D.2.28 / D.3.28, D.2.35 /
/// D.3.35), in the BITSTREAM's own units and order. Raw on purpose: the reorder to R, G, B and the
/// unit conversion are the reader's (HDR10StaticMetadata), so this layer cannot get them wrong twice.
typedef struct {
    bool     hasMDCV;                       ///< A well-formed payload 137 has been read.
    /// display_primaries_x / _y[c], c = 0, 1, 2 in the SEI's order: **GREEN, BLUE, RED** (as SMPTE
    /// ST 2086 orders them), NOT R, G, B. Units of 0.00002.
    uint16_t displayPrimariesX[3];
    uint16_t displayPrimariesY[3];
    uint16_t whitePointX;                   ///< Units of 0.00002.
    uint16_t whitePointY;
    uint32_t maxDisplayMasteringLuminance;  ///< Units of 0.0001 cd/m².
    uint32_t minDisplayMasteringLuminance;  ///< Units of 0.0001 cd/m².
    bool     hasCLL;                        ///< A well-formed payload 144 has been read.
    uint16_t maxContentLightLevel;          ///< MaxCLL, cd/m². 0 = not indicated (CTA-861.3).
    uint16_t maxPicAverageLightLevel;       ///< MaxFALL, cd/m². 0 = not indicated.
} ManifoldHEVCHDR10SEI;

/// A finished HEVC access unit. Every pointer aliases builder-owned storage and is valid until the
/// next Append or Flush.
typedef struct {
    const uint8_t *data;              ///< Length-prefixed (4-byte big-endian) NAL units.
    size_t         size;
    /// The nal_unit_type of the access unit's random-access (IRAP) picture, 16–23: BLA 16–18, IDR
    /// 19–20, CRA 21, reserved IRAP 22–23. 0 when it holds none.
    uint8_t        randomAccessType;
    /// A RASL picture (8, 9): it references pictures BEFORE its associated CRA or BLA in decode
    /// order, so it cannot be decoded when decoding started at that CRA, or after any BLA.
    bool           rasl;
    bool           parameterSetsChanged;  ///< VPS, SPS or any PPS differ from the last emitted AU's.
    const uint8_t *vps;
    size_t         vpsSize;
    const uint8_t *sps;
    size_t         spsSize;
    /// Every held PPS, in id order, EACH WITH A 4-BYTE BIG-ENDIAN LENGTH IN FRONT — the same framing
    /// as `data`, so a reader walks it the same way. `ppsCount` of them.
    const uint8_t *ppsList;
    size_t         ppsListSize;
    uint32_t       ppsCount;
    /// The latest HDR10 SEI the stream has carried (in this access unit or an earlier one), or NULL
    /// when none has been read. Valid until the next Append or Flush, like every pointer here.
    const ManifoldHEVCHDR10SEI *hdr10SEI;
} ManifoldHEVCAccessUnitContents;

/// A finished access unit on the push path.
typedef struct {
    ManifoldHEVCAccessUnitContents contents;   ///< Borrowed: valid ONLY for the duration of the callback.
    uint32_t rtpTimestamp;                     ///< 90 kHz sender clock. Raw: it wraps.
    /// Holds ANY random-access picture (16–23), not only an IDR: the keyframe a PLI is paired with. A
    /// sender may answer a PLI with a CRA. Where decoding may BEGIN is ManifoldHEVCRandomAccessGate's.
    bool     keyframe;
} ManifoldHEVCAccessUnit;

/// Fires on the PRODUCER thread, inline, once per access unit. Copy anything you keep.
typedef void (*ManifoldHEVCAccessUnitHandler)(const ManifoldHEVCAccessUnit *accessUnit, void *context);

typedef struct ManifoldHEVCAccessUnitBuilder ManifoldHEVCAccessUnitBuilder;

/// Counters. Monotonic; snapshot and diff for rates.
typedef struct {
    // ── Base-layer NAL units, by nal_unit_type (H.265 Table 7-1) ─────────────
    uint64_t nalVPS;                   ///< 32
    uint64_t nalSPS;                   ///< 33
    uint64_t nalPPS;                   ///< 34
    uint64_t nalIDR;                   ///< 19, 20
    uint64_t nalCRA;                   ///< 21
    uint64_t nalBLA;                   ///< 16, 17, 18
    uint64_t nalReservedIRAP;          ///< 22, 23
    uint64_t nalRASL;                  ///< 8, 9
    uint64_t nalRADL;                  ///< 6, 7
    uint64_t nalTrailing;              ///< 0–5 (TRAIL, TSA, STSA), and the reserved VCL types 10–15, 24–31
    uint64_t nalSEI;                   ///< 39, 40
    uint64_t nalAUD;                   ///< 35 (dropped from output)
    uint64_t nalOther;                 ///< 36–38 (EOS, EOB, filler)
    uint64_t nalDroppedReserved;       ///< 41–63, dropped
    uint64_t nalHigherLayer;           ///< nuh_layer_id > 0, any type, dropped (decision 8)
    uint64_t nalMalformed;             ///< Shorter than the 2-byte header, or forbidden_zero_bit set
    uint64_t nalEmpty;
    uint64_t ppsIdUnreadable;          ///< A PPS whose id did not parse or exceeds 63, ignored

    // ── Prefix SEI, read for HDR10 (Stage 5) ─────────────────────────────────
    uint64_t seiMDCV;                  ///< Well-formed payload 137 messages read.
    uint64_t seiCLL;                   ///< Well-formed payload 144 messages read.
    uint64_t seiMalformed;             ///< Prefix SEI NALs whose message loop stopped on a bad type, size or payload

    // ── Access units ─────────────────────────────────────────────────────────
    uint64_t accessUnits;              ///< Emitted (non-empty AUs).
    uint64_t randomAccessUnits;        ///< AUs holding an IRAP picture.
    uint64_t raslAccessUnits;          ///< AUs holding a RASL picture.
    uint64_t accessUnitsOversize;      ///< Blew the 8 MB cap; discarded.

    // ── Access units SKIPPED: the transport marked them damaged ──────────────
    // Never handed out, so NOT decode errors. Exact:
    //     accessUnitsIncomplete == …Interior + …Head + …Tail
    //                           == …IncompleteReference + …IncompleteDisposable + …IncompleteRefUnknown
    uint64_t accessUnitsIncomplete;
    uint64_t accessUnitsIncompleteInterior;
    uint64_t accessUnitsIncompleteHead;
    uint64_t accessUnitsIncompleteTail;
    uint64_t randomAccessUnitsIncomplete;  ///< Of those, the ones holding an IRAP slice, whole or in part. The transport should re-ask.

    // ── Reference census: MEASUREMENT ONLY, nothing branches on it ───────────
    // Why it exists: H264AccessUnitBuilder.h, at the same counters, and
    // docs/WHEP_LOADED_NETWORK_FINDINGS.md §13. HEVC has no nal_ref_idc; the TYPE says it: the even VCL
    // types 0–14 are sub-layer non-reference pictures (H.265 Table 7-1), everything else is reference.
    // One slice of a reference type makes the access unit a reference.
    //
    // ⚠️ "DISPOSABLE" IS AN UPPER BOUND IN A STREAM WITH TEMPORAL SUB-LAYERS: a sub-layer non-reference
    // picture may still be referenced from a HIGHER sub-layer. With one sub-layer it is exact.
    //
    // Exact: accessUnits == accessUnitsReference + accessUnitsDisposable. There is no "unknown" for an
    // emitted access unit, unlike H.264: one without a slice is never emitted here.
    uint64_t accessUnitsReference;
    uint64_t accessUnitsDisposable;
    uint64_t accessUnitsIncompleteReference;
    uint64_t accessUnitsIncompleteDisposable;
    uint64_t accessUnitsIncompleteRefUnknown;  ///< SKIPPED with no surviving slice to ask.

    // ── Parameter sets held ──────────────────────────────────────────────────
    uint64_t spsChanges;               ///< SPS byte changes after the first (a format change, or a second SPS)
    uint32_t ppsIdsHeld;               ///< Distinct PPS ids held now
    uint32_t ppsIdsMax;                ///< The most ever held at once
    size_t   vpsSize;
    size_t   spsSize;
} ManifoldHEVCAccessUnitBuilderStats;

ManifoldHEVCAccessUnitBuilder *ManifoldHEVCAccessUnitBuilderCreate(void);
void ManifoldHEVCAccessUnitBuilderDestroy(ManifoldHEVCAccessUnitBuilder *builder);

/// Installs the push path's sink. Counters advance whether or not one is set.
void ManifoldHEVCAccessUnitBuilderSetHandler(ManifoldHEVCAccessUnitBuilder *builder,
                                             ManifoldHEVCAccessUnitHandler handler, void *context);

/// Feeds ONE complete NAL unit: the 2-byte header first, NO start code, NO length prefix,
/// emulation prevention still present. Never blocks, never logs.
///
/// `timestamp` is kept when this NAL unit OPENS an access unit, and ignored for one that joins it: the
/// transport decides where access units end, by calling Flush. The accessor path passes 0.
void ManifoldHEVCAccessUnitBuilderAppendNAL(ManifoldHEVCAccessUnitBuilder *builder,
                                            const uint8_t *nal, size_t size, uint32_t timestamp);

/// The access unit being built, OR THE NEXT ONE if none is open yet, is missing something: Flush will
/// count it and hand nothing out, and CopyAccessUnitContents returns false. The first reason is the one
/// kept. Cleared by Flush. The rule, and why skipping beats submitting, are H.264's:
/// ManifoldH264AccessUnitBuilderMarkAccessUnitDamaged.
void ManifoldHEVCAccessUnitBuilderMarkAccessUnitDamaged(ManifoldHEVCAccessUnitBuilder *builder,
                                                        ManifoldH264AccessUnitDamage where);

/// A slice of the access unit being built arrived in part and will never be whole. `nalHeader` is its
/// two-byte NAL unit header, which its fragments state between them. Nothing is appended, but the slice
/// opens the access unit if nothing else has, and says whether it was random access, RASL and a
/// reference. The rule, and why it exists, are H.264's: ManifoldH264AccessUnitBuilderNoteLostSlice.
/// The caller must also mark the access unit damaged. Types above 31, and layers above 0, are ignored.
void ManifoldHEVCAccessUnitBuilderNoteLostSlice(ManifoldHEVCAccessUnitBuilder *builder,
                                                const uint8_t nalHeader[2], uint32_t timestamp);

/// True when an access unit is under construction: some NAL unit that is not a parameter set, AUD or
/// other dropped type has been appended since the last Flush.
bool ManifoldHEVCAccessUnitBuilderIsAccessUnitOpen(const ManifoldHEVCAccessUnitBuilder *builder);

/// Reads the OPEN access unit without closing it. False when none is open, it is empty, it blew the
/// size cap, or it was marked damaged — exactly the cases the handler does not fire for.
bool ManifoldHEVCAccessUnitBuilderCopyAccessUnitContents(const ManifoldHEVCAccessUnitBuilder *builder,
                                                         ManifoldHEVCAccessUnitContents *outContents);

/// Closes the open access unit: counts it, hands it to the handler if there is one, resets the buffer.
/// When none is open it only clears the damage mark, so the sticky parameterSetsChanged survives a
/// packet of parameter sets alone. Clears parameterSetsChanged only when an access unit was actually
/// emitted: a change that came with a skipped one is still news to the decoder.
void ManifoldHEVCAccessUnitBuilderFlush(ManifoldHEVCAccessUnitBuilder *builder);

void ManifoldHEVCAccessUnitBuilderCopyStats(const ManifoldHEVCAccessUnitBuilder *builder,
                                            ManifoldHEVCAccessUnitBuilderStats *outStats);

// ── The random-access gate (decision 5) ───────────────────────────────────────────────────
//
// Where decoding may begin, and which pictures after that beginning cannot be decoded.
//
//   * CLOSED until ANY random-access picture (16–23). An IDR-only rule would never open on x265's
//     default stream, which has one IDR and then CRAs (§6.10, the audit).
//   * OPENED ON A CRA (or a reserved IRAP, read the same way): the RASL pictures associated with it
//     reference pictures this decoder never had. They are dropped until the next random-access
//     picture. A CRA met while ALREADY open is an ordinary picture: its RASL are decodable.
//   * A BLA: its RASL are dropped whether or not the gate was open — a broken link by definition.
//   * An IDR: has no RASL.
//   * Closed again after loss (a decode error) or a format change, and the rule starts over.
//
// RADL pictures are decodable from their IRAP and are never dropped.

typedef struct {
    bool open;
    bool skippingRASL;
} ManifoldHEVCRandomAccessGate;

typedef int32_t ManifoldHEVCGateVerdict;
enum {
    ManifoldHEVCGateDecode = 0,
    ManifoldHEVCGateDropAwaitingRandomAccess,   ///< Closed, and this is not a random-access picture.
    ManifoldHEVCGateDropRASL,                   ///< Open, but a RASL picture of the CRA/BLA it opened on.
};

/// Judges one access unit and advances the gate. `randomAccessType` and `rasl` as in
/// ManifoldHEVCAccessUnitContents.
ManifoldHEVCGateVerdict ManifoldHEVCRandomAccessGateAdmit(ManifoldHEVCRandomAccessGate *gate,
                                                          uint8_t randomAccessType, bool rasl);

/// Closes the gate: the next random-access picture opens it as if the stream had just begun.
void ManifoldHEVCRandomAccessGateClose(ManifoldHEVCRandomAccessGate *gate);

/// Human-readable IRAP name for logs: "IDR", "CRA", "BLA", "reserved IRAP", or "none".
const char *ManifoldHEVCRandomAccessName(uint8_t randomAccessType);

#ifdef __cplusplus
}
#endif

#endif /* MANIFOLD_HEVC_ACCESS_UNIT_BUILDER_H */
