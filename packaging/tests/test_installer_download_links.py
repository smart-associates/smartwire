"""The Download table in installers/README.md must list every committed installer.

Each row links to a Scarf Gateway URL that redirects to the installer file.
The table is written by hand, so a release can add, remove or rename an
installer and leave the table stale. This test fails in that case: every
installer file in installers/ must have exactly one row, and the link of the
row must name the same version, platform and package as the file name.
"""
import os
import re

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), os.pardir, os.pardir))
INSTALLERS = os.path.join(REPO_ROOT, "installers")
README = os.path.join(INSTALLERS, "README.md")

FILE_RE = re.compile(
    r"^(?P<platform>macos|redhat_fedora|ubuntu_debian|windows)-"
    r"(?P<package>smartwire(?:-[a-z]+)?)-(?P<version>\d+\.\d+\.\d+)\.(?P<ext>pkg|rpm|deb|msi)$")
ROW_RE = re.compile(
    r"^\| \[`(?P<file>[^`]+)`\]\(https://smartassociates\.gateway\.scarf\.sh/smartwire/"
    r"(?P<version>[^/]+)/(?P<platform>[^/]+)/(?P<package>[^/.]+)\.(?P<ext>[a-z]+)\) \|$")


def _installer_files():
    return sorted(f for f in os.listdir(INSTALLERS) if FILE_RE.match(f))


def _download_rows():
    with open(README, encoding="utf-8") as fh:
        return [m.groupdict() for m in map(ROW_RE.match, fh.read().splitlines()) if m]


def test_every_installer_has_one_download_row():
    files = _installer_files()
    assert files, "no installer files found in installers/"
    listed = [r["file"] for r in _download_rows()]
    assert sorted(listed) == files, (
        "installers/README.md Download table does not match installers/: "
        f"missing {sorted(set(files) - set(listed))}, "
        f"extra {sorted(set(listed) - set(files))}, "
        f"listed twice {sorted({f for f in listed if listed.count(f) > 1})}")


def test_each_download_link_names_its_file():
    for row in _download_rows():
        m = FILE_RE.match(row["file"])
        assert m, f"row names an unknown file: {row['file']}"
        for key in ("version", "platform", "package", "ext"):
            assert row[key] == m.group(key), (
                f"{row['file']}: link {key} is {row[key]!r}, file name says {m.group(key)!r}")


DBEAVER_RE = re.compile(
    r"\[`(?P<file>smartwire-dbeaver-(?P<fver>\d+\.\d+\.\d+)\.v\d+\.zip)`\]"
    r"\(https://smartassociates\.gateway\.scarf\.sh/smartwire-dbeaver/"
    r"(?P<lver>[^/]+)/(?P<lfile>[^/)]+)\)")


def _dbeaver_link(text=None):
    if text is None:
        with open(os.path.join(REPO_ROOT, "README.md"), encoding="utf-8") as fh:
            text = fh.read()
    return DBEAVER_RE.search(text)


def test_dbeaver_link_has_scarf_form_and_matching_version():
    m = _dbeaver_link()
    assert m, "README.md has no Scarf link for the DBeaver plug-in zip"
    assert m["lfile"] == m["file"], "link file name differs from the link text"
    assert m["lver"] == m["fver"], "link version differs from the zip version"


def test_dbeaver_guard_fires_on_a_stale_or_direct_link():
    good = ("[`smartwire-dbeaver-0.2.15.v1.zip`](https://smartassociates.gateway.scarf.sh/"
            "smartwire-dbeaver/0.2.15/smartwire-dbeaver-0.2.15.v1.zip)")
    assert _dbeaver_link(good)
    assert _dbeaver_link(good.replace("/0.2.15/smartwire-dbeaver-0.2.15.v1", "/0.2.14/smartwire-dbeaver-0.2.15.v1"))["lver"] != "0.2.15"
    assert not _dbeaver_link(good.replace("smartassociates.gateway.scarf.sh", "github.com"))
