"""Offline: README-SMART names a release for every shipped fix (#245).

README-SMART.md kept the heading "Next release (December 2026)" for the
fixes #146, #154, #187 and #188, which shipped in smart.21. A user of the
wheel read that they were not released. The README of the wheel must
have no "Next release" or "Unreleased" heading, and its version heading
must name the version in _version.py.

Run: python3 test/readme_release_245_test.py
"""
import os
import re
import sys

SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                   "driver-src")


def test_no_unreleased_heading():
    with open(os.path.join(SRC, "README-SMART.md"), encoding="utf8") as f:
        text = f.read()
    bad = [l for l in text.splitlines()
           if l.startswith("#") and re.search(r"next release|unreleased",
                                              l, re.I)]
    assert not bad, "README-SMART.md has unreleased headings: %r" % bad
    with open(os.path.join(SRC, "smartwire", "_version.py")) as f:
        version = re.search(r'version = "([^"]+)"', f.read()).group(1)
    # #941: since 0.2.12 the version is the SmartWire release number (for
    # example 0.2.12). Before, it was "1.17.6+smart.N" and the section
    # heading named "smart.N". Both forms are accepted here.
    smart = version.split("+")[1] if "+" in version else version
    assert re.search(r"^## %s \(" % re.escape(smart), text, re.M), \
        "README-SMART.md has no section for %s" % smart
    assert text.splitlines()[0].endswith("(`%s`)" % version), \
        text.splitlines()[0]
    print("ok   README-SMART.md: no unreleased heading; %s has a section"
          % smart)


if __name__ == "__main__":
    try:
        test_no_unreleased_heading()
    except AssertionError as exc:
        print("FAIL test_no_unreleased_heading: %s" % exc)
        sys.exit(1)
    print("all 1 README release tests passed")
