"""Live: local file errors of an unload or a load log file (issue #345).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
Needs /dev/full (Linux). The test makes only the table SW345_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %s%s" % ("ok  " if ok else "FAIL", label, what,
                          "" if ok else "  [%s]" % (detail,)))
    if not ok:
        FAILS.append((label, what))


def connect(host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    c.autocommit = True
    return c


def expect_error(label, what, cur, sql, words):
    try:
        cur.execute(sql)
    except core.DatabaseError as exc:
        text = str(exc)
        check(label, what, all(w in text for w in words), text)
        return
    except Exception as exc:          # a raw error is the defect
        check(label, what, False, "%s: %s" % (type(exc).__name__, exc))
        return
    check(label, what, False, "no error, rowcount %s" % cur.rowcount)


def usable(label, what, c):
    try:
        cur = c.cursor()
        cur.execute("SELECT 42")
        check(label, what, cur.fetchall()[0][0] == 42)
    except Exception as exc:
        check(label, what, False, "%s: %s" % (type(exc).__name__, exc))


def run(label, host):
    tmp = tempfile.mkdtemp(prefix="sw345_")
    c = connect(host)
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW345_T IF EXISTS")
        cur.execute("CREATE TABLE SW345_T (a INT, b VARCHAR(20))")
        expect_error(label, "small unload to /dev/full raises", cur,
                     "CREATE EXTERNAL TABLE '/dev/full' USING (REMOTESOURCE "
                     "'odbc' DELIMITER '|') AS SELECT 1",
                     ["/dev/full", "incomplete"])
        usable(label, "connection usable after the small unload", c)
        expect_error(label, "large unload to /dev/full raises a DB-API "
                     "error", cur,
                     "CREATE EXTERNAL TABLE '/dev/full' USING (REMOTESOURCE "
                     "'odbc' DELIMITER '|') AS SELECT lpad('x', 60000, 'a') "
                     "FROM (SELECT 1 a UNION ALL SELECT 2 UNION ALL SELECT 3)"
                     " s",
                     ["/dev/full", "No space"])
        usable(label, "connection usable after the large unload", c)

        data = os.path.join(tmp, "bad.dat")
        with open(data, "w") as f:
            f.write("1|a\n2|b\nx|c\n")
        logdir = os.path.join(tmp, "logs")
        os.mkdir(logdir)
        # Every log file name is a directory: the open fails.
        for ext in ("nzlog", "nzbad", "nzstats"):
            # The name holds the schema: ADMIN or the user name.
            for name in ("SW345_T.%s.SWTEST" % os.environ[
                    "SMARTWIRE_TEST_USER"].upper(), "SW345_T.ADMIN.SWTEST",
                    "SW345_T"):
                os.makedirs(os.path.join(logdir, "%s.%s" % (name, ext)),
                            exist_ok=True)
        try:
            cur.execute(
                "INSERT INTO SW345_T SELECT * FROM EXTERNAL '%s' (a INT, b "
                "VARCHAR(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' "
                "MAXERRORS 5 LOGDIR '%s')" % (data, logdir))
            raised = None
        except Exception as exc:
            raised = exc
        names = os.listdir(logdir)
        check(label, "log file open error raises a DB-API error that says "
              "the rows are committed",
              isinstance(raised, core.DatabaseError)
              and "committed" in str(raised),
              "%r; logdir %r" % (raised, names))
        usable(label, "connection usable after the log file error", c)
        cur = c.cursor()
        cur.execute("SELECT count(*) FROM SW345_T")
        n = cur.fetchall()[0][0]
        check(label, "the server committed 2 rows", n == 2, n)
    finally:
        try:
            c.cursor().execute("DROP TABLE SW345_T IF EXISTS")
        finally:
            c.close()
            shutil.rmtree(tmp, ignore_errors=True)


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
