"""Live: #842 executemany of a large INSERT batch loads through an
external table: same data as the per-set path, all-or-nothing, and the
DataError names every bad set. Prints the timings.

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480),
SW842_ROWS (default 1000; a list like 1000,10000 per host).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import sys
import time
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []
T = "T842_BULK"


def check(label, what, ok, detail=""):
    print("%s %s %-46s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def _conn(host, **kw):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        timeout=120, **kw)
    c.autocommit = True
    return c


def rows(n):
    out = []
    for k in range(n):
        out.append((k, None if k % 7 == 0 else "v|%d\\x\n\r'N" % k,
                    datetime.date(2024, 1, 1) + datetime.timedelta(days=k % 400),
                    datetime.datetime(2024, 2, 3, 4, 5, 6, k % 1000000),
                    Decimal("%d.25" % (k % 1000)), k / 3.0, k % 2 == 0,
                    ("", " a", "a ", "   ", "abcde")[k % 5]))
    out[1] = (1, "\\N", None, None, None, None, None, "\\N")
    out[2] = (2, "NULL", None, None, None, None, None, "NULL")
    # Empty, leading, trailing and spaces-only text in VARCHAR and CHAR
    # (review): the bulk path must store what the per-set path stores.
    out[3] = (3, "", None, None, None, None, None, "")
    out[4] = (4, "  lead and trail  ", None, None, None, None, None, " x ")
    out[5] = (5, "    ", None, None, None, None, None, "     ")
    return out


def table(cur):
    cur.execute("SELECT count(*) FROM _v_table WHERE tablename='%s'" % T)
    if cur.fetchone()[0]:
        cur.execute("DROP TABLE " + T)
    cur.execute("CREATE TABLE %s (i int, v varchar(40), d date, ts timestamp,"
                " n numeric(10,2), f double precision, b boolean, c char(5))"
                " DISTRIBUTE ON RANDOM" % T)


def content(cur):
    cur.execute("SELECT * FROM %s ORDER BY i" % T)
    return [tuple(r) for r in cur.fetchall()]


def run(label, host, n):
    sql = "INSERT INTO %s VALUES (?,?,?,?,?,?,?,?)" % T
    data = rows(n)
    conn = _conn(host)
    cur = conn.cursor()
    table(cur)
    try:
        t0 = time.time()
        cur.executemany(sql, data)
        bulk_s = time.time() - t0
        check(label, "bulk rowcount %d" % n, cur.rowcount == n, cur.rowcount)
        got_bulk = content(cur)
        cur.execute("TRUNCATE TABLE " + T)
        off = _conn(host, executemany_bulk_rows=0)
        oc = off.cursor()
        t0 = time.time()
        oc.executemany(sql, data)
        set_s = time.time() - t0
        got_sets = content(cur)
        check(label, "bulk data == per-set data", got_bulk == got_sets,
              "%d rows" % len(got_bulk))
        print("     %s %d rows: bulk %.2f s, per-set %.2f s"
              % (label, n, bulk_s, set_s))
        off.close()
        cur.execute("TRUNCATE TABLE " + T)
        bad = list(data)
        # Values of the right Python type that the server refuses: a
        # NUMERIC(10,2) overflow and a text longer than VARCHAR(40).
        bad[6] = (6, "x", None, None, Decimal("123456789.25"), None, None, None)
        bad[n - 1] = (n - 1, "y" * 41, None, None, None, None, None, None)
        try:
            cur.executemany(sql, bad)
            check(label, "bad rows raise", False, "no error")
        except smartwire.DataError as e:
            check(label, "bad rows raise DataError naming sets 7 and %d" % n,
                  getattr(e, "executemany_failed_sets", None) == [7, n]
                  and "rolled back" in str(e), str(e)[:160])
        cur.execute("SELECT count(*) FROM " + T)
        check(label, "all-or-nothing: 0 rows after the failure",
              cur.fetchone()[0] == 0)
        cur.execute("SELECT 42")
        check(label, "connection in step", cur.fetchone()[0] == 42)
        uni = list(data[:50])
        uni[3] = (3, "café", None, None, None, None, None, None)
        cur.executemany(sql, uni)
        cur.execute("SELECT v FROM %s WHERE i = 3" % T)
        check(label, "non-ASCII text keeps the per-set path",
              cur.fetchone()[0] == "café")
    finally:
        cur.execute("DROP TABLE " + T)
        conn.close()


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS",
                                               "").split(",") if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    sizes = os.environ.get("SW842_ROWS", "1000").split(",")
    for i, host in enumerate(hosts):
        run("host%d" % (i + 1), host, int(sizes[min(i, len(sizes) - 1)]))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
