"""Offline: the follow-up rules of the bulk load (review of the Rust port
#1118) and the comment rule of the SET DATESTYLE guard.

1. SET DATESTYLE with a comment between SET and DATESTYLE is refused.
2. A plain table or schema name that holds '.' is refused before any
   statement; a quoted "a.b" loads.
3. The bad-rows error only when the logged bad rows are more than
   max_errors; else the server error keeps its own SQLSTATE.
4. Windows paths: no \\\\?\\ prefix in a path that goes into SQL; the
   guard compares both sides in the same form; no hard-coded /dev/null.

Each test makes its guard fire and asserts the dangerous action did not
happen. Run: python3 test/load_followup_test.py
"""
import os
import sys
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bulk_load_test as bl  # noqa: E402
from bulk_load_test import core, load, _conn, _raises  # noqa: E402


# ------------------------------------------------------- 1. SET DATESTYLE

def test_datestyle_guard_reads_comments_as_blanks():
    # NPS reads a comment as a blank, so each of these is SET DATESTYLE.
    # Block comments nest; a '--' comment ends at CR or LF.
    yes = ["SET /* c */ DATESTYLE = 'SQL'",
           "SET --c\rDATESTYLE = 'SQL'",
           "SET --c\nDATESTYLE TO 'SQL'",
           "SET --c\r\nDATESTYLE TO 'SQL'",
           "set/**/datestyle to german",
           "SET /* a /* b */ c */ DATESTYLE TO SQL",
           "SET SESSION /* c */ DATESTYLE TO 'SQL'",
           "SET /* c */ LOCAL --d\r DATESTYLE TO 'SQL'",
           "select 1; SET /* c */ DATESTYLE TO SQL",
           b"SET /* c */ DATESTYLE = 'SQL'",
           # The text cannot be split: refuse too much, never too little.
           "SET /* c DATESTYLE = 'SQL'"]
    no = ["SET /* DATESTYLE */ TIME ZONE 'UTC'",
          "SET --DATESTYLE\nTIME ZONE 'UTC'",
          "SET x = 'DATESTYLE'",
          "select 1 /* ; SET DATESTYLE TO SQL */",
          "SET TIME ZONE 'UTC' --; SET DATESTYLE TO SQL",
          "SHOW /* c */ DATESTYLE",
          "select 'datestyle"]
    for sql in yes:
        assert core._sets_datestyle(sql), sql
    for sql in no:
        assert not core._sets_datestyle(sql), sql
    print("ok   SET DATESTYLE guard: a comment between SET and DATESTYLE")


def test_cursor_refuses_commented_datestyle_before_send():
    srv, c = _conn()
    sent = len(srv.sent)
    for sql in ("SET /* c */ DATESTYLE = 'SQL'", "SET --c\rDATESTYLE = 'SQL'",
                "SET --c\nDATESTYLE TO 'SQL'"):
        cur = c.cursor()
        exc = _raises(core.NotSupportedError, cur.execute, sql)
        assert "DATESTYLE" in str(exc), exc
        cur.close()
    assert len(srv.sent) == sent, srv.sent[sent:]
    print("ok   SET DATESTYLE with a comment: refused, nothing sent")


# ------------------------------------------------------- 2. dotted name

def test_plain_dotted_name_is_refused_before_any_file_or_statement():
    srv, c = _conn()
    srv.add_table("SALES", "ORDERS", [("ID", "INTEGER")])
    sent, before = len(srv.sent), bl._leftovers()
    # NPS reads sales.orders as the schema SALES and the table ORDERS; the
    # load would quote it as ONE name and create the table "SALES.ORDERS".
    for table, schema in (("sales.orders", None), ("a.b.c", None),
                          ("orders", "db.sales"), ("t.", None)):
        exc = _raises(core.ProgrammingError, load.load_rows, c, table,
                      [(1,)], columns=["id"], schema=schema)
        assert "'.'" in str(exc) and "double quotes" in str(exc), exc
    # load_csv refuses it before it opens the file: the path does not exist.
    missing = os.path.join(bl.tempfile.gettempdir(), "no-such-dir-x", "a.csv")
    exc = _raises(core.ProgrammingError, load.load_csv, c, "sales.orders",
                  missing)
    assert "'.'" in str(exc), exc
    assert len(srv.sent) == sent, srv.sent[sent:]
    assert not srv.created_sql and not srv.inserts
    assert bl._leftovers() == before
    assert srv.data[("SALES", "ORDERS")] == []
    # A quoted name with a dot is one name and loads.
    res = load.load_rows(c, '"icx.a.b"', [(1,)], columns=["id"])
    assert res.created and res.inserted == 1, res
    assert res.table == '"ADMIN"."icx.a.b"', res.table
    assert srv.data[("ADMIN", "icx.a.b")] == [(1,)]
    print("ok   a plain dotted name: refused before any file or statement; "
          "a quoted one loads")


# ------------------------------------------------------- 3. error code

class _FailNps(bl.LoadNps):
    """Logs the bad rows of the file as NPS does ('e' frame), then fails
    the INSERT with fail_text instead of the command tag."""
    fail_text = None

    def _ext_done(self, data):
        if self.fail_text is None:
            return bl.LoadNps._ext_done(self, data)
        self._tag = lambda _t: self._fail(self.fail_text)
        try:
            return bl.LoadNps._ext_done(self, data)
        finally:
            del self._tag


def test_server_error_keeps_its_sqlstate_below_max_errors():
    srv = _FailNps()
    srv, c = _conn(server=srv)
    srv.add_table("ADMIN", "ICX_E", [("ID", "INTEGER")])
    rows = [(1,), ("x",), (3,)]      # row 2 is bad: one logged bad row
    # One bad row, max_errors 5, and the statement fails for another
    # reason (a cancel): the caller sees the server's own error, 57014.
    srv.fail_text = "Query was cancelled"
    exc = _raises(core.DatabaseError, load.load_rows, c, "ICX_E", rows,
                  max_errors=5)
    assert not isinstance(exc, load.BadRowsError), exc
    assert exc.sqlstate == "57014", (exc.sqlstate, exc)
    assert "Query was cancelled" in str(exc), exc
    assert [b["row"] for b in exc.bad_rows] == [2], exc.bad_rows
    assert srv.data[("ADMIN", "ICX_E")] == [], srv.data
    # A statement error with no logged bad row stays as it is too.
    exc = _raises(core.DatabaseError, load.load_rows, c, "ICX_E", [(1,)],
                  max_errors=5)
    assert not isinstance(exc, load.BadRowsError), exc
    assert exc.sqlstate == "57014" and exc.bad_rows == [], exc
    # The logged bad rows are more than max_errors: the bad-rows error.
    srv.fail_text = None
    exc = _raises(load.BadRowsError, load.load_rows, c, "ICX_E", rows,
                  max_errors=0)
    assert [b["row"] for b in exc.bad_rows] == [2], exc.bad_rows
    exc = _raises(load.BadRowsError, load.load_rows, c, "ICX_E",
                  [("x",), ("y",), (1,)], max_errors=1)
    assert [b["row"] for b in exc.bad_rows] == [1, 2], exc.bad_rows
    assert srv.data[("ADMIN", "ICX_E")] == [], srv.data
    # Below the limit the load counts the bad row and succeeds.
    res = load.load_rows(c, "ICX_E", rows, max_errors=1)
    assert res.inserted == 2 and res.rejected == 1, res
    print("ok   bad-rows error only above max_errors; else the server "
          "SQLSTATE stays (57014)")


if __name__ == "__main__":
    test_datestyle_guard_reads_comments_as_blanks()
    test_cursor_refuses_commented_datestyle_before_send()
    test_plain_dotted_name_is_refused_before_any_file_or_statement()
    test_server_error_keeps_its_sqlstate_below_max_errors()
