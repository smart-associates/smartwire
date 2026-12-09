"""Offline: numpy and pandas time values bind as typed literals (#613).

numpy.timedelta64 is a numpy integer, so the render took the number path:
a value in nanoseconds bound as a bare integer (silent wrong data), and the
other units raised a raw TypeError. numpy.datetime64 was refused. This test
runs the REAL Connection.Prepare. No appliance is necessary. numpy and
pandas must be installed: the test fails when they are missing.
Run: python3 test/numpy_time_613_test.py
"""
import os
import sys

import numpy as np
import pandas as pd

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

td64, dt64 = np.timedelta64, np.datetime64
CASES = [
    (td64(5, "s"), "interval '0 days 00:00:05'"),
    (td64(-90, "m"), "interval '0 days -01:30:00'"),
    (td64(3, "D"), "interval '3 days 00:00:00'"),
    (td64(2, "W"), "interval '14 days 00:00:00'"),
    (td64(1500, "us"), "interval '0 days 00:00:00.001500'"),
    (td64(7000, "ns"), "interval '0 days 00:00:00.000007'"),
    (td64(90000, "ms"), "interval '0 days 00:01:30'"),
    (td64(25, "h"), "interval '1 days 01:00:00'"),
    (td64("NaT"), "NULL"),
    (dt64("2024-01-02T03:04:05"), "'2024-01-02 03:04:05'"),
    (dt64("2024-01-02T03:04:05.123456000"), "'2024-01-02 03:04:05.123456'"),
    (dt64("2024-01-02"), "'2024-01-02'"),
    (dt64("2024-03"), "'2024-03-01'"),
    (dt64("NaT"), "NULL"),
    (pd.Timedelta("1h"), "interval '0 days 01:00:00'"),
    (pd.Timedelta(microseconds=-3), "interval '0 days -00:00:00.000003'"),
    (pd.NaT, "NULL"),
]
# Values that would lose data or have no fixed length: InterfaceError.
REFUSED = [
    td64(5, "ns"),            # 5 ns is below the 1 us INTERVAL precision
    pd.Timedelta(nanoseconds=5),
    td64(1, "M"),             # a month has no fixed length in numpy
    td64(1, "Y"),
    dt64("2024-01-02T03:04:05.000000001"),
]


def main():
    fails = 0
    conn = object.__new__(core.Connection)
    for value, want in CASES:
        try:
            got = core.Connection.Prepare(conn, None, "INSERT INTO t VALUES (?)", (value,))
        except Exception as e:  # noqa: BLE001
            got = "%s.%s: %s" % (type(e).__module__, type(e).__name__, e)
        ok = got == "INSERT INTO t VALUES (" + want + ")"
        fails += not ok
        print("%s %r -> %r" % ("ok  " if ok else "FAIL", value, got))
    for value in REFUSED:
        try:
            got = core.Connection.Prepare(conn, None, "INSERT INTO t VALUES (?)", (value,))
            ok = False
        except core.InterfaceError as e:
            got, ok = "InterfaceError: %s" % e, True
        except Exception as e:  # noqa: BLE001
            got, ok = "%s.%s: %s" % (type(e).__module__, type(e).__name__, e), False
        fails += not ok
        print("%s refuse %r -> %s" % ("ok  " if ok else "FAIL", value, got))
    print("FAILED: %d" % fails if fails else "all ok")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
