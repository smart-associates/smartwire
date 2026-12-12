"""Live: the connection pool and streamed results (issue #977).

On each host, with table I977_T:

1. Reuse: two leases in a row get the same server session (session_id).
2. The return rolls back an open transaction: the INSERT is gone.
3. CREATE TEMP TABLE, SET and SELECT ... INTO TEMP close the session: the
   next lease gets a new session, and the temp table is not there.
4. An open result whose answer is complete: the return reads it with no
   cancel request, and the session is reused.
5. The health check (health_check_after=0) runs and the lease works.
6. Streaming: 2048 rows with fetch_size 100 arrive complete and in order.

No cancel can reach the server: the test blocks every cancel request
before it leaves the client and counts the attempts (NPS 7.2, #1045).
Small data only. The tables are dropped at the end.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

TABLE, TEMP = "I977_T", "I977_TMP"
FAILS = []
CANCELS = []


def _blocked_cancel(self, ticket):
    CANCELS.append(ticket[0])
    raise OSError("the test blocks every cancel request")


core.Connection._send_cancel = _blocked_cancel


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def kwargs(host):
    return dict(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])


def sid(conn):
    return conn.session_id


def run(host, label):
    pool = smartwire.create_pool(max_size=2, health_check_after=None,
                                 **kwargs(host))
    try:
        with pool.acquire() as conn:
            cur = conn.cursor()
            try:
                cur.execute("DROP TABLE %s IF EXISTS" % TABLE)
            except smartwire.Error:
                pass
            cur.execute("CREATE TABLE %s (n INTEGER)" % TABLE)
            cur.execute("INSERT INTO %s VALUES (1)" % TABLE)
            first = sid(conn)

        # 1. reuse
        with pool.acquire() as conn:
            check(label, "1 the next lease reuses the session",
                  sid(conn) == first, (first, sid(conn)))

        # 2. rollback at the return
        with pool.acquire() as conn:
            conn.autocommit = False
            conn.cursor().execute("INSERT INTO %s VALUES (2)" % TABLE)
        with pool.acquire() as conn:
            cur = conn.cursor()
            cur.execute("SELECT count(*) FROM %s WHERE n = 2" % TABLE)
            check(label, "2 the return rolled back the INSERT",
                  cur.fetchone()[0] == 0 and conn.autocommit is True)
            check(label, "2 the session is reused", sid(conn) == first)

        # 3. a changed session is closed
        for sql in ("CREATE TEMP TABLE %s (a INTEGER)" % TEMP,
                    "SET CLIENT_VERSION = 'Release 12.0.5.0'",
                    "SELECT 1 AS a INTO TEMP %s" % TEMP):
            with pool.acquire() as conn:
                before = sid(conn)
                conn.cursor().execute(sql)
            with pool.acquire() as conn:
                after = sid(conn)
                cur = conn.cursor()
                cur.execute("SELECT count(*) FROM _v_table WHERE "
                            "tablename = '%s'" % TEMP)
                visible = cur.fetchone()[0]
            check(label, "3 %s closes the session" % sql.split(" (")[0][:30],
                  after != before and visible == 0, (before, after, visible))

        # 4. an open, complete result at the return
        with pool.acquire() as conn:
            before = sid(conn)
            cur = conn.cursor()
            cur.fetch_size = 1
            cur.execute("SELECT n FROM %s UNION ALL SELECT 5 UNION ALL "
                        "SELECT 6" % TABLE)
            cur.fetchone()
        with pool.acquire() as conn:
            check(label, "4 an open complete result: no cancel, reused",
                  CANCELS == [] and sid(conn) == before,
                  (len(CANCELS), before, sid(conn)))

        # 6. streaming 2048 rows
        with pool.acquire() as conn:
            cur = conn.cursor()
            for _ in range(11):
                cur.execute("INSERT INTO %s SELECT n + (SELECT max(n) FROM "
                            "%s) FROM %s" % (TABLE, TABLE, TABLE))
            cur.fetch_size = 100
            cur.execute("SELECT n FROM %s ORDER BY n" % TABLE)
            got = [r[0] for r in cur]
            check(label, "6 2048 streamed rows arrive in order",
                  got == list(range(1, 2049)), len(got))
    finally:
        pool.close()

    # 5. the health check
    pool = smartwire.create_pool(max_size=1, health_check_after=0,
                                 **kwargs(host))
    try:
        with pool.acquire() as conn:
            first = sid(conn)
        with pool.acquire() as conn:
            cur = conn.cursor()
            cur.execute("SELECT 7")
            check(label, "5 the health check passes, the lease works",
                  cur.fetchone()[0] == 7 and sid(conn) == first)
            cur.execute("DROP TABLE %s" % TABLE)
    finally:
        pool.close()
    check(label, "no cancel request was attempted", CANCELS == [],
          len(CANCELS))


HOSTS = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
         if h]

if __name__ == "__main__":
    if not HOSTS:
        print("SMARTWIRE_TEST_HOSTS is not set")
        sys.exit(2)
    for i, h in enumerate(HOSTS):
        label = "[host%d]" % (i + 1)
        try:
            run(h, label)
        except Exception as exc:
            check(label, "run", False, repr(exc))
    print("pool_977_live: %s" % ("FAIL %r" % FAILS if FAILS
                                 else "all passed"))
    sys.exit(1 if FAILS else 0)
