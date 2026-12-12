"""(#1046) The C header version must equal the release version of libnz.

smartwire_libversion() returns SMARTWIRE_VERSION from include/smartwire.h.
The header tells callers to check smartwire_libversion() for 0.2.12 or later
before they use smartwire_opts.session, and the PHP driver names the library
version in its errors. After the 0.2.11 release the header still said
0.2.10, so a new library reported an old version. This test fails when the
header and the libnz entry of packaging/manifest.yaml (the version that the
installers carry) differ. The PHP driver reports its own version in
SmartWire::VERSION, which the installer smoke test reads, so the test checks
it against the php entry too.
"""
import os
import re

from manifest_loader import load_manifest

ROOT = os.path.join(os.path.dirname(__file__), os.pardir, os.pardir)
MANIFEST = os.path.join(ROOT, "packaging", "manifest.yaml")
HEADER = os.path.join(ROOT, "smartwire-drivers", "smartwire-c", "include", "smartwire.h")
PHP_SRC = os.path.join(ROOT, "smartwire-drivers", "smartwire-php", "src", "SmartWire.php")


def _one(pattern, path):
    with open(path, encoding="utf-8") as f:
        found = re.findall(pattern, f.read(), re.M)
    assert len(found) == 1, "%s: expected one match of %r, found %r" % (path, pattern, found)
    return found[0]


def test_header_version_equals_libnz_release_version():
    header = _one(r'^#define SMARTWIRE_VERSION "([^"]+)"', HEADER)
    libnz = load_manifest(MANIFEST)["libnz"].version
    assert header == libnz, (
        "include/smartwire.h has SMARTWIRE_VERSION %r but packaging/manifest.yaml releases "
        "libnz %r: set both to the release version (RELEASE_CHECKLIST.md section 1)" % (header, libnz))


def test_php_version_equals_php_release_version():
    php = _one(r"^\s*public const VERSION = '([^']+)';", PHP_SRC)
    release = load_manifest(MANIFEST)["php"].version
    assert php == release, (
        "SmartWire::VERSION is %r but packaging/manifest.yaml releases php %r" % (php, release))
