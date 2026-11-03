"""Offline: the upload path writes each value and column type correctly.

Checks utils.sql_literal (one SQL literal per value) and _column_datatype
(the column type of a new table) from smartwire_pyida/base.py, under whichever pandas
is installed. Run it once with pandas 2 and once with pandas 3: pandas 3
changed the dtype of text and dates, which is what broke every upload.

No appliance is necessary. Run: python3 test/upload_test.py
"""
import datetime
import decimal
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import numpy as np  # noqa: E402
import pandas as pd  # noqa: E402
from smartwire_pyida.base import _column_datatype  # noqa: E402
from smartwire_pyida.utils import sql_literal as _sql_literal  # noqa: E402

FAILURES = []


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s: got %r, expected %r" % (label, got, expected))


def test_strings_are_quoted_and_backslashes_kept():
    # Upstream stored C:\temp as C:'temp (each backslash became an apostrophe).
    check("backslash", _sql_literal("C:\\temp"), "'C:\\temp'")
    check("apostrophe", _sql_literal("O'Brien"), "'O''Brien'")
    check("both", _sql_literal("a\\'b"), "'a\\''b'")
    check("unicode", _sql_literal("€uro"), "'€uro'")
    check("empty", _sql_literal(""), "''")


def test_values_that_are_not_numbers_cannot_run_as_sql():
    # Upstream put each value that was not a str, bool or datetime into the
    # SQL unquoted, so the str() of such a value ran as SQL.
    class Hostile(object):
        def __str__(self):
            return "1); DROP TABLE T; --"

    check("object", _sql_literal(Hostile()), "'1); DROP TABLE T; --'")
    check("decimal", _sql_literal(decimal.Decimal("1.50")), "'1.50'")
    # str(b"x'y") is b"x'y" (Python picks double quotes around an apostrophe).
    check("bytes", _sql_literal(b"x'y"), "'b\"x''y\"'")
    check("list", _sql_literal([1, "a'"]), "'[1, \"a''\"]'")


def test_numbers_are_digits_only():
    check("int", _sql_literal(42), "42")
    check("negative", _sql_literal(-7), "-7")
    check("np.int64", _sql_literal(np.int64(2 ** 40)), str(2 ** 40))
    check("np.uint8", _sql_literal(np.uint8(200)), "200")
    check("float", _sql_literal(0.1), "0.1")
    check("np.float32", _sql_literal(np.float32(1.5)), "1.5")
    check("exponent", _sql_literal(1e-300), "1e-300")
    check("+inf", _sql_literal(float("inf")), "'Infinity'::DOUBLE")
    check("-inf", _sql_literal(np.float64("-inf")), "'-Infinity'::DOUBLE")


def test_missing_values_are_null():
    for label, value in [("None", None), ("nan", float("nan")),
                         ("np.nan", np.nan), ("NaT", pd.NaT), ("NA", pd.NA)]:
        check(label, _sql_literal(value), "NULL")


def test_booleans():
    # np.bool_ is not a bool: upstream wrote it unquoted.
    for value in (True, np.bool_(True)):
        check("%r smallint" % value, _sql_literal(value, True), "1")
        check("%r text" % value, _sql_literal(value, False), "'True'")
    check("False smallint", _sql_literal(np.bool_(False), True), "0")


def test_dates_are_quoted():
    check("datetime", _sql_literal(datetime.datetime(2026, 10, 8, 12, 30)),
          "'2026-10-08 12:30:00'")
    check("Timestamp", _sql_literal(pd.Timestamp("2026-10-08 12:30")),
          "'2026-10-08 12:30:00'")
    check("date", _sql_literal(datetime.date(2026, 10, 8)), "'2026-10-08'")


def test_nul_is_refused():
    try:
        _sql_literal("a\x00b")
    except ValueError:
        return
    FAILURES.append("NUL: no ValueError")


def test_column_types():
    frame = pd.DataFrame({
        "text": ["a", "b", None],
        "text_cat": pd.Series(["x", "y", "x"], dtype="category"),
        "flag": [True, False, True],
        "flag_nullable": pd.Series([True, None, False], dtype="boolean"),
        "flag_object": pd.Series([True, 0, 1], dtype=object),
        "small": [1, 2, 3],
        "small16": pd.Series([1, 2, 3], dtype="int16"),
        "unsigned": pd.Series([1, 2, 3], dtype="uint32"),
        "nullable_int": pd.Series([1, None, 3], dtype="Int64"),
        "big_positive": [1, 2, 3_000_000_000],
        # Upstream checked only abs(max): this chose INT and overflowed.
        "big_negative": [-3_000_000_000, 1, 2],
        "real": [0.5, 1.5, None],
        "when": pd.to_datetime(["2026-10-08", "2026-10-09", None]),
        "when_us": pd.Series(pd.to_datetime(["2026-10-08"] * 3)).astype(
            "datetime64[us]"),
        "when_tz": pd.to_datetime(["2026-10-08"] * 3).tz_localize("UTC"),
        "all_null": pd.Series([None, None, None], dtype=object),
    })
    expected = {
        "text": "VARCHAR(255)", "text_cat": "VARCHAR(255)",
        "flag": "SMALLINT", "flag_nullable": "SMALLINT",
        "flag_object": "SMALLINT", "small": "INT", "small16": "INT",
        "unsigned": "INT", "nullable_int": "INT", "big_positive": "BIGINT",
        "big_negative": "BIGINT", "real": "DOUBLE", "when": "VARCHAR(255)",
        "when_us": "VARCHAR(255)", "when_tz": "VARCHAR(255)",
        "all_null": "VARCHAR(255)",
    }
    for column, datatype in expected.items():
        check("column %s (%s)" % (column, frame[column].dtype),
              _column_datatype(frame[column]), datatype)


def main():
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for test in tests:
        test()
    print("pandas %s, numpy %s: %d tests" % (pd.__version__, np.__version__,
                                            len(tests)))
    if FAILURES:
        print("FAIL\n  " + "\n  ".join(FAILURES))
        return 1
    print("upload_test: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
