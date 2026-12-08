"""Live: cursor and connection behaviour (#407).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW407_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-34s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def raises(fn, cls):
    try:
        fn()
    except cls as exc:
        return True, type(exc).__name__
    except Exception as exc:
        return False, type(exc).__name__
    return False, "no error"


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW407_T IF EXISTS")
        cur.execute("CREATE TABLE SW407_T (id INT)")
        for i in range(1, 6):
            cur.execute("INSERT INTO SW407_T VALUES (?)", (i,))
        cur.arraysize = 3
        cur.execute("SELECT id FROM SW407_T ORDER BY id")
        rows = cur.fetchmany()
        check(label, "arraysize kept, 3 rows", cur.arraysize == 3
              and len(rows) == 3, "%s %d" % (cur.arraysize, len(rows)))
        cur.execute("SELECT id FROM SW407_T")
        ok, name = raises(lambda: cur.fetchmany(-1), smartwire.ProgrammingError)
        check(label, "fetchmany(-1)", ok, name)
        cur.execute("SELECT 1 UNION ALL SELECT 2")
        cur.close()
        ok, name = raises(cur.fetchall, smartwire.InterfaceError)
        check(label, "closed cursor fetchall", ok, name)
        cur = c.cursor()
        cur.execute("DROP TABLE SW407_T IF EXISTS")
        c.close()
        ok, name = raises(c.cursor, smartwire.InterfaceError)
        check(label, "cursor() on closed connection", ok, name)
    finally:
        if c._sock is not None:
            cur.execute("DROP TABLE SW407_T IF EXISTS")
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
