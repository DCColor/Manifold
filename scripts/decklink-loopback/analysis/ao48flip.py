#!/usr/bin/env python3
# Virtual-timeline steps in an audio-only soak block (rc-soak.py's ao48 blocks; written for the 0.9.6 rc96-ao48-sdi-2 hold, 2026-12-04).
# An audio-only file on SDI has no video pts: each card slot is handed a pts on a virtual timeline by noteDeckLinkVirtualPull
# (App/MetalVideoRenderer.swift), logged as `[CADENCE] #N host H pts P swapAgo 0.000 clock C (virtual)` under MANIFOLD_DECKLINK_CADENCE_LOG.
# While playing, consecutive slots should step pts by exactly one frame. Every other step is listed, with pts−clock before and after, and a
# class:
#   wrap     the loop's wrap at the end of the file (pts within 0.5 s of the file's length). rc-soak-report.py does not count these.
#   start    within EXCL s after a Play (rc-soak-report.py's EXCL). A Play that starts on the half-frame edge flips here.
#   mid-run  anything else. rc-soak-report.py counts these as holds or skips; the 0.9.6 night had one (Manifold-BUILD.md, 0.9.6 result).
# A pts−clock offset that crosses ±f/2 (8.34 ms at 59.94) is the half-frame decision edge in noteDeckLinkVirtualPull flipping.
# Also counted, apart: Plays whose first timed pull steps back from the paused frame (a run that starts at anchor − f and then sits
# on the −f skip edge; 1.0 build 34, rc100-ao48-sdi-1; docs/BUGS.md, "an audio-only file on SDI can start a Play one virtual frame
# behind"). That step follows an untimed pull, so it is not among the steps above.
# Read-only. Usage: ao48flip.py <block.log> [...]   (each log's sibling <block>.json gives the file's length; 1920 s if it is missing)
import json, os, re, sys
EXCL = 1.0
for path in sys.argv[1:]:
    try: length = float(json.load(open(path[:-4] + ".json"))["length"])
    except (OSError, KeyError, ValueError): length = 1920.0
    prev = None; playing = False; play_h = None; F = None; out = []; back = []; last = None   # last: the pull before, across transport lines
    for l in open(path, errors="replace"):
        if l.startswith("[TRANSPORT] "):
            k = l.split()[1]; playing = k == "play" or (playing and k not in ("pause", "seek", "loop", "done"))
            if k == "play": play_h = float(re.search(r"host (\S+)", l)[1])
            prev = None; continue
        m = re.match(r"\[CADENCE\] #(\d+) host (\S+) pts (\S+) swapAgo \S+ clock (\S+) \(virtual\)", l)
        if not m: continue
        i, h, p, c = int(m[1]), float(m[2]), float(m[3]), float(m[4]); o = 1000 * (p - c)
        if playing and last and i == last[0] + 1 and last[2] == last[3] and p != c and last[2] - 0.1 < p < last[2] - 1e-6:   # not a wrap
            back.append(f"  BACK at Play host {h:.3f} ({h - play_h:6.3f} s after Play) pts {last[2]:.6f} → {p:.6f}, pts−clock {o:+.2f} ms")
        last = (i, h, p, c)
        if playing and prev and i == prev[0] + 1 and prev[2] != prev[3] and p != c:
            dp = p - prev[2]
            if F is None and 0.01 < dp < 0.05: F = dp   # the frame step, from the first clean one
            if F and abs(dp - F) > 1e-4 and abs(dp) < 0.1:
                kind = "HOLD" if abs(dp) < 1e-6 else "SKIP" if dp > F else "BACK"
                cls = "wrap" if prev[2] >= length - 0.5 else "start" if h - play_h <= EXCL else "mid-run"
                out.append(f"  {kind} {cls:7} host {h:.3f} ({h - play_h:6.3f} s after Play) pts {prev[2]:.6f} step {1000*dp:+.2f} ms, "
                           f"pts−clock {prev[4]:+.2f} → {o:+.2f} ms")
        prev = (i, h, p, c, o)
    mid = sum("mid-run" in x for x in out)
    print(f"{path}: {len(out)} steps other than one frame while playing, {mid} mid-run; {len(back)} Plays start one frame or more back")
    print("\n".join(out + back))
