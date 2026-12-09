"""Live: numpy and pandas time values bind as typed values (#613).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes the table SW613_T and drops it at the end.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import sys

import numpy as np
import pandas as pd

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-34s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("drop table SW613_T if exists")
        cur.execute("create table SW613_T (k varchar(10), b bigint, "
                    "iv interval, ts timestamp, d date)")
        rows = [
            ("ns", np.timedelta64(7000, "ns"), None),
            ("s", np.timedelta64(5, "s"), None),
            ("h", np.timedelta64(25, "h"), None),
            ("pd", pd.Timedelta("1h"), None),
            ("nat", np.timedelta64("NaT"), np.datetime64("NaT")),
            ("ts", None, np.datetime64("2024-01-02T03:04:05.123456")),
        ]
        for k, iv, ts in rows:
            cur.execute("insert into SW613_T (k, iv, ts) values (?, ?, ?)",
                        (k, iv, ts))
        cur.execute("insert into SW613_T (k, d) values (?, ?)",
                    ("d", np.datetime64("2024-03")))
        try:
            cur.execute("insert into SW613_T (k, b) values (?, ?)",
                        ("bad", np.timedelta64(5, "ns")))
            check(label, "5 ns refused", False, "it bound")
        except smartwire.InterfaceError as e:
            check(label, "5 ns refused", True, str(e)[:40])
        cur.execute("select k, iv, ts, d, b from SW613_T order by k")
        got = {r[0]: r[1:] for r in cur.fetchall()}
        check(label, "no bare integer row", "bad" not in got, repr(got.get("bad")))
        check(label, "nat row is NULL", got["nat"][:2] == [None, None]
              or tuple(got["nat"][:2]) == (None, None), repr(got["nat"]))
        check(label, "timestamp", got["ts"][1] == datetime.datetime(
            2024, 1, 2, 3, 4, 5, 123456), repr(got["ts"][1]))
        check(label, "date from datetime64[M]",
              got["d"][2] == datetime.date(2024, 3, 1), repr(got["d"][2]))
        # extract(epoch) truncates to whole seconds on NPS: compare the
        # stored INTERVAL with a literal in SQL instead.
        want = {"ns": "00:00:00.000007", "s": "00:00:05",
                "h": "1 day 01:00:00", "pd": "01:00:00"}
        for k, lit in want.items():
            cur.execute("select count(*) from SW613_T where k = ? "
                        "and iv = interval '%s'" % lit, (k,))
            n = cur.fetchall()[0][0]
            check(label, "interval %s" % k, n == 1, "count %s" % n)
    finally:
        cur.execute("drop table SW613_T if exists")
        c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, h in enumerate(hosts, 1):
        try:
            run("host%d" % i, h)
        except Exception as e:  # noqa: BLE001
            check("host%d" % i, "run", False, "%s: %s" % (type(e).__name__, e))
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
