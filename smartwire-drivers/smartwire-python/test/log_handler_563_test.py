"""Offline: a connection with LogOptions.Logfile leaks no file handler, and
one connection's log level does not change another's (#563).

Before the fix, each connect added a RotatingFileHandler('smartwire.log')
to a logger that all connections to one database share, and close() never
removed it: one file descriptor per connection, and each record written
once per earlier connection. setLevel() and propagate were set on that
shared logger, so the last connection's options changed all the others.
Run: python3 test/log_handler_563_test.py
"""
import logging
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import handshake_server_test as hs  # noqa: E402
from handshake_server_test import core, smartwire  # noqa: E402
import nextset_154_test as base  # noqa: E402

NAME = "smartwire.Connection[d563}]"


def _fds():
    return len(os.listdir("/proc/self/fd"))


def _failed_connect(**kw):
    listener, thread, seen = hs._fake_server(b"Z" + b"\x00" * 8)
    try:
        smartwire.connect(user="u", host="127.0.0.1",
                          port=listener.getsockname()[1], database="d563",
                          password="p", timeout=10, **kw)
    except core.ConnectionClosedError:
        pass
    finally:
        thread.join(5)
        listener.close()


def test_failed_connects_leak_no_handler():
    old = os.getcwd()
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        try:
            _failed_connect(logOptions=core.LogOptions.Logfile)
            start = _fds()
            for _ in range(5):
                _failed_connect(logOptions=core.LogOptions.Logfile)
            assert _fds() <= start, (start, _fds())
        finally:
            os.chdir(old)
    shared = logging.getLogger(NAME)
    assert not [h for h in shared.handlers
                if isinstance(h, logging.FileHandler)], shared.handlers
    print("ok   failed connects with Logfile leave no handler and no fd")


def test_close_removes_the_file_handler():
    old = os.getcwd()
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        try:
            start = _fds()
            conns = []
            for _ in range(5):
                c = base._connection(base.FakeNps())
                c.log = core._ConnectionLog("d563", logging.INFO,
                                            core.LogOptions.Logfile)
                conns.append(c)
            c.log.info("one record 563")
            for c in conns:
                c.close()
            assert _fds() <= start, (start, _fds())
            with open(os.path.join(tmp, "smartwire.log")) as f:
                assert f.read().count("one record 563") == 1
        finally:
            os.chdir(old)
    print("ok   close() closes the file handler; each record is written "
          "once")


def test_levels_are_per_connection():
    shared = logging.getLogger(NAME)
    before = (shared.level, shared.propagate)
    a = core._ConnectionLog("d563", logging.WARNING, core.LogOptions.Inherit)
    b = core._ConnectionLog("d563", logging.DEBUG, core.LogOptions.Disabled)
    assert not a.isEnabledFor(logging.DEBUG)
    assert b.isEnabledFor(logging.DEBUG)
    assert (shared.level, shared.propagate) == before, \
        (shared.level, shared.propagate)
    a.close()
    b.close()
    print("ok   each connection keeps its own level; the shared logger is "
          "unchanged")


if __name__ == "__main__":
    logging.disable(logging.NOTSET)
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                failed += 1
                print("FAIL %s: %r" % (name, exc))
    if failed:
        sys.exit(1)
    print("all #563 tests passed")
