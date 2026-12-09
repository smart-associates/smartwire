"""Live: #676. A BC TIMESTAMP at midnight raises DataError in typed mode,
and client-side file errors of load and unload raise ClientFileError (an
OperationalError) with a sqlstate.

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480),
SMARTWIRE_LIVE_DATABASE (default SWTEST), SMARTWIRE_LIVE_USER,
SMARTWIRE_LIVE_PASSWORD. The test makes only the table SWPY_676_L and
drops it. The local files go to a private temporary directory.
Run: python3 test/bc_midnight_file_errors_676_live.py
Exit codes: 0 = all passed; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import shutil
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

T = "SWPY_676_L"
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


def error_of(cur, sql):
    try:
        cur.execute(sql)
        cur.fetchall()
    except smartwire.Error as exc:
        return exc
    return None


def run(host, tmp):
    conn = _connect(host)
    conn.autocommit = True
    cur = conn.cursor()
    for sql in ("SELECT '0001-01-01 00:00:00 BC'::timestamp",
                "SELECT '0044-03-15 00:00:00 BC'::timestamp"):
        exc = error_of(cur, sql)
        check(host, "BC midnight raises DataError: %s" % sql[8:30],
              isinstance(exc, smartwire.DataError), exc)
    cur.execute("SELECT '2024-01-01 00:00:00'::timestamp")
    got = cur.fetchall()[0][0]
    check(host, "AD midnight is a datetime",
          got == datetime.datetime(2024, 1, 1), got)

    cur.execute("DROP TABLE %s IF EXISTS" % T)
    cur.execute("CREATE TABLE %s (x INT)" % T)
    try:
        cases = [
            ("load missing file", "58P01",
             "INSERT INTO %s SELECT * FROM EXTERNAL '%s' (x INT) USING "
             "(REMOTESOURCE 'python' DELIMITER '|')"
             % (T, os.path.join(tmp, "missing.txt"))),
            ("unload to a missing directory", "58P01",
             "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'python' "
             "DELIMITER '|') AS SELECT 1 AS x"
             % os.path.join(tmp, "nodir", "x.txt")),
            ("unload to a full disk", "58030",
             "CREATE EXTERNAL TABLE '/dev/full' USING (REMOTESOURCE "
             "'python' DELIMITER '|') AS SELECT 1 AS x"),
        ]
        for what, state, sql in cases:
            exc = error_of(cur, sql)
            check(host, what,
                  isinstance(exc, smartwire.ClientFileError)
                  and isinstance(exc, smartwire.OperationalError)
                  and exc.sqlstate == state,
                  (type(exc).__name__, getattr(exc, "sqlstate", None)))
        cur.execute("SELECT 1")
        check(host, "connection usable", cur.fetchall()[0][0] == 1)
    finally:
        cur.execute("DROP TABLE %s IF EXISTS" % T)
        conn.close()


if __name__ == "__main__":
    hosts = [h for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_LIVE_HOSTS is not set")
        sys.exit(2)
    tmp = tempfile.mkdtemp(prefix="swpy676_")
    try:
        for h in hosts:
            run(h, tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    sys.exit(1 if FAILED else 0)
