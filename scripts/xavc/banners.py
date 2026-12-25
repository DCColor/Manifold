#!/usr/bin/env python3
"""banners.py <build-folder>: every H.264 and H.265 MXF case shows its banner (docs/XAVC_MXF_PLAN.md §6).

One guarded launch of a Profile build under the repo root, about a minute. Opens each file through manifold-proc.sh, reads the banner by
Accessibility, and compares it with the text below. Quits by PID. The fixtures are make-fixtures.sh's; the clips on the volume are read in
place, and one that isn't mounted is reported as not checked.
banners.py <build-folder> refuse: a second launch with MANIFOLD_H264_MXF_REFUSE=open, as on a Mac that can't decode these files.
"""
import os, re, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__)); REPO = os.path.dirname(os.path.dirname(HERE))
PROC, AX = f'{REPO}/scripts/manifold-proc.sh', f'{REPO}/.build-axtool/mfax'
FIX = os.environ.get('XAVC_FIXTURES', os.path.normpath(f'{REPO}/../fixtures/xavc'))
IDENTITY = os.path.normpath(f'{REPO}/../fixtures/file-identity')
VOLUME = '/Volumes/DCCOLOR'
YET = 'which Manifold doesn’t play yet.'
CASES = [
    (f'{FIX}/longgop.mxf', f'This file uses long-GOP H.264 in MXF, {YET}'),
    (f'{IDENTITY}/prores_422_mxf_lim.mxf', None),           # a file that plays, after one that doesn't: no banner
    (f'{FIX}/intra_420_10.mxf', f'This file uses H.264 4:2:0 10-bit in MXF, {YET}'),
    (f'{FIX}/intra_422_8.mxf', f'This file uses H.264 4:2:2 8-bit in MXF, {YET}'),
    (f'{FIX}/intra_5120.mxf', f'This file uses H.264 at 5120×2160 in MXF, {YET}'),
    (f'{FIX}/i1080_tff.mxf', f'This file uses interlaced H.264 in MXF, {YET}'),
    (f'{FIX}/i1080_bff.mxf', f'This file uses interlaced H.264 in MXF, {YET}'),
    # What plays: no banner.
    (f'{FIX}/H001C009_2409041K.MXF', None), (f'{FIX}/H001C008_240904P4.MXF', None), (f'{FIX}/H001C011_240904F6.MXF', None),
    (f'{FIX}/avci100.mxf', None), (f'{FIX}/range_full_lim.mxf', None), (f'{FIX}/range_none_none.mxf', None),
    # Damage. One bad frame or 24 are passed over with a log line; the other two say what was lost, the last once playback reaches it.
    (f'{FIX}/bad_1.mxf', None, 'play'), (f'{FIX}/bad_24.mxf', None, 'play'),
    (f'{FIX}/bad_all.mxf', 'Manifold couldn’t read this file’s picture. The file may be damaged or incomplete.'),
    (f'{FIX}/truncated.mxf', 'Manifold couldn’t read this file’s picture past 00:00:02:08. The file may be damaged or incomplete there. Later parts may still play.', 'play'),
    (f'{VOLUME}/Test footage/Sony Test Footage/Sony_Scene 3_Flowers/H001CJPV_XD/Clip/H001C003_2409040W.MXF', f'This file is 8K H.265 in MXF, {YET}'),
    (f'{VOLUME}/TEST FLIP/New Corpus/Premiere Pro /MONO_STEREO_51_PrPro_AS11_16Channel.mxf', f'This file uses interlaced H.264 in MXF, {YET}'),
    (f'{VOLUME}/TEST FLIP/New Corpus/Premiere Pro /MONO_STEREO_51_PrPro_XAVC_10Channel.mxf', f'This file uses long-GOP H.264 in MXF, {YET}'),
] + [(p, w) for p, w in [(os.environ.get('XOCN_CLIP', ''), 'This file is Sony X-OCN (raw), which Manifold doesn’t play.')] if p]


def sh(*a, t=40):
    r = subprocess.run(a, capture_output=True, text=True, timeout=t); return r.returncode, (r.stdout + r.stderr).strip()


REFUSED = [(f'{FIX}/{f}', 'This file uses H.264 4:2:2 10-bit, which this Mac can’t decode.') for f in ('H001C009_2409041K.MXF', 'range_lim_lim.mxf')] \
    + [(f'{FIX}/longgop.mxf', f'This file uses long-GOP H.264 in MXF, {YET}'), (f'{IDENTITY}/prores_422_mxf_lim.mxf', None)]


def main(build, refuse):
    cases = REFUSED if refuse else CASES
    app = f'{REPO}/{build}/Build/Products/Profile/Manifold.app/Contents/MacOS/Manifold'
    if not os.path.exists(app) or not os.path.exists(AX): sys.exit(f'missing {app} or {AX}')
    rc, o = sh(PROC, 'guard')
    if rc: sys.exit('GUARD: ' + o)
    if 'Manifold.app/Contents/MacOS/Manifold' in sh('ps', '-axo', 'comm=')[1]: sys.exit('another Manifold build is running')
    log = os.path.expanduser('~/Code/_scratch/manifold-xavc/banners.log'); os.makedirs(os.path.dirname(log), exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith('MANIFOLD_')}
    if refuse: env['MANIFOLD_H264_MXF_REFUSE'] = 'open'
    p = subprocess.Popen([app], stdout=open(log, 'w'), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env)
    pid = str(p.pid); print('launched', build, 'pid', pid, flush=True); bad = skipped = 0
    text = lambda: open(log, errors='replace').read()
    try:
        end = time.time() + 25
        while '[LICENSE] state' not in text() and time.time() < end: time.sleep(.1)
        time.sleep(1.5)
        for path, want, *play in cases:
            name = os.path.basename(path)
            if not os.path.exists(path): skipped += 1; print(f'NOT CHECKED  {name}: not mounted'); continue
            at = len(text()); sh(PROC, 'open', pid, path); end = time.time() + 15
            done = r'libav opened|libav open failed|video read failed'
            while not re.search(done, text()[at:]) and time.time() < end and p.poll() is None: time.sleep(.05)
            time.sleep(.7)       # past the window's update, and past the off-main decode check
            if play: sh(AX, pid, 'menu', 'View', 'Always Show Controls'); sh(AX, pid, 'press', '0', 'Play'); time.sleep(5.5)
            tree = sh(AX, pid, 'tree', '0')[1]
            # A static text's value is cut at 80 characters by mfax: enough to tell every banner apart.
            shown = [m for m in re.findall(r'AXStaticText .*? v=((?:This (?:file|Mac)|Manifold couldn’t) .*?)(?: \[disabled\])?$', tree, re.M)]
            ok = shown == [] if want is None else any(s.rstrip('…') and want.startswith(s.rstrip('…')) for s in shown) and len(shown) == 1
            bad += not ok
            essence = re.findall(r'\[MXF-ESSENCE\] (.*)', text()[at:])
            print(f'{"ok " if ok else "BAD"} {name}: {shown or "no banner"}\n      {essence[-1:] or "resolver not used"}', flush=True)
    finally:
        print('quit', sh(PROC, 'quit', pid, t=60))
        try: print('exit', p.wait(8))
        except subprocess.TimeoutExpired: print('still running after quit')
        print('guard after', sh(PROC, 'guard'))
    print(f'{len(cases)} files, {bad} wrong, {skipped} not checked'); return 1 if bad else 0


if __name__ == '__main__':
    if len(sys.argv) not in (2, 3): sys.exit(__doc__)
    sys.exit(main(sys.argv[1], sys.argv[2:] == ['refuse']))
