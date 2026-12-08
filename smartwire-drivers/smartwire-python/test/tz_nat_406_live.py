"""Live: aware datetime refused, NaT as NULL, aware time into TIMETZ (#406).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW406_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import pandas as pd  # noqa: E402
import smartwire  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %s%s" % ("ok  " if ok else "FAIL", label, what,
                          "" if ok else "  [%r]" % (detail,)))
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
        cur.execute("create table SW406_T (id int, ts timestamp, tz timetz)")
        tz5 = datetime.timezone(datetime.timedelta(hours=5))
        try:
            cur.execute("insert into SW406_T (id, ts) values (1, ?)",
                        [datetime.datetime(2024, 1, 2, 3, 4, 5, tzinfo=tz5)])
            check(label, "aware datetime refused", False, "accepted")
        except smartwire.InterfaceError as exc:
            check(label, "aware datetime refused", "parameter 1" in str(exc), exc)
        cur.execute("insert into SW406_T (id, ts) values (2, ?)", [pd.NaT])
        cur.execute("insert into SW406_T (id, tz) values (3, ?)",
                    [datetime.time(10, 0, 0, tzinfo=datetime.timezone(
                        datetime.timedelta(hours=-3)))])
        cur.execute("select id, ts, tz from SW406_T order by id")
        rows = [tuple(r) for r in cur.fetchall()]
        check(label, "no row from the refused insert",
              [r[0] for r in rows] == [2, 3], rows)
        check(label, "NaT stored as NULL", rows and rows[0][1] is None, rows)
        check(label, "aware time kept in TIMETZ",
              len(rows) > 1 and "-03" in str(rows[1][2]), rows)
    finally:
        cur.execute("drop table SW406_T if exists")
        c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, h in enumerate(hosts):
        run("host%d" % (i + 1), h)
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
