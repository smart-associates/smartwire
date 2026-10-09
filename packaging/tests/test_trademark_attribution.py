"""Every doc we author that names IBM's marks must carry the ownership notice.

Legal posture (RENAME 8/8): the drivers are independent reimplementations, so
nothing we publish may read as IBM-approved or IBM-sourced. Naming a mark
without stating who owns it is exactly the ambiguity that creates. The notice
is one sentence and cheap; discovering a doc without it during legal review is
not. This is a gate rather than a habit because the docs are written by many
hands over time, and the last sweep found five freshly-added INSTALL.md guides
that had the (R) marks on first use but no ownership sentence.

VENDORED UPSTREAM SOURCE IS EXCLUDED. Files inside a fork's own source tree
(driver-src/, and any future *-src/) are IBM's or a third party's own text.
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


# ---------------------------------------------------------------------------
# Second gate: no upstream project name may be the IDENTITY of anything we
# ship.
#
# Found live during licence review: the shipped Python wheel was named `nzpy`,
# declared `Author: IBM` with a named IBM engineer's email address, and pointed
# its Home-page at github.com/ibm/nzpy -- attributing our MODIFIED work to IBM,
# which is the exact misattribution Apache-2.0 sec.4 exists to prevent. The
# SQLAlchemy wheel was named `nzalchemy`, claimed the global `netezza` dialect
# namespace, and depended on upstream's `nzpy` (so pip would have resolved
# IBM's package). The Go module declared itself `github.com/IBM/nzgo/v12`.
#
# Apache-2.0 sec.6 and the MIT/BSD licence covering nzgo both license the CODE
# and expressly grant no right to the licensor's names. Attribution and
# provenance uses ("derived from IBM/nzpy") ARE permitted and are deliberately
# not flagged -- only a name used as our own identity is.
_UPSTREAM_NAMES = ("nz" + "py", "nz" + "alchemy", "nz" + "go")


def _wheel_metadata():
    """(wheel path, name, dist-info payloads) for every shipped wheel."""
    import zipfile

    out = subprocess.run(["git", "ls-files", "*.whl"], cwd=_REPO,
                         capture_output=True, text=True).stdout.split()
    for rel in out:
        with zipfile.ZipFile(os.path.join(_REPO, rel)) as zf:
            payload = {}
            for entry in zf.namelist():
                if entry.endswith(("METADATA", "top_level.txt",
                                   "entry_points.txt")):
                    payload[entry] = zf.read(entry).decode("utf-8", "replace")
            yield rel, os.path.basename(rel), payload


def test_no_shipped_wheel_is_named_after_an_upstream_project():
    offenders = []
    for rel, filename, payload in _wheel_metadata():
        for name in _UPSTREAM_NAMES:
            if name in filename.lower():
                offenders.append("%s: filename claims %r" % (rel, name))
        for entry, text in payload.items():
            for line in text.splitlines():
                low = line.lower()
                # Only identity-bearing fields, and only when the value itself
                # is an upstream name. "Derived from IBM/nzpy" in a
                # Description field is required attribution, not a claim.
                if not low.startswith(("name:", "home-page:", "author:",
                                       "author-email:", "requires-dist:")) \
                        and not entry.endswith(("top_level.txt",
                                                "entry_points.txt")):
                    continue
                if any(n in low for n in _UPSTREAM_NAMES):
                    offenders.append("%s (%s): %s" % (rel, entry, line.strip()))
    assert not offenders, (
        "these shipped wheels use an upstream project name as their own "
        "identity: %s. Rename the distribution/import name; keep upstream "
        "names only in attribution and provenance text." % offenders)


def test_no_shipped_wheel_attributes_our_build_to_upstream():
    """Apache-2.0 sec.4: a modified work must not be attributed to the licensor."""
    offenders = []
    ibm = "i" + "bm"
    for rel, _filename, payload in _wheel_metadata():
        for entry, text in payload.items():
            if not entry.endswith("METADATA"):
                continue
            for line in text.splitlines():
                low = line.lower()
                if low.startswith(("author:", "author-email:")) and ibm in low:
                    offenders.append("%s: %s" % (rel, line.strip()))
    assert not offenders, (
        "these shipped wheels name IBM as the author of our MODIFIED work: %s. "
        "The author is Smart Associates Limited; IBM's authorship of the "
        "ORIGINAL belongs in NOTICE, LICENSE and the per-file modification "
        "headers." % offenders)


def test_go_module_path_is_ours():
    """A module path is an identity claim: `go get` resolves it to a repo."""
    gomods = subprocess.run(["git", "ls-files", "*go.mod"], cwd=_REPO,
                            capture_output=True, text=True).stdout.split()
    assert gomods, "expected at least one go.mod to be tracked"
    offenders = []
    for rel in gomods:
        with open(os.path.join(_REPO, rel), encoding="utf-8") as handle:
            for line in handle:
                if not line.startswith(("module ", "require ", "replace ")):
                    continue
                if any(n in line.lower() for n in _UPSTREAM_NAMES):
                    offenders.append("%s: %s" % (rel, line.strip()))
    assert not offenders, (
        "these go.mod lines declare or depend on an upstream module path: %s. "
        "The shipped module path must be ours." % offenders)


# Markers of the complete text of each licence a shipped fork declares. A
# wheel whose METADATA declares a licence that is not here fails: add the
# licence's markers rather than letting a fork ship unchecked.
_LICENCE_MARKERS = {
    # Apache-2.0 sec.4(a): a copy of the License must travel with the work.
    "Apache-2.0": ("Apache License", "Version 2.0, January 2004",
                   "TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION",
                   "1. Definitions.", "9. Accepting Warranty",
                   "APPENDIX: How to apply the Apache License"),
    # BSD-3-Clause clause 2: a binary redistribution must reproduce the
    # notice, the three conditions and the disclaimer.
    "BSD-3-Clause": ("Redistribution and use in source and binary forms",
                     "Redistributions of source code must retain",
                     "Redistributions in binary form must reproduce",
                     "Neither the name of the copyright holder",
                     "THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDER"),
}


def _declared_licence(zf):
    """The licence a wheel declares: License-Expression, else License."""
    meta = [e for e in zf.namelist() if e.endswith(".dist-info/METADATA")]
    fields = {}
    for line in zf.read(meta[0]).decode("utf-8", "replace").splitlines():
        if line.startswith(("License-Expression:", "License:")):
            key, value = line.split(":", 1)
            fields[key] = value.strip()
    return fields.get("License-Expression") or fields.get("License")


def test_forks_ship_the_full_text_of_their_licence():
    """The complete licence text must be physically inside each wheel.

    Apache-2.0 sec.4(a) and BSD-3-Clause clause 2 both require it; the
    NOTICE file is not sufficient on its own. Checked because upstream
    nzalchemy's own wheels omitted it (its LICENSE sat one directory above
    setup.py, where setuptools never found it). Each wheel is checked
    against the licence its own METADATA declares: the forks are not all
    Apache-2.0 (smartwire-pyida is BSD-3-Clause).
    """
    import zipfile

    wheels = subprocess.run(["git", "ls-files", "*.whl"], cwd=_REPO,
                            capture_output=True, text=True).stdout.split()
    assert wheels, "expected the derivative-work wheels to be tracked"
    problems = []
    for rel in wheels:
        with zipfile.ZipFile(os.path.join(_REPO, rel)) as zf:
            declared = _declared_licence(zf)
            required = _LICENCE_MARKERS.get(declared)
            if required is None:
                problems.append("%s: declares licence %r, which this gate "
                                "does not know; add its markers to "
                                "_LICENCE_MARKERS" % (rel, declared))
                continue
            licences = [e for e in zf.namelist()
                        if e.rsplit("/", 1)[-1] in ("LICENSE", "LICENSE.txt")]
            if not licences:
                problems.append("%s: ships no LICENSE file at all" % rel)
                continue
            blob = "\n".join(zf.read(e).decode("utf-8", "replace")
                             for e in licences)
            missing = [marker for marker in required if marker not in blob]
            if missing:
                problems.append("%s: LICENSE is not the full %s text "
                                "(missing %s)" % (rel, declared, missing))
    assert not problems, (
        "the complete licence text must be inside the distributed "
        "artifact: %s" % problems)
