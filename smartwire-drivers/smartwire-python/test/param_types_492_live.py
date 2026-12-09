"""Live: timedelta, Interval and the PG* wrapper types bind (#492).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW492_I and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

td = datetime.timedelta
FAILS = []
# (value, the server text of the stored INTERVAL)
INTERVALS = [
    (td(days=-1, seconds=5), "-23:59:55"),
    (td(days=2, hours=3, microseconds=7), "2 days 03:00:00.000007"),
    (td(microseconds=-1), "-00:00:00.000001"),
    (td(0), "00:00:00"),
    (td(days=-400, hours=-1), "-400 days -01:00:00"),
    (smartwire.Interval(microseconds=1000000, days=2, months=-3),
     "-3 mons +2 days 00:00:01"),
    (smartwire.Interval(microseconds=-90000000000, days=0, months=14),
     "1 year 2 mons -1 day -01:00:00"),
]


def check(label, what, got, want):
    ok = got == want
    print("%s %s %-36s %r" % ("ok  " if ok else "FAIL", label, what, got))
    if not ok:
        FAILS.append((label, what))


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW492_I IF EXISTS")
        cur.execute("CREATE TABLE SW492_I (id INT, iv INTERVAL)")
        for i, (v, want) in enumerate(INTERVALS):
            cur.execute("INSERT INTO SW492_I VALUES (?, ?)", (i, v))
            cur.execute("SELECT iv::VARCHAR(60), iv = ? FROM SW492_I "
                        "WHERE id = ?", (v, i))
            text, same = cur.fetchone()
            check(label, "%r" % (v,), (text, same), (want, True))
            cur.execute("SELECT ?::VARCHAR(60)", (v,))
            check(label, "no FROM %r" % (v,), cur.fetchone()[0], want)
        for v, want in [(smartwire.PGJson({"a": "O'Brien"}),
                         '{"a": "O\'Brien"}'),
                        (smartwire.PGJsonb([1, 2]), "[1, 2]"),
                        (smartwire.PGEnum("it's"), "it's"),
                        (smartwire.PGTsvector("a b"), "a b")]:
            cur.execute("SELECT ?::VARCHAR(60)", (v,))
            check(label, type(v).__name__, cur.fetchone()[0], want)
    finally:
        cur.execute("DROP TABLE SW492_I IF EXISTS")
        c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set: no live run")
        return 2
    for i, h in enumerate(hosts):
        run("host%d" % (i + 1), h)
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
