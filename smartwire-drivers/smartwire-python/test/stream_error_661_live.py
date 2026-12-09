"""Live: the error of statement 2 keeps the rows of set 1 (#661).

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480),
SMARTWIRE_LIVE_DATABASE (default SWTEST), SMARTWIRE_LIVE_USER,
SMARTWIRE_LIVE_PASSWORD. The test makes only the table SWPY_661_M and
drops it. Every result is read to its end, so no query is stopped.
Run: python3 test/stream_error_661_live.py
Exit codes: 0 = all passed; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

T = "SWPY_661_M"
N = 2500
FAILED = []


def _connect(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SWTEST"),
        user=os.environ["SMARTWIRE_LIVE_USER"],
        password=os.environ["SMARTWIRE_LIVE_PASSWORD"], logLevel=40)


def check(host, what, ok, detail=""):
    tag = host.split(".")[0][-6:]
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", tag, what,
                            "" if ok else "  [%s]" % (detail,)))
    if not ok:
        FAILED.append((host, what))


def raises(fn):
    try:
        fn()
    except smartwire.core.DatabaseError as exc:
        return "Divide by 0" in str(exc) or "pg_atoi" in str(exc) or str(exc)
    return False


def run(host):
    conn = _connect(host)
    conn.autocommit = True
    cur = conn.cursor()
    cur.execute("DROP TABLE %s IF EXISTS" % T)
    cur.execute("CREATE TABLE %s (id INT)" % T)
    cur.execute("INSERT INTO %s VALUES (1)" % T)
    for _ in range(12):
        cur.execute("INSERT INTO {0} SELECT id + (SELECT MAX(id) FROM {0}) "
                    "FROM {0}".format(T))
    cur.execute("DELETE FROM %s WHERE id > %d" % (T, N))
    try:
        for size in (1000, 10):
            cur.fetch_size = size
            cur.execute("SELECT id FROM %s; SELECT 1/0" % T)
            got = len(cur.fetchall())
            check(host, "fetch_size %d: fetchall gets all rows" % size,
                  got == N, got)
            r = raises(cur.fetchall)
            check(host, "fetch_size %d: the next fetch raises" % size,
                  r is True, r)

            cur.execute("SELECT id FROM %s; SELECT 1/0" % T)
            got = 0
            while True:
                part = cur.fetchmany(100)
                if not part:
                    break
                got += len(part)
            check(host, "fetch_size %d: fetchmany loop" % size, got == N, got)
            r = raises(cur.fetchone)
            check(host, "fetch_size %d: then fetchone raises" % size,
                  r is True, r)

            cur.execute("SELECT id FROM %s; SELECT 1/0" % T)
            cur.fetchone()
            r = raises(cur.nextset)
            check(host, "fetch_size %d: nextset raises" % size, r is True, r)

        cur.fetch_size = 1000
        cur.execute("SELECT id FROM %s; INSERT INTO %s VALUES ('x')" % (T, T))
        got = len(cur.fetchall())
        r = raises(cur.fetchall)
        check(host, "SELECT; bad INSERT: rows, then the error",
              got == N and r is True, (got, r))

        cur.fetch_size = 0
        r = raises(lambda: cur.execute("SELECT id FROM %s; SELECT 1/0" % T))
        got = len(cur.fetchall())
        check(host, "fetch_size 0 unchanged", r is True and got == N, (r, got))
        cur.execute("SELECT 7")
        check(host, "connection usable", cur.fetchall()[0][0] == 7)
    finally:
        cur.fetch_size = 1000
        cur.execute("DROP TABLE %s IF EXISTS" % T)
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
