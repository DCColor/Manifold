#!/usr/bin/env python3
"""check-log-gates: every script that reads a gated log line is launched with the variable that turns it on.

Test-hook batch B (docs/TEST_HOOK_AUDIT.md §11) put two groups of live log lines behind launch-time variables:

  MANIFOLD_LIVE_PROBES=1   the live probes: [AV-CONTENT], [AV-LAG], [STARVE]/[ZERO]
  MANIFOLD_LIVE_VERBOSE=1  the per-second lines: [LIVECLOCK] depth=, [WHEP-SR] a#… v#…, [SRT-AU] +Ns, [WHEP-RTP] +Ns,
                           [WHEP-DECODE] +Ns, [NDI-AUDIO] renderer:

A harness that reads one of them from a build launched without its variable finds no lines, and a reader that counts
lines can report that as "nothing wrong". This script fails when:

  - a script under scripts/ reads a gated tag and is not in READERS below, or
  - a reader's launcher has no launch line, or a launch line that does not set the variable.

Comment lines are not reads. Docs (*.md), test fixtures (*.test.mjs) and this script are not scanned.

Run it bare from anywhere in the checkout: `python3 scripts/check-log-gates.py`. Exit 0 clean, 1 findings, 2 the
self-check failed or no scripts were read.
"""
import os
import re
import sys
import tempfile

PROBES = "MANIFOLD_LIVE_PROBES"
VERBOSE = "MANIFOLD_LIVE_VERBOSE"

# Gated tag → the variable that turns it on. Matched as text, with or without regex escapes (`\[AV-LAG\]`).
GATES = [
    (re.compile(r"AV-CONTENT"), PROBES),
    (re.compile(r"AV-LAG"), PROBES),
    (re.compile(r"\\?\[STARVE\\?\]"), PROBES),
    (re.compile(r"\\?\[ZERO\\?\]"), PROBES),
    (re.compile(r"LIVECLOCK\\?\]\s*depth"), VERBOSE),
    (re.compile(r"WHEP-SR\\?\]\s*a#"), VERBOSE),
    (re.compile(r"SRT-AU\\?\]\s*\\?\+"), VERBOSE),
    (re.compile(r"WHEP-RTP\\?\]\s*\\?\+"), VERBOSE),
    (re.compile(r"WHEP-DECODE"), VERBOSE),
    (re.compile(r"NDI-AUDIO\\?\]\s*renderer"), VERBOSE),
]

# Reader (path under scripts/) → (launcher, the pattern that picks out its launch lines). Every launch line must set
# each variable the reader needs.
LAUNCHERS = {
    "soak/go.sh": re.compile(r'caffeinate .*"\$APP/Contents/MacOS/Manifold"'),
    "soak/repro/run.sh": re.compile(r'caffeinate -dims "\$APP"'),
    "decklink-loopback/linkpace.sh": re.compile(r'"\$APPB/Contents/MacOS/Manifold"'),
    "verify-4e1.sh": re.compile(r'"\$NEW"'),
    "live-sync/run.py": re.compile(r"env\.update\(MANIFOLD_DEBUG_STREAMS_SANDBOX="),   # the environment its one Popen uses
}
READERS = {
    "soak/soak.mjs": "soak/go.sh",
    "soak/soaklog.mjs": "soak/go.sh",
    "soak/analysis/avcontent.py": "soak/go.sh",
    "soak/analysis/avlag.py": "soak/go.sh",
    "soak/analysis/extract.py": "soak/go.sh",
    "soak/go.sh": "soak/go.sh",
    "soak/repro/run.sh": "soak/repro/run.sh",
    "decklink-loopback/linkpace-summary.py": "decklink-loopback/linkpace.sh",
    "decklink-loopback/linkpace.sh": "decklink-loopback/linkpace.sh",
    "verify-4e1.sh": "verify-4e1.sh",
    "live-sync/run.py": "live-sync/run.py",
    "live-sync/delay.py": "live-sync/run.py",
}
# Not readers: they name a tag without reading a log.
NOT_READERS = {
    "check-us-spelling.py",      # AV-LAG in its ALLOW list and self-check strings
    "check-log-gates.py",        # this script
    "release-mac.sh",            # the tags in a comment
}
SCANNED_SUFFIXES = (".sh", ".zsh", ".py", ".mjs", ".js")
COMMENT = re.compile(r"^\s*(#|//|\*|/\*)")


def code_lines(text):
    """The lines of a script that are not comments."""
    return [line for line in text.split("\n") if not COMMENT.match(line)]


def needs(text):
    """The variables a script's code needs, from the gated tags it names."""
    found = set()
    for line in code_lines(text):
        for rx, var in GATES:
            if rx.search(line):
                found.add(var)
    return found


def launch_findings(scripts, launcher, need):
    """Findings for one launcher: it must exist, have a launch line, and set every needed variable on each."""
    path = os.path.join(scripts, launcher)
    if not os.path.isfile(path):
        return [f"{launcher}: launcher missing"]
    with open(path, encoding="utf-8") as fh:
        lines = [line for line in code_lines(fh.read()) if LAUNCHERS[launcher].search(line)]
    if not lines:
        return [f"{launcher}: no launch line matches {LAUNCHERS[launcher].pattern!r}"]
    out = []
    for line in lines:
        for var in sorted(need):
            if not re.search(rf"\b{var}=(['\"]?)1\b\1", line):
                out.append(f"{launcher}: launch line does not set {var}=1: {line.strip()[:140]!r}")
    return out


def check(scripts):
    """(findings, scripts read) for one scripts/ folder."""
    out, read, need_by_launcher = [], 0, {}
    for dp, dn, fn in os.walk(scripts):
        dn[:] = sorted(d for d in dn if not d.startswith(".") and d not in ("node_modules", "__pycache__"))
        for f in sorted(fn):
            if not f.endswith(SCANNED_SUFFIXES) or f.endswith(".test.mjs"):
                continue
            path = os.path.join(dp, f)
            rel = os.path.relpath(path, scripts)
            if rel in NOT_READERS:
                continue
            with open(path, encoding="utf-8", errors="replace") as fh:
                need = needs(fh.read())
            read += 1
            if not need:
                continue
            if rel not in READERS:
                out.append(f"{rel}: reads a gated tag ({', '.join(sorted(need))}) and is not in READERS in "
                           "scripts/check-log-gates.py. Add it, with the launcher that sets the variable.")
                continue
            need_by_launcher.setdefault(READERS[rel], set()).update(need)
    for launcher, need in sorted(need_by_launcher.items()):
        if launcher not in LAUNCHERS:
            out.append(f"{launcher}: named as a launcher but has no entry in LAUNCHERS")
            continue
        out += launch_findings(scripts, launcher, need)
    return out, read


def self_check():
    """Plant readers in a scratch scripts/ folder and check the verdicts. Returns what the rules get wrong."""
    wrong = []
    def run(files):
        with tempfile.TemporaryDirectory() as d:
            for rel, text in files.items():
                os.makedirs(os.path.dirname(os.path.join(d, rel)), exist_ok=True)
                with open(os.path.join(d, rel), "w", encoding="utf-8") as fh:
                    fh.write(text)
            return check(d)[0]
    go_ok = 'MANIFOLD_LIVE_PROBES=1 MANIFOLD_LIVE_VERBOSE=1 caffeinate -dims "$APP/Contents/MacOS/Manifold" > "$LOG"\n'
    go_probes_only = 'MANIFOLD_LIVE_PROBES=1 caffeinate -dims "$APP/Contents/MacOS/Manifold" > "$LOG"\n'
    cases = [
        ("an unlisted reader", {"new/reader.py": "re.compile(r'\\[AV-LAG\\] tick=')\n"}, True),
        ("a listed reader whose launcher sets the variable", {"soak/analysis/avlag.py": "r'\\[AV-LAG\\]'\n",
                                                              "soak/go.sh": go_ok}, False),
        ("a reader needing VERBOSE from a launcher with PROBES only",
         {"soak/analysis/avlag.py": "r'\\[LIVECLOCK\\] depth='\n", "soak/go.sh": go_probes_only}, True),
        ("a reader whose launcher is missing", {"soak/analysis/avlag.py": "r'\\[AV-LAG\\]'\n"}, True),
        ("a launcher with no launch line", {"soak/analysis/avlag.py": "r'\\[AV-LAG\\]'\n", "soak/go.sh": "echo hi\n"},
         True),
        ("a tag in a comment only", {"new/notes.sh": "# reads [AV-LAG] one day\n"}, False),
        ("[WHEP-SRFIT] is not [WHEP-SR] a#", {"new/srfit.sh": 'grep "\\[WHEP-SRFIT\\] window"\n'}, False),
        ("[WHEP-SR] a#… is gated", {"new/sr.py": "r'\\[WHEP-SR\\] a#(\\d+)'\n"}, True),
    ]
    for name, files, should_fail in cases:
        if bool(run(files)) != should_fail:
            wrong.append(f"{name}: expected {'a finding' if should_fail else 'clean'}")
    return wrong


def main():
    wrong = self_check()
    if wrong:
        print("check-log-gates: SELF-CHECK FAILED, the rules are wrong:\n  " + "\n  ".join(wrong))
        return 2
    if sys.argv[1:]:
        print("check-log-gates: takes no arguments. Run it bare.")
        return 2
    scripts = os.path.dirname(os.path.abspath(__file__))
    out, read = check(scripts)
    if read == 0:
        print(f"check-log-gates: read no scripts under {scripts!r}, so nothing was checked.")
        return 2
    for line in out:
        print(line)
    if out:
        print(f"\n{len(out)} finding(s). See docs/TEST_HOOK_AUDIT.md §11.4.")
        return 1
    print(f"check-log-gates: every reader of a gated log line is launched with its variable ({read} scripts read).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
