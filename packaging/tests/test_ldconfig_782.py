"""Issue #782: the Linux packages that install a .so in /usr/local/lib must
also put /usr/local/lib on the loader path and rebuild the cache."""
import os
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG_DIR = os.path.dirname(HERE)
sys.path.insert(0, PKG_DIR)

from manifest_loader import load_manifest  # noqa: E402
from renderers import render  # noqa: E402
from build import deb_control_scripts  # noqa: E402

REPO_MANIFEST = os.path.join(PKG_DIR, "manifest.yaml")
REPO_ROOT = os.path.dirname(PKG_DIR)
CONF = {"libnz": "smartwire", "rust": "smartwire-rust"}


@pytest.fixture(scope="module")
def drivers():
    return load_manifest(REPO_MANIFEST)


@pytest.mark.parametrize("key", sorted(CONF))
@pytest.mark.parametrize("fmt", ["rpm", "deb"])
def test_conf_payload_names_usr_local_lib(drivers, key, fmt):
    dest = "/etc/ld.so.conf.d/%s.conf" % CONF[key]
    pay = [p for p in drivers[key].payloads[fmt] if p.dest == dest]
    assert len(pay) == 1
    with open(os.path.join(REPO_ROOT, pay[0].src)) as fh:
        lines = [x.strip() for x in fh if x.strip() and not x.startswith("#")]
    assert lines == ["/usr/local/lib"]


def test_conf_names_differ_so_dpkg_sees_no_shared_file(drivers):
    dests = []
    for key in CONF:
        dests += [p.dest for p in drivers[key].payloads["deb"]
                  if p.dest.startswith("/etc/ld.so.conf.d/")]
    assert len(dests) == 2 and len(set(dests)) == 2


@pytest.mark.parametrize("key", sorted(CONF))
def test_rpm_runs_ldconfig_in_post(drivers, key):
    spec = render(drivers[key], "rpm")
    post = spec.split("%post", 1)[1].split("%changelog", 1)[0]
    assert "/sbin/ldconfig" in post


def test_rpm_without_a_library_does_not_run_ldconfig(drivers):
    assert "ldconfig" not in render(drivers["jdbc"], "rpm")


@pytest.mark.parametrize("key", sorted(CONF))
def test_deb_postinst_guards_and_runs_ldconfig(key):
    name = CONF[key]
    script = deb_control_scripts(name)["postinst"]
    assert "/etc/ld.so.conf.d/%s.conf" % name in script
    assert "ldconfig" in script
