# Final Cut Pro marker reference (reduced)

Reduced copies of Robbie's B0 export from Final Cut Pro 13.0 (FCPXML 1.15), made 2026-12-03 for
docs/MARKER_EXPORT_PLAN.md §16. The originals are `.fcpxmld` bundles in
`~/Code/Manifold/fixtures/markers/FCP X/`. They stay outside the repo, as does the library they came from (§13).

| File | From | Holds |
|---|---|---|
| `fcp13.0-1.15-browser-clip.fcpxml` | `mk-2997df-tc.fcpxmld/Info.fcpxml` | The browser clip of `mk-2997df-tc.mov`. No markers |
| `fcp13.0-1.15-project.fcpxml` | `markers.fcpxmld/Info.fcpxml` | Project `markers`: the clip trimmed and five markers on it (§16.2) |

Only each bundle's `Info.fcpxml` is copied, as a plain `.fcpxml`. The bundles hold no other file.

## What was changed

Everything else is byte for byte: the marker text (`é` as raw UTF-8), the rational times, attribute order, the
metadata (including the ingest date), the smart collections and the event name.

| Original | Reduced |
|---|---|
| `<bookmark>` (base64 macOS bookmark: user name, library path, volume UUID) | Line removed. Optional in the DTD |
| `media-rep src="file:///Users/…/Original%20Media/mk-2997df-tc.mov"` | `file:///fixtures/markers/mk-2997df-tc.mov` |
| `library location="file:///Users/…/<library>.fcpbundle/"` | `file:///fixtures/Library.fcpbundle/` |
| asset `uid` and `media-rep sig` (FCP's media id) | `00000000000000000000000000000001` |
| event `uid`, project `uid` | `00000000-0000-0000-0000-000000000002`, `…003` |

Both reduced files still validate against FCP 13.0's own `FCPXMLv1_15.dtd` (xmllint, §16.1). Sizes: 2 439 and
3 376 bytes. `diff` against the originals shows only the lines above (9 and 11 lines).

## How they were made

Run from the repo root, on the originals read-only:

```sh
python3 -I - <<'PY'
import re, pathlib
src = pathlib.Path.home()/"Code/Manifold/fixtures/markers/FCP X"
out = pathlib.Path("docs/markers/fcp-reference")
for s, o in [("mk-2997df-tc.fcpxmld", "fcp13.0-1.15-browser-clip.fcpxml"),
             ("markers.fcpxmld", "fcp13.0-1.15-project.fcpxml")]:
    t = (src/s/"Info.fcpxml").read_text(encoding="utf-8")
    t = re.sub(r'\n[ \t]*<bookmark>[^<]*</bookmark>', '', t)
    t = re.sub(r'src="file:///[^"]*/(mk-2997df-tc\.mov)"', r'src="file:///fixtures/markers/\1"', t)
    t = re.sub(r'location="file:///[^"]*"', 'location="file:///fixtures/Library.fcpbundle/"', t)
    t = t.replace("<asset uid>", "0"*31 + "1")            # the originals' ids are not recorded here
    t = t.replace("<event uid>", "00000000-0000-0000-0000-000000000002")
    t = t.replace("<project uid>", "00000000-0000-0000-0000-000000000003")
    (out/o).write_text(t, encoding="utf-8")
PY
```

Check: no output contains `Users/`, `bookmark`, the library name or any original id.

The tests read copies of both, unchanged, as `Packages/ManifoldCore/Tests/MarkersTests/Fixtures/fcp-reference-13.0-*.fcpxml`
(`FCPXMLMarkersTests`).
