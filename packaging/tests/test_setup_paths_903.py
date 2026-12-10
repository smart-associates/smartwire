"""Issue #903: two packages must never ship the same path.

rpm and pkg let two packages install one identical file. Then neither package
owns it alone, so the removal of one package leaves the file, or the removal
of the other deletes a file that the first still needs. Every package
therefore has its own setup directory, the same on rpm, deb and pkg.

The MSI is different: Windows Installer counts the products that install one
component. Two MSIs may install one path only through one shared component
GUID (see renderers._shared_script_guid); a path with two GUIDs fails.
"""
import os
import sys
from collections import defaultdict

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG_DIR = os.path.dirname(HERE)
sys.path.insert(0, PKG_DIR)

import build  # noqa: E402
import verify_artifact as va  # noqa: E402
from manifest_loader import load_manifest  # noqa: E402
from renderers import package_name, setup_dir  # noqa: E402

REPO_MANIFEST = os.path.join(PKG_DIR, "manifest.yaml")


@pytest.fixture(scope="module")
def drivers():
    return load_manifest(REPO_MANIFEST)


def shipped_paths(driver, fmt):
    """Every installed path of one package, from the same expectations the
    installer gate (verify_artifact.py) checks the built package against."""
    if fmt == "rpm":
        files, _ = va._rpm_expected(driver)
        return set(files) | {p.dest for p in driver.payloads["rpm"]}
    if fmt == "deb":
        files, _ = va._deb_expected(driver, "deb")
        return set(files)
    if fmt == "pkg":
        _name, files, _ = va._pkg_expected(driver)
        return set(files)
    raise AssertionError(fmt)


def collisions(drivers, fmt, paths=shipped_paths):
    owners = defaultdict(list)
    for key, drv in sorted(drivers.items()):
        if drv.payloads.get(fmt):
            for path in paths(drv, fmt):
                owners[path].append(key)
    return {p: k for p, k in owners.items() if len(k) > 1}


@pytest.mark.parametrize("fmt", ["rpm", "deb", "pkg"])
def test_no_two_packages_ship_the_same_path(drivers, fmt):
    assert collisions(drivers, fmt) == {}


def test_msi_shared_paths_use_one_component_guid(drivers):
    guids = defaultdict(set)
    for key, drv in sorted(drivers.items()):
        if not drv.payloads.get("msi"):
            continue
        layout = va.msi_expected_layout(drv)
        dirs = layout["directories"]

        def path(d):
            parts = []
            while d in dirs and dirs[d][0]:
                parts.append(dirs[d][1])
                d = dirs[d][0]
            return "/".join(reversed(parts))

        for _fid, (comp, name) in layout["files"].items():
            directory, _keyfile, guid = layout["components"][comp]
            guids[path(directory) + "/" + name].add(guid)
    assert {p: g for p, g in guids.items() if len(g) > 1} == {}


@pytest.mark.parametrize("fmt", ["rpm", "deb", "pkg"])
def test_setup_scripts_sit_in_the_package_setup_dir(drivers, fmt):
    for drv in drivers.values():
        if not drv.payloads.get(fmt):
            continue
        name = package_name(drv)
        want = {setup_dir(name) + "/setup-kerberos.sh", setup_dir(name) + "/merge-krb5.py"}
        if name == "smartwire-jdbc":
            want.add(setup_dir(name) + "/setup-dbeaver.sh")
        got = {p for p in shipped_paths(drv, fmt) if "/setup/" in p and p.startswith("/usr/local/share/")}
        assert got == want, (name, fmt)


def test_the_check_finds_a_shared_path(drivers):
    # Control: put the jdbc Kerberos script at the C package's path, as the
    # rpm and pkg did before #903, and the check must report it.
    def shared(drv, fmt):
        paths = shipped_paths(drv, fmt)
        if package_name(drv) == "smartwire-jdbc":
            paths = (paths - {build.kerberos_installed_path("smartwire-jdbc")}) | \
                {build.kerberos_installed_path("smartwire")}
        return paths
    found = collisions(drivers, "pkg", shared)
    assert found == {build.kerberos_installed_path("smartwire"): ["jdbc", "libnz"]}


# ---- pkg postinstall: remove the old shared copies (review of #903) ---------

import subprocess  # noqa: E402

OLD_FILES = ("setup-kerberos.sh", "merge-krb5.py", "setup-dbeaver.sh")


def _run_cleanup(tmp_path, pkgutil_exit):
    """Run the cleanup text against a temporary old directory. pkgutil_exit
    None means the pkgutil program does not exist."""
    share = tmp_path / "share" / "smartwire"
    old = share / "setup"
    old.mkdir(parents=True)
    for f in OLD_FILES:
        (old / f).write_text("old\n")
    pkgutil = tmp_path / "pkgutil"
    if pkgutil_exit is not None:
        pkgutil.write_text("#!/bin/sh\nexit %d\n" % pkgutil_exit)
        pkgutil.chmod(0o755)
    text = build._old_setup_cleanup(str(old), str(pkgutil), build._OWNER_PKG_IDS)
    script = tmp_path / "postinstall"
    script.write_text("#!/bin/sh\nset -u\n" + text + "\nexit 0\n")
    rc = subprocess.call(["sh", str(script)])
    return rc, old, share


def test_cleanup_keeps_the_files_while_the_c_package_is_installed(tmp_path):
    rc, old, _share = _run_cleanup(tmp_path, 0)
    assert rc == 0
    assert sorted(p.name for p in old.iterdir()) == sorted(OLD_FILES)


def test_cleanup_removes_the_files_when_the_c_package_is_absent(tmp_path):
    rc, old, share = _run_cleanup(tmp_path, 1)
    assert rc == 0
    assert not old.exists() and not share.exists()


@pytest.mark.parametrize("pkgutil_exit", [None, 2])
def test_cleanup_keeps_the_files_when_the_check_fails(tmp_path, pkgutil_exit):
    # A missing or failed pkgutil is not "no receipt": nothing is deleted.
    rc, old, _share = _run_cleanup(tmp_path, pkgutil_exit)
    assert rc == 0
    assert sorted(p.name for p in old.iterdir()) == sorted(OLD_FILES)


def test_cleanup_keeps_other_files_in_the_old_directory(tmp_path):
    share = tmp_path / "share" / "smartwire"
    (share / "setup").mkdir(parents=True)
    (share / "setup" / "local-note.txt").write_text("kept\n")
    pkgutil = tmp_path / "pkgutil"
    pkgutil.write_text("#!/bin/sh\nexit 1\n")
    pkgutil.chmod(0o755)
    text = build._old_setup_cleanup(str(share / "setup"), str(pkgutil), build._OWNER_PKG_IDS)
    assert subprocess.call(["sh", "-c", text]) == 0
    assert (share / "setup" / "local-note.txt").read_text() == "kept\n"


def test_shipped_postinstall_carries_the_cleanup_only_outside_the_c_package(drivers):
    real = build._old_setup_cleanup(build._OLD_SHARED_SETUP_DIR, build._PKGUTIL, build._OWNER_PKG_IDS)
    assert build._OWNER_PKG_IDS[0] == "biz.smartassociates.%s" % build._C_PACKAGE
    for key, drv in drivers.items():
        if not drv.payloads.get("pkg"):
            continue
        script = build._postinstall_script(drv, package_name(drv) == "smartwire-jdbc")
        if package_name(drv) == build._C_PACKAGE:
            assert "#903" not in script and "rm -f" not in script
        else:
            # The cleanup runs before the Kerberos setup.
            assert real in script
            assert script.index(real) < script.index("--configure")


# ---- #908: the old Rust package also owns the old setup directory ----------

def _pkgutil_with_receipts(tmp_path, receipts):
    """A fake pkgutil: --pkg-info exits 0 for each id in receipts, else 1."""
    pkgutil = tmp_path / "pkgutil"
    cases = "".join('  "%s") exit 0 ;;\n' % r for r in receipts)
    pkgutil.write_text('#!/bin/sh\ncase "$2" in\n%s  *) exit 1 ;;\nesac\n' % cases)
    pkgutil.chmod(0o755)
    return pkgutil


@pytest.mark.parametrize("receipts, kept", [
    ((), False),
    (("biz.smartassociates.smartwire",), True),
    (("biz.smartassociates.smartwire.rust",), True),
    (("biz.smartassociates.smartwire", "biz.smartassociates.smartwire.rust"), True),
])
def test_cleanup_respects_the_old_rust_receipt_908(tmp_path, receipts, kept):
    old = tmp_path / "share" / "smartwire" / "setup"
    old.mkdir(parents=True)
    for f in OLD_FILES:
        (old / f).write_text("old\n")
    pkgutil = _pkgutil_with_receipts(tmp_path, receipts)
    text = build._old_setup_cleanup(str(old), str(pkgutil), build._OWNER_PKG_IDS)
    assert subprocess.call(["sh", "-c", "set -u\n" + text]) == 0
    if kept:
        assert sorted(p.name for p in old.iterdir()) == sorted(OLD_FILES)
    else:
        assert not old.exists()


def test_owner_ids_name_the_old_rust_receipt_908():
    assert "biz.smartassociates.smartwire.rust" in build._OWNER_PKG_IDS
