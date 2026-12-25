#!/bin/bash
# make-fixtures.sh: the file set of the file-identity check (run.py), generated from pattern.py's known codes. Needs an ffmpeg with libx264
# (8 and 10 bit), libx265, prores_ks and dnxhd; installs nothing. Existing files are kept, so every run compares the same bytes.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${FILE_IDENTITY_FIXTURES:-$HERE/../../../fixtures/file-identity}"; mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
ff() { ffmpeg -v error -nostdin -y "$@"; }
TAGS=(-colorspace bt709 -color_primaries bt709 -color_trc bt709)
one() {   # name codec chroma bits range
  local n=$1 k=$2 c=$3 b=$4 r=$5; [ -s "$OUT/$n" ] && return 0
  local p=yuv${c}p fl=0 cr=tv x=${n##*.} e t; [ "$b" = 10 ] && p=${p}10le; [ "$r" = full ] && fl=1 cr=pc
  local size=1280x720 rate=24; [ "$k" = dnxhd1080i ] && size=1920x1080 rate=25
  python3 -I "$HERE/pattern.py" "$c" "$b" "$r" "$TMP/$n.yuv" "$size"
  local in=(-f rawvideo -s "$size" -r "$rate" -pix_fmt "$p" -i "$TMP/$n.yuv")
  case $k in
    h264|hevc)
      if [ $k = h264 ]; then e=(-c:v libx264 -preset fast -qp 1 -bf 2); t=avc1
      else e=(-c:v libx265 -preset fast -x265-params lossless=1:bframes=2:log-level=error); t=hvc1; fi
      ff "${in[@]}" "${e[@]}" -threads 2 "$TMP/$n.enc.mp4"
      ff -i "$TMP/$n.enc.mp4" -c copy -bsf:v "${k}_metadata=video_full_range_flag=$fl:colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1" \
         -color_range $cr "${TAGS[@]}" -tag:v $t -video_track_timescale 24000 "$TMP/$n.out.$x" ;;
    prores422)  ff "${in[@]}" -c:v prores_ks -profile:v hq   -color_range $cr "${TAGS[@]}" "$TMP/$n.out.$x" ;;
    prores4444) ff "${in[@]}" -c:v prores_ks -profile:v 4444 -color_range $cr "${TAGS[@]}" "$TMP/$n.out.$x" ;;
    dnxhr444)   ff "${in[@]}" -c:v dnxhd -profile:v dnxhr_444 -color_range $cr "${TAGS[@]}" "$TMP/$n.out.$x" ;;
    dnxhd1080i) ff "${in[@]}" -vf setfield=tff -c:v dnxhd -profile:v dnxhd -b:v 185M -flags +ildct+ilme -color_range $cr "${TAGS[@]}" "$TMP/$n.out.$x" ;;
    dnxhr)      ff "${in[@]}" -c:v dnxhd -profile:v dnxhr_hqx -color_range $cr "${TAGS[@]}" "$TMP/$n.out.$x" ;;
  esac
  mv "$TMP/$n.out.$x" "$OUT/$n"
}
pids=()
for k in h264 hevc; do for r in lim full; do one ${k}_420_8_$r.mp4 $k 420 8 $r & pids+=($!); one ${k}_422_10_$r.mp4 $k 422 10 $r & pids+=($!); done; done
one prores_422_lim.mov prores422 422 10 lim & pids+=($!)
one prores_4444_lim.mov prores4444 444 10 lim & pids+=($!)
one dnxhr_hqx_lim.mxf dnxhr 422 10 lim & pids+=($!)
# The other codecs that open through the MXF route (docs/XAVC_MXF_PLAN.md, Stage 0).
one prores_422_mxf_lim.mxf prores422 422 10 lim & pids+=($!)
one prores_4444_mxf_lim.mxf prores4444 444 10 lim & pids+=($!)
one dnxhr_444_lim.mxf dnxhr444 444 10 lim & pids+=($!)
one dnxhd_1080i_lim.mxf dnxhd1080i 422 10 lim & pids+=($!)
for p in "${pids[@]}"; do wait "$p"; done
ls -l "$OUT"
