#!/usr/bin/env python3
# Where each Play's virtual-timeline offset settles in an audio-only soak block (rc-soak.py's ao48 blocks; written for the 0.9.6
# rc96-ao48-sdi-2 hold, 2026-12-04). See ao48flip.py for the `[CADENCE] … (virtual)` lines and noteDeckLinkVirtualPull.
# For each Play with over 1.5 s of steady play (the first 0.5 s skipped; a loop wrap restarts the run), the median of pts−clock in ms.
# A Play whose median is near ±f/2 (8.34 ms at 59.94) sits on the half-frame decision edge, where one pull can flip and repeat a frame.
# Prints per block: Plays measured, Plays with |median| > 7.8 ms (at the edge), the largest |pts−clock| seen, and a histogram of the
# medians in 8 bins from −f/2 to +f/2. It counts no holds: use ao48flip.py, or rc-soak-report.py for the gate's count.
# Read-only. Usage: ao48off.py <block.log> [...]
import re, sys, statistics as st
for path in sys.argv[1:]:
    runs = []; cur = None; prev = None; F = None
    for l in open(path, errors="replace"):
        if l.startswith("[TRANSPORT] "):
            if cur: runs.append(cur)
            cur = [] if l.split()[1] == "play" else None
            prev = None; continue
        m = re.match(r"\[CADENCE\] #(\d+) host (\S+) pts (\S+) swapAgo \S+ clock (\S+) \(virtual\)", l)
        if not m or cur is None: continue
        i, p, c = int(m[1]), float(m[3]), float(m[4])
        if prev and i == prev[0] + 1 and c > prev[2] + 1e-4:
            dp = p - prev[1]
            if F is None and 0.01 < dp < 0.05: F = dp
            if dp < -0.5: cur.clear()          # the loop's wrap: start the run again
            elif p != c: cur.append(1000 * (p - c))
        prev = (i, p, c)
    if cur: runs.append(cur)
    half = 1000 * (F or 1001 / 60000) / 2
    steady = [(st.median(o[30:]), max(abs(x) for x in o[30:])) for o in runs if len(o) > 90]
    hist = [0] * 8
    for med, _ in steady: hist[max(0, min(7, int((med + half) / (2 * half / 8))))] += 1
    print(f"{path}: Plays {len(steady)}, at the edge (|median| > 7.8 ms) {sum(abs(m) > 7.8 for m, _ in steady)}, "
          f"max |pts−clock| {max((x for _, x in steady), default=0):.2f} ms, medians −{half:.2f}..+{half:.2f} ms {hist}")
