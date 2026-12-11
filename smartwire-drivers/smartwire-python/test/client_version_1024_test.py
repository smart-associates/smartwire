"""Offline: SET CLIENT_VERSION is the first statement after the login
(owner decision, issue #1024).

NPS decides from CLIENT_VERSION which data types the client gets: NPS 11.2
refuses JSON to an old client version. Before, the driver ran "set
nz_encoding", "set DateStyle" and a SELECT first. The REAL connect() runs
against the fake login server of handshake_server_test; the server closes
after the login, so the driver sends only its first statement.
Run: python3 test/client_version_1024_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from handshake_server_test import _connect, _fake_server  # noqa: E402
from smartwire import core  # noqa: E402


def test_client_version_is_the_first_statement():
    listener, thread, seen = _fake_server(b"Z" + b"\x00" * 8)
    try:
        _connect(listener)
    except core.ConnectionClosedError:
        pass
    finally:
        thread.join(5)
        listener.close()
    tail = seen["tail"]
    assert tail[:1] == b"P", tail[:40]
    sql = tail[5:tail.index(b"\x00", 5)].decode()
    assert sql == "SET CLIENT_VERSION = 'Release 12.0.5.0'", sql
    assert core.smartwire_client_version == "Release 12.0.5.0"
    print("ok   the first statement after the login is %s" % sql)


if __name__ == "__main__":
    test_client_version_is_the_first_statement()
    print("client_version_1024_test: all passed")
