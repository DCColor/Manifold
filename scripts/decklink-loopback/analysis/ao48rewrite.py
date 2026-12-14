#!/usr/bin/env python3
# ao48rewrite.py <log> <out> <band_ms> <lag_us> [start] — rewrite the pts of every [CADENCE] (virtual) line with VirtualTimeline's rule (a port of
# Packages/ManifoldCore/Sources/OutputPacing/VirtualTimeline.swift), from the logged slot/host/clock, the reads taken `lag` before the
# log line (host always, clock while it runs). The timeline restarts where the log's virtual lines restart (a gap of > 1 s in host, or
# a slot number that does not increase). Other lines are copied. Read-only on <log>.
# Written to check the 0.9.7 hysteresis band offline (docs/BUGS.md, "an audio-only file on SDI can repeat one virtual frame mid-Play at
# the half-frame edge"): run it with band 0 (the old rule) and 1, then ao48flip.py and ao48off.py on the results. A run's first timed
# pull is decided at f/2, as VirtualTimeline does. The log reads host and clock a few µs after the pull did: a lag of 3 µs reproduces the
# 0.9.6 night's repeat with band 0. Copy the block's <label>.json beside <out> so ao48flip.py knows the file's length.
# [start] is the rule for a timed pull before the run has started: `anchor` (the default, 1.0: a pull whose grid frame is before the
# anchor hands the anchor and does not start the run; docs/BUGS.md, "an audio-only file on SDI can start a Play one virtual frame
# behind") or `floor` (0.9.7 to 1.0 build 34: the grid rounded down, so such a Play started at anchor − f).
import math, re, sys
F = 1001/60000
src, dst, band, lag = sys.argv[1], sys.argv[2], float(sys.argv[3])/1000, float(sys.argv[4])/1e6
start = sys.argv[5] if len(sys.argv) > 5 else "anchor"
assert start in ("anchor", "floor"), start
RX = re.compile(r"\[CADENCE\] #(\d+) host (\S+) pts (\S+) swapAgo (\S+) clock (\S+) \(virtual\)")
anchor=0.0; run=0; offs=[]; last=None; handed=float('nan'); pc=None; prev=None; diff=0; n=0
with open(src, errors="replace") as fi, open(dst, "w") as fo:
    for l in fi:
        m = RX.match(l)
        if not m: fo.write(l); continue
        idx, h, c = int(m[1]), float(m[2]), float(m[5])
        if prev and (idx <= prev[0] or h - prev[1] > 1.0): offs=[]; last=None; handed=float('nan'); pc=None; run=0
        prev = (idx, h)
        if math.isnan(c): handed=float('nan'); last=None; run=0; fo.write(l); continue
        host = h - lag; clock = c - lag if (pc is not None and c - pc > 1e-4) else c; pc = c
        sb = idx*F
        if last and host - last[0] > F/2: offs.append(host - sb); offs = offs[-64:]
        sh = sb + (min(offs) if offs else host - sb)
        pl = last; last = (host, clock); pts = clock; timed = False; held = False
        if pl:
            dc, dh = clock - pl[1], host - pl[0]
            if dc > 1e-4 and dc <= dh + 0.002:
                target = clock - (host - sh)
                nxt = anchor + round((handed + F - anchor)/F)*F if not math.isnan(handed) else float('nan')
                pts = nxt if (not math.isnan(nxt) and -F/2 <= nxt - target <= F/2 + (band if run > 0 else 0)) else anchor + math.floor((target - anchor)/F + 1e-6)*F
                if start == "anchor" and run == 0 and pts < anchor: pts = anchor; held = True
                timed = True
        if timed: run += 0 if held else 1
        else: anchor = pts; run = 0
        handed = pts; n += 1
        if abs(pts - float(m[3])) > 2e-6: diff += 1
        fo.write(f"[CADENCE] #{idx} host {m[2]} pts {pts:.6f} swapAgo {m[4]} clock {m[5]} (virtual)\n")
print(f"{src.split('/')[-1]} band {band*1000:g} ms lag {lag*1e6:g} µs start {start}: {n} virtual pulls, {diff} pts differ from the log", file=sys.stderr)
