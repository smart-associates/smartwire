"""Live: overflow, precision, log and NaN errors raise DataError (#491).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW491_F and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

CASES = [("SELECT 9223372036854775807::bigint + 1", "22003"),
         ("SELECT 2147483647::int4 + 1", "22003"),
         ("SELECT 32767::int2 + 1::int2", "22003"),
         ("SELECT 127::byteint + 1::byteint", "22003"),
         ("SELECT cast(1e40 AS numeric(38,0))", "22003"),
         ("SELECT ln(-1)", "2201E"),
         ("INSERT INTO SW491_F VALUES ('nan')", "22000")]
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
        cur.execute("DROP TABLE SW491_F IF EXISTS")
        cur.execute("CREATE TABLE SW491_F (f FLOAT8)")
        for sql, state in CASES:
            try:
                cur.execute(sql)
                got = "no error"
            except smartwire.Error as e:
                got = (type(e).__name__, getattr(e, "sqlstate", None),
                       isinstance(e, smartwire.DataError))
            ok = got != "no error" and got[1] == state and got[2]
            print("%s %s %-42s %r" % ("ok  " if ok else "FAIL", label, sql,
                                     got))
            if not ok:
                FAILS.append((label, sql))
    finally:
        cur.execute("DROP TABLE SW491_F IF EXISTS")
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
