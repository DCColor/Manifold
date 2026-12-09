#!/usr/bin/env python3
"""Tests for build_guide.py:  /usr/bin/python3 scripts/guide/test_build_guide.py  (stdlib unittest, no dependencies)."""
import contextlib, glob, io, os, re, struct, sys, tempfile, unittest, zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_guide as bg


def png(path, w, h):
    """A w×h grey PNG."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + b"\x80" * w for _ in range(h))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 0, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


class Guide(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        os.makedirs(os.path.join(self.dir, "images"))
        self.src = os.path.join(self.dir, "guide.md")

    def tearDown(self):
        self.tmp.cleanup()

    def page(self, md):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            page, images, shots = bg.build(self.src, md)
        body = re.search(r"<main class=\"guide\">\n(.*)\n</main>", page, re.S).group(1)
        return body, err.getvalue(), images, shots

    # Blocks

    def test_ordered_list_keeps_its_first_number(self):
        body, *_ = self.page("**On the sender:**\n\n4. Play the clip.\n\n**Then:**\n\n5. Wait.\n6. Read it.\n")
        self.assertIn('<ol start="4"><li>Play the clip.</li></ol>', body)
        self.assertIn('<ol start="5"><li>Wait.</li><li>Read it.</li></ol>', body)

    def test_list_from_one_has_no_start(self):
        body, *_ = self.page("1. a\n2. b\n")
        self.assertIn("<ol><li>a</li><li>b</li></ol>", body)

    def test_nested_and_loose_lists(self):
        body, *_ = self.page("- a\n  - a1\n  - a2\n- b\n")
        self.assertEqual(body, "<ul><li>a\n<ul><li>a1</li><li>a2</li></ul></li><li>b</li></ul>")
        body, *_ = self.page("- a\n\n- b\n")
        self.assertEqual(body, "<ul><li><p>a</p></li><li><p>b</p></li></ul>")

    def test_callout_holds_blocks(self):
        body, *_ = self.page("> **Only tick it** if it is.\n> Manifold trusts it.\n>\n> - one\n")
        self.assertEqual(body, '<blockquote class="callout"><p><strong>Only tick it</strong> if it is.\nManifold trusts it.'
                               '</p>\n<ul><li>one</li></ul></blockquote>')

    def test_headings_get_unique_ids(self):
        body, *_ = self.page("## Part 1 · Live stream sync\n\n### Notes\n\n### Notes\n")
        self.assertIn('<h2 id="part-1-live-stream-sync">', body)
        self.assertIn('<h3 id="notes">', body)
        self.assertIn('<h3 id="notes-1">', body)

    def test_table(self):
        body, *_ = self.page("| Key | Does |\n|:--|--:|\n| **⌥]** | later |\n| `x` | y |\n")
        self.assertIn('<th style="text-align:left">Key</th><th style="text-align:right">Does</th>', body)
        self.assertIn("<td style=\"text-align:left\"><strong>⌥]</strong></td>", body)
        self.assertIn("<code>x</code>", body)

    # Inline

    def test_inline(self):
        body, *_ = self.page('Use **Reference**, *not* `a <b>` and [docs](https://x.y/a?b=1&c=2) & 3 < 4.\n')
        self.assertEqual(body, '<p>Use <strong>Reference</strong>, <em>not</em> <code>a &lt;b&gt;</code> and '
                               '<a href="https://x.y/a?b=1&amp;c=2">docs</a> &amp; 3 &lt; 4.</p>')

    def test_emphasis_across_a_line_break(self):
        body, *_ = self.page("- **Save** stores it. **Revert to\n  Saved** goes back.\n\n*Detail: the guide's\n\"LUTs\".*\n")
        self.assertIn("<strong>Revert to\nSaved</strong> goes back.", body)
        self.assertIn("<em>Detail: the guide's\n\"LUTs\".</em>", body)

    def test_raw_html_is_text(self):
        body, *_ = self.page("<script>alert(1)</script>\n")
        self.assertEqual(body, "<p>&lt;script&gt;alert(1)&lt;/script&gt;</p>")

    def test_a_small_paragraph_is_a_muted_note(self):
        body, *_ = self.page("<small>Footage courtesy of Example Films, from the film *A Title*.</small>\n")
        self.assertEqual(body, '<p class="small-note">Footage courtesy of Example Films, from the film '
                               '<em>A Title</em>.</p>')

    def test_small_inside_a_paragraph_is_still_text(self):
        body, *_ = self.page("Some <small>words</small> here.\n")
        self.assertEqual(body, "<p>Some &lt;small&gt;words&lt;/small&gt; here.</p>")

    def test_a_version_token_is_an_error(self):
        _, errors, _ = self.pages([("01.md", "## One\n\n**Manifold {{VERSION}} · October 2026**\n")])
        self.assertEqual(errors, ["01.md:3: error: {{VERSION}}: the version comes from the build now (the page header); "
                                  "remove the token"])

    def test_header_title_and_build_line(self):
        page, errors, _ = self.pages([("01.md", "## One\n")], title="Sync and Color Guide",
                                     byline=bg.byline("0.9.6", "31", 2026, 11))
        self.assertEqual(errors, [])
        self.assertIn('<h1 id="sync-and-color-guide">Sync and Color Guide</h1>\n'
                      '<p class="guide-byline"><strong>Version 0.9.6 (build 31) · November 2026</strong></p>\n'
                      '<h2 id="one">', page)
        self.assertIn("<title>Sync and Color Guide</title>", page)

    def test_main_fills_the_build_line(self):
        one = self.chapter("01.md", "## One\n")
        out = os.path.join(self.dir, "out")
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(bg.main(["--src", one, "--title", "T", "--version", "1.0", "--build", "40",
                                      "--date", "2027-01", "--slug", "m", "--out", out]), 0)
            with self.assertRaises(SystemExit):
                bg.main(["--src", one, "--version", "1.0", "--slug", "m", "--out", out])
        with open(os.path.join(out, "m", "index.html"), encoding="utf-8") as f:
            self.assertIn("<strong>Version 1.0 (build 40) · January 2027</strong>", f.read())

    def test_a_release_build_leaves_missing_images_out(self):
        md = ("## One\n\nIntro.\n\n![The empty window](images/empty-window.png)\n\n"
              "1. Step one.\n   ![The panel](images/panel.png)\n2. Step two.\n\n![Taken](images/taken.png)\n")
        png(os.path.join(self.dir, "images", "taken@2x.png"), 40, 20)
        page, errors, _ = self.pages([(self.src, md)], omit_missing=True)
        self.assertEqual(errors, [])
        main = re.search(r'<main class="guide">\n(.*)\n</main>', page, re.S).group(1)
        self.assertNotIn("image-placeholder", main)
        self.assertEqual(main.count("<figure>"), 1)
        self.assertIn('src="images/taken@2x.png"', main)
        self.assertIn("<ol><li>Step one.\n</li><li>Step two.</li></ol>", main)
        page, *_ = self.pages([(self.src, md)])
        self.assertEqual(page.count('class="image-placeholder"'), 2)

    # Comments and shots

    def test_comments_never_reach_the_page_and_shots_are_listed(self):
        md = ("Para.\n<!-- IMAGE: the A/V menu, control bar ▸ A/V, av-menu.png -->\n\n1. one\n"
              "<!-- IMAGE: the sheet,\n  A/V ▸ Calibrate…, calibration-result.png -->\n2. two\n<!-- a note -->\n")
        body, err, images, shots = self.page(md)
        self.assertNotIn("IMAGE", body)
        self.assertNotIn("<!--", body)
        self.assertEqual(body, "<p>Para.</p>\n<ol><li>one</li><li>two</li></ol>")
        self.assertEqual(shots, [(2, "the A/V menu, control bar ▸ A/V, av-menu.png"),
                                 (5, "the sheet, A/V ▸ Calibrate…, calibration-result.png")])
        png(os.path.join(self.dir, "images", "av-menu@2x.png"), 4, 4)
        listing = bg.shot_list(shots, self.src, images.dir)
        self.assertIn("1. line 2: the A/V menu, control bar ▸ A/V, av-menu.png [taken]", listing)
        self.assertIn("2. line 5: the sheet, A/V ▸ Calibrate…, calibration-result.png\n", listing + "\n")

    # Images

    def test_placeholder_image_1x_2x_dark(self):
        d = os.path.join(self.dir, "images")
        png(os.path.join(d, "placeholder.png"), 320, 180)
        png(os.path.join(d, "placeholder@2x.png"), 640, 360)
        png(os.path.join(d, "placeholder-dark.png"), 320, 180)
        body, err, images, _ = self.page('![The A/V menu](images/placeholder.png "Caption")\n')
        self.assertEqual(err, "")
        self.assertEqual(body, '<figure><picture><source media="(prefers-color-scheme: dark)" '
                               'srcset="images/placeholder-dark.png 1x"><img src="images/placeholder.png" '
                               'srcset="images/placeholder.png 1x, images/placeholder@2x.png 2x" alt="The A/V menu" '
                               'width="320" height="180" title="Caption"></picture><figcaption>Caption</figcaption></figure>')
        self.assertEqual(images.copies, {"placeholder.png", "placeholder@2x.png", "placeholder-dark.png"})

    def test_2x_only_is_drawn_at_half_size(self):
        png(os.path.join(self.dir, "images", "shot@2x.png"), 1000, 600)
        body, err, *_ = self.page("![x](images/shot.png)\n")
        self.assertIn('src="images/shot@2x.png" srcset="images/shot@2x.png 2x" alt="x" width="500" height="300"', body)

    def test_mismatched_2x_warns(self):
        png(os.path.join(self.dir, "images", "s.png"), 100, 100)
        png(os.path.join(self.dir, "images", "s@2x.png"), 150, 150)
        _, err, *_ = self.page("![x](images/s.png)\n")
        self.assertIn("warning: image s@2x.png is 150×150, not twice s.png (100×100)", err)

    def test_missing_image_is_a_placeholder_and_warns_with_line(self):
        body, err, images, _ = self.page("Intro.\n\nSee ![The calibration sheet](images/nope.png) here.\n")
        self.assertIn('<span class="image-placeholder" role="img" aria-label="The calibration sheet">'
                      '<span class="image-placeholder-id">nope</span>'
                      '<span class="image-placeholder-text">The calibration sheet</span></span>', body)
        self.assertRegex(err, r"guide\.md:3: warning: image images/nope\.png: missing .* shown as a placeholder")
        self.assertEqual(images.copies, set())
        self.assertEqual(images.missing, [(3, "images/nope.png")])

    def test_a_standalone_placeholder_is_a_figure_and_the_real_image_replaces_it(self):
        md = "![The A/V menu open while a stream plays](images/av-menu.png)\n"
        body, *_ = self.page(md)
        self.assertTrue(body.startswith('<figure><span class="image-placeholder"'))
        self.assertIn('<span class="image-placeholder-id">av-menu</span>', body)
        png(os.path.join(self.dir, "images", "av-menu@2x.png"), 400, 200)
        body, err, images, _ = self.page(md)
        self.assertEqual(err, "")
        self.assertNotIn("image-placeholder", body)
        self.assertIn('src="images/av-menu@2x.png"', body)
        self.assertEqual(images.missing, [])

    def test_image_outside_images_is_refused(self):
        body, err, *_ = self.page("![x](../secret.png)\n")
        self.assertIn('class="image-placeholder"', body)
        self.assertIn("must be images/<name>", err)

    # Several files, one page (the user manual)

    def chapter(self, name, md):
        path = os.path.join(self.dir, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(md)
        return path

    def pages(self, chapters, **kw):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            parts = [bg.Part(p, md) for p, md in chapters]
            page, errors = bg.build_page(parts, **kw)
        return page, errors, err.getvalue()

    def test_chapters_make_one_page_in_order_with_ids_unique_across_it(self):
        page, errors, _ = self.pages([("01.md", "## One\n\n### Files\n\nA.\n"), ("02.md", "## Two\n\n### Files\n\nB.\n")])
        self.assertEqual(errors, [])
        self.assertLess(page.index('<h2 id="one">'), page.index('<h2 id="two">'))
        self.assertIn('<h3 id="files">', page)
        self.assertIn('<h3 id="files-1">', page)
        self.assertEqual(page.count("<main"), 1)

    def test_a_warning_names_the_real_chapter_and_line(self):
        _, _, err = self.pages([("01.md", "## One\n\nA.\n"), (os.path.join(self.dir, "02.md"),
                                                               "## Two\n\nIntro.\n\n![x](images/nope.png)\n")])
        self.assertRegex(err, r"02\.md:5: warning: image images/nope\.png: missing")

    def test_title_and_sidebar(self):
        page, errors, _ = self.pages([("01.md", "## Getting *started*\n\n### Install\n\n#### Deep\n\n### Play\n"),
                                      ("02.md", "## Files\n")], title="Manifold User Guide", sidebar=True)
        self.assertEqual(errors, [])
        self.assertIn('<h1 id="manifold-user-guide">Manifold User Guide</h1>', page)
        self.assertIn("<title>Manifold User Guide</title>", page)
        self.assertIn('<body class="has-sidebar">', page)
        nav = re.search(r'<nav id="guide-sidebar" class="sidebar" aria-label="Contents">(.*?)</nav>', page, re.S).group(1)
        self.assertEqual(nav, '<p class="sidebar-title">Manifold User Guide</p><ul class="chapters">'
                              '<li class="chapter" data-id="getting-started"><div class="chapter-row">'
                              '<button type="button" class="disclose" aria-expanded="false" '
                              'aria-label="Sections of Getting started"></button>'
                              '<a href="#getting-started">Getting <em>started</em></a></div><ul class="sections">'
                              '<li><a href="#install">Install</a></li><li><a href="#play">Play</a></li></ul></li>'
                              '<li class="chapter" data-id="files"><div class="chapter-row"><span class="disclose-space">'
                              '</span><a href="#files">Files</a></div></li></ul>')
        self.assertNotIn('href="#deep"', nav)
        self.assertIn('<button type="button" class="sidebar-toggle" aria-controls="guide-sidebar"', page)
        # The sidebar sits outside <main>, which Find searches; the script is in the page, and nothing is loaded.
        self.assertLess(page.index("</nav>"), page.index('<main class="guide">'))
        self.assertLess(page.index("</main>"), page.index("<script>"))
        self.assertIn("getElementById('guide-sidebar')", page)
        self.assertNotRegex(page, r'<script[^>]+src=|https?://')

    def test_no_sidebar_no_script(self):
        page, *_ = self.pages([("01.md", "## One\n")])
        self.assertNotIn("<script", page)
        self.assertNotIn("guide-sidebar", page)
        self.assertIn("<body>", page)

    def test_the_sidebar_links_are_checked_too(self):
        page, errors, _ = self.pages([("01.md", "## One\n\n### Two\n")], sidebar=True)
        self.assertEqual(errors, [])
        self.assertEqual(bg.check_links(page.replace('href="#two"', 'href="#gone"'), [bg.Part("01.md", "")]),
                         ["01.md:1: error: link #gone points at no heading on this page"])

    def test_a_cross_reference_is_an_in_page_link(self):
        page, errors, _ = self.pages([("01.md", "## One\n\nSee [*Two*](#two).\n"), ("02.md", "## Two\n")])
        self.assertEqual(errors, [])
        self.assertIn('See <a href="#two"><em>Two</em></a>.', page)

    def test_a_broken_link_is_an_error_at_its_file_and_line(self):
        _, errors, _ = self.pages([("01.md", "## One\n\nFine: [x](#one).\n"),
                                   ("02.md", "## Two\n\nIntro.\n\nSee [*Three*](#three) and [*Three*](#three).\n")])
        self.assertEqual(errors, ["02.md:5: error: link #three points at no heading on this page"])

    def test_only_headings_and_web_links_are_allowed(self):
        _, errors, _ = self.pages([("01.md", "## One\n\n[a](https://x.y) [b](mailto:a@b.c) "
                                             "[c](../sync-and-color/index.html#luts)\n")])
        self.assertEqual(len(errors), 1)
        self.assertRegex(errors[0], r"^01\.md:3: error: link \.\./sync-and-color/index\.html#luts: only a heading")

    def test_main_writes_one_page_and_fails_on_a_broken_link(self):
        one = self.chapter("01.md", "## One\n\nSee [*Two*](#two).\n")
        two = self.chapter("02.md", "## Two\n")
        out = os.path.join(self.dir, "out")
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(bg.main(["--src", one, "--src", two, "--check"]), 0)
            self.assertFalse(os.path.exists(out))
            self.assertEqual(bg.main(["--src", one, "--src", two, "--sidebar", "--slug", "m", "--out", out]), 0)
            self.assertTrue(os.path.isfile(os.path.join(out, "m", "index.html")))
            self.assertTrue(os.path.isfile(os.path.join(out, "guide.css")))
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(bg.main(["--src", one, "--check"]), 1)
            self.assertIn("01.md:3: error: link #two points at no heading", err.getvalue())
            self.assertEqual(bg.main(["--src", one, "--slug", "bad", "--out", out]), 1)
            self.assertFalse(os.path.exists(os.path.join(out, "bad")))

    def test_check_counts_and_lists_missing_images_without_failing(self):
        one = self.chapter("01.md", "## One\n\n![The empty window](images/empty-window.png)\n\n![x](images/two.png)\n")
        png(os.path.join(self.dir, "images", "two.png"), 10, 10)
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            self.assertEqual(bg.main(["--src", one, "--slug", "m", "--check"]), 0)
        self.assertIn("Guide m: 0 error(s), 1 missing image(s) in 1 file(s)", out.getvalue())
        self.assertIn("  missing image: images/empty-window.png (01.md:3)", out.getvalue())
        self.assertIn("01.md:3: warning: image images/empty-window.png: missing", err.getvalue())

    def test_a_shot_used_twice_is_listed_once(self):
        with contextlib.redirect_stderr(io.StringIO()):
            parts = [bg.Part("02.md", "## Two\n\n![Files pane](images/settings-files.png)\n"),
                     bg.Part("09.md", "## Nine\n\nIntro.\n\n![Files pane](images/settings-files.png)\n")]
        self.assertEqual(bg.missing_images(parts), [("02.md", 3, "images/settings-files.png")])

    # The real guides

    def test_the_bundled_manual_builds_cleanly(self):
        """docs/manual/NN-*.md as the build phase combines them: no warning but a not-yet-taken screenshot, no broken
        links, the welcome page first, every chapter in the sidebar, and no chapter named in italics without a link (a
        pointer to the Sync and Color Guide names *its* sections, which are not chapter titles)."""
        manual = os.path.join(os.path.dirname(bg.HERE), "..", "docs", "manual")
        names = sorted(f for f in os.listdir(manual) if re.match(r"\d\d-.*\.md$", f))
        self.assertEqual(len(names), 12)
        self.assertEqual(names[0], "00-welcome.md")
        chapters = []
        for n in names:
            with open(os.path.join(manual, n), encoding="utf-8") as f:
                chapters.append((os.path.join(manual, n), f.read()))
        page, errors, err = self.pages(chapters, title="Manifold User Guide", sidebar=True)
        self.assertEqual(errors, [])
        self.assertEqual([l for l in err.splitlines() if ": missing (looked for" not in l], [])
        nav = re.search(r"<nav.*?</nav>", page, re.S).group(0)
        self.assertRegex(nav, r'<ul class="chapters"><li class="chapter" data-id="welcome-to-manifold">')
        titles = [re.match(r"## (.*)", md).group(1) for _, md in chapters]
        for t in titles:
            self.assertIn(f">{t}</a>", nav)
        main = re.search(r'<main class="guide">.*</main>', page, re.S).group(0)
        unlinked = [t for t in titles if re.search(rf"(?<!\">)<em>{re.escape(t)}</em>", main)]
        self.assertEqual(unlinked, [])
        self.assertNotRegex(main, r"\*\*|(?<![\w*])\*(?=\S)")       # every * became emphasis
        self.assertNotIn("{{VERSION}}", page)

    def test_the_shot_list_matches_the_guides(self):
        """docs/manual/SCREENSHOTS.md has one row per image the guides reference, saved in the right folder."""
        root = os.path.join(os.path.dirname(bg.HERE), "..")
        refs = {}
        sources = sorted(glob.glob(os.path.join(root, "docs", "manual", "[0-9][0-9]-*.md")))
        sources += glob.glob(os.path.join(root, "docs", "guides", "*.md"))
        for path in sources:
            with open(path, encoding="utf-8") as f:
                for m in re.finditer(r"!\[[^\]]*\]\(images/([\w-]+)\.png\)", f.read()):
                    refs.setdefault(m.group(1), os.path.basename(os.path.dirname(path)))
        with open(os.path.join(root, "docs", "manual", "SCREENSHOTS.md"), encoding="utf-8") as f:
            rows = {m.group(1): (m.group(2), m.group(3)) for m in re.finditer(
                r"^\| ([\w-]+) \|.*?`docs/(manual|guides)/images/([\w-]+)(?:@2x)?\.png`", f.read(), re.M)}
        self.assertEqual(sorted(set(refs) - set(rows)), [], "images with no row in SCREENSHOTS.md")
        self.assertEqual(sorted(set(rows) - set(refs)), [], "rows for images no guide uses")
        self.assertEqual({k: v for k, v in rows.items() if v != (refs[k], k)}, {}, "row saves to the wrong place")

    def test_the_bundled_guide_builds_cleanly(self):
        src = os.path.join(os.path.dirname(bg.HERE), "..", "docs", "guides", "manifold-0.9-sync-and-color-guide.md")
        with open(src, encoding="utf-8") as f:
            md = f.read()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            page, images, shots = bg.build(src, md)
        self.assertEqual([l for l in err.getvalue().splitlines() if ": missing (looked for" not in l], [])
        self.assertNotIn("<!--", page)
        self.assertNotRegex(page, r"\*\*|(?<!<code>)`")
        self.assertNotIn("{{VERSION}}", page)
        self.assertEqual(page.count("<li>"), len(re.findall(r"^\s*(?:-|\d+\.) ", re.sub(r"<!--.*?-->", "", md, flags=re.S),
                                                         re.M)))
        self.assertEqual(len(images.resolved), 16)      # the guide's 16 planned screenshots (docs/manual/SCREENSHOTS.md)


if __name__ == "__main__":
    unittest.main(verbosity=1)
