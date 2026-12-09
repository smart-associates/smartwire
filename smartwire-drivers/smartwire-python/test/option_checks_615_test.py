"""Offline: char_varchar_encoding and fetch_size are checked when set (#615).

Before the fix, connect() stored any char_varchar_encoding. A bad name or
None raised LookupError or TypeError only when the first CHAR or VARCHAR
row came, after the server ran the statement. Bytes that did not decode
raised a raw UnicodeDecodeError. Cursor.fetch_size took any value: '1000'
raised TypeError in the middle of the answer, -1 and True worked as 1.
No appliance is necessary: connect() must refuse before it opens a socket.
Run: python3 test/option_checks_615_test.py
"""
import os
import socket
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

FAILS = []


def check(what, ok, detail=""):
    print("%s %-44s %s" % ("ok  " if ok else "FAIL", what, detail))
    if not ok:
        FAILS.append(what)


class _NoNetwork(Exception):
    pass


def _no_socket(*a, **k):
    raise _NoNetwork("a socket was opened")


def main():
    socket.socket = _no_socket
    socket.create_connection = _no_socket
    for bad in ("bogus-enc", None, 7, b"latin9", ""):
        try:
            smartwire.connect(user="u", password="p", host="127.0.0.1",
                              port=5480, database="d",
                              char_varchar_encoding=bad)
            check("encoding %r refused" % (bad,), False, "connected")
        except smartwire.InterfaceError as e:
            check("encoding %r refused" % (bad,), True, str(e)[:50])
        except BaseException as e:  # noqa: BLE001
            check("encoding %r refused" % (bad,), False,
                  "%s.%s: %s" % (type(e).__module__, type(e).__name__, e))
    # A good name passes the check and reaches the network.
    for good in ("latin9", "UTF-8", "latin1"):
        try:
            smartwire.connect(user="u", password="p", host="127.0.0.1",
                              port=5480, database="d",
                              char_varchar_encoding=good)
            check("encoding %r accepted" % good, False, "no network call")
        except _NoNetwork:
            check("encoding %r accepted" % good, True)
        except BaseException as e:  # noqa: BLE001
            check("encoding %r accepted" % good, False,
                  "%s: %s" % (type(e).__name__, e))

    # Bytes that do not decode: DataError that names the column.
    conn = object.__new__(core.Connection)
    conn._char_varchar_encoding = "utf8"

    class Cur:
        ps = {"row_desc": [{"name": b"ID"}, {"name": b"V"}]}
    try:
        conn._decode_char(Cur(), b"e\xa4", 1)
        check("bad bytes raise DataError", False, "decoded")
    except smartwire.DataError as e:
        check("bad bytes raise DataError", "V" in str(e), str(e)[:60])
    except BaseException as e:  # noqa: BLE001
        check("bad bytes raise DataError", False, type(e).__name__)
    check("good bytes decode", conn._decode_char(Cur(), b"ab", 0) == "ab")

    cur = object.__new__(core.Cursor)
    cur.fetch_size = 0
    cur.fetch_size = 5000
    check("fetch_size 5000 kept", cur.fetch_size == 5000)
    for bad in ("1000", -1, True, 1.5, None):
        try:
            cur.fetch_size = bad
            check("fetch_size %r refused" % (bad,), False, "kept")
        except smartwire.ProgrammingError:
            check("fetch_size %r refused" % (bad,), cur.fetch_size == 5000)
        except BaseException as e:  # noqa: BLE001
            check("fetch_size %r refused" % (bad,), False, type(e).__name__)
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
