"""Offline: timedelta, Interval, PGJson, PGJsonb, PGEnum and PGTsvector bind
as parameters (#492).

Before the fix the render allow-list (#38) refused each of them, so the
exported classes were dead public API. The INTERVAL literals use days for
the time part: live, NPS refuses an hour field of 2562047788. Runs the
REAL Connection.Prepare. No appliance is necessary.
Run: python3 test/param_types_492_test.py
"""
import datetime
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

td = datetime.timedelta
CASES = [
    (td(days=-1, seconds=5), "interval '0 days -23:59:55'"),
    (td(seconds=1), "interval '0 days 00:00:01'"),
    (td(0), "interval '0 days 00:00:00'"),
    (td(days=2, hours=3, microseconds=7), "interval '2 days 03:00:00.000007'"),
    (td(days=-2, hours=-3), "interval '-2 days -03:00:00'"),
    (td(microseconds=-1), "interval '0 days -00:00:00.000001'"),
    (smartwire.Interval(microseconds=1000000, days=2, months=-3),
     "interval '-3 mons 2 days 00:00:01'"),
    (smartwire.Interval(microseconds=-90000000000, days=0, months=0),
     "interval '0 mons -1 days -01:00:00'"),
    (smartwire.PGJson({"a": "O'Brien"}), "'{\"a\": \"O''Brien\"}'"),
    (smartwire.PGJsonb([1, 2]), "'[1, 2]'"),
    (smartwire.PGEnum("it's"), "'it''s'"),
    (smartwire.PGTsvector("a b"), "'a b'"),
]


def main():
    fails = 0
    conn = object.__new__(core.Connection)
    for value, want in CASES:
        try:
            got = core.Connection.Prepare(conn, None, "INSERT INTO t VALUES (?)", (value,))
        except Exception as e:  # noqa: BLE001
            got = "%s: %s" % (type(e).__name__, e)
        ok = got == "INSERT INTO t VALUES (" + want + ")"
        fails += not ok
        print("%s %r -> %r" % ("ok  " if ok else "FAIL", value, got))
    # A NUL byte in an enum text is refused, as for str (no truncation).
    try:
        core.Connection.Prepare(conn, None, "INSERT INTO t VALUES (?)",
                                (smartwire.PGEnum("a\x00b"),))
        fails += 1
        print("FAIL PGEnum with a NUL byte rendered")
    except core.InterfaceError:
        print("ok   PGEnum with a NUL byte refused")
    print("FAILED: %d" % fails if fails else "all ok")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
