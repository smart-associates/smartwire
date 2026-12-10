"""Rendering tests for the RPM spec template.

These assert on the properties that break packages silently: the openssl
dependency tracking the TLS matrix, inter-package dependencies, and every
payload getting both an install line and a %files entry.
"""
import os

import pytest

from manifest_loader import DRIVERS, ManifestError, load_manifest
from renderers import package_name, render

REPO_MANIFEST = os.path.join(os.path.dirname(__file__), os.pardir, "manifest.yaml")


@pytest.fixture(scope="module")
def drivers():
    return load_manifest(REPO_MANIFEST)


def test_kerberos_postinstall_ships_for_every_rpm_driver(drivers):
    for key in DRIVERS:
        spec = render(drivers[key], "rpm")
        assert "setup-kerberos.sh" in spec
        # Issue #903: each package runs the copy in its own setup directory.
        name = package_name(drivers[key])
        assert "/usr/local/share/%s/setup/setup-kerberos.sh --configure" % name in spec


def test_dbeaver_registration_only_printed_not_run_as_root(drivers):
    # rpm's %post runs as root; DBeaver's config is per-user, and %post has
    # no reliable way to identify the right account (SUDO_USER is only set
    # for an interactive sudo-invoked rpm/dnf, never a GUI package manager or
    # scripted install) -- so this must be a printed command, never an
    # attempted write.
    jdbc_spec = render(drivers["jdbc"], "rpm")
    assert "setup-dbeaver.sh" in jdbc_spec
    assert "setup-dbeaver.sh --install-dbeaver" in jdbc_spec
    for key in ("dotnet", "libnz", "php"):
        spec = render(drivers[key], "rpm")
        assert "setup-dbeaver.sh" not in spec


def test_package_name_is_prefixed(drivers):
    assert package_name(drivers["libnz"]) == "smartwire"


def test_spec_carries_name_version_and_summary(drivers):
    spec = render(drivers["libnz"], "rpm")
    assert "Name:           smartwire" in spec
    assert f"Version:        {drivers['libnz'].version}" in spec
    assert drivers["libnz"].summary in spec


def test_tls_on_declares_openssl_requirement(drivers):
    # Linux TLS build links -lssl/-lcrypto, so the runtime dep must be stated.
    spec = render(drivers["libnz"], "rpm")
    assert "Requires:       openssl-libs" in spec


def test_php_requires_the_libnz_package(drivers):
    spec = render(drivers["php"], "rpm")
    assert f"Requires:       smartwire >= {drivers['libnz'].version}" in spec


def test_every_payload_is_installed_and_listed(drivers):
    for key, drv in drivers.items():
        # rpm is only one of four formats in the manifest, and a driver may
        # be declared explicitly unsupported for it (e.g. libnz/php + msi is
        # the msi story, not rpm — but this loop must still be format-generic
        # and skip a pair that has no rpm payloads at all rather than fail).
        if "rpm" not in drv.payloads:
            assert "rpm" in drv.unsupported, (
                "%s: rpm neither buildable nor declared unsupported" % key)
            continue
        spec = render(drv, "rpm")
        for payload in drv.payloads["rpm"]:
            assert payload.dest in spec, "%s: %s absent from spec" % (key, payload.dest)
            # %files must list it or rpmbuild fails with "installed but unpackaged".
            assert "\n%s\n" % payload.dest in spec or payload.dest in spec.split("%files")[1]


def test_no_registry_upload_anywhere(drivers):
    # Publication gate: nothing may push to a language registry.
    for key, drv in drivers.items():
        if "rpm" not in drv.payloads:
            # Unsupported (driver, rpm) pairs render nothing — nothing to scan.
            continue
        spec = render(drv, "rpm")
        for banned in ("crates.io", "pypi", "twine", "nuget push", "mvn deploy", "CRAN"):
            assert banned.lower() not in spec.lower(), "%s references %s" % (key, banned)


def test_render_rejects_a_format_with_no_payloads(drivers):
    # Load a fresh driver to avoid mutating the shared fixture.
    # Fixture mutation breaks test isolation: any test running after
    # this one would inherit a libnz without rpm payloads, causing
    # silent failures in test_every_payload_is_installed_and_listed.
    fresh_drivers = load_manifest(REPO_MANIFEST)
    drv = fresh_drivers["libnz"]
    drv.payloads.pop("rpm")
    with pytest.raises(ManifestError):
        render(drv, "rpm")


def test_render_rejects_unsupported_format_with_stated_reason(drivers):
    # libnz declares msi unsupported with a specific reason (issue #7,
    # POSIX-only sockets) — the error must surface that reason verbatim so an
    # operator debugging a CI failure sees why, not a generic "no payloads".
    drv = drivers["libnz"]
    with pytest.raises(ManifestError) as excinfo:
        render(drv, "msi")
    assert drv.unsupported["msi"] in str(excinfo.value)


# Issue #908: an erase must remove the directories that the package created.
# rpm removes only the directories that %files lists with %dir.
_SHARED_SYSTEM_DIRS = {"/usr", "/usr/local", "/usr/local/lib", "/usr/local/share",
                       "/usr/local/include", "/usr/local/share/java", "/etc",
                       "/etc/ld.so.conf.d", "/usr/share/licenses"}


def _owned(spec):
    return {l.split(None, 1)[1] for l in spec.split("%files", 1)[1].splitlines()
            if l.startswith("%dir ")}


def test_rpm_owns_its_setup_directory_908(drivers):
    for key in DRIVERS:
        name = package_name(drivers[key])
        owned = _owned(render(drivers[key], "rpm"))
        assert "/usr/local/share/%s/setup" % name in owned
        assert "/usr/local/share/%s" % name in owned


def test_rpm_owns_usr_local_lib_smartwire_908(drivers):
    for key in ("php", "dotnet"):
        assert "/usr/local/lib/smartwire" in _owned(render(drivers[key], "rpm"))
    assert "/usr/local/lib/smartwire" not in _owned(render(drivers["jdbc"], "rpm"))


def test_rpm_never_owns_a_shared_system_directory_908(drivers):
    for key in DRIVERS:
        assert not _owned(render(drivers[key], "rpm")) & _SHARED_SYSTEM_DIRS


def test_verify_accepts_an_owned_rpm_directory_only_908(drivers):
    # verify_artifact must accept the %dir members of the rebuilt rpm, and
    # still reject a directory that the spec does not own.
    import verify_artifact as va
    exp = va._rpm_expected_meta(drivers["php"])
    assert "/usr/local/lib/smartwire" in exp["dirs"]
    base = {"progs": dict(exp["progs"]), "forbidden": {}, "filetriggers": False}
    owned = dict(base, files={"/usr/local/lib/smartwire": (0o040755, "root", "root")})
    assert va.check_rpm_meta(exp, owned) == []
    other = dict(base, files={"/usr/local/lib": (0o040755, "root", "root")})
    assert va.check_rpm_meta(exp, other) == ["rpm member /usr/local/lib is not a regular file"]


def test_rpm_owns_its_licence_directory_908(drivers):
    # %license with an absolute path does not own the parent folder, so an
    # erase left an empty /usr/share/licenses/<name> (review of PR #910).
    for key in DRIVERS:
        name = package_name(drivers[key])
        assert "/usr/share/licenses/%s" % name in _owned(render(drivers[key], "rpm"))
