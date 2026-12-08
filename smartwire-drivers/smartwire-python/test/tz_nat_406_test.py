"""Offline: timezone-aware date and time values and pandas.NaT (issue #406).

Runs the REAL Connection.Prepare. No appliance is necessary.
Run: python3 test/tz_nat_406_test.py
"""
import datetime
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

Q = "INSERT INTO t (id, ts) VALUES (?, ?)"
TZ5 = datetime.timezone(datetime.timedelta(hours=5))


def _prepare(*values, query=Q):
    conn = object.__new__(core.Connection)
    return core.Connection.Prepare(conn, None, query, values)


def test_aware_datetime_refused():
    # NPS TIMESTAMP has no zone. str() dropped the +05:00 offset and the
    # server stored a different instant with no error.
    try:
        sql = _prepare(1, datetime.datetime(2024, 1, 2, 3, 4, 5, tzinfo=TZ5))
    except core.InterfaceError as exc:
        assert "parameter 2" in str(exc) and "timezone" in str(exc), exc
        print("ok   aware datetime refused:", exc)
        return
    raise AssertionError("aware datetime rendered as %r" % sql)


def test_naive_datetime_unchanged():
    sql = _prepare(1, datetime.datetime(2024, 1, 2, 3, 4, 5))
    assert sql.endswith("'2024-01-02 03:04:05')"), sql
    print("ok   naive datetime unchanged")


def test_aware_time_kept_for_timetz():
    # NPS TIMETZ accepts '10:00:00-03:00' (live, both appliances). A TIME
    # column refuses it with a server error, so nothing is lost in silence.
    tz = datetime.timezone(datetime.timedelta(hours=-3))
    sql = _prepare(1, datetime.time(10, 0, 0, tzinfo=tz))
    assert sql.endswith("'10:00:00-03:00')"), sql
    print("ok   aware time keeps its offset for TIMETZ")


def test_pandas_nat_is_null():
    try:
        import pandas as pd
    except ImportError:
        print("skip pandas not installed")
        return
    sql = _prepare(1, pd.NaT)
    assert sql == "INSERT INTO t (id, ts) VALUES ( 1, NULL)", sql
    # An aware pandas Timestamp is a datetime too: it must be refused.
    try:
        _prepare(1, pd.Timestamp("2024-01-02 03:04:05", tz="Asia/Karachi"))
    except core.InterfaceError:
        pass
    else:
        raise AssertionError("aware pandas Timestamp was rendered")
    print("ok   pandas.NaT binds as NULL; aware Timestamp refused")


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            fn()
    print("all passed")
