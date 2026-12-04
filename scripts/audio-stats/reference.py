#!/usr/bin/env python3
"""The reference for Manifold's audio stats (docs/AUDIO_STATS_PLAN.md §9.1): FFmpeg's astats, one run per audio track.

    python3 -I scripts/audio-stats/reference.py <file>         JSON on stdout
    FFMPEG=/path/to/ffmpeg python3 -I ...                       default: the ffmpeg on PATH

Output:
    {"ffmpeg": "<path>", "version": "<first line of -version>",
     "tracks": [{"codec": "pcm_s24le", "layout": "5.1",
                 "channels": [{"name": "FL", "peak_db": -18.06, "rms_db": -21.07}, ...]}, ...]}

`peak_db` and `rms_db` are null for −∞ (an all-zero channel); JSON has no infinity. A track ffmpeg cannot measure has
"error" instead of "channels". The file is only read, and its name is not printed: the caller has it.

`name` is FFmpeg's name for astats channel n: the n-th entry of the stream's layout in `ffmpeg -layouts` (5.1 is
FL+FR+FC+LFE+BL+BR). Absent when the layout is not a named one ("4 channels"). A decoder can deliver the same channels in
another order (Apple's AAC 5.1 is C L R Ls Rs LFE), so a caller matches channels by name where it has one.

⚠️ CHANNELS ARE MATCHED BY THE NUMBER astats PRINTS ("Channel: n"), NEVER BY POSITION. Positional parsing is what
reversed Flip's channel labels (Flip electron/ffmpeg.js, parseChannelLevels).

⚠️ `aformat=sample_fmts=dblp` PINS astats TO DOUBLE PRECISION. Without it, astats takes the decoder's own format today
(measured 2026-12-04: a −118 dBFS 24-bit tone reads the same either way), but nothing would stop a future build from
negotiating s16 for the null muxer, which would put the reference's floor at the −90 dBFS silence threshold.
"""

import json
import os
import re
import shutil
import subprocess
import sys

AF = "aformat=sample_fmts=dblp,astats=measure_perchannel=Peak_level+RMS_level:measure_overall=none"


def ffmpeg_path():
    p = os.environ.get("FFMPEG") or shutil.which("ffmpeg")
    if not p:
        sys.exit("reference.py: no ffmpeg on PATH")
    return p


def audio_streams(ff, path):
    """(codec, layout name) of each audio stream, in audio-stream order (what -map 0:a:n counts)."""
    err = subprocess.run([ff, "-hide_banner", "-i", path], capture_output=True, text=True).stderr
    streams = []
    for line in err.splitlines():
        if line.lstrip().startswith("Output") or "Stream mapping" in line:
            break
        m = re.match(r"\s*Stream #0:\d+[^:]*: Audio: (\w+).*?, \d+ Hz, ([^,]+),", line)
        if m:
            streams.append((m.group(1), m.group(2).strip()))
    return streams


def layouts(ff):
    """Standard layout name → its channel names, from `ffmpeg -layouts`."""
    out = subprocess.run([ff, "-hide_banner", "-layouts"], capture_output=True, text=True).stdout
    table, standard = {}, False
    for line in out.splitlines():
        if line.startswith("Standard channel layouts"):
            standard = True
            continue
        parts = line.split()
        if standard and len(parts) == 2 and parts[0] != "NAME":
            table[parts[0]] = parts[1].split("+")
    return table


def db(v):
    return None if v in ("-inf", "inf", "nan") else float(v)


def measure(ff, path, n):
    r = subprocess.run([ff, "-hide_banner", "-nostats", "-i", path, "-map", f"0:a:{n}", "-af", AF, "-f", "null", "-"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return None, r.stderr.strip().splitlines()[-1] if r.stderr.strip() else f"exit {r.returncode}"
    found = {}
    current = None
    for line in r.stderr.splitlines():
        if "Parsed_astats" not in line:
            continue
        body = line.split("]", 1)[1].strip()
        m = re.match(r"Channel: (\d+)$", body)
        if m:
            current = int(m.group(1))
            found[current] = {}
            continue
        m = re.match(r"(Peak|RMS) level dB: (\S+)$", body)
        if m and current is not None:
            found[current]["peak_db" if m.group(1) == "Peak" else "rms_db"] = db(m.group(2))
    if not found:
        return None, "astats printed no channels"
    count = max(found)
    if sorted(found) != list(range(1, count + 1)) or any(len(found[c]) != 2 for c in found):
        return None, "astats output incomplete"
    return [found[c] for c in range(1, count + 1)], None


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    path = sys.argv[1]
    ff = ffmpeg_path()
    version = subprocess.run([ff, "-version"], capture_output=True, text=True).stdout.splitlines()[0]
    table = layouts(ff)
    tracks = []
    for n, (codec, layout) in enumerate(audio_streams(ff, path)):
        channels, error = measure(ff, path, n)
        if not channels:
            tracks.append({"codec": codec, "layout": layout, "error": error})
            continue
        names = table.get(layout)
        m = re.match(r"\d+ channels \(([A-Z0-9+]+)\)$", layout)   # a custom layout: "6 channels (FL+FC+FR+SL+SR+LFE)"
        if names is None and m:
            names = m.group(1).split("+")
        if names and len(names) == len(channels):
            for c, name in zip(channels, names):
                c["name"] = name
        tracks.append({"codec": codec, "layout": layout, "channels": channels})
    json.dump({"ffmpeg": ff, "version": version, "tracks": tracks}, sys.stdout, indent=1)
    print()


if __name__ == "__main__":
    main()
