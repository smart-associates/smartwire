"""Offline: the query with no FROM gives BYTEINT as int, VARBINARY as bytes (#490).

On the text-row path NPS sends BYTEINT (OID 2500) as '5' and VARBINARY
(OID 2568) and a hex literal
(OID 2569) as the text X'00FF27' (measured on NPS 7.2 and 11.2). Before
the fix both OIDs fell to the default text_recv and came back as str.
The test opens a Connection to a local listener; a fake Handshake stops
it after the type map is built. No appliance is necessary.
Run: python3 test/text_row_types_490_test.py
"""
import os
import socket
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import handshake  # noqa: E402


class _Stop(Exception):
    pass


def connection(text_values):
    lst = socket.socket()
    lst.bind(("127.0.0.1", 0))
    lst.listen(1)
    got = {}

    class FakeHandshake:
        def __init__(self, *a, **k):
            pass

        def startup(self, *a, **k):
            # The Connection that is in __init__ now.
            got["conn"] = sys._getframe(1).f_locals["self"]
            raise _Stop()

        def close_hard(self):
            pass
    try:
        with mock.patch.object(handshake, "Handshake", FakeHandshake):
            try:
                smartwire.connect(user="u", host="127.0.0.1",
                                  port=lst.getsockname()[1], database="d",
                                  password="p", text_values=text_values)
            except _Stop:
                pass
    finally:
        lst.close()
    return got["conn"]


def decode(conn, oid, text):
    data = b"??" + text.encode("utf8")
    return conn.pg_types[oid][1](data, 2, len(data) - 2)


def main():
    fails = 0
    cases = [(2500, "5", 5), (2500, "-128", -128), (2500, "127", 127),
             (2568, "X'00FF27'", b"\x00\xff\x27"), (2568, "X''", b""),
             (2568, "X'0102'", b"\x01\x02"), (2568, "x'ab'", b"\xab"),
             (2569, "X'0102'", b"\x01\x02")]
    for tv in (False, True):
        conn = connection(tv)
        for oid, text, want in cases:
            got = decode(conn, oid, text)
            ok = got == want and type(got) is type(want)
            fails += not ok
            print("%s tv=%s %d %r -> %r" % ("ok  " if ok else "FAIL", tv,
                                            oid, text, got))
        # A text that is not X'..' hex must raise, never give wrong bytes.
        for bad in ("00FF", "X'0'", "X'zz'"):
            try:
                got = decode(conn, 2568, bad)
            except Exception as e:  # noqa: BLE001
                print("ok   tv=%s 2568 %r raises %s" % (tv, bad,
                                                         type(e).__name__))
            else:
                fails += 1
                print("FAIL tv=%s 2568 %r -> %r" % (tv, bad, got))
    print("FAILED: %d" % fails if fails else "all ok")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
