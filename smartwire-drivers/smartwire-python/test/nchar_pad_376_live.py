"""Live: NCHAR(n) is padded to n code points in both modes (#376).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW376_N and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

VALUES = ["ab", "", "abcd", "日本語", "\U0001F600 \U0001D11E"]
FAILS = []


def connect(host, text_values):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        text_values=text_values)


def check(label, what, got, want):
    ok = got == want
    print("%s %s %-28s %r" % ("ok  " if ok else "FAIL", label, what, got))
    if not ok:
        FAILS.append((label, what))


def run(label, host):
    c = connect(host, False)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW376_N IF EXISTS")
        cur.execute("CREATE TABLE SW376_N (id INT, n NCHAR(4), v NVARCHAR(8))")
        for i, v in enumerate(VALUES):
            cur.execute("INSERT INTO SW376_N VALUES (?, ?, ?)", (i, v, v))
        for tv in (False, True):
            c2 = connect(host, tv)
            cur2 = c2.cursor()
            cur2.execute("SELECT n, v FROM SW376_N ORDER BY id")
            rows = cur2.fetchall()
            for i, v in enumerate(VALUES):
                what = "tv=%s %r" % (tv, v)
                check(label, what + " nchar", rows[i][0], v.ljust(4))
                check(label, what + " nvarchar", rows[i][1], v)
            # The query with no table (the server pads the literal).
            cur2.execute("SELECT 'ab'::NCHAR(4)")
            check(label, "tv=%s literal" % tv, cur2.fetchall()[0][0], "ab  ")
            c2.close()
    finally:
        cur.execute("DROP TABLE SW376_N IF EXISTS")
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
