"""Offline: issue #94. NZFunTApply and NZClassTApply put every column name
into the AE call as a quoted identifier (result_builder.compress_columns_string),
so a hostile catalog column name cannot close the argument list.

A stub frame records the SQL. No appliance is necessary.
Run: python3 test/tapply_quoting_94_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

FAILURES = []
HOSTILE = "A) ) AS AE_OUTPUT; DELETE FROM ADMIN.VICTIM; --"
QUOTED = '"A) ) AS AE_OUTPUT; DELETE FROM ADMIN.VICTIM; --"'


class Cols(list):
    def tolist(self):
        return list(self)


class State(object):
    current_state = '"ADMIN"."T"'


class StubDb(object):
    _upper_cased = True

    def exists_table(self, name):
        return False


class Frame(object):
    columns = Cols(["ID", HOSTILE])
    internal_state = State()
    _idadb = StubDb()

    def __init__(self):
        self.queries = []

    def ida_query(self, query, *a, **k):
        self.queries.append(query)


def _check(label, sql):
    if QUOTED not in sql:
        FAILURES.append("%s: hostile column is not quoted: %s" % (label, sql))
    if "(" + HOSTILE in sql or "," + HOSTILE in sql:
        FAILURES.append("%s: hostile column is present unquoted: %s" % (label, sql))
    if '"ID"' not in sql:
        FAILURES.append("%s: ID is not quoted: %s" % (label, sql))


def test_fun_tapply():
    from smartwire_pyida.ae import tapply
    captured = []
    real = tapply.result_builder.build_result
    tapply.result_builder.build_result = lambda *a: captured.append(a[6])
    try:
        t = tapply.NZFunTApply(Frame(), False, {"R": "int"},
                               code_str="def f(x):\n  pass", fun_name="f")
        t.build_udtf_shaper_ae_code_fun_as_str = lambda *a: "code"
        t.get_result()
    finally:
        tapply.result_builder.build_result = real
    _check("NZFunTApply", captured[0])


def test_class_tapply():
    from smartwire_pyida.ae import tapply_class
    frame = Frame()
    t = tapply_class.NZClassTApply(frame, None, None, False, {"R": "int"})
    t.build_udtf_shaper_ae_code = lambda *a: "code"
    t.get_result()
    _check("NZClassTApply", frame.queries[0])


if __name__ == "__main__":
    for test in (test_fun_tapply, test_class_tapply):
        try:
            test()
        except Exception as exc:
            FAILURES.append("%s raised %s: %s" % (test.__name__, type(exc).__name__, exc))
    if FAILURES:
        print("FAILED (%d):" % len(FAILURES))
        for f in FAILURES:
            print(" - " + f)
        sys.exit(1)
    print("tapply_quoting_94_test: all passed")
