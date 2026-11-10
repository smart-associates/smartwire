"""#92: every untracked build output in a committed installer is bound to a pin
when the local output is absent (the CI runner), and a missing pin fails
without --strict. Runs the REAL verify_installers.main over the committed
installers/ (needs rpm, python3-rpm, rpm2cpio, cpio, dpkg-deb, msitools, as
the CI installers job installs)."""
import json
import os
import shutil
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import verify_installers as vi  # noqa: E402

_TOOLS = ("rpm2cpio", "cpio", "dpkg-deb", "msiextract")
try:
    import rpm  # noqa: F401
    _HAVE_RPM = True
except ImportError:
    _HAVE_RPM = False
_MISSING = [t for t in _TOOLS if shutil.which(t) is None] + ([] if _HAVE_RPM else ["python3-rpm"])
# The gates job has no package tools; the installers job sets
# SMARTWIRE_REQUIRE_INSTALLER_TOOLS=1, so there a missing tool fails, never skips.
if _MISSING and os.environ.get("SMARTWIRE_REQUIRE_INSTALLER_TOOLS") != "1":
    pytestmark = pytest.mark.skip(reason="installer tools absent: %s" % ", ".join(_MISSING))

SSO = "smartwire-drivers/smartwire-jdbc/setup/sso-helper/smartwire-sso-helper.exe"
DLL = "smartwire-drivers/smartwire-rust/target/x86_64-pc-windows-gnu/release/smartwire_rs.dll"


def _ci_host(monkeypatch):
    # The CI runner has no untracked build output.
    monkeypatch.setattr(vi, "local_output", lambda src: None)


def _tamper(monkeypatch, src):
    real = vi.inspect

    def inspect(driver, fmt, path):
        problems, shipped = real(driver, fmt, path)
        return problems, [(d, s, ("0" * 64 if s == src else h)) for d, s, h in shipped]
    monkeypatch.setattr(vi, "inspect", inspect)


def test_installer_tools_present():
    assert not _MISSING, "installer tools absent: %s" % ", ".join(_MISSING)


def test_pins_cover_every_untracked_output():
    pins = vi.load_native_pins()
    for src in (SSO, DLL):
        assert src in pins["linux"], src
    assert pins["portable"], "no portable pin for the .NET assembly"


def test_current_tree_pins_pass_on_a_ci_host(monkeypatch, capsys):
    # Every untracked build output in the committed installers equals its pin.
    # A tracked payload that changed after the last rebuild (a source fix
    # waiting for the next installer build) is the job of the full
    # verify_installers.py step, not of this test.
    _ci_host(monkeypatch)
    vi.main([])
    out = capsys.readouterr()
    pin_fails = [line for line in out.err.splitlines()
                 if line.startswith("FAIL ") and ("pin" in line or "build output" in line)]
    assert pin_fails == [], pin_fails
    assert "unverified: 0" in out.out, out.out


def test_substituted_single_installer_payload_fails(monkeypatch, capsys):
    _ci_host(monkeypatch)
    _tamper(monkeypatch, SSO)
    assert vi.main([]) == 1
    err = capsys.readouterr().err
    assert "windows-smartwire-jdbc" in err and "smartwire-sso-helper.exe differs from the pinned" in err, err


def test_missing_pin_fails_without_strict(monkeypatch, capsys, tmp_path):
    _ci_host(monkeypatch)
    doc = json.load(open(vi.NATIVE_PINS))
    del doc["linux"][SSO]
    p = tmp_path / "pins.json"
    p.write_text(json.dumps(doc))
    real = vi.load_native_pins
    monkeypatch.setattr(vi, "load_native_pins", lambda path=None: real(str(p)))
    assert vi.main([]) == 1
    err = capsys.readouterr().err
    assert "has no 'linux' pin" in err and "smartwire-sso-helper.exe" in err, err


def test_wrong_platform_section_is_not_used(monkeypatch, capsys, tmp_path):
    # A darwin pin must not satisfy a Linux-built payload.
    _ci_host(monkeypatch)
    doc = json.load(open(vi.NATIVE_PINS))
    doc["darwin"][DLL] = doc["linux"].pop(DLL)
    p = tmp_path / "pins.json"
    p.write_text(json.dumps(doc))
    real = vi.load_native_pins
    monkeypatch.setattr(vi, "load_native_pins", lambda path=None: real(str(p)))
    assert vi.main([]) == 1
    assert "smartwire_rs.dll" in capsys.readouterr().err
