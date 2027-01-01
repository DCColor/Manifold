#!/usr/bin/env python3
"""Live-sync check: is every source's sound there, and in sync, on SDI and on the computer?

STANDING CHECK (CLAUDE.md): run it for any change to live audio, SDI audio or the card clock, and before every release.

  scripts/live-sync/run.py                       all six sources at 25p, about 5 minutes
  scripts/live-sync/run.py --rate 59.94          the same at another rate: 23.976 24 25 29.97 59.94
  scripts/live-sync/run.py --only ndi,hls        some of them: file ndi hls srt whep whep-hevc
  scripts/live-sync/run.py --build .build-cc     a Profile build folder under the repo root (the default)

Exit 0 only if every row passes. NO SOUND IS A FAILURE, on either output, and so is a check that could not be made.
SRT and WHEP also fail if a picture takes longer than it did in 1.0 to reach the window or SDI (delay.py).
Needs: a DeckLink whose output 0 is cabled to its own input 0, ffmpeg, the NDI SDK and runtime, and MediaMTX in
$MEDIAMTX_DIR. Limits, what each figure is and what it is not: README.md beside this file.

One guarded launch per source, by absolute path; quit by PID through manifold-proc.sh; no keystrokes; streams are local.
"""
import argparse, json, os, re, statistics, subprocess, sys, time
import delay

HERE = os.path.dirname(os.path.abspath(__file__)); REPO = os.path.dirname(os.path.dirname(HERE))
CODE = os.environ.get('CODE_ROOT', os.path.expanduser('~/Code'))
FIX = os.environ.get('LIVE_SYNC_FIXTURES', f'{CODE}/Manifold/fixtures/live-sync.noindex')
OUT = os.environ.get('LIVE_SYNC_OUT', f'{CODE}/_scratch/manifold-live-sync')
MTX = os.environ.get('MEDIAMTX_DIR', f'{CODE}/Manifold/fixtures/mediamtx')
TOOLS, PROC, CLIPS = f'{REPO}/build/live-sync', f'{REPO}/scripts/manifold-proc.sh', f'{REPO}/build/syncclips'
AX, AXSRC = f'{REPO}/.build-axtool/mfax', f'{REPO}/scripts/file-identity/mfax.swift'
CAPTURE = f'{REPO}/build/decklink-loopback/capture'
NDI_SDK = '/Library/NDI SDK for Apple/include'
SRT_PORT, WEB_PORT, HLS_PORT, NDI_NAME = 18990, 18989, 18991, 'MF-LIVE-SYNC'
RATES = {'23.976': (24000, 1001, '1080p23.98'), '24': (24000, 1000, '1080p24'), '25': (25000, 1000, '1080p25'),
         '29.97': (30000, 1001, '1080p29.97'), '59.94': (60000, 1001, '1080p59.94')}

# clip: what the clip itself reads, ms (+ = sound late). HLS: 1024 samples of AAC start-up that fMP4 does not trim.
# sdi, computer: how far from that each output may be; None = the local sender's own offset differs per connection.
# agree: how far apart the two outputs may be on one connection.
LIMITS = {
    'file':      dict(clip=0.0,  sdi=2.0,  computer=10.0, agree=None),
    'ndi':       dict(clip=0.0,  sdi=15.0, computer=15.0, agree=5.0),    # README: up to +10.0 measured at 59.94
    'hls':       dict(clip=21.3, sdi=5.0,  computer=10.0, agree=None),
    'srt':       dict(clip=0.0,  sdi=5.0,  computer=20.0, agree=None),   # README: the computer's known swing
    'whep':      dict(clip=None, sdi=None, computer=None, agree=5.0),
    'whep-hevc': dict(clip=None, sdi=None, computer=None, agree=5.0),
}
# Sender to window and sender to SDI, ms, on 1.0 (4c69775), measured on this Mac with this script's own senders, 2026-12-28.
# Robbie's rule: SRT and WHEP are never slower than 1.0. These change only when 1.0 is measured again.
BASE_1_0 = {     # rate: {source: (window, the median connection; SDI, the fastest connection)}
    '23.976': {'srt': (655, 819), 'whep': (498, 651)},
    '24':     {'srt': (654, 815), 'whep': (501, 656)},
    '25':     {'srt': (657, 807), 'whep': (495, 654)},
    '29.97':  {'srt': (631, 772), 'whep': (487, 612)},
    '59.94':  {'srt': (574, 639), 'whep': (473, 528)},
}
BASE_1_0_AS = {'whep-hevc': 'whep'}     # 1.0 did not play HEVC over WHEP: it is held to H.264's figure
SLOWER = 10.0       # the spread between connections of one build. SDI is also allowed one frame: which card frame a connection lands on is chance
SANE = 150.0        # WHEP: past this on either output is wrong whoever sent it
MIN_PAIRS = 5       # flash and beep pairs a figure needs
QUIET = 0.0005      # 1 kHz level under which the wire is silent


def sh(*a, t=60, **k):
    r = subprocess.run(a, capture_output=True, text=True, timeout=t, **k)
    return r.returncode, (r.stdout + r.stderr).strip()


def must(*a, t=300, **k):
    rc, o = sh(*a, t=t, **k)
    if rc: sys.exit(f'failed: {a[0]} … {o[-600:]}')


def newer(target, *sources):
    return os.path.exists(target) and all(os.path.getmtime(target) >= os.path.getmtime(s) for s in sources)


def prepare(rate, sources):
    """Tools and fixtures, built once."""
    os.makedirs(TOOLS, exist_ok=True); os.makedirs(FIX, exist_ok=True); os.makedirs(OUT, exist_ok=True)
    if not newer(AX, AXSRC): os.makedirs(os.path.dirname(AX), exist_ok=True); must('swiftc', '-O', AXSRC, '-o', AX)
    if not newer(CAPTURE, f'{REPO}/scripts/decklink-loopback/capture.cpp'):
        must('zsh', f'{REPO}/scripts/decklink-loopback/build.sh', 'capture')
    if not newer(f'{TOOLS}/onset', f'{HERE}/onset.cpp'):
        must('clang++', '-std=c++17', '-O2', f'{HERE}/onset.cpp', '-o', f'{TOOLS}/onset')
    if 'ndi' in sources and not newer(f'{TOOLS}/ndisend', f'{HERE}/ndisend.cpp'):
        must('clang++', '-std=c++17', '-O2', f'-I{NDI_SDK}', f'{HERE}/ndisend.cpp', '/usr/local/lib/libndi.dylib',
             '-Wl,-rpath,/usr/local/lib', '-o', f'{TOOLS}/ndisend')
    src = f'{CLIPS}/manifold-sync-{rate}p-h264.mov'
    if not os.path.exists(src): sys.exit(f'no sync clip {src}: run scripts/syncclips/generate.sh')
    f = f'{FIX}/{rate}'
    tags = ['-colorspace', 'bt709', '-color_trc', 'bt709', '-color_primaries', 'bt709']
    ff = ['ffmpeg', '-v', 'error', '-nostdin', '-y']; jobs = []
    if not os.path.exists(f'{f}-h264.mkv'):
        jobs.append(ff + ['-i', src, '-map', '0:v', '-map', '0:a', '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '18', '-bf', '0',
                    '-g', '24', '-sc_threshold', '0', '-pix_fmt', 'yuv420p', *tags, '-c:a', 'copy', f'{f}-h264.mkv'])
    if not os.path.exists(f'{f}-hevc.mkv'):
        jobs.append(ff + ['-i', src, '-map', '0:v', '-map', '0:a', '-vf', 'setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709',
                    '-c:v', 'libx265', '-preset', 'fast', '-crf', '20', '-x265-params', 'log-level=error:bframes=0:keyint=24:min-keyint=24:scenecut=0:repeat-headers=1',
                    '-pix_fmt', 'yuv420p', '-tag:v', 'hvc1', '-c:a', 'copy', f'{f}-hevc.mkv'])
    if not os.path.exists(f'{f}.uyvy'):
        jobs.append(ff + ['-i', src, '-map', '0:v', '-vf', 'scale=640:360,format=uyvy422', '-f', 'rawvideo', f'{f}.uyvy',
                    '-map', '0:a', '-ac', '2', '-ar', '48000', '-f', 'f32le', f'{f}.f32'])
    if not os.path.exists(f'{f}-long.mov'):
        jobs.append(ff + ['-stream_loop', '7', '-i', src, '-map', '0:v', '-map', '0:a', '-c', 'copy', f'{f}-long.mov'])
    if not os.path.exists(f'{f}-hls/a.m3u8'):
        os.makedirs(f'{f}-hls', exist_ok=True)
        jobs.append(ff + ['-stream_loop', '9', '-i', src, '-map', '0:v', '-map', '0:a', '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '20',
                    '-bf', '0', '-g', '48', '-sc_threshold', '0', '-pix_fmt', 'yuv420p', *tags, '-c:a', 'aac', '-b:a', '192k', '-f', 'hls', '-hls_time', '2',
                    '-hls_playlist_type', 'vod', '-hls_segment_type', 'fmp4', '-hls_fmp4_init_filename', 'i.mp4',
                    '-hls_segment_filename', f'{f}-hls/s%d.m4s', f'{f}-hls/a.m3u8'])
    running = [subprocess.Popen(j) for j in jobs]
    if any(p.wait() for p in running): sys.exit('a fixture could not be made (ffmpeg, above)')


class Senders:
    """The local sources: started once, stopped by PID."""
    def __init__(self, rate, sources):
        self.p, f, (n, d, _) = [], f'{FIX}/{rate}', RATES[rate]
        push = [s for s in sources if s in ('srt', 'whep', 'whep-hevc')]
        if push:
            if not os.path.exists(f'{MTX}/mediamtx'): sys.exit(f'no mediamtx in {MTX}: set MEDIAMTX_DIR')
            self.start('mediamtx', f'{MTX}/mediamtx', f'{HERE}/mediamtx.yml'); time.sleep(1)
        self.taps = {}
        for k, s in enumerate(push):
            sound = ['aac'] if s == 'srt' else ['libopus']; clip = f'{f}-{"hevc" if s == "whep-hevc" else "h264"}.mkv'
            self.taps[s] = delay.Tap(clip, delay.TAP_PORT + k)
            self.start(s, 'ffmpeg', '-v', 'error', '-nostdin', '-re', '-stream_loop', '-1', '-i', clip, '-map', '0:v', '-map', '0:a', '-c:v', 'copy', '-c:a', *sound, '-ac', '2', '-b:a', '192k',
                       *delay.tee(f'srt://127.0.0.1:{SRT_PORT}?streamid=publish:{s}&pkt_size=1316', delay.TAP_PORT + k))
        if 'hls' in sources: self.start('http', sys.executable, '-m', 'http.server', str(HLS_PORT), '--bind', '127.0.0.1', '-d', FIX)
        if 'ndi' in sources: self.start('ndi', f'{TOOLS}/ndisend', f'{f}.uyvy', f'{f}.f32', str(n), str(d), NDI_NAME)
        self.dial = {'ndi': f'ndi://{NDI_NAME}', 'hls': f'http://127.0.0.1:{HLS_PORT}/{rate}-hls/a.m3u8',
                     'srt': f'srt://127.0.0.1:{SRT_PORT}?streamid=read:srt',
                     'whep': f'http://127.0.0.1:{WEB_PORT}/whep/whep', 'whep-hevc': f'http://127.0.0.1:{WEB_PORT}/whep-hevc/whep'}
        time.sleep(4)
        dead = [name for name, p in self.p if p.poll() is not None]
        if dead: self.stop(); sys.exit(f'sender(s) stopped at once: {", ".join(dead)} (see {OUT}/sender-*.log)')

    def start(self, name, *a):
        self.p.append((name, subprocess.Popen(a, stdout=open(f'{OUT}/sender-{name}.log', 'w'), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)))

    def stop(self):
        for _, p in reversed(self.p): p.terminate()
        for _, p in self.p:
            try: p.wait(10)
            except subprocess.TimeoutExpired: p.kill()
        for t in getattr(self, 'taps', {}).values(): t.stop()


def session(build, source, rate, dial, label):
    """One launch. → figures, or raises RuntimeError with what stopped it."""
    log, app = f'{OUT}/{label}.log', f'{REPO}/{build}/Build/Products/Profile/Manifold.app/Contents/MacOS/Manifold'
    if sh(PROC, 'guard')[0]: sys.exit('GUARD: the installed Manifold is running; nothing was launched')
    if 'Manifold.app/Contents/MacOS/Manifold' in sh('ps', '-axo', 'comm=')[1]: sys.exit('another Manifold build is running')
    env = {k: v for k, v in os.environ.items() if not k.startswith('MANIFOLD_')}
    env.update(MANIFOLD_DEBUG_STREAMS_SANDBOX='livesync', MANIFOLD_LIVE_PROBES='1', MANIFOLD_AVLAG_FILE='1')
    if source != 'file': env['MANIFOLD_DEBUG_DIAL_URL'] = dial
    p = subprocess.Popen([app, '-manifold.decklink.manualOutputMode', RATES[rate][2], '-manifold.decklink.audioDestination', 'sdi',
                          '-manifold.decklink.enableOnLaunch', 'YES'], stdout=open(log, 'w'), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env)
    pid, read = str(p.pid), lambda: open(log, errors='replace').read()

    def wait(rx, seconds, what):
        end = time.time() + seconds
        while time.time() < end:
            if re.search(rx, read()): return
            if p.poll() is not None: raise RuntimeError(f'Manifold exited ({p.returncode})')
            time.sleep(.2)
        raise RuntimeError(what)

    def ax(*a, tries=4):
        for _ in range(tries):
            rc, o = sh(AX, pid, *a)
            if rc == 0: return
            time.sleep(1)
        raise RuntimeError(f'could not click {" > ".join(a[1:])}: {o[:120]}')

    def wire(name, seconds):
        w = f'{OUT}/{label}-{name}'
        _, said = sh(CAPTURE, '--device', '0', '--seconds', str(seconds), '--marks', w + '.marks', '--audio', w + '.raw', '--luma', '--label', name, t=seconds + 30)
        with open(w + '.cap', 'w') as f: f.write(said)
        r = json.loads(sh(f'{TOOLS}/onset', w)[1] or '{"error": "no capture"}')
        r['seen'] = delay.on_wire(w) if os.path.exists(w + '.marks') else []
        for e in ('.raw', '.marks'):
            if os.path.exists(w + e): os.remove(w + e)
        if 'error' in r or not r['pictures']: raise RuntimeError(f'nothing captured from the SDI input ({name})')
        return r

    controls = False
    try:
        wait(r'D-real: (SUCCESS|FAILED)', 20, 'SDI output did not start')
        if 'D-real: FAILED' in read(): raise RuntimeError('SDI output did not start (is another app using the card?)')
        if source == 'file':
            time.sleep(1)
            if sh(PROC, 'open', pid, f'{FIX}/{rate}-long.mov')[0]: raise RuntimeError('the file did not open')
            time.sleep(3)
        else: wait(r'\[AV-CONTENT\] flash', 45, 'no picture arrived')
        sh(AX, pid, 'raise', '0')
        if sh(AX, pid, 'menustate', 'View', 'Always Show Controls')[1].split()[-1:] != ['on']:
            ax('menu', 'View', 'Always Show Controls'); controls = True
        time.sleep(1)
        if source == 'file' and not re.search(r'\[AV-CONTENT\] flash', read()): ax('press', '0', 'Play')
        # A new stream's sound settles onto its picture in up to 20 s; stop waiting once the card's error is steady under 1.5 ms.
        time.sleep(8); end = time.time() + 14
        while time.time() < end:
            d = [abs(float(x)) for x in re.findall(r'DeckLinkAudio: buffered.*?drift=([+-][\d.]+)ms', read())[-3:]]
            if len(d) == 3 and max(d) < 1.5: break
            time.sleep(.5)
        # NDI's hold follows a running estimate of the sender's timing, in 2 ms steps; the two outputs are read one after the
        # other, so let it stop moving first: no step for 10 s, 35 s at most.
        held, since, end = None, time.time(), time.time() + 35
        while source == 'ndi' and time.time() < end and time.time() - since < 10:
            now = len(re.findall(r'\[NDI\] picture held', read()))
            if now != held: held, since = now, time.time()
            time.sleep(.5)
        steady = len(read()); sdi = wire('sdi', 9)
        ax('pick', '0', 'DeckLink Output Options', 'Computer')
        wait(r'audio destination → computer', 5, 'the sound did not move to the computer')
        time.sleep(3); mark = len(read()); other = wire('computer', 9); text = read()
    finally:
        if controls: sh(AX, pid, 'menu', 'View', 'Always Show Controls')
        sh(PROC, 'quit', pid)
        try: p.wait(20)
        except subprocess.TimeoutExpired: p.terminate(); print(f'  {label}: PID {pid} did not quit in time and was terminated')
    return dict(sdi=sdi, other=other, computer=heard(text, mark), window=delay.in_window(text, steady), text=read())


def heard(text, start):
    """The computer's sound from Manifold's own clocks (`MANIFOLD_LIVE_PROBES`), as Calibrate Sync reads it: each beep against
    its flash, ms, and how long after its time each flash was drawn, ms. Not a device recording: it cannot see a fault past the app."""
    beeps = [float(x) for x in re.findall(r'\[AV-CONTENT\] beep tap pts=([\d.]+)', text)]
    line, out, drawn = 0.0, [], []
    for m in re.finditer(r'\[AV-CONTENT\] (?:line=([+-][\d.]+) ms|flash pts=([\d.]+) tick=[\d.]+ now=([\d.]+) audio−now=([+-][\d.]+) ms)', text):
        if m[1]: line = float(m[1]) / 1e3; continue
        if m.start() < start or not beeps: continue
        due = float(m[2]) + float(m[4]) / 1e3 - line        # the sound's own time that is heard at the flash's time
        drawn.append((float(m[3]) - float(m[2])) * 1e3)
        b = min(beeps, key=lambda x: abs(x - due))
        if abs(b - due) < 0.45: out.append((b - due) * 1e3 - 2.5)    # the probe fires at the half-amplitude point, as onset.cpp
    return out, drawn


def delays(source, r, rate, tap):
    """→ sender to window, sender to SDI (medians, ms), what fails. A delay that could not be read is a failure, not a pass."""
    base = BASE_1_0[rate].get(BASE_1_0_AS.get(source, source))
    out, bad = [], []
    frame = 1000 / float(rate)
    for name, seen, limit in (('window', r['window'], base[0]), ('SDI', r['sdi']['seen'] + r['other']['seen'], base[1] + frame)):
        d = tap.delays(seen); x = statistics.median(d) if len(d) >= MIN_PAIRS else None; out.append(x)
        if x is None: bad.append(f'no delay to {name} could be read ({len(d)} flashes)')
        elif x > limit + SLOWER: bad.append(f'SLOWER THAN 1.0: {x:.0f} ms to {name}, the limit is {limit + SLOWER:.0f}')
    if tap.lost: bad.append(f'the delay check lost {tap.lost} of the sender\'s packets')
    return out[0], out[1], bad


def judge(source, r, rate):
    lim, bad = LIMITS[source], []
    sdi, (computer, drawn) = r['sdi']['ms'], r['computer']
    s = statistics.median(sdi) if len(sdi) >= MIN_PAIRS else None
    c = statistics.median(computer) if len(computer) >= MIN_PAIRS else None
    if r['sdi']['silent']: bad.append('NO SOUND ON SDI')
    elif s is None: bad.append(f'only {len(sdi)} flash and beep pairs on SDI')
    if c is None: bad.append('NO SOUND ON THE COMPUTER' if not computer else f'only {len(computer)} pairs on the computer')
    late, frame = (statistics.median(drawn) if drawn else None), 1e3 * RATES[rate][1] / RATES[rate][0]
    if late is not None and not -5 <= late <= frame + 17: bad.append(f'the window drew its picture {late:+.1f} ms from its time')
    if r['other']['peak'] >= QUIET: bad.append('SDI still had sound with the destination on Computer')
    for name, x in (('SDI', s), ('computer', c)):
        if x is None: continue
        limit = lim['sdi' if name == 'SDI' else 'computer']
        if limit is None: bad += [f'{name} {x:+.1f}, past ±{SANE:.0f}'] if abs(x) > SANE else []
        elif abs(x - lim['clip']) > limit: bad.append(f'{name} {x:+.1f}, limit {lim["clip"]:+.1f} ±{limit:g}')
    if lim['agree'] and s is not None and c is not None and abs(s - c) > lim['agree']:
        bad.append(f'SDI and computer {abs(s - c):.1f} apart, limit {lim["agree"]:g}')
    t = r['text']; card = (re.findall(r'completed=\d+ late=(\d+) dropped=(\d+)', t) or [('?', '?')])[-1]
    # Known: one neutral frame can drop as output (re)starts, before the first picture (docs/BUGS.md).
    drops = [int(x) for x in re.findall(r'DeckLink D3: !! \w+ at frame (\d+)', t)]
    if card[0] != '0' or any(x > 10 for x in drops): bad.append(f'late {card[0]}, dropped {card[1]}')
    note = [f'{len(drops)} start-up frame dropped (known)'] if drops and all(x <= 10 for x in drops) else []
    drift = [abs(float(x)) for x in re.findall(r'DeckLinkAudio: buffered.*?drift=([+-][\d.]+)ms', t)[-24:]]
    slipped = any(a < 5 <= b for a, b in zip(drift, drift[1:]))
    return s, c, bad, note, slipped


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument('--rate', default='25', choices=RATES); a.add_argument('--only', default=','.join(LIMITS)); a.add_argument('--build', default='.build-cc')
    o = a.parse_args(); sources = o.only.split(',')
    if set(sources) - set(LIMITS): sys.exit(f'--only: choose from {", ".join(LIMITS)}')
    if not os.path.exists(f'{REPO}/{o.build}/Build/Products/Profile/Manifold.app'): sys.exit(f'no Profile build in {o.build}')
    prepare(o.rate, sources)
    senders, rows, failed = Senders(o.rate, sources), [], 0
    print(f'{o.build} at {o.rate}p · beep minus flash, ms, + = sound late\n{"":10} {"SDI":>8} {"computer":>9}   sender to window, to SDI', flush=True)
    try:
        for source in sources:
            for attempt in (1, 2):
                label = f'{o.rate}-{source}' + ('' if attempt == 1 else '-again')
                w = d = None
                try:
                    r = session(o.build, source, o.rate, senders.dial.get(source), label); s, c, bad, note, slipped = judge(source, r, o.rate)
                    if source in senders.taps: w, d, slow = delays(source, r, o.rate, senders.taps[source]); bad += slow
                except RuntimeError as e: s = c = None; bad, note, slipped = [str(e)], [], False
                # A picture slip during the measurement is a known fault of its own (docs/BUGS.md): one more try, never for silence.
                if attempt == 1 and slipped and bad and not any('NO SOUND' in b for b in bad): print(f'{source:10} a picture slip spoiled the run ({"; ".join(bad)}); once more', flush=True); continue
                break
            failed += bool(bad); f = lambda x: f'{x:+8.1f}' if x is not None else '       -'
            g = f'{w:7.0f} {d:7.0f}  ' if None not in (w, d) else ' ' * 17
            print(f'{source:10} {f(s)}  {f(c)}  {g}{"FAIL: " + "; ".join(bad) if bad else "pass"}{"  (" + "; ".join(note) + ")" if note else ""}', flush=True)
            rows.append(dict(source=source, sdi=s, computer=c, to_window=w, to_sdi=d, fail=bad, note=note))
            time.sleep(2)
    finally: senders.stop()
    json.dump(dict(build=o.build, rate=o.rate, when=time.strftime('%Y-%m-%d %H:%M'), rows=rows), open(f'{OUT}/{o.rate}.json', 'w'), indent=1)
    print(f'{len(rows) - failed} of {len(sources)} passed · logs in {OUT}')
    sys.exit(1 if failed or len(rows) != len(sources) else 0)


if __name__ == '__main__': main()
