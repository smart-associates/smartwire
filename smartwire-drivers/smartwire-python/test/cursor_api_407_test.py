"""Offline: PEP 249 cursor and connection behaviour (#407).

Before the fix: arraysize reset to 1 at each execute(); fetchmany(-1)
raised a bare ValueError; a closed cursor still returned its rows; and
connection.cursor() on a closed connection returned a cursor.
Runs the real Cursor and Connection code. No appliance is necessary.
Run: python3 test/cursor_api_407_test.py
"""
import os
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402


def _cursor(rows):
    cur = core.Cursor(mock.MagicMock())
    cur.ps = {"row_desc": [{"name": b"ID", "type_oid": 23}]}
    cur._cached_rows.extend(rows)
    return cur


def test_arraysize_survives_clear():
    # execute() and executemany() call clear() first.
    cur = _cursor([[1], [2], [3], [4]])
    cur.arraysize = 3
    cur.clear()
    assert cur.arraysize == 3, cur.arraysize
    cur._cached_rows.extend([[1], [2], [3], [4]])
    assert len(cur.fetchmany()) == 3
    assert core.Cursor(mock.MagicMock()).arraysize == 1


def test_fetchmany_negative():
    cur = _cursor([[1]])
    for size in (-1, -5):
        try:
            cur.fetchmany(size)
        except core.ProgrammingError:
            pass
        else:
            raise AssertionError("no error for %d" % size)
    assert list(cur._cached_rows) == [[1]]  # nothing consumed
    assert cur.fetchmany(0) == ()


def test_closed_cursor():
    cur = _cursor([[1], [2]])
    cur.close()
    for fn in (cur.fetchall, cur.fetchone, cur.fetchmany, cur.nextset):
        try:
            fn()
        except core.InterfaceError as exc:
            assert "closed" in str(exc), str(exc)
        else:
            raise AssertionError("%s gave rows on a closed cursor" % fn)
    # A closed cursor with no result gives the same error.
    fresh = core.Cursor(mock.MagicMock())
    fresh.close()
    try:
        fresh.fetchall()
    except core.InterfaceError:
        pass
    else:
        raise AssertionError("no error")


def test_cursor_on_closed_connection():
    conn = object.__new__(core.Connection)
    conn._sock = None
    try:
        conn.cursor()
    except core.InterfaceError:
        pass
    else:
        raise AssertionError("cursor() on a closed connection")
    conn._sock = mock.MagicMock()
    assert isinstance(conn.cursor(), core.Cursor)
    conn._sock = None  # Connection.__del__ calls close()


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
