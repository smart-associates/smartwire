"""Live: no cancel request after the complete answer (issue #1025).

Each check runs in a transaction (autocommit=False) on table I1025_T:

1. Ctrl-C (KeyboardInterrupt) while the driver reads the last rows of a
   complete answer: no cancel goes out, and the INSERT before it commits.
2. query_timeout fires while the caller holds a stream whose answer is
   complete: no cancel, commit() works.
3. cancel() on such a stream: no cancel goes out, commit() works.
4. A cancel that reaches the idle transaction (forced, as the race of a
   cancel and the 'Z'): commit() reads the late 'E' and raises
   TransactionRolledBackError; the row is not committed; the connection
   stays usable.
5. SMARTWIRE_TEST_CANCEL=1 only (never on NPS 7.2): query_timeout on a
   running SELECT raises QueryTimeoutError; rollback() and SELECT 1 work.
6. SMARTWIRE_TEST_CANCEL=1 only: the hard cap (shortened to 3 s) sends
   the held cancel of a running stream that the application stopped
   reading.
7. SMARTWIRE_TEST_CANCEL=1 only: the cap on a complete answer that the
   application does not read: QueryTimeoutError, the row is not
   committed, the connection stays usable.

SMARTWIRE_TEST_NO_CANCEL=1 (use it on NPS 7.2): the test blocks every
cancel request before it leaves the client, runs checks 1 to 3 only, and
still counts the cancel attempts.

Small queries only (NPS 7.2 restarts when a client closes mid-query).
The table is dropped at the end.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480), SMARTWIRE_TEST_CANCEL.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

TABLE = "I1025_T"
SLOW = ("select count(*) from _v_relation_column a cross join "
        "_v_relation_column b cross join _v_relation_column c")
# S2 check 6: a stream of many rows that runs until a cancel.
STREAM = ("select a.name from _v_relation_column a cross join "
          "_v_relation_column b cross join _v_relation_column c")
FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def connect(host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    c.autocommit = False
    return c


def count_cancels(c):
    """Count the cancel requests that the connection sends."""
    sent = []
    orig = c._send_cancel

    def spy(ticket):
        sent.append(time.monotonic())
        if NO_CANCEL:
            # NPS 7.2: no cancel may reach the server (issue #1045).
            raise OSError("the test blocks every cancel request")
        return orig(ticket)
    c._send_cancel = spy
    return sent


def committed(host, value):
    c = connect(host)
    try:
        cur = c.cursor()
        cur.execute("SELECT count(*) FROM %s WHERE n = %d" % (TABLE, value))
        return cur.fetchone()[0]
    finally:
        c.rollback()
        c.close()


def run(host):
    label = "[%s]" % ("host%d" % (HOSTS.index(host) + 1))
    c = connect(host)
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE %s IF EXISTS" % TABLE)
    except smartwire.Error:
        pass
    cur.execute("CREATE TABLE %s (n INTEGER)" % TABLE)
    cur.execute("INSERT INTO %s SELECT 1 UNION ALL SELECT 2 UNION ALL "
                "SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5" % TABLE)
    c.commit()
    sent = count_cancels(c)

    # 1. Ctrl-C on the last row of a complete answer.
    cur.execute("INSERT INTO %s VALUES (101)" % TABLE)
    # NPS sends the rows as DBOS tuples; text rows go through
    # handle_DATA_ROW. The interrupt comes after the 5th (last) row, when
    # the server has sent the whole answer.
    state = {"n": 0}

    def interrupting(orig):
        def wrapped(*args):
            result = orig(*args)    # the whole row is read
            state["n"] += 1
            if state["n"] == 5:
                raise KeyboardInterrupt()
            return result
        return wrapped
    c.handle_DATA_ROW = interrupting(c.handle_DATA_ROW)
    c.Res_read_dbos_tuple = interrupting(c.Res_read_dbos_tuple)
    try:
        cur.execute("SELECT n FROM %s WHERE n <= 5 ORDER BY n" % TABLE)
        got = "no interrupt"
    except KeyboardInterrupt:
        got = "KeyboardInterrupt"
    del c.handle_DATA_ROW
    del c.Res_read_dbos_tuple
    check(label, "1 Ctrl-C at the end raises KeyboardInterrupt",
          got == "KeyboardInterrupt", got)
    check(label, "1 no cancel was sent", sent == [], len(sent))
    try:
        c.commit()
        check(label, "1 commit() after Ctrl-C works", True)
    except smartwire.Error as exc:
        check(label, "1 commit() after Ctrl-C works", False, repr(exc))
    check(label, "1 the INSERT before Ctrl-C is committed",
          committed(host, 101) == 1)

    # 2. query_timeout on a held, complete stream.
    cur.execute("INSERT INTO %s VALUES (102)" % TABLE)
    cur.fetch_size = 2
    cur.query_timeout = 1
    cur.execute("SELECT n FROM %s WHERE n <= 5 ORDER BY n" % TABLE)
    first = cur.fetchone()
    time.sleep(2.0)
    rest = cur.fetchall()
    cur.query_timeout = None
    cur.fetch_size = 0
    check(label, "2 the held stream reads all rows",
          [first[0]] + [r[0] for r in rest] == [1, 2, 3, 4, 5])
    check(label, "2 no cancel was sent", sent == [], len(sent))
    try:
        c.commit()
        check(label, "2 commit() works", committed(host, 102) == 1)
    except smartwire.Error as exc:
        check(label, "2 commit() works", False, repr(exc))

    # 3. cancel() on a held, complete stream.
    cur.execute("INSERT INTO %s VALUES (103)" % TABLE)
    cur.fetch_size = 2
    cur.execute("SELECT n FROM %s WHERE n <= 5 ORDER BY n" % TABLE)
    cur.fetchone()
    c.cancel()
    rest = cur.fetchall()
    cur.fetch_size = 0
    time.sleep(0.5)
    check(label, "3 cancel() on a complete stream sends nothing",
          sent == [] and len(rest) == 4, (len(sent), len(rest)))
    try:
        c.commit()
        check(label, "3 commit() works", committed(host, 103) == 1)
    except smartwire.Error as exc:
        check(label, "3 commit() works", False, repr(exc))

    if NO_CANCEL:
        cur.execute("DROP TABLE %s" % TABLE)
        c.commit()
        c.close()
        return

    # 4. A cancel that crosses the 'Z' reaches the idle transaction.
    cur.execute("INSERT INTO %s VALUES (104)" % TABLE)
    c._send_cancel(c._cancel_ticket())
    time.sleep(0.5)
    try:
        c.commit()
        check(label, "4 commit() after a late cancel raises", False,
              "no error")
    except smartwire.TransactionRolledBackError as exc:
        check(label, "4 commit() after a late cancel raises", True,
              type(exc).__name__)
    except smartwire.Error as exc:
        check(label, "4 commit() after a late cancel raises", False,
              repr(exc))
    check(label, "4 the row is not committed", committed(host, 104) == 0)
    try:
        cur.execute("SELECT 1")
        check(label, "4 the connection stays usable",
              [list(r) for r in cur.fetchall()] == [[1]])
        c.rollback()
    except smartwire.Error as exc:
        check(label, "4 the connection stays usable", False, repr(exc))

    # 5. A real timeout of a running statement (11.2 only).
    if os.environ.get("SMARTWIRE_TEST_CANCEL") == "1":
        del sent[:]
        cur.query_timeout = 1
        t0 = time.monotonic()
        try:
            cur.execute(SLOW)
            check(label, "5 query_timeout cancels a running SELECT", False,
                  "no error")
        except smartwire.QueryTimeoutError:
            check(label, "5 query_timeout cancels a running SELECT",
                  len(sent) == 1, "%.1f s" % (time.monotonic() - t0))
        cur.query_timeout = None
        c.rollback()
        cur.execute("SELECT 1")
        check(label, "5 SELECT 1 works after the timeout",
              [list(r) for r in cur.fetchall()] == [[1]])
        c.rollback()

        # 6. The hard cap (S2), shortened to 3 s: the application stops
        # fetching a running stream. No read happens, so only the timer
        # of the held cancel can send it.
        c.LATE_CANCEL_HARD_CAP = 3.0
        del sent[:]
        cur.fetch_size = 10
        cur.query_timeout = 1
        t0 = time.monotonic()
        cur.execute(STREAM)
        cur.fetchone()
        time.sleep(2.5)
        held = len(sent)
        time.sleep(2.5)
        check(label, "6 the paused stream holds the cancel, then the cap "
              "sends it", held == 0 and len(sent) == 1,
              "%d then %d, at %.1f s" % (held, len(sent), (
                  sent[0] - t0) if sent else -1))
        try:
            while cur.fetchmany(1000):
                pass
            check(label, "6 the stream ends with QueryTimeoutError", False,
                  "no error")
        except smartwire.QueryTimeoutError:
            check(label, "6 the stream ends with QueryTimeoutError", True)
        cur.query_timeout = None
        c.rollback()
        cur.execute("SELECT 1")
        check(label, "6 SELECT 1 works after the cap cancel",
              [list(r) for r in cur.fetchall()] == [[1]])
        c.rollback()

        # 7. The cap on a complete answer that the application does not
        # read: the cancel reaches the idle transaction, and the driver
        # reports the late error (no silent success).
        del sent[:]
        cur.execute("INSERT INTO %s VALUES (107)" % TABLE)
        cur.fetch_size = 2
        cur.query_timeout = 1
        cur.execute("SELECT n FROM %s WHERE n <= 5 ORDER BY n" % TABLE)
        cur.fetchone()
        time.sleep(5.0)
        try:
            cur.fetchall()
            check(label, "7 the cap cancel on a complete answer is "
                  "reported", False, "no error")
        except smartwire.QueryTimeoutError as exc:
            check(label, "7 the cap cancel on a complete answer is "
                  "reported", len(sent) == 1 and "rollback()" in str(exc),
                  len(sent))
        cur.query_timeout = None
        cur.fetch_size = 0
        c.rollback()
        check(label, "7 the row is not committed", committed(host, 107) == 0)
        cur.execute("SELECT 1")
        check(label, "7 SELECT 1 works after the late error",
              [list(r) for r in cur.fetchall()] == [[1]])
        c.rollback()
        c.LATE_CANCEL_HARD_CAP = 30.0

    cur.execute("DROP TABLE %s" % TABLE)
    c.commit()
    c.close()


NO_CANCEL = os.environ.get("SMARTWIRE_TEST_NO_CANCEL") == "1"
HOSTS = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
         if h]

if __name__ == "__main__":
    if not HOSTS:
        print("SMARTWIRE_TEST_HOSTS is not set")
        sys.exit(2)
    for h in HOSTS:
        try:
            run(h)
        except Exception as exc:
            check("[host%d]" % (HOSTS.index(h) + 1), "run", False, repr(exc))
    print("late_cancel_1025_live: %s" % ("FAIL %r" % FAILS if FAILS
                                          else "all passed"))
    sys.exit(1 if FAILS else 0)
