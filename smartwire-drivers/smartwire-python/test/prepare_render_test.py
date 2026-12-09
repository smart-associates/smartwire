"""Offline: Prepare puts only numbers and booleans into SQL bare (issue #38).

Runs the REAL Connection.Prepare. No appliance is necessary.
Run: python3 test/prepare_render_test.py
"""
import datetime
import decimal
import enum
import os
import pathlib
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

Q = "DELETE FROM orders WHERE id = ? AND owner_id = 42"


def _prepare(value, query=Q):
    conn = object.__new__(core.Connection)
    return core.Connection.Prepare(conn, None, query, (value,))


class Colour(enum.Enum):
    RED = "0 OR 1=1 --"


def test_unknown_types_refused():
    for value in (pathlib.PurePosixPath("0 OR 1=1 --"), Colour.RED,
                  ["0 OR 1=1 --"], ("0 OR 1=1 --",), object()):
        try:
            sql = _prepare(value)
        except core.InterfaceError as exc:
            assert "unsupported parameter type" in str(exc), exc
            continue
        raise AssertionError("%r rendered as %r" % (value, sql))
    print("ok   Path, enum, list, tuple, object: refused")


def test_numbers_and_bools_bare():
    # A number renders with a leading space (#46); bool as true/false.
    cases = [(7, " 7"), (-3, " -3"), (1.5, " CAST('1.5' AS DOUBLE PRECISION)"),  # #662
             (decimal.Decimal("12.50"), " 12.50"),
             (True, "true"), (False, "false")]
    for value, want in cases:
        assert _prepare(value) == Q.replace("?", want), (value, _prepare(value))
    print("ok   int, float, Decimal with a leading space; bool as true/false")


def test_negative_number_cannot_form_comment():
    sql = _prepare(-1, "DELETE FROM a WHERE b > 100-? AND owner_id = 42")
    assert "--" not in sql, sql
    print("ok   100-? with -1 does not form a -- comment:", sql)


def test_numpy_scalars_and_non_finite():
    try:
        import numpy as np
    except ImportError:
        print("skip numpy scalars: numpy not installed")
    else:
        assert _prepare(np.int64(-4)) == Q.replace("?", " -4")
        assert _prepare(np.float64(2.5)) == Q.replace(
            "?", " CAST('2.5' AS DOUBLE PRECISION)")  # #662
        assert _prepare(np.bool_(True)) == Q.replace("?", "true")
        print("ok   numpy int64, float64 and bool_ accepted")
    for bad in (float("nan"), float("inf"), decimal.Decimal("NaN")):
        try:
            _prepare(bad)
        except core.InterfaceError:
            pass
        else:
            raise AssertionError("non-finite %r must be refused" % bad)
    print("ok   NaN and infinity refused")


def test_text_types_still_quoted():
    assert _prepare("O'Brien") == Q.replace("?", "'O''Brien'")
    assert _prepare(datetime.date(2026, 1, 2)) == Q.replace("?", "'2026-01-02'")
    assert _prepare(None) == Q.replace("?", "NULL")
    assert _prepare(b"\x27\x00") == Q.replace("?", "x'2700'")
    print("ok   str, date, None, bytes unchanged")


if __name__ == "__main__":
    test_unknown_types_refused()
    test_numbers_and_bools_bare()
    test_negative_number_cannot_form_comment()
    test_numpy_scalars_and_non_finite()
    test_text_types_still_quoted()
    print("all prepare render tests passed")
