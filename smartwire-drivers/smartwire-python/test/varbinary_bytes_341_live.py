"""Live: VARBINARY bytes (issue #341).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only tables named SW341_B and drops them.
Run: python3 test/date_binary_340_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(host, what, ok, detail=""):
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", host, what,
                            "" if ok else "  [%r]" % (detail,)))
    if not ok:
        FAILS.append((host, what))


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    c.autocommit = True
    cur = c.cursor()
    try:
        for t in ("SW341_B",):
            cur.execute("DROP TABLE %s IF EXISTS" % t)
        data = bytes(range(256))
        cur.execute("CREATE TABLE SW341_B (k INT, v VARBINARY(300))")
        cur.execute("INSERT INTO SW341_B VALUES (1, ?)", (data,))
        cur.execute("INSERT INTO SW341_B VALUES (2, ?)", (b"",))
        cur.execute("SELECT v, length(v) FROM SW341_B ORDER BY k")
        rows = [tuple(r) for r in cur.fetchall()]
        check(label, "VARBINARY 256 byte values round-trip as bytes",
              rows[0] == (data, 256), (type(rows[0][0]), rows[0][1]))
        check(label, "empty VARBINARY is b''", rows[1][0] == b"", rows[1])
        cur.execute("INSERT INTO SW341_B SELECT 3, v FROM SW341_B "
                    "WHERE k = 1")
        cur.execute("SELECT v FROM SW341_B WHERE k = 3")
        back = cur.fetchall()[0][0]
        cur.execute("INSERT INTO SW341_B VALUES (4, ?)", (back,))
        cur.execute("SELECT count(*) FROM SW341_B WHERE k = 4 AND v = "
                    "(SELECT v FROM SW341_B WHERE k = 1)")
        check(label, "returned bytes insert back unchanged",
              cur.fetchall()[0][0] == 1)
    finally:
        for t in ("SW341_B",):
            cur.execute("DROP TABLE %s IF EXISTS" % t)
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
