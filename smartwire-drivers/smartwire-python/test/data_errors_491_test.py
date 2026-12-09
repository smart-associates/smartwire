"""Offline: integer overflow, precision range, log of a negative number and
a NaN result raise DataError with a SQLSTATE (#491).

The texts are the real NPS 7.2 and 11.2 texts (live probe, #491). Before
the fix error-rules.json had no row for them, so they raised
ProgrammingError with no SQLSTATE. Runs the real _server_error and the
rule table. Run: python3 test/data_errors_491_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

CASES = [
    ("ERROR:  overflow in 64 bit arithmetic\n\x00", "22003"),
    ("ERROR:  overflow in 32 bit arithmetic\n\x00", "22003"),
    ("ERROR:  overflow in 16 bit arithmetic\n\x00", "22003"),
    ("ERROR:  overflow in 8 bit arithmetic\n\x00", "22003"),
    ("ERROR:  40: Precision range error\n\x00", "22003"),
    ("ERROR:  can't take log of a negative number\n\x00", "2201E"),
    ("ERROR:  0 : Float8 result is a NaN\n\x00", "22000"),
    # The neighbour rows keep their state.
    ("ERROR:  can't take log of zero\n\x00", "2201E"),
    ("ERROR:  Numeric overflow.  Value does not fit in a numeric(3,0)\n\x00",
     "22003"),
]


def main():
    fails = 0
    for text, state in CASES:
        exc = core._server_error(text)
        ok = (isinstance(exc, smartwire.DataError)
              and getattr(exc, "sqlstate", None) == state
              and getattr(exc, "sqlstate_source", None) == "rule")
        fails += not ok
        print("%s %-50r %s %s" % ("ok  " if ok else "FAIL", text.strip(),
                                 type(exc).__name__,
                                 getattr(exc, "sqlstate", None)))
    print("FAILED: %d" % fails if fails else "all ok")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
