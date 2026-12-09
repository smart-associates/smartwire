"""Live: char_varchar_encoding and fetch_size are checked when set (#615).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes the table SW615_T and drops it at the end.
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


def connect(host, **kw):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], **kw)


def run(label, host):
    for bad in ("bogus-enc", None):
        try:
            connect(host, char_varchar_encoding=bad).close()
            check(label, "encoding %r refused" % (bad,), False, "connected")
        except smartwire.InterfaceError as e:
            check(label, "encoding %r refused" % (bad,), True, str(e)[:40])
    c = connect(host)
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("drop table SW615_T if exists")
        cur.execute("create table SW615_T (id int, v varchar(10))")
        cur.execute("insert into SW615_T values (1, ?)", ("e€",))
        u = connect(host, char_varchar_encoding="utf8")
        uc = u.cursor()
        try:
            uc.execute("select id, v from SW615_T")
            uc.fetchall()
            check(label, "latin9 bytes as utf8", False, "decoded")
        except smartwire.DataError as e:
            check(label, "latin9 bytes as utf8", "V" in str(e), str(e)[:50])
        # The query with no table comes as UTF-8 text, so it decodes
        # right with any char_varchar_encoding.
        uc.execute("select 'e'||chr(164) as w")
        w = uc.fetchall()[0][0]
        check(label, "chr(164) without a table", w == "e\u20ac", ascii(w))
        uc.execute("select 2")
        rows = [list(r) for r in uc.fetchall()]
        check(label, "utf8 connection usable", rows == [[2]], repr(rows))
        u.close()
        try:
            cur.fetch_size = "1000"
            check(label, "fetch_size '1000' refused", False, "kept")
        except smartwire.ProgrammingError:
            check(label, "fetch_size '1000' refused", True)
        cur.fetch_size = 0
        cur.execute("select v from SW615_T")
        check(label, "latin9 read", cur.fetchall()[0][0] == "e€")
    finally:
        cur.execute("drop table SW615_T if exists")
        c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, h in enumerate(hosts, 1):
        try:
            run("host%d" % i, h)
        except Exception as e:  # noqa: BLE001
            check("host%d" % i, "run", False, "%s: %s" % (type(e).__name__, e))
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
