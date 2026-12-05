#!/bin/zsh
# One unattended SRT repro run (README.md, "Local SRT repro"): serve <file.ts> as a local SRT
# listener, then launch Manifold with the DEBUG-only MANIFOLD_DEBUG_DIAL_URL hook (the first window
# dials the URL 2 s after it appears; no bookmark, so no keychain read), Deny the unsigned build's
# license prompt, and wait for the file to end. No keystrokes are sent (CLAUDE.md): the build is
# held by PID, a missing window is opened with an accessibility click on File ▸ New Window of that
# PID, and the build is quit by PID through scripts/manifold-proc.sh. Exits 6 if the build is at the Keychain gate (a denied
# license read with no Keychain-fault grace left; use a team-signed build, scripts/soak/README.md).
#   zsh scripts/soak/repro/run.sh <label> <file.ts>
# Environment (optional):
#   MANIFOLD_APP  the Manifold.app, a DEBUG (Profile) build from this tree. Default: the soak build,
#                 .build-cc/soak-Profile/Build/Products/Profile/Manifold.app, if it exists, else the ordinary
#                 .build-cc/Build/Products/Profile/Manifold.app. The script says which it ran.
#   READRATE      ffmpeg -readrate (default 1 = real time; 0.99997 = content arriving 30 ppm slow)
#   READRATE_CATCHUP  ffmpeg -readrate_catchup after a stall (default: ffmpeg's own, 1.05 × READRATE;
#                 e.g. 20 = the backlog in a burst)
#   PES_PAYLOAD   ffmpeg -pes_payload_size (default 0: one AAC frame per PES where frames exceed
#                 170 bytes; "default" leaves ffmpeg's own packing, several frames per PES)
#   STALLS        induced delivery stalls, "<s after connect>:<ms>" pairs, space-separated
#                 (e.g. "60:100 90:200 120:400"): the sender is SIGSTOPped for <ms>, then resumed.
#                 Each is logged with its wall-clock time to <label>.stalls.log.
#   COPYINKF      1 = keep the non-key packets before the file's first keyframe (ffmpeg -copyinkf), so
#                 a file cut mid-GOP reaches Manifold mid-GOP. ffmpeg's stream copy drops them by
#                 default, which makes every run start on a keyframe (§6.10, Stage 3, the join fixture).
#   LOSS          packet-loss outages, "<s after connect>:<ms>" pairs, space-separated (e.g. "20:300 40:600"):
#                 the session runs through lossrelay.py (Manifold → :9000 relay → :9001 listener), which
#                 drops every packet both ways for <ms>. Logged to <label>.loss.log (§6.10, Stage 4).
#   SOAK_OUT      where <label>.manifold.log / .ffmpeg.log go (default $CODE_ROOT/_scratch/manifold-soak/repro)
# Needs Accessibility for the process running it (the Deny and New Window clicks); osascript fails loudly without it.
set -u
LABEL=$1; FILE=$2
REPO=${0:A:h:h:h:h}
SOAK_BUILD="$REPO/.build-cc/soak-Profile/Build/Products/Profile/Manifold.app"
CC_BUILD="$REPO/.build-cc/Build/Products/Profile/Manifold.app"
if [[ -n "${MANIFOLD_APP:-}" ]]; then APP_BUNDLE="$MANIFOLD_APP"; FROM="MANIFOLD_APP"
elif [[ -d "$SOAK_BUILD" ]]; then APP_BUNDLE="$SOAK_BUILD"; FROM="default (soak build)"
else APP_BUNDLE="$CC_BUILD"; FROM="default (no soak build; the ordinary .build-cc Profile build)"; fi
# Absolute, because `ps` reports the executable exactly as it was exec'd, and both the PID match below and
# manifold-proc.sh's `check` (a build under this repo) compare that path.
APP_BUNDLE="${APP_BUNDLE:A}"
APP="$APP_BUNDLE/Contents/MacOS/Manifold"
[[ -x "$APP" ]] || { echo "build missing: $APP_BUNDLE ($FROM). Looked for $SOAK_BUILD, then $CC_BUILD; or set MANIFOLD_APP"; exit 2; }
echo "build: $APP_BUNDLE — $FROM"
[[ -f "$FILE" ]] || { echo "no such file: $FILE"; exit 2; }
D="${SOAK_OUT:-${CODE_ROOT:-$HOME/Code}/_scratch/manifold-soak}/repro"; mkdir -p "$D"
LOG="$D/$LABEL.manifold.log"; FLOG="$D/$LABEL.ffmpeg.log"
[[ -e "$LOG" ]] && { echo "$LOG already exists — pick another label"; exit 2; }
say_() { echo "$(date +%H:%M:%S) $*"; }
deny() { osascript -e 'tell application "System Events" to if exists process "SecurityAgent" then tell process "SecurityAgent" to click button "Deny" of window 1' >/dev/null 2>&1; }

PROC="$REPO/scripts/manifold-proc.sh"   # quit by pid only; never by name, path or bundle id (CLAUDE.md)
"$PROC" guard || { say_ "the installed /Applications/Manifold.app is running — stop and report"; exit 2; }
pgrep -x Manifold >/dev/null && { say_ "Manifold already running — abort"; exit 2; }
lsof -nP -iUDP:9000 >/dev/null 2>&1 && { say_ "port 9000 busy — abort"; exit 2; }

PORT=9000
if [[ -n "${LOSS:-}" ]]; then
  PORT=9001
  lsof -nP -iUDP:9001 >/dev/null 2>&1 && { say_ "port 9001 busy — abort"; exit 2; }
  python3 -I "${0:A:h}/lossrelay.py" 9000 9001 > "$D/$LABEL.loss.log" 2>&1 &
  RPID=$!
fi

PESOPT="-pes_payload_size ${PES_PAYLOAD:-0}"; [[ ${PES_PAYLOAD:-0} == default ]] && PESOPT=""
CATCHUP=""; [[ -n "${READRATE_CATCHUP:-}" ]] && CATCHUP="-readrate_catchup $READRATE_CATCHUP"
INKF=""; [[ ${COPYINKF:-0} == 1 ]] && INKF="-copyinkf"
say_ "serve $FILE on srt://127.0.0.1:$PORT (listener)${LOSS:+, through the loss relay on 9000}"
ffmpeg -hide_banner -loglevel warning -readrate "${READRATE:-1}" ${=CATCHUP} -i "$FILE" -map 0:v -map 0:a -c copy ${=INKF} ${=PESOPT} -f mpegts \
  "srt://127.0.0.1:$PORT?mode=listener" > "$FLOG" 2>&1 &
FPID=$!
sleep 2

say_ "launch Manifold → $LOG (dials srt://127.0.0.1:9000 once its first window appears)"
# MANIFOLD_LIVE_PROBES=1: [AV-LAG] is off without it (test-hook batch B; scripts/check-log-gates.py).
MANIFOLD_LIVE_PROBES=1 MANIFOLD_DEBUG_DIAL_URL='srt://127.0.0.1:9000' caffeinate -dims "$APP" > "$LOG" 2>&1 &
MPID=$!
# ⚠️ `$!` IS THE BUILD ITSELF, NOT CAFFEINATE'S PARENT. caffeinate runs the utility in its own process and
# forks a caffeinate child to hold the assertion (measured 2026-12-03: `$!` was the utility, caffeinate its
# child). The earlier `pgrep -P $MPID -x Manifold` looked for a Manifold UNDER the build, found none, and the
# run went on with no PID, so the closing quit-by-PID never ran. So: take `$!` once its executable is $APP
# (before exec it is still caffeinate), fall back to a child of that name in case caffeinate ever forks the
# other way, and confirm with manifold-proc.sh `check`. Nothing here matches by name across the system.
APPPID=""
for i in {1..50}; do
  if [[ "$(ps -o comm= -p $MPID 2>/dev/null)" == "$APP" ]]; then APPPID=$MPID
  else
    for c in $(pgrep -P $MPID 2>/dev/null); do [[ "$(ps -o comm= -p $c 2>/dev/null)" == "$APP" ]] && APPPID=$c; done
  fi
  [[ -n "$APPPID" ]] && "$PROC" check "$APPPID" 2>/dev/null && break
  APPPID=""; sleep 0.1
done
if [[ -z "$APPPID" ]]; then
  say_ "could not identify the build's PID within 5 s (launched as pid $MPID: $(ps -o comm= -p $MPID 2>/dev/null || echo exited)) — abort"
  say_ "⚠️ if Manifold is running, quit it by hand: this script quits by PID only and has none"
  kill $FPID 2>/dev/null; exit 1
fi
say_ "build is pid $APPPID"
# Deny license prompts and wait for the app to be up (its first [LICENSE] or any 10 s of life).
for i in {1..40}; do deny; sleep 1; grep -q "\[LICENSE\]" "$LOG" 2>/dev/null && [[ $i -ge 8 ]] && break; done
for i in {1..5}; do deny; sleep 1; done
# A denied read is usable only inside the Keychain-fault grace (docs/BUGS.md, 2026-12-05). Without one the build shows the
# Keychain gate and nothing in the window works: stop now, with the reason, rather than run against a gated window.
# A team-signed build reads without a prompt and never hits this (scripts/soak/README.md).
gated() {
  grep -q "KEYCHAIN GATE:" "$LOG" 2>/dev/null || return 1
  say_ "STOP: the build is at the Keychain gate ($(grep -m1 -o 'KEYCHAIN GATE:.*' "$LOG")). Use a team-signed build (scripts/soak/README.md)."
  kill $FPID 2>/dev/null; "$PROC" quit "$APPPID" --timeout 15; "$PROC" guard; exit 6
}
gated
# A launch after a forced quit can restore with no window, and the dial fires from the first window's
# appearance. Open one by an accessibility click on this PID's File ▸ New Window: no keystroke.
for i in {1..3}; do
  n=$(osascript -e "tell application \"System Events\" to tell (first process whose unix id is $APPPID) to count windows" 2>/dev/null)
  [[ ${n:-0} -gt 0 ]] && break
  say_ "no window — File ▸ New Window"
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $APPPID) to click menu item \"New Window\" of menu 1 of menu bar item \"File\" of menu bar 1" >/dev/null 2>&1
  sleep 3
done

# The hook dials once: no retry. Wait up to 60 s for the transport, denying any re-prompt meanwhile.
up=0
for i in {1..60}; do deny; sleep 1; gated; grep -q "\[SRT\] transport up" "$LOG" && { up=1; break; }; done
[[ $up == 1 ]] || { say_ "no SRT connect — abort"; kill $FPID 2>/dev/null; [[ -n "$APPPID" ]] && "$PROC" quit "$APPPID" --timeout 15; exit 1; }
say_ "connected"

if [[ -n "${STALLS:-}" ]]; then
  SLOG="$D/$LABEL.stalls.log"
  ( t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    for pair in ${=STALLS}; do
      at=${pair%%:*}; ms=${pair##*:}
      perl -MTime::HiRes=time,sleep -e "my \$d=$t0+$at-time; sleep(\$d) if \$d>0"
      kill -STOP $FPID 2>/dev/null || break
      perl -MTime::HiRes=sleep -e "sleep($ms/1000)"
      kill -CONT $FPID
      echo "$(perl -MPOSIX=strftime -MTime::HiRes=time -e '$t=time; printf "%s.%03d", strftime("%H:%M:%S",localtime $t), ($t-int $t)*1000') stalled ${ms} ms (resumed), +${at}s" >> "$SLOG"
    done ) &
fi

if [[ -n "${LOSS:-}" ]]; then
  ( t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    for pair in ${=LOSS}; do
      at=${pair%%:*}; ms=${pair##*:}
      perl -MTime::HiRes=time,sleep -e "my \$d=$t0+$at-time; sleep(\$d) if \$d>0"
      kill -USR1 $RPID 2>/dev/null || break
      perl -MTime::HiRes=sleep -e "sleep($ms/1000)"
      kill -USR2 $RPID
      echo "+${at}s requested ${ms} ms" >> "$D/$LABEL.loss.log"
    done ) &
fi

# Keep denying license re-prompts until the file ends.
while kill -0 $FPID 2>/dev/null; do deny; gated; sleep 5; done
say_ "ffmpeg ended ($(tail -1 "$FLOG" 2>/dev/null))"
sleep 20
if [[ -n "$APPPID" ]]; then
  "$PROC" quit "$APPPID" --timeout 15 || { kill -0 "$APPPID" 2>/dev/null && { say_ "quit timed out — TERM to pid $APPPID only"; kill -TERM "$APPPID"; }; }
fi
[[ -n "${RPID:-}" ]] && { kill -TERM $RPID 2>/dev/null; sleep 1; }
"$PROC" guard || say_ "⚠️ the installed /Applications/Manifold.app is running after the run — not touched; report it"
say_ "done: $(grep -c '\[AV-LAG\]' "$LOG") [AV-LAG] lines"
