#!/usr/bin/env python3
"""app.py <build-folder> <perf|ui|sdi> <out label> <clip> [clip 2]: H.264 MXF in the running app (docs/XAVC_MXF_PLAN.md, Stage 2).

  perf   loops the clip for SECONDS (25) and counts frames shown, dropped and late from [PLAYBACK-STATS]. A second clip plays beside it in its
         own window. THUMBS=1 adds markers through the clip while it plays, so their thumbnails decode beside playback.
  ui     timecode, Inspector text, every audio track, In and Out, markers.
  sdi    paused, the DeckLink output starts on device 0: the frame handed to the card and the frame received over the loop, against
         the export's v210. Then SECONDS of play with the output on: late and dropped frames on the card.

One guarded launch each. Drives by PID: Accessibility for named controls, the DEBUG transport hook for the rest. Quits by PID. Logs and exports go
to ~/Code/_scratch/manifold-xavc/app/<label>. Markers it adds are deleted again.
"""
import array, glob, json, os, re, signal, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__)); REPO = os.path.dirname(os.path.dirname(HERE))
PROC, AX, CAP = f'{REPO}/scripts/manifold-proc.sh', f'{REPO}/.build-axtool/mfax', f'{REPO}/build/decklink-loopback/capture'
SECONDS = int(os.environ.get('SECONDS_PLAY', '25'))


def sh(*a, t=60):
    r = subprocess.run(a, capture_output=True, text=True, timeout=t); return r.returncode, (r.stdout + r.stderr).strip()


class App:
    def __init__(self, build, label, transport, **env):
        self.out = os.path.expanduser(f'~/Code/_scratch/manifold-xavc/app/{label}'); os.makedirs(self.out, exist_ok=True)
        app = f'{REPO}/{build}/Build/Products/Profile/Manifold.app/Contents/MacOS/Manifold'
        rc, o = sh(PROC, 'guard')
        if rc: sys.exit('GUARD: ' + o)
        if 'Manifold.app/Contents/MacOS/Manifold' in sh('ps', '-axo', 'comm=')[1]: sys.exit('another Manifold build is running')
        e = {k: v for k, v in os.environ.items() if not k.startswith('MANIFOLD_')}
        e.update(MANIFOLD_DEBUG_MENU='1', MANIFOLD_PLAYBACK_STATS='1', MANIFOLD_FRAME_EXPORT_DIR=self.out, MANIFOLD_DEBUG_TRANSPORT=transport, **env)
        self.log = f'{self.out}/log.txt'
        self.p = subprocess.Popen([app], stdout=open(self.log, 'w'), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=e)
        self.pid = str(self.p.pid); print('launched pid', self.pid, flush=True); self.wait(r'\[LICENSE\] state', 0, 25); time.sleep(1.5)

    def text(self): return open(self.log, errors='replace').read()
    def wait(self, rx, at, t):
        end = time.time() + t
        while time.time() < end:
            m = re.search(rx, self.text()[at:])
            if m: return m
            if self.p.poll() is not None: raise RuntimeError(f'the app exited ({self.p.returncode})')
            time.sleep(.05)
        raise RuntimeError(f'timed out waiting for {rx}')
    def ax(self, *a): return sh(AX, self.pid, *a)
    def open(self, f):
        at = len(self.text()); t = time.time(); sh(PROC, 'open', self.pid, f)
        self.wait(r'libav opened|file opened|AVAsset', at, 20); return at
    def statics(self): return re.findall(r'AXStaticText .*? v=(.*?)(?: \[disabled\])?$', self.ax('tree', '0')[1], re.M)
    def quit(self):
        print('quit', sh(PROC, 'quit', self.pid))
        try: print('exit', self.p.wait(8))
        except subprocess.TimeoutExpired: print('still running after quit')
        print('guard after', sh(PROC, 'guard'))


def stats(text):
    r = [tuple(map(float, m)) for m in re.findall(r'\[PLAYBACK-STATS\] t=([\d.]+) presented=(\d+) dropped=(\d+) late=(\d+) pts=([\d.-]+)', text)]
    return f'{len(r)} s: shown {sum(x[1] for x in r):.0f}, dropped {sum(x[2] for x in r):.0f}, late {sum(x[3] for x in r):.0f}; per second min {min((x[1] for x in r), default=0):.0f} max {max((x[1] for x in r), default=0):.0f}' \
        + (f"; seconds with a drop or late frame: {[(x[0], x[2], x[3]) for x in r if x[2] or x[3]][:6]}")


def perf(build, label, clips):
    a = App(build, label, f'wait {4 + 4 * (len(clips) - 1)};loop;play;wait {SECONDS};pause')
    try:
        at = a.open(clips[0])
        for c in clips[1:]:
            print('second window', a.ax('menu', 'File', 'New Window*')); time.sleep(1); a.open(c); time.sleep(.5); a.ax('menu', 'View', 'Always Show Controls'); time.sleep(.5)
            print(a.ax('press', '0', 'Loop Playback')[1], a.ax('press', '0', 'Play')[1])     # the hook drives the first window only
        a.wait(r'\[TRANSPORT\] play', at, 30); cpu = []
        for i in range(SECONDS - 1):
            time.sleep(1); cpu.append(float(sh('ps', '-o', '%cpu=', '-p', a.pid)[1] or 0))
            if os.environ.get('THUMBS') and i < 12: a.ax('menu', 'Mark', 'Add Marker')
        a.wait(r'\[TRANSPORT\] done', at, 30); print(stats(a.text()[a.text().index('[TRANSPORT] play'):])); print(f'app CPU mean {sum(cpu) / len(cpu):.0f} %, max {max(cpu):.0f} %')
        for l in re.findall(r'.*(?:could not be decoded|read failed|\[MARKERS?\]|H264-MXF|FREEZE|error).*', a.text()[at:])[:14]: print('  ', l[-170:])
        if os.environ.get('THUMBS'):
            for _ in range(12): a.ax('menu', 'Mark', 'Previous Marker'); a.ax('menu', 'Mark', 'Delete Marker')
    finally: a.quit()


def ui(build, label, clips):
    a = App(build, label, 'wait 3;pause;seek 2;wait 8;seek 4;wait 8;seek 3;loop;play;wait 14;pause;wait 1;seek 6;wait 600')
    try:
        at = a.open(clips[0]); time.sleep(1.2)
        print('WINDOW:', ' · '.join(x for x in a.statics() if x)[:3000])
        a.ax('menu', 'View', 'Always Show Controls'); a.ax('press', '0', 'Inspector'); time.sleep(1); print('INSPECTOR:', ' | '.join(a.statics())[:1200])
        for want in (r'\[TRANSPORT\] seek 2', r'\[TRANSPORT\] seek 4'):
            a.wait(want, at, 40); time.sleep(1); print(a.ax('menu', 'Mark', 'Add Marker')[1]); time.sleep(.5)
            print('timecode:', re.findall(r'AXButton t= d=(\d\d:\d\d:\d\d[:;]\d\d)', a.ax('tree', '0')[1]))
        a.ax('menu', 'Mark', 'Mark In'); a.wait(r'\[TRANSPORT\] play', at, 40); a.ax('menu', 'Mark', 'Mark Out')
        n = len([l for l in a.ax('picklist', '0', 'Audio Track Options')[1].splitlines() if re.match(r'\d+ ', l)]); t = len(a.text())
        for i in range(1, n + 1): a.ax('pick', '0', 'Audio Track Options', f'{i} *'); time.sleep(.6)
        print(n, 'tracks; opened:', re.findall(r'libav audio stream (#\d+)', a.text()[t:]))
        a.wait(r'\[TRANSPORT\] seek 6', at, 60); print('MARKERS:', ' | '.join(x for x in a.statics() if re.match(r'(IN |OUT )?\d\d:\d\d:\d\d', x)))
        a.ax('menu', 'Mark', 'Clear In and Out')
        for _ in range(2): a.ax('menu', 'Mark', 'Previous Marker'); time.sleep(.4); print(a.ax('menu', 'Mark', 'Delete Marker')[1])
        print('markers left:', re.findall(r'\[MARKERS\] delete n=(\d+)', a.text()))
    finally: a.quit()


def wire_luma(clip, dump, log):
    """The card frame's luma against FFmpeg's decode of the same frame, moved to SDI levels as the file's range says. Same raster only."""
    m = json.load(open(dump[:-5] + '.json')); W, H, rb = m['width'], m['height'], m['rowBytes']; full = 'range Full' in log
    y = array.array('H', subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-i', clip, '-map', '0:v:0', '-vf', 'select=eq(n\\,%d),extractplanes=y' % SEEK_FRAME[0], '-frames:v', '1',
                                         '-f', 'rawvideo', '-'], capture_output=True).stdout)
    if len(y) != W * H: return f'card raster {W}x{H} is not the clip\'s: levels not compared'
    d = array.array('I', open(dump, 'rb').read()); worst = n = off = 0
    for row in range(0, H, 9):
        for x in range(0, W - 5, 6):
            w = row * rb // 4 + x // 6 * 4; got = ((d[w] >> 10) & 1023, d[w + 1] & 1023, (d[w + 1] >> 20) & 1023, (d[w + 2] >> 10) & 1023, d[w + 3] & 1023, (d[w + 3] >> 20) & 1023)
            for i, g in enumerate(got):
                v = y[row * W + x + i]; e = abs(g - min(max(round(64 + 876 * v / 1023) if full else v, 64), 940)); worst = max(worst, e); off += e > 0; n += 1
    return f'card luma against FFmpeg at SDI levels ({"full" if full else "limited"}): {n} samples, {off} differ, largest difference {worst} code'


SEEK_FRAME = [0]


def sdi(build, label, clips):
    a = App(build, label, f'wait 5;pause;seek 1;wait 16;loop;play;wait {SECONDS};pause;wait 600', MANIFOLD_DECKLINK_DUMP_DIR=os.path.expanduser(f'~/Code/_scratch/manifold-xavc/app/{label}'),
            MANIFOLD_DECKLINK_CADENCE_LOG='1', MANIFOLD_DISPLAY_READBACK='1')
    SEEK_FRAME[0] = round(float(os.environ.get('CLIP_FPS', '25')))      # the transport seeks to 1 s
    for f in glob.glob(f'{a.out}/sdi-*') + glob.glob(f'{a.out}/Manifold-frame*'): os.unlink(f)
    try:
        at = a.open(clips[0]); a.wait(r'\[TRANSPORT\] seek', at, 20); time.sleep(1)
        print(a.ax('menu', 'File', 'Start DeckLink Output')[1]); time.sleep(3)
        ref = sorted(glob.glob(f'{a.out}/sdi-*.v210'))
        print('handed to the card:', ref and open(ref[-1][:-5] + '.json').read())
        if ref: print(wire_luma(clips[0], ref[-1], a.text()))
        if ref: print('\n'.join(l for l in sh(CAP, '--device', '0', '--seconds', '3', '--ref', ref[-1])[1].splitlines() if 'SUMMARY' in l or 'DETECTED' in l)[:900])
        a.wait(r'\[TRANSPORT\] play', at, 30); p0 = len(a.text()); a.wait(r'\[TRANSPORT\] pause', p0, SECONDS + 20)
        print('window', stats(a.text()[p0:])); print('\n'.join(re.findall(r'.*DeckLink D3: !!.*', a.text()[p0:])[:5]) or 'no DeckLink !! lines while playing')
        print(a.ax('menu', 'File', 'Stop DeckLink Output')[1]); time.sleep(2)
        print('\n'.join(l[-260:] for l in a.text()[p0:].splitlines() if re.search(r'stopped|late=|dropped=', l) and 'PLAYBACK-STATS' not in l and 'CADENCE' not in l)[-900:])
    finally: a.quit()


if __name__ == '__main__':
    if len(sys.argv) < 5: sys.exit(__doc__)
    {'perf': perf, 'ui': ui, 'sdi': sdi}[sys.argv[2]](sys.argv[1], sys.argv[3], sys.argv[4:])
