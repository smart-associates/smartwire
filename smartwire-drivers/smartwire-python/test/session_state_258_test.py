"""Offline: smartwire.session_state() and Connection.session_id (#258).

After a lost connection a caller asks whether the old server session still
runs. The helper opens a NEW connection, reads the one _V_SESSION row by
session id and answers running, gone or unknown. "gone" must never come
from a failed read: a missing row counts only when the new connection can
read its own row. A fake connect() stands in for the server. Run: python3 test/session_state_258_test.py
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import handshake_server_test as hs  # noqa: E402
import smartwire  # noqa: E402

OWN = 777


class FakeCursor:
    def __init__(self, conn):
        self.conn = conn
        self.row = None

    def execute(self, sql):
        self.conn.sql.append(sql)
        if self.conn.fail:
            raise smartwire.OperationalError("view read failed")
        m = re.search(r"where pid = (\d+)$", sql)
        pid = int(m.group(1))
        if sql.startswith("select count"):
            self.row = (1 if pid in self.conn.visible else 0,)
        else:
            self.row = self.conn.visible.get(pid)

    def fetchone(self):
        return self.row


class FakeConn:
    def __init__(self, visible, fail=False, own=OWN):
        self.visible, self.fail, self.session_id = visible, fail, own
        self.sql, self.closed, self.autocommit = [], False, False

    def cursor(self):
        return FakeCursor(self)

    def close(self):
        self.closed = True


def run(conn=None, error=None, session_id=123):
    made = []

    def fake_connect(**opts):
        made.append(opts)
        if error:
            raise error
        return conn
    real = smartwire.connect
    smartwire.connect = fake_connect
    try:
        return smartwire.session_state(session_id, user="u", host="h"), made
    finally:
        smartwire.connect = real


def test_running():
    conn = FakeConn({123: ("active", "insert into t select 1"), OWN: ("a", "b")})
    res, made = run(conn)
    assert res.state == "running" and res.status == "active", res
    assert res.command == "insert into t select 1", res
    assert made == [{"user": "u", "host": "h"}], made
    assert conn.closed and conn.autocommit
    assert conn.sql == ["select status, command from _v_session where pid = 123"], conn.sql
    print("ok   a session with a row reads running")


def test_gone():
    conn = FakeConn({OWN: ("active", "x")})
    res, _ = run(conn)
    assert res.state == "gone", res
    assert conn.closed
    print("ok   no row and a readable own row reads gone")


def test_unreadable_view_is_unknown_not_gone():
    """The guard: with no own row the view is unreadable. 'gone' here would
    tell a caller that a running statement ended."""
    conn = FakeConn({})
    res, _ = run(conn)
    assert res.state == "unknown" and "own" in res.reason, res
    assert conn.closed
    print("ok   an unreadable view reads unknown, not gone")


def test_failed_query_is_unknown():
    conn = FakeConn({}, fail=True)
    res, _ = run(conn)
    assert res.state == "unknown" and "view read failed" in res.reason, res
    assert conn.closed
    print("ok   a failed read reads unknown")


def test_connect_failure_is_unknown():
    res, _ = run(error=smartwire.OperationalError("refused"))
    assert res.state == "unknown" and "refused" in res.reason, res
    print("ok   a failed connect reads unknown")


def test_no_session_id_at_login_is_unknown():
    res, _ = run(FakeConn({}, own=None))
    assert res.state == "unknown", res
    print("ok   a login with no session id reads unknown")


def test_bad_session_id_raises():
    for bad in ("123", None, True, 1.5):
        try:
            smartwire.session_state(bad, user="u")
        except smartwire.ProgrammingError:
            continue
        raise AssertionError("no error for %r" % (bad,))
    print("ok   a non-integer session id is refused before any connect")


def test_session_id_is_the_backend_pid():
    """The handshake stores (pid, key) from the 'K' frame; session_id gives
    the pid and never the cancel key."""
    c = hs.core.Connection.__new__(hs.core.Connection)
    assert c.session_id is None
    c._backend_key_data = (4242, 99)
    assert c.session_id == 4242
    print("ok   session_id is the backend pid")


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
