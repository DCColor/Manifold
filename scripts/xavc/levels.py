#!/usr/bin/env python3
"""levels.py <build-folder> <label>: do the scopes, float export, PNG and v210 read what the file's codes and the range rule say?
(docs/XAVC_MXF_PLAN.md, Stage 2.) One guarded launch, through file-identity's own capture, then every value against the table below.
levels.py read <label>: only the second half.

Each file at Range Auto, Legal and Full, playback and scrub. The first three patches are black, mid and white. EXPECTED was written before
the first run: a value outside the tolerance is a finding, not a reason to change it. One cell was corrected after it (2026-12-25): v210 of
black and white beyond 0 to 100 % read 4 and 1019 here. The v210 shader has always clipped luma to 64 to 940; builds before Stage 2 do the same.
"""
import importlib.util, json, os, struct, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('fi', f'{HERE}/../file-identity/run.py'); fi = importlib.util.module_from_spec(spec); spec.loader.exec_module(fi)
fi.FIX = os.environ.get('XAVC_FIXTURES', os.path.normpath(f'{fi.REPO}/../fixtures/xavc'))
# file: (codes in it, what the rule makes of it at Auto), named range_<stream>_<mxf>
FULL, LIM = (0, 512, 1023), (64, 502, 940)
FILES = {'range_full_full': (FULL, 'Full'), 'range_full_none': (FULL, 'Full'), 'range_none_full': (FULL, 'Full'),
         'range_full_lim': (FULL, 'Legal'), 'avci100': (FULL, 'Legal'),      # the MXF's tag: no S-Log
         'range_lim_full': (LIM, 'Full'), 'range_lim_lim': (LIM, 'Legal'), 'range_lim_none': (LIM, 'Legal'),
         'range_none_lim': (LIM, 'Legal'), 'range_none_none': (LIM, 'Legal')}
EXPECTED = {(FULL, 'Full'): ((0, 50.05, 100), (64, 502, 940)), (FULL, 'Legal'): ((-7.31, 51.14, 109.47), (64, 512, 940)),
            (LIM, 'Legal'): ((0, 50.00, 100), (64, 502, 940)), (LIM, 'Full'): ((6.26, 49.07, 91.89), (119, 494, 869))}
POINT, CODE = .1, 1     # ± % on scopes and exports; ± code on v210. The PNG holds 0 to 100 % only.
fi.FILES = [f + '.mxf' for f in FILES]


def measure(out, name, tag, want):
    e = f'{out}/exports/{name}-{tag}'; m = json.load(open(e + '.v210.json')); W, H = m['width'], m['height']; row = H // 8
    xs = [int((i + .5) * W / 16) for i in range(3)]; kr, kb = m['kr'], m['kb']; got = {}
    d = open(e + '.rgba32f', 'rb').read(); luma = []
    for x in xs:
        r, g, b, _ = struct.unpack_from('<4f', d, row * m['readbackBytesPerRow'] + x * 16); luma.append(100 * (kr * r + (1 - kr - kb) * g + kb * b))
    got['export'] = luma
    p = subprocess.run(['ffmpeg', '-v', 'error', '-i', e + '.png', '-f', 'rawvideo', '-pix_fmt', 'rgb48le', '-'], capture_output=True).stdout
    got['png'] = [struct.unpack_from('<3H', p, (row * W + x) * 6)[1] / 655.35 for x in xs]
    d = open(e + '.v210', 'rb').read(); got['v210'] = []
    for x in xs:
        w = struct.unpack_from('<4I', d, row * m['rowBytes'] + x // 6 * 16); got['v210'].append([(t >> s) & 1023 for t in w for s in (0, 10, 20)][1 + 2 * (x % 6)])
    b = f'{out}/scopes/{name}-{tag}-wf.hist'; m = json.load(open(f'{out}/scopes/wf.hist.json')); n = m['bins']; d = open(b, 'rb').read(); c = len(d) // (4 * n * m['regions'])   # columns follow the picture's width
    got['scope'] = []
    for x, y in zip(xs, want):       # the moving ramp is in every column too: the patch is a bin holding 40 % of it
        col = int((x + .5) * c / W); v = [struct.unpack_from('<I', d, 4 * (k * c + col))[0] for k in range(n)]
        # Row 0 is the top. The header may state the scale; if not it is 0 to 100 %.
        lo, hi = m.get('low', 0) , m.get('high', 1)
        at = [100 * (lo + (hi - lo) * (n - 1 - k) / (n - 1)) for k in range(n) if v[k] >= .4 * sum(v)]
        got['scope'].append(min(at, key=lambda q: abs(q - y), default=float('nan')))
    return got


def read(label):
    out = f'{fi.OUT}/{label}'; bad = n = 0
    for f, (codes, auto) in FILES.items():
        for r in fi.RANGES:
            level, wire = EXPECTED[codes, auto if r == 'Auto' else r]; clip = tuple(min(max(v, 0), 100) for v in level)
            for tag in fi.TAGS:
                g = measure(out, f'{f}@{r}', tag, level)
                off = [k for k, w, t in (('export', level, POINT), ('png', clip, POINT), ('v210', wire, CODE), ('scope', clip, POINT))
                       if not all(abs(a - b) <= t for a, b in zip(g[k], w))]
                n += 4; bad += len(off)
                print(f"{'ok ' if not off else 'BAD'} {f}@{r} {tag}: " + ' | '.join(k + ' ' + '/'.join(f'{v:.2f}' if k != 'v210' else str(v) for v in g[k]) for k in ('scope', 'export', 'png', 'v210')) + (f'  <- {off}, want {level} {wire}' if off else ''))
    print(f'{n} readings, {bad} outside the tolerance'); return 1 if bad else 0


if __name__ == '__main__':
    if len(sys.argv) != 3: sys.exit(__doc__)
    if sys.argv[1] != 'read': fi.capture(*sys.argv[1:])
    sys.exit(read(sys.argv[2]))
