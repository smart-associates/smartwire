"""Live, NPS 11.2 ONLY: the 11.2 cancel text is a timeout or a cancel (#572).

WARNING: never run this against NPS 7.2. A client that stops a query there
can restart the appliance (#188). Give only the 11.2 host.
Runs only when SMARTWIRE_TEST_HOSTS is set (one host name).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes the table SW572_T (2 rows) and drops it at the end.
Exit codes: 0 = pass; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import threading
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []
SLOW = ("SELECT count(*) FROM SW572_T AS x0"
        + "".join(" CROSS JOIN SW572_T AS x%d" % i for i in range(1, 32)))


def check(what, ok, detail=""):
    print("%s %-34s %s" % ("ok  " if ok else "FAIL", what, detail))
    if not ok:
        FAILS.append(what)


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if len(hosts) != 1:
        print("set SMARTWIRE_TEST_HOSTS to the one NPS 11.2 host")
        return 2
    c = smartwire.connect(
        host=hosts[0], port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("drop table SW572_T if exists")
        cur.execute("create table SW572_T (a int)")
        cur.execute("insert into SW572_T values (1)")
        cur.execute("insert into SW572_T values (2)")
        # 1. query_timeout
        cur.query_timeout = 3
        t0 = time.monotonic()
        try:
            cur.execute(SLOW)
            check("timeout raises", False, "the query ended")
        except smartwire.QueryTimeoutError as e:
            check("timeout raises QueryTimeoutError", True,
                  "%.1f s: %s" % (time.monotonic() - t0, str(e)[-50:]))
        except smartwire.Error as e:
            check("timeout raises QueryTimeoutError", False,
                  "%s: %s" % (type(e).__name__, e))
        cur.query_timeout = 0
        cur.execute("select count(*) from SW572_T")
        check("usable after timeout", cur.fetchall()[0][0] == 2)
        # 2. cancel() from a timer thread
        cur2 = c.cursor()
        timer = threading.Timer(2, cur2.cancel)
        timer.start()
        try:
            cur2.execute(SLOW)
            check("cancel raises", False, "the query ended")
        except smartwire.QueryTimeoutError as e:
            check("cancel is not a timeout", False, str(e))
        except smartwire.OperationalError as e:
            check("cancel raises OperationalError",
                  getattr(e, "sqlstate", None) == "57014"
                  and "cancel" in str(e).lower(), str(e)[:60])
        except smartwire.Error as e:
            check("cancel raises OperationalError", False,
                  "%s: %s" % (type(e).__name__, e))
        timer.join()
        cur2.execute("select count(*) from SW572_T")
        check("usable after cancel", cur2.fetchall()[0][0] == 2)
    finally:
        cur.query_timeout = 0
        cur.execute("drop table SW572_T if exists")
        c.close()
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
