"""Offline: an Interval column must give datetime.timedelta (issue #679).

NPS sends an interval as text ('3 days 04:00:00'). The dialect had no result
processor, so the column gave a str and date arithmetic raised TypeError.

Run: python3 test/interval_read_679_test.py
"""
import datetime
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy import base  # noqa: E402
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402

TD = datetime.timedelta
dialect = NetezzaDialect_smartwire()
CASES = {
    "3 days 04:00:00": TD(days=3, hours=4),
    "-3 days -04:00:00": TD(days=-3, hours=-4),
    "-2 days -20:00:00": TD(days=-2, hours=-20),
    "3 days -04:00:00": TD(days=3, hours=-4),
    "14 days": TD(days=14),
    "-1 days": TD(days=-1),
    "00:00:00": TD(0),
    "00:00:00.25": TD(milliseconds=250),
    "-00:00:01.5": TD(seconds=-1.5),
    "1 day 04:05:06.789": TD(days=1, hours=4, minutes=5, seconds=6, milliseconds=789),
    "100:00:00": TD(hours=100),
}
for column_type in (sa.Interval(), base.INTERVAL()):
    proc = column_type.dialect_impl(dialect).result_processor(dialect, 1186)
    assert proc is not None, "an interval column has no result processor"
    assert proc(None) is None
    for text, want in CASES.items():
        got = proc(text)
        assert isinstance(got, TD) and got == want, (text, got, want)
    assert proc(TD(days=2)) == TD(days=2)  # a driver that gives timedelta
    # A year or a month has no fixed length: an error, not a guess.
    for text in ("1 year 2 mons", "-1 mon", "nonsense"):
        try:
            proc(text)
        except ValueError:
            pass
        else:
            raise AssertionError("%r must raise ValueError" % text)
print("ok")
