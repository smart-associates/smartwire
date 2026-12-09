"""Offline: the connection keeps no copy of the password (#511).

Before the fix, Connection.password held the password (as bytes) for the
life of the object, also after close(). A debugger, a crash reporter that
dumps attributes, or a pickle exposed it. Nothing read it after the login.
Runs the REAL connect() against the fake server of handshake_server_test.py.
Run: python3 test/password_attr_511_test.py
"""
import logging
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import handshake_server_test as hs  # noqa: E402
from handshake_server_test import core  # noqa: E402

SECRET = "pw-511-secret"


def _holds(obj, seen=None):
    """Attribute names of obj whose value contains the secret."""
    found = []
    for name, value in vars(obj).items():
        text = value if isinstance(value, (str, bytes)) else None
        if text is None:
            continue
        if isinstance(text, bytes):
            text = text.decode("utf8", "replace")
        if SECRET in text:
            found.append(name)
    return found


def test_no_password_attribute():
    captured = {}
    real_init = core.Connection.__init__

    def spy(self, *a, **kw):
        captured["conn"] = self
        return real_init(self, *a, **kw)
    listener, thread, seen = hs._fake_server(b"Z" + b"\x00" * 8)
    core.Connection.__init__ = spy
    try:
        hs.smartwire.connect(user="u", host="127.0.0.1",
                     port=listener.getsockname()[1], database="d",
                     password=SECRET, timeout=10)
    except core.ConnectionClosedError:
        pass   # the fake server ends the session after the handshake
    finally:
        core.Connection.__init__ = real_init
        thread.join(5)
        listener.close()
    conn = captured["conn"]
    held = _holds(conn)
    assert not held, "attributes hold the password: %r" % held
    assert not hasattr(conn, "password"), "Connection.password exists"
    print("ok   no attribute of the connection holds the password")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        test_no_password_attribute()
    except Exception as exc:
        print("FAIL %r" % exc)
        sys.exit(1)
    print("all #511 tests passed")
