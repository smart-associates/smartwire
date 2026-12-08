"""Offline: TIMETZ from a table keeps its seconds and its offset (#375).

Before the fix the table path gave '23:59:59' for '23:59:59+00' (zero
offset dropped), '00:00' for '00:00:00+00' (zero seconds dropped) and
'12:00+05:30'. The literal path (server text) gave '23:59:59+00' and
'12:00:00+05:30'. Both paths now give the server text form (measured on
NPS 7.2 and 11.2). The wire value is microseconds since midnight and the
zone in seconds WEST of UTC. Run: python3 test/timetz_375_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402


def us(h, m, s, f=0):
    return ((h * 60 + m) * 60 + s) * 1000000 + f


# (microseconds, zone seconds west, server text)
CASES = [
    (us(23, 59, 59), 0, "23:59:59+00"),
    (us(0, 0, 0), 0, "00:00:00+00"),
    (us(12, 0, 0), -(5 * 3600 + 1800), "12:00:00+05:30"),
    (us(12, 0, 0), 8 * 3600, "12:00:00-08"),
    (us(12, 0, 0), 5 * 3600 + 1800, "12:00:00-05:30"),
    (us(12, 0, 0), 1800, "12:00:00-00:30"),
    (us(0, 0, 0), 900, "00:00:00-00:15"),
    (us(12, 0, 0, 120000), -3600, "12:00:00.12+01"),
    (us(12, 0, 0, 500000), 0, "12:00:00.5+00"),
    (us(23, 59, 59, 999999), 12 * 3600, "23:59:59.999999-12"),
    (us(10, 11, 12, 345678), -3600, "10:11:12.345678+01"),
    (us(12, 0, 0), -(5 * 3600 + 2700), "12:00:00+05:45"),
]


def test_server_text_form():
    for micro, west, want in CASES:
        got = core.timetz_out_timetzadt(micro, west)
        assert got == want, (micro, west, got, want)


if __name__ == "__main__":
    test_server_text_form()
    print("ok test_server_text_form")
