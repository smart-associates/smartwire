"""#116: BSD tools on macOS stop option parsing at the first operand, so
`chmod 0644 -- file` reads "--" as a file name and fails. Every shipped
shell script must put "--" before the mode or owner operand, or omit it."""
import os
import re
import subprocess

_REPO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
_BAD = re.compile(r"\b(chmod|chown|chgrp)\s+[^-\s]\S*\s+--(\s|$)")


def test_no_double_dash_after_mode_or_owner():
    files = subprocess.run(["git", "ls-files", "*.sh"], cwd=_REPO, check=True,
                           capture_output=True, text=True).stdout.split()
    bad = []
    for f in files:
        with open(os.path.join(_REPO, f), encoding="utf-8", errors="replace") as fh:
            for no, line in enumerate(fh, 1):
                if not line.lstrip().startswith("#") and _BAD.search(line):
                    bad.append("%s:%d: %s" % (f, no, line.strip()))
    assert not bad, "BSD tools reject '--' after the operand:\n" + "\n".join(bad)


def test_pattern_catches_the_116_form():
    assert _BAD.search('chmod 0644 -- "$t"')
    assert not _BAD.search('chmod 0644 "$t"')
    assert not _BAD.search('rm -f -- "$t"')
