"""Build outputs are compared per build platform (rpm/deb/msi on Linux, pkg
on the Mac); a substituted copy within one platform still fails."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import verify_installers as vi  # noqa: E402


def test_mismatch_within_one_platform_fails():
    seen = {"lib.a (linux build)": {"aa": ["x.rpm"], "bb": ["x.deb"]}}
    assert vi.build_output_mismatches(seen)


def test_native_outputs_of_two_platforms_do_not_collide():
    seen = {"lib.a (linux build)": {"aa": ["x.rpm", "x.deb"]},
            "lib.a (darwin build)": {"bb": ["x.pkg"]}}
    assert vi.build_output_mismatches(seen) == []


def test_every_format_has_a_build_platform():
    assert set(vi._BUILD_PLATFORM) == {"rpm", "deb", "msi", "pkg"}


def test_pinned_native_output_mismatch_fails(tmp_path, monkeypatch):
    import json, shutil
    inst = tmp_path / "installers"
    shutil.copytree(os.path.join(vi.REPO, "installers"), inst)
    pins = json.load(open(vi.NATIVE_PINS))
    src = sorted(pins["darwin"])[0]
    pins["darwin"][src] = "0" * 64
    p = tmp_path / "pins.json"
    p.write_text(json.dumps(pins))
    monkeypatch.setattr(vi, "NATIVE_PINS", str(p))
    monkeypatch.setattr(vi, "load_native_pins", lambda path=str(p): {"darwin": pins["darwin"]})
    assert vi.main([str(inst)]) == 1


def test_missing_pin_fails_under_strict(tmp_path, monkeypatch):
    monkeypatch.setattr(vi, "load_native_pins", lambda path=None: {})
    assert vi.main([os.path.join(vi.REPO, "installers"), "--strict"]) == 1


def test_portable_output_differing_in_pkg_fails(tmp_path, monkeypatch):
    # The .NET assembly is not pinned as native: a pkg copy that differs from
    # the rpm copy is a cross-installer mismatch.
    calls = {}
    real = vi.inspect

    def fake(drv, fmt, path):
        problems, shipped = real(drv, fmt, path)
        if fmt == "pkg":
            shipped = [(d, s, "f" * 64 if s.endswith(".dll") else h) for d, s, h in shipped]
        return problems, shipped
    monkeypatch.setattr(vi, "inspect", fake)
    assert vi.main([os.path.join(vi.REPO, "installers")]) == 1
