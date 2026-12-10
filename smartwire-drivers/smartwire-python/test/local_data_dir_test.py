"""Offline: local_data_dir confines external-table client files (issue #37).

A fake server sends 'l' (load), 'u'+'U' (unload) and 'e' (log) frames
that name paths inside and outside the root. The REAL execute() and
response loop of the driver run against an in-memory stream. No appliance
is necessary. Run: python3 test/local_data_dir_test.py
"""
import inspect
import io
import logging
import os
import sys
import tempfile
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

i32 = core.i_pack
MARK = b"\x00\x00\x00\x00"
READY = b"Z" + MARK
SECRET = b"DUMMY-SECRET-123\n"


def _conn(server_bytes, root):
    conn = object.__new__(core.Connection)
    stream = io.BytesIO(server_bytes)

    def read(n):
        data = stream.read(n)
        if len(data) != n:
            raise AssertionError("driver read past the fake server data")
        return data

    written = bytearray()
    conn._read = read
    conn._write = written.extend
    conn._flush = lambda: None
    conn._usock = mock.MagicMock()
    conn._sock = mock.MagicMock()
    conn.log = logging.getLogger("local-data-dir-test")
    conn.error = None
    conn.status = 0
    conn.commandNumber = -1
    conn._client_encoding = "utf8"
    conn._extab_load_error = None
    conn._local_data_dir = root
    return conn, written, stream


def _l_frame(path):
    return (b"l" + MARK + MARK + path.encode() + b"\x00" + i32(1) + i32(0)
            + i32(65536))


def _u_frame(path, data):
    p = path.encode()
    return (b"u" + MARK + b"\x00" * 26 + i32(len(p)) + p
            + b"U" + MARK + MARK + i32(core.EXTAB_SOCK_DATA) + i32(len(data))
            + data + i32(core.EXTAB_SOCK_DONE))


def _e_frame(directory, name, data):
    d = directory.encode() + b"\x00"
    return (b"e" + MARK + i32(len(d)) + d + name.encode() + b"\x00" + i32(1)
            + i32(len(data)) + data + i32(0))


def _run(conn):
    try:
        conn.execute(mock.MagicMock(query_timeout=None), "select 1", None)
    except core.ProgrammingError as exc:
        return exc
    return None


def test_connect_has_parameter():
    assert "local_data_dir" in inspect.signature(smartwire.connect).parameters
    assert "local_data_dir" in inspect.signature(
        core.Connection.__init__).parameters
    print("ok   connect() and Connection accept local_data_dir")


def test_load_outside_root_sends_no_bytes(tmp):
    root = os.path.join(tmp, "root")
    outside = os.path.join(tmp, "dummy_secret.txt")
    with open(outside, "wb") as f:
        f.write(SECRET)
    for path in (outside, os.path.join(root, "..", "dummy_secret.txt")):
        conn, written, stream = _conn(_l_frame(path) + READY, root)
        exc = _run(conn)
        assert exc is not None and "outside" in str(exc), exc
        assert SECRET not in written, written
        # Client version, then ERROR, never DONE: DONE reads as an empty
        # file and would commit a 0-row load. The protocol stays in sync.
        tail = written[written.rindex(i32(1)) + 4:]
        assert tail.startswith(i32(core.EXTAB_SOCK_ERROR)), written
        assert not tail.startswith(i32(core.EXTAB_SOCK_DONE)), written
        # The server gets the fixed 12-byte frame only (#292): no resolved
        # path, no local_data_dir (#51).
        want = bytes.fromhex("000000020002455200024f52")
        assert bytes(tail) == want, (bytes(tail), want)
        assert stream.read() == b"", "the driver did not read to 'Z'"
    print("ok   'l' outside root: refused, no file bytes, in sync")


def test_load_inside_root_sends_bytes(tmp):
    root = os.path.join(tmp, "root")
    inside = os.path.join(root, "in.txt")
    with open(inside, "wb") as f:
        f.write(SECRET)
    conn, written, _ = _conn(_l_frame(inside) + READY, root)
    assert _run(conn) is None
    assert SECRET in written
    print("ok   'l' inside root: file sent")


def test_load_symlink_out_refused(tmp):
    root = os.path.join(tmp, "root")
    link = os.path.join(root, "link")
    os.symlink(tmp, link)
    conn, written, _ = _conn(
        _l_frame(os.path.join(link, "dummy_secret.txt")) + READY, root)
    exc = _run(conn)
    assert exc is not None and SECRET not in written
    print("ok   'l' through a symlink out of root: refused")


def test_sibling_prefix_refused(tmp):
    root = os.path.join(tmp, "root")
    evil = os.path.join(tmp, "rootevil")
    os.mkdir(evil)
    target = os.path.join(evil, "x.dat")
    conn, _, _ = _conn(_u_frame(target, b"abc") + READY, root)
    exc = _run(conn)
    assert exc is not None and not os.path.exists(target)
    print("ok   'u' to sibling dir with the same prefix: refused")


def test_unload_outside_root_writes_nothing(tmp):
    root = os.path.join(tmp, "root")
    target = os.path.join(tmp, "created_by_server.dat")
    conn, written, stream = _conn(_u_frame(target, b"PAYLOAD") + READY, root)
    exc = _run(conn)
    assert exc is not None and "outside" in str(exc), exc
    assert not os.path.exists(target)
    assert stream.read() == b""
    print("ok   'u' outside root: refused, no file, in sync")


def test_unload_inside_root_writes(tmp):
    root = os.path.join(tmp, "root")
    target = os.path.join(root, "out.dat")
    conn, _, _ = _conn(_u_frame(target, b"PAYLOAD") + READY, root)
    assert _run(conn) is None
    with open(target, "rb") as f:
        assert f.read() == b"PAYLOAD"
    print("ok   'u' inside root: file written")


def test_log_outside_root_writes_nothing(tmp):
    # #230: a log file outside the root is written inside it, with no
    # error (the server has already finished the load). Nothing is written
    # outside the root.
    root = os.path.join(tmp, "root")
    conn, _, stream = _conn(_e_frame(tmp, "srvlog", b"LOGDATA") + READY, root)
    exc = _run(conn)
    assert exc is None, exc
    assert not os.path.exists(os.path.join(tmp, "srvlog.nzlog"))
    assert stream.read() == b""
    with open(os.path.join(root, "srvlog.nzlog"), "rb") as f:
        assert f.read() == b"LOGDATA"
    conn, _, _ = _conn(_e_frame(root, "srvlog", b"LOGDATA") + READY, root)
    assert _run(conn) is None
    assert os.path.exists(os.path.join(root, "srvlog.nzlog"))
    print("ok   'e' outside root: written inside root, nothing outside")


def test_final_symlink_load_refused(tmp):
    root = os.path.join(tmp, "root")
    outside = os.path.join(tmp, "dummy_secret.txt")
    with open(outside, "wb") as f:
        f.write(SECRET)
    link = os.path.join(root, "innocent.txt")
    os.symlink(outside, link)
    conn, written, stream = _conn(_l_frame(link) + READY, root)
    exc = _run(conn)
    assert exc is not None and "symlink" in str(exc), exc
    assert SECRET not in written
    assert stream.read() == b""
    print("ok   'l' final-component symlink out of root: refused")


def test_final_symlink_unload_refused(tmp):
    root = os.path.join(tmp, "root")
    outside = os.path.join(tmp, "victim.dat")
    with open(outside, "wb") as f:
        f.write(b"ORIGINAL")
    link = os.path.join(root, "out.dat")
    os.symlink(outside, link)
    conn, _, stream = _conn(_u_frame(link, b"PAYLOAD") + READY, root)
    exc = _run(conn)
    # #656: by default O_EXCL refuses the existing link.
    assert exc is not None and "exists" in str(exc), exc
    conn, _, stream = _conn(_u_frame(link, b"PAYLOAD") + READY, root)
    conn._unload_overwrite = True  # the #51/#98 symlink check
    exc = _run(conn)
    assert exc is not None and "symlink" in str(exc), exc
    with open(outside, "rb") as f:
        assert f.read() == b"ORIGINAL"
    assert stream.read() == b""
    # 'e' through a final-component symlink.
    # 'e' through a final-component symlink: the link is not followed.
    # #230: the log file is skipped with a notice, not an error.
    os.symlink(outside, os.path.join(root, "srvlog.nzlog"))
    conn, _, _ = _conn(_e_frame(root, "srvlog", b"LOGDATA") + READY, root)
    exc = _run(conn)
    assert exc is None, exc
    with open(outside, "rb") as f:
        assert f.read() == b"ORIGINAL"
    print("ok   'u' and 'e' final-component symlink out of root: not "
          "followed")


def _fifo_reader(path, got):
    """Attach the reader BEFORE the unload (#656: no reader is refused):
    a non-blocking open for read returns at once; the thread then reads to
    EOF in blocking mode."""
    import threading
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    os.set_blocking(fd, True)
    # A FIFO read returns EOF while no writer is open: hold one until the
    # caller calls t.done() after the unload.
    hold = os.open(path, os.O_WRONLY | os.O_NONBLOCK)

    def read():
        with os.fdopen(fd, "rb") as f:
            got.append(f.read())
    t = threading.Thread(target=read)
    t.done = lambda: os.close(hold)
    t.start()
    return t


def test_fifo_unload_inside_root(tmp):
    import threading
    root = os.path.join(tmp, "root")
    fifo = os.path.join(root, "pipe")
    os.mkfifo(fifo)
    got = []
    t = _fifo_reader(fifo, got)   # #656: the reader must be attached first
    conn, _, _ = _conn(_u_frame(fifo, b"PAYLOAD") + READY, root)
    assert _run(conn) is None
    t.done()
    t.join(10)
    assert got == [b"PAYLOAD"], got
    print("ok   'u' to a FIFO inside root: still works")


def test_unset_root_unchanged(tmp):
    target = os.path.join(tmp, "free.dat")
    conn, _, _ = _conn(_u_frame(target, b"X") + READY, None)
    assert _run(conn) is None and os.path.exists(target)
    print("ok   local_data_dir unset: behaviour unchanged")


def test_hard_link_load_and_unload_refused(tmp):
    # (#51) A hard link inside the root to a file outside it: the load must
    # not upload it, and the unload must neither write to nor TRUNCATE it.
    root = os.path.join(tmp, "root")
    outside = os.path.join(tmp, "victim.txt")
    with open(outside, "wb") as f:
        f.write(SECRET)
    hard = os.path.join(root, "hard.dat")
    os.link(outside, hard)
    conn, written, stream = _conn(_l_frame(hard) + READY, root)
    exc = _run(conn)
    assert exc is not None and "hard links" in str(exc), exc
    assert SECRET not in written, written
    conn, written, stream = _conn(_u_frame(hard, b"EVIL") + READY, root)
    # #656: the default refuses the existing file before this check; the
    # option reaches the hard-link check.
    conn._unload_overwrite = True
    exc = _run(conn)
    assert exc is not None and "hard links" in str(exc), exc
    with open(outside, "rb") as f:
        assert f.read() == SECRET, "outside file was changed or truncated"
    print("ok   hard link to an outside file: load and unload refused, file untouched")


if __name__ == "__main__":
    test_connect_has_parameter()
    for fn in (test_hard_link_load_and_unload_refused, test_load_outside_root_sends_no_bytes,
               test_load_inside_root_sends_bytes,
               test_load_symlink_out_refused,
               test_sibling_prefix_refused,
               test_unload_outside_root_writes_nothing,
               test_unload_inside_root_writes,
               test_log_outside_root_writes_nothing,
               test_final_symlink_load_refused,
               test_final_symlink_unload_refused,
               test_fifo_unload_inside_root,
               test_unset_root_unchanged):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = os.path.realpath(tmp)
            os.mkdir(os.path.join(tmp, "root"))
            fn(tmp)
    print("all local_data_dir tests passed")
