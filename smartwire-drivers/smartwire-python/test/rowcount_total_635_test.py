"""Offline: cursor.rowcount of a multi-statement text is the TOTAL (#635).

Owner rule: for one execute() of a text with several statements, the row
count is the total of the INSERT, UPDATE and DELETE statements. A text
with none of them keeps the count of the last statement. Before the fix,
rowcount held the count of the FIRST statement only. nextset() still
gives the own count of each later statement.

Uses the scripted NPS server of nextset_154_test.py (real Cursor.execute
and result reader). Run: python3 test/rowcount_total_635_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import nextset_154_test as base  # noqa: E402


def test_total_of_the_dml_statements():
    cur = base._connection(base.FakeNps()).cursor()
    cur.execute("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2); "
                "INSERT INTO t VALUES (3); SELECT 9 AS a")
    assert cur.rowcount == 3, cur.rowcount
    assert cur.nextset() and cur.rowcount == 1, cur.rowcount
    print("ok   rowcount is the total (3) of three inserts and a select")


def test_text_without_dml_keeps_the_last_count():
    cur = base._connection(base.FakeNps()).cursor()
    cur.execute("SELECT 1 AS a; SELECT 2 AS b")
    assert cur.rowcount == -1, cur.rowcount
    print("ok   no DML: rowcount stays the select count (-1)")


def test_failed_statement_counts_the_statements_before_it():
    cur = base._connection(base.FakeNps()).cursor()
    try:
        cur.execute("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2); "
                    "SELECT 1/0")
    except base.core.ProgrammingError:
        pass
    else:
        raise AssertionError("SELECT 1/0 did not raise")
    assert cur.rowcount == 2, cur.rowcount
    print("ok   error in statement 3: rowcount is the 2 rows done")


if __name__ == "__main__":
    failed = 0
    for name in sorted(k for k in globals() if k.startswith("test_")):
        try:
            globals()[name]()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %s: %s" % (name, type(exc).__name__, exc))
    sys.exit(1 if failed else 0)
