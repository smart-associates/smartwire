"""Offline: the default connect() does not set the driver logger to DEBUG
(#567).

Before the fix, logLevel=0 (the default) set the driver logger to DEBUG,
and its records reached an application root handler at WARNING: every SQL
text, with literals. A library must leave the level to the application.
Runs the REAL connect() against the fake server of handshake_server_test.py.
Run: python3 test/log_default_567_test.py
"""
import io
import logging
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import handshake_server_test as hs  # noqa: E402
from handshake_server_test import core, smartwire  # noqa: E402


def _connect_default():
    listener, thread, seen = hs._fake_server(b"Z" + b"\x00" * 8)
    try:
        smartwire.connect(user="u", host="127.0.0.1",
                          port=listener.getsockname()[1], database="d567",
                          password="p", timeout=10)
    except core.ConnectionClosedError:
        pass   # the fake server ends the session after the handshake
    finally:
        thread.join(5)
        listener.close()


def test_default_sends_nothing_below_warning():
    buf = io.StringIO()
    root = logging.getLogger()
    handler = logging.StreamHandler(buf)
    handler.setLevel(logging.DEBUG)   # the handler lets all through
    handler.setFormatter(logging.Formatter("%(levelname)s %(message)s"))
    root.addHandler(handler)
    old = root.level
    root.setLevel(logging.WARNING)
    try:
        _connect_default()
    finally:
        root.removeHandler(handler)
        root.setLevel(old)
    lines = [l for l in buf.getvalue().splitlines()
             if l.startswith(("DEBUG", "INFO"))]
    assert not lines, "records below WARNING reached the root: %r" % lines[:3]
    level = logging.getLogger("smartwire.Connection[d567}]").level
    assert level == logging.NOTSET, level
    print("ok   default connect: no DEBUG/INFO record at a WARNING root; "
          "the logger level is left to the application")


def test_package_logger_has_null_handler():
    handlers = logging.getLogger("smartwire").handlers
    assert any(isinstance(h, logging.NullHandler) for h in handlers), handlers
    print("ok   the smartwire logger has a NullHandler")


if __name__ == "__main__":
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
    print("all #567 tests passed")
