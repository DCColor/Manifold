#!/usr/bin/env python3
"""Compress the Help guides' screenshots in place: the repo's single source for how guide PNGs are shrunk.

    python3 scripts/compress-guide-images.py [--force] [file.png | folder ...]

With no arguments it does docs/manual/images and docs/guides/images. Rerun it after adding or retaking any screenshot.

INTERPRETER. The python3 on PATH that has Pillow: on the build Mac that is Homebrew's python3, not /usr/bin/python3.
Pillow (and ffmpeg on PATH) are needed for AUTHORING ONLY, when images change. They are NOT build dependencies: the
Xcode "Bundle the guides" phase runs scripts/guide/build_guide.py on /usr/bin/python3 with the stdlib and only copies
the PNGs this script wrote. Nothing is installed by this script; if either tool is missing it stops and says so.

WHAT IT DOES TO EACH PNG (decided 2026-12-10, from trials in ~/Code/_scratch/manifold-pngs):
  1. Width cap: wider than 1288 px → Lanczos down to 1288 px wide, aspect kept. 1288 is twice the guide's 644 CSS px
     text column (guide.css: 46em at 14px), so on Retina nothing visible is lost. A narrower file keeps its size.
  2. Hybrid 256-color palette, partial alpha kept:
       * opaque pixels: ffmpeg palettegen (stats_mode=full) + paletteuse dither=sierra2_4a, in up to 224 colors
         (256 when the image has no transparency);
       * semi-transparent pixels (the anti-aliased rims of rounded menus and popovers, often colored): up to 31 RGBA
         palette entries, Pillow FASTOCTREE, no dither;
       * fully transparent pixels: 1 entry.
     ffmpeg alone keeps transparency only fully on or fully off, and that makes the rims jagged on the light page.
  3. Color chunks copied RAW from the original (iCCP, sRGB, gAMA, cHRM), so the embedded ICC profile is byte-identical,
     and a file without one gets none. The screenshots carry Apple's "Generic RGB Profile": dropping it makes WebKit
     read the pixels as sRGB and shifts their tones. EXIF, pHYs, tIME and text chunks are dropped (no file has an
     EXIF orientation; WebKit ignores pHYs).
  4. A tEXt chunk  Manifold-Compressed=v1  marks the file, and a marked file is skipped, so a rerun never quantizes
     twice. --force quantizes marked files again (each pass loses a little: use it only to change the method).
     If a file at its own width would come out larger than it went in, its pixels are kept as they are and only the
     marker is added.
File names never change (an @2x file stays @2x). sips is never used: its "lossless" re-encode made these files larger.
"""
import argparse, os, shutil, struct, subprocess, sys, tempfile, zlib

MAX_WIDTH = 1288
MARK_KEY, MARK_VALUE = b"Manifold-Compressed", b"v1"
COLOR_CHUNKS = (b"iCCP", b"sRGB", b"gAMA", b"cHRM")
PNG_SIG = b"\x89PNG\r\n\x1a\n"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_DIRS = [os.path.join(ROOT, "docs", "manual", "images"), os.path.join(ROOT, "docs", "guides", "images")]

try:
    from PIL import Image
except ImportError:
    sys.exit(f"error: Pillow is not importable by {sys.executable}. Run this with the python3 that has Pillow "
             "(Homebrew's on the build Mac). Pillow is for authoring only; do not install anything system-wide for it.")
FFMPEG = shutil.which("ffmpeg")
if not FFMPEG:
    sys.exit("error: ffmpeg is not on PATH; it does the palette quantization. Nothing was changed.")


def chunks(data):
    """[(type, raw chunk bytes incl. length and CRC)] of a PNG, or raise ValueError."""
    if data[:8] != PNG_SIG:
        raise ValueError("not a PNG")
    out, i = [], 8
    while i < len(data):
        n, t = struct.unpack(">I4s", data[i:i + 8])
        out.append((t, data[i:i + 12 + n]))
        i += 12 + n
        if t == b"IEND":
            break
    return out


def is_marked(cs):
    return any(t == b"tEXt" and raw[8:-4] == MARK_KEY + b"\0" + MARK_VALUE for t, raw in cs)


def make_chunk(t, body):
    return struct.pack(">I", len(body)) + t + body + struct.pack(">I", zlib.crc32(t + body) & 0xFFFFFFFF)


def splice(png, extra):
    """png with the raw chunks in `extra` inserted right after IHDR (before PLTE and IDAT, as color chunks must be),
    and any color or text chunk already in png removed."""
    cs = chunks(png)
    drop = COLOR_CHUNKS + (b"tEXt", b"zTXt", b"iTXt")
    body = b"".join(raw for t, raw in cs[1:] if t not in drop)
    return PNG_SIG + cs[0][1] + b"".join(extra) + body


def pixels(im):
    """The image's pixel values as a list (get_flattened_data from Pillow 12; getdata before it)."""
    return list(im.get_flattened_data() if hasattr(im, "get_flattened_data") else im.getdata())


def quantize(im, tmpdir):
    """RGBA image → bytes of an indexed PNG (no color or text chunks), by the hybrid method above."""
    A = pixels(im.getchannel("A"))
    rim = [i for i, a in enumerate(A) if 0 < a < 255]
    clear = any(a == 0 for a in A)
    ncol = 256 - (1 if clear else 0) - (31 if rim else 0)
    src, dst = os.path.join(tmpdir, "in.png"), os.path.join(tmpdir, "out.png")
    im.save(src, "PNG")
    r = subprocess.run([FFMPEG, "-v", "error", "-y", "-i", src, "-lavfi",
                        f"format=rgb24,split[a][b];[a]palettegen=max_colors={ncol}:reserve_transparent=0:stats_mode=full[p];"
                        f"[b][p]paletteuse=dither=sierra2_4a", "-frames:v", "1", "-update", "1", dst],
                       capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"ffmpeg failed: {r.stderr.strip()}")
    q = Image.open(dst)
    q.load()
    if q.mode != "P":
        raise RuntimeError(f"ffmpeg wrote mode {q.mode}, expected an indexed image")
    pal = q.getpalette()[:3 * ncol]
    pal += [0] * (3 * ncol - len(pal))
    idx = pixels(q)
    alpha = [255] * ncol
    if rim:
        px = pixels(im)
        rp = Image.new("RGBA", (len(rim), 1))
        rp.putdata([px[i] for i in rim])
        rq = rp.quantize(31, method=Image.Quantize.FASTOCTREE, dither=Image.Dither.NONE)
        rpal = rq.getpalette(rawmode="RGBA")[:4 * 31]
        rpal += [0] * (4 * 31 - len(rpal))
        for k in range(31):
            pal += rpal[4 * k:4 * k + 3]
            alpha.append(rpal[4 * k + 3])
        for i, k in zip(rim, pixels(rq)):
            idx[i] = ncol + k
    if clear:
        t = len(alpha)
        pal += [0, 0, 0]
        alpha.append(0)
        for i, a in enumerate(A):
            if a == 0:
                idx[i] = t
    out = Image.new("P", im.size)
    out.putpalette(pal)
    out.putdata(idx)
    kw = {"transparency": bytes(alpha)} if (rim or clear) else {}
    out.save(dst, "PNG", optimize=True, **kw)
    with open(dst, "rb") as f:
        return f.read()


def process(path, force):
    """(status, old bytes, new bytes, old size, new size). Writes the file in place unless skipped."""
    with open(path, "rb") as f:
        data = f.read()
    cs = chunks(data)
    im = Image.open(path)
    old_size = im.size
    if is_marked(cs) and not force:
        return "skip", len(data), len(data), old_size, old_size
    color = [raw for t, raw in cs if t in COLOR_CHUNKS]
    mark = make_chunk(b"tEXt", MARK_KEY + b"\0" + MARK_VALUE)
    im = im.convert("RGBA")
    w, h = im.size
    if w > MAX_WIDTH:
        im = im.resize((MAX_WIDTH, round(h * MAX_WIDTH / w)), Image.LANCZOS)  # Pillow premultiplies alpha to resize
    with tempfile.TemporaryDirectory() as tmp:
        new = splice(quantize(im, tmp), color + [mark])
    status = "done"
    if im.size == old_size and len(new) >= len(data):
        new = splice(data, color + [mark])    # quantizing would not shrink it: same pixels, marker added
        status = "kept"
    tmp_path = path + ".compress-tmp"
    with open(tmp_path, "wb") as f:
        f.write(new)
    os.replace(tmp_path, path)
    return status, len(data), len(new), old_size, im.size


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("paths", nargs="*", help="PNG files or folders (default: docs/manual/images docs/guides/images)")
    ap.add_argument("--force", action="store_true", help="quantize files that already carry the marker again")
    args = ap.parse_args()
    files = []
    for p in args.paths or DEFAULT_DIRS:
        if os.path.isdir(p):
            files += sorted(os.path.join(p, n) for n in os.listdir(p) if n.lower().endswith(".png"))
        elif os.path.isfile(p):
            files.append(p)
        else:
            sys.exit(f"error: no such file or folder: {p}")
    if not files:
        sys.exit("error: no PNG files found")
    tot_old = tot_new = 0
    counts = {"done": 0, "kept": 0, "skip": 0}
    for p in files:
        try:
            st, ob, nb, (ow, oh), (nw, nh) = process(p, args.force)
        except (ValueError, RuntimeError, OSError) as e:
            sys.exit(f"error: {os.path.relpath(p, ROOT)}: {e}")
        counts[st] += 1
        tot_old += ob
        tot_new += nb
        print(f"{st:4}  {os.path.relpath(p, ROOT):55} {ob:>9} → {nb:>9} B   {ow}×{oh} → {nw}×{nh}")
    print(f"total: {len(files)} file(s), {counts['done']} compressed, {counts['kept']} kept (marker only), "
          f"{counts['skip']} skipped (already marked); {tot_old / 1e6:.2f} MB → {tot_new / 1e6:.2f} MB")


if __name__ == "__main__":
    main()
