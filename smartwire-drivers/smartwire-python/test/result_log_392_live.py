"""Live: the DEBUG log never shows result values (#392).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW392_T and drops it.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import io
import logging
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

SECRETS = ["Tok3n-s3cret-392", "Ch4r-s3cret", "N7ar-s3cret", "918273645",
           "5551234.75"]
FAILS = []


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    c.autocommit = True
    buf = io.StringIO()
    handler = logging.StreamHandler(buf)
    c.log.addHandler(handler)
    c.log.setLevel(logging.DEBUG)
    cur = c.cursor()
    try:
        cur.execute("DROP TABLE SW392_T IF EXISTS")
        cur.execute("CREATE TABLE SW392_T (a VARCHAR(30), b CHAR(12), "
                    "c NVARCHAR(20), d INT, e NUMERIC(12,2))")
        cur.execute("INSERT INTO SW392_T VALUES ('%s','%s','%s',%s,%s)"
                    % tuple(SECRETS))
        cur.execute("SELECT a, b, c, d, e FROM SW392_T")
        row = cur.fetchall()[0]
        check = [row[0], row[1].strip(), row[2], str(row[3]), str(row[4])]
        ok = check == SECRETS
        print("%s %s result unchanged %r" % ("ok  " if ok else "FAIL", label,
                                             check))
        if not ok:
            FAILS.append((label, "result"))
        log = buf.getvalue()
        # The SQL text of the INSERT is logged (it is the application's own
        # statement); the result records and field lines are not.
        field_lines = [l for l in log.splitlines()
                       if l.startswith("field=") or "Actual message" in l]
        leaked = [s for s in SECRETS for l in field_lines if s in l]
        ok = bool(field_lines) and not leaked
        print("%s %s %d result log lines, leaked=%r" % (
            "ok  " if ok else "FAIL", label, len(field_lines), leaked))
        if not ok:
            FAILS.append((label, "log"))
    finally:
        c.log.removeHandler(handler)
        cur.execute("DROP TABLE SW392_T IF EXISTS")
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
