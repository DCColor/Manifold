#!/bin/bash
# make-fixtures.sh: H.264 in MXF from known codes (docs/XAVC_MXF_PLAN.md, Stage 0). Needs an ffmpeg with libx264; installs nothing.
# Existing files are kept. The three Sony camera clips beside them (H001C009 HD, H001C008 UHD, H001C011 4K) are copied by hand, whole.
#   range_<stream>_<mxf>   4:2:2 10-bit intra; what the stream and the MXF each say about range (full, lim, none)
#   i1080_tff, i1080_bff   interlaced, coded as whole frames (MBAFF)
#   longgop, intra_420_10, intra_422_8, intra_5120   progressive H.264 that 1.0.1 refuses
#   avci100                progressive AVC-Intra 100 (1920x1080p25): full-range stream, limited MXF, no camera metadata. No real one was found
#   uhd5994                the UHD camera clip's own frames at 59.94, not re-encoded
#   bad_1, bad_24, bad_all, truncated   96 frames: slice data of frame 40, of frames 40-63 or of every frame overwritten; or cut at 60 %
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; PATTERN="$HERE/../file-identity/pattern.py"
OUT="${XAVC_FIXTURES:-$HERE/../../../fixtures/xavc}"; mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
ff() { ffmpeg -v error -nostdin -y "$@"; }
have() { [ -s "$OUT/$1.mxf" ]; }
put() { mv "$TMP/$1.mxf" "$OUT/$1.mxf"; }
raw() { python3 -I "$PATTERN" "$1" "$2" "$3" "$TMP/$4.yuv" "${5:-1280x720}"; }   # chroma bits range name [size]
enc() { local pix=$1 size=$2 rate=$3 src=$4 dst=$5 x=$6; shift 6
  ff -f rawvideo -s "$size" -r "$rate" -pix_fmt "$pix" -i "$TMP/$src.yuv" "$@" -c:v libx264 -preset fast -qp 4 -threads 2 -x264-params "$x:log-level=error" "$TMP/$dst"; }
INTRA=keyint=1:bframes=0

raw 422 10 full pf & raw 422 10 lim pl & wait
enc yuv422p10le 1280x720 24 pf full.h264 $INTRA & enc yuv422p10le 1280x720 24 pl lim.h264 $INTRA & wait

range() { local n=range_$1_$2 src=lim bsf=() tag=(); have "$n" && return 0
  case $1 in full) src=full; bsf=(-bsf:v h264_metadata=video_full_range_flag=1) ;; lim) bsf=(-bsf:v h264_metadata=video_full_range_flag=0) ;;
             none) [ "$2" = full ] && src=full ;; esac
  case $2 in full) tag=(-color_range pc) ;; lim) tag=(-color_range tv) ;; esac
  ff -r 24 -i "$TMP/$src.h264" -c copy ${bsf[@]+"${bsf[@]}"} ${tag[@]+"${tag[@]}"} "$TMP/$n.mxf"; put "$n"; }
interlaced() { local n=i1080_$1; have "$n" && return 0
  raw 422 10 lim "$n" 1920x1080
  enc yuv422p10le 1920x1080 25 "$n" "$n.mxf" "$INTRA:$1=1" -vf "setfield=$1" -flags +ildct+ilme; put "$n"; }
refused() { local n=$1 pix=$2 size=$3 x=$4; have "$n" && return 0
  raw "$5" "$6" lim "$n" "$size"; enc "$pix" "$size" 24 "$n" "$n.mxf" "$x"; put "$n"; }
avci() { have avci100 && return 0
  raw 422 10 full avci 1920x1080
  enc yuv422p10le 1920x1080 25 avci avci.h264 "avcintra-class=100:fullrange=on:colorprim=bt709:transfer=bt709:colormatrix=bt709"
  ff -r 25 -i "$TMP/avci.h264" -c copy -color_range tv "$TMP/avci100.mxf"; put avci100; }
fast() { have uhd5994 && return 0; local c="$OUT/H001C008_240904P4.MXF"; [ -s "$c" ] || { echo "no H001C008: uhd5994 skipped"; return 0; }
  ff -i "$c" -map 0:v:0 -c copy -f h264 "$TMP/uhd.h264"; ff -r 60000/1001 -i "$TMP/uhd.h264" -c copy "$TMP/uhd5994.mxf"; put uhd5994; }
damaged() { have bad_1 && have bad_24 && have bad_all && have truncated && return 0
  for i in 1 2 3 4; do cat "$TMP/lim.h264"; done > "$TMP/long.h264"
  ff -r 24 -i "$TMP/long.h264" -c copy "$TMP/long.mxf"; python3 -I "$HERE/damage.py" "$TMP/long.mxf" "$OUT"; }

pids=()
for s in full lim none; do for m in full lim none; do range $s $m & pids+=($!); done; done
interlaced tff & pids+=($!); interlaced bff & pids+=($!)
refused longgop yuv422p10le 1280x720 keyint=12:bframes=2 422 10 & pids+=($!)
refused intra_420_10 yuv420p10le 1280x720 $INTRA 420 10 & pids+=($!)
refused intra_422_8 yuv422p 1280x720 $INTRA 422 8 & pids+=($!)
refused intra_5120 yuv422p10le 5120x2160 $INTRA 422 10 & pids+=($!)
avci & pids+=($!); fast & pids+=($!); damaged & pids+=($!)
for p in "${pids[@]}"; do wait "$p"; done
ls -l "$OUT"
