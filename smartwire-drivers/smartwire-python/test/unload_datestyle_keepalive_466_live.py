"""Live: #488 SET DATESTYLE refused, #466 unload replaces the file and a
relative name lands in local_data_dir, #450 tcp_keepalive='no' connects.

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-40s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def run(label, host, tmp):
    conn = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        timeout=30, local_data_dir=tmp, tcp_keepalive="no")
    conn.autocommit = True
    cur = conn.cursor()
    try:
        cur.execute("SET DATESTYLE TO 'GERMAN'")
        check(label, "SET DATESTYLE refused", False, "no error")
    except smartwire.NotSupportedError as e:
        check(label, "SET DATESTYLE refused", "DATESTYLE" in str(e))
    cur.execute("SELECT DATE '2024-03-04'")
    v = cur.fetchone()[0]
    check(label, "date still typed after refusal",
          v == datetime.date(2024, 3, 4), repr(v))
    t = "SW466_PY"
    cur.execute("SELECT count(*) FROM _v_table WHERE tablename='%s'" % t)
    if cur.fetchone()[0]:
        cur.execute("DROP TABLE " + t)
    cur.execute("CREATE TABLE %s (i int, v varchar(20)) DISTRIBUTE ON RANDOM"
                % t)
    try:
        for row in ("1,'a'", "2,null", "3,'c,d'"):
            cur.execute("INSERT INTO %s VALUES (%s)" % (t, row))
        for name in ("rel.txt", os.path.join(tmp, "abs.txt")):
            for _ in range(2):
                cur.execute("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE "
                            "'odbc' DELIMITER '|' NULLVALUE 'NULL') AS "
                            "SELECT * FROM %s" % (name, t))
            path = os.path.join(tmp, os.path.basename(name))
            n = len(open(path).read().splitlines()) if os.path.exists(path) \
                else -1
            check(label, "two unloads to %s give 3 lines" % os.path.basename(
                name), n == 3, "lines=%d" % n)
    finally:
        cur.execute("DROP TABLE " + t)
    conn.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SKIP: SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, host in enumerate(hosts):
        with tempfile.TemporaryDirectory() as tmp:
            run("host%d" % (i + 1), host, tmp)
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
