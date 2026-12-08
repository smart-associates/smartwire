"""Offline: a COMMIT that NPS answers with the notice "COMMIT ignored"
(issue #282).

NPS 7.2 and 11.2 answer the COMMIT of a transaction that the server has
aborted with the tag COMMIT and the notice "transaction is aborted, COMMIT
ignored; now accepting queries", and roll back. The driver checked only
the tag, so a server-side abort that the driver did not see read as a
commit. Now commit() and COMMIT or COMMIT WORK as SQL text raise
TransactionRolledBackError (sqlstate 40000) with the notice text. The
notice counts only for the COMMIT statement that it belongs to.

Run: python3 test/commit_ignored_282_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, HERE)
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402
import transactions_146_test as t146  # noqa: E402

NOTICE = "transaction is aborted, COMMIT ignored; now accepting queries"


def _server_ignores_commit(srv, text=NOTICE):
    """The server aborted the transaction on its side: the next COMMIT
    gets the notice and the tag COMMIT, and nothing is committed."""
    real = srv._run

    def run(stmt):
        if stmt.lower().split()[0] == "commit" and srv.in_tx:
            srv._notice(text)
            srv._end()
            srv._tag("COMMIT")
            return True
        return real(stmt)
    srv._run = run


def _expect_40000(fn, what):
    try:
        fn()
    except core.TransactionRolledBackError as exc:
        assert exc.sqlstate == "40000", exc.sqlstate
        assert "rolled back, not committed" in str(exc), exc
        assert "COMMIT ignored" in str(exc) or "commit IGNORED" in str(exc), \
            exc
        return
    raise AssertionError("%s: an ignored COMMIT read as a commit" % what)


def test_commit_api_and_text():
    cases = (("commit()", lambda c, cur: c.commit()),
             ("COMMIT", lambda c, cur: cur.execute("COMMIT")),
             ("commit work", lambda c, cur: cur.execute("commit work")),
             ("INSERT; COMMIT; SELECT 1",
              lambda c, cur: cur.execute("INSERT INTO t VALUES (2); COMMIT; "
                                         "SELECT 1")),
             ("autocommit = True", lambda c, cur: setattr(c, "autocommit",
                                                          True)))
    for what, fn in cases:
        srv = t146.FakeNps()
        _server_ignores_commit(srv)
        c = t146._connection(srv, autocommit=False)
        cur = c.cursor()
        cur.execute("INSERT INTO t VALUES (1)")
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            _expect_40000(lambda: fn(c, cur), what)
        assert not c.in_transaction, what
        assert 1 not in srv.committed, (what, srv.committed)
    print("ok   commit(), COMMIT, COMMIT WORK, multi-statement text and "
          "autocommit=True: 'COMMIT ignored' raises 40000")


def test_notice_match_is_case_insensitive():
    srv = t146.FakeNps()
    _server_ignores_commit(srv, "transaction is aborted, commit IGNORED")
    c = t146._connection(srv, autocommit=False)
    c.cursor().execute("INSERT INTO t VALUES (1)")
    _expect_40000(c.commit, "upper/lower case")
    print("ok   the notice match is case-insensitive")


def test_notice_scoped_to_its_commit():
    """Guard: the notice of another statement does not fail a later,
    clean COMMIT, and a clean COMMIT never raises."""
    srv = t146.FakeNps()
    real = srv._run

    def run(stmt):
        if stmt.lower() == "select 5":
            srv._notice("a note that says COMMIT ignored by accident")
            srv._tag("SELECT")
            return True
        return real(stmt)
    srv._run = run
    c = t146._connection(srv, autocommit=False)
    cur = c.cursor()
    cur.execute("INSERT INTO t VALUES (1)")
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        cur.execute("SELECT 5; COMMIT")
    assert srv.committed == [1], srv.committed
    cur.execute("INSERT INTO t VALUES (2)")
    c.commit()
    assert srv.committed == [1, 2], srv.committed
    print("ok   the notice counts only for its own COMMIT statement")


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
        print("%d of %d COMMIT ignored tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d COMMIT ignored tests passed" % len(tests))
