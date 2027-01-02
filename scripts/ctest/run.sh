#!/bin/zsh
# C unit-test harnesses for the pure-C bitstream code in App/H264, App/SRT and App/WebRTC, which the app
# target compiles directly and `swift test` cannot reach:
#   hevc_access_unit_builder_test  the HEVC access-unit builder and its random-access gate
#                                  (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10, Stage 3, decision 9)
#   rtp_depacketizer_test          the RTP receiver and its RFC 6184 and RFC 7798 payload formats
#                                  (docs/HEVC_WHEP_PLAN.md §4, Stage 1)
#   opus_rtp_receiver_test         the same receiver with WHEP's audio packets (docs/BUGS.md, the lost Opus packet entry)
#   zsh scripts/ctest/run.sh
# Builds into a temporary directory with the same sources the app compiles, under AddressSanitizer
# and UndefinedBehaviorSanitizer, warnings as errors. Fails if any harness does; all always run.
set -eu
REPO=${0:A:h:h:h}
RTCP=$REPO/Packages/ManifoldCore/Sources/RTCPWire
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
FLAGS=(-std=c11 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all
       -I "$REPO/App/H264" -I "$REPO/App/SRT" -I "$REPO/App/WebRTC" -I "$RTCP/include")

builder() {
  clang $FLAGS \
    "$REPO/scripts/ctest/hevc_access_unit_builder_test.c" \
    "$REPO/App/H264/HEVCAccessUnitBuilder.c" \
    "$REPO/App/H264/H264AccessUnitBuilder.c" \
    "$REPO/App/H264/H264AnnexBScanner.c" \
    "$REPO/App/SRT/SRTAccessUnitReader.c" \
    -o "$OUT/hevc_access_unit_builder_test" && "$OUT/hevc_access_unit_builder_test"
}

# -D renames the receiver's clock to the harness's virtual one.
rtp() {
  clang $FLAGS -Dclock_gettime_nsec_np=ManifoldTestNow \
    "$REPO/scripts/ctest/rtp_depacketizer_test.c" \
    "$REPO/App/WebRTC/RTPReceiver.c" \
    "$REPO/App/WebRTC/H264Depacketizer.c" \
    "$REPO/App/WebRTC/HEVCDepacketizer.c" \
    "$REPO/App/H264/HEVCAccessUnitBuilder.c" \
    "$REPO/App/H264/H264AccessUnitBuilder.c" \
    "$RTCP/RTCPWire.c" \
    -o "$OUT/rtp_depacketizer_test" && "$OUT/rtp_depacketizer_test"
}

opus() {
  clang $FLAGS -Dclock_gettime_nsec_np=ManifoldTestNow \
    "$REPO/scripts/ctest/opus_rtp_receiver_test.c" \
    "$REPO/App/WebRTC/OpusRTPReceiver.c" \
    "$REPO/App/WebRTC/RTPReceiver.c" \
    "$RTCP/RTCPWire.c" \
    -o "$OUT/opus_rtp_receiver_test" && "$OUT/opus_rtp_receiver_test"
}

STATUS=0
builder & A=$!
rtp & B=$!
opus & C=$!
wait $A || STATUS=1
wait $B || STATUS=1
wait $C || STATUS=1
exit $STATUS
