"""Offline: query_params values (issue #476). Runs the real _literal.
Run: python3 test/params_476_test.py
"""
import datetime as dt
import enum
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402


class E(enum.IntEnum):
    A = 1


class F(float):
    def __repr__(self):
        return "F!"


def raises(v, word):
    try:
        sa._literal(v)
    except sa.SmartWireError as e:
        assert word in str(e), str(e)
        return
    raise AssertionError(f"{v!r} must raise")


def main():
    L = sa._literal
    assert L(b"\x01\xff") == "x'01ff'" and L(bytearray(b"ab")) == "x'6162'"
    # dict and list go as JSON text: the airbyte and singer connectors bind
    # JSON object and array record values.
    assert L({"a": 1, "b": None}) == """'{"a": 1, "b": null}'""", L({"a": 1, "b": None})
    assert L([1, "x"]) == """'[1, "x"]'"""
    assert L({"q": "it's"}) == """'{"q": "it''s"}'"""
    assert L({"e": "é"}) == """'{"e": "é"}'"""
    raises({"n": float("nan")}, "JSON")
    raises({1, 2}, "unsupported parameter type set")
    # #406 rule: an aware datetime would lose its offset.
    tz = dt.timezone(dt.timedelta(hours=5))
    raises(dt.datetime(2024, 1, 2, 3, 4, 5, tzinfo=tz), "timezone-aware")
    assert L(dt.datetime(2024, 1, 2, 3, 4, 5)) == "'2024-01-02 03:04:05'"
    # int and float subclasses go as their number, never their repr.
    assert L(E.A) == " 1", L(E.A)
    assert L(F(1.5)) == " CAST('1.5' AS DOUBLE PRECISION)", L(F(1.5))
    assert L(True) == "true" and L(7) == " 7"
    print("all ok")


main()
