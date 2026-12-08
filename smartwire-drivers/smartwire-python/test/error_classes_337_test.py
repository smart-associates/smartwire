"""Offline: server errors raise PEP 249 classes with a SQLSTATE (#337).

The server texts are the real NPS 7.2 and 11.2 texts (live probe,
2026-12-09). Runs the real _server_error, Prepare and the rule table.
No appliance is necessary.
Run: python3 test/error_classes_337_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

CASES = [
    ("ERROR:  Column 1 : Field cannot contain null values\n\x00",
     smartwire.IntegrityError, "23502"),
    ("ERROR:  Divide by 0\n\x00", smartwire.DataError, "22012"),
    ("ERROR:  value 'abcdef' too large for column \n\x00",
     smartwire.DataError, "22001"),
    ("ERROR:  dtoi4: integer out of range\n\x00", smartwire.DataError,
     "22003"),
    ("ERROR:  pg_atoi: error in \"x\": can't parse \"x\"\n\x00",
     smartwire.DataError, "22P02"),
    ("ERROR:  Bad date external representation '2024-13-45'\n\x00",
     smartwire.DataError, "22007"),
    ("ERROR:  relation does not exist SWTEST.ADMIN.T\n\x00",
     smartwire.ProgrammingError, "42P01"),
]


def test_classes_and_sqlstate():
    for text, cls, state in CASES:
        exc = core._server_error(text)
        assert isinstance(exc, cls), (text, type(exc))
        # One release of compatibility: old except clauses still work.
        assert isinstance(exc, smartwire.ProgrammingError), type(exc)
        assert exc.sqlstate == state and exc.sqlstate_source == "rule", \
            (text, exc.sqlstate)
        assert "\x00" not in str(exc) and not str(exc).endswith("\n"), \
            repr(str(exc))
    print("ok   %d server texts: class, SQLSTATE, no trailing NUL"
          % len(CASES))


def test_unknown_text_has_no_sqlstate():
    exc = core._server_error("ERROR:  something new\n\x00")
    assert type(exc) is core.ServerProgrammingError, type(exc)
    assert exc.sqlstate is None and exc.sqlstate_source is None
    print("ok   unknown text: ProgrammingError, sqlstate None")


def test_login_failure_is_operational():
    exc = core._server_error(
        "Password authentication failed for user 'X'",
        default="OperationalError", prefix="Error in handshake: ")
    assert isinstance(exc, smartwire.OperationalError), type(exc)
    assert isinstance(exc, smartwire.ProgrammingError)
    assert exc.sqlstate == "28P01", exc.sqlstate
    other = core._server_error("no route", default="OperationalError")
    assert isinstance(other, smartwire.OperationalError), type(other)
    print("ok   failed login: OperationalError 28P01")


def test_rule_row_changes_behaviour():
    row = {"rule_order": 1, "is_active": True, "match": "something new",
           "sqlstate": "22000", "class": "DataError"}
    core.ERROR_RULES.insert(0, row)
    try:
        exc = core._server_error("ERROR:  something new")
        assert isinstance(exc, smartwire.DataError) and exc.rule == 1, exc
        row["is_active"] = False
        exc = core._server_error("ERROR:  something new")
        assert type(exc) is core.ServerProgrammingError, type(exc)
    finally:
        core.ERROR_RULES.remove(row)
    print("ok   a new rule row changes the class; an inactive row does not")


def test_dict_for_qmark_is_programming_error():
    conn = object.__new__(core.Connection)
    try:
        core.Connection.Prepare(conn, None, "SELECT ?, ?", {"a": 1})
    except core.ProgrammingError as exc:
        assert "dict" in str(exc), exc
    else:
        raise AssertionError("no error for a dict")
    print("ok   a dict for '?' placeholders: ProgrammingError")


if __name__ == "__main__":
    test_classes_and_sqlstate()
    test_unknown_text_has_no_sqlstate()
    test_login_failure_is_operational()
    test_rule_row_changes_behaviour()
    test_dict_for_qmark_is_programming_error()
    print("all ok")
