"""Offline: issue #98. With local_data_dir set, a co-user who swaps a parent
directory for a symlink between the path check and the open must not make
the driver write or read a file outside the root.

The test runs the REAL _checked_ext_path, then swaps the parent directory
for a symlink to a directory outside the root, then runs the REAL
_open_ext_write / _open_contained. It checks the component walk (dir_fd)
and, with the walk switched off, the kernel-path check of the opened
descriptor.
Run: python3 test/exttab_parent_swap_98_test.py   (or pytest)
"""
import logging
import os
import shutil
import sys
import tempfile
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402


def _conn(root):
    conn = object.__new__(core.Connection)
    conn.log = logging.getLogger("parent-swap-98")
    conn._local_data_dir = root
    conn._extab_refused = None
    return conn


def _setup():
    base = tempfile.mkdtemp()
    root = os.path.join(base, "root")
    outside = os.path.join(base, "outside")
    os.makedirs(os.path.join(root, "sub"))
    os.makedirs(outside)
    with open(os.path.join(outside, "load.dat"), "wb") as f:
        f.write(b"OUTSIDE-SECRET\n")
    return base, root, outside


def _swap(root, outside):
    sub = os.path.join(root, "sub")
    os.rename(sub, sub + ".old")
    os.symlink(outside, sub)


def _write_case(no_walk):
    base, root, outside = _setup()
    try:
        conn = _conn(root)
        checked = conn._checked_ext_path(os.path.join(root, "sub", "unload.dat"))
        assert checked is not None, "the check refused a path inside the root"
        _swap(root, outside)
        ctx = mock.patch.object(os, "supports_dir_fd", set()) if no_walk else mock.MagicMock()
        with ctx:
            fh = conn._open_ext_write(checked, "wb+")
        fh.write(b"SERVER-DATA\n")
        fh.close()
        leaked = os.path.join(outside, "unload.dat")
        if no_walk:
            # Without dir_fd the open by path can create an EMPTY file before
            # the descriptor check refuses it; no server byte may land there.
            assert not os.path.exists(leaked) or os.path.getsize(leaked) == 0, \
                "the driver wrote server data outside local_data_dir"
        else:
            assert not os.path.exists(leaked), \
                "the driver created a file outside local_data_dir"
        assert conn._extab_refused, "no refusal was recorded"
    finally:
        shutil.rmtree(base)


def _load_case(no_walk):
    base, root, outside = _setup()
    try:
        conn = _conn(root)
        checked = conn._checked_ext_path(os.path.join(root, "sub", "load.dat"))
        assert checked is not None
        _swap(root, outside)
        ctx = mock.patch.object(os, "supports_dir_fd", set()) if no_walk else mock.MagicMock()
        with ctx:
            fh = conn._open_contained(checked, False, "rb")
        assert fh is None, "the driver opened %r outside the root" % fh
        assert conn._extab_refused, "no refusal was recorded"
    finally:
        shutil.rmtree(base)


def test_write_parent_swap_walk():
    _write_case(no_walk=False)


def test_write_parent_swap_fd_path_check():
    _write_case(no_walk=True)


def test_load_parent_swap_walk():
    _load_case(no_walk=False)


def test_load_parent_swap_fd_path_check():
    _load_case(no_walk=True)


def test_inside_root_still_works():
    base, root, outside = _setup()
    try:
        conn = _conn(root)
        checked = conn._checked_ext_path(os.path.join(root, "sub", "ok.dat"))
        fh = conn._open_ext_write(checked, "wb+")
        fh.write(b"DATA\n")
        fh.close()
        with open(os.path.join(root, "sub", "ok.dat"), "rb") as f:
            assert f.read() == b"DATA\n"
        fh = conn._open_contained(checked, False, "rb")
        assert fh is not None and fh.read() == b"DATA\n"
        fh.close()
        assert conn._extab_refused is None, conn._extab_refused
    finally:
        shutil.rmtree(base)


if __name__ == "__main__":
    for t in (test_write_parent_swap_walk, test_write_parent_swap_fd_path_check,
              test_load_parent_swap_walk, test_load_parent_swap_fd_path_check,
              test_inside_root_still_works):
        t()
        print("ok   " + t.__name__)
    print("exttab_parent_swap_98_test: 5 passed")
