"""Regression test for issue #4: a parameter value containing an embedded
NUL byte must be REJECTED by `_literal`, not silently rendered into the SQL
text. The simple-query wire frame is a single NUL-terminated string, so an
embedded NUL in a value would truncate the rendered query on the wire --
dropping the closing quote and anything after it, including a trailing
security predicate an application relies on for authorization.

Follows this project's plain-script test convention (no pytest dependency).
_literal needs no connection, so this is a pure offline check.

Run: python3 test/literal_nul_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from smartwire_async import _literal, SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def main():
    try:
        _literal("evil\0 OR 1=1")
        raise AssertionError("FAILED: embedded NUL must be rejected")
    except SmartWireError as e:
        check("NUL" in str(e), f"error message should mention NUL, got: {e}")

    check(_literal("o'brien; DROP TABLE x--") == "'o''brien; DROP TABLE x--'",
          "ordinary quote-doubling must still work")
    check(_literal(None) == "NULL", "None must render as NULL")
    # (#46) numbers render with a leading space: "100-?" with -1 cannot form "--"
    check(_literal(-1) == " -1" and _literal(2.5) == " CAST('2.5' AS DOUBLE PRECISION)", "numbers need a leading space")
    check("--" not in "100-" + _literal(-1), "100-? with -1 must not form --")
    try:
        _literal(float("nan"))
        check(False, "NaN must be refused")
    except SmartWireError:
        pass

    print(f"[OK] literal_nul_test: {checks} checks passed")


if __name__ == "__main__":
    main()
