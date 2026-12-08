"""Offline: a negative INTERVAL from a table keeps its sign (#489).

The table path decodes the server's (microseconds, months) pair in
core.IntervalToText. Before the fix the month and time parts were split
with a floor division, so -3 months read as '9 mons'. The expected texts
are the server's own text (iv::varchar) measured on NPS 7.2 and 11.2.
No appliance is necessary. Run: python3 test/interval_sign_489_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire import core  # noqa: E402

US = 1000000
HOUR = 3600 * US
DAY = 24 * HOUR

# (microseconds, months, server text)
CASES = [
    (0, -3, "-3 mons"),
    (0, -10, "-10 mons"),
    (0, -14, "-1 year -2 mons"),
    (-DAY - HOUR, -1, "-1 mon -1 day -01:00:00"),
    (-US, 0, "-00:00:01"),
    (-1, 0, "-00:00:00.000001"),
    (HOUR, 0, "01:00:00"),
    (DAY + 2 * HOUR + 3 * 60 * US + 4 * US + 500000, 0, "1 day 02:03:04.5"),
    (DAY, -1, "-1 mon +1 day"),
    (3 * DAY, 14, "1 year 2 mons 3 days"),
    (0, 0, "00:00:00"),
    (-23 * HOUR, 0, "-23:00:00"),
    (DAY + HOUR, 0, "1 day 01:00:00"),
    (-DAY - HOUR, 0, "-1 day -01:00:00"),
    (0, 1, "1 mon"),
    (0, -12, "-1 year"),
    (-2 * DAY, 0, "-2 days"),
]


def main():
    fails = 0
    for us, months, want in CASES:
        got = core.IntervalToText(us, months)
        ok = got == want
        fails += not ok
        print("%s %r %r -> %r (want %r)" % ("ok  " if ok else "FAIL",
                                             us, months, got, want))
    print("FAILED: %d" % fails if fails else "all ok")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
