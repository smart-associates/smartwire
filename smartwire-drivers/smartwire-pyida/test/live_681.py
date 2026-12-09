"""Live test of #681 in smartwire-pyida: IdaSeries.min() and max().

Environment (no lab address or password is in the repository):
    SMARTWIRE_TEST_HOSTS     comma-separated NPS hosts
    SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB        default SWTEST;  SMARTWIRE_TEST_PORT default 5480

Run on pandas 2 and on pandas 3: python3 test/live_681.py
Test table SW681_A: dropped at the end. Every warning is an error.
Exit codes: 0 = all passed, 1 = a check failed, 2 = a variable is missing.
"""
import os
import sys
import warnings

sys.path.insert(0, os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import pandas as pd  # noqa: E402
from smartwire_pyida.base import IdaDataBase  # noqa: E402
from smartwire_pyida.frame import IdaDataFrame  # noqa: E402
from smartwire_pyida.series import IdaSeries  # noqa: E402

HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
if not (HOSTS and USER and PASSWORD):
    print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD")
    sys.exit(2)
failed = 0


def check(name, got, want):
    global failed
    ok = got == want
    failed += not ok
    print("PASS %s" % name if ok else "FAIL %s: got %r want %r" % (name, got, want))


def run(host):
    db = IdaDataBase({"host": host, "port": PORT, "database": DB,
                      "user": USER, "password": PASSWORD}, autocommit=True)
    try:
        db.ida_query("DROP TABLE SW681_A IF EXISTS")
        db.ida_query("CREATE TABLE SW681_A (ID INT, X FLOAT)")
        db.ida_query("INSERT INTO SW681_A SELECT 1,1.5 UNION ALL SELECT 2,4.0 "
                     "UNION ALL SELECT 3,NULL")
        s = IdaDataFrame(db, "SW681_A")["X"]
        check("is an IdaSeries", isinstance(s, IdaSeries), True)
        with warnings.catch_warnings():
            warnings.simplefilter("error")
            check("series min", s.min(), 1.5)
            check("series max", s.max(), 4.0)
    finally:
        try:
            db.ida_query("DROP TABLE SW681_A IF EXISTS")
        except Exception as e:
            print("WARN drop SW681_A: %r" % (e,))
        db.close()


print("pandas", pd.__version__)
for n, h in enumerate(HOSTS, 1):
    print("host %d" % n)
    run(h)
sys.exit(1 if failed else 0)
