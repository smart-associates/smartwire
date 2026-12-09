"""Offline: malformed server frames raise a smartwire.Error (#739).

Before the fix, the result reader accepted malformed frames: a value
length past the row body or below 4, a row with too few or too many
values, an unknown message type, a duplicate 'Z' and an external-table
parser abort 'x' gave wrong rows or no error as a success, or a raw
struct.error. Now each case raises a smartwire.Error. Cases 1-6 close the
connection, because the read position is unknown. Case 7 keeps it open.

Runs the REAL Cursor.execute and the result reader over a socketpair with
the real _ExactFile. No appliance is necessary.
Run: python3 test/hostile_frames_739_test.py
"""
import os
import socket
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
from smartwire import core  # noqa: E402
import smartwire  # noqa: E402
import nextset_154_test as base  # noqa: E402

VARCHAR = base.VARCHAR


def fr(code, body):
    return code + b"\0" * 4 + struct.pack("!i", len(body)) + body


def rowdesc(names):
    b = struct.pack("!h", len(names))
    for n in names:
        b += n + b"\0" + struct.pack("!ihic", VARCHAR, -1, -1, b"\0")
    return fr(b"T", b)


def val(v):
    return struct.pack("!i", len(v) + 4) + v


Z = b"Z" + b"\0" * 8
P = fr(b"P", b"\0")
ONE = rowdesc([b"A"])
TWO = rowdesc([b"A", b"B"])


def tag(t):
    return fr(b"C", t + b"\0")


def run(answers, sqls=("select 1",)):
    """Run each SQL text; the fake server sends the next answer after each
    query. Returns the list of outcomes and the connection."""
    ours, theirs = socket.socketpair()
    ours.settimeout(3)
    queue = list(answers)
    theirs.sendall(b"\0" * 4)  # the length word of the login 'Z'
    f = core._ExactFile(ours.makefile(mode="rwb"))
    conn = base._connection(base.FakeNps())
    conn._usock, conn._sock, conn._read = ours, f, f.read

    def write(b):
        b = bytes(b)
        if b[:1] == b"P":
            theirs.sendall(queue.pop(0) if queue else b"")
    conn._write = write
    conn._flush = lambda: None
    cur = conn.cursor()
    out = []
    for sql in sqls:
        try:
            cur.execute(sql)
            out.append(("ok", cur.fetchall() if cur.description else None))
        except smartwire.Error as e:
            out.append((type(e), str(e)))
        except Exception as e:  # a raw error is a failure of this test
            out.append(("RAW", "%s: %s" % (type(e).__name__, e)))
    theirs.close()
    return out, conn


def expect_closed(name, answer, words):
    out, conn = run([answer])
    kind, text = out[0]
    assert kind is core.ConnectionClosedError, (name, out)
    assert issubclass(kind, smartwire.Error)
    assert words in text, (name, text)
    assert conn._sock is None, (name, "the connection must be closed")
    print("ok   %s: %s" % (name, text))


def test_value_length_past_body():
    expect_closed("1 value length past the body",
                  P + ONE + fr(b"D", b"\x80" + struct.pack("!i", 1004) + b"abc")
                  + tag(b"SELECT") + Z, "value length 1004")


def test_value_length_zero():
    expect_closed("2 value length 0",
                  P + TWO + fr(b"D", b"\xc0" + struct.pack("!i", 0) + val(b"xy"))
                  + tag(b"SELECT") + Z, "value length 0")


def test_row_short_a_value():
    expect_closed("3 row with too few values",
                  P + TWO + fr(b"D", b"\xc0" + val(b"ab")) + tag(b"SELECT") + Z,
                  "ends before column 2")


def test_row_extra_value():
    expect_closed("4 row with too many values",
                  P + ONE + fr(b"D", b"\xc0" + val(b"ab") + val(b"cd"))
                  + tag(b"SELECT") + Z, "after its last column")


def test_unknown_type():
    expect_closed("5 unknown message type",
                  P + ONE + fr(b"Q", b"ZZZZZZZZZ") + fr(b"D", b"\x80" + val(b"ab"))
                  + tag(b"SELECT") + Z, "unknown message type")


def test_duplicate_z():
    good1 = P + ONE + fr(b"D", b"\x80" + val(b"r1")) + tag(b"SELECT") + Z
    good2 = P + ONE + fr(b"D", b"\x80" + val(b"r2")) + tag(b"SELECT") + Z
    out, conn = run([good1 + Z, good2],
                    sqls=("select 1", "select 2", "select 3"))
    assert out[0] == ("ok", (["r1"],)), out
    assert out[1][0] is core.ConnectionClosedError, out
    assert "after ReadyForQuery" in out[1][1], out
    # Never the answer of another query: the connection stays closed.
    assert out[2][0] is core.ConnectionClosedError, out
    assert conn._sock is None
    print("ok   6 duplicate Z: %s" % out[1][1])


def test_parser_abort():
    good = P + ONE + fr(b"D", b"\x80" + val(b"r2")) + tag(b"SELECT") + Z
    out, conn = run([b"x" + b"\0" * 8 + tag(b"INSERT 0 5") + Z, good],
                    sqls=("insert 1", "select 2"))
    assert out[0][0] is core.OperationalError, out
    assert "parser abort" in out[0][1], out
    # The stream is at 'Z': the next query works.
    assert out[1] == ("ok", (["r2"],)), out
    print("ok   7 parser abort: %s" % out[0][1])


def test_good_answers_pass():
    """The idle check must not fire on a clean stream."""
    a = P + TWO + fr(b"D", b"\xc0" + val(b"ab") + val(b"")) \
        + fr(b"D", b"\x80" + val(b"cd")) + tag(b"SELECT") + Z
    out, conn = run([a, a], sqls=("select 1", "select 2"))
    assert out == [("ok", (["ab", ""], ["cd", None]))] * 2, out
    assert conn._sock is not None
    print("ok   good answers stay a success")


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
    print("all #739 checks passed")
