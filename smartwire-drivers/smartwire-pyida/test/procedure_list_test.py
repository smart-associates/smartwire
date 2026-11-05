"""Offline: a list parameter of a stored procedure keeps its values (issue #13).

Upstream wrote " ".join(str(value)): the characters of the repr of the list,
so ["A", "B"] became  [ ' A ' ,   ' B ' ] . A stub connection records the
CALL statement. No appliance is necessary.

Run: python3 test/procedure_list_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida.base import IdaDataBase  # noqa: E402

FAILURES = []


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s:\n    got      %r\n    expected %r" % (label, got, expected))


def database(netezza):
    db = object.__new__(IdaDataBase)
    db.calls = []
    db._is_netezza_system = lambda: netezza
    db._prepare_and_execute = lambda call, *a, **k: db.calls.append(call)
    return db


def test_upstream_text():
    # Before: the text upstream wrote for ["A", "B"].
    old = " ".join(str(["A", "B"]))
    check("upstream text", old, "[ ' A ' ,   ' B ' ]")


def test_netezza_list():
    db = database(True)
    db._call_stored_procedure("QUANTILE", intable="T", quantiles=["0.25", "0.5", 0.75])
    check("netezza list", db.calls,
          ["CALL NZA..QUANTILE('intable=T,quantiles=\"0.25;0.5;0.75\"')"])


def test_db2_list():
    db = database(False)
    db._call_stored_procedure("X", incolumn=["A", "B"])
    check("db2 list", db.calls, ["CALL IDAX.X('incolumn=\"A;B\"')"])


def test_quote_in_value_is_one_literal():
    db = database(True)
    db._call_stored_procedure("X", incolumn=["it's", "B"])
    check("quote", db.calls, ["CALL NZA..X('incolumn=\"it''s;B\"')"])


def test_refused_values():
    for bad in (["a;b"], ["a,b"], ['a"b'], [""], []):
        db = database(True)
        try:
            db._call_stored_procedure("X", incolumn=bad)
        except ValueError:
            check("refused %r: nothing sent" % (bad,), db.calls, [])
        else:
            FAILURES.append("list %r was accepted" % (bad,))


if __name__ == "__main__":
    for test in (test_upstream_text, test_netezza_list, test_db2_list,
                 test_quote_in_value_is_one_literal, test_refused_values):
        try:
            test()
        except Exception as exc:
            FAILURES.append("%s raised %s: %s" % (test.__name__, type(exc).__name__, exc))
    if FAILURES:
        print("FAILED (%d):" % len(FAILURES))
        for f in FAILURES:
            print(" - " + f)
        sys.exit(1)
    print("procedure_list_test: all passed")
