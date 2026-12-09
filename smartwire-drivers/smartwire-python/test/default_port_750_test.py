"""Offline: connect() defaults to the NPS port 5480 (#750).

Before the fix the default was 5432 (the PostgreSQL port). A call such as
smartwire.connect(host=..., user=..., password=...) and a SQLAlchemy URL
without a port gave "Connection refused" with no hint about the port.
Run: python3 test/default_port_750_test.py
"""
import inspect
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from handshake_server_test import smartwire  # noqa: E402


def test_signature_default():
    default = inspect.signature(smartwire.connect).parameters["port"].default
    assert default == 5480, "connect() port default is %r, want 5480" % default
    print("ok   connect() signature default port is 5480")


def test_connection_gets_5480_when_port_is_omitted():
    # Replace Connection to see which port connect() passes on, with no
    # network. A URL without a port reaches connect() with no port key.
    seen = {}

    class Spy:
        def __init__(self, user, host, unix_sock, port, *a, **kw):
            seen["port"] = port

    real = smartwire.Connection
    smartwire.Connection = Spy
    try:
        smartwire.connect(user="u", host="h", database="d", password="p")
    finally:
        smartwire.Connection = real
    assert seen["port"] == 5480, seen
    print("ok   connect() without port passes 5480 to Connection")


if __name__ == "__main__":
    test_signature_default()
    test_connection_gets_5480_when_port_is_omitted()
    print("all 2 default port tests passed")
