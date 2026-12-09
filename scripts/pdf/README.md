# PDF renderers

The two committed PDFs, in the Graviton.tools design (dark masthead, yellow rule), made from their Markdown:

| Script | Makes | Output |
|---|---|---|
| `render_guide_pdf.py` | the Sync and Color Guide | `docs/guides/Manifold-0.9-Sync-and-Color-Guide.pdf` |
| `render_release_notes_pdf.py` | a version's release notes | `docs/release-notes/Manifold-<version>-Release-Notes.pdf` |

## Where they run

They need ReportLab and the DejaVu fonts (`/usr/share/fonts/truetype/dejavu/`: DejaVuSans, DejaVuSans-Bold,
DejaVuSansMono, and for the guide DejaVuSans-Oblique and DejaVuSans-BoldOblique). Neither is installed on this Mac,
and nothing is installed globally here, so **they are run in a Claude chat sandbox**, which has both. Upload the script and the Markdown, run it there, and download the PDF into the path above.

## Usage

```sh
python3 render_guide_pdf.py <guide.md> <out.pdf> <version> "<Month YYYY>"
python3 render_release_notes_pdf.py <notes.md> <out.pdf>
```

For example, for 0.9.6:

```sh
python3 render_guide_pdf.py manifold-0.9-sync-and-color-guide.md Manifold-0.9-Sync-and-Color-Guide.pdf 0.9.6 "December 2026"
python3 render_release_notes_pdf.py 0.9.6.md Manifold-0.9.6-Release-Notes.pdf
```

- **The guide:** `<version>` and `<Month YYYY>` go into the masthead ("Live stream sync and color management · Manifold
  0.9.6 · December 2026") and the footer. Screenshots (`![…]` lines) are left out until 1.0.
  *Italic* prints in DejaVu Sans Oblique, and a paragraph wrapped in `<small>…</small>` (the footage credit) prints
  small and gray, as it shows in the Help guide.
- **The release notes:** the title comes from the file's first line (`# Manifold 0.9.6`) and the masthead line from its
  third line, the `**Version … (build N) · …**` line, which must be there: the footer reads its version and build.

## When

At release, from the final Markdown: after the guide text and the release notes are final, regenerate both PDFs and
commit them with the release (`docs/Manifold-BUILD.md`, pre-release checklist).
