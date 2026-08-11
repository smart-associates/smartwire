"""Every package must SHIP its licence text, not merely declare a License: tag.

A metadata tag tells a user what the terms are; it does not give them the
terms. Redistribution obligations (the MIT notice, and the third-party
attributions in NOTICE — the dynamically linked system OpenSSL on the
TLS-enabled builds, and the fork provenance) have to travel inside the package,
or an offline recipient who only has the .rpm/.deb never sees them.

This asserts the rpm spec and the built deb both carry LICENSE + NOTICE at the
conventional locations:
  - rpm:  %license /usr/share/licenses/<pkg>/{LICENSE,NOTICE}
  - deb:  /usr/share/doc/<pkg>/copyright (Debian policy §12.5) + NOTICE
"""
import os
import subprocess

import pytest

from manifest_loader import load_manifest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), os.pardir, os.pardir))
REPO_MANIFEST = os.path.join(REPO_ROOT, "packaging", "manifest.yaml")


def _linux_drivers():
    drivers = load_manifest(REPO_MANIFEST)
    return [d for d in drivers.values()
            if d.payloads.get("rpm") or d.payloads.get("deb")]


def test_repo_has_license_and_notice():
    for fname in ("LICENSE", "NOTICE"):
        assert os.path.isfile(os.path.join(REPO_ROOT, fname)), (
            "%s is the source the packages ship; it must exist at the repo root" % fname)


@pytest.mark.parametrize("driver", _linux_drivers(), ids=lambda d: d.key)
def test_rpm_spec_marks_license_files(driver):
    from renderers import render, package_name

    spec = render(driver, "rpm")
    name = package_name(driver)
    files_section = spec.split("%files", 1)[1]
    for fname in ("LICENSE", "NOTICE"):
        installed = "/usr/share/licenses/%%{name}/%s" % fname
        # both installed under %install and marked %license under %files
        assert installed in spec, (
            "%s rpm does not install %s" % (name, fname))
        assert ("%%license %s" % installed) in files_section, (
            "%s rpm does not mark %s with %%license" % (name, fname))


def _dpkg_available():
    from shutil import which
    return which("dpkg-deb") is not None


@pytest.mark.skipif(not _dpkg_available(), reason="dpkg-deb not installed")
@pytest.mark.parametrize("driver", [d for d in _linux_drivers() if d.payloads.get("deb")],
                         ids=lambda d: d.key)
def test_deb_ships_copyright(driver, tmp_path):
    import build

    from renderers import package_name
    name = package_name(driver)
    # Building the .deb needs the driver's payload files on disk. Several are
    # build outputs (.so/.dll) that a fresh checkout has not produced yet, so
    # skip rather than fail when a source is missing — this test is about
    # licence shipping, not about whether the payload happens to be built.
    for payload in driver.payloads["deb"]:
        src = os.path.join(REPO_ROOT, payload.src)
        if not os.path.exists(src):
            pytest.skip("payload %s not built yet (run build.py first)" % payload.src)
    control = build.render(driver, "deb")
    deb = build._build_deb(driver, "deb", control, str(tmp_path))
    listing = subprocess.run(
        ["dpkg-deb", "-c", deb], capture_output=True, text=True, check=True).stdout
    assert "/usr/share/doc/%s/copyright" % name in listing, (
        "%s deb must ship /usr/share/doc/%s/copyright (Debian policy §12.5)" % (name, name))
    assert "/usr/share/doc/%s/NOTICE" % name in listing, (
        "%s deb must ship the third-party NOTICE" % name)
