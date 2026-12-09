"""Live: cancel and query_timeout (#448).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
SMARTWIRE_TEST_CANCEL=1 also cancels a slow SELECT and lets a 1 s
query_timeout expire: use it only on NPS 11 (a cancel is not allowed on the
NPS 7.2 lab, #188). The bad-value checks send no statement.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import threading

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []
SLOW = ("select count(*) from _v_relation_column a cross join "
        "_v_relation_column b cross join _v_relation_column c")


def check(label, what, ok, detail=""):
    print("%s %s %-34s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def run(label, host, cancel):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    cur = c.cursor()
    try:
        for bad in (-1, float("nan"), "5"):
            c.query_timeout = bad
            try:
                cur.execute("select 1")
                check(label, "query_timeout=%r" % (bad,), False, "accepted")
            except smartwire.ProgrammingError as exc:
                check(label, "query_timeout=%r" % (bad,), True, str(exc)[:60])
        c.query_timeout = 0
        cur.execute("select 1")
        check(label, "connection usable", cur.fetchone()[0] == 1)
        if cancel:
            t = threading.Timer(1.5, c.cancel)
            t.start()
            try:
                cur.execute(SLOW)
                check(label, "cancel", False, "no error")
            except smartwire.Error as exc:
                check(label, "cancel is OperationalError",
                      isinstance(exc, smartwire.OperationalError)
                      and getattr(exc, "sqlstate", None) == "57014",
                      "%s %s" % (type(exc).__name__,
                                 getattr(exc, "sqlstate", None)))
            t.join()
            c.query_timeout = 1
            try:
                cur.execute(SLOW)
                check(label, "query_timeout 1 s", False, "no error")
            except smartwire.QueryTimeoutError as exc:
                check(label, "timeout names its source",
                      "connection.query_timeout" in str(exc), str(exc)[:90])
            c.query_timeout = 0
            cur.execute("select 1")
            check(label, "usable after cancel", cur.fetchone()[0] == 1)
    finally:
        c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    cancel = os.environ.get("SMARTWIRE_TEST_CANCEL") == "1"
    for i, host in enumerate(hosts):
        run("host%d" % (i + 1), host, cancel)
    print("FAILED: %r" % FAILS if FAILS else "all #448 live checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
