"""Live: #862 a failed unload removes the file that it created, so that the
same unload succeeds after the data is fixed.

The server refuses a row whose text holds the delimiter (no escape char).
Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-44s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def run(label, host, tmp):
    t = "T862_PY"
    path = os.path.join(tmp, "out.txt")
    unload = ("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' "
              "DELIMITER '|') AS SELECT * FROM %s" % (path, t))
    conn = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        timeout=60)
    conn.autocommit = True
    cur = conn.cursor()
    cur.execute("SELECT count(*) FROM _v_table WHERE tablename='%s'" % t)
    if cur.fetchone()[0]:
        cur.execute("DROP TABLE " + t)
    cur.execute("CREATE TABLE %s (i int, s varchar(10)) DISTRIBUTE ON RANDOM"
                % t)
    try:
        cur.execute("INSERT INTO %s VALUES (1, 'a|b')" % t)
        try:
            cur.execute(unload)
            err = None
        except smartwire.Error as exc:
            err = str(exc)
        check(label, "the server refuses the row", err is not None,
              (err or "")[:90])
        check(label, "no file stays after the failure",
              not os.path.lexists(path))
        cur.execute("UPDATE %s SET s = 'ab'" % t)
        try:
            cur.execute(unload)
            err = None
        except smartwire.Error as exc:
            err = str(exc)
        check(label, "the retry succeeds", err is None, err or "")
        ok = os.path.exists(path) and open(path).read().strip() == "1|ab"
        check(label, "the retry wrote the row", ok)
    finally:
        cur.execute("DROP TABLE " + t)
        conn.close()
        if os.path.lexists(path):
            os.remove(path)


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SKIP: SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for n, host in enumerate(hosts, 1):
        with tempfile.TemporaryDirectory() as tmp:
            run("host%d" % n, host, tmp)
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
