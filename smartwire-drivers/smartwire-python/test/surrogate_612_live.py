"""Live: a lone surrogate is refused and the connection stays usable (#612).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes no table. The driver sends nothing for the bad statement,
so no query is open when the test ends.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-36s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    cur = c.cursor()
    cur.query_timeout = 20
    try:
        cur.execute("SELECT 1")
        cur.fetchall()
        for what, sql, args in [("parameter", "SELECT ?", ("a\udcffb",)),
                                ("SQL text", "SELECT 'a\udcffb'", None)]:
            try:
                cur.execute(sql, args)
                check(label, what + " refused", False, "no error")
            except smartwire.InterfaceError as e:
                check(label, what + " InterfaceError", True, str(e)[:50])
            except BaseException as e:  # noqa: BLE001
                check(label, what + " InterfaceError", False,
                      type(e).__name__)
            cur.execute("SELECT 2")
            check(label, what + ": next execute", cur.fetchall()[0][0] == 2)
    finally:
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
