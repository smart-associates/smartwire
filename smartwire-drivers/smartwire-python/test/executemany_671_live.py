"""Live: executemany() that fails at set k reports the sets that ran
(#671).

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480),
SMARTWIRE_LIVE_DATABASE (default SWTEST), SMARTWIRE_LIVE_USER,
SMARTWIRE_LIVE_PASSWORD. The test makes only the table SWPY_671_E and
drops it. Run: python3 test/executemany_671_live.py
Exit codes: 0 = all passed; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

T = "SWPY_671_E"
FAILED = []


def _connect(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SWTEST"),
        user=os.environ["SMARTWIRE_LIVE_USER"],
        password=os.environ["SMARTWIRE_LIVE_PASSWORD"], logLevel=40)


def check(host, what, ok, detail=""):
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", host.split(".")[0][-6:],
                            what, "" if ok else "  [%s]" % (detail,)))
    if not ok:
        FAILED.append((host, what))


def batch(cur, sets):
    try:
        cur.executemany("INSERT INTO %s VALUES (?, ?)" % T, sets)
    except smartwire.core.Error as exc:
        return exc
    return None


def run(host):
    conn = _connect(host)
    conn.autocommit = True
    obs = _connect(host)
    obs.autocommit = True
    cur = conn.cursor()
    cur.execute("DROP TABLE %s IF EXISTS" % T)
    cur.execute("CREATE TABLE %s (id INT, s VARCHAR(5))" % T)
    try:
        exc = batch(cur, [(1, "ok"), (2, "ok"), (3, "b\udfff"), (4, "ok")])
        t = str(exc)
        check(host, "client refusal: text and rowcount",
              isinstance(exc, smartwire.core.InterfaceError)
              and "nothing was sent" not in t
              and "parameter set 3 failed" in t and "rolled back" in t
              and cur.rowcount == 0 and exc.executemany_failed_set == 3,
              (t, cur.rowcount))
        exc = batch(cur, [(11, "ok"), (12, "ok"), (13, "toolong"), (14, "ok")])
        t = str(exc)
        check(host, "server error: text and rowcount",
              exc is not None and "parameter set 3 failed" in t
              and "sets 1 to 2 ran (2 rows)" in t
              and "none is committed" in t and cur.rowcount == 0,
              (t, cur.rowcount))
        oc = obs.cursor()
        oc.execute("SELECT id FROM %s ORDER BY id" % T)
        ids = [r[0] for r in oc.fetchall()]
        # #835: under autocommit the batch is one transaction: a failure
        # rolls back all sets.
        check(host, "second session reads no row", ids == [], ids)

        conn.autocommit = False
        exc = batch(cur, [(21, "ok"), (22, "toolong")])
        t = str(exc)
        check(host, "transaction: text says not committed",
              "not committed" in t and "rollback()" in t
              and cur.rowcount == 1, (t, cur.rowcount))
        conn.rollback()
        conn.autocommit = True
        oc.execute("SELECT COUNT(*) FROM %s WHERE id > 20" % T)
        check(host, "transaction: nothing committed",
              oc.fetchall()[0][0] == 0)
    finally:
        conn.autocommit = True
        cur.execute("DROP TABLE %s IF EXISTS" % T)
        obs.close()
        conn.close()


if __name__ == "__main__":
    hosts = [h for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_LIVE_HOSTS is not set")
        sys.exit(2)
    for h in hosts:
        run(h)
    sys.exit(1 if FAILED else 0)
