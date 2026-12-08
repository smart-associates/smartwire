"""Live: an INTERVAL from a table equals the server text (#489).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW489_I and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

VALUES = ["-3 mons", "-1 year 2 mons", "-1 year -2 mons",
          "-1 mon -1 day -01:00:00", "-00:00:01", "-0.000001 sec",
          "01:00:00", "1 day 02:03:04.5", "-1 mon +1 day",
          "1 year 2 mons 3 days", "00:00:00", "-1 day +01:00:00",
          "-25:00:00", "1 mon -1 day", "-1000 years -11 mons -59.999999 sec"]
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
    print("%s %s %-34s %r" % ("ok  " if ok else "FAIL", label, what, got))
    if not ok:
        FAILS.append((label, what))


def run(label, host):
    c = connect(host, False)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW489_I IF EXISTS")
        cur.execute("CREATE TABLE SW489_I (id INT, iv INTERVAL)")
        for i, v in enumerate(VALUES):
            try:
                cur.execute("INSERT INTO SW489_I VALUES (?, ?)", (i, v))
            except smartwire.Error as e:
                print("skip %s %r: %s" % (label, v, str(e).splitlines()[0]))
        for tv in (False, True):
            c2 = connect(host, tv)
            cur2 = c2.cursor()
            cur2.execute("SELECT iv, iv::VARCHAR(60) FROM SW489_I ORDER BY id")
            for got, server in cur2.fetchall():
                check(label, "tv=%s %s" % (tv, server), got, server)
            c2.close()
    finally:
        cur.execute("DROP TABLE SW489_I IF EXISTS")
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
