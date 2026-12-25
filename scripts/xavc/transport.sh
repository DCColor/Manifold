#!/bin/bash
# transport.sh <out folder> <clip>...   Seek, step, loop and reverse, headless: is every frame handed over the right one, exactly?
# Run codes.sh on the clip first: it builds the tool and leaves FFmpeg's MD5s (<clip>.ref) in the same folder. No app is launched.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"; OUT="$1"; shift
for f in "$@"; do b="$(basename "${f%.*}")"; "$REPO/.build-axtool/codes" "$f" transport > "$OUT/$b.moves" 2>&1 || true
python3 -I - "$OUT/$b.ref" "$OUT/$b.moves" "$b" <<'P'
import sys
ref=[l.split(',')[5].strip() for l in open(sys.argv[1]) if not l.startswith('#')]
log=[l[6:].rstrip() for l in open(sys.argv[2],errors='replace') if l.startswith('CODES ')]
seen={}; bad=0; fps=float(next((l[5:] for l in log if l.startswith('rate ')),25))
for l in log:
    if l.startswith('moved '):
        _,a,_,f,h=l.split(' ',4); f=round(float(f)*fps); ok=0<=f<len(ref) and h==ref[f]; bad+=not ok; seen.setdefault(a,[]).append(f if ok else f'!{f}')
print(f"{'BAD' if bad or not seen else 'ok '} {sys.argv[3]}: {sum(map(len,seen.values()))} frames handed over, {bad} differ from FFmpeg's")
for l in log:
    if l.startswith('at '):
        a=l[3:].split(':')[0]; s=seen.get(a,[]); print(f"      {l[3:]} | handed over {s if len(s)<9 else str(s[:5])[:-1]+' … '+str(s[-3:])[1:]}")
    elif l.startswith('banner'): print('      '+l)
P
done
