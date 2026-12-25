#!/bin/bash
# codes.sh <build-folder> <out folder> <clip>...   Do the codes Manifold decodes equal FFmpeg's, exactly? (docs/XAVC_MXF_PLAN.md, Stage 2)
# Builds codes.swift against the build's own ManifoldCore, plays each clip through FrameEngine, and compares every frame's MD5 with the ffmpeg
# command-line tool's software decode; then the first, middle and last frames again, as scrub and as thumbnails. No app is launched.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"; P="$REPO/$1/Build/Products/Profile"; OUT="$2"; shift 2
TOOL="$REPO/.build-axtool/codes"; FF="$REPO/ThirdParty/ffmpeg"; mkdir -p "$OUT" "$(dirname "$TOOL")"
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 "$REPO/scripts/xavc/codes.swift" -I "$P" -Xcc "-I$REPO/Packages/ManifoldCore/Sources/CFFmpeg/include" \
  -Xcc "-I$FF/include" "$P"/*.o -L"$FF/lib" -lavformat -lavcodec -lavutil -lswscale -lswresample -Xlinker -rpath -Xlinker "$FF/lib" -suppress-warnings -o "$TOOL"
one() { local f="$1" b n; b="$(basename "${f%.*}")"
  [ -s "$OUT/$b.ref" ] || ffmpeg -v error -nostdin -i "$f" -map 0:v:0 -fps_mode passthrough -pix_fmt yuv422p10le -f framemd5 "$OUT/$b.ref" || true
  n=$(grep -vc '^#' "$OUT/$b.ref"); "$TOOL" "$f" 0 $((n / 2)) $((n - 1)) > "$OUT/$b.log" 2>&1 || true
  python3 -I - "$OUT/$b.ref" "$OUT/$b.log" "$b" <<'P'
import re,sys
ref=[l.split(',')[5].strip() for l in open(sys.argv[1]) if not l.startswith('#')]
log=[l[6:].rstrip() for l in open(sys.argv[2],errors='replace') if l.startswith('CODES ')]
play=[l.split(' ',3)[3] for l in log if l.startswith('play ')]
bad=[i for i,(a,b) in enumerate(zip(ref,play)) if a!=b]
ok=len(play)==len(ref) and not bad
out=[f"{'ok ' if ok else 'BAD'} {sys.argv[3]}: playback {len(play)} of {len(ref)} frames, {len(bad)} differ {bad[:5]}"]
for l in log:
    m=re.match(r'(scrub|thumb) (\d+) (?:[\d.]+ )?(.*)',l)
    if m: out.append(f"      {m[1]} {m[2]}: {'identical' if m[3]==ref[int(m[2])] else 'DIFFERS '+m[3]}")
out+=['      '+l for l in log if l.split()[0] in('first','meta','note','banner')]
print('\n'.join(out))
P
}
for f in "$@"; do one "$f" & while [ "$(jobs -rp | wc -l)" -ge "${JOBS:-2}" ]; do sleep .2; done; done; wait
