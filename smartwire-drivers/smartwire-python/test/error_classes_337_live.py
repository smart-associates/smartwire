"""Live: server errors raise PEP 249 classes with a SQLSTATE (#337).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW337_N and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def connect(host, password=None):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=password or os.environ["SMARTWIRE_TEST_PASSWORD"],
        logLevel=40)


def expect(label, what, fn, cls, state):
    try:
        fn()
    except Exception as exc:
        ok = (isinstance(exc, cls) and isinstance(exc, smartwire.ProgrammingError)
              and getattr(exc, "sqlstate", None) == state
              and "\x00" not in str(exc))
        detail = "%s sqlstate=%r %r" % (type(exc).__name__,
                                        getattr(exc, "sqlstate", None),
                                        str(exc)[:80])
    else:
        ok, detail = False, "no error"
    print("%s %s %-28s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def run(label, host):
    c = connect(host)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW337_N IF EXISTS")
        cur.execute("CREATE TABLE SW337_N (a INT NOT NULL, b VARCHAR(10))")
        ex = cur.execute
        expect(label, "NOT NULL", lambda: ex(
            "INSERT INTO SW337_N VALUES (NULL, 'a')"),
            smartwire.IntegrityError, "23502")
        expect(label, "divide by 0", lambda: ex("SELECT 1/0"),
               smartwire.DataError, "22012")
        expect(label, "value too long", lambda: ex(
            "INSERT INTO SW337_N VALUES (9, ?)", ("a" * 20,)),
            smartwire.DataError, "22001")
        expect(label, "out of range", lambda: ex(
            "INSERT INTO SW337_N VALUES (?, 'o')", (2 ** 40,)),
            smartwire.DataError, "22003")
        expect(label, "dict for ?", lambda: ex("SELECT ?", {"a": 1}),
               smartwire.ProgrammingError, None)
        expect(label, "wrong password", lambda: connect(host, "wrong-337"),
               smartwire.OperationalError, "28P01")
        cur.execute("SELECT 1")
        print("ok   %s connection usable after the errors" % label)
    finally:
        cur.execute("DROP TABLE SW337_N IF EXISTS")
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
