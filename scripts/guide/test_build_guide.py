#!/usr/bin/env python3
"""Tests for build_guide.py:  /usr/bin/python3 scripts/guide/test_build_guide.py  (stdlib unittest, no dependencies)."""
import contextlib, io, os, re, struct, sys, tempfile, unittest, zlib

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

    def test_raw_html_is_text(self):
        body, *_ = self.page("<script>alert(1)</script>\n")
        self.assertEqual(body, "<p>&lt;script&gt;alert(1)&lt;/script&gt;</p>")

    def test_version_token(self):
        body, *_ = self.page("**Manifold {{VERSION}} · October 2026**\n")
        self.assertIn('Manifold <span class="guide-version">{{VERSION}}</span>', body)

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

    def test_missing_image_shows_alt_and_warns_with_line(self):
        body, err, images, _ = self.page("Intro.\n\nSee ![The calibration sheet](images/nope.png) here.\n")
        self.assertIn('<span class="image-missing" role="img" aria-label="The calibration sheet">The calibration sheet</span>',
                      body)
        self.assertRegex(err, r"guide\.md:3: warning: image images/nope\.png: missing .* shown as its alt text")
        self.assertEqual(images.copies, set())

    def test_image_outside_images_is_refused(self):
        body, err, *_ = self.page("![x](../secret.png)\n")
        self.assertIn('class="image-missing"', body)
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

    def test_title_and_contents(self):
        page, errors, _ = self.pages([("01.md", "## Getting *started*\n\n### Install\n\n#### Deep\n\n### Play\n"),
                                      ("02.md", "## Files\n")], title="Manifold {{VERSION}} User Guide", contents=True)
        self.assertEqual(errors, [])
        self.assertIn('<h1 id="manifold-version-user-guide">Manifold <span class="guide-version">{{VERSION}}</span> '
                      'User Guide</h1>', page)
        self.assertIn("<title>Manifold User Guide</title>", page)
        self.assertIn('<nav class="contents" aria-label="Contents"><p class="contents-title">Contents</p><ul>'
                      '<li><a href="#getting-started">Getting <em>started</em></a><ul>'
                      '<li><a href="#install">Install</a></li><li><a href="#play">Play</a></li></ul></li>'
                      '<li><a href="#files">Files</a></li></ul></nav>', page)
        self.assertNotIn('href="#deep"', page)
        self.assertLess(page.index("</h1>"), page.index("<nav"))
        self.assertLess(page.index("</nav>"), page.index('<h2 id="getting-started">'))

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
            self.assertEqual(bg.main(["--src", one, "--src", two, "--contents", "--slug", "m", "--out", out]), 0)
            self.assertTrue(os.path.isfile(os.path.join(out, "m", "index.html")))
            self.assertTrue(os.path.isfile(os.path.join(out, "guide.css")))
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(bg.main(["--src", one, "--check"]), 1)
            self.assertIn("01.md:3: error: link #two points at no heading", err.getvalue())
            self.assertEqual(bg.main(["--src", one, "--slug", "bad", "--out", out]), 1)
            self.assertFalse(os.path.exists(os.path.join(out, "bad")))

    # The real guides

    def test_the_bundled_manual_builds_cleanly(self):
        """docs/manual/NN-*.md as the build phase combines them: no warnings, no broken links, every chapter in the
        contents, and no chapter named in italics without a link (a pointer to the Sync and Color Guide names *its*
        sections, which are not chapter titles)."""
        manual = os.path.join(os.path.dirname(bg.HERE), "..", "docs", "manual")
        names = sorted(f for f in os.listdir(manual) if re.match(r"\d\d-.*\.md$", f))
        self.assertEqual(len(names), 11)
        chapters = []
        for n in names:
            with open(os.path.join(manual, n), encoding="utf-8") as f:
                chapters.append((os.path.join(manual, n), f.read()))
        page, errors, err = self.pages(chapters, title="Manifold {{VERSION}} User Guide", contents=True)
        self.assertEqual(errors, [])
        self.assertEqual(err, "")
        nav = re.search(r"<nav.*?</nav>", page, re.S).group(0)
        titles = [re.match(r"## (.*)", md).group(1) for _, md in chapters]
        for t in titles:
            self.assertIn(f">{t}</a>", nav)
        unlinked = [t for t in titles if re.search(rf"(?<!\">)<em>{re.escape(t)}</em>", page)]
        self.assertEqual(unlinked, [])
        self.assertEqual(page.count("{{VERSION}}"), 1)

    def test_the_bundled_guide_builds_cleanly(self):
        src = os.path.join(os.path.dirname(bg.HERE), "..", "docs", "guides", "manifold-0.9-sync-and-color-guide.md")
        with open(src, encoding="utf-8") as f:
            md = f.read()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            page, images, shots = bg.build(src, md)
        self.assertEqual(err.getvalue(), "")
        self.assertNotIn("<!--", page)
        self.assertNotRegex(page, r"\*\*|(?<!<code>)`")
        self.assertEqual(page.count("{{VERSION}}"), 1)
        self.assertEqual(page.count("<li>"), len(re.findall(r"^\s*(?:-|\d+\.) ", re.sub(r"<!--.*?-->", "", md, flags=re.S),
                                                         re.M)))


if __name__ == "__main__":
    unittest.main(verbosity=1)
