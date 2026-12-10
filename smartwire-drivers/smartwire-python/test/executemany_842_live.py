"""Live: executemany() pipelines an autocommit DML batch (#842).

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480),
SMARTWIRE_LIVE_DATABASE (default SWTEST), SMARTWIRE_LIVE_USER,
SMARTWIRE_LIVE_PASSWORD, SMARTWIRE_842_ROWS (default 1000). The test
makes only the table T842_E and drops it. It prints the batch time.
Checks: all rows committed with the right values; a server failure at
set k (k inside the second window) names k and rolls back all sets;
the connection works after the failure.
Run: python3 test/executemany_842_live.py
Exit codes: 0 = all passed; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.environ.get("SMARTWIRE_842_SRC",
                                  os.path.join(HERE, "..", "driver-src")))
import smartwire  # noqa: E402

T = "T842_E"
FAILED = []


def _connect(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SWTEST"),
        user=os.environ["SMARTWIRE_LIVE_USER"],
        password=os.environ["SMARTWIRE_LIVE_PASSWORD"], logLevel=40)


def check(label, what, ok, detail=""):
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", label, what,
                            "" if ok else "  [%s]" % (detail,)))
    if not ok:
        FAILED.append((label, what))


def run(host, label):
    n = int(os.environ.get("SMARTWIRE_842_ROWS", "1000"))
    conn = _connect(host)
    obs = _connect(host)
    cur, oc = conn.cursor(), obs.cursor()
    cur.execute("DROP TABLE %s IF EXISTS" % T)
    cur.execute("CREATE TABLE %s (id INT, s VARCHAR(5))" % T)
    try:
        rows = [(i, "r%d" % (i % 1000)) for i in range(n)]
        t0 = time.time()
        cur.executemany("INSERT INTO %s VALUES (?, ?)" % T, rows)
        dt = time.time() - t0
        print("time   %-6s %d rows: %.2f s" % (label, n, dt))
        oc.execute("SELECT COUNT(*), SUM(id), COUNT(DISTINCT s) FROM %s" % T)
        got = oc.fetchall()[0]
        check(label, "batch committed, rowcount %d, values right" % n,
              got[0] == n and got[1] == n * (n - 1) // 2
              and got[2] == min(n, 1000) and cur.rowcount == n,
              (got, cur.rowcount))
        check(label, "autocommit still on, no open transaction",
              conn.autocommit and not conn.in_transaction)
        # A failure at set k inside the second window: the sets after k
        # were sent ahead and must not run.
        k = min(200, max(2, n // 2))
        bad = [(-i - 1, "ok") for i in range(k + 100)]
        bad[k - 1] = (-k, "toolong")
        exc = None
        try:
            cur.executemany("INSERT INTO %s VALUES (?, ?)" % T, bad)
        except smartwire.core.Error as e:
            exc = e
        oc.execute("SELECT COUNT(*) FROM %s WHERE id < 0" % T)
        neg = oc.fetchall()[0][0]
        check(label, "failure at set %d names it, rolls back all" % k,
              exc is not None
              and "parameter set %d failed" % k in str(exc)
              and "none is committed" in str(exc)
              and neg == 0 and cur.rowcount == 0,
              (str(exc)[:200], neg, cur.rowcount))
        check(label, "no transaction open after the failure",
              conn.autocommit and not conn.in_transaction)
        cur.execute("INSERT INTO %s VALUES (-9, 'ok')" % T)
        oc.execute("SELECT COUNT(*) FROM %s WHERE id = -9" % T)
        check(label, "connection works after the failure",
              oc.fetchall()[0][0] == 1)
    finally:
        cur.execute("DROP TABLE %s IF EXISTS" % T)
        obs.close()
        conn.close()


if __name__ == "__main__":
    hosts = [h for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_LIVE_HOSTS is not set")
        sys.exit(2)
    for i, h in enumerate(hosts):
        run(h, "host%d" % (i + 1))
    sys.exit(1 if FAILED else 0)
