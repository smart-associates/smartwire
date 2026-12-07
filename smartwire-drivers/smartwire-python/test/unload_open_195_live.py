"""Live: issue #195. An unload to a client path that cannot be opened.

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD or
SMARTWIRE_TEST_KERBEROS=1, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). The test makes only the table
SWU195_T (one row) and drops it. Every statement has a query_timeout of
30 s, so a hang becomes a cancel, never a socket close mid-query.
Run: python3 test/unload_open_195_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import os
import shutil
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

T = "SWU195_T"
RESULTS = {}


def _connect(host):
    args = dict(host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                user=os.environ["SMARTWIRE_TEST_USER"], logLevel=40)
    if os.environ.get("SMARTWIRE_TEST_KERBEROS") == "1":
        args["kerberos"] = True
    else:
        args["password"] = os.environ["SMARTWIRE_TEST_PASSWORD"]
    return smartwire.connect(**args)


def check(host, what, ok, detail=""):
    RESULTS.setdefault(host, [0, 0])[0 if ok else 1] += 1
    print("%s %-11s %s%s" % ("ok  " if ok else "FAIL", host.split(".")[0],
                             what, "" if ok else "  [%s]" % (detail,)))


def ex(conn, sql):
    cur = conn.cursor()
    cur.query_timeout = 30
    cur.execute(sql)
    return cur


def unload_sql(path):
    return ("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' "
            "DELIMITER '|') AS SELECT a FROM %s" % (path, T))


def run(host):
    base = tempfile.mkdtemp(prefix="swu195-")
    c = _connect(host)
    try:
        try:
            ex(c, "DROP TABLE %s" % T)
        except core.ProgrammingError:
            pass
        ex(c, "CREATE TABLE %s (a INTEGER) DISTRIBUTE ON (a)" % T)
        ex(c, "INSERT INTO %s VALUES (7)" % T)

        missing = os.path.join(base, "no-such-dir", "unload.dat")
        start = time.time()
        try:
            ex(c, unload_sql(missing))
            err = None
        except Exception as exc:
            err = exc
        took = time.time() - start
        check(host, "unload to a missing directory raises ProgrammingError",
              isinstance(err, core.ProgrammingError),
              "%s: %s" % (type(err).__name__, err))
        check(host, "the error names the file and the OS error",
              err is not None and missing in str(err)
              and "No such file or directory" in str(err), err)
        check(host, "no hang (%.1f s)" % took, took < 25, took)
        check(host, "the next query returns its own answer",
              ex(c, "SELECT 42").fetchall() == ([42],))

        good = os.path.join(base, "unload.dat")
        ex(c, unload_sql(good))
        with open(good) as f:
            data = f.read()
        check(host, "unload to a writable path still writes the file",
              data.strip() == "7", repr(data))
        check(host, "in step after the good unload",
              ex(c, "SELECT 43").fetchall() == ([43],))
    finally:
        try:
            ex(c, "DROP TABLE %s" % T)
        finally:
            left = ex(c, "SELECT objname FROM _v_object_data WHERE "
                         "objname LIKE 'SWU195%'").fetchall()
            check(host, "cleanup: no SWU195* object left", left == (), left)
            c.close()
            shutil.rmtree(base)


def main():
    hosts = [h.strip() for h in
             os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts:
        print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and "
              "SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1")
        return 2
    for host in hosts:
        try:
            run(host)
        except Exception as exc:
            check(host, "run", False, "%s: %s" % (type(exc).__name__, exc))
    for host, (ok, bad) in RESULTS.items():
        print("%s: %d passed, %d failed" % (host, ok, bad))
    return 1 if any(bad for ok, bad in RESULTS.values()) else 0


if __name__ == "__main__":
    sys.exit(main())
