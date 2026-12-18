"""Rendering tests for the Debian control template.

Debian's field names and dependency syntax differ from RPM's, and getting
Depends: wrong yields a package that installs then fails at runtime.
"""
import os

import pytest

from manifest_loader import load_manifest
from renderers import render

REPO_MANIFEST = os.path.join(os.path.dirname(__file__), os.pardir, "manifest.yaml")


@pytest.fixture(scope="module")
def drivers():
    return load_manifest(REPO_MANIFEST)


def test_deb_postinst_ships_kerberos_for_every_driver():
    import sys
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    from build import _deb_postinst_script, deb_setup_dir

    for ship_dbeaver in (True, False):
        d = deb_setup_dir("smartwire-jdbc" if ship_dbeaver else "smartwire-dotnet")
        script = _deb_postinst_script(ship_dbeaver, d)
        assert script.startswith("#!/bin/sh")
        assert d + "/setup-kerberos.sh" in script and "--configure" in script
        assert ("setup-dbeaver.sh" in script) == ship_dbeaver
        if ship_dbeaver:
            # Same reasoning as the rpm %post: never guess the DBeaver user
            # from a root postinst context, only print the command.
            assert "SUDO_USER" in script
            assert "--install-dbeaver" in script


def test_control_has_mandatory_debian_fields(drivers):
    control = render(drivers["libnz"], "deb")
    for field in ("Package: smartwire", f"Version: {drivers['libnz'].version}",
                  "Architecture: amd64", "Maintainer:", "Description:"):
        assert field in control


def test_tls_on_declares_libssl_dependency(drivers):
    # Debian's OpenSSL runtime package is libssl3, not openssl-libs.
    control = render(drivers["libnz"], "deb")
    assert "libssl3" in control


def test_php_depends_on_libnz_with_debian_syntax(drivers):
    control = render(drivers["php"], "deb")
    assert f"smartwire (>= {drivers['libnz'].version})" in control


def test_description_continuation_lines_are_indented(drivers):
    # Debian requires continuation lines of Description: to start with a
    # space; an unindented line silently truncates the field.
    control = render(drivers["libnz"], "deb")
    body = control.split("Description:")[1].strip("\n").splitlines()
    for line in body[1:]:
        if line.strip():
            assert line.startswith(" "), "unindented continuation: %r" % line


def test_no_two_debs_ship_the_same_path(drivers):
    # dpkg refuses to unpack a package that ships a path another installed
    # package owns, so the debs (smartwire-php depends on smartwire) must not
    # share a single file path.
    import sys
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    from build import deb_extra_files, package_name
    owner = {}
    for d in drivers.values():
        if not d.payloads.get("deb"):
            continue
        name = package_name(d)
        dests = [p.dest for p in d.payloads["deb"]] + [dest for dest, _s, _m in deb_extra_files(name)]
        for dest in dests:
            assert dest not in owner, "%s ships %s, already shipped by %s" % (name, dest, owner[dest])
            owner[dest] = name


@pytest.mark.parametrize("key", ["libnz", "php", "jdbc", "dotnet"])
def test_version_carries_the_build_number(drivers, key, monkeypatch):
    # Without the build number, two builds of one version have the same
    # Version, and apt does not upgrade a host that holds the older one.
    # The Debian revision is SMARTWIRE_BUILD_NUMBER, as the rpm Release is.
    monkeypatch.setenv("SMARTWIRE_BUILD_NUMBER", "3518")
    lines = render(drivers[key], "deb").splitlines()
    assert lines[0].startswith("Package: ")
    assert "Version: %s-3518" % drivers[key].version in lines


def test_version_without_build_number_is_revision_0(drivers, monkeypatch):
    # Unset gives build 0, the same as the rpm Release 0: for local work
    # only (RELEASE_CHECKLIST.md). dpkg compares 0.2.15-0 equal to 0.2.15.
    monkeypatch.delenv("SMARTWIRE_BUILD_NUMBER", raising=False)
    lines = render(drivers["libnz"], "deb").splitlines()
    assert "Version: %s-0" % drivers["libnz"].version in lines


def test_bad_build_number_fails_the_deb_render(drivers, monkeypatch):
    from manifest_loader import ManifestError
    monkeypatch.setenv("SMARTWIRE_BUILD_NUMBER", "abc")
    with pytest.raises(ManifestError):
        render(drivers["libnz"], "deb")
