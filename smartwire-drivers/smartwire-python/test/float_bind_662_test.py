"""Offline: a float parameter renders as CAST('<repr>' AS DOUBLE PRECISION)
(#662), as JDBC does after #268 and #358.

NPS reads a bare number literal as a NUMERIC constant first. A float with
17 digits and a large or small exponent has more than 38 digits in plain
form, and NPS refused it: "make_const: numeric value out of range". The
quoted text in a cast goes to the float8 input function, which reads it
exactly. A numpy.float32 renders as its exact double value, which every
REAL column stores without a change.

Runs the REAL Connection.Prepare. No appliance is necessary.
Run: python3 test/float_bind_662_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire import core  # noqa: E402

Q = "INSERT INTO t VALUES (1, ?)"


def _prepare(value, query=Q):
    conn = object.__new__(core.Connection)
    return core.Connection.Prepare(conn, None, query, (value,))


def _cast(text):
    return Q.replace("?", " CAST('%s' AS DOUBLE PRECISION)" % text)


VALUES = [0.30000000000000004, 1.2345678901234567e+22, 1e+300, 1e+39,
          1.2345678901234567e+38, 1.2345678901234567e+100,
          sys.float_info.max, sys.float_info.min, 5e-324, -2.5, 0.0, -0.0]


def test_float_renders_as_exact_double_cast():
    for v in VALUES:
        sql = _prepare(v)
        assert sql == _cast(repr(v)), (v, sql)
        # The text in the cast reads back bit for bit.
        inner = sql.split("'")[1]
        assert float(inner).hex() == v.hex(), (v, inner)
    print("ok   each float renders as CAST('<repr>' AS DOUBLE PRECISION)")


def test_no_comment_after_minus():
    sql = _prepare(-1.5, "DELETE FROM a WHERE b > 100-?")
    assert sql == ("DELETE FROM a WHERE b > 100- "
                   "CAST('-1.5' AS DOUBLE PRECISION)"), sql
    assert "--" not in sql
    print("ok   100-? with -1.5 forms no -- comment")


def test_numpy_floats():
    try:
        import numpy as np
    except ImportError:
        print("skip numpy: not installed")
        return
    assert _prepare(np.float64(1.7976931348623157e+308)) == \
        _cast("1.7976931348623157e+308")
    f32 = np.float32(3.4e38)
    assert _prepare(f32) == _cast(repr(float(f32))), _prepare(f32)
    assert float(repr(float(f32))) == float(f32)
    print("ok   numpy float64 and float32 render as the exact double")


def test_non_finite_refused():
    for bad in (float("nan"), float("inf"), float("-inf")):
        try:
            _prepare(bad)
        except core.InterfaceError:
            continue
        raise AssertionError("%r was not refused" % bad)
    print("ok   nan and infinity are refused")


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                failed += 1
                print("FAIL %s: %r" % (name, exc))
    if failed:
        sys.exit(1)
    print("all #662 tests passed")
