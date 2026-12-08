"""Live: TIMETZ from a table equals the literal text (#375).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW375_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

VALUES = ["23:59:59+00", "00:00:00+00", "12:00:00+05:30", "12:00:00-08",
          "12:00:00-05:30", "12:00:00.12+01", "23:59:59.999999-12",
          "12:00:00+05:45", "12:00:00-00:15"]
FAILS = []


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW375_T IF EXISTS")
        cur.execute("CREATE TABLE SW375_T (id INT, t TIMETZ)")
        for i, v in enumerate(VALUES):
            cur.execute("INSERT INTO SW375_T VALUES (%d, '%s')" % (i, v))
        cur.execute("SELECT t FROM SW375_T ORDER BY id")
        table = [r[0] for r in cur.fetchall()]
        for i, v in enumerate(VALUES):
            cur.execute("SELECT '%s'::timetz" % v)
            literal = cur.fetchall()[0][0]
            ok = table[i] == literal == v
            print("%s %s %-22s table=%r literal=%r" % (
                "ok  " if ok else "FAIL", label, v, table[i], literal))
            if not ok:
                FAILS.append((label, v))
    finally:
        cur.execute("DROP TABLE SW375_T IF EXISTS")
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
