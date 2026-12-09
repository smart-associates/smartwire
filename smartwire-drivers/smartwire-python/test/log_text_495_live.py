"""Live: no notice or error text in the DEBUG log (#495).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the procedure SW495_P and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import io
import logging
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

SECRET = "SSN-123-45-6789"
PROC = """CREATE OR REPLACE PROCEDURE SW495_P(VARCHAR(100)) RETURNS INTEGER
LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE s ALIAS FOR $1;
BEGIN
  RAISE NOTICE 'row value %', s;
  IF s = 'boom' THEN RAISE EXCEPTION 'bad value %', s; END IF;
  RETURN 1;
END;
END_PROC"""


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    cur = c.cursor()
    ok = True
    try:
        cur.execute(PROC)
        buf = io.StringIO()
        handler = logging.StreamHandler(buf)
        c.log.addHandler(handler)
        c.log.setLevel(logging.DEBUG)
        cur.execute("CALL SW495_P(?)", (SECRET,))
        notices = list(cur.notices)
        try:
            cur.execute("CALL SW495_P(?)", ("boom",))
        except smartwire.Error:
            pass
        try:
            # A bound value: #343 keeps it out of the SQL log line.
            cur.execute("SELECT ?::int", (SECRET,))
        except smartwire.Error:
            pass
        c.log.removeHandler(handler)
        c.log.setLevel(logging.ERROR)
        log = buf.getvalue()
        for what, good in (
                ("notice clean", notices == ["row value %s" % SECRET]),
                ("no value in log", SECRET not in log and "boom" not in log),
                ("log has metadata", "a notice (" in log
                 and "an error (" in log)):
            print("%s %s %s" % ("ok  " if good else "FAIL", label, what))
            ok = ok and good
    finally:
        cur.execute("DROP PROCEDURE SW495_P(VARCHAR(100))")
        c.close()
    return ok


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    ok = all([run("host%d" % (i + 1), h) for i, h in enumerate(hosts)])
    print("all #495 live checks passed" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
