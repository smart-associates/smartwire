"""Offline: #656. An unload replaced a client file that exists.

The server names the client file of an unload and of its log files.
Without local_data_dir it can name any file of the client user. The driver
now creates the file with O_CREAT|O_EXCL: an existing unload file stays as
it was and the query raises with the path and the option; an existing log
file stays as it was (a notice); a log open never follows a symlink.
connect(unload_overwrite=True) replaces the files. Drives the REAL
Connection.query against a loopback fake server.
Run: python3 test/unload_no_overwrite_656_test.py
"""
import asyncio
import inspect
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, ".."))
import smartwire_async  # noqa: E402
from smartwire_async import Connection  # noqa: E402
from exttab_symlink_test import READY, _query, _u_frame  # noqa: E402
import logdir_513_test as l513  # noqa: E402

OLD = b"precious data\n"
OVERWRITE = [False]
TS = [False]
_init = Connection.__init__


def _patched(self, *a, **k):
    _init(self, *a, **k)
    self._unload_overwrite = OVERWRITE[0]
    self._unload_timestamp = TS[0]


Connection.__init__ = _patched


def _existing(path):
    with open(path, "wb") as f:
        f.write(OLD)


def _read(path):
    with open(path, "rb") as f:
        return f.read()


async def test_unload_existing_refused():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        for use_root in (None, root):
            _existing(target)
            OVERWRITE[0] = False
            err, _ = await _query(_u_frame(target, b"ROW\n") + READY, use_root, OVERWRITE[0])
            assert err and target in err and "unload_overwrite=True" in err, err
            assert _read(target) == OLD, "the existing file was changed"
            assert os.listdir(root) == ["out.txt"], os.listdir(root)
            OVERWRITE[0] = True
            err, _ = await _query(_u_frame(target, b"ROW\n") + READY, use_root, OVERWRITE[0])
            assert err is None, err
            assert _read(target) == b"ROW\n", "unload_overwrite did not replace"
        OVERWRITE[0] = False
        link = os.path.join(root, "link.txt")
        os.symlink(os.path.join(root, "elsewhere"), link)
        err, _ = await _query(_u_frame(link, b"ROW\n") + READY, None, OVERWRITE[0])
        assert err and "exists" in err, err
        assert not os.path.exists(os.path.join(root, "elsewhere"))
        new = os.path.join(root, "new.txt")
        err, _ = await _query(_u_frame(new, b"ROW\n") + READY, None, OVERWRITE[0])
        assert err is None and _read(new) == b"ROW\n", err
    print("ok   unload: existing file and link refused and kept; option replaces")


async def test_log_existing_kept_and_link_not_followed():
    # #656 (owner decision): an existing log name gets a fresh name; the
    # old file is never appended to or replaced; a link is never followed.
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        log = os.path.join(root, "SW513.nzlog")
        for use_root in (None, root):
            for ow in (False, True):
                OVERWRITE[0] = ow
                _existing(log)
                res, again = await l513.run(l513.answer(root), use_root)
                assert _read(log) == OLD, "the existing log file was changed"
                assert _read(log + ".2") == b"load log\n", "the new log is missing"
                assert _read(log + ".3") == b"load log\n", "the second new log is missing"
                assert any(log + ".2" in n for n in res.notices), res.notices
                for name in os.listdir(root):
                    os.remove(os.path.join(root, name))
        victim = os.path.join(root, "victim")
        os.symlink(victim, log)
        for use_root in (None, root):
            OVERWRITE[0] = False
            await l513.run(l513.answer(root), use_root)
            assert not os.path.exists(victim), "the log open followed a link"
            assert _read(log + ".2") == b"load log\n"
            os.remove(log + ".2")
            os.remove(log + ".3")
        OVERWRITE[0] = True
        err, _ = await _query(_u_frame(log, b"ROW\n") + READY, None, OVERWRITE[0])
        assert err is not None and not os.path.exists(victim), \
            "unload_overwrite=True followed a link"
    OVERWRITE[0] = False
    print("ok   log: existing file kept, new log in .2/.3, link never followed")


async def test_fifo_swap_and_link_to_fifo_refused():
    # #656 review: the FIFO stat follows links and can race. (a) stat says
    # FIFO, the name is a regular file: not emptied, also without the
    # option. (b) a link to a real FIFO: refused, not followed.
    import stat as st
    from unittest import mock
    real_stat = os.stat
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        fifo = os.path.join(root, "p")
        os.mkfifo(fifo)
        link = os.path.join(root, "l")
        os.symlink(fifo, link)

        def fake(path, *a, **k):
            r = real_stat(path, *a, **k)
            if path == target:
                return os.stat_result((st.S_IFIFO | 0o600,) + tuple(r)[1:])
            return r
        for use_root in (None, root):
            for ow in (False, True):
                _existing(target)
                with mock.patch.object(smartwire_async._os, "stat", fake):
                    err, _ = await _query(_u_frame(target, b"ROW\n") + READY, use_root, ow)
                assert err is not None, "a swapped FIFO was written"
                assert _read(target) == OLD, "the swapped file was changed"
                err, _ = await _query(_u_frame(link, b"ROW\n") + READY, use_root, ow)
                assert err is not None, "a link to a FIFO was followed"
    print("ok   FIFO swapped for a file: kept; link to a FIFO: refused")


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


async def test_fifo_without_reader():
    # #656 review: no reader -> a clear error at once, no hang, in step;
    # with a reader the data arrives.
    import threading
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        fifo = os.path.join(root, "p")
        os.mkfifo(fifo)
        for use_root in (None, root):
            err, _ = await asyncio.wait_for(
                _query(_u_frame(fifo, b"ROW\n") + READY, use_root), 10)
            assert err is not None and "no reader" in err, err
            got = []
            t = _fifo_reader(fifo, got)
            err, _ = await _query(_u_frame(fifo, b"ROW\n") + READY, use_root)
            t.done()
            t.join(5)
            assert err is None and got == [b"ROW\n"], (err, got)
    print("ok   FIFO: no reader refused at once; reader gets data")


async def test_timestamp_option():
    # #656 (owner decision): unload_timestamp writes NAME.YYYYMMDD-HHMMSS,
    # then .2; the old file stays; overwrite wins.
    from unittest import mock

    class Fixed(smartwire_async._dt.datetime):
        @classmethod
        def now(cls, tz=None):
            return cls(2026, 12, 10, 9, 8, 7)
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        for use_root in (None, root):
            _existing(target)
            TS[0] = True
            with mock.patch.object(smartwire_async._dt, "datetime", Fixed):
                for _ in range(2):
                    err, _ = await _query(_u_frame(target, b"ROW\n") + READY, use_root)
                    assert err is None, err
            assert _read(target) == OLD, "the existing file was changed"
            stamped = target + ".20261210-090807"
            assert _read(stamped) == b"ROW\n" and _read(stamped + ".2") == b"ROW\n", \
                os.listdir(root)
            os.remove(stamped)
            os.remove(stamped + ".2")
            err, _ = await _query(_u_frame(target, b"ROW\n") + READY, use_root, True)
            TS[0] = False
            assert err is None and _read(target) == b"ROW\n", "overwrite did not win"
            assert os.listdir(root) == ["out.txt"], os.listdir(root)
    print("ok   unload_timestamp: NAME.YYYYMMDD-HHMMSS, then .2; overwrite wins")


async def test_overwrite_refuses_a_device_and_a_late_fifo():
    # #656 review: unload_overwrite=True must not write to a device, and a
    # FIFO with no reader that the stat probe did not see must not hang.
    import stat as st
    from unittest import mock
    err, _ = await asyncio.wait_for(
        _query(_u_frame("/dev/./null", b"ROW\n") + READY, None, True), 10)
    assert err is not None and "neither a regular file nor a FIFO" in err, err
    with tempfile.TemporaryDirectory() as tmp:
        fifo = os.path.join(os.path.realpath(tmp), "p")
        os.mkfifo(fifo)
        real_stat = os.stat

        def fake(path, *a, **k):
            r = real_stat(path, *a, **k)
            if path == fifo:
                return os.stat_result((st.S_IFREG | 0o600,) + tuple(r)[1:])
            return r
        with mock.patch.object(smartwire_async._os, "stat", fake):
            err, _ = await asyncio.wait_for(
                _query(_u_frame(fifo, b"ROW\n") + READY, None, True), 10)
        assert err is not None and "no reader" in err, err
    print("ok   unload_overwrite: device refused; late FIFO with no reader refused")


def test_bool_option_strict():
    for bad in ("ture", 2, "x"):
        try:
            smartwire_async._bool_option("unload_overwrite", bad)
        except smartwire_async.SmartWireError:
            pass
        else:
            raise AssertionError("%r accepted" % (bad,))
    assert smartwire_async._bool_option("x", "Yes") is True
    print("ok   unload_overwrite / unload_timestamp: strict bool parse")


def test_connect_option():
    p = inspect.signature(smartwire_async.connect).parameters["unload_overwrite"]
    assert p.default is False
    print("ok   connect(unload_overwrite=False) is the default")


async def main():
    failed = 0
    for t in (test_unload_existing_refused,
              test_log_existing_kept_and_link_not_followed,
              test_fifo_swap_and_link_to_fifo_refused,
              test_fifo_without_reader,
              test_timestamp_option,
              test_overwrite_refuses_a_device_and_a_late_fifo):
        try:
            await t()
        except AssertionError as exc:
            failed += 1
            print("FAIL %s: %s" % (t.__name__, exc))
    test_connect_option()
    test_bool_option_strict()
    if failed:
        raise SystemExit("%d #656 tests FAILED" % failed)
    print("all #656 tests passed")


if __name__ == "__main__":
    asyncio.run(main())
