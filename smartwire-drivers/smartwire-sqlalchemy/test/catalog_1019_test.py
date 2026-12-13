"""Offline: the dialect reads the catalog through smartwire.catalog (#1019).

Before, each reflection method of the dialect held its own catalog SQL.
Now every method runs a query of the shared file catalog-queries.json
(through smartwire.catalog), so there is one copy of each query. The
connection of these tests answers only statements that the file gives; a
statement of the old kind fails the test.

Also checked: a failed read raises and never reads as "no rows"; an
object that is not there raises NoSuchTableError; the new methods
get_sequence_names, get_procedure_names, get_procedures, get_ddl and
get_ddl_statements.

Run: python3 test/catalog_1019_test.py
"""
import json
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
PY = os.path.join(HERE, "..", "..", "smartwire-python")
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(PY, "driver-src"))
warnings.simplefilter("ignore")

from sqlalchemy import exc  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy import base  # noqa: E402
from smartwire_sqlalchemy.base import NetezzaDialect  # noqa: E402
from smartwire import catalog  # noqa: E402
from catalog_replay import ReplayConn  # noqa: E402

# The catalog rows that the driver test recorded on NPS 11.2 (#944).
with open(os.path.join(PY, "test", "catalog_944_rows.json"),
          encoding="utf8") as _f:
    RECORDED = [(c["key"], c["params"], c["rows"])
                for c in json.load(_f)["calls"] if c["key"] != "nps_version"]
S = "ADMIN"
ARGS = "(INTEGER, CHARACTER VARYING(20))"


def dialect():
    d = NetezzaDialect()
    d.is_system_in_lowercase = lambda: False
    d.default_schema_name = "admin"
    return d


def conn(extra=()):
    return ReplayConn(RECORDED + list(extra))


def empty(key, **params):
    return (key, params, [])


def expect(kind, call):
    try:
        got = call()
    except kind as e:
        return e
    except Exception as e:
        raise AssertionError("%s, not %s: %s" % (type(e).__name__,
                                                 kind.__name__, e))
    raise AssertionError("no %s; result %r" % (kind.__name__, got))


def test_reflection_of_a_recorded_table():
    d, c = dialect(), conn([empty("table", schema=S, relation="I944_V")])
    cols = d.get_columns(c, "i944_t")
    assert [x["name"] for x in cols] == ["id", "cust", "amt", "created",
                                         "pid", "note"], cols
    assert [x["nullable"] for x in cols] == [False, False, True, True, True,
                                             True]
    assert cols[2]["default"] == "0" and cols[1]["comment"] == "customer's name"
    assert d.get_pk_constraint(c, "i944_t") == {
        "constrained_columns": ["id", "cust"], "name": "i944_t_pk"}
    assert d.get_unique_constraints(c, "i944_t") == [
        {"name": "i944_t_uq", "column_names": ["amt", "created"]}]
    assert d.get_foreign_keys(c, "i944_t") == [{
        "name": "i944_t_fk", "constrained_columns": ["pid"],
        "referred_schema": None, "referred_table": "i944_parent",
        "referred_columns": ["id"]}]
    assert d.get_foreign_keys(c, "i944_t", schema="admin")[0][
        "referred_schema"] == "admin"
    fk = d.get_foreign_keys(c, "I944_Mixed")
    assert fk == [{"name": "i944_mixed_fk",
                   "constrained_columns": ["select", "Col Q-x"],
                   "referred_schema": None, "referred_table": "i944_t",
                   "referred_columns": ["id", "cust"]}], fk
    assert d.get_table_options(c, "i944_t") == {
        "nzdbapi_distribute_on": ["cust", "id"],
        "nzdbapi_organize_on": ["created", "amt"]}
    assert d.get_table_options(c, "i944_r") == {}
    assert d.get_table_comment(c, "i944_t") == {"text": "issue 944 table"}
    assert d.get_table_comment(c, "i944_r") == {"text": None}
    assert d.get_table_comment(c, "i944_v") == {"text": "issue 944 view"}
    assert "I944_T" in d.get_view_definition(c, "i944_v")
    assert isinstance(d.get_table_oid(c, "i944_t"), int)
    # An ODBC driver can give a BOOLEAN catalog value as 't' or 'f'.
    odbc = ReplayConn([("columns", dict(schema=S, relation="B"), [
        {"attname": "A", "atttypid": 23, "attnotnull": "f",
         "format_type": "INTEGER"},
        {"attname": "B", "atttypid": 23, "attnotnull": "t",
         "format_type": "INTEGER"}])])
    assert [x["nullable"] for x in d.get_columns(odbc, "b")] == [True, False]
    print("ok   #1019 columns, keys, options, comment and view definition "
          "come from the queries of the shared file")


def test_name_lists():
    d, c = dialect(), conn([
        ("tables", dict(schema_pattern=S), [{"tablename": "A"},
                                            {"tablename": "Mixed"}]),
        ("tables", dict(schema_pattern=S, objtype_pattern="EXTERNAL TABLE"),
         [{"tablename": "EXT1"}]),
        ("tables", dict(objtype_pattern="TEMP TABLE"), [{"tablename": "TMP1"}]),
        ("views", dict(schema_pattern=S), [{"viewname": "V1"}]),
        ("sequences", dict(schema_pattern=S), [{"seqname": "SEQ1"},
                                               {"seqname": "Seq2"}]),
        ("procedures", dict(schema_pattern=S), [
            {"procedure": "P1", "arguments": "(INTEGER)", "returns": "INTEGER",
             "proceduresignature": "P1(INTEGER)", "description": "one"},
            {"procedure": "P1", "arguments": "()", "returns": "INTEGER",
             "proceduresignature": "P1()"},
            {"procedure": "P2", "arguments": "()", "returns": "BOOLEAN",
             "proceduresignature": "P2()"}]),
        ("schemas", {}, [{"schema": "ADMIN"}, {"schema": "S2"}])])
    assert d.get_table_names(c) == ["a", "Mixed"]
    assert d._get_foreign_table_names(c) == ["ext1"]
    assert d.get_temp_table_names(c) == ["tmp1"]
    assert d.get_view_names(c) == ["v1"]
    assert d.get_sequence_names(c) == ["seq1", "Seq2"]
    assert d.get_procedure_names(c) == ["p1", "p2"]
    procs = d.get_procedures(c)
    assert [(p["name"], p["arguments"]) for p in procs] == [
        ("p1", "(INTEGER)"), ("p1", "()"), ("p2", "()")], procs
    assert procs[0] == {"name": "p1", "arguments": "(INTEGER)",
                        "returns": "INTEGER", "signature": "P1(INTEGER)",
                        "comment": "one"}
    assert d.get_schema_names(c) == ["ADMIN", "S2"]
    # A schema name is matched exactly: '_' is not a wildcard.
    c2 = ReplayConn([("tables", dict(schema_pattern="MY\\_S"),
                      [{"tablename": "T"}])], schema="MY_S")
    assert d.get_table_names(c2) == ["t"]
    print("ok   #1019 table, external table, temp table, view, sequence, "
          "procedure and schema names; the schema is matched exactly")


def test_inspector_has_the_new_methods():
    insp = base.NetezzaInspector
    for name in ("get_procedure_names", "get_procedures", "get_ddl",
                 "get_ddl_statements", "get_sequence_names"):
        assert callable(getattr(insp, name)), name
    assert NetezzaDialect.inspector is insp
    print("ok   #1019 the Inspector has get_sequence_names, "
          "get_procedure_names, get_procedures, get_ddl, get_ddl_statements")


def test_has_table_and_has_sequence():
    d = dialect()
    c = conn([empty("table", schema=S, relation="NOPE"),
              empty("view", schema=S, view="NOPE"),
              empty("table", schema=S, relation="I944_V"),
              ("sequences", dict(schema_pattern=S, sequence_pattern="I944\\_SEQ"),
               [{"seqname": "I944_SEQ"}]),
              empty("sequences", schema_pattern=S, sequence_pattern="NOPE")])
    assert d.has_table(c, "i944_t") is True
    assert d.has_table(c, "i944_v") is True, "a view must count (SA 2.0)"
    assert d.has_table(c, "nope") is False
    assert d.has_sequence(c, "i944_seq") is True
    assert d.has_sequence(c, "nope") is False
    print("ok   #1019 has_table (a table or a view) and has_sequence")


def test_missing_object_raises_no_such_table():
    d = dialect()
    none = [empty(k, schema=S, relation="NOPE") for k in ("table", "columns")]
    none += [empty("view", schema=S, view="NOPE")]
    none += [empty(k, schema_pattern=S, **{p: "NOPE"}) for k, p in (
        ("views", "view_pattern"), ("sequences", "sequence_pattern"),
        ("synonyms", "synonym_pattern"))]
    for method in ("get_columns", "get_pk_constraint", "get_foreign_keys",
                   "get_unique_constraints", "get_table_options",
                   "get_table_comment", "get_view_definition",
                   "get_table_oid"):
        expect(exc.NoSuchTableError,
               lambda: getattr(d, method)(conn(none), "nope"))
    for kind in ("table", "view", "sequence"):
        expect(exc.NoSuchTableError,
               lambda: d.get_ddl_statements(conn(none), kind, "nope"))
    # get_table_oid finds a view, a sequence and a synonym too.
    c = conn([empty("table", schema=S, relation="I944_SEQ"),
              empty("views", schema_pattern=S, view_pattern="I944\\_SEQ"),
              ("sequences", dict(schema_pattern=S,
                                 sequence_pattern="I944\\_SEQ"),
               [{"seqname": "I944_SEQ", "objid": 777}])])
    assert d.get_table_oid(c, "i944_seq") == 777
    print("ok   #1019 an object that is not there raises NoSuchTableError "
          "in every method; no method returns an empty answer for it")


def test_failed_read_raises_in_every_method():
    d = dialect()
    boom = exc.OperationalError("stmt", None, Exception("Permission denied"))
    calls = [lambda c, m=m: getattr(d, m)(c, "i944_t") for m in (
        "get_columns", "get_pk_constraint", "get_foreign_keys",
        "get_unique_constraints", "get_table_options", "get_table_comment",
        "get_table_oid", "has_table", "has_sequence", "get_view_definition")]
    calls += [lambda c, m=m: getattr(d, m)(c) for m in (
        "get_table_names", "get_view_names", "get_schema_names",
        "get_sequence_names", "get_procedure_names", "get_procedures",
        "get_temp_table_names", "_get_foreign_table_names")]
    calls.append(lambda c: d.get_ddl_statements(c, "table", "i944_t"))
    for call in calls:
        c = ReplayConn(RECORDED, error=boom)
        c.info[base._CATALOG_VERSION_KEY] = (11, 2, 1, 10)
        expect(exc.OperationalError, lambda: call(c))
    # The version read itself fails: no version is assumed.
    expect(exc.OperationalError, lambda: d._get_server_version_info(
        ReplayConn(RECORDED, error=boom)))
    expect(exc.OperationalError, lambda: d.get_table_names(
        ReplayConn(RECORDED, error=boom)))
    print("ok   #1019 a failed catalog read raises in all %d methods, "
          "never an empty list or False" % len(calls))


def test_ddl():
    d, c = dialect(), conn([
        ("sequences", dict(schema_pattern=S, sequence_pattern="I944\\_SEQ"),
         [{"seqname": "I944_SEQ", "database": "TESTDB"}])])
    table = d.get_ddl_statements(c, "table", "i944_t")
    assert table[0].startswith('CREATE TABLE "ADMIN"."I944_T"\n(') \
        and len(table) == 3, table
    assert table == catalog.ddl_statements(_Plain(c), "table", "I944_T", S)
    proc = d.get_ddl_statements(c, "procedure", "i944_p", arguments=ARGS)
    assert proc[0].endswith("END_PROC;") and len(proc) == 2
    # The database of a sequence comes from the catalog row.
    seq = d.get_ddl_statements(c, "sequence", "i944_seq")
    assert seq == ['CREATE SEQUENCE "ADMIN"."I944_SEQ" AS BIGINT START WITH 5 '
                   'INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE;'], seq
    assert d.get_ddl_statements(c, "view", "I944_vMixed")[0].startswith(
        'CREATE OR REPLACE VIEW "ADMIN"."I944_vMixed" AS')
    expect(catalog.CatalogError,
           lambda: d.get_ddl_statements(c, "procedure", "i944_p"))
    print("ok   #1019 get_ddl_statements: table, view, procedure, sequence")


class _Plain(object):
    """The same replay as a plain DB-API connection, for a comparison."""

    def __init__(self, replay):
        self._replay = replay

    def cursor(self):
        return base._CatalogCursor(self._replay)


def test_version_is_read_once_for_each_dbapi_connection():
    d, c = dialect(), conn()
    assert d._get_server_version_info(c) == (11, 2, 1)
    d.get_columns(c, "i944_t")
    d.get_pk_constraint(c, "i944_t")
    assert sum(1 for s, _ in c.sql if "version()" in s) == 1, c.sql
    assert c.info[base._CATALOG_VERSION_KEY] == (11, 2, 1, 10)
    # The connection of Dialect.initialize() has no info: SQLAlchemy would
    # read the NotImplementedError as "the server has no version".

    class FirstConnect(ReplayConn):
        @property
        def info(self):
            raise NotImplementedError()

        @info.setter
        def info(self, value):
            pass
    assert d._get_server_version_info(FirstConnect(RECORDED)) == (11, 2, 1)
    assert d.get_table_oid(FirstConnect(RECORDED), "i944_t")
    print("ok   #1019 the NPS version is read once and kept in "
          "Connection.info")


def test_dialect_source_holds_no_catalog_sql():
    with open(base.__file__, encoding="utf8") as f:
        text = f.read().lower()
    for word in ("from _v_", "_v_relation_keydata", "_v_object_data",
                 "select version()"):
        assert word not in text, "base.py still holds %r" % word
    print("ok   #1019 base.py holds no catalog SQL of its own")


def test_dialect_needs_a_smartwire_that_folds_a_name():
    """The dialect quotes every stored name (get_ddl_statements), so it
    needs the fold of smartwire 0.2.14: a plain name folds, a quoted name
    keeps its case. A smartwire with no fold_name must stop the import
    with a clear error, not report a table that is there as missing."""
    import importlib
    doc = catalog.document()
    assert hasattr(catalog, "fold_name")
    assert catalog.fold_name(doc, "UPPERCASE", "admin") == "ADMIN"
    assert catalog.fold_name(doc, "UPPERCASE", '"admin"') == "admin"
    # The pin of setup.py names the version that has the fold.
    setup = os.path.join(HERE, "..", "driver-src", "setup.py")
    with open(setup, encoding="utf8") as f:
        assert '"smartwire>=0.2.14"' in f.read()
    # A smartwire with no fold_name: the import of the dialect fails.
    saved_fold = catalog.fold_name
    saved_mods = {k: sys.modules.pop(k) for k in list(sys.modules)
                  if k == "smartwire_sqlalchemy"
                  or k.startswith("smartwire_sqlalchemy.")}
    del catalog.fold_name
    try:
        try:
            importlib.import_module("smartwire_sqlalchemy.base")
        except ImportError as e:
            assert "0.2.14" in str(e) and "fold" in str(e), str(e)
        else:
            raise AssertionError("the import worked with no fold_name")
    finally:
        catalog.fold_name = saved_fold
        for k in [k for k in sys.modules if k.startswith("smartwire_sqlalchemy")]:
            del sys.modules[k]
        sys.modules.update(saved_mods)
    print("ok   #1019 the dialect refuses a smartwire with no fold_name")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as e:  # report every test, then fail
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(e).__name__, e))
    if failed:
        print("%d of %d #1019 tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d #1019 tests passed" % len(tests))
