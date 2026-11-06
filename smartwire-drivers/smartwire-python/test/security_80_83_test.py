"""Offline regression tests for #80 (placeholder scanner) and #83 (load
block size). Runs the REAL Connection.Prepare and Connection.xferTable.
Run: python3 test/security_80_83_test.py   (or pytest)
"""
import logging
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

PAYLOAD = "' OR 1=1 --"


def _prepare(query, *args):
    conn = object.__new__(core.Connection)
    return core.Connection.Prepare(conn, None, query, tuple(args))


def test_apostrophe_in_line_comment():
    q = "DELETE FROM t -- don't\nWHERE status <> 'pending?' AND owner = ?"
    assert _prepare(q, PAYLOAD) == q[:-1] + "''' OR 1=1 --'"
    print("ok   apostrophe in -- comment")


def test_apostrophe_in_block_comment():
    q = "DELETE /* it's */ FROM t WHERE a = '?' AND b = ?"
    assert _prepare(q, PAYLOAD) == q[:-1] + "''' OR 1=1 --'"
    print("ok   apostrophe in /* */ comment")


def test_quoted_identifier_with_apostrophe():
    q = "DELETE FROM t WHERE \"o'brien\" = 1 AND c = '?' AND d = ?"
    assert _prepare(q, PAYLOAD) == q[:-1] + "''' OR 1=1 --'"
    q2 = 'UPDATE t SET "a""?" = 1 WHERE d = ?'
    assert _prepare(q2, 5) == q2[:-1] + " 5"
    print("ok   \"o'brien\" identifier, \"\" escape")


def test_placeholder_in_comment_not_bound():
    q = "UPDATE t SET v = 1 -- what?\nWHERE a = ?"
    assert _prepare(q, "x\nOR 1=1") == "UPDATE t SET v = 1 -- what?\nWHERE a = 'x\nOR 1=1'"
    print("ok   ? in -- comment is not bound")


def test_escaped_quote_in_literal():
    q = "UPDATE t SET v = 'it''s ?' WHERE a = ?"
    assert _prepare(q, 1) == "UPDATE t SET v = 'it''s ?' WHERE a =  1"
    print("ok   '' escape inside a literal")


def test_unterminated_fails():
    for q in ("SELECT 'abc WHERE a = ?", 'SELECT "abc WHERE a = ?',
              "SELECT /* abc WHERE a = ?", "SELECT /* /* */ ? */ WHERE a = ?"):
        try:
            _prepare(q, 1)
        except core.ProgrammingError:
            continue
        raise AssertionError("render of %r must fail" % q)
    print("ok   unterminated literal/identifier/comment refused")


def test_ordinary_sql_unchanged():
    assert _prepare("UPDATE t SET a = a - ? WHERE b = ?", 1, "x") == \
        "UPDATE t SET a = a -  1 WHERE b = 'x'"
    assert _prepare("SELECT 1") == "SELECT 1"
    print("ok   ordinary SQL unchanged")


def _xfer(block):
    fd, path = tempfile.mkstemp()
    os.write(fd, b"x" * 100)
    os.close(fd)
    stream = bytearray(b"\0\0\0\0" + path.encode() + b"\0" + core.i_pack(1) +
                       core.i_pack(1) + core.i_pack(block))

    def read(n):
        out = bytes(stream[:n])
        del stream[:n]
        return out

    written = bytearray()
    conn = core.Connection.__new__(core.Connection)
    conn._usock = None
    conn._read, conn._write = read, written.extend
    conn._flush = lambda: None
    conn._client_encoding = "utf8"
    conn._extab_load_error = None
    conn._extab_refused = None
    conn._local_data_dir = None
    conn.log = logging.getLogger("sec-83")
    try:
        conn.xferTable()
    finally:
        os.unlink(path)
    return conn, bytes(written[4:])


def test_block_size_bounds():
    for block in (0, -1, (16 << 20) + 1, 0x7fffffff):
        conn, frame = _xfer(block)
        assert frame[:4] == core.i_pack(core.EXTAB_SOCK_ERROR), (block, frame)
        assert core.i_pack(core.EXTAB_SOCK_DATA) not in frame[:4]
        assert conn._extab_refused and "block size" in conn._extab_refused
    conn, frame = _xfer(16 << 20)
    assert frame[:4] == core.i_pack(core.EXTAB_SOCK_DATA), frame[:8]
    conn, frame = _xfer(64)
    assert frame[:4] == core.i_pack(core.EXTAB_SOCK_DATA)
    print("ok   block sizes 0, -1, 16 MiB+1, 2^31-1 refused; 64, 16 MiB load")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
    print("security_80_83_test: %d passed" % len(tests))
