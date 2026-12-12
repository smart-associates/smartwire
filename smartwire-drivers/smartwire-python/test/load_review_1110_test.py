"""Offline: the review findings of PR #1110 (bulk load and the section 6
API items of CATALOG-AND-LOAD.md). Each test makes its guard fire.

Runs the REAL load module, catalog module, Cursor, Connection, Pool and
the external-table exchange against the scripted NPS servers of
bulk_load_test.py, transactions_146_test.py and pool_977_test.py.
Run: python3 test/load_review_1110_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bulk_load_test as bl  # noqa: E402
from bulk_load_test import core, load, _conn, _raises  # noqa: E402


# B1: a name in another letter case must never create a second table.

def test_other_case_name_is_refused():
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_T", [("ID", "INTEGER"), ("NAME", "VARCHAR(10)")])
    exc = _raises(core.ProgrammingError, load.load_rows, c, "icx_t",
                  [(1, "a")], columns=["ID", "NAME"])
    assert '"ICX_T"' in str(exc) and "icx_t" in str(exc), exc
    assert ("ADMIN", "icx_t") not in srv.tables, "a second table was created"
    assert not srv.created_sql and not srv.inserts, srv.sent
    # create='never' names the stored name too.
    exc = _raises(core.ProgrammingError, load.load_rows, c, "Icx_T",
                  [(1, "a")], columns=["ID", "NAME"], create="never")
    assert '"ICX_T"' in str(exc), exc
    # load_csv uses the same lookup.
    path = os.path.join(bl.tempfile.mkdtemp(), "t.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("ID,NAME\n1,a\n")
        _raises(core.ProgrammingError, load.load_csv, c, "icx_t", path)
    finally:
        bl.shutil.rmtree(os.path.dirname(path))
    # The exact name still loads, and a new name in any case is created.
    assert load.load_rows(c, "ICX_T", [(1, "a")]).inserted == 1
    res = load.load_rows(c, "icx_new", [(1,)], columns=["ID"])
    assert res.created and ("ADMIN", "icx_new") in srv.tables
    print("ok   B1: a table name in another letter case is refused and "
          "names the stored name; no second table")


# S1: JSON, JSONB and JSONPATH take UTF-8 (a data row of bulk-load.json).

def test_json_columns_take_utf8():
    srv, c = _conn()
    vals = ['{"a":"é€"}', '{"a":"你好"}', '{"a":"😀"}', '{"a":"x\\\\y|z"}']
    for typ in ("JSON", "JSONB", "JSONPATH"):
        t = "ICX_" + typ
        srv.add_table("ADMIN", t, [("ID", "INTEGER"), ("J", typ)])
        res = load.load_rows(c, t, [(k, v) for k, v in enumerate(vals)])
        assert res.inserted == len(vals), res
        assert sorted(srv.data[("ADMIN", t)]) == list(enumerate(vals)), \
            srv.data[("ADMIN", t)]
        assert "€".encode("utf-8") in srv.files[-1], srv.files[-1]
    # No code list: the rule is a row of the file.
    rows = [r for r in load.document()["column_encodings"]
            if r["is_active"] and r["encoding"] == "utf-8"
            and bl.re.match(r["format_type_pattern"], "JSONB")]
    assert rows, "no column_encodings row maps JSONB to utf-8"
    print("ok   S1: JSON, JSONB and JSONPATH values go as UTF-8 (a data row)")


# S2: a count above the rows sent is no proof of a load.

def test_count_above_rows_sent_fails():
    srv, c = _conn()
    srv.extra_count = 1
    srv.add_table("ADMIN", "ICX_E", [("I", "INTEGER")])
    exc = _raises(core.OperationalError, load.load_rows, c, "ICX_E",
                  [(1,), (2,)])
    assert "inserted 3 rows, but 2 were sent" in str(exc), exc
    assert srv.data[("ADMIN", "ICX_E")] == [], "the own transaction kept rows"
    assert [s.split()[0].lower() for s in srv.sent][-1] == "rollback", srv.sent
    assert c.autocommit and not c.in_transaction
    print("ok   S2: INSERT 0 <sent+1> fails the load and rolls it back")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            import traceback
            traceback.print_exc()
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d review tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d review tests passed" % len(tests))
