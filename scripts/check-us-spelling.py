#!/usr/bin/env python3
"""Fail on British spellings in Manifold's user-facing strings.

American English everywhere a user reads (Robbie, 2026-11-15): menus, buttons, tooltips, labels,
alerts, banners, Settings, accessibility labels, export summaries and the files Manifold writes.

Scans STRING LITERALS (never comments) in App/ and Packages/*/Sources, Swift and Objective-C, and the
release notes as text: RELEASE_NOTES.md and docs/release-notes/*.md (Robbie, 2026-11-16), and the user
manual's chapters, docs/manual/*.md except OUTLINE.md (Robbie, 2026-11-27), and the Sync and Color Guide,
docs/guides/*.md (Robbie, 2026-11-28). Every line of those is checked, quotes included: it is all user-facing.

Every other Markdown file under docs/ (plans, findings, BUGS.md, fixture READMEs, OUTLINE.md; Robbie, 2026-12-03) is
checked as prose (`doc_findings`). Text there that quotes something else is skipped: inline code and fenced blocks, URLs
and link targets, "double-quoted" and “curly-quoted” text (old UI strings, log lines, other people's words), and a token
that is a name rather than a word: a path or file name, an identifier (`_`, camelCase, `colour-s3`), or a British/American
pair (`colour/color`). To mention a British spelling in prose, put it in backticks or quotes. Skipped: docs/*-changelog.md
(commit titles, copied word for word) and the vendored Blackmagic SDK folders (not ours, gitignored).
Also flags day-month-year dates ("16 November 2026"): write "November 16, 2026".
Not scanned, on purpose:
  * a literal inside a log call (NSLog, print, os_log, Logger methods, fatalError, assert…), or
    one that starts with a `[TAG]` log prefix. Log text is diagnostics, and soak/report scripts
    and tests match on it, so it changes only deliberately.
  * tests (Packages/*/Tests).
  * Resolve's marker colour names, which are proper names and contain no flagged word anyway.
Log text that is built OUTSIDE a log call (a helper returning a line that is then logged) cannot
be told apart from UI text by syntax, so it is listed in ALLOW below, by file and a snippet of the
literal. Add to ALLOW only for text that never reaches the UI or an exported file.

--logs scans exactly the text the default run skips: log-call literals, `[TAG]` literals and the ALLOW
entries (American since 2026-11-20, docs/BUGS.md *American English in log lines*). Soak/report scripts and tests match on log text: before changing a line, grep
Packages/*/Tests, scripts/ and the soak folders for it and change every matcher with it.

"tick" is flagged only in its British checkbox sense (TICK_UI); a clock tick passes everywhere. Every run first
checks the rules against SELF_CHECK, strings that must pass and must fail, and exits 2 if any does not.

Usage:  python3 scripts/check-us-spelling.py [--logs] [repo root]
        exit 0 clean, 1 on any finding, 2 if the self-check fails.
"""
import os
import tempfile
import re
import sys

# British spelling → what to write instead. Word-level; matched case-insensitively.
BRITISH = re.compile(r"""(?ix)\b(
    \w*colour\w* | grey\w* | \w*behaviour\w* | licenc\w* | \w*centr(e|es|ed|ing)\b |
    cancell(ed|ing)\b | \w*favour\w* | \w*honour\w* | \w*labour\w* | \w*neighbour\w* | \w*flavour\w* |
    \w*(label|model|travel|signal|level|dial|total|fuel|channel|cancel|tunnel|pixel)l(ed|ing)\b |
    programmes? | artefacts? | \w*catalogue\w* | analogue | analys(e|es|ed|ing) |
    untick\w* |
    whilst | amongst | judgement | ageing | fulfil | enrol(s|ment)? | aluminium | defence | offence |
    metres? | litres? | fibres? | calibre | manoeuvr\w* |
    \w{2,}is(e|es|ed|ing|ation|ations|er|ers|able)
)\b""")

# -ise words that are American too (or not verbs at all).
ISE_OK = re.compile(r"""(?ix)^(
    \w*wise | \w*noise\w* | \w*poise\w* | \w*rais(e|es|ed|ing|er) | \w*prais\w* | \w*ris(e|es|ing|er|ers) |
    \w*cis(e|es|ed|ing|ion) | \w*vis(e|es|ed|ing|er|ers|able) | \w*guis\w* | \w*pris(e|es|ed|ing) |
    \w*mis(e|es|ed|ing) | advertis\w* | expertis\w* | chastis\w* | exercis\w* | franchis\w* |
    merchandis\w* | cruis\w* | bruis\w* | paradis\w* | treatis\w* | anis(e|ette) | chais\w* |
    \w*tois(e|es) | porpois\w* | valis\w* | turquois\w* | elis(e|es) | louis\w* | denis\w* |
    mortis\w* | precis\w* | concis\w* | excis\w* | incis\w* | dais\w* | appris\w* |
    kaiser\w*                                                       # the Kaiser window: a name
)$""")
# "dialogue" is allowed (Robbie, 2026-11-16).
# "tick" is British only as a checkbox verb or state ("tick the box", "tick only if", "is ticked"); "untick*" is
# always flagged (BRITISH above). A clock tick ("display link tick", "no tick in 500 ms", "has not ticked",
# "tick=%.4f", "heartbeat tick(s)") is American too and passes. Write check / select / uncheck / checked instead.
_TICK_OBJ = r"(box|boxes|checkbox|checkboxes|option|options|setting|settings|item|items|button|toggle)"
TICK_UI = re.compile(r"""(?ix)
    \btick(s|ed|ing)?[\s-]?box(es)?\b                                         # tick box, tickbox, tick-box
  | \btick(s|ing)?\s+(the|this|that|a|an|each|every|both|any|one|it|them)\s+(\S+\s+){0,3}?""" + _TICK_OBJ + r"""\b
  | (?<!\bone\s)(?<!\ba\s)\btick\s+only\s+(if|when)\b                         # "tick only if"; not "one tick only if"
  | (^|[.!?;:]\s+|[(“"‘']\s*)tick\s+(to|here|it|this|the|a|an|each|every|both|any|one|only|if|when|once)\b
                                                                               # sentence-initial imperative
  | \b(is|are|was|were|be|been|being|stays?|remains?|left|keep|kept|box|checkbox|option|setting|item|when|if
        |while|once|unless)\s+ticked\b(?!\s+by\b(?!\s+default\b))              # checkbox state; "ticked by a pacer" is a clock
  | \bticked\s+by\s+default\b
""")
# Day-month-year dates, in any scanned text.
DMY = re.compile(r"(?i)\b\d{1,2} (January|February|March|April|May|June|July|August|September|October|November|"
                 r"December) \d{4}\b")
GREY_OK = re.compile(r"(?i)^(grey(hound|stone)s?)$")
# "Licence" survives only where the text is ABOUT the old spelling (release notes don't live here).
LOG_CALLS = {"NSLog", "print", "debugPrint", "os_log", "log", "trace", "debug", "info", "notice",
             "warning", "error", "fault", "critical", "fatalError", "precondition",
             "preconditionFailure", "assert", "assertionFailure", "dump", "fputs", "printf",
             "fprintf", "NSAssert", "NSCAssert", "emit"}
LOG_TAG = re.compile(r"^\s*(%@\s*)?\[[A-Z0-9][A-Z0-9 _./+-]*\]")

# (path suffix, snippet of the literal): log/diagnostic text built outside a log call.
ALLOW = [
    ("App/MetalVideoRenderer.swift", "/\\(colour)"),                                    # [SCRUB-GEOM] dedupe key
]

# (file, snippet of the line): release-note text that is ABOUT a British spelling, so must keep it.
NOTES_ALLOW = [
    ("RELEASE_NOTES.md", 'some text read "licence" where it should have read "license"'),   # a fix note
]


def literals(src, objc):
    """Yield (line, text, inLogCall) for every string literal; interpolations are blanked."""
    i, n, line = 0, len(src), 1
    stack = []          # enclosing call names, one per open paren
    ident = ""          # identifier just before the cursor
    line_start = True
    while i < n:
        c = src[i]
        if objc and line_start and c == "#":                    # preprocessor line (#error "…", #import)
            j = src.find("\n", i)
            i = n if j < 0 else j
            continue
        if not c.isspace():
            line_start = False
        if src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
            continue
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            line += src[i:j].count("\n")
            i = j
            continue
        if c == "\n":
            line, line_start = line + 1, True
            i += 1
            continue
        if objc and c == "'":                                   # C character literal
            j = i + 1
            while j < n and src[j] != "'":
                j += 2 if src[j] == "\\" else 1
            i = j + 1
            continue
        m = re.match(r'(#*)("""|")', src[i:i + 12]) if c in '"#' else None
        if m and not (objc and m.group(1)):
            hashes, q = m.group(1), m.group(2)
            start = i + len(m.group(0))
            close = q + hashes
            j, out = start, []
            while j < n and not src.startswith(close, j):
                if src[j] == "\\" and src.startswith("\\" + hashes, j):
                    k = j + 1 + len(hashes)
                    if k < n and src[k] == "(":                 # \( … ) interpolation: skip it
                        depth, k = 1, k + 1
                        while k < n and depth:
                            if src[k] == "(":
                                depth += 1
                            elif src[k] == ")":
                                depth -= 1
                            elif src[k] == '"':
                                k = src.find('"', k + 1)
                            k += 1
                        out.append(" ")
                        j = k
                        continue
                    out.append(src[j:k + 1])
                    j = k + 1
                    continue
                out.append(src[j])
                j += 1
            text = "".join(out)
            yield line, text, any(name in LOG_CALLS for name in stack)
            line += src[i:j].count("\n")
            i = j + len(close)
            ident = ""
            continue
        if c.isalnum() or c == "_":
            j = i
            while j < n and (src[j].isalnum() or src[j] == "_"):
                j += 1
            ident = src[i:j]
            i = j
            continue
        if c == "(":
            stack.append(ident)
        elif c == ")" and stack:
            stack.pop()
        if not c.isspace():
            ident = ""
        i += 1


# Files read by the current scan. A run that reads none has checked nothing, and says so instead of "clean".
SCANNED = [0]


def is_repo_root(path):
    """True when `path` is a Manifold checkout's root: the only argument this script takes. A file or a subfolder
    (`scripts/check-us-spelling.py App/Foo.swift`) used to scan nothing and still print "clean"."""
    return (os.path.isdir(path) and os.path.isdir(os.path.join(path, "App"))
            and os.path.isfile(os.path.join(path, "scripts", "check-us-spelling.py")))


def scan(root, logs=False):
    """(findings, files read) for one run."""
    SCANNED[0] = 0
    if logs:
        bad = list(findings(root, logs=True))
    else:
        bad = list(findings(root)) + list(note_findings(root)) + list(doc_findings(root))
    return bad, SCANNED[0]


def findings(root, logs=False):
    """logs=False: user-facing literals (log text skipped). logs=True: only the log text the default skips."""
    roots = [os.path.join(root, "App")]
    pk = os.path.join(root, "Packages")
    if os.path.isdir(pk):
        roots += [os.path.join(pk, p, "Sources") for p in sorted(os.listdir(pk))]
    for top in roots:
        for dp, dn, fn in os.walk(top):
            dn[:] = sorted(d for d in dn if not d.startswith(".") and d != "build")
            for f in sorted(fn):
                objc = f.endswith((".m", ".mm"))
                if not (objc or f.endswith(".swift")):
                    continue
                path = os.path.join(dp, f)
                rel = os.path.relpath(path, root)
                with open(path, encoding="utf-8") as fh:
                    src = fh.read()
                SCANNED[0] += 1
                for line, text, in_log in literals(src, objc):
                    skipped = bool(in_log or LOG_TAG.match(text)
                                   or any(rel.endswith(p) and s in text for p, s in ALLOW))
                    if skipped != logs:
                        continue
                    for word, why in check_text(text):
                        where = " in log text" if logs else " in user-facing string"
                        yield rel, line, word, why + where, text.strip()


def check_text(text):
    """Yield (word, why) for every finding in one piece of text."""
    for m in BRITISH.finditer(text):
        word = m.group(0)
        if not (ISE_OK.match(word) or GREY_OK.match(word)):
            yield word, "British spelling"
    for m in TICK_UI.finditer(text):
        yield m.group(0).strip(" .!?;:(“\"‘'"), "British 'tick' (checkbox sense: check / select / checked)"
    for m in DMY.finditer(text):
        yield m.group(0), "day-month-year date"


# Strings the rules must FAIL and must PASS. Checked at the start of every run.
SELF_CHECK_FAIL = [
    "Tick the box to include file names", "tick the box", "Tick the “Include file names” box",
    "tick only if you need it", "Tick to enable", "Untick it to stop", "untick", "unticked",
    "Unticking the option hides it", "the box is ticked", "When ticked, Manifold logs it",
    "stays ticked after relaunch", "ticked by default", "a tick box", "the tickbox", "tick-box",
    "ticking each option", "colour", "16 November 2026", "the box is ticked by default",
]
SELF_CHECK_PASS = [
    # the clock-tick strings that failed the old word rule (2026-11-20), and the old ALLOW entries:
    "tick-x", "Pacer missed deadlines :   (output pacer deadlines skipped because a tick ran past them, since launch)",
    "tick", "repeat tick serving a present", "ticks   (new-frame  , repeat  ) · presents    (new-frame tick",
    ", same tick 2nd  , repeat tick  ) · held in flight  ,", "· next interval   ms (P   ms) ·   tick",
    "(the tick ended inside P: the deadline was missed outside the tick)",
    "meter.tick", "the decode-rate tick", "%@ input axis %@ %.2f ms at in-tick %lld — %@; output axis",
    # more clock ticks:
    "[IDLE] ⚠️ display link meant to run has not ticked for   ms — restarting it",
    "[IDLE] ⚠️ WATCHDOG: no tick in 500 ms after a wake · last tick began %.3f s before the wake",
    "%@ mirror — %d mapping change(s) + %d heartbeat tick(s) → %d setRate call(s)",
    "[AV-LAG] tick=%.4f pts=%.5f", "on every tick the pacer presents the frame", "skip the tick if it is late",
    "one tick only", "video on the display tick, audio on a dedicated pump", "timeBase=%d/%d (%.6f s/tick — %@)",
    "tickMs", "ticks", "Check the box to include file names", "checked by default", "color", "November 16, 2026",
    "the window is ticked by the display link", "it is ticked by an output pacer instead",
    "can be due in one tick only if a tick is later than P", "the Kaiser window", "Kaiser", "the window is ticked by",
]


# British → American, for the suggestion printed with a finding (and the one-off docs conversion of 2026-12-03).
AMERICAN_WORDS = {
    "programme": "program", "programmes": "programs", "artefact": "artifact", "artefacts": "artifacts",
    "catalogue": "catalog", "catalogues": "catalogs", "analogue": "analog", "judgement": "judgment",
    "judgements": "judgments", "fulfil": "fulfill", "ageing": "aging", "enrol": "enroll", "enrols": "enrolls",
    "enrolment": "enrollment", "aluminium": "aluminum", "defence": "defense", "offence": "offense", "metre": "meter",
    "metres": "meters", "litre": "liter", "litres": "liters", "fibre": "fiber", "fibres": "fibers", "calibre": "caliber",
    "whilst": "while", "amongst": "among",
}


def american(word):
    """The American spelling of one flagged word, in the same case (UPPER, Title or lower)."""
    w = word.lower()
    if w in AMERICAN_WORDS:
        a = AMERICAN_WORDS[w]
    else:
        a = re.sub(r"(col|behavi|fav|hon|lab|neighb|flav)our", r"\1or", w)
        a = re.sub(r"^grey", "gray", a)
        a = re.sub(r"centr(e|es|ed|ing)$", lambda m: {"e": "center", "es": "centers", "ed": "centered",
                                                       "ing": "centering"}[m.group(1)], a)
        a = a.replace("licenc", "licens")
        a = re.sub(r"(label|model|travel|signal|level|dial|total|fuel|channel|cancel|tunnel|pixel)l(ed|ing)$", r"\1\2", a)
        a = a.replace("manoeuvr", "maneuver")
        a = re.sub(r"^analys(e|es|ed|ing)$", r"analyz\1", a)
        a = re.sub(r"^untick", "uncheck", a)
        if a == w and BRITISH.fullmatch(w) and not ISE_OK.match(w):
            a = re.sub(r"is(e|es|ed|ing|ation|ations|er|ers|able)$", r"iz\1", a)
    if word.isupper():
        return a.upper()
    if word[:1].isupper():
        return a[:1].upper() + a[1:]
    return a


# Docs other than the user-facing ones: what quotes something else, and so is not checked (see the header).
DOC_QUOTED = re.compile(r'`[^`\n]*`|<https?://[^>]*>|\]\([^)]*\)|(?:https?|file)://\S+|“[^”\n]*”|"[^"\n]*"')
DOC_FENCE = re.compile(r"^\s*(```|~~~)")
# Words a doc may use as they are. "analyses" is also the plural noun, which is American.
DOC_OK = {"analyses"}
# (file, word as written, the line it must be on or None): a proper name its owner spells the British way.
DOC_NAMES = [
    ("docs/MARKER_EXPORT_PLAN.md", "Grey", None),                 # Media Composer's marker color, as its files spell it
    ("docs/MARKER_EXPORT_PLAN.md", "grey", r"^\| grey \| Grey \|"),  # Joey's marker named after it (§10.9 table)
]


def doc_name(rel, word, line):
    return any(rel == f and word == w and (rx is None or re.search(rx, line)) for f, w, rx in DOC_NAMES)


def doc_name_token(line, start, end, word):
    """True when the flagged word at line[start:end] is part of a name, not a word: a path or file name, an identifier
    or a British/American pair."""
    a, b = start, end
    while a > 0 and not line[a - 1].isspace():
        a -= 1
    while b < len(line) and not line[b].isspace():
        b += 1
    tok = line[a:b].lstrip("([{*_~\"“‘'").rstrip(")]}*.,;:!?…~\"”’'")
    if "_" in tok or re.search(r"[a-z][A-Z]", tok) or re.search(r"\w\.\w", tok):
        return True                                          # identifier, file.ext
    if re.search(r"(^|-)[a-z]\d+\b", tok) and "-" in tok:
        return True                                          # colour-s3, colour-l4 (folder names)
    if "/" in tok:
        parts = tok.split("/")
        if tok[:1] in "~/." or tok.endswith("/") or american(word).lower() in (p.lower() for p in parts):
            return True                                      # a path, or colour/color
    return False


# A quoted or code span may run across a line break, but not across a blank line, and is at most 400 characters.
DOC_QUOTED_MULTI = re.compile(r'`(?:[^`\n]|\n(?![ \t]*\n)){1,400}?`|“(?:[^”\n]|\n(?![ \t]*\n)){1,400}?”'
                              r'|"(?:[^"\n]|\n(?![ \t]*\n)){1,400}?"')


def doc_protected(text):
    """Character ranges of one doc's text that quote something else: fenced blocks, then code spans, quotes, URLs and
    link targets (a span may cross a line break)."""
    spans, fence, pos = [], None, 0
    for line in text.split("\n"):
        end = pos + len(line) + 1
        if DOC_FENCE.match(line):
            fence = pos if fence is None else spans.append((fence, end))
        pos = end
    if fence is not None:
        spans.append((fence, len(text)))
    def inside(i):
        return any(a <= i < b for a, b in spans)
    found = []
    for rx in (DOC_QUOTED_MULTI, DOC_QUOTED):
        for m in rx.finditer(text):
            if not inside(m.start()):
                found.append((m.start(), m.end()))
    return spans + found


def doc_matches(rel, text):
    """(position, word) of every British word in one doc's prose."""
    spans = doc_protected(text)
    starts = [0] + [i + 1 for i, ch in enumerate(text) if ch == "\n"]
    for m in BRITISH.finditer(text):
        word = m.group(0)
        if ISE_OK.match(word) or GREY_OK.match(word) or word.lower() in DOC_OK:
            continue
        if any(a <= m.start() < b for a, b in spans):
            continue
        ls = text.rfind("\n", 0, m.start()) + 1
        le = text.find("\n", m.end())
        line = text[ls:le if le >= 0 else len(text)]
        if doc_name(rel, word, line):
            continue
        if doc_name_token(line, m.start() - ls, m.end() - ls, word):
            continue
        yield m.start(), word


def doc_prose_findings(rel, text):
    """Findings in one engineering doc's prose."""
    lines = text.split("\n")
    def line_of(i):
        return text.count("\n", 0, i) + 1
    for i, word in doc_matches(rel, text):
        n = line_of(i)
        yield rel, n, word, f"British spelling (write '{american(word)}')", lines[n - 1].strip()
    spans = doc_protected(text)
    pos = 0
    for n, line in enumerate(lines, 1):                      # line by line: TICK_UI anchors on a line's start
        for rx, why in ((TICK_UI, "British 'tick' (checkbox sense: check / select / checked)"),
                        (DMY, "day-month-year date")):
            for m in rx.finditer(line):
                if not any(a <= pos + m.start() < b for a, b in spans):
                    yield rel, n, m.group(0).strip(" .!?;:(“\"‘'"), why, line.strip()
        pos += len(line) + 1


def doc_paths(root):
    """Every Markdown file under docs/ that `note_findings` does not already check."""
    docs = os.path.join(root, "docs")
    strict = {os.path.join(docs, d) for d in ("release-notes", "guides")}
    for dp, dn, fn in os.walk(docs):
        dn[:] = sorted(d for d in dn if not d.startswith(".") and not d.startswith("Blackmagic")
                       and os.path.join(dp, d) not in strict)
        for f in sorted(fn):
            if not f.endswith(".md") or f.endswith("-changelog.md"):
                continue
            if os.path.basename(dp) == "manual" and dp == os.path.join(docs, "manual") and f != "OUTLINE.md":
                continue                                         # the manual's chapters: note_findings, strictly
            yield os.path.join(dp, f)


def doc_findings(root):
    for path in doc_paths(root):
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
        SCANNED[0] += 1
        yield from doc_prose_findings(os.path.relpath(path, root), text)


# Doc prose (doc_prose_findings) the rules must FAIL and must PASS, as (file, text).
DOC_SELF_CHECK_FAIL = [
    ("docs/X.md", "The colour is wrong."), ("docs/X.md", "**Colours:** none."), ("docs/X.md", "### 4.1 Colours\n"),
    ("docs/X.md", "an unrecognised code"), ("docs/X.md", "the box is ticked."), ("docs/X.md", "on 30 July 2026"),
    ("docs/X.md", "the 16-colour sweep"), ("docs/X.md", "> a callout about behaviour"),
    ("docs/MARKER_EXPORT_PLAN.md", "a grey patch is Grey in Avid"),     # lowercase "grey" here is a word
]
DOC_SELF_CHECK_PASS = [
    ("docs/X.md", "the `colour` local"), ("docs/X.md", 'the brief says "Highlight colour"'),
    ("docs/X.md", "the `[EDR] colour\nstate installed` line"), ("docs/X.md", "“reproduced under\n**Licences**”"),
    ("docs/X.md", "```\nno colour management\n```"), ("docs/X.md", "in build/colour-s3/ and colour-s3"),
    ("docs/X.md", "colour/color both"), ("docs/X.md", "`AIR-COLOUR-TEST.md` and AIR-COLOUR-TEST.md"),
    ("docs/X.md", "pq_colour_patches.mov, colourDescription"), ("docs/X.md", "the Python analyses"),
    ("docs/X.md", "the Kaiser window"), ("docs/X.md", "the window is ticked by\nthe pacer"),
    ("docs/MARKER_EXPORT_PLAN.md", "Gold and Grey"), ("docs/MARKER_EXPORT_PLAN.md", "| grey | Grey | Black |"),
]


def self_check():
    """Return the SELF_CHECK strings the rules get wrong, and any way the argument and zero-file guards fail."""
    here = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    wrong = []
    if not is_repo_root(here):
        wrong.append(f"the repo root is refused as a root: {here!r}")
    for bad_root in (os.path.abspath(__file__), os.path.join(here, "App"), os.path.join(here, "scripts"),
                     os.path.join(here, "no-such-folder")):
        if is_repo_root(bad_root):
            wrong.append(f"a non-root is accepted as the root: {bad_root!r}")
    with tempfile.TemporaryDirectory() as empty:
        for logs in (False, True):
            if scan(empty, logs=logs)[1] != 0:
                wrong.append(f"an empty folder counts files read (logs={logs})")
    wrong += [f"should FAIL but passes: {t!r}" for t in SELF_CHECK_FAIL if not list(check_text(t))]
    wrong += [f"should PASS but fails ({[w for w, _ in check_text(t)]}): {t!r}" for t in SELF_CHECK_PASS
              if list(check_text(t))]
    wrong += [f"doc prose should FAIL but passes: {t!r}" for r, t in DOC_SELF_CHECK_FAIL
              if not list(doc_prose_findings(r, t))]
    wrong += [f"doc prose should PASS but fails ({[f[2] for f in doc_prose_findings(r, t)]}): {t!r}"
              for r, t in DOC_SELF_CHECK_PASS if list(doc_prose_findings(r, t))]
    return wrong


def note_findings(root):
    """The release notes, the user manual's chapters and the Sync and Color Guide, line by line, as text (they are all
    user-facing)."""
    paths = [os.path.join(root, "RELEASE_NOTES.md")]
    rn = os.path.join(root, "docs", "release-notes")
    if os.path.isdir(rn):
        # *-changelog.md is skipped: changelogs copy commit titles word for word, and those can't change.
        paths += [os.path.join(rn, f) for f in sorted(os.listdir(rn))
                  if f.endswith(".md") and not f.endswith("-changelog.md")]
    manual = os.path.join(root, "docs", "manual")
    if os.path.isdir(manual):
        # The user manual's chapters (Robbie, 2026-11-27). OUTLINE.md is a planning document that quotes code, so it is skipped.
        paths += [os.path.join(manual, f) for f in sorted(os.listdir(manual))
                  if f.endswith(".md") and f != "OUTLINE.md"]
    guides = os.path.join(root, "docs", "guides")
    if os.path.isdir(guides):
        # The Sync and Color Guide, bundled as Help ▸ Sync and Color Guide (Robbie, 2026-11-28).
        paths += [os.path.join(guides, f) for f in sorted(os.listdir(guides)) if f.endswith(".md")]
    for path in paths:
        if not os.path.isfile(path):
            continue
        rel = os.path.relpath(path, root)
        SCANNED[0] += 1
        with open(path, encoding="utf-8") as fh:
            for line, text in enumerate(fh, 1):
                if any(rel == p and s in text for p, s in NOTES_ALLOW):
                    continue
                for word, why in check_text(text):
                    yield rel, line, word, why, text.strip()


def main():
    wrong = self_check()
    if wrong:
        print("check-us-spelling: SELF-CHECK FAILED, the rules are wrong:\n  " + "\n  ".join(wrong))
        return 2
    args = sys.argv[1:]
    logs = "--logs" in args
    args = [a for a in args if a != "--logs"]
    if len(args) > 1:
        print("check-us-spelling: takes one argument, the repo root, or none. Run it bare.")
        return 2
    root = os.path.abspath(args[0] if args else os.path.join(os.path.dirname(__file__), ".."))
    if not is_repo_root(root):
        print(f"check-us-spelling: {args[0]!r} is not the repo root. The argument is the root, never a file or a folder "
              "inside it; run it bare to check this checkout.")
        return 2
    bad, scanned = scan(root, logs=logs)
    if scanned == 0:
        print(f"check-us-spelling: read no files under {root!r}, so nothing was checked.")
        return 2
    if logs:
        for rel, line, word, why, text in bad:
            print(f"{rel}:{line}: {why} '{word}': {text[:120]!r}")
        if bad:
            print(f"\n{len(bad)} finding(s) in log text. Use American spelling, and change every test and soak/report "
                  "script that matches the old text in the same change.")
            return 1
        print(f"check-us-spelling --logs: no British spellings or day-month-year dates in log text ({scanned} files).")
        return 0
    for rel, line, word, why, text in bad:
        print(f"{rel}:{line}: {why} '{word}': {text[:120]!r}")
    if bad:
        print(f"\n{len(bad)} finding(s). Use American spelling, or, for log text built outside a log "
              "call, add it to ALLOW in scripts/check-us-spelling.py.")
        return 1
    print("check-us-spelling: no British spellings or day-month-year dates in user-facing strings, release notes or "
          f"docs/ ({scanned} files).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
