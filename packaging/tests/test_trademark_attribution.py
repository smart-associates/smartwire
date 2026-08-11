"""Every doc we author that names IBM's marks must carry the ownership notice.

Legal posture (RENAME 8/8): the drivers are independent reimplementations, so
nothing we publish may read as IBM-approved or IBM-sourced. Naming a mark
without stating who owns it is exactly the ambiguity that creates. The notice
is one sentence and cheap; discovering a doc without it during legal review is
not. This is a gate rather than a habit because the docs are written by many
hands over time, and the last sweep found five freshly-added INSTALL.md guides
that had the (R) marks on first use but no ownership sentence.

VENDORED UPSTREAM SOURCE IS EXCLUDED. Files inside a fork's own source tree
(nzgo-src/, and any future *-src/) are IBM's or a third party's own text.
Appending our trademark notice to someone else's README would misrepresent who
wrote it -- the opposite of the honesty this rule exists to enforce. Our
attribution belongs in the files WE author about those forks.
"""
import os
import subprocess

_HERE = os.path.dirname(os.path.abspath(__file__))
_REPO = os.path.abspath(os.path.join(_HERE, "..", ".."))

_OWNERSHIP = "trademarks or registered trademarks of International Business Machines"
# Assembled at runtime so this file does not itself contain a bare mark that a
# careless grep would report as an unattributed use.
_MARKS = ("netezza", "puredata", "ibm")

# Path segments that mean "this is upstream's own text, not ours".
_VENDORED = ("-src/", "/vendor/", "/third_party/")


def _tracked_docs():
    out = subprocess.run(["git", "ls-files", "*.md"], cwd=_REPO,
                         capture_output=True, text=True).stdout.split()
    return [p for p in out if not any(v in "/" + p for v in _VENDORED)]


def test_docs_naming_ibm_marks_carry_the_ownership_notice():
    offenders = []
    for rel in _tracked_docs():
        path = os.path.join(_REPO, rel)
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
        except OSError:
            continue
        lowered = text.lower()
        if not any(m in lowered for m in _MARKS):
            continue
        if _OWNERSHIP not in text:
            offenders.append(rel)
    assert not offenders, (
        "these authored docs name IBM's marks without the ownership notice: %s. "
        "Append the standard sentence (see any smartwire-drivers/*/README.md "
        "footer). If the file is vendored upstream source, it belongs under a "
        "path this test excludes -- do not edit someone else's README to add "
        "our notice." % offenders)
