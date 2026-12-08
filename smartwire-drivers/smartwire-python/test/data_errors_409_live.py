"""Live: NPS data errors raise DataError with a SQLSTATE (#409).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes no object. Exit: 0 = pass; 1 = a check failed; 2 = no host.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

CASES = [
    ("select 'abc'::numeric", "22P02"),
    ("select 'abc'::float", "22P02"),
    ("select 100000::numeric(3,0)", "22003"),
    ("select to_date('xx','YYYY')", "22007"),
    ("select sqrt(-1)", "2201F"),
    ("select ln(0)", "2201E"),
]
FAILS = []


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    c.autocommit = True
    try:
        for sql, state in CASES:
            try:
                c.cursor().execute(sql)
                ok, detail = False, "no error"
            except Exception as exc:
                ok = (isinstance(exc, smartwire.DataError)
                      and getattr(exc, "sqlstate", None) == state)
                detail = "%s %s" % (type(exc).__name__,
                                    getattr(exc, "sqlstate", None))
            print("%s %s %-34s %s" % ("ok  " if ok else "FAIL", label, sql,
                                      detail))
            if not ok:
                FAILS.append((label, sql))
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
