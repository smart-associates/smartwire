"""Live: a literal with "remotesource python" is stored unchanged (#344).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW344_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

TEXT = "external tables: set remotesource python for this tool"


def connect(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set: no live run")
        return 2
    fails = 0
    for i, host in enumerate(hosts):
        c = connect(host)
        c.autocommit = True
        cur = c.cursor()
        try:
            cur.execute("DROP TABLE SW344_T IF EXISTS")
            cur.execute("CREATE TABLE SW344_T (a INT, b VARCHAR(100))")
            cur.execute("INSERT INTO SW344_T VALUES (1, '%s')" % TEXT)
            cur.execute("INSERT INTO SW344_T VALUES (2, ?)", (TEXT,))
            c2 = connect(host)
            cur2 = c2.cursor()
            cur2.execute("SELECT a, b FROM SW344_T ORDER BY a")
            rows = [tuple(r) for r in cur2.fetchall()]
            c2.close()
            ok = rows == [(1, TEXT), (2, TEXT)]
            fails += not ok
            print("%s host%d literal and parameter stored unchanged%s"
                  % ("ok  " if ok else "FAIL", i + 1,
                     "" if ok else "  %r" % rows))
        finally:
            cur.execute("DROP TABLE SW344_T IF EXISTS")
            c.close()
    print("all ok" if not fails else "FAILED: %d" % fails)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
