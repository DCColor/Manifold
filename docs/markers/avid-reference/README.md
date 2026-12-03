# Avid Media Composer marker reference (reduced)

Reduced copies of a Media Composer 25.12.2 marker export (4 one-frame markers on TC1, V1, V2, A1), made 2026-11-25
for docs/MARKER_EXPORT_PLAN.md §10 (decision P1, §14). The originals stay outside the repo in
`~/Code/Manifold/fixtures/markers/avid/` and are never committed, nor are the AAF and screenshot beside them (§13).

| File | From | Changed |
|---|---|---|
| `avid-mc25.12.txt` | `AVID MARKERS TEXT.txt` | The Avid login → `editor` (same length). Otherwise byte for byte: tabs, trailing spaces, LF |
| `avid-mc25.12.xml` | `AVID MARKERS XML.xml` | The login → `editor`; each `_ATN_CRM_ID` → the same shape, its machine-specific part replaced by a counter and zeros. Otherwise byte for byte: `//`, `/13`, attribute order, envelope, LF |

Both files keep their original sizes (173 and 15 412 bytes). Comments are the track names Joey typed; timestamps are
kept.

## How they were made

Run from the repo root, on the originals read-only:

```sh
set -e
SRC="$HOME/Code/Manifold/fixtures/markers/avid"
OUT="docs/markers/avid-reference"
LOGIN="<the login in the originals>"   # not recorded here
sed "s/$LOGIN/editor/g" "$SRC/AVID MARKERS TEXT.txt" > "$OUT/avid-mc25.12.txt"
sed "s/$LOGIN/editor/g" "$SRC/AVID MARKERS XML.xml" \
  | awk '{ if (match($0, /060a2b340101010501010f1013-000000-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+/)) { n++;
      id=sprintf("060a2b340101010501010f1013-000000-%016x-000000000000-0000", n);
      $0=substr($0,1,RSTART-1) id substr($0,RSTART+RLENGTH) } print }' > "$OUT/avid-mc25.12.xml"
```

Check: neither output contains the login or any original id tail; `diff` against the originals shows only those 8
lines in the XML.

Later exports (J1, and B0's FCPXML) get the same treatment before entering the repo; an FCPXML also has its
`media-rep` paths replaced with `file:///fixtures/…`.

## Second export: 29.97 DF, 17 markers (J1, 2026-12-02)

| File | From | Changed |
|---|---|---|
| `avid-mc25.12-2997df.txt` | `marker test.txt` | The login → `editor` (same length). Otherwise byte for byte |
| `avid-mc25.12-2997df.xml` | `marker test.xml` | The login → `editor`; each `_ATN_CRM_ID` → counter and zeros. Otherwise byte for byte (34 lines differ) |

Media Composer 25.12.2 on Windows. One ranged marker (198 frames) on TC1, then one one-frame marker per colour on V3;
each comment is the colour name as Joey typed it (typos kept). The marker commented "gold" is Red in every file. Sizes
unchanged (761 and 64 364 bytes). Made with the commands above, with `SRC="$HOME/Code/_scratch/manifold-joeyavidnew"`
and the two output names changed. The AAF, MOV, MXF and screenshot beside the originals are never committed
(MARKER_EXPORT_PLAN §13). What the files show: §10.9.

## Third export: names, Gold, empty comment, escapes (J1b, 2026-12-03)

| File | From | Changed |
|---|---|---|
| `avid-mc25.12-j1b.xml` | `Untitled Sequence.02.xml` | The login → `editor`; each `_ATN_CRM_ID` → counter and zeros. Otherwise byte for byte (8 lines differ), including the raw UTF-8 `é` |

Media Composer 25.12.2. Four one-frame markers on V3 of a 29.97 DF sequence, each with a Marker Name (Joey's test
strings, typo kept): one Gold, one with no comment, one whose comment holds `\`, `/`, `é`, mid-comment returns and runs
of `?`. XML only (no TXT was exported). Size unchanged (15 744 bytes). Made with the commands above, with
`SRC="$HOME/Code/Manifold/fixtures/markers/joey xml 2"`, the input file name changed and the XML command only. What the
file shows: MARKER_EXPORT_PLAN §10.10. The original is never committed (§13).
