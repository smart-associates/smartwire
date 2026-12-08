"""Live: a result streams from the socket (#408).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
SMARTWIRE_TEST_BIG=1 also reads a 1,000,000 row result twice, in a child
process each: once streamed, once with fetch_size 0 (the behaviour before
#408), and prints the peak RSS and the time to the first row. Use it only
on NPS 11 (a long result that stops early can restart NPS 7.2, #188).
The test makes only the table SW408_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import resource
import subprocess
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []
BIG_SQL = "SELECT a.id, b.id, 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' FROM SW408_T a, SW408_T b"


def check(label, what, ok, detail=""):
    print("%s %s %-44s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def connect(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)


def child(host, fetch_size):
    """Read the big result; print rows, peak RSS (KB) before and after, and
    the seconds to the first row."""
    c = connect(host)
    cur = c.cursor()
    cur.fetch_size = int(fetch_size)
    r0 = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    t0 = time.time()
    cur.execute(BIG_SQL)
    cur.fetchone()
    first = time.time() - t0
    n = 1
    while True:
        rows = cur.fetchmany(5000)
        if not rows:
            break
        n += len(rows)
    total = time.time() - t0
    r1 = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    c.close()
    print("%d %d %d %.2f %.2f" % (n, r0, r1, first, total))


def run(label, host, big):
    c = connect(host)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW408_T IF EXISTS")
        cur.execute("CREATE TABLE SW408_T (id INT)")
        cur.execute("INSERT INTO SW408_T SELECT 1")
        n = 1
        while n < (1000 if big else 50):
            cur.execute("INSERT INTO SW408_T SELECT id + %d FROM SW408_T "
                        "WHERE id + %d <= %d" % (n, n, 1000 if big else 50))
            n *= 2
        cur.execute("SELECT COUNT(*) FROM SW408_T")
        size = cur.fetchone()[0]
        check(label, "table rows", size == (1000 if big else 50), size)

        # Streamed read, small batch, in order.
        cur.fetch_size = 10
        cur.execute("SELECT id FROM SW408_T ORDER BY id")
        check(label, "description before the rows",
              cur.description[0][0].upper() == "ID", cur.description[0][0])
        open_after_execute = c._stream is not None
        check(label, "result open after execute()", open_after_execute)
        got = [r[0] for r in cur.fetchall()]
        check(label, "fetchall gives every row in order",
              got == list(range(1, size + 1)), len(got))

        # Second execute on another cursor with an open result.
        cur.execute("SELECT id FROM SW408_T ORDER BY id")
        first = cur.fetchone()[0]
        other = c.cursor()
        other.execute("SELECT COUNT(*) FROM SW408_T")
        check(label, "other cursor runs over an open result",
              other.fetchone()[0] == size)
        rest = [r[0] for r in cur.fetchall()]
        check(label, "open result keeps its rows",
              [first] + rest == list(range(1, size + 1)), len(rest) + 1)

        # Same cursor again with an open result.
        cur.execute("SELECT id FROM SW408_T ORDER BY id")
        cur.fetchone()
        cur.execute("SELECT 408")
        check(label, "same cursor execute over open result",
              [list(r) for r in cur.fetchall()] == [[408]])

        # A runtime error raises: at execute() when the server sends it
        # before the rows, else at the fetch that meets it.
        try:
            cur.execute("SELECT id, 1 / (id - %d) FROM SW408_T" % size)
            cur.fetchall()
            check(label, "error after rows raises", False, "no error")
        except smartwire.Error as exc:
            check(label, "error after rows raises", True,
                  type(exc).__name__)
        cur.execute("SELECT 1")
        check(label, "connection usable after the error",
              cur.fetchone()[0] == 1)

        # commit() with an open result (autocommit off).
        c.autocommit = False
        cur.execute("SELECT id FROM SW408_T ORDER BY id")
        cur.fetchone()
        c.commit()
        check(label, "commit() over an open result",
              len(cur.fetchall()) == size - 1)
        c.autocommit = True

        # close() with an open result: cancel + drain, no socket close
        # under the query.
        c2 = connect(host)
        k = c2.cursor()
        k.fetch_size = 10
        k.execute("SELECT id FROM SW408_T ORDER BY id")
        k.fetchone()
        c2.close()
        check(label, "close() with an open result", c2._sock is None)
    finally:
        try:
            cur = c.cursor()
            cur.execute("DROP TABLE SW408_T IF EXISTS")
        finally:
            c.close()


def big_run(label, host):
    out = {}
    for fs in ("1000", "0"):
        p = subprocess.run([sys.executable, __file__, "--child", host, fs],
                           capture_output=True, text=True, env=os.environ)
        if p.returncode != 0:
            check(label, "big read fetch_size=%s" % fs, False,
                  p.stderr.strip()[-300:])
            return
        n, r0, r1, first, total = p.stdout.split()
        out[fs] = (int(n), int(r0), int(r1), float(first), float(total))
        print("     %s fetch_size=%s rows=%s maxrss_kb %s -> %s first_row_s "
              "%s total_s %s" % (label, fs, n, r0, r1, first, total))
    s, b = out["1000"], out["0"]
    check(label, "1M rows streamed", s[0] == 1000000, s[0])
    check(label, "stream peak RSS < 1/4 of buffered",
          (s[2] - s[1]) * 4 < (b[2] - b[1]), "%d KB vs %d KB"
          % (s[2] - s[1], b[2] - b[1]))
    check(label, "first row within 5 s", s[3] < 5, "%.2f s" % s[3])


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--child":
        child(sys.argv[2], sys.argv[3])
        return 0
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    big = os.environ.get("SMARTWIRE_TEST_BIG") == "1"
    for i, host in enumerate(hosts):
        label = "host%d" % (i + 1)
        if big:
            # The big read needs the 1000-row table; run() drops it at the
            # end, so make it here and drop it after.
            c = connect(host)
            c.autocommit = True
            cur = c.cursor()
            cur.execute("DROP TABLE SW408_T IF EXISTS")
            cur.execute("CREATE TABLE SW408_T (id INT)")
            cur.execute("INSERT INTO SW408_T SELECT 1")
            n = 1
            while n < 1000:
                cur.execute("INSERT INTO SW408_T SELECT id + %d FROM SW408_T"
                            " WHERE id + %d <= 1000" % (n, n))
                n *= 2
            try:
                big_run(label, host)
            finally:
                cur.execute("DROP TABLE SW408_T IF EXISTS")
                c.close()
        run(label, host, big)
    print("FAILED: %r" % FAILS if FAILS else "all #408 live checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
