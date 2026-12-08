"""Live: table results are typed as the text path gives (issue #342).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW342_P and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import sys
from decimal import Decimal

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []
WANT = (Decimal("1.50"), datetime.date(2024, 1, 2), datetime.time(10, 11, 12),
        datetime.datetime(2024, 1, 2, 10, 11, 12), "ab  ", "ab  ", "ab")


def check(label, what, ok, detail=""):
    print("%s %s %s%s" % ("ok  " if ok else "FAIL", label, what,
                          "" if ok else "  [%r]" % (detail,)))
    if not ok:
        FAILS.append((label, what))


def connect(host, **kw):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40, **kw)


def run(label, host):
    c = connect(host)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW342_P IF EXISTS")
        cur.execute("CREATE TABLE SW342_P (n NUMERIC(5,2), d DATE, t TIME, "
                    "ts TIMESTAMP, nc NCHAR(4), c CHAR(4), nv NVARCHAR(4))")
        cur.execute("INSERT INTO SW342_P VALUES (1.5, '2024-01-02', "
                    "'10:11:12', '2024-01-02 10:11:12', 'ab', 'ab', 'ab')")
        cur.execute("SELECT * FROM SW342_P")
        table = tuple(cur.fetchall()[0])
        check(label, "table row typed", table == WANT, table)
        check(label, "description has 7 items",
              all(len(d) == 7 for d in cur.description), cur.description)
        cur.execute("SELECT 1.5::NUMERIC(5,2), '2024-01-02'::DATE, "
                    "'10:11:12'::TIME, '2024-01-02 10:11:12'::TIMESTAMP, "
                    "'ab'::NCHAR(4), 'ab'::CHAR(4), 'ab'::NVARCHAR(4)")
        text = tuple(cur.fetchall()[0])
        check(label, "no-table row equals table row", text == table, text)
        check(label, "types equal on both paths",
              [type(v) for v in text] == [type(v) for v in table])
        c2 = connect(host, text_values=True)
        cur2 = c2.cursor()
        cur2.execute("SELECT n, d, ts FROM SW342_P")
        old = tuple(cur2.fetchall()[0])
        c2.close()
        check(label, "text_values=True gives the old str",
              old == ("1.50", "2024-01-02", "2024-01-02 10:11:12.000000"),
              old)
        cur.execute("INSERT INTO SW342_P (d) VALUES ('0044-03-15 BC')")
        try:
            cur.execute("SELECT d FROM SW342_P WHERE d < '0001-01-01'")
            got = cur.fetchall()
            check(label, "BC DATE from a table raises DataError", False, got)
        except smartwire.DataError:
            check(label, "BC DATE from a table raises DataError", True)
        cur.execute("SELECT 1")
    finally:
        cur.execute("DROP TABLE SW342_P IF EXISTS")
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
