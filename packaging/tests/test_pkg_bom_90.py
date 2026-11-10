"""#90: the gate parses the .pkg Bom and compares it with the Payload cpio.

Each test edits a committed .pkg with the #82 test writer, then checks that
the gate reports the change. The Bom edits patch blocks in place (same
length), so only the field under test changes.
"""
import os
import struct
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.dirname(HERE))

import verify_artifact as va  # noqa: E402
from manifest_loader import ManifestError  # noqa: E402
from test_installer_binding_82 import (DRIVERS, _committed, _comp, _edit_cpio,  # noqa: E402
                                       _rewrite_pkg)

KRB = "usr/local/share/smartwire/setup/setup-kerberos.sh"


def _blocks(bom):
    _m, _v, _n, io, _il, _vo, _vl = struct.unpack(">8sIIIIII", bom[:32])
    (n,) = struct.unpack(">I", bom[io:io + 4])
    return [struct.unpack(">II", bom[io + 4 + 8 * i:io + 12 + 8 * i]) for i in range(n)]


def _info_addr(bom, rel):
    """The address of the BOMPathInfo2 block that describes rel."""
    want = va._read_bom(bom, "t")[rel]
    hits = []
    for a, ln in _blocks(bom):
        if ln >= 27:
            typ, _u, _ar, mode, uid, gid, _mt, size, _u2, ck = struct.unpack(">BBHHIIIIBI", bom[a:a + 27])
            if (typ, mode, uid, gid, size, ck) == want:
                hits.append(a)
    assert len(hits) == 1, hits
    return hits[0]


def _patch_bom(fn):
    def change(m):
        p = _comp(m, "Bom")
        b = bytearray(m[p])
        fn(b)
        m[p] = bytes(b)
    return change


def _jdbc(tmp_path, change):
    out = _rewrite_pkg(_committed("macos-smartwire-jdbc-*.pkg"), str(tmp_path / "x.pkg"), change)
    return va.inspect(DRIVERS["jdbc"], "pkg", out)[0]


def test_posix_cksum_matches_the_cksum_tool():
    for data in (b"", b"123456789", bytes(range(256)) * 9):
        out = subprocess.run(["cksum"], input=data, capture_output=True, check=True).stdout
        assert va._posix_cksum(data) == int(out.split()[0])


def test_committed_bom_lists_exactly_the_payload():
    m = va.read_pkg(_committed("macos-smartwire-jdbc-*.pkg"))
    comp = list(m["components"].values())[0]
    assert set(comp["bom"]) == set(comp["payload"]) | {"."}
    assert va._bom_problems(dict(comp["bom"]), comp["payload"]) == []


def test_setuid_mode_in_the_bom_is_reported(tmp_path):
    def fn(b):
        a = _info_addr(bytes(b), KRB)
        struct.pack_into(">H", b, a + 4, 0o104755)
    problems = _jdbc(tmp_path, _patch_bom(fn))
    assert ("pkg Bom /%s mode 104755 owner 0:0, the Payload has 100755 0:0" % KRB) in problems


def test_owner_in_the_bom_is_reported(tmp_path):
    def fn(b):
        a = _info_addr(bytes(b), KRB)
        struct.pack_into(">I", b, a + 6, 501)
    problems = _jdbc(tmp_path, _patch_bom(fn))
    assert any(p.startswith("pkg Bom /%s mode" % KRB) and "501:0" in p for p in problems)


def test_checksum_in_the_bom_is_reported(tmp_path):
    def fn(b):
        a = _info_addr(bytes(b), KRB)
        (ck,) = struct.unpack_from(">I", b, a + 23)
        struct.pack_into(">I", b, a + 23, ck ^ 1)
    problems = _jdbc(tmp_path, _patch_bom(fn))
    assert ("pkg Bom /%s size or checksum differs from the Payload" % KRB) in problems


def test_payload_change_without_a_bom_change_is_reported(tmp_path):
    def change(m):
        def fn(entries):
            for e in entries:
                if e[1].rstrip(b"\0").endswith(b"setup-kerberos.sh"):
                    e[2] = e[2][:-1] + b"X"
        _edit_cpio(m, "Payload", fn)
    problems = _jdbc(tmp_path, change)
    assert ("pkg Bom /%s size or checksum differs from the Payload" % KRB) in problems


def test_renamed_bom_path_is_reported(tmp_path):
    def fn(b):
        i = bytes(b).index(b"merge-krb5.py\0")
        b[i:i + 13] = b"merge-krb5.pz"
    problems = _jdbc(tmp_path, _patch_bom(fn))
    assert "pkg Bom lists /usr/local/share/smartwire/setup/merge-krb5.pz, " \
           "which the Payload does not install" in problems
    assert "pkg Bom omits /usr/local/share/smartwire/setup/merge-krb5.py, " \
           "which the Payload installs" in problems


def test_missing_bom_is_refused():
    members = {"Distribution": b"<x/>", "a.pkg": None, "a.pkg/PackageInfo": b"<x/>",
               "a.pkg/Payload": b""}
    orig = va._xar_members
    va._xar_members = lambda _p: members
    try:
        with pytest.raises(ManifestError, match="has no Bom"):
            va.read_pkg("unused")
    finally:
        va._xar_members = orig


def test_bad_block_reference_fails_cleanly():
    bom = va._xar_members(_committed("macos-smartwire-jdbc-*.pkg"))
    raw = bytearray([v for k, v in bom.items() if k.endswith("/Bom")][0])
    a, _ln = _blocks(bytes(raw))[2]            # the Paths "tree" block
    struct.pack_into(">I", raw, a + 8, 0xFFFFFF)
    with pytest.raises(ManifestError, match="refers to block"):
        va._read_bom(bytes(raw), "t")


def test_leaf_chain_loop_fails_cleanly():
    bom = va._xar_members(_committed("macos-smartwire-jdbc-*.pkg"))
    raw = bytearray([v for k, v in bom.items() if k.endswith("/Bom")][0])
    blocks = _blocks(bytes(raw))
    a, _ln = blocks[2]
    (child,) = struct.unpack_from(">I", raw, a + 8)
    ca, _cl = blocks[child]
    struct.pack_into(">I", raw, ca + 4, child)  # forward pointer to itself
    with pytest.raises(ManifestError, match="loop"):
        va._read_bom(bytes(raw), "t")


def test_truncated_bom_fails_cleanly():
    with pytest.raises(ManifestError):
        va._read_bom(b"BOMStore\0\0\0\1", "t")
