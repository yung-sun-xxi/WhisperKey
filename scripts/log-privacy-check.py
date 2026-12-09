#!/usr/bin/env python3
"""Fail when a public log line carries an error's text or the user's text.

    scripts/log-privacy-check.py [REPO_ROOT]

What the app logs at `privacy: .public` is readable by anyone who runs
`log show` on the Mac and travels in every sysdiagnose, so it must say nothing
the user said or typed, and nothing an error carries as text (issue #246). An
error's text does: a provider's 401 body quotes a fragment of the API key, a
file error names `/Users/<name>/...`. The errors are logged by
`LogSafe.name(of:)` (Packages/WhisperKeyKit/Sources/LogPrivacy), which gives the
type and case, or an NSError's domain and code, and nothing else.

It scans the Swift files of WhisperKey/ and Packages/WhisperKeyKit/Sources/
(not .build, not Tests), and fails, naming file:line, on a line that has
`privacy: .public` and one of

  - an error's text: `String(describing: error`, `String(describing: failure`
    or `String(describing: $0`; `\\(error, privacy: .public)` or
    `\\(failure, privacy: .public)`; `.localizedDescription`;
  - the user's text: an interpolation `\\(<expr>, privacy: .public)` whose last
    path component is a text-like word (text, transcript, transcription, typed,
    clipboard, content, message, matched whole and case-insensitively), so
    `\\(text.count, privacy: .public)` passes and
    `\\(entry.text, privacy: .public)` fails.

A comment line (`//`) is skipped. A line-based check: an interpolation split
over two lines is not seen.

Exit 0 when clean, 1 when a line is flagged, 2 on bad input.
scripts/verify.sh runs it in every mode; nothing else carries the command.
"""
import os
import re
import sys

DIRS = ["WhisperKey", "Packages/WhisperKeyKit/Sources"]

PUBLIC = re.compile(r"privacy:\s*\.public")
ERROR_TEXT = re.compile(
    r"String\(describing:\s*(error|failure|\$0)\b"
    r"|\\\((error|failure),\s*privacy:\s*\.public"
    r"|\.localizedDescription\b"
)
# An interpolation whose value is logged publicly: `\(<expr>, privacy: .public)`.
INTERPOLATION = re.compile(r"\\\(([^\\]*?),\s*privacy:\s*\.public\s*\)")
TEXT_WORDS = {"text", "transcript", "transcription", "typed", "clipboard", "content", "message"}


def swift_files(root):
    for d in DIRS:
        for folder, dirs, names in os.walk(os.path.join(root, d)):
            dirs[:] = sorted(x for x in dirs if x not in (".build", "Tests"))
            for name in sorted(names):
                if name.endswith(".swift"):
                    yield os.path.join(folder, name)


def last_component(expr):
    """The last identifier of a path expression: `entry.text` -> `text`,
    `self.transcript?` -> `transcript`, `text.count` -> `count`."""
    words = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", expr)
    return words[-1] if words else ""


def check_line(line):
    """The reasons one source line is flagged; empty when it is clean."""
    if line.lstrip().startswith("//") or not PUBLIC.search(line):
        return []
    reasons = []
    if ERROR_TEXT.search(line):
        reasons.append("an error's text at .public (use LogSafe.name(of:))")
    for match in INTERPOLATION.finditer(line):
        expr = match.group(1).strip()
        if last_component(expr).lower() in TEXT_WORDS:
            reasons.append(f"the user's text at .public: \\({expr}, ...)")
    return reasons


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    missing = [d for d in DIRS if not os.path.isdir(os.path.join(root, d))]
    if missing:
        print("log-privacy-check: no " + ", ".join(missing) + " under " + root, file=sys.stderr)
        return 2
    problems = []
    for path in swift_files(root):
        rel = os.path.relpath(path, root)
        with open(path, encoding="utf-8") as f:
            for number, line in enumerate(f, 1):
                for reason in check_line(line):
                    problems.append(f"{rel}:{number}: {reason}")
    for p in problems:
        print(p)
    if problems:
        print(f"log-privacy-check: {len(problems)} line(s) put an error's text or the user's text in the public log")
        return 1
    print("log-privacy-check: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
