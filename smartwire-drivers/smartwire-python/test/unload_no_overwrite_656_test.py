"""Offline: issue #656. An unload replaced a client file that exists.

The server names the client file of an unload. Without local_data_dir it
can name any file of the client user. The driver truncated the file. Now
the driver creates the file with O_CREAT|O_EXCL: a file or a link that
exists stays as it was, execute raises after 'Z' with the path and the
option, and the connection stays in step. connect(unload_overwrite=True)
replaces the file. The test runs the REAL Cursor.execute against the
scripted server of the #195 test.
Run: python3 test/unload_no_overwrite_656_test.py
"""
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from unload_open_195_test import (  # noqa: E402
    FakeNps, UNLOAD_SQL, _connection, _select, core)

OLD = b"precious data\n"


def _existing(base, name="unload.dat"):
    target = os.path.join(base, name)
    with open(target, "wb") as f:
        f.write(OLD)
    return target


def _refused(c, target):
    try:
        c.cursor().execute(UNLOAD_SQL)
    except core.ProgrammingError as exc:
        text = str(exc)
        assert target in text, "the error does not name the file: " + text
        assert "unload_overwrite=True" in text, \
            "the error does not name the option: " + text
    else:
        raise AssertionError("an unload to an existing file did not raise")


def _check(local_data_dir):
    base = os.path.realpath(tempfile.mkdtemp())
    target = _existing(base)
    srv = FakeNps(target)
    c = _connection(srv)
    c._local_data_dir = local_data_dir and base
    _refused(c, target)
    assert srv.acks == [0], srv.acks
    with open(target, "rb") as f:
        assert f.read() == OLD, "the existing file was changed"
    assert sorted(os.listdir(base)) == ["unload.dat"], os.listdir(base)
    assert _select(c, 42) == [[42]], "the connection is out of step"
    os.remove(target)
    os.rmdir(base)


def test_existing_file_refused_without_local_data_dir():
    _check(False)
    print("ok   existing file, no local_data_dir: refused, file unchanged")


def test_existing_file_refused_with_local_data_dir():
    _check(True)
    print("ok   existing file, local_data_dir: refused, file unchanged")


def test_dangling_symlink_refused():
    # O_EXCL also refuses a link: the open never follows it.
    base = os.path.realpath(tempfile.mkdtemp())
    target = os.path.join(base, "unload.dat")
    os.symlink(os.path.join(base, "elsewhere"), target)
    c = _connection(FakeNps(target))
    _refused(c, target)
    assert not os.path.exists(os.path.join(base, "elsewhere"))
    # unload_overwrite=True replaces a file, but never through a link.
    c = _connection(FakeNps(target))
    c._unload_overwrite = True
    try:
        c.cursor().execute(UNLOAD_SQL)
    except core.Error:
        pass
    else:
        raise AssertionError("unload_overwrite=True followed a link")
    assert not os.path.exists(os.path.join(base, "elsewhere"))
    os.remove(target)
    os.rmdir(base)
    print("ok   dangling symlink: refused, nothing created")


def test_overwrite_option_replaces_file():
    for ldd in (False, True):
        base = os.path.realpath(tempfile.mkdtemp())
        target = _existing(base)
        srv = FakeNps(target)
        c = _connection(srv)
        c._local_data_dir = ldd and base
        c._unload_overwrite = True
        c.cursor().execute(UNLOAD_SQL)
        with open(target, "rb") as f:
            assert f.read() == b"1|a\n2|b\n", "the file was not replaced"
        os.remove(target)
        os.rmdir(base)
    print("ok   unload_overwrite=True: the existing file is replaced")


def test_new_file_still_written():
    base = os.path.realpath(tempfile.mkdtemp())
    target = os.path.join(base, "new.dat")
    c = _connection(FakeNps(target))
    c.cursor().execute(UNLOAD_SQL)
    with open(target, "rb") as f:
        assert f.read() == b"1|a\n2|b\n"
    os.remove(target)
    os.rmdir(base)
    print("ok   new file: written as before")


def test_connect_option_parsed():
    import inspect
    from smartwire import connect
    assert inspect.signature(connect).parameters[
        "unload_overwrite"].default is False
    assert core.Connection._unload_overwrite is False
    print("ok   connect(unload_overwrite=False) is the default")


def _log_conn(payload, ldd=None, overwrite=False):
    import io
    import logging
    import struct
    data = io.BytesIO(struct.pack("!i", len(payload)) + payload
                      + struct.pack("!i", 0))
    c = object.__new__(core.Connection)
    c._read = data.read
    c.log = logging.getLogger("t656")
    c.log.setLevel(logging.CRITICAL)
    c._local_data_dir = ldd
    c._unload_overwrite = overwrite
    c.autocommit = True
    return c


def test_existing_log_file_kept_new_name():
    # #656 (owner decision): a log file that exists stays as it was; the
    # new log goes to a fresh name (T.nzlog.2, ...). Not an error (#345).
    for ldd in (False, True):
        for overwrite in (False, True):
            base = os.path.realpath(tempfile.mkdtemp())
            target = _existing(base, "T.nzlog")
            for n, body in ((2, b"log two"), (3, b"log three")):
                c = _log_conn(body, ldd and base, overwrite)
                assert c.getFileFromBE(base, "T", 1) is not False
                assert c._extab_refused is None, c._extab_refused
                with open(target + ".%d" % n, "rb") as f:
                    assert f.read() == body, "the new log is missing"
            with open(target, "rb") as f:
                assert f.read() == OLD, "the existing log file was changed"
            for name in os.listdir(base):
                os.remove(os.path.join(base, name))
            os.rmdir(base)
    print("ok   existing log file: kept; new log written to T.nzlog.2, .3")


def test_log_symlink_not_followed():
    for ldd in (False, True):
        base = os.path.realpath(tempfile.mkdtemp())
        victim = os.path.join(base, "victim")
        link = os.path.join(base, "T.nzbad")
        os.symlink(victim, link)
        c = _log_conn(b"rows", ldd and base)
        c.getFileFromBE(base, "T", 2)
        assert not os.path.exists(victim), "the log open followed a link"
        with open(link + ".2", "rb") as f:
            assert f.read() == b"rows"
        for name in os.listdir(base):
            os.remove(os.path.join(base, name))
        os.rmdir(base)
    print("ok   log file symlink: never followed; new log in T.nzbad.2")

def test_fifo_swap_and_link_to_fifo_refused():
    # #656 review: the FIFO check (os.stat) follows links and can race.
    # (a) The stat says FIFO, but the name is a regular file by the open:
    # the file must not be emptied. (b) A link to a real FIFO: refused,
    # the link is not followed.
    import stat as st
    from unittest import mock
    real_stat = os.stat
    for ldd in (False, True):
        for overwrite in (False, True):
            base = os.path.realpath(tempfile.mkdtemp())
            target = _existing(base)

            def fake(path, *a, **k):
                r = real_stat(path, *a, **k)
                if path == target:
                    return os.stat_result((st.S_IFIFO | 0o600,) + tuple(r)[1:])
                return r
            c = _connection(FakeNps(target))
            c._local_data_dir = ldd and base
            c._unload_overwrite = overwrite
            with mock.patch.object(core.os, "stat", fake):
                try:
                    c.cursor().execute(UNLOAD_SQL)
                except core.Error:
                    pass
                else:
                    raise AssertionError("a swapped FIFO was written")
            with open(target, "rb") as f:
                assert f.read() == OLD, "the swapped file was changed"
            fifo = os.path.join(base, "p")
            os.mkfifo(fifo)
            link = os.path.join(base, "l")
            os.symlink(fifo, link)
            c = _connection(FakeNps(link))
            c._local_data_dir = ldd and base
            c._unload_overwrite = overwrite
            try:
                c.cursor().execute(UNLOAD_SQL)
            except core.Error:
                pass
            else:
                raise AssertionError("a link to a FIFO was followed")
            for name in os.listdir(base):
                os.remove(os.path.join(base, name))
            os.rmdir(base)
    print("ok   FIFO swapped for a file: kept; link to a FIFO: refused")


def test_fifo_without_reader_refused_and_with_reader_written():
    # #656 review: a FIFO with no reader must not hang the unload
    # (O_NONBLOCK gives ENXIO): a clear error, the session stays usable.
    # A FIFO with a reader still gets the data.
    import threading
    for ldd in (False, True):
        base = os.path.realpath(tempfile.mkdtemp())
        fifo = os.path.join(base, "p")
        os.mkfifo(fifo)
        c = _connection(FakeNps(fifo))
        c._local_data_dir = ldd and base
        try:
            c.cursor().execute(UNLOAD_SQL)
        except core.Error as exc:
            assert "no reader" in str(exc), exc
        else:
            raise AssertionError("an unload to a FIFO with no reader passed")
        assert _select(c, 42) == [[42]], "the connection is out of step"
        got = []
        t = threading.Thread(target=lambda: got.append(open(fifo, "rb").read()))
        t.start()
        import time
        time.sleep(0.2)  # the reader opens the FIFO first
        c = _connection(FakeNps(fifo))
        c._local_data_dir = ldd and base
        c.cursor().execute(UNLOAD_SQL)
        t.join(5)
        assert got == [b"1|a\n2|b\n"], got
        os.remove(fifo)
        os.rmdir(base)
    print("ok   FIFO: no reader refused at once, in step; reader gets data")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d tests passed" % len(tests))
