#!/bin/zsh
# Mutes and dropouts in a soak's 20-min noise segment (criterion 1), via the device-output tracker.
#   zsh scripts/soak/analysis/mutes.sh <audio-hijack.wav> [start-seconds]
# Needs $AUDIBLE_EVENTS_DIR (default $CODE_ROOT/Manifold/fixtures/manifold-audible-events): reference_track.py, its
# venv; and mutes-pitch-ref-1200s.wav in $TEST_SOURCES_DIR (default $CODE_ROOT/Manifold/fixtures/Manifold-Test-Sources).
# Writes the cut, events JSON and track into $SOAK_OUT.
# Hits within ~1 s of either end of the segment are its edges, not mutes.
set -eu
A=${0:A:h}
W=${1:?capture.wav}
AE="${AUDIBLE_EVENTS_DIR:-${CODE_ROOT:-$HOME/Code}/Manifold/fixtures/manifold-audible-events}"
REF="${TEST_SOURCES_DIR:-${CODE_ROOT:-$HOME/Code}/Manifold/fixtures/Manifold-Test-Sources}/mutes-pitch-ref-1200s.wav"
[[ -f "$REF" ]] || { print -u2 "mutes.sh: no reference at $REF (set TEST_SOURCES_DIR)"; exit 1; }
OUT="${SOAK_OUT:-${CODE_ROOT:-$HOME/Code}/_scratch/manifold-soak}"; mkdir -p "$OUT"
PY="$AE/venv/bin/python"
START=${2:-$("$PY" "$A/noise_start.py" "$W")}
B=${W:t:r}
echo "noise segment starts at ${START} s in $W"
ffmpeg -hide_banner -loglevel error -y -ss $((START - 1)) -t 1202 -i "$W" -ac 1 -c:a pcm_f32le "$OUT/$B-noise.wav"
cd "$AE" && "$PY" reference_track.py --ref "$REF" --capture "$OUT/$B-noise.wav" --search 24000 \
  --json "$OUT/$B-events.json" --dump-track "$OUT/$B-track.txt" 2>&1 | grep -E "Hz|: |mute|dropout|splice|NO EVENTS"
