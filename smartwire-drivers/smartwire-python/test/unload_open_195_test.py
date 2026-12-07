"""Offline: issue #195. A failed open of the unload file sent no status.

The server names the client-side unload file with a 'u' message and waits
for the client's int32 status before it streams the data ('U'). When the
open failed, the driver only logged a WARNING: it sent nothing, so the
server waited, and a later 'U' used an unset file handle.

Every reference port (Go, JDBC, C, .NET) answers 'u' with status 0 only;
none sends a failure status. A refused path (#37) already acks 0, sends
the data to nowhere and raises after 'Z'. A failed open now does the same,
and the error names the file and the OS error.

Runs the REAL Cursor.execute and the result reader against a scripted
server: it sends 'U' only after the client's 4-byte status, as the real
server does, so a missing status shows as "reads past the server answer"
(a hang on a real server).
Run: python3 test/unload_open_195_test.py
"""
import logging
import os
import struct
import sys
import tempfile
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

INT4 = 23


class FakeNps:
    def __init__(self, unload_path):
        self.unload_path = unload_path
        self.sent = []
        self.acks = []
        self.waiting_ack = False
        self.out = bytearray(4)  # length word of the login ReadyForQuery

    def _frame(self, code, body=None):
        self.out += code + b"\x00\x00\x00\x00"
        if body is not None:
            self.out += struct.pack("!i", len(body)) + body

    def _z(self):
        self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"

    def write(self, buf):
        buf = bytes(buf)
        if buf == core.TERMINATE_MSG:
            return
        if self.waiting_ack:
            assert len(buf) == 4, "status is not an int32: %r" % buf
            self.acks.append(struct.unpack("!i", buf)[0])
            self.waiting_ack = False
            self._send_data()
            return
        assert buf[:1] == b"P", buf
        sql = buf[5:].rstrip(b"\x00").decode()
        self.sent.append(sql)
        if sql.upper().startswith("CREATE EXTERNAL TABLE"):
            if self.unload_path is None:
                # A broken server: 'U' without 'u'.
                self._send_data()
                return
            name = self.unload_path.encode()
            self.out += (b"u\x00\x00\x00\x00" + b"\x00" * 26
                         + struct.pack("!i", len(name)) + name)
            self.waiting_ack = True
            return
        self._select(sql)

    def _send_data(self):
        # 'U': pad, two data blocks, DONE; then the tag and 'Z'.
        self.out += b"U\x00\x00\x00\x00" + b"\x00\x00\x00\x00"
        for block in (b"1|a\n", b"2|b\n"):
            self.out += struct.pack("!ii", core.EXTAB_SOCK_DATA,
                                    len(block)) + block
        self.out += struct.pack("!i", core.EXTAB_SOCK_DONE)
        self._frame(b"C", b"INSERT 0 2\x00")
        self._z()

    def _select(self, sql):
        # SELECT <n>: one INT4 column, one row.
        value = sql.split()[1].encode()
        self._frame(b"P", b"\x00")
        self._frame(b"T", struct.pack("!h", 1) + b"N\x00"
                    + struct.pack("!ihic", INT4, 4, -1, b"\x00"))
        self._frame(b"D", b"\x80" + struct.pack("!i", len(value) + 4) + value)
        self._frame(b"C", b"SELECT\x00")
        self._z()

    def flush(self):
        pass

    def read(self, n):
        assert len(self.out) >= n, (
            "driver reads past the server answer (a real server waits for "
            "the unload status: a hang)")
        data = bytes(self.out[:n])
        del self.out[:n]
        return data


def _connection(server):
    conn = object.__new__(core.Connection)
    conn._read = server.read
    conn._write = server.write
    conn._flush = server.flush
    conn._usock = mock.MagicMock()
    conn._sock = mock.MagicMock()
    conn.log = logging.getLogger("unload-open-195-test")
    conn.log.setLevel(logging.CRITICAL)
    conn.error = None
    conn._extab_load_error = None
    conn._client_encoding = "utf8"
    conn._commands_with_count = (b"INSERT", b"DELETE", b"UPDATE")
    conn._caches = {}
    conn.commandNumber = 0
    conn.status = core.CONN_EXECUTING
    conn.pg_types = {INT4: (core.FC_BINARY, core.int_in)}
    conn._cursor = core.Cursor(conn)
    conn.in_transaction = False
    conn.autocommit = True
    return conn


UNLOAD_SQL = ("CREATE EXTERNAL TABLE 'x' USING (REMOTESOURCE 'odbc') "
              "AS SELECT 1")


def _select(conn, n):
    cur = conn.cursor()
    cur.execute("SELECT %d" % n)
    return [list(r) for r in cur.fetchall()]


def test_unload_to_missing_directory_raises_and_stays_in_step():
    base = tempfile.mkdtemp()
    target = os.path.join(base, "no-such-dir", "unload.dat")
    srv = FakeNps(target)
    c = _connection(srv)
    cur = c.cursor()
    try:
        cur.execute(UNLOAD_SQL)
    except core.ProgrammingError as exc:
        text = str(exc)
        assert target in text, "the error does not name the file: " + text
        assert "No such file or directory" in text, \
            "the error does not give the OS error: " + text
    else:
        raise AssertionError("a failed unload open did not raise")
    assert srv.acks == [0], "status sent to the server: %r" % srv.acks
    assert not os.path.exists(os.path.dirname(target))
    assert _select(c, 42) == [[42]], "the connection is out of step"
    assert _select(c, 43) == [[43]], "the connection is out of step"
    os.rmdir(base)
    print("ok   unload to a missing directory: status 0 sent, no hang, "
          "error names the file and the OS error, next query in step")


def test_data_without_a_file_is_read_and_refused():
    srv = FakeNps(None)
    c = _connection(srv)
    try:
        c.cursor().execute(UNLOAD_SQL)
    except core.ProgrammingError as exc:
        assert "without naming a file" in str(exc), exc
    else:
        raise AssertionError("'U' without 'u' did not raise")
    assert _select(c, 44) == [[44]], "the connection is out of step"
    print("ok   'U' without 'u': data read and dropped, error, in step")


def test_unload_open_success_unchanged():
    base = tempfile.mkdtemp()
    target = os.path.join(base, "unload.dat")
    srv = FakeNps(target)
    c = _connection(srv)
    c.cursor().execute(UNLOAD_SQL)
    assert srv.acks == [0], srv.acks
    with open(target, "rb") as f:
        assert f.read() == b"1|a\n2|b\n"
    assert _select(c, 42) == [[42]]
    os.remove(target)
    os.rmdir(base)
    print("ok   unload to a writable path: file written, unchanged")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d unload tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d unload tests passed" % len(tests))
