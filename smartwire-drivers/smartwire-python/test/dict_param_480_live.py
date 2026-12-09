"""Live: a dict parameter is refused and nothing is stored (#480).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW480_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402


def run(host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    cur = c.cursor()
    ok = False
    try:
        cur.execute("DROP TABLE SW480_T IF EXISTS")
        cur.execute("CREATE TABLE SW480_T (v VARCHAR(100))")
        try:
            cur.execute("INSERT INTO SW480_T VALUES (?)", ({"a": 1},))
        except smartwire.NotSupportedError:
            pass
        cur.execute("INSERT INTO SW480_T VALUES (?)", ('{"a": 1}',))
        cur.execute("SELECT v FROM SW480_T")
        rows = [r[0] for r in cur.fetchall()]
        ok = rows == ['{"a": 1}']
        print("%s rows %r" % ("ok  " if ok else "FAIL", rows))
    finally:
        cur.execute("DROP TABLE SW480_T IF EXISTS")
        c.close()
    return ok


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    ok = all([run(h) for h in hosts])
    print("all #480 live checks passed" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
