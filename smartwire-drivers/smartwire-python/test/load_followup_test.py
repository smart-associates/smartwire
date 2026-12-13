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
import errno
import logging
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


def test_datestyle_guard_reads_a_quoted_name():
    # Review S2 of #1126: NPS accepts SET "DATESTYLE" TO 'SQL' and SET
    # "datestyle" TO 'SQL' (live on 7.2 and 11.2), and the dates then come
    # back as text. The guard reads a quoted name by its content, case-
    # insensitive; "" is one quote.
    yes = ['SET "DATESTYLE" TO \'SQL\'',
           'SET "datestyle" TO \'SQL\'',
           'set "DateStyle" = german',
           'SET SESSION "DATESTYLE" TO SQL',
           'SET "SESSION" DATESTYLE TO SQL',
           'SET /* c */ "datestyle" TO SQL',
           'SET --c\r"DATESTYLE" TO SQL',
           'select 1; SET "datestyle" TO SQL',
           b'SET "datestyle" TO \'SQL\'']
    no = ['SET "DATE""STYLE" TO SQL',
          'SET "DATESTYLEX" TO SQL',
          'SELECT "datestyle" FROM t',
          'SET x = "datestyle"',
          'SHOW "datestyle"']
    for sql in yes:
        assert core._sets_datestyle(sql), sql
    for sql in no:
        assert not core._sets_datestyle(sql), sql
    # The words of the other checks keep the quote marker.
    assert core._statement_words('SET "a""b" x') == [["SET", '"', "X"]]
    assert core._statement_words('SET "a""b" x', quoted_names=True) == \
        [["SET", 'A"B', "X"]]
    srv, c = _conn()
    sent = len(srv.sent)
    for sql in ('SET "DATESTYLE" TO \'SQL\'', 'SET "datestyle" TO \'SQL\''):
        cur = c.cursor()
        exc = _raises(core.NotSupportedError, cur.execute, sql)
        assert "DATESTYLE" in str(exc), exc
        cur.close()
    assert len(srv.sent) == sent, srv.sent[sent:]
    print("ok   SET \"DATESTYLE\" and SET \"datestyle\": refused, nothing sent")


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


def _windows_39_path_module():
    """ntpath with the realpath of Python 3.9 and 3.10 on Windows: normpath
    leaves a \\\\?\\ path as it is, '..' included (3.11 normalises it). A
    plain path is normalised."""
    def realpath(p):
        if p.startswith("\\\\?\\"):
            return p
        return ntpath.normpath(p)
    return types.SimpleNamespace(
        join=ntpath.join, dirname=ntpath.dirname, basename=ntpath.basename,
        isabs=ntpath.isabs, realpath=realpath, sep="\\")


def test_verbatim_dotdot_cannot_escape_local_data_dir():
    # Review S1 of #1126: on Python 3.9 and 3.10 the server path
    # \\?\D:\data\..\..\Users\Public\evil.nzlog kept its '..' through
    # realpath; the strip after it then gave D:\data\..\..\Users\Public,
    # which starts with D:\data\. The path passed the check, and the open
    # (O_CREAT|O_EXCL) made an empty file outside local_data_dir before the
    # check after the open refused it. Now the prefix goes before the
    # resolve too, so the '..' is normalised before the inside-root check.
    srv, c = _conn(root="D:\\data")
    opened = []
    real_open = core.os.open
    evil = ["\\\\?\\D:\\data\\..\\..\\Users\\Public\\evil.nzlog",
            "\\\\?\\D:\\data\\..\\dataevil\\x.nzlog",
            "\\\\?\\UNC\\srv\\share\\..\\..\\D:\\data\\x.nzlog"]
    with mock.patch.object(core.os, "path", _windows_39_path_module()), \
            mock.patch.object(core.os, "sep", "\\"), \
            mock.patch.object(core.os, "open",
                              lambda *a, **k: opened.append(a) or
                              real_open(*a, **k)):
        assert core._realpath("\\\\?\\D:\\data\\..\\x") == "D:\\x"
        for asked in evil:
            c._extab_refused = None
            got = c._checked_ext_path(asked)
            assert got is None, (asked, got)
            assert "outside the configured local_data_dir" in \
                c._extab_refused, (asked, c._extab_refused)
        # A prefixed path inside the root still passes, in the plain form.
        c._extab_refused = None
        inside = "\\\\?\\D:\\data\\smartwire-load-1\\..\\smartwire-load-1" \
                 "\\T.nzlog"
        got = c._checked_ext_path(inside)
        assert got == "D:\\data\\smartwire-load-1\\T.nzlog", got
        assert c._extab_refused is None, c._extab_refused
    # The check refuses before any open: no file is made.
    assert opened == [], opened
    print("ok   Windows: '..' in a \\\\?\\ path cannot leave local_data_dir")


# ------------------------------------------------------- 5. cancel cleanup

class _CancelNps(_FailNps):
    """The cancel of a load: the server logs the bad rows ('e' frame) and
    then sends the cancel error. before_log runs just before the 'e' frame
    and records whether the work directory still exists."""
    before_log = None
    dir_at_log = None

    def _ext_done(self, data):
        self.dir_at_log = os.path.isdir(self.ext["logdir"])
        if self.before_log is not None:
            self.before_log(self.ext["logdir"])
        return _FailNps._ext_done(self, data)


class _Warnings(logging.Handler):
    def __init__(self):
        logging.Handler.__init__(self, logging.WARNING)
        self.texts = []

    def emit(self, record):
        self.texts.append(record.getMessage())


def _cancel_load(before_log=None, patch=None, fail_text="Query was cancelled"):
    srv = _CancelNps()
    srv, c = _conn(server=srv)
    srv.add_table("ADMIN", "ICX_C", [("ID", "INTEGER")])
    srv.fail_text = fail_text
    srv.before_log = before_log
    warn = _Warnings()
    c.log = logging.getLogger("load-followup-test")
    c.log.propagate = False
    c.log.setLevel(logging.WARNING)
    c.log.addHandler(warn)
    before = bl._leftovers()
    try:
        if patch is not None:
            with patch:
                out = _raises(Exception, load.load_rows, c, "ICX_C",
                              [(1,), ("x",), (3,)], max_errors=5) \
                    if fail_text else load.load_rows(
                        c, "ICX_C", [(1,), ("x",), (3,)], max_errors=5)
        else:
            out = _raises(Exception, load.load_rows, c, "ICX_C",
                          [(1,), ("x",), (3,)], max_errors=5) \
                if fail_text else load.load_rows(
                    c, "ICX_C", [(1,), ("x",), (3,)], max_errors=5)
    finally:
        c.log.removeHandler(warn)
    assert bl._leftovers() == before, "a work directory is left"
    assert c._sock is not None, "the connection is closed"
    # The connection stays usable: a second load works.
    srv.fail_text, srv.before_log = None, None
    assert load.load_rows(c, "ICX_C", [(7,)]).inserted == 1
    return srv, out, warn.texts


def test_cancel_keeps_the_work_dir_until_the_drain():
    srv, exc, _w = _cancel_load()
    assert srv.dir_at_log is True, "the work dir was gone at the log frame"
    assert exc.sqlstate == "57014", (type(exc), exc)
    assert [b["row"] for b in exc.bad_rows] == [2], exc.bad_rows
    print("ok   cancel mid-INSERT: the work dir stays until 'Z', the log is "
          "read, the connection stays open, no work dir is left")


def test_log_failure_during_a_load_is_a_warning():
    # The cancel error after a log that cannot be written: the caller sees
    # the server's 57014, never a log error; the read goes on to 'Z'.
    enospc = OSError(errno.ENOSPC, "No space left on device")

    class _Full(object):
        def write(self, data):
            raise enospc

        def close(self):
            pass

    cases = [
        ("the work dir is gone", dict(before_log=lambda d: [
            os.remove(os.path.join(d, n)) for n in os.listdir(d)] and
            os.rmdir(d))),
        ("permission", dict(patch=mock.patch.object(
            core, "_open_unique",
            side_effect=PermissionError(errno.EACCES, "Permission denied")))),
        ("disk full", dict(patch=mock.patch.object(
            core, "_open_unique", return_value=(_Full(), "x.nzlog")))),
    ]
    for what, kw in cases:
        _srv, exc, warns = _cancel_load(**kw)
        assert getattr(exc, "sqlstate", None) == "57014", (what, type(exc), exc)
        assert "Query was cancelled" in str(exc), (what, exc)
        assert any("cannot" in w and "log file" in w for w in warns), \
            (what, warns)
        # The same failure when the INSERT succeeds: the load succeeds,
        # counts the rejected row and warns; it never fails for the log.
        _srv, res, warns = _cancel_load(fail_text=None, **kw)
        assert (res.inserted, res.rejected) == (2, 1), (what, res)
        assert any("log file" in w for w in warns), (what, warns)
    print("ok   a log that cannot be written during a load: WARNING, the "
          "read goes on to 'Z', the server result stays")


def test_dotted_name_is_refused_in_every_position():
    srv, c = _conn()
    sent, before = len(srv.sent), bl._leftovers()
    # A column name, a mapping key, a CSV header name: refused before any
    # statement and before the temporary file.
    for kw in (dict(rows=[(1,)], columns=["price.usd"]),
               dict(rows=[(1,)], columns=[("price.usd", "INTEGER")]),
               dict(rows=[{"price.usd": 1}])):
        exc = _raises(core.ProgrammingError, load.load_rows, c, "ICX_D", **kw)
        assert "'price.usd'" in str(exc) and "'.'" in str(exc), exc
    path = os.path.join(bl.tempfile.mkdtemp(), "d.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("id,price.usd\n1,2\n")
        exc = _raises(core.ProgrammingError, load.load_csv, c, "ICX_D", path)
        assert "header" in str(exc) and "'.'" in str(exc), exc
        assert len(srv.sent) == sent, srv.sent[sent:]
        assert bl._leftovers() == before and not srv.created_sql
        # The quoted form is one name: in the CSV header ("""price.usd"""
        # is the field "price.usd") and in columns.
        with open(path, "w", encoding="utf-8") as f:
            f.write('id,"""price.usd"""\n1,2\n')
        res = load.load_csv(c, "ICX_D", path)
        assert res.created and res.inserted == 1, res
        assert [n for n, _t in srv.tables[("ADMIN", "ICX_D")]] == \
            ["ID", "price.usd"], srv.tables[("ADMIN", "ICX_D")]
        res = load.load_rows(c, "ICX_D", [(2, 3)],
                             columns=["id", '"price.usd"'])
        assert res.inserted == 1 and not res.created, res
        res = load.load_rows(c, "ICX_D", [{"ID": 3, '"price.usd"': 4}])
        assert res.inserted == 1, res
    finally:
        bl.shutil.rmtree(os.path.dirname(path))
    assert sorted(srv.data[("ADMIN", "ICX_D")]) == [(1, 2), (2, 3), (3, 4)]
    print("ok   a plain dotted column, key or CSV header: refused before any "
          "statement; the quoted form loads")


def test_warning_line_holds_no_row_value():
    # LOG PRIVACY: the server reason quotes the field ("secretvalue"); the
    # WARNING names the row, the column and the type only.
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_P", [("ID", "INTEGER")])
    warn = _Warnings()
    warn.setLevel(logging.INFO)
    c.log = logging.getLogger("load-followup-privacy")
    c.log.propagate = False
    c.log.setLevel(logging.DEBUG)
    c.log.addHandler(warn)
    debug = []
    dbg = logging.Handler(logging.DEBUG)
    dbg.emit = lambda r: debug.append((r.levelno, r.getMessage()))
    c.log.addHandler(dbg)
    orig = bl.check_value

    def quoting(sql_type, raw):
        # As NPS does: the reason quotes the field ('contents of field').
        v, why = orig(sql_type, raw)
        return v, (why and "%s, \"%s\"" % (why, raw.decode()))
    try:
        with mock.patch.object(bl, "check_value", quoting):
            res = load.load_rows(c, "ICX_P", [(1,), ("secretvalue",)],
                                 max_errors=1)
    finally:
        c.log.removeHandler(warn)
        c.log.removeHandler(dbg)
    assert res.rejected == 1 and "secretvalue" in res.bad_rows[0]["reason"]
    assert warn.texts and any("row 2 (column ID, INTEGER)" in t
                              for t in warn.texts), warn.texts
    assert not any("secretvalue" in t for t in warn.texts), warn.texts
    assert any(lv == logging.DEBUG and "secretvalue" in t
               for lv, t in debug), debug
    print("ok   LOG PRIVACY: no row value in a WARNING or INFO line of the load")


# ------------------------------------------------------- EXCEPTION PRIVACY

def _quoting_reasons():
    """check_value of the fake NPS, with the reason that quotes the field
    as NPS does ('bad integer, "secretvalue"')."""
    orig = bl.check_value

    def quoting(sql_type, raw):
        v, why = orig(sql_type, raw)
        return v, (why and "%s, \"%s\"[|]" % (why, raw.decode()))
    return mock.patch.object(bl, "check_value", quoting)


def test_bad_rows_error_message_holds_no_field_value():
    # EXCEPTION PRIVACY (review of jdbc #1117): the message of BadRowsError
    # names the row, the column, the type and the error class. The server
    # reason quotes the field; it stays in exc.bad_rows only.
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_X", [("ID", "INTEGER")])
    with _quoting_reasons():
        exc = _raises(load.BadRowsError, load.load_rows, c, "ICX_X",
                      [(1,), ("secretvalue",)])
    text = str(exc)
    assert "secretvalue" not in text, text
    assert "row 2 (column ID, INTEGER) refused by the server" in text, text
    assert "secretvalue" in exc.bad_rows[0]["reason"], exc.bad_rows
    # The same for a CSV load (the line is named too).
    tmp, path = bl._csv("id\n1\nsecretvalue\n")
    try:
        with _quoting_reasons():
            exc = _raises(load.BadRowsError, load.load_csv, c, "ICX_X", path)
    finally:
        bl.shutil.rmtree(tmp)
    assert "secretvalue" not in str(exc), str(exc)
    assert "row 2 line 3 (column ID, INTEGER) refused by the server" in str(exc), exc
    print("ok   EXCEPTION PRIVACY: BadRowsError names row, column and class")


def test_value_refusal_messages_hold_no_field_value():
    # EXCEPTION PRIVACY: a value that the client refuses is named by its
    # row, its column and the code point, never by its text.
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_V", [("R", "REAL"), ("V", "VARCHAR(20)"),
                                     ("A", "INTEGER")])
    # The REAL rule reason says "infinite"; the value text "inf" is checked
    # below by the form of the message.
    cases = [((float("inf"), "a", 1), "R", ["value inf", "'inf'"]),
             ((1.0, "secret\u0141x", 1), "V", ["secret", "\u0141"]),
             ((1.0, "secret\x00x", 1), "V", ["secret"]),
             ((1.0, "a", "secret\u20ac"), "A", ["secret", "\u20ac"])]
    for row, col, hidden in cases:
        exc = _raises(core.DataError, load.load_rows, c, "ICX_V", [row])
        text = str(exc)
        assert "row 1, column %s" % col in text, text
        for h in hidden:
            assert h not in text, (h, text)
    exc = _raises(core.DataError, load.load_rows, c, "ICX_V",
                  [(1.0, "secret\u0141x", 1)])
    assert "U+0141 at character 7 of the value" in str(exc), exc
    # REAL refuses inf on the client; the message names the rule.
    exc = _raises(core.DataError, load.load_rows, c, "ICX_V",
                  [(float("-inf"), "a", 1)])
    assert "the value cannot load into REAL" in str(exc), exc
    # The CSV reader: a character after a closing quote, a byte that is
    # not UTF-8, and a text_rules set with no rule for the value.
    for body, hidden in ((b'v\n"a"secret\n', "secret"),
                         (b"v\nsecret\xff\n", "secret")):
        tmp, path = bl._csv(body)
        try:
            exc = _raises(core.Error, load.load_csv, c, "ICX_W", path)
        finally:
            bl.shutil.rmtree(tmp)
        assert hidden not in str(exc) and "0xff" not in str(exc), str(exc)
    doc = dict(load.document())
    doc["text_rules"] = [r for r in doc["text_rules"] if r["kind"] == "integer"]
    rules = load._TextRules(doc, (11, 2))
    exc = _raises(load.LoadRulesError, rules.kind, "secret")
    assert "secret" not in str(exc), exc
    print("ok   EXCEPTION PRIVACY: value refusals name no field value")


def test_executemany_bulk_error_holds_no_field_value():
    # The executemany bulk path (#842) has the same rule: its message names
    # the set, the column and the error class; exc.bad_rows has the reason.
    import executemany_bulk_842_test as em
    srv = em.BulkNps()
    c = em.base._connection(srv)
    sets = [(k + 100,) for k in range(em.N)]
    sets[4] = (13,)
    exc = _raises(core.DataError, c.cursor().executemany, em.SQL, sets)
    text = str(exc)
    assert '"13"' not in text and "set 5 (column 1, INT4) refused by the server" \
        in text, text
    assert exc.bad_rows == [{"row": 5, "column": 1, "type": "INT4",
                             "reason": 'bad integer, "13"[\\n]'}], \
        exc.bad_rows
    print("ok   EXCEPTION PRIVACY: the executemany bulk error names no value")


# ---------------------------------------------- LOCAL_DATA_DIR LOGS OFF LINUX

def test_local_data_dir_bad_rows_without_the_secure_walk():
    # Rule of the jdbc #1117 review: with local_data_dir set, the server's
    # .nzlog of a load must still be written where the platform has no
    # openat walk (Windows: no O_NOFOLLOW and no dir_fd) and no kernel path
    # of a descriptor. The bad rows come from that log, so one bad row with
    # max_errors 0 must give the bad-rows error that names the row; a lost
    # log would give a server error with no row.
    root = bl.tempfile.mkdtemp(prefix="ldd-")
    try:
        srv, c = _conn(root=root)
        srv.add_table("ADMIN", "ICX_L", [("ID", "INTEGER")])
        walks = []
        with mock.patch.object(core.os, "supports_dir_fd", set()), \
                mock.patch.object(core.Connection, "_fd_real_path",
                                  staticmethod(lambda fd: None)), \
                mock.patch.object(core.Connection, "_walk_open",
                                  lambda *a: walks.append(a)):
            exc = _raises(load.BadRowsError, load.load_rows, c, "ICX_L",
                          [(1,), ("x",), (3,)])
            assert [b["row"] for b in exc.bad_rows] == [2], exc.bad_rows
            assert "row 2 (column ID, INTEGER)" in str(exc), exc
            res = load.load_rows(c, "ICX_L", [(1,), ("x",), (3,)],
                                 max_errors=1)
            assert res.inserted == 2 and res.rejected == 1, res
            assert [b["row"] for b in res.bad_rows] == [2], res.bad_rows
        assert walks == [], "the test must take the branch with no walk"
        assert os.listdir(root) == [], os.listdir(root)
    finally:
        bl.shutil.rmtree(root)
    print("ok   local_data_dir with no secure walk: the bad rows are read")


# ------------------------------------------------------- SPARSE CSV LINE MAP

def test_csv_line_map_is_sparse():
    # Rule of the jdbc #1117 review: the map from a record to its CSV line
    # keeps an entry only where the step changes, not 8 bytes per record.
    m = load._LineMap()
    for line in range(2, 100002):          # a header, then one record a line
        m.add(line)
    assert m.count == 100000 and len(m.records) == 1, len(m.records)
    assert m.line(1) == 2 and m.line(100000) == 100001
    assert m.line(0) is None and m.line(100001) is None
    m = load._LineMap()
    # Records 1-3 on lines 2-4, an empty line 5, record 4 on lines 6-7 (a
    # quoted line break), records 5-6 on lines 8-9.
    for line in (2, 3, 4, 6, 8, 9):
        m.add(line)
    assert [m.line(r) for r in range(1, 7)] == [2, 3, 4, 6, 8, 9]
    assert list(m.records) == [1, 4, 5], list(m.records)
    # Through load_csv: the bad row names its CSV line after an empty line
    # and a quoted line break.
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_S", [("ID", "INTEGER"), ("T", "VARCHAR(9)")])
    tmp, path = bl._csv('id,t\n1,a\n\n2,"b\nc"\n3,d\nx,e\n5,f\n')
    try:
        made = []
        real = load._LineMap
        with mock.patch.object(load, "_LineMap",
                               lambda: made.append(real()) or made[-1]):
            res = load.load_csv(c, "ICX_S", path, max_errors=1)
    finally:
        bl.shutil.rmtree(tmp)
    assert res.inserted == 4 and res.bad_rows[0]["row"] == 4, res.bad_rows
    assert res.bad_rows[0]["line"] == 7, res.bad_rows
    assert list(made[0].records) == [1, 2, 3], list(made[0].records)
    print("ok   SPARSE CSV LINE MAP: one entry per change of step")


# ------------------------------------------------------- RULE KEYS

def _doc_with(change):
    import copy
    import json as _json
    doc = copy.deepcopy(load.document())
    change(doc)
    tmp = bl.tempfile.mkdtemp()
    path = os.path.join(tmp, "bulk-load.json")
    with open(path, "w", encoding="utf-8") as f:
        _json.dump(doc, f)
    return tmp, path


def _set(section, key, value):
    def change(doc):
        doc[section][key] = value
    return change


def _row(section, key, value, k=0):
    def change(doc):
        doc[section][k][key] = value
    return change


def test_unknown_rule_key_or_value_is_refused():
    # RULE KEYS (review of jdbc #1117): a key or a value of bulk-load.json
    # that the reader does not implement is a LoadRulesError when the file
    # loads, never a hard-coded behaviour in silence.
    def limit(doc):
        doc["type_rules"][0]["limits"][0]["stat"] = "max_digits"
    cases = [
        ("csv_rules has the key 'comment'", _set("csv_rules", "comment", "#")),
        ("unquoted_empty", _set("csv_rules", "unquoted_empty", "empty_string")),
        ("quoted_empty", _set("csv_rules", "quoted_empty", "null")),
        ("csv_rules.encoding", _set("csv_rules", "encoding", "latin9")),
        ("record_ends", _set("csv_rules", "record_ends", ["\n"])),
        ("strip_bom", _set("csv_rules", "strip_bom", "yes")),
        ("skip_empty_lines", _set("csv_rules", "skip_empty_lines", 1)),
        ("conflict_kind", _set("csv_rules", "conflict_kind", "json")),
        ("null_kind", lambda d: d.__setitem__("null_kind", "blob")),
        ("escape_rules has the key 'quote'", _set("escape_rules", "quote", '"')),
        ("escape_rules.escape", _set("escape_rules", "escape", "\\\\")),
        ("escape_rules.delimiter", _set("escape_rules", "delimiter", "\u00a7")),
        ("escaped_characters", _set("escape_rules", "escaped_characters",
                                    ["ab"])),
        ("the encoding 'latin1'", _row("column_encodings", "encoding",
                                       "latin1")),
        ("the form 'scientific'", _row("float_text_rules", "form",
                                       "scientific")),
        ("the kind 'bytes'", _row("text_rules", "kind", "bytes")),
        ("ignore_case", _row("value_refusals", "ignore_case", "yes")),
        ("max_digits", limit),
        ("template placeholder {max_len}", _row("type_rules", "template",
                                                "VARCHAR({max_len})", 5)),
        ("placeholder {rows}", _row("using_options", "value", "{rows}", 12)),
    ]
    for want, change in cases:
        tmp, path = _doc_with(change)
        try:
            exc = _raises(load.LoadRulesError, load.document, path)
        finally:
            bl.shutil.rmtree(tmp)
        assert want in str(exc) and "does not implement" in str(exc), \
            (want, str(exc))
    # The shipped file passes, and the stats of a column are the known ones.
    load.document(load._file_path())
    assert set(load._Col("A", None).stats()) == load._STATS
    print("ok   RULE KEYS: %d unknown keys or values refused at load time"
          % len(cases))


# ------------------------------------------------------- NAME TRIM

def test_blanks_around_a_plain_name_are_not_part_of_it():
    # NAME TRIM (review of jdbc #1117): as in SQL, blanks around a name are
    # not part of it. The trim is in the one fold function, so the catalog
    # and the load agree. A quoted name keeps the blanks inside its quotes.
    cdoc = load.catalog.document()
    fold = load.catalog.fold_name
    assert fold(cdoc, "UPPERCASE", " admin ") == "ADMIN"
    assert fold(cdoc, "UPPERCASE", "\tid\r\n") == "ID"
    assert fold(cdoc, "UPPERCASE", ' "a b" ') == "a b"
    assert fold(cdoc, "UPPERCASE", '" a "') == " a "
    srv, c = _conn()
    # The catalog API: a named parameter folds with the trim.
    assert load.catalog._fold_params(c, {"schema": " admin ",
                                         "relation": ' "Mixed" '}) == \
        {"schema": "ADMIN", "relation": "Mixed"}
    # The load: table, columns, mapping keys and a CSV header.
    res = load.load_rows(c, " icx_t ", [(1, "a")], columns=["id ", " name"])
    assert res.created and res.table == '"ADMIN"."ICX_T"', res
    assert [n for n, _t in srv.tables[("ADMIN", "ICX_T")]] == ["ID", "NAME"]
    res = load.load_rows(c, "ICX_T", [{" id": 2, "name ": "b"}])
    assert res.inserted == 1 and not res.created, res
    tmp, path = bl._csv("id, name\n3,c\n")
    try:
        res = load.load_csv(c, "icx_t", path)
    finally:
        bl.shutil.rmtree(tmp)
    assert res.inserted == 1 and not res.created, res
    assert sorted(srv.data[("ADMIN", "ICX_T")]) == [(1, "a"), (2, "b"),
                                                    (3, "c")]
    # A quoted name keeps its blanks; blanks outside the quotes go.
    res = load.load_rows(c, ' "icx q" ', [(1,)], columns=['" a b "'])
    assert res.table == '"ADMIN"."icx q"', res
    assert [n for n, _t in srv.tables[("ADMIN", "icx q")]] == [" a b "]
    # The refusals read the trimmed name: ' "a.b" ' is quoted, " a.b " is
    # a plain dotted name, and a name of blanks only is empty.
    sent = len(srv.sent)
    exc = _raises(core.ProgrammingError, load.load_rows, c, " a.b ",
                  [(1,)], columns=["id"])
    assert "'.'" in str(exc), exc
    for name in ("   ", "\t"):
        _raises(core.ProgrammingError, load.load_rows, c, name, [(1,)],
                columns=["id"])
        _raises(core.ProgrammingError, load.load_rows, c, "T", [(1,)],
                columns=[name])
    exc = _raises(core.ProgrammingError, load.load_rows, c, "ICX_T",
                  [(1, 2)], columns=["id", " id "])
    assert "same name" in str(exc), exc
    assert not [q for q in srv.sent[sent:] if "INSERT" in q.upper()
                or "CREATE" in q.upper()], srv.sent[sent:]
    res = load.load_rows(c, ' "icx.d" ', [(1,)], columns=["id"])
    assert res.table == '"ADMIN"."icx.d"', res
    print("ok   NAME TRIM: blanks around a plain name go, in the catalog "
          "and the load")


# ------------------------------------------------------- PARSER ABORT

def test_parser_abort_then_error_reads_on_to_z():
    # CATALOG-AND-LOAD.md 7.5 rule 2: when the bad rows reach MAXERRORS the
    # server sends 'x' (parser abort), then the error 'E' and 'Z'. The
    # driver reads on to 'Z', raises the server error from 'E' and keeps
    # the connection usable. A driver that stops at 'x' can restart NPS 7.2.
    import hostile_frames_739_test as h
    err = h.fr(b"E", b"ERROR:  External Table : count of bad input rows "
                     b"reached maxerrors limit\n\0")
    good = h.P + h.ONE + h.fr(b"D", b"\x80" + h.val(b"r2")) + \
        h.tag(b"SELECT") + h.Z
    out, conn = h.run([b"x" + b"\0" * 8 + err + h.Z, good],
                      sqls=("insert 1", "select 2"))
    assert out[0][0] is core.ServerProgrammingError, out
    assert "reached maxerrors limit" in out[0][1], out
    assert out[1] == ("ok", (["r2"],)), out
    assert conn._sock is not None
    print("ok   PARSER ABORT: x, E, Z gives the server error; the "
          "connection stays usable")


if __name__ == "__main__":
    test_datestyle_guard_reads_comments_as_blanks()
    test_cursor_refuses_commented_datestyle_before_send()
    test_plain_dotted_name_is_refused_before_any_file_or_statement()
    test_server_error_keeps_its_sqlstate_below_max_errors()
    test_no_verbatim_prefix_in_sql_paths()
    test_file_guard_compares_one_form_on_windows()
    test_no_hard_coded_posix_paths()
    test_local_data_dir_containment_compares_one_form_on_windows()
    test_cancel_keeps_the_work_dir_until_the_drain()
    test_log_failure_during_a_load_is_a_warning()
    test_dotted_name_is_refused_in_every_position()
    test_warning_line_holds_no_row_value()
    test_verbatim_dotdot_cannot_escape_local_data_dir()
    test_datestyle_guard_reads_a_quoted_name()
    test_bad_rows_error_message_holds_no_field_value()
    test_value_refusal_messages_hold_no_field_value()
    test_executemany_bulk_error_holds_no_field_value()
    test_local_data_dir_bad_rows_without_the_secure_walk()
    test_csv_line_map_is_sparse()
    test_unknown_rule_key_or_value_is_refused()
    test_blanks_around_a_plain_name_are_not_part_of_it()
    test_parser_abort_then_error_reads_on_to_z()
