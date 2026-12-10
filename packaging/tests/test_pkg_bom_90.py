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

KRB = "usr/local/share/smartwire-jdbc/setup/setup-kerberos.sh"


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
    assert "pkg Bom lists /usr/local/share/smartwire-jdbc/setup/merge-krb5.pz, " \
           "which the Payload does not install" in problems
    assert "pkg Bom omits /usr/local/share/smartwire-jdbc/setup/merge-krb5.py, " \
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


# ---- a minimal BOMStore writer, for inputs the committed packages lack ----

def _bom_build(entries, leaves=None, dup_paths_var=False):
    """entries: [(fid, parent, name bytes, typ, mode, size, ck)]. leaves splits
    the entries over several leaf nodes under one branch node."""
    blocks = [b""]                          # block 0 is the null block

    def add(b):
        blocks.append(b)
        return len(blocks) - 1

    pairs = []
    for fid, parent, name, typ, mode, size, ck in entries:
        info = add(struct.pack(">BBHHIIIIBI", typ, 0, 0, mode, 0, 0, 0, size, 0, ck))
        i0 = add(struct.pack(">II", fid, info))
        i1 = add(struct.pack(">I", parent) + name + b"\0")
        pairs.append((i0, i1))
    groups = leaves or [len(pairs)]
    leaf_ids, at = [], 0
    for n in groups:
        leaf_ids.append(add(b""))
        at += n
    at = 0
    for li, n in enumerate(groups):
        fwd = leaf_ids[li + 1] if li + 1 < len(leaf_ids) else 0
        body = b"".join(struct.pack(">II", a, b) for a, b in pairs[at:at + n])
        blocks[leaf_ids[li]] = struct.pack(">HHII", 1, n, fwd, 0) + body
        at += n
    root = leaf_ids[0]
    if len(leaf_ids) > 1:
        root = add(struct.pack(">HHII", 0, len(leaf_ids), 0, 0)
                   + b"".join(struct.pack(">II", l, 0) for l in leaf_ids))
    tree = add(struct.pack(">4sIIIIB", b"tree", 1, root, 4096, len(entries), 0))
    names = [(tree, b"Paths")] + ([(tree, b"Paths")] if dup_paths_var else [])
    vars_ = struct.pack(">I", len(names)) + b"".join(
        struct.pack(">IB", i, len(n)) + n for i, n in names)
    heap, addrs = b"", []
    base = 32
    for b in blocks:
        addrs.append((base + len(heap), len(b)))
        heap += b
    index = struct.pack(">I", len(blocks)) + b"".join(struct.pack(">II", a, l) for a, l in addrs)
    io = base + len(heap)
    vo = io + len(index)
    head = struct.pack(">8sIIIIII", b"BOMStore", 1, len(blocks), io, len(index), vo, len(vars_))
    return head + heap + index + vars_


_ROOT = (1, 0, b".", 2, 0o40755, 0, 0)


def test_writer_control():
    bom = _bom_build([_ROOT, (2, 1, b"usr", 2, 0o40755, 0, 0)])
    assert va._read_bom(bom, "t") == {".": (2, 0o40755, 0, 0, 0, 0), "usr": (2, 0o40755, 0, 0, 0, 0)}


def _leaf_groups(total):
    """Leaf sizes of at most 2500 entries that add up to total."""
    groups = []
    while total:
        g = min(2500, total)
        groups.append(g)
        total -= g
    return groups


def _deep_chain(depth, last_name=None, reverse=False):
    """The root, then depth entries named a, each inside the one before.
    An optional last entry named last_name sits inside the deepest one.
    depth 0 with last_name puts that entry directly under the root.
    reverse lists the entries deepest first, so each path is resolved
    before its parent."""
    ents = [(i, i - 1, b"a", 2, 0o40755, 0, 0) for i in range(2, depth + 2)]
    if last_name is not None:
        ents.append((depth + 2, depth + 1, last_name, 2, 0o40755, 0, 0))
    if reverse:
        ents.reverse()
    ents = [_ROOT] + ents
    return _bom_build(ents, leaves=_leaf_groups(len(ents)))


def _best_pair(small, n_small, big, n_big, repeats=5):
    """Fastest time and key characters for two chains, read in turns.
    Load on the host adds time, never removes it, so the minimum is the
    cost of the reader itself. The two sizes alternate, so a change in host
    load during the test shifts both sizes alike."""
    import gc
    import time
    best = {"s": None, "b": None}
    chars = {"s": 0, "b": 0}
    # A garbage collection pass in the middle of a timed read adds time at
    # random. Pause the collector while timing, then restore its state.
    was_enabled = gc.isenabled()
    gc.collect()
    gc.disable()
    try:
        for _ in range(repeats):
            for key, bom, entries in (("s", small, n_small), ("b", big, n_big)):
                t = time.perf_counter()
                out = va._read_bom(bom, "t")
                dt = time.perf_counter() - t
                assert len(out) == entries
                chars[key] = sum(len(k) for k in out)
                best[key] = dt if best[key] is None else min(best[key], dt)
                # Free the result now. Holding it while the next read runs
                # doubles the memory in use, and that adds timing noise.
                del out
    finally:
        if was_enabled:
            gc.enable()
    return best["s"], chars["s"], best["b"], chars["b"]


@pytest.mark.parametrize("reverse", [False, True])
def test_deep_chain_time_grows_no_faster_than_cubic(reverse):
    # The reader keeps one full path key per entry, so a chain of depth N
    # returns about N squared characters. Its time must follow that output.
    # Doubling N gives a time ratio of about 4 for work that grows with the
    # output (N squared). A cubic reader gives about 8. The limit of 6 sits
    # between them. Both sizes run in one process, so host load shifts both.
    n = 1500
    t_small, _c, t_big, _cb = _best_pair(_deep_chain(n, reverse=reverse), n + 1,
                                         _deep_chain(2 * n, reverse=reverse), 2 * n + 1)
    assert t_big < 6 * t_small, (t_small, t_big)


@pytest.mark.parametrize("reverse", [False, True])
def test_deep_chain_time_per_output_character_is_flat(reverse):
    # Time divided by the characters returned must stay flat as N doubles.
    # Quadratic work per output character would show a per-character ratio
    # near 2. The flat limit of 1.5 catches that growth.
    n = 1500
    t_small, c_small, t_big, c_big = _best_pair(_deep_chain(n, reverse=reverse), n + 1,
                                                _deep_chain(2 * n, reverse=reverse), 2 * n + 1)
    assert (t_big / c_big) < 1.5 * (t_small / c_small), (t_small, c_small, t_big, c_big)


@pytest.mark.parametrize("name, refusal", [
    (b"..", "bad path name"),
    (b"a/..", "bad path name"),
    (b"..\\x", "path leaves the install root"),
    (b"x\\..\\y", "path leaves the install root"),
    (b"\\..", "path leaves the install root"),
])
@pytest.mark.parametrize("depth", [0, 3000])
def test_unsafe_names_refused_at_any_depth(name, refusal, depth):
    with pytest.raises(ManifestError, match=refusal):
        va._read_bom(_deep_chain(depth, name), "t")


def test_two_paths_vars_are_refused():
    with pytest.raises(ManifestError, match="two vars named Paths"):
        va._read_bom(_bom_build([_ROOT], dup_paths_var=True), "t")


@pytest.mark.parametrize("name", [b"a/b", b"", b"..", b"."])
def test_bad_names_are_refused(name):
    with pytest.raises(ManifestError, match="bad path name"):
        va._read_bom(_bom_build([_ROOT, (2, 1, name, 2, 0o40755, 0, 0)]), "t")


def test_non_utf8_name_is_refused():
    with pytest.raises(ManifestError, match="not UTF-8"):
        va._read_bom(_bom_build([_ROOT, (2, 1, b"\xff", 2, 0o40755, 0, 0)]), "t")


def test_parent_loop_and_unknown_parent_are_refused():
    with pytest.raises(ManifestError, match="bad parent chain"):
        va._read_bom(_bom_build([_ROOT, (2, 3, b"a", 2, 0o40755, 0, 0),
                                 (3, 2, b"b", 2, 0o40755, 0, 0)]), "t")
    with pytest.raises(ManifestError, match="bad parent chain"):
        va._read_bom(_bom_build([_ROOT, (2, 9, b"a", 2, 0o40755, 0, 0)]), "t")


def test_second_top_level_entry_is_refused():
    with pytest.raises(ManifestError, match="not the root"):
        va._read_bom(_bom_build([_ROOT, (2, 0, b"etc", 2, 0o40755, 0, 0)]), "t")


def test_leaf_hidden_from_the_chain_is_refused():
    bom = bytearray(_bom_build([_ROOT, (2, 1, b"a", 2, 0o40755, 0, 0)], leaves=[1, 1]))
    blocks = _blocks(bytes(bom))
    for a, ln in blocks:                    # cut the forward link of the first leaf
        if ln >= 12 and bom[a:a + 2] == b"\0\1" and struct.unpack_from(">I", bom, a + 4)[0]:
            struct.pack_into(">I", bom, a + 4, 0)
    with pytest.raises(ManifestError, match="different leaves"):
        va._read_bom(bytes(bom), "t")


def test_type_size_and_extra_entry_are_reported():
    payload = {"f": (0o100644, 0, 0, b"abc"), "d": (0o40755, 0, 0, None)}
    ck = va._posix_cksum(b"abc")
    good = {".": (2, 0o40755, 0, 0, 0, 0), "f": (1, 0o100644, 0, 0, 3, ck), "d": (2, 0o40755, 0, 0, 0, 0)}
    assert va._bom_problems(dict(good), payload) == []
    bad = dict(good, f=(1, 0o100644, 0, 0, 4, ck), d=(1, 0o40755, 0, 0, 0, 0), x=(1, 0o100644, 0, 0, 0, 0))
    problems = va._bom_problems(bad, payload)
    assert "pkg Bom /f size or checksum differs from the Payload" in problems
    assert "pkg Bom /d type 1, the Payload has a directory" in problems
    assert "pkg Bom lists /x, which the Payload does not install" in problems
