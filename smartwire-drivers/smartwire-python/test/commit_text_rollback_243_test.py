"""Offline: COMMIT as SQL text answered with ROLLBACK (issue #243).

commit() checks the tag of its answer: the tag ROLLBACK raises
TransactionRolledBackError. COMMIT sent as SQL text did not get that
check. When the server rolled the transaction back and the driver did not
know it (for example a server-side abort), cursor.execute("COMMIT")
returned in silence: the application believed that the data was
committed.

The rule (also for multi-statement text): when the text holds a COMMIT
statement (COMMIT, COMMIT WORK, END) and the answer has more ROLLBACK tags
than the text has ROLLBACK statements, a COMMIT was answered with
ROLLBACK, and TransactionRolledBackError (sqlstate 40000) is raised after
the text ran. A lost connection during a text COMMIT raises
CommitOutcomeUnknownError (#242).

Run: python3 test/commit_text_rollback_243_test.py
"""
import os
import re
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, HERE)
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402
import transactions_146_test as t146  # noqa: E402


def _server_aborts_commit(srv):
    """The server rolled the transaction back on its side: it answers the
    next COMMIT (or END) with the tag ROLLBACK."""
    real = srv._run

    def run(stmt):
        words = re.sub(r"^(\s|/\*.*?\*/)*", "", stmt, flags=re.S
                       ).lower().split()
        if words and words[0] in ("commit", "end") and srv.in_tx:
            srv._end()
            srv._tag("ROLLBACK")
            return True
        if words and words[0] == "end":
            return real("commit")
        return real(stmt)
    srv._run = run


def _expect_rolled_back(cur, text, what):
    try:
        cur.execute(text)
    except core.CommitOutcomeUnknownError as exc:
        raise AssertionError("%s: the outcome is known: %s" % (what, exc))
    except core.TransactionRolledBackError as exc:
        assert exc.sqlstate == "40000", exc.sqlstate
        assert "rolled back, not committed" in str(exc), exc
        return
    raise AssertionError("%s: %r answered with ROLLBACK returned in "
                         "silence" % (what, text))


def test_text_commit_answered_rollback_raises():
    for text in ("COMMIT", "commit work", "END", "/* c */ COMMIT;",
                 b"COMMIT"):
        srv = t146.FakeNps()
        _server_aborts_commit(srv)
        c = t146._connection(srv, autocommit=False)
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (1)")
        assert not c._tx_failed  # the driver does not know of the abort
        _expect_rolled_back(cur, text, repr(text))
        assert not c.in_transaction and not c._tx_failed
        assert srv.committed == [], srv.committed
        # The connection stays usable: the next statement opens a new
        # transaction.
        cur.execute("INSERT INTO t VALUES (2)")
        assert t146._sql(srv)[-2:] == ["begin", "insert into t values (2)"]
    print("ok   COMMIT, COMMIT WORK, END, bytes as SQL text answered "
          "ROLLBACK: TransactionRolledBackError (40000)")


def test_text_commit_autocommit_true_with_begin():
    srv = t146.FakeNps()
    _server_aborts_commit(srv)
    c = t146._connection(srv, autocommit=True)
    cur = c.cursor()
    cur.execute("BEGIN")
    cur.execute("INSERT INTO t VALUES (1)")
    _expect_rolled_back(cur, "COMMIT", "autocommit=True after BEGIN")
    assert not c.in_transaction
    print("ok   autocommit=True, BEGIN ... COMMIT answered ROLLBACK: raises")


def test_multi_statement_text_commit_answered_rollback_raises():
    for text in ("INSERT INTO t VALUES (2); COMMIT",
                 "BEGIN; INSERT INTO t VALUES (2); COMMIT; SELECT 1",
                 "ROLLBACK; BEGIN; INSERT INTO t VALUES (2); COMMIT"):
        srv = t146.FakeNps()
        _server_aborts_commit(srv)
        c = t146._connection(srv, autocommit=False)
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (1)")
        _expect_rolled_back(cur, text, text)
        assert not c.in_transaction
    print("ok   multi-statement text with a COMMIT answered ROLLBACK: raises")


def test_guards_no_false_alarm():
    """Guard: a COMMIT answered COMMIT, a ROLLBACK statement and a COMMIT
    inside a literal never raise."""
    srv = t146.FakeNps()
    c = t146._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.execute("COMMIT")
    cur.execute("INSERT INTO t VALUES (2)")
    cur.execute("ROLLBACK")
    cur.execute("BEGIN; INSERT INTO t VALUES (3); ROLLBACK; BEGIN; "
                "INSERT INTO t VALUES (4); COMMIT")
    assert srv.committed == [1, 4], srv.committed
    # A ROLLBACK statement after an aborted COMMIT is counted: the
    # COMMIT's tag ROLLBACK is one more than the text's ROLLBACK count.
    srv2 = t146.FakeNps()
    c2 = t146._connection(srv2, autocommit=True)
    c2.cursor().execute("ROLLBACK")      # no transaction: tag ROLLBACK
    # Keywords in literals, quoted names and comments are not statements.
    assert core._tx_end_statements(
        "SELECT 'x; commit'; /* ; end */ SELECT \"a;rollback\"") == (0, 0)
    assert core._tx_end_statements(
        "rollback; begin; commit work; END;") == (2, 1)
    assert core._tx_end_statements(b"COMMIT") == (1, 0)
    # An unterminated literal: only the first keyword counts.
    assert core._tx_end_statements("commit; select 'x") == (1, 0)
    print("ok   COMMIT answered COMMIT, ROLLBACK text, literal: no raise")


def test_unsplittable_text_never_invents_a_rollback():
    """Review SHOULD1: NPS accepts nested comments, which the driver's
    splitter refuses. Live, 'COMMIT; /* a /* b */ */ ROLLBACK' commits and
    then rolls back nothing, but the fallback counted only the first
    keyword and raised 40000. The fallback must only ever miss a case."""
    text = "COMMIT; /* a /* b */ */ ROLLBACK"
    commits, rollbacks = core._tx_end_statements(text)
    assert rollbacks >= 1, (commits, rollbacks)
    srv = t146.FakeNps()
    real = srv._run

    def run(stmt):
        if stmt.startswith("/* a"):
            # The server sees ROLLBACK after the nested comment.
            return real("rollback")
        return real(stmt)
    srv._run = run
    c = t146._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    cur.execute(text)   # COMMIT tag, then ROLLBACK tag: no error
    assert srv.committed == [1], srv.committed
    print("ok   nested comment: the fallback does not invent a 40000")


def _fail_at_z(srv, make):
    """The next read of the 'Z' type byte raises make(): the COMMIT tag
    has arrived, its ReadyForQuery has not."""
    def on_read(s, n):
        if n == 1 and s.out[:1] == b"Z" and s.sent and \
                "commit" in s.sent[-1].lower():
            s.on_read = None
            raise make()
    srv.on_read = on_read


def test_single_text_commit_tag_then_failure_returns():
    """Review SHOULD2: a single COMMIT statement whose COMMIT tag arrived
    is committed. A timeout (drained) or a lost link after the tag must
    not raise, as commit() does."""
    import socket
    for what, make, alive in (
            ("timeout, drained", lambda: socket.timeout("timed out"), True),
            ("link lost", core.ConnectionClosedError, False)):
        srv = t146.FakeNps()
        c = t146._connection(srv, autocommit=False)
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (1)")
        _fail_at_z(srv, make)
        cur.execute("COMMIT")   # must return
        assert srv.committed == [1], (what, srv.committed)
        assert not c.in_transaction, what
        assert (c._sock is not None) == alive, what
    print("ok   single text COMMIT: COMMIT tag, then a timeout or a lost "
          "link: returns")


def test_multi_text_commit_tag_then_failure_still_raises():
    """Guard: multi-statement text keeps its raise; later statements
    may not have run."""
    import socket
    srv = t146.FakeNps()
    c = t146._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    _fail_at_z(srv, lambda: socket.timeout("timed out"))
    try:
        cur.execute("INSERT INTO t VALUES (2); COMMIT")
    except core.OperationalError as exc:
        # #446: the timeout reaches the caller as OperationalError.
        assert isinstance(exc.__cause__, socket.timeout), exc.__cause__
    else:
        raise AssertionError("multi-statement text returned")
    print("ok   multi-statement text: the failure after the tag raises")


def _interrupt_commit_with_cancel(srv):
    """COMMIT is answered with the cancel error; a socket timeout comes
    at the first read, so the driver drains, then sends its own
    ROLLBACK."""
    import socket
    real = srv._run

    def run(stmt):
        if stmt.lower() == "commit":
            srv._error("Query was cancelled.")
            return False
        return real(stmt)
    srv._run = run
    armed = {"on": False}
    real_write = srv.write

    def write(buf):
        real_write(buf)
        if srv.sent[-1].lower() == "commit":
            armed["on"] = True
    srv.write = write

    def on_read(s, n):
        if armed["on"] and n == 1:
            armed["on"] = False
            raise socket.timeout("timed out")
    srv.on_read = on_read


def test_driver_rollback_after_interrupt_is_named():
    """Review NOTE2: after a drained timeout the driver itself sends
    ROLLBACK. The error must say so, not that the server answered COMMIT
    with ROLLBACK."""
    for name in ("commit()", "text COMMIT"):
        srv = t146.FakeNps()
        c = t146._connection(srv, autocommit=False)
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (1)")
        _interrupt_commit_with_cancel(srv)
        c._write = srv.write
        try:
            if name == "commit()":
                c.commit()
            else:
                cur.execute("COMMIT")
        except core.TransactionRolledBackError as exc:
            text = str(exc)
            assert "answered with ROLLBACK" not in text, (name, text)
            assert "driver rolled the transaction back" in text, (name, text)
        else:
            raise AssertionError("%s returned" % name)
        assert t146._sql(srv)[-2:] == ["commit", "rollback"], srv.sent
        assert srv.committed == [] and not c.in_transaction
    print("ok   the driver's own ROLLBACK after an interrupt is named as such")


def test_text_commit_lost_link_is_outcome_unknown():
    srv = t146.FakeNps()
    c = t146._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    real_write = c._write

    def write_then_dead(buf):
        real_write(buf)
        srv.out = bytearray()

        def on_read(s, n):
            raise core.ConnectionClosedError()
        srv.on_read = on_read
    c._write = write_then_dead
    try:
        cur.execute("COMMIT")
    except core.TransactionRolledBackError as exc:
        raise AssertionError("lost link reported as a rollback: %s" % exc)
    except core.CommitOutcomeUnknownError as exc:
        assert exc.sqlstate == "08007"
    else:
        raise AssertionError("text COMMIT on a lost link returned")
    assert c._sock is None
    print("ok   text COMMIT with a lost link: CommitOutcomeUnknownError")


if __name__ == "__main__":
    # The multi-statement cases give the #154 auto-commit warning.
    warnings.simplefilter("ignore", UserWarning)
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
        print("%d of %d text COMMIT tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d text COMMIT tests passed" % len(tests))
