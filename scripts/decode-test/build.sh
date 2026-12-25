#!/bin/bash
# build.sh: builds decodetest and puts it, its script, the instructions and the clips in one folder, then zips it for sending.
#   build.sh [clip.mxf ...]     default: the BURANO HD and 4K clips from the xavc fixtures (docs/XAVC_MXF_PLAN.md)
# Output: ../decode-test.noindex/ beside the repo (not backed up: all of it can be made again).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; APP="$(cd "$HERE/../../.." && pwd)"
OUT="$APP/decode-test.noindex"; KIT="$OUT/Manifold Decode Test"
[ $# -gt 0 ] || set -- "$APP/fixtures/xavc/H001C009_2409041K.MXF" "$APP/fixtures/xavc/H001C011_240904F6.MXF"
mkdir -p "$KIT"
( cd "$HERE" && xcrun clang -O2 -fobjc-arc -Wall -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 decodetest.m -o "$KIT/decodetest" \
    -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox )
cp "$HERE/Run Decode Test.command" "$HERE/READ ME FIRST.txt" "$KIT/"; chmod +x "$KIT/Run Decode Test.command"
for c in "$@"; do [ -s "$KIT/$(basename "$c")" ] || cp -c "$c" "$KIT/" 2>/dev/null || cp "$c" "$KIT/"; done
rm -f "$KIT/Decode Test Results.txt" "$KIT/.DS_Store" "$OUT/Manifold Decode Test.zip"
if strings -a "$KIT/decodetest" | grep -qF "$HOME"; then echo "the tool contains a path from this Mac" >&2; exit 1; fi
( cd "$OUT" && ditto -c -k --norsrc --noextattr --keepParent "Manifold Decode Test" "Manifold Decode Test.zip" )
ls -l "$KIT" "$OUT/Manifold Decode Test.zip"
