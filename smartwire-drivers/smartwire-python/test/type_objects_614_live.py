"""Live: the PEP 249 type objects match the real type codes (#614).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes the table SW614_T and drops it at the end.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []
COLS = [("BI", "byteint", "NUMBER"), ("SI", "smallint", "NUMBER"),
        ("I", "int", "NUMBER"), ("B", "bigint", "NUMBER"),
        ("N", "numeric(10,2)", "NUMBER"), ("R", "real", "NUMBER"),
        ("F", "double precision", "NUMBER"), ("CH", "char(3)", "STRING"),
        ("V", "varchar(5)", "STRING"), ("NC", "nchar(3)", "STRING"),
        ("NV", "nvarchar(4)", "STRING"), ("D", "date", "DATETIME"),
        ("T", "time", "DATETIME"), ("TZ", "timetz", "DATETIME"),
        ("TS", "timestamp", "DATETIME"), ("IV", "interval", "DATETIME"),
        ("VB", "varbinary(4)", "BINARY")]
GROUPS = ("STRING", "NUMBER", "DATETIME", "BINARY")


def run(label, host):
    c = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    c.autocommit = True
    cur = c.cursor()
    try:
        cur.execute("drop table SW614_T if exists")
        cur.execute("create table SW614_T (%s)"
                    % ", ".join("%s %s" % (n, t) for n, t, _ in COLS))
        cur.execute("select * from SW614_T")
        for (name, typ, group), d in zip(COLS, cur.description):
            hits = [g for g in GROUPS if d[1] == getattr(smartwire, g)]
            ok = hits == [group]
            print("%s %s %-16s %5d %s" % ("ok  " if ok else "FAIL", label,
                                          typ, d[1], hits))
            if not ok:
                FAILS.append((label, typ))
    finally:
        cur.execute("drop table SW614_T if exists")
        c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, h in enumerate(hosts, 1):
        try:
            run("host%d" % i, h)
        except Exception as e:  # noqa: BLE001
            print("FAIL host%d run %s: %s" % (i, type(e).__name__, e))
            FAILS.append(("host%d" % i, "run"))
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
