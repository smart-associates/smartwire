"""Issue #782: the Linux packages that install a .so in /usr/local/lib must
also put /usr/local/lib on the loader path and rebuild the cache."""
import os
import re
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG_DIR = os.path.dirname(HERE)
sys.path.insert(0, PKG_DIR)

from manifest_loader import load_manifest  # noqa: E402
from renderers import render  # noqa: E402
from build import deb_control_scripts, ships_ld_conf  # noqa: E402

REPO_MANIFEST = os.path.join(PKG_DIR, "manifest.yaml")
REPO_ROOT = os.path.dirname(PKG_DIR)
CONF = {"libnz": "smartwire"}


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


_SCRIPTLET = re.compile(r"^%(pre|post|preun|postun|pretrans|posttrans|changelog)\b.*$", re.M)


def _scriptlets(spec):
    """Map each scriptlet header (post, postun, ...) to its non-empty lines."""
    out = {}
    marks = list(_SCRIPTLET.finditer(spec))
    for i, m in enumerate(marks):
        end = marks[i + 1].start() if i + 1 < len(marks) else len(spec)
        body = spec[m.end():end]
        assert m.group(1) not in out, "duplicate %%%s" % m.group(1)
        out[m.group(1)] = [x for x in body.splitlines() if x.strip()]
    return out


@pytest.mark.parametrize("key", sorted(CONF))
def test_rpm_runs_ldconfig_in_post(drivers, key):
    post = _scriptlets(render(drivers[key], "rpm"))["post"]
    assert "/sbin/ldconfig || :" in post


@pytest.mark.parametrize("key", sorted(CONF))
def test_rpm_runs_ldconfig_in_postun(drivers, key):
    # After an erase the cache must not keep the removed library.
    assert _scriptlets(render(drivers[key], "rpm")).get("postun") == ["/sbin/ldconfig || :"]


def test_rpm_without_a_library_does_not_run_ldconfig(drivers):
    spec = render(drivers["jdbc"], "rpm")
    assert "ldconfig" not in spec
    assert "postun" not in _scriptlets(spec)


def _deb_scripts(drivers, key):
    return deb_control_scripts(CONF[key], drivers[key].payloads["deb"])


@pytest.mark.parametrize("key", sorted(CONF))
def test_deb_postinst_guards_and_runs_ldconfig(drivers, key):
    lines = _deb_scripts(drivers, key)["postinst"].splitlines()
    guard = 'if [ -f "/etc/ld.so.conf.d/%s.conf" ]; then' % CONF[key]
    assert guard in lines
    i = lines.index(guard)
    assert lines[i:i + 3] == [guard, "  ldconfig || true", "fi"]
    assert lines.index("exit 0") > i + 2


def _run_postrm(script, tmp_path, arg):
    # A fake ldconfig on PATH records each call, so the test sees what the
    # script does for each dpkg action.
    bindir = tmp_path / "bin"
    bindir.mkdir(exist_ok=True)
    log = tmp_path / "calls"
    fake = bindir / "ldconfig"
    fake.write_text("#!/bin/sh\necho called >> '%s'\n" % log)
    fake.chmod(0o755)
    path = tmp_path / "postrm"
    path.write_text(script)
    env = dict(os.environ, PATH="%s:/usr/bin:/bin" % bindir)
    rc = subprocess.call(["sh", str(path), arg], env=env)
    calls = log.read_text().count("called") if log.exists() else 0
    if log.exists():
        log.unlink()
    return rc, calls


@pytest.mark.parametrize("key", sorted(CONF))
def test_deb_postrm_runs_ldconfig_on_remove_and_purge(drivers, key, tmp_path):
    script = _deb_scripts(drivers, key)["postrm"]
    for arg, want in [("remove", 1), ("purge", 1), ("upgrade", 0),
                      ("failed-upgrade", 0), ("abort-install", 0)]:
        assert _run_postrm(script, tmp_path, arg) == (0, want), arg


def test_deb_without_a_library_has_no_postrm(drivers):
    assert not ships_ld_conf(drivers["jdbc"].payloads["deb"])
    assert "postrm" not in deb_control_scripts("smartwire-jdbc", drivers["jdbc"].payloads["deb"])


def test_rust_packages_are_dropped_784(drivers):
    # Issue #784: libsmartwire_rs.so exports no symbols, so no package ships it.
    assert "rust" not in drivers
