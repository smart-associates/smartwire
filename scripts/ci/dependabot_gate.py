#!/usr/bin/env python3
"""Decide whether a Dependabot PR may be merged by the merge gate.

smart-associates-infra#148. The classifier (``decide``) is a copy of
Ringerrr/nz_controller scripts/ci/dependabot_gate.py (#690); keep the copies
the same. This copy adds ``scope``: every file the PR changes must be on the
repo's list of files that CI tests (.github/dependabot-gate-paths.txt), and
every commit on the PR must come from Dependabot.

Usage (decide and scope print "merge" or "manual: <reason>" and exit 0; the
workflow branches on the printed word):

    dependabot_gate.py decide BRANCH < commit-message
    dependabot_gate.py scope POLICY FILES_JSON AUTHORS_JSON [GATE_LOGIN]
    dependabot_gate.py workflows POLICY FILES_JSON

``workflows`` prints, one per line, the workflows other than ci that must
also pass on the head commit for these files (#130). It prints nothing when
ci alone tests them.

FILES_JSON is the list of changed paths. AUTHORS_JSON is the list of commit
author logins on the PR (null for a commit with no GitHub account).
GATE_LOGIN is the bot login of the gate's own GitHub App (#181). Its commits
are the merges of main that the update-branch API makes; they are allowed
next to Dependabot's commits, never instead of them.

Dependabot's commit metadata no longer carries update-type, so the class of
each bump is worked out from the "from X to Y" pairs in the message:

* every pair must parse as a dotted numeric version;
* patch or minor only. On 0.x a minor bump counts as major, and on 0.0.x so
  does a patch bump;
* nothing parsed at all (a digest-only Docker bump, an unfamiliar format) is
  manual. The gate only says yes to what it understood.
"""
import fnmatch
import json
import re
import sys

# "Bumps [x](url) from 1.2 to 1.3." / "Updates `x` from 1.2 to 1.3" /
# "| [x](url) | `1.2` | `1.3` |"
_PAIR_PATTERNS = (
    # Greedy: a lazy match stops at the first dot ("1.13.2" -> "1"); the
    # sentence's own full stop is stripped in _parse.
    re.compile(r"\bfrom `?v?([0-9][0-9A-Za-z.+-]*)`? to `?v?([0-9][0-9A-Za-z.+-]*)`?", re.M),
    re.compile(r"^\|[^|\n]*\|\s*`v?([^`]+)`\s*\|\s*`v?([^`]+)`\s*\|", re.M),
)
_GROUP_COUNT = re.compile(r"^.*\bgroup\b.*\bwith (\d+) updates?\b", re.I)
_UPDATES_LINE = re.compile(r"^Updates `([^`]+)` from ", re.M)
# Lines that change a dependency without a "from X to Y" pair the gate can
# check: a new dependency, a requirement change, a removal.
_UNCHECKABLE = re.compile(r"^(?:Updates `[^`]+` to |Updates the requirements on |Removes `)", re.M)
_TABLE_ROW = re.compile(r"^\|\s*\[", re.M)
_NUMERIC = re.compile(r"^(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:\.\d+)*$")

DEPENDABOT_LOGINS = ("dependabot[bot]",)


def _parse(v):
    m = _NUMERIC.match(v.strip().rstrip("."))
    if not m:
        return None
    return tuple(int(x) if x is not None else 0 for x in m.groups())


def classify(old, new):
    """'patch', 'minor', 'major' or None when either side is not numeric."""
    a, b = _parse(old), _parse(new)
    if a is None or b is None:
        return None
    if b <= a:
        return "major"  # a downgrade or no-op is never routine
    if a[0] != b[0]:
        return "major"
    if a[0] == 0:
        if a[1] != b[1]:
            return "major"
        if a[1] == 0:
            return "major"  # 0.0.x: every bump may break
        return "minor"
    return "minor" if a[1] != b[1] else "patch"


def pairs(message):
    found = []
    for pat in _PAIR_PATTERNS:
        found.extend(pat.findall(message))
    return found


def decide(message, branch=""):
    if "dependabot" not in message.lower():
        return "manual: not a Dependabot commit"
    found = pairs(message)
    if not found:
        return "manual: no version pairs found"
    m = _UNCHECKABLE.search(message)
    if m:
        return "manual: a line the gate cannot check: %s" % m.group(0).strip()
    rows = len(_TABLE_ROW.findall(message))
    if rows != len(_PAIR_PATTERNS[1].findall(message)):
        return "manual: a table row without two versions"
    # A group commit names its size on the first line ("... group across 1
    # directory with 10 updates") and has one "Updates `x` from A to B" line
    # per dependency (with or without a table). A count that does not match
    # means an update the gate did not read.
    m = _GROUP_COUNT.match(message.splitlines()[0])
    if m:
        names = set(_UPDATES_LINE.findall(message))
        if len(names) != int(m.group(1)):
            return "manual: the group names %s updates but the message lists %d" % (m.group(1), len(names))
    for old, new in found:
        kind = classify(old, new)
        if kind is None:
            return "manual: unparsed version %s -> %s" % (old, new)
        if kind == "major":
            return "manual: major bump %s -> %s" % (old, new)
    return "merge"


CI_WORKFLOW = "ci"


def load_policy3(text):
    """[(glob, command, workflow)] from the policy file.

    One entry per line: "glob | commands" or "glob | commands | workflow".
    '#' starts a comment. fnmatch '*' also matches '/'. The commands are
    text that must stay in the workflow for the glob to be true (the tests
    check it). The workflow is the `name:` of the workflow that tests the
    glob; it defaults to ci. For any other workflow, the gate merges only
    when that workflow also passed on the PR's head commit (#130).
    """
    out = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        parts = [x.strip() for x in line.split("|")]
        glob = parts[0]
        command = parts[1] if len(parts) > 1 else ""
        workflow = parts[2] if len(parts) > 2 and parts[2] else CI_WORKFLOW
        out.append((glob, command, workflow))
    return out


def load_policy(text):
    """[(glob, command)] from the policy file (see load_policy3)."""
    return [(g, c) for g, c, _ in load_policy3(text)]


def load_patterns(text):
    return [glob for glob, _ in load_policy(text)]


def extra_workflows(policy, files):
    """The workflows other than ci that must also pass for these files.

    Each file counts against every entry whose glob matches it, so a file
    that two entries cover needs both workflows. Sorted, no duplicates.
    """
    need = set()
    for path in files:
        for glob, _, workflow in policy:
            if workflow != CI_WORKFLOW and fnmatch.fnmatchcase(path, glob):
                need.add(workflow)
    return sorted(need)


def scope(patterns, files, authors, gate_login=None):
    if not patterns:
        return "manual: the policy file lists no path"
    if not files:
        return "manual: the PR changes no file"
    if not authors:
        return "manual: the PR has no commit"
    allowed = DEPENDABOT_LOGINS + ((gate_login,) if gate_login else ())
    for login in authors:
        if login not in allowed:
            return "manual: a commit on the PR is by %s, not Dependabot" % (login or "an unknown author")
    if not any(login in DEPENDABOT_LOGINS for login in authors):
        return "manual: no commit on the PR is by Dependabot"
    for path in files:
        if not any(fnmatch.fnmatchcase(path, p) for p in patterns):
            return "manual: CI does not test %s (see .github/dependabot-gate-paths.txt)" % path
    return "merge"


def main(argv):
    if len(argv) >= 2 and argv[1] == "decide":
        return decide(sys.stdin.read(), argv[2] if len(argv) > 2 else "")
    if len(argv) in (5, 6) and argv[1] == "scope":
        with open(argv[2]) as f:
            patterns = load_patterns(f.read())
        with open(argv[3]) as f:
            files = json.load(f)
        with open(argv[4]) as f:
            authors = json.load(f)
        return scope(patterns, files, authors, argv[5] if len(argv) == 6 else None)
    if len(argv) == 4 and argv[1] == "workflows":
        with open(argv[2]) as f:
            policy = load_policy3(f.read())
        with open(argv[3]) as f:
            files = json.load(f)
        return "\n".join(extra_workflows(policy, files))
    return ("manual: usage: dependabot_gate.py decide BRANCH | scope POLICY FILES_JSON AUTHORS_JSON [GATE_LOGIN]"
            " | workflows POLICY FILES_JSON")


if __name__ == "__main__":
    print(main(sys.argv))
