"""Regression test for #677: a float parameter renders as
CAST('<repr>' AS DOUBLE PRECISION), as JDBC does after #268/#358.

NPS reads a bare number as NUMERIC first. A float with 17 digits and a large
or small exponent failed with "make_const: numeric value out of range".
Pure offline check; _literal needs no connection.

Run: python3 test/float_bind_677_test.py
"""
import os
import re
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from smartwire_async import _literal  # noqa: E402

failures = 0


def check(ok, what):
    global failures
    if not ok:
        print("FAILED", what)
        failures += 1


for v in (sys.float_info.max, sys.float_info.min, 1.2345678901234567e+38, -2.5, 0.1, 0.0):
    got = _literal(v)
    m = re.fullmatch(r" CAST\('([^']+)' AS DOUBLE PRECISION\)", got)
    check(m is not None, "_literal(%r) = %r, want a double cast" % (v, got))
    if m:
        check(float(m.group(1)).hex() == v.hex(), "text %s reads back as %r" % (m.group(1), v))
check(_literal(7) == " 7", "an int stays bare")
check(_literal(True) == "true", "a bool stays true")
sys.exit(1 if failures else 0)
