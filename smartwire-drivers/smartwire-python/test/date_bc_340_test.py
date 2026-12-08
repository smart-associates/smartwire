"""Offline: BC dates and years 1-99 decode right (issue #340).

Runs the real decoders of both query paths. No appliance is necessary.
Run: python3 test/date_bc_340_test.py
"""
import datetime
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

J2000 = core.date2j(2000, 1, 1)


def days(y, m, d):
    # Astronomical year: 0 = 1 BC, -43 = 44 BC.
    return core.date2j(y, m, d) - J2000


def test_text_path_bc_raises():
    for text in ("0044-03-15 BC", "0001-01-01 BC"):
        try:
            got = core._date_text_in(text)
        except core.DataError as exc:
            assert "BC" in str(exc), exc
            continue
        raise AssertionError("%r decoded as %r" % (text, got))
    print("ok   text path: BC DATE raises DataError")


def test_text_path_small_years():
    assert core._date_text_in("0001-01-01") == datetime.date(1, 1, 1)
    assert core._date_text_in("0099-12-31") == datetime.date(99, 12, 31)
    assert core._date_text_in("2024-02-29") == datetime.date(2024, 2, 29)
    print("ok   text path: years 1 and 99 stay years 1 and 99")


def test_table_path_date():
    cases = [((1, 1, 1), "0001-01-01"), ((99, 12, 31), "0099-12-31"),
             ((2024, 2, 29), "2024-02-29"), ((0, 1, 1), "0001-01-01 BC"),
             ((-43, 3, 15), "0044-03-15 BC")]
    for ymd, want in cases:
        got = core._dbos_date_text(days(*ymd))
        assert got == want, (ymd, got, want)
    print("ok   table path: DATE has a 4-digit year and the BC marker")


def test_table_path_timestamp():
    def ts(y, m, d, hh, mi, ss, us):
        return core.timestamp2struct(
            days(y, m, d) * 86400000000
            + ((hh * 60 + mi) * 60 + ss) * 1000000 + us)
    cases = [(ts(1, 1, 1, 0, 0, 0, 0), "0001-01-01 00:00:00.000000"),
             (ts(99, 1, 1, 1, 2, 3, 500000), "0099-01-01 01:02:03.500000"),
             (ts(-43, 3, 15, 10, 0, 0, 0), "0044-03-15 10:00:00.000000 BC"),
             (ts(0, 12, 31, 23, 0, 0, 0), "0001-12-31 23:00:00.000000 BC")]
    for value, want in cases:
        got = core._dbos_timestamp_text(value)
        assert got == want, (value, got, want)
    try:
        core._dbos_timestamp_text(False)
    except core.DataError:
        pass
    else:
        raise AssertionError("timestamp before Julian day 0 did not raise")
    print("ok   table path: TIMESTAMP has a 4-digit year and the BC marker")


if __name__ == "__main__":
    test_text_path_bc_raises()
    test_text_path_small_years()
    test_table_path_date()
    test_table_path_timestamp()
    print("all ok")
