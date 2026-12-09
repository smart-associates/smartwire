"""Live: cursor.rowcount of a multi-statement text is the total (#635).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The test makes only the table SW635_T and drops it.
Run: python3 test/rowcount_total_635_live.py
Exit codes: 0 = all passed; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
if not hosts:
    print("SMARTWIRE_TEST_HOSTS is not set")
    sys.exit(2)
failed = 0
for host in hosts:
    conn = smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
    conn.autocommit = True
    cur = conn.cursor()
    try:
        cur.execute("drop table SW635_T if exists")
        cur.execute("create table SW635_T(id int, v int) distribute on (id)")
        cur.execute("insert into SW635_T select 1,0 union all select 2,0 "
                    "union all select 3,0; update SW635_T set v=9 where id<3; "
                    "select 1")
        got = cur.rowcount
        cur.execute("select 1; select 2")
        none = cur.rowcount
    finally:
        cur.execute("drop table SW635_T if exists")
        conn.close()
    ok = got == 5 and none == -1
    failed += not ok
    print("%s %s: insert 3 + update 2 + select 1 -> %s (want 5); "
          "selects only -> %s (want -1)"
          % ("ok  " if ok else "FAIL", host.split(".")[0], got, none))
sys.exit(1 if failed else 0)
