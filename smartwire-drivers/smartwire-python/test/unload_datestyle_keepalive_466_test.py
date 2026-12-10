"""Offline: #466 unload file, #488 SET DATESTYLE, #450 tcp_keepalive.

1. #466: an unload replaces an existing file, and a relative file name
   resolves against local_data_dir (a fake server sends a 'u' frame).
2. #488: SET DATESTYLE is refused before the send; other SQL passes.
3. #450: tcp_keepalive accepts true/false/1/0/yes/no/on/off and refuses
   anything else; 'no' turns keepalive off.
Run: python3 test/unload_datestyle_keepalive_466_test.py
"""
import os
import socket
import sys
import tempfile
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402
from local_data_dir_test import READY, _conn, _run, _u_frame  # noqa: E402


def test_relative_unload_inside_root_and_overwrite():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        target = os.path.join(root, "rel.txt")
        with open(target, "wb") as f:
            f.write(b"old rows that must go\n" * 5)
        for _ in range(2):
            conn, _, _ = _conn(_u_frame("rel.txt", b"1|a\n") + READY, root)
            conn._unload_overwrite = True  # #656: replace only on request
            exc = _run(conn)
            assert exc is None, exc
        with open(target, "rb") as f:
            assert f.read() == b"1|a\n"
        assert not os.path.exists(os.path.join(os.getcwd(), "rel.txt"))
    print("ok   #466 relative unload name: inside local_data_dir, replaced")


def test_sets_datestyle():
    yes = ["SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'",
           "  /* c */ Set  DateStyle = ISO", "select 1; SET DATESTYLE TO SQL",
           "SET SESSION DATESTYLE TO 'SQL'", b"set datestyle to german"]
    no = ["select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1",
          "SET TIME ZONE 'UTC'", "select datestyle from t",
          'select 1 as "set datestyle"', "SHOW DATESTYLE"]
    for sql in yes:
        assert core._sets_datestyle(sql), sql
    for sql in no:
        assert not core._sets_datestyle(sql), sql
    print("ok   #488 SET DATESTYLE detection")


def test_cursor_refuses_before_send():
    c = mock.MagicMock()
    c._tx_failed = False
    cur = object.__new__(core.Cursor)
    cur._c = None
    cur.__dict__["_c"] = c
    cur._end_own_stream = lambda: None
    cur.clear = lambda: None
    try:
        core.Cursor.execute(cur, "SET DATESTYLE TO 'GERMAN'")
    except core.NotSupportedError as e:
        assert "DATESTYLE" in str(e)
    else:
        raise AssertionError("SET DATESTYLE was not refused")
    assert not c.execute.called, "the statement reached the connection"
    print("ok   #488 Cursor.execute refuses SET DATESTYLE, nothing sent")


def _connect_keepalive(value):
    sock = mock.MagicMock()
    sock.makefile.return_value = mock.MagicMock(
        read=mock.MagicMock(side_effect=OSError("fake server closed")))
    with mock.patch.object(core.socket, "socket", return_value=sock), \
            mock.patch.object(core, "_set_tcp_keepalive"):
        try:
            smartwire.connect(user="u", password="p", host="127.0.0.1",
                              port=5480, database="d", tcp_keepalive=value,
                              securityLevel=0)
        except core.ProgrammingError:
            raise
        except Exception:
            pass
    return [c for c in sock.setsockopt.call_args_list
            if c.args[:2] == (socket.SOL_SOCKET, socket.SO_KEEPALIVE)]


def test_keepalive_parsing():
    for value in ("no", "NO", "off", "false", "0", False):
        assert _connect_keepalive(value) == [], value
    for value in ("yes", "On", "TRUE", "1", True):
        assert _connect_keepalive(value), value
    for value in ("maybe", "2", "nein", 2, 1.5):
        try:
            _connect_keepalive(value)
        except core.ProgrammingError as e:
            assert "tcp_keepalive" in str(e), e
        else:
            raise AssertionError("tcp_keepalive=%r was accepted" % (value,))
    print("ok   #450 tcp_keepalive parsing")


if __name__ == "__main__":
    test_relative_unload_inside_root_and_overwrite()
    test_sets_datestyle()
    test_cursor_refuses_before_send()
    test_keepalive_parsing()
