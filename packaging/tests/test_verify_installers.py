"""Unit tests for packaging/verify_installers.py (#58). No rpm/msi tools needed."""
import hashlib
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import verify_installers as vi  # noqa: E402


def _dir(tmp_path, files, sums):
    for n, data in files.items():
        (tmp_path / n).write_bytes(data)
    (tmp_path / "SHA256SUMS").write_text("".join("%s  %s\n" % (h, n) for n, h in sums.items()))
    return str(tmp_path)


def _h(b):
    return hashlib.sha256(b).hexdigest()


def test_sums_match(tmp_path):
    d = _dir(tmp_path, {"a.rpm": b"A"}, {"a.rpm": _h(b"A")})
    f = []
    vi.check_sums(d, ["a.rpm"], f)
    assert f == []


def test_changed_installer_is_reported(tmp_path):
    d = _dir(tmp_path, {"a.rpm": b"A-tampered"}, {"a.rpm": _h(b"A")})
    f = []
    vi.check_sums(d, ["a.rpm"], f)
    assert f == ["SHA256SUMS mismatch: a.rpm"]


def test_unlisted_and_missing_installers_are_reported(tmp_path):
    d = _dir(tmp_path, {"a.rpm": b"A", "b.deb": b"B"}, {"a.rpm": _h(b"A"), "c.msi": "00"})
    f = []
    vi.check_sums(d, ["a.rpm", "b.deb"], f)
    assert sorted(f) == ["SHA256SUMS and installers/ disagree on b.deb",
                         "SHA256SUMS and installers/ disagree on c.msi"]


def test_build_output_with_two_hashes_is_reported():
    seen = {"lib.so": {"aaa": ["x.rpm"], "bbb": ["x.deb"]}, "ok.dll": {"ccc": ["y.msi"]}}
    f = vi.build_output_mismatches(seen)
    assert len(f) == 1 and f[0].startswith("build output lib.so differs between installers")


def test_installer_names_map_to_drivers():
    m = vi.NAME.match("redhat_fedora-smartwire-0.2.2.rpm")
    assert m and m.group(1) is None and m.group(2) == "rpm"
    m = vi.NAME.match("windows-smartwire-jdbc-0.2.2.msi")
    assert m and m.group(1) == "jdbc" and m.group(2) == "msi"
    assert vi.NAME.match("windows-evil-0.2.2.msi") is None
