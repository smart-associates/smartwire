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
    from build import _deb_postinst_script, _KERBEROS_INSTALLED_PATH

    for ship_dbeaver in (True, False):
        script = _deb_postinst_script(ship_dbeaver)
        assert script.startswith("#!/bin/sh")
        assert _KERBEROS_INSTALLED_PATH in script and "--configure" in script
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


def test_tls_off_does_not_declare_libssl(drivers):
    assert "libssl3" not in render(drivers["rust"], "deb")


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
