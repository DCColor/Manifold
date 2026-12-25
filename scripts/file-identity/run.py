#!/usr/bin/env python3
"""File-identity check: is file playback byte-identical between two builds?

STANDING CHECK (CLAUDE.md): run it for any change that touches MetalVideoRenderer, PassthroughShader or ChromaFormat.

  scripts/file-identity/make-fixtures.sh                        once: the 15 files, from known codes
  scripts/file-identity/run.py capture <build-folder> <label>   one guarded launch, about 7 min; <build-folder> is under the repo root
  scripts/file-identity/run.py compare <label A> <label B>      exit 0 only if every capture is present and byte-identical

<build-folder> is a derived-data folder of a Profile build (.build-cc). For the baseline, `git archive <commit>` into ~/Code/_scratch, link the
vendored ThirdParty libraries, and build with -derivedDataPath <repo>/.build-<commit>: manifold-proc.sh only drives builds under the repo root.

Files: H.264 and HEVC, 4:2:0 8-bit and 4:2:2 10-bit, limited and full range; ProRes 422 and 4444, in MOV and in
MXF; DNxHR HQX and 444 and DNxHD 1080i in MXF. Each at Range Auto, Legal and
Full. Each capture is Debug > Chroma Scrub Bench: the frame playback put on screen (paused at the start), then, after 60 scrubs, the same position
from the scrub decoder. Compared: the raw export (.rgba32f), the PNG, the v210 dump SDI output would carry, the display readback, and the waveform
and parade histograms. Nothing here uses a DeckLink device.

Launches by absolute path, holds the PID, quits through manifold-proc.sh, drives the app by Accessibility only (mfax.swift). The bench writes to
the export folder set in the app; the files this run wrote, named in its log, are moved to the output folder and nothing else is touched.
"""
import glob, hashlib, json, os, re, shutil, struct, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__)); REPO = os.path.dirname(os.path.dirname(HERE))
OUT = os.environ.get('FILE_IDENTITY_OUT', os.path.expanduser('~/Code/_scratch/manifold-file-identity'))
FIX = os.environ.get('FILE_IDENTITY_FIXTURES', os.path.normpath(os.path.join(REPO, '../fixtures/file-identity')))
FILES = [f'{k}_{c}_{r}.mp4' for k in ('h264', 'hevc') for c in ('420_8', '422_10') for r in ('lim', 'full')] \
      + ['prores_422_lim.mov', 'prores_4444_lim.mov', 'dnxhr_hqx_lim.mxf'] \
      + ['prores_422_mxf_lim.mxf', 'prores_4444_mxf_lim.mxf', 'dnxhr_444_lim.mxf', 'dnxhd_1080i_lim.mxf']
RANGES, TAGS = ('Auto', 'Legal', 'Full'), ('playback', 'scrub')
KINDS = ('.rgba32f', '.png', '.v210', '.display.rgba32f')
PROC = f'{REPO}/scripts/manifold-proc.sh'


def sh(*a, t=40):
    r = subprocess.run(a, capture_output=True, text=True, timeout=t)
    return r.returncode, (r.stdout + r.stderr).strip()


def ax_tool():
    tool, src = f'{REPO}/.build-axtool/mfax', f'{HERE}/mfax.swift'
    if not os.path.exists(tool) or os.path.getmtime(tool) < os.path.getmtime(src):
        os.makedirs(os.path.dirname(tool), exist_ok=True)
        subprocess.run(['swiftc', '-O', src, '-o', tool], check=True)
    return tool


def capture(build, label):
    assert re.fullmatch(r'[\w.-]+', label), 'label: letters, digits, . _ - only'
    missing = [f for f in FILES if not os.path.exists(f'{FIX}/{f}')]
    if missing: sys.exit(f'missing fixtures {missing}: run make-fixtures.sh')
    ax, out = ax_tool(), f'{OUT}/{label}'
    if os.path.exists(out): sys.exit(f'{out} exists: use a new label, or delete that capture first')
    app = f'{REPO}/{build}/Build/Products/Profile/Manifold.app/Contents/MacOS/Manifold'
    if not os.path.exists(app): sys.exit(f'no build at {app}')
    rc, o = sh(PROC, 'guard')
    if rc: sys.exit('GUARD: ' + o)
    if 'Manifold.app/Contents/MacOS/Manifold' in sh('ps', '-axo', 'comm=')[1]: sys.exit('another Manifold build is running')
    os.makedirs(f'{out}/exports'); os.makedirs(f'{out}/scopes')
    env = {k: v for k, v in os.environ.items() if not k.startswith('MANIFOLD_')}
    env.update(MANIFOLD_DEBUG_MENU='1', MANIFOLD_SCRUB_STATS='1', MANIFOLD_DISPLAY_READBACK='1', MANIFOLD_SCOPE_PERF='1',
               MANIFOLD_FRAME_EXPORT_DIR=f'{out}/exports', MANIFOLD_SCOPE_DUMP_DIR=f'{out}/scopes')
    log = f'{out}/log.txt'
    p = subprocess.Popen([app], stdout=open(log, 'w'), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env)
    pid = str(p.pid); print('launched', build, 'pid', pid, flush=True)
    text = lambda: open(log, errors='replace').read()

    def wait(rx, at, t):
        end = time.time() + t
        while time.time() < end:
            if re.search(rx, text()[at:]): return True
            if p.poll() is not None: raise SystemExit(f'the app exited ({p.returncode})')
            time.sleep(.1)
        raise SystemExit(f'timed out waiting for {rx}')

    def scopes(dst):
        for h in ('wf', 'parade'):
            src = f'{out}/scopes/{h}.hist'
            for _ in range(200):     # the app rewrites these in place: take a copy whose size fits its header
                try:
                    m = json.load(open(src + '.json')); shutil.copy(src, f'{dst}-{h}.hist')
                    if os.path.getsize(f'{dst}-{h}.hist') == 4 * m['columns'] * m['bins'] * m['regions']: break
                except (OSError, ValueError): pass
                time.sleep(.02)
            else: raise SystemExit(f'no complete {h} histogram')

    def set_range(win, r):
        for attempt in range(3):
            rc, o = sh(ax, pid, 'press', win, r)
            if rc == 0: return
            items = [l.split(' | ')[0] for l in sh(ax, pid, 'menulist', 'View')[1].splitlines()]
            for i in items:
                if 'Inspector' in i: sh(ax, pid, 'menu', 'View', i); break
            time.sleep(1)
        raise SystemExit(f'could not set Range {r}: {o}')

    ok = False
    try:
        wait(r'\[LICENSE\] state', 0, 25); time.sleep(1.5)
        for f in FILES:
            at = len(text()); print(f, sh(PROC, 'open', pid, f'{FIX}/{f}')[1], flush=True)
            wait(r'\[CHROMA-FILE\] source', at, 15); time.sleep(1)
            for r in RANGES:
                set_range(f.rsplit('.', 1)[0], r); time.sleep(.6)
                name = f"{f.rsplit('.', 1)[0]}@{r}"; at = len(text()); scopes(f'{out}/scopes/{name}-playback')
                rc, o = sh(ax, pid, 'menu', 'Debug', 'Chroma Scrub Bench')
                if rc: raise SystemExit(f'{name}: bench: {o}')
                wait(r'\[SCRUB-BENCH\] export scrub', at, 20); time.sleep(.5); scopes(f'{out}/scopes/{name}-scrub')
                wait(r'\[SCRUB-BENCH\] end', at, 10)
                run = text()[at:]; began = re.search(r'\[SCRUB-BENCH\] begin (.+?) at', run)
                if not began or began.group(1) != f: raise SystemExit(f'{name}: the bench ran on {began and began.group(1)}')
                stems = re.findall(r'\[EXPORT\] wrote ([^\n]+)\.png', run)
                if len(stems) != 2: raise SystemExit(f'{name}: {len(stems)} exports, not 2')
                for tag, s in zip(TAGS, stems):
                    for x in KINDS + ('.v210.json', '.display.json'): shutil.move(s + x, f'{out}/exports/{name}-{tag}{x}')
        ok = True
    finally:
        print('quit', sh(PROC, 'quit', pid, t=60), flush=True)
        try: print('exit', p.wait(8))
        except subprocess.TimeoutExpired: print('still running after quit')
        print('guard after', sh(PROC, 'guard'))
    print('captured' if ok else 'INCOMPLETE', out)


def compare(a, b):
    sha = lambda p: hashlib.sha256(open(p, 'rb').read()).hexdigest() if os.path.exists(p) and os.path.getsize(p) else None
    bad = total = 0; seen = {}
    for f in FILES:
        for r in RANGES:
            n = f"{f.rsplit('.', 1)[0]}@{r}"; diff = []
            for t in TAGS:
                for q in [f'exports/{n}-{t}{x}' for x in KINDS] + [f'scopes/{n}-{t}-{h}.hist' for h in ('wf', 'parade')]:
                    x, y = sha(f'{OUT}/{a}/{q}'), sha(f'{OUT}/{b}/{q}'); total += 1
                    if x is None or y is None: diff.append(f'{t} {os.path.basename(q)} MISSING')
                    elif x != y: diff.append(q)
                    if q.endswith(f'-{t}.rgba32f') : seen[(f, r, t)] = x
            bad += len(diff); print(f'{n:26}', 'identical (12 of 12)' if not diff else 'DIFFERS: ' + ', '.join(diff))
    # Not vacuous: Legal and Full must give different pictures, and Auto must equal one of them.
    for f in FILES:
        A, L, F = (seen[(f, r, 'playback')] for r in RANGES)
        if L == F or A not in (L, F): bad += 1; print(f'{f}: the Range override did not take effect (Auto/Legal/Full)')
    print(f'{total} captures compared, {bad} problem(s)'); return 1 if bad else 0


if __name__ == '__main__':
    if len(sys.argv) != 4 or sys.argv[1] not in ('capture', 'compare'): sys.exit(__doc__)
    if sys.argv[1] == 'capture': capture(*sys.argv[2:])
    else: sys.exit(compare(*sys.argv[2:]))
