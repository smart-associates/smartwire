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
import ntpath
import os
import re
import sys
import types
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


# ------------------------------------------------------- 4. Windows paths

WIN_WORK = "\\\\?\\C:\\Users\\a\\AppData\\Local\\Temp\\smartwire-load-1"
WIN_DATA = WIN_WORK + "\\rows.txt"


def _windows_path_module(add_prefix=True):
    """ntpath, with the realpath of Windows: a prefixed path keeps the
    verbatim prefix; add_prefix=True also gives the prefix to a plain path,
    as Windows does for a long path."""
    def realpath(p):
        if p.startswith("\\\\?\\"):
            return p
        p = ntpath.normpath(p)
        return "\\\\?\\" + p if add_prefix else p
    return types.SimpleNamespace(
        join=ntpath.join, dirname=ntpath.dirname, basename=ntpath.basename,
        isabs=ntpath.isabs, realpath=realpath, sep="\\")


def test_no_verbatim_prefix_in_sql_paths():
    nv = core._no_verbatim_prefix
    assert nv("\\\\?\\C:\\t\\rows.txt") == "C:\\t\\rows.txt"
    assert nv("\\\\?\\UNC\\srv\\share\\t") == "\\\\srv\\share\\t"
    assert nv("C:\\t") == "C:\\t" and nv("/tmp/t") == "/tmp/t"
    # The load INSERT: the file and the LOGDIR without the prefix.
    srv, c = _conn()
    doc = load.document()
    version = load.catalog.server_version(c)
    cols = [load._Col("ID", "INTEGER")]
    sql = load._insert_sql(doc, version, '"ADMIN"."T"', cols, WIN_DATA,
                           WIN_WORK, 0)
    assert "\\\\?\\" not in sql, sql
    assert "EXTERNAL 'C:\\Users\\a\\AppData\\Local\\Temp\\smartwire-load-1" \
           "\\rows.txt'" in sql, sql
    assert "LOGDIR 'C:\\Users\\a\\AppData\\Local\\Temp\\smartwire-load-1'" \
           in sql, sql
    # The executemany bulk path builds its SQL with the same helper.
    assert core._sql_literal_path("\\\\?\\C:\\it's") == "C:\\it''s"
    print("ok   Windows: no \\\\?\\ prefix in the SQL of the load")


def test_file_guard_compares_one_form_on_windows():
    # The SQL holds C:\...\rows.txt, so NPS asks for C:\...\rows.txt and
    # writes its log into C:\...; realpath gives the prefixed form. Before,
    # the guard compared the two forms and refused the load's own file.
    srv, c = _conn()
    with mock.patch.object(core.os, "path", _windows_path_module()):
        c._ext_expect(WIN_DATA)
        try:
            plain_data = WIN_DATA[4:]
            assert c._ext_expected_load == plain_data, c._ext_expected_load
            assert c._is_expected_load(plain_data)
            assert c._is_expected_load(WIN_DATA)
            assert not c._is_expected_load(WIN_WORK[4:] + "\\other.txt")
            assert c._in_expected_dir(WIN_WORK[4:] + "\\T.nzlog")
            assert not c._in_expected_dir("C:\\Windows\\T.nzlog")
        finally:
            c._ext_expect_end()
    print("ok   Windows: the file guard compares the paths in one form")


def test_no_hard_coded_posix_paths():
    # A refused server write goes to os.devnull (NUL on Windows); every
    # file path is built with os.path.join.
    src = os.path.join(HERE, "..", "driver-src", "smartwire")
    for name in ("core.py", "load.py"):
        with open(os.path.join(src, name), encoding="utf-8") as f:
            text = f.read()
        assert "/dev/null" not in text, name
        joins = re.findall(r"""\+ *['"]/['"]|['"]/['"] *\+|['"]%s/%s['"]""",
                           text)
        assert not joins, (name, joins)
    print("ok   no hard-coded /dev/null and no '/' path joins")


def test_local_data_dir_containment_compares_one_form_on_windows():
    # Found by the live run on Windows: with local_data_dir \\?\D:\data the
    # load's own file D:\data\smartwire-load-1\rows.txt (the form in the SQL
    # and in the server's request) was "outside the configured
    # local_data_dir \\?\D:\data", and the load failed.
    srv, c = _conn(root="\\\\?\\D:\\data")
    asked = "D:\\data\\smartwire-load-1\\rows.txt"
    with mock.patch.object(core.os, "path", _windows_path_module(False)), \
            mock.patch.object(core.os, "sep", "\\"):
        c._extab_refused = None
        got = c._checked_ext_path(asked)
        assert got == asked and c._extab_refused is None, \
            (got, c._extab_refused)
        assert c._inside_root(core._realpath(asked))
        # A path outside the root stays refused.
        assert c._checked_ext_path("D:\\other\\rows.txt") is None
        assert "local_data_dir" in c._extab_refused, c._extab_refused
    print("ok   Windows: the local_data_dir check compares one form")


if __name__ == "__main__":
    test_datestyle_guard_reads_comments_as_blanks()
    test_cursor_refuses_commented_datestyle_before_send()
    test_plain_dotted_name_is_refused_before_any_file_or_statement()
    test_server_error_keeps_its_sqlstate_below_max_errors()
    test_no_verbatim_prefix_in_sql_paths()
    test_file_guard_compares_one_form_on_windows()
    test_no_hard_coded_posix_paths()
    test_local_data_dir_containment_compares_one_form_on_windows()
