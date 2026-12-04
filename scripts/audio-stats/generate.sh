#!/bin/zsh
#
#  generate.sh — the audio stats fixtures (docs/AUDIO_STATS_PLAN.md §9.2). Synthetic: every sound is FFmpeg's
#  `aevalsrc` or `anoisesrc` and every picture `testsrc2`, so no media goes in, and every expected number is known in
#  closed form as well as from astats.
#
#  USAGE
#      zsh scripts/audio-stats/generate.sh            writes $CODE_ROOT/Manifold/fixtures/audio-stats (CODE_ROOT: ~/Code)
#      FIXTURES_DIR=/some/dir zsh scripts/audio-stats/generate.sh
#      FFMPEG=/path/to/ffmpeg ...                    default: the ffmpeg on PATH, resolved once and printed
#
#  Writes README.txt beside the files with the ffmpeg version and every command, as fixtures/chapters/ does.
#
#  Levels are dBFS peak, as amplitudes 10^(dB/20) of a sine whose crest sample is sampled exactly (1 kHz at 48 kHz:
#  n = 12 is sin(π/2)), so a sine's expected peak is its stated level, quantized only by the sample format.
#
#  ⚠️ THE NAMES SAY WHAT WAS ASKED FOR; THE TAGS AND astats ARE THE TRUTH (CLAUDE.md, test media). The tests compare with
#  astats, never with these names.

set -eu

CODE_ROOT="${CODE_ROOT:-$HOME/Code}"
OUT="${FIXTURES_DIR:-$CODE_ROOT/Manifold/fixtures/audio-stats}"
FFMPEG="${FFMPEG:-$(command -v ffmpeg)}"
[[ -x "$FFMPEG" ]] || { print -u2 "no ffmpeg on PATH"; exit 1 }
SR=48000
D=3                      # seconds of audio
README="$OUT/README.txt"

mkdir -p "$OUT"
: > "$README.tmp"
note() { print -r -- "$*" >> "$README.tmp" }
run() {
    # The command as run, paths shortened to $OUT, into the README.
    note "  ffmpeg ${(j: :)${(q-)@}//$OUT/\$OUT}"
    "$FFMPEG" -hide_banner -loglevel error -y "$@"
}

# A sine of peak `db` dBFS at `f` Hz, as an aevalsrc expression.
sine() { print -r -- "pow(10,$1/20)*sin(2*PI*${2:-1000}*t)" }
# One aevalsrc of one channel per expression, `|`-joined, `d` seconds.
ev() { local d=$1; shift; print -r -- "aevalsrc=exprs='${(j:|:)@}':s=$SR:d=$d" }

# Small pictures: DNxHR LB for the libav route (MXF, and a DNx .mov), ProRes Proxy and H.264 for AVFoundation.
VID_DNX=(-f lavfi -i "testsrc2=s=256x144:r=25:d=$D")
DNX=(-c:v dnxhd -profile:v dnxhr_lb -pix_fmt yuv422p)
PRORES=(-c:v prores_ks -profile:v proxy -pix_fmt yuv422p10le)

note "Audio stats fixtures (Manifold docs/AUDIO_STATS_PLAN.md §9.2), generated $(date '+%Y-%m-%d %H:%M')."
note "Binary: $FFMPEG, \"$("$FFMPEG" -version | head -1)\""
note "Generator: scripts/audio-stats/generate.sh. Synthetic only. The tests compare every number with astats."
note ""

# ── S1: MXF, one mono track at −12 dBFS ────────────────────────────────────────────────────────────────────────────
note "S1 s1-mxf-mono.mxf — DNxHR LB + 1 mono pcm_s24le track, sine −12 dBFS"
run "${VID_DNX[@]}" -f lavfi -i "$(ev $D "$(sine -12)")" -map 0 -map 1 "${DNX[@]}" -c:a pcm_s24le "$OUT/s1-mxf-mono.mxf"

# ── S2: MXF, 16 mono tracks, one level each ────────────────────────────────────────────────────────────────────────
#  1 −0.1   2 −6   3 −18   4 −30   5 −60   6 −89 (Present)   7 −91 (Silent)   8 −120 (Silent)   9 all zero
# 10 full-scale square, both rails (−1.0 is exact in s24; +1.0 clips to 8388607/8388608)   11 one −20 dBFS sample in zeros
# 12 white noise 0.5   13 pink noise 0.1   14 sine −40 at 100 Hz   15 DC 0.25 (−12.04 peak and RMS)   16 sine −3 at 997 Hz
S2=(
    "$(sine -0.1)" "$(sine -6)" "$(sine -18)" "$(sine -30)" "$(sine -60)" "$(sine -89)" "$(sine -91)" "$(sine -120)"
    "0" "if(lt(mod(n,48),24),1,-1)" "if(eq(n,72000),0.1,0)" "" "" "$(sine -40 100)" "0.25" "$(sine -3 997)"
)
note ""
note "S2 s2-mxf-16mono.mxf — DNxHR LB + 16 mono pcm_s24le tracks:"
note "  1 −0.1  2 −6  3 −18  4 −30  5 −60  6 −89  7 −91  8 −120  9 zero  10 square ±1  11 one 0.1 sample at n=72000"
note "  12 white noise 0.5 (seed 1)  13 pink noise 0.1 (seed 2)  14 sine −40 @100 Hz  15 DC 0.25  16 sine −3 @997 Hz"
inputs=() maps=()
for (( i = 1; i <= 16; i++ )); do
    case $i in
        12) inputs+=(-f lavfi -i "anoisesrc=c=white:a=0.5:seed=1:r=$SR:d=$D") ;;
        13) inputs+=(-f lavfi -i "anoisesrc=c=pink:a=0.1:seed=2:r=$SR:d=$D") ;;
        *)  inputs+=(-f lavfi -i "$(ev $D "${S2[$i]}")") ;;
    esac
    maps+=(-map $i)
done
run "${VID_DNX[@]}" "${inputs[@]}" -map 0 "${maps[@]}" "${DNX[@]}" -c:a pcm_s24le "$OUT/s2-mxf-16mono.mxf"

# ── S3: MXF, one 8-channel track ───────────────────────────────────────────────────────────────────────────────────
note ""
note "S3 s3-mxf-8ch.mxf — DNxHR LB + one 8-channel pcm_s24le track:"
note "  ch1 −6  ch2 −12  ch3 zero  ch4 −24  ch5 −91 (Silent)  ch6 −36 @440 Hz  ch7 one 0.5 sample at n=1000  ch8 −1 @60 Hz"
run "${VID_DNX[@]}" -f lavfi -i "$(ev $D "$(sine -6)" "$(sine -12)" 0 "$(sine -24)" "$(sine -91)" "$(sine -36 440)" \
        "if(eq(n,1000),-0.5,0)" "$(sine -1 60)"),aformat=channel_layouts=7.1" \
    -map 0 -map 1 "${DNX[@]}" -c:a pcm_s24le "$OUT/s3-mxf-8ch.mxf"

# ── S4: MXF, four stereo tracks ────────────────────────────────────────────────────────────────────────────────────
note ""
note "S4 s4-mxf-4stereo.mxf — DNxHR LB + 4 stereo pcm_s24le tracks: (−10,−20) (zero,−30) (−50,zero) (−91,−80)"
run "${VID_DNX[@]}" \
    -f lavfi -i "$(ev $D "$(sine -10)" "$(sine -20)")" -f lavfi -i "$(ev $D 0 "$(sine -30)")" \
    -f lavfi -i "$(ev $D "$(sine -50)" 0)" -f lavfi -i "$(ev $D "$(sine -91)" "$(sine -80)")" \
    -map 0 -map 1 -map 2 -map 3 -map 4 "${DNX[@]}" -c:a pcm_s24le "$OUT/s4-mxf-4stereo.mxf"

# ── S5: DNxHR .mov (the libav route for a .mov), PCM and AAC ───────────────────────────────────────────────────────
note ""
note "S5 s5-dnx-mov.mov — DNxHR LB + stereo pcm_s24le (−6,−18) + mono pcm_s16le (−24) + stereo AAC 256k (−12,−20)"
run "${VID_DNX[@]}" -f lavfi -i "$(ev $D "$(sine -6)" "$(sine -18)")" -f lavfi -i "$(ev $D "$(sine -24)")" \
    -f lavfi -i "$(ev $D "$(sine -12 440)" "$(sine -20 880)")" \
    -map 0 -map 1 -map 2 -map 3 "${DNX[@]}" -c:a:0 pcm_s24le -c:a:1 pcm_s16le -c:a:2 aac -b:a:2 256k "$OUT/s5-dnx-mov.mov"

# ── S6: ProRes .mov, 16-bit, the dither edge ───────────────────────────────────────────────────────────────────────
note ""
note "S6 s6-prores-dither16.mov — ProRes Proxy + one 3-channel pcm_s16le track: ±1 LSB (−90.31, Silent), ±2 LSB (−84.29, Present), sine −20"
run -f lavfi -i "testsrc2=s=256x144:r=25:d=$D" \
    -f lavfi -i "$(ev $D "if(mod(n,2),1,-1)/32768" "if(mod(n,2),2,-2)/32768" "$(sine -20)")" \
    -map 0 -map 1 "${PRORES[@]}" -c:a pcm_s16le "$OUT/s6-prores-dither16.mov"

# ── S7: H.264 .mp4, AAC 5.1 ────────────────────────────────────────────────────────────────────────────────────────
note ""
note "S7 s7-h264-aac51.mp4 — H.264 + AAC 5.1 384k: L −6 @440, R −12 @550, C −18 @660, LFE −24 @60, Ls zero, Rs −30 @880"
run -f lavfi -i "testsrc2=s=256x144:r=25:d=$D" \
    -f lavfi -i "$(ev $D "$(sine -6 440)" "$(sine -12 550)" "$(sine -18 660)" "$(sine -24 60)" 0 "$(sine -30 880)"),aformat=channel_layouts=5.1" \
    -map 0 -map 1 -c:v libx264 -pix_fmt yuv420p -c:a aac -b:a 384k "$OUT/s7-h264-aac51.mp4"

# ── S8: float WAV over full scale ──────────────────────────────────────────────────────────────────────────────────
note ""
note "S8 s8-float-over.wav — stereo pcm_f32le: sine +3 dBFS, sine −6"
run -f lavfi -i "$(ev $D "$(sine 3)" "$(sine -6)")" -c:a pcm_f32le "$OUT/s8-float-over.wav"

# ── S9: 20 ms, both routes ─────────────────────────────────────────────────────────────────────────────────────────
note ""
note "S9 s9-short.wav, s9-short.mxf — 20 ms of stereo sine (−6, −12); the MXF has one 40 ms picture"
run -f lavfi -i "$(ev 0.02 "$(sine -6)" "$(sine -12)")" -c:a pcm_s24le "$OUT/s9-short.wav"
run -f lavfi -i "testsrc2=s=256x144:r=25:d=0.04" -f lavfi -i "$(ev 0.02 "$(sine -6)" "$(sine -12)")" \
    -map 0 -map 1 "${DNX[@]}" -c:a pcm_s24le "$OUT/s9-short.mxf"

# ── S10: a track the vendored libav cannot decode, beside ones it can ──────────────────────────────────────────────
note ""
note "S10 s10-dnx-undecodable.mov — DNxHR LB + stereo pcm_s24le (−6,−12) + stereo AC-3 (−10,−20) + mono pcm_s32be (−18)"
note "    The vendored libav has no ac3 or pcm_s32be decoder (scripts/build_ffmpeg.sh), so tracks 2 and 3 are 'Can't measure'."
run "${VID_DNX[@]}" -f lavfi -i "$(ev $D "$(sine -6)" "$(sine -12)")" -f lavfi -i "$(ev $D "$(sine -10)" "$(sine -20)")" \
    -f lavfi -i "$(ev $D "$(sine -18)")" \
    -map 0 -map 1 -map 2 -map 3 "${DNX[@]}" -c:a:0 pcm_s24le -c:a:1 ac3 -c:a:2 pcm_s32be "$OUT/s10-dnx-undecodable.mov"

# ── S11: a layout that names a channel twice ──────────────────────────────────────────────────────────────────────
note ""
note "S11 s11-dup-label.mov — audio only, one 3-channel pcm_s24le track declared FR+FC+FR: −6, −20, zero"
note "    A real .mov does this. Asked for that layout, Apple's reader mapped by label and copied"
note "    channel 1 into channel 3 (S3, 2026-12-04); channel 3 must read −∞."
run -f lavfi -i "$(ev $D "$(sine -6)" "$(sine -20)" 0)" -af "channelmap=map=0|1|2:channel_layout=FR+FC+FR" \
    -c:a pcm_s24le "$OUT/s11-dup-label.mov"

mv "$README.tmp" "$README"
print "wrote $(ls "$OUT" | grep -vc README) fixtures to $OUT"
