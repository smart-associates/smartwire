"""Offline: the outcome of a COMMIT whose answer was lost (issue #242).

Before the fix, commit() raised TransactionRolledBackError ("COMMIT failed,
the transaction is rolled back", sqlstate 40000) for every exception. When
the connection is lost during the COMMIT round trip, nobody knows whether
the server committed: the answer was lost with the connection. A caller
that trusts "rolled back" runs the transaction again and loads the data
twice. Now commit() raises CommitOutcomeUnknownError (an OperationalError,
sqlstate 08007). TransactionRolledBackError stays where the driver knows
the outcome: an error answer from the server, a failed transaction, or the
tag ROLLBACK.

A fake NPS server on a real socket pair closes the socket after it reads
the COMMIT. No appliance is necessary, and no live socket is closed under
a running query (#188). Run: python3 test/commit_outcome_242_test.py
"""
import logging
import os
import socket
import struct
import sys
import threading
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, HERE)
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402
import transactions_146_test as t146  # noqa: E402

Z = b"Z\x00\x00\x00\x00\x00\x00\x00\x00"


def _frame(code, body):
    return code + b"\x00\x00\x00\x00" + struct.pack("!i", len(body)) + body


def _tag(text):
    return _frame(b"C", text.encode() + b"\x00")


def _error(text):
    return _frame(b"E", ("ERROR:  " + text + "\n\x00").encode())


class SocketNps:
    """A scripted NPS server on a real socket pair. on_commit(sock) answers
    the COMMIT; it can close the socket instead."""

    def __init__(self, on_commit):
        self.ours, self.theirs = socket.socketpair()
        self.on_commit = on_commit
        self.sent = []
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def _read_query(self, f):
        code = f.read(1)
        if not code:
            return None
        assert code == b"P", code
        f.read(4)  # the command number
        buf = bytearray()
        while True:
            b = f.read(1)
            if not b or b == b"\x00":
                break
            buf += b
        return buf.decode().strip().lower()

    def _serve(self):
        f = self.theirs.makefile("rb")
        try:
            # The length word of the login's ReadyForQuery: the driver reads
            # it at the start of the first statement.
            self.theirs.sendall(b"\x00\x00\x00\x00")
            while True:
                sql = self._read_query(f)
                if sql is None:
                    return
                self.sent.append(sql)
                if sql == "commit":
                    if not self.on_commit(self.theirs):
                        return
                    continue
                head = sql.split()[0].upper()
                answer = "INSERT 0 1" if head == "INSERT" else head
                self.theirs.sendall(_tag(answer) + Z)
        except (OSError, ValueError):
            # OSError: the peer closed the socket. ValueError: the file
            # closed in stop(). Both end the fake server quietly.
            pass

    def stop(self):
        """Stop the fake server and join its thread (#397). Each test calls
        this before it returns. A thread still blocked on a read at interpreter
        exit writes to a closing stderr, and CI fails at random."""
        try:
            # SHUT_RDWR wakes a read that blocks in the server thread: it ends with EOF.
            self.ours.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass  # the peer already closed the socket
        self.ours.close()
        self.theirs.close()
        self.thread.join(5)
        assert not self.thread.is_alive(), "the fake NPS thread did not stop"

    def connection(self):
        c = t146._connection(t146.FakeNps(), autocommit=False)
        c.log = logging.getLogger("commit-outcome-242-test")
        c.log.setLevel(logging.CRITICAL)
        f = core._ExactFile(self.ours.makefile(mode="rwb"))
        c._usock, c._sock = self.ours, f
        c._read, c._write, c._flush = f.read, f.write, f.flush
        self.thread.start()
        return c


def _close_after_commit(sock):
    sock.shutdown(socket.SHUT_RDWR)
    sock.close()
    return False


def _expect_unknown(fn, what):
    try:
        fn()
    except core.TransactionRolledBackError as exc:
        raise AssertionError("%s: the outcome is unknown, but the driver "
                             "reports a rollback: %s" % (what, exc))
    except core.CommitOutcomeUnknownError as exc:
        assert isinstance(exc, core.OperationalError), type(exc)
        assert exc.sqlstate == "08007", exc.sqlstate
        assert "unknown" in str(exc), exc
        assert "rolled back" not in str(exc), exc
        return exc
    raise AssertionError("%s: commit() returned" % what)


def test_socket_closed_after_commit_is_outcome_unknown():
    """The issue's case: the server closes the socket after it reads the
    COMMIT. The driver sends no ROLLBACK on the dead socket."""
    srv = SocketNps(_close_after_commit)
    try:
        c = srv.connection()
        c.cursor().execute("INSERT INTO t VALUES (1)")
        assert c.in_transaction
        exc = _expect_unknown(c.commit, "socket closed after COMMIT")
        assert isinstance(exc.__cause__, (core.ConnectionClosedError, OSError)), \
            repr(exc.__cause__)
        srv.thread.join(5)
        assert srv.sent == ["begin", "insert into t values (1)", "commit"], \
            srv.sent
        assert c._sock is None, "the dead connection stayed open"
        assert not c.in_transaction and not c._tx_failed
    finally:
        srv.stop()
    print("ok   socket closed after COMMIT: CommitOutcomeUnknownError "
          "(08007), no ROLLBACK sent")


def test_io_errors_during_commit_are_outcome_unknown():
    """A connection reset, a broken pipe and a socket timeout inside the
    answer all lose the answer: the outcome is unknown."""
    cases = (
        ("reset at the first read", 1,
         lambda: ConnectionResetError(104, "Connection reset by peer")),
        ("EOF at the first read", 1, core.ConnectionClosedError),
        ("timeout inside the 'C' message", 4,
         lambda: socket.timeout("timed out")),
    )
    for what, nbytes, make in cases:
        srv = t146.FakeNps()
        c = t146._connection(srv, autocommit=False)
        c.cursor().execute("INSERT INTO t VALUES (1)")
        state = {"armed": False}
        real_write = c._write

        def write(buf, state=state, srv=srv):
            real_write(buf)
            if srv.sent and srv.sent[-1].lower() == "commit":
                state["armed"] = True
        c._write = write

        def on_read(s, n, state=state, nbytes=nbytes, make=make):
            if state["armed"] and n == nbytes:
                state["armed"] = False
                s.on_read = None
                raise make()
        srv.on_read = on_read
        _expect_unknown(c.commit, what)
        assert t146._sql(srv)[-1] == "commit", srv.sent
        assert c._sock is None, what + ": the connection stayed open"
        assert not c.in_transaction and not c._tx_failed
    print("ok   reset, EOF and timeout inside the COMMIT answer: "
          "CommitOutcomeUnknownError")


def test_broken_pipe_at_commit_send_is_outcome_unknown():
    """A write error of the COMMIT: part of it may have reached the
    server, so the outcome is unknown too."""
    srv = t146.FakeNps()
    c = t146._connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")

    def broken(buf):
        raise BrokenPipeError(32, "Broken pipe")
    c._write = broken
    _expect_unknown(c.commit, "broken pipe at the COMMIT send")
    assert c._sock is None
    print("ok   broken pipe at the COMMIT send: CommitOutcomeUnknownError")


def test_commit_tag_then_lost_link_is_a_commit():
    """The answer's COMMIT tag arrived before the link was lost: the
    server committed. commit() must not report a rollback or an unknown
    outcome for a known commit."""
    def commit_then_close(sock):
        sock.sendall(_tag("COMMIT"))
        sock.shutdown(socket.SHUT_RDWR)
        sock.close()
        return False
    srv = SocketNps(commit_then_close)
    try:
        c = srv.connection()
        c.cursor().execute("INSERT INTO t VALUES (1)")
        c.commit()
        assert not c.in_transaction
        assert c._sock is None, "the dead connection stayed open"
    finally:
        srv.stop()
    print("ok   COMMIT tag, then the link is lost: commit() returns")


def test_server_error_answer_stays_rolled_back():
    """Guard: an error answer from the server is a known outcome. The
    driver ends the transaction with ROLLBACK and raises
    TransactionRolledBackError (40000), not the unknown outcome."""
    def commit_error(sock):
        sock.sendall(_error("serialization failure") + Z)
        return True
    srv = SocketNps(commit_error)
    try:
        c = srv.connection()
        c.cursor().execute("INSERT INTO t VALUES (1)")
        try:
            c.commit()
        except core.CommitOutcomeUnknownError as exc:
            raise AssertionError("a server error answer is a known outcome: "
                                 "%s" % exc)
        except core.TransactionRolledBackError as exc:
            assert exc.sqlstate == "40000"
            assert "rolled back" in str(exc), exc
        else:
            raise AssertionError("commit() returned after an error answer")
        assert srv.sent[-2:] == ["commit", "rollback"], srv.sent
        assert c._sock is not None and not c.in_transaction
    finally:
        srv.stop()
    print("ok   COMMIT answered with an error: ROLLBACK, "
          "TransactionRolledBackError (40000)")


def test_rollback_tag_then_lost_link_stays_rolled_back():
    """Guard: the tag ROLLBACK arrived before the link was lost: the
    outcome is known."""
    def rollback_then_close(sock):
        sock.sendall(_tag("ROLLBACK"))
        sock.shutdown(socket.SHUT_RDWR)
        sock.close()
        return False
    srv = SocketNps(rollback_then_close)
    try:
        c = srv.connection()
        c.cursor().execute("INSERT INTO t VALUES (1)")
        try:
            c.commit()
        except core.CommitOutcomeUnknownError as exc:
            raise AssertionError("the ROLLBACK tag is a known outcome: %s"
                                 % exc)
        except core.TransactionRolledBackError:
            pass
        else:
            raise AssertionError("commit() returned after the tag ROLLBACK")
    finally:
        srv.stop()
    print("ok   tag ROLLBACK, then the link is lost: "
          "TransactionRolledBackError")


def test_fake_server_thread_stops_before_exit():
    """Guard for #397: a fake server thread must stop before the test
    returns. A thread that is still blocked on a read at interpreter exit
    writes to a stderr that is already closing, and CI crashes at random.
    The test fails if stop() is removed or does not join the thread."""
    srv = SocketNps(lambda sock: True)
    try:
        c = srv.connection()
        c.cursor().execute("INSERT INTO t VALUES (1)")
    finally:
        srv.stop()
    assert not srv.thread.is_alive(), "the fake NPS thread is still running"
    print("ok   fake NPS thread stops before the test returns")


def test_exported():
    import smartwire
    assert smartwire.CommitOutcomeUnknownError is \
        core.CommitOutcomeUnknownError
    assert issubclass(core.CommitOutcomeUnknownError, core.OperationalError)
    assert not issubclass(core.CommitOutcomeUnknownError,
                          core.TransactionRolledBackError)
    c = t146._connection(t146.FakeNps())
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")  # the DB-API extension warning
        assert c.CommitOutcomeUnknownError is core.CommitOutcomeUnknownError
    print("ok   CommitOutcomeUnknownError is exported")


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
        print("%d of %d commit outcome tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d commit outcome tests passed" % len(tests))
