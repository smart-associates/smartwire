"""Live: the query with no FROM gives BYTEINT as int, VARBINARY as bytes (#490).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW490_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def connect(host, text_values):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        text_values=text_values)


def check(label, what, got, want):
    ok = got == want and type(got) is type(want)
    print("%s %s %-40s %r" % ("ok  " if ok else "FAIL", label, what, got))
    if not ok:
        FAILS.append((label, what))


def run(label, host):
    for tv in (False, True):
        c = connect(host, tv)
        c.autocommit = True
        cur = c.cursor()
        try:
            for sql, args, want in [
                    ("SELECT 5::byteint", None, 5),
                    ("SELECT (-128)::byteint", None, -128),
                    ("SELECT x'00ff27'::varbinary(10)", None, b"\x00\xff\x27"),
                    ("SELECT x''::varbinary(10)", None, b""),
                    ("SELECT ?", (smartwire.Binary(b"\x01\x02"),), b"\x01\x02"),
                    ("SELECT NULL::varbinary(4)", None, None)]:
                cur.execute(sql, args)
                check(label, "tv=%s %s" % (tv, sql), cur.fetchone()[0], want)
            # The table path gives the same types (#341, #342).
            cur.execute("DROP TABLE SW490_T IF EXISTS")
            cur.execute("CREATE TABLE SW490_T (b BYTEINT, v VARBINARY(10))")
            cur.execute("INSERT INTO SW490_T VALUES (5, x'00ff27')")
            cur.execute("SELECT b, v FROM SW490_T")
            check(label, "tv=%s table" % tv, tuple(cur.fetchone()),
                  (5, b"\x00\xff\x27"))
        finally:
            cur.execute("DROP TABLE SW490_T IF EXISTS")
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
