"""Offline: the three ae/ corrections of issue #13.

1. The server code of NZInstall imports os (it calls os.getcwd()).
2. The package name must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,100}$ before it
   enters server-side Python; no SQL is sent for a refused name.
3. An output table name becomes SQL through quote_identifier, after the same
   check IdaDataFrame applies; a hostile name is refused and sends no SQL.
4. The grouping column of NZFunGroupedApply must be a column of the frame
   and enters SQL quoted; the AE column list is quoted and split into
   correct blocks of 64.

A stub database records each statement. No appliance is necessary.
Run: python3 test/ae_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida.ae import shaper, result_builder  # noqa: E402
from smartwire_pyida.ae.install import NZInstall  # noqa: E402

FAILURES = []


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s:\n    got      %r\n    expected %r" % (label, got, expected))


class StubDb(object):
    _upper_cased = True

    def __init__(self):
        self.statements = []

    def exists_table(self, name):
        return False

    def _get_valid_tablename(self, prefix="DATA_FRAME_"):
        return prefix.upper() + "1"


class StubDf(object):
    columns = []

    def __init__(self, db):
        self.db = db

    def ida_query(self, query, *args, **kwargs):
        self.db.statements.append(query)


def test_server_code_imports_os():
    code = shaper.get_base_shaper_install({"ResultCode": "int"}, "numpy")
    compile(code.replace("''", "'"), "<server code>", "exec")  # it is valid Python
    lines = [line.strip() for line in code.splitlines()]
    if "import os" not in lines:
        FAILURES.append("server code of NZInstall has no 'import os'")
    elif lines.index("import os") > lines.index("cwd = os.getcwd()"):
        FAILURES.append("'import os' comes after os.getcwd()")


def test_package_name():
    for good in ("numpy", "scikit-learn", "a", "zope.interface", "A_b-1.2",
                 "x" * 101):
        check("good %r" % good[:12], shaper.check_package_name(good), good)
        NZInstall(StubDb(), good)
    for bad in ("", "-x", ".x", "x" * 102, "a'b", "a b", "a;b", "a\nb", "numpy\n",
                "x'], shell=True) #", "a/b", "../x", "a\"b", None, 5):
        for label, call in (
                ("check", lambda: shaper.check_package_name(bad)),
                ("code", lambda: shaper.get_base_shaper_install({"R": "int"}, bad)),
                ("NZInstall", lambda: NZInstall(StubDb(), bad))):
            try:
                call()
            except ValueError:
                continue
            FAILURES.append("%s accepted the package name %r" % (label, bad))


def test_output_table_is_quoted():
    db = StubDb()
    df = StubDf(db)
    # Without a schema and with one; the result is one identifier per part.
    check("table", result_builder.table_sql(db, "my_out"), '"MY_OUT"')
    check("schema", result_builder.table_sql(db, "sch.my_out"), '"SCH"."MY_OUT"')
    check("three parts", result_builder.table_sql(db, "db.sch.my_out"), '"DB"."SCH"."MY_OUT"')
    check("DB..TABLE", result_builder.table_sql(db, "db..my_out"), '"DB".."MY_OUT"')
    check("delimited part kept", result_builder.table_sql(db, 'sch."MyTab"'), '"SCH"."MyTab"')
    # A plain output table (the branch that does not merge).
    try:
        result_builder.build_result("my_out", False, db, df, {}, "SCH.T",
                                    "select 1", "ID")
    except Exception:
        pass  # IdaDataFrame(db, ...) needs a live database; the SQL is recorded first
    check("create statement", db.statements, ['create table "MY_OUT" as select 1'])


def test_hostile_output_table_is_refused():
    for bad in ('x" (a int); drop table t; --', "x'y", "a.b.c.d", "a b", "x;y", ".t", "a.", '"x"y"'):
        db = StubDb()
        df = StubDf(db)
        try:
            result_builder.build_result(bad, False, db, df, {}, "SCH.T", "select 1", "ID")
        except ValueError:
            check("no SQL for %r" % bad, db.statements, [])
        except Exception as exc:
            FAILURES.append("%r: %s: %s" % (bad, type(exc).__name__, exc))
        else:
            FAILURES.append("output table %r was accepted" % bad)


def _grouped_query(index):
    from smartwire_pyida.ae import groupedapply

    class Cols(list):
        def tolist(self):
            return list(self)

    class State(object):
        current_state = "SCH.T"

    class Frame(object):
        columns = Cols(["GRP", "Mixed Case", "V"])
        internal_state = State()
        _idadb = StubDb()

    captured = []
    real_build = groupedapply.result_builder.build_result
    groupedapply.result_builder.build_result = lambda *a: captured.append(a[6])
    try:
        g = groupedapply.NZFunGroupedApply(Frame(), index, {"R": "int"},
                                           code_str="def f(x):\n  pass", fun_name="f")
        g.build_udtf_shaper_ae_code_fun_as_str = lambda *a: "code"
        g.get_result()
    finally:
        groupedapply.result_builder.build_result = real_build
    return captured[0]


def test_columns_string_blocks_and_quoting():
    cols = ["C%d" % i for i in range(130)]
    got = result_builder.compress_columns_string(cols)
    want = ("NZAEMULTIARG(" + ",".join('"C%d"' % i for i in range(0, 64)) + "),  "
            "NZAEMULTIARG(" + ",".join('"C%d"' % i for i in range(64, 128)) + "),  "
            + '"C128","C129"')
    check("130 columns in two blocks of 64 plus 2, each once", got, want)
    check("odd name quoted", result_builder.compress_columns_string(['a b', 'x"y']), '"a b","x""y"')


def test_grouped_apply_index_is_quoted():
    q = _grouped_query("grp")   # lower case on an upper-case catalog
    if 'partition by "GRP"' not in q:
        FAILURES.append("lower-case index not matched to the catalog name: %s" % q)
    q = _grouped_query("Mixed Case")
    if 'partition by "Mixed Case" order by "Mixed Case"' not in q:
        FAILURES.append("grouping column not quoted: %s" % q)
    for bad in ('GRP) as rn, 1 as x from t; drop table t; --', "NOT_A_COLUMN"):
        try:
            _grouped_query(bad)
        except ValueError:
            continue
        FAILURES.append("grouping column %r was accepted" % bad)


if __name__ == "__main__":
    for test in (test_server_code_imports_os, test_package_name,
                 test_output_table_is_quoted, test_hostile_output_table_is_refused,
                 test_grouped_apply_index_is_quoted, test_columns_string_blocks_and_quoting):
        try:
            test()
        except Exception as exc:
            FAILURES.append("%s raised %s: %s" % (test.__name__, type(exc).__name__, exc))
    if FAILURES:
        print("FAILED (%d):" % len(FAILURES))
        for f in FAILURES:
            print(" - " + f)
        sys.exit(1)
    print("ae_test: all passed")
