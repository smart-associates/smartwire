"""Live: BC dates and years 1-99 (issue #340).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only tables named SW340_D and drops them.
Run: python3 test/date_binary_340_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import datetime
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

FAILS = []


def check(host, what, ok, detail=""):
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", host, what,
                            "" if ok else "  [%r]" % (detail,)))
    if not ok:
        FAILS.append((host, what))


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        # #342: tables give typed values; this test reads the text form.
        text_values=True)
    c.autocommit = True
    cur = c.cursor()
    try:
        for t in ("SW340_D",):
            cur.execute("DROP TABLE %s IF EXISTS" % t)
        cur.execute("CREATE TABLE SW340_D (k INT, d DATE, ts TIMESTAMP)")
        cur.execute("INSERT INTO SW340_D VALUES (1, '0044-03-15 BC', "
                    "'0044-03-15 10:00:00 BC')")
        cur.execute("INSERT INTO SW340_D VALUES (2, '0001-01-01 BC', "
                    "'0001-12-31 23:00:00 BC')")
        cur.execute("INSERT INTO SW340_D VALUES (3, '0001-01-01', "
                    "'0001-01-01 00:00:00')")
        cur.execute("INSERT INTO SW340_D VALUES (4, '0099-12-31', "
                    "'0099-01-01 01:02:03.5')")
        cur.execute("SELECT d, ts, to_char(d, 'YYYY-MM-DD BC') FROM SW340_D "
                    "ORDER BY k")
        rows = [tuple(r) for r in cur.fetchall()]
        want = [("0044-03-15 BC", "0044-03-15 10:00:00.000000 BC"),
                ("0001-01-01 BC", "0001-12-31 23:00:00.000000 BC"),
                ("0001-01-01", "0001-01-01 00:00:00.000000"),
                ("0099-12-31", "0099-01-01 01:02:03.500000")]
        check(label, "table path DATE/TIMESTAMP text",
              [r[:2] for r in rows] == want, rows)
        check(label, "table path DATE matches server to_char",
              all(r[0] == r[2].replace(" AD", "") for r in rows), rows)
        for lit in ("0044-03-15 BC", "0001-01-01 BC"):
            try:
                cur.execute("SELECT '%s'::DATE" % lit)
                got = cur.fetchall()
                check(label, "text path BC DATE raises", False, got)
            except core.DataError:
                check(label, "text path BC DATE %s raises DataError" % lit,
                      True)
        cur.execute("SELECT '0001-01-01'::DATE, '0099-12-31'::DATE")
        got = tuple(cur.fetchall()[0])
        check(label, "text path years 1 and 99",
              got == (datetime.date(1, 1, 1), datetime.date(99, 12, 31)), got)

    finally:
        for t in ("SW340_D",):
            cur.execute("DROP TABLE %s IF EXISTS" % t)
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
