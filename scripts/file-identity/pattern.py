# pattern.py <420|422|444> <8|10> <full|lim> <out.yuv> [WxH]: 1280x720 unless given, 24 frames of known codes. Top half: 16 flat patches (black, mid, white, then a
# luma and chroma staircase over the whole code range). Bottom half: a full-range ramp that moves 8 px a frame, so a wrong frame also shows.
import array, sys
ch, bits, rng, out = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
W, H = map(int, sys.argv[5].split('x')) if len(sys.argv) > 5 else (1280, 720)
M, s = (1 << bits) - 1, 1 << (bits - 8)
lo, hi = (0, M) if rng == 'full' else (16*s, 235*s)
clo, chi = (0, M) if rng == 'full' else (16*s, 240*s)
mid = 128*s
Y = [lo, (lo+hi+1)//2, hi] + [lo+round((hi-lo)*i/13) for i in range(1, 13)] + [lo]
C = [mid]*3 + [clo+round((chi-clo)*i/13) for i in range(1, 13)] + [mid]
cw, chh, t = (W if ch == '444' else W//2), (H//2 if ch == '420' else H), ('H' if bits > 8 else 'B')
row = lambda v: array.array(t, v).tobytes()
yp = row([Y[x*16//W] for x in range(W)])
cp = row([C[x*16//cw] for x in range(cw)])
cq = row([C[15-x*16//cw] if 3 <= x*16//cw < 15 else mid for x in range(cw)])
with open(out, 'wb') as f:
    for n in range(24):
        r = row([lo+(hi-lo)*((x+8*n) % W)//(W-1) for x in range(W)])
        c = row([clo+(chi-clo)*((x*W//cw+8*n) % W)//(W-1) for x in range(cw)])
        f.write(yp*(H//2)+r*(H//2)+cp*(chh//2)+c*(chh//2)+cq*(chh//2)+c*(chh//2))
