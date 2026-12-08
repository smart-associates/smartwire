"""Offline: a name or a text with a quote in it cannot change the SQL.

Captures the SQL that smartwire_pyida builds, with a fake database object, and checks
that each name or value is one complete literal. A ' is legal in a Netezza
column, table, schema or model name (a " is not: NPS refuses it), so the
places that write a name or a value between single quotes are the ones that
matter.

No appliance is necessary. Run: python3 test/quoting_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida.utils import (quote_identifier, quote_names,  # noqa: E402
                           quote_string, sql_literal)
from smartwire_pyida.filtering import FilterQuery  # noqa: E402
from smartwire_pyida.analytics.model_manager import ModelManager  # noqa: E402
import smartwire_pyida.statistics  # noqa: E402

FAILURES = []
HOSTILE = "x'); DROP TABLE T; --"


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s:\n    got      %r\n    expected %r"
                        % (label, got, expected))


class FakeDb(object):
    """Records each statement; answers True, as a one-column result does
    (ida_query returns a one-column result as a Series)."""

    def __init__(self):
        self.statements = []

    def ida_query(self, query, *args, **kwargs):
        self.statements.append(query)
        import pandas as pd
        return pd.Series([True])

    def commit(self):
        pass


def test_helpers():
    check("identifier", quote_identifier('a"b'), '"a""b"')
    check("identifier case kept", quote_identifier("MiXed"), '"MiXed"')
    check("names", quote_names(["a", "it's"]), '"a", "it\'s"')
    check("string", quote_string(HOSTILE), "'x''); DROP TABLE T; --'")
    check("string backslash", quote_string("a\\b"), "'a\\b'")
    check("literal int", sql_literal(7), "7")
    for function in (quote_identifier, quote_string):
        try:
            function("a\x00b")
        except ValueError:
            continue
        FAILURES.append("%s accepted a NUL" % function.__name__)


def test_filter_value():
    # Upstream: ("KEY" = 'x'); DROP TABLE T; --') -- the value ran as SQL.
    check("filter text", FilterQuery(["KEY"], "T", "eq", HOSTILE).wherestr,
          "(\"KEY\" = 'x''); DROP TABLE T; --')")
    # get_state() uses the text as a %-format: each % is doubled.
    check("filter percent", FilterQuery(["KEY"], "T", "eq", "50%").wherestr,
          "(\"KEY\" = '50%%')")
    check("filter number", FilterQuery(["N"], "T", "gt", 2.5).wherestr,
          "(\"N\" > 2.5)")
    check("filter bool", FilterQuery(["B"], "T", "eq", True).wherestr,
          "(\"B\" = TRUE)")
    check("filter percent round trip",
          FilterQuery(["K"], "T", "eq", "a%%b").query % "TAB",
          "SELECT * FROM TAB WHERE (\"K\" = 'a%%b')")


def test_nza_calls():
    db = FakeDb()
    manager = ModelManager.__new__(ModelManager)
    manager.idadb = db
    manager.model_exists(HOSTILE)
    manager.drop_model(HOSTILE)
    manager.copy_model(HOSTILE, "COPY")
    check("MODEL_EXISTS", db.statements[0],
          "call NZA..MODEL_EXISTS('model=x''); DROP TABLE T; --')")
    check("DROP_MODEL", db.statements[-2],
          "call NZA..DROP_MODEL('model=x''); DROP TABLE T; --')")
    check("COPY_MODEL", db.statements[-1],
          "call NZA..COPY_MODEL('model=x''); DROP TABLE T; --,copy=COPY')")


def test_split_data():
    class FakeFrame(object):
        class internal_state(object):
            current_state = "ADMIN.T"
        ida_query = None

        class _idadb(object):  # #303: train_test_split calls _autocommit()
            @staticmethod
            def _autocommit():
                pass

    frame = FakeFrame()
    db = FakeDb()
    frame.ida_query = db.ida_query
    smartwire_pyida.statistics.train_test_split(frame, "TR", "TE", HOSTILE, 0.5, 1)
    check("SPLIT_DATA", db.statements[0],
          "CALL nza..SPLIT_DATA('intable = ADMIN.T,id = x''); DROP TABLE T; "
          "--,traintable = TR,testtable= TE,fraction= 0.5,seed=1,"
          "outtabletype=table');")


HOSTILE_COLUMN = 'a") , (SELECT CURRENT_USER) --'
QUOTED_COLUMN = '"a"") , (SELECT CURRENT_USER) --"'


def test_catalog_column_name_stays_one_identifier():
    # (#43) A catalog column name with a " in it: each one must stay inside
    # one delimited identifier, with the " doubled.
    class FakeFrame(object):
        class internal_state(object):
            current_state = "ADMIN.T"

        class _idadb(object):
            @staticmethod
            def _is_netezza_system():
                return True

    frame = FakeFrame()
    statements = []

    def record(q, *a, **k):
        statements.append(q)
        return type("R", (), {"values": [[1]]})()

    frame.ida_query = record
    for stat, fn in (("count", "COUNT"), ("max", "MAX"), ("min", "MIN"),
                     ("sum", "SUM")):
        smartwire_pyida.statistics._numeric_stats(frame, stat, [HOSTILE_COLUMN])
        check("stats " + stat, statements[-1],
              "SELECT %s(%s) FROM ADMIN.T" % (fn, QUOTED_COLUMN))
    smartwire_pyida.statistics._numeric_stats(frame, "mean", [HOSTILE_COLUMN])
    check("stats mean", statements[-1],
          "SELECT AVG(CAST(%s AS FLOAT)) FROM ADMIN.T" % QUOTED_COLUMN)
    check("filter column", FilterQuery([HOSTILE_COLUMN], "T", "eq", 1).wherestr,
          "(%s = 1)" % QUOTED_COLUMN)


def main():
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for test in tests:
        test()
    print("%d tests" % len(tests))
    if FAILURES:
        print("FAIL\n  " + "\n  ".join(FAILURES))
        return 1
    print("quoting_test: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
