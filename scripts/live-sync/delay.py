"""How long a picture takes from the sender to the window and to SDI. Used by run.py on its SRT and WHEP rows.

The sender (ffmpeg) writes each packet twice, to the local server and to a listener here, so the time a picture left is read off
its own packets. The clip's flashes are then found again on the SDI input (`capture`) and in the window (Manifold's probes). All
on this Mac's clocks. Each delay is one flash's: seen minus sent, ms.

  sent    the first packet of the flash picture reaches the listener
  SDI     that picture has arrived whole on the card's input: the card's queue and the loop cable are in it
  window  that picture's frame is due on the glass: the tick that chose it, plus the session's median tick-to-glass time
"""
import re, socket, statistics, subprocess, threading, time

TAP_PORT = 18992          # and up, one per sender
LONGEST = 5.0             # s: the longest delay looked for


def tee(publish, port):
    """ffmpeg output arguments: MPEG-TS to the server and the same to the listener."""
    return ['-f', 'tee', f'[f=mpegts]{publish}|[f=mpegts]udp://127.0.0.1:{port}?pkt_size=1316']


def flashes(clip):
    """→ (pictures in the clip, the indexes where a flash starts)."""
    b = subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-i', clip, '-map', '0:v', '-vf', 'scale=16:9,format=gray', '-fps_mode', 'passthrough',
                        '-f', 'rawvideo', '-'], capture_output=True, timeout=300).stdout
    y = [sum(b[i:i + 144]) / 144 for i in range(0, len(b), 144)]
    return len(y), {i for i in range(1, len(y)) if y[i] > 120 >= y[i - 1]}


class Tap:
    """Listens to one sender from before it starts: when each flash picture left, wall clock, s."""
    def __init__(self, clip, port):
        self.n, self.at = flashes(clip); self.sent, self.pictures, self.lost = [], 0, 0
        self.s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); self.s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
        self.s.bind(('127.0.0.1', port)); self.s.settimeout(.5); self.on = True
        self.t = threading.Thread(target=self.run, daemon=True); self.t.start()

    def run(self):
        video, count = None, None
        while self.on:
            try: d = self.s.recv(65536)
            except socket.timeout: continue
            except OSError: return
            now = time.time()
            for o in range(0, len(d) - 187, 188):
                p = d[o:o + 188]
                if p[0] != 0x47: continue
                pid = (p[1] & 0x1f) << 8 | p[2]
                if p[3] & 0x10 == 0: continue                                   # no payload
                q = 4 + (1 + p[4] if p[3] & 0x20 else 0)
                if video is None and p[1] & 0x40 and p[q:q + 3] == b'\0\0\1' and p[q + 3] & 0xf0 == 0xe0: video = pid
                if pid != video: continue
                if count is not None and (p[3] & 15) != (count + 1) & 15: self.lost += 1
                count = p[3] & 15
                if p[1] & 0x40:                                                 # a picture starts
                    if self.pictures % self.n in self.at: self.sent.append(now)
                    self.pictures += 1

    def stop(self): self.on = False; self.t.join(2); self.s.close()

    def delays(self, seen):
        """ms from each flash seen back to the same flash as sent. The flashes are unevenly spaced (0.75 to 1.5 s), so only the right
        delay lines every one up. Each possible delay of the first few flashes is tried on all of them, and the best fit is taken."""
        best = []
        for d in sorted({t - x for t in seen[:4] for x in self.sent if 0 < t - x < LONGEST}):
            out = []
            for t in seen:
                x = min(self.sent, key=lambda x: abs(t - d - x)); out.append((t - x) * 1e3)
            if len(out) >= 4 and (not best or spread(out) < spread(best) - 20): best = out
        return best


def spread(x):
    """Middle 80 %, ms: one slipped picture must not choose the pairing."""
    x = sorted(x); k = len(x) // 10; return x[-1 - k] - x[k]


def on_wire(prefix):
    """When each flash arrived on the SDI input, wall clock. `capture` stamps stream time on every picture and the wall clock on
    changed ones; the smallest difference between the two is the arrival least held up on its way to the program."""
    t, y = [], []
    for l in open(prefix + '.marks'):
        q = l.split()
        if l.startswith('audio-only') or len(q) < 4: continue
        t.append(float(q[1])); y.append(float(next((x[1:] for x in q if x[0] == 'y'), 0)))
    now = time.time(); day = time.mktime(time.localtime(now)[:3] + (0, 0, 0, 0, 0, -1)); off = []
    for h, m, s, x in re.findall(r'(\d\d):(\d\d):([\d.]+) rx #\d+ t=([\d.]+)s', open(prefix + '.cap', errors='replace').read()):
        w = day + int(h) * 3600 + int(m) * 60 + float(s); off.append(w - (86400 if w > now + 60 else 0) - float(x))
    if not off or not y or max(y) < 200: return []
    edge = (64 + max(y)) / 2
    return [t[k] + min(off) for k in range(1, len(y)) if y[k] > edge >= y[k - 1]]


def in_window(text, start=0):
    """When each flash is due on the glass, wall clock."""
    wall = time.time() - time.clock_gettime(time.CLOCK_UPTIME_RAW)
    glass = [float(x) for x in re.findall(r'\[AV-LAG\].*?tick→glass=([+-][\d.]+) ms', text[start:])]
    if not glass: return []
    g = statistics.median(glass) / 1e3
    return [float(x) + wall + g for x in re.findall(r'\[AV-CONTENT\] flash pts=[\d.]+ tick=([\d.]+)', text[start:])]
