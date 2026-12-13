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
import local_data_dir_test as ldd  # noqa: E402
from smartwire import catalog  # noqa: E402


# B1 (owner rule): names follow the SQL identifier rules. A plain name
# folds to the server's identifier_case; a name in double quotes keeps its
# case ("" is a quote inside). The SQL quotes the resolved name.

def test_names_follow_identifier_rules():
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_T", [("ID", "INTEGER"), ("NAME", "VARCHAR(10)")])
    # A plain lower-case name loads the upper-case table: no second table.
    res = load.load_rows(c, "icx_t", [(1, "a")], columns=["id", "name"],
                         schema="admin")
    assert not res.created and res.inserted == 1, res
    assert res.table == '"ADMIN"."ICX_T"', res.table
    assert srv.data[("ADMIN", "ICX_T")] == [(1, "a")]
    assert not srv.created_sql and ("ADMIN", "icx_t") not in srv.tables
    # Mapping keys and a CSV header fold too.
    load.load_rows(c, "Icx_T", [{"id": 2, "Name": "b"}])
    path = os.path.join(bl.tempfile.mkdtemp(), "t.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("id,name\n3,c\n")
        assert load.load_csv(c, "icx_t", path).inserted == 1
    finally:
        bl.shutil.rmtree(os.path.dirname(path))
    assert sorted(srv.data[("ADMIN", "ICX_T")]) == [(1, "a"), (2, "b"), (3, "c")]
    # A quoted name keeps its case: a new table "icx_t" with column "id".
    res = load.load_rows(c, '"icx_t"', [(4,)], columns=['"id"'])
    assert res.created and ("ADMIN", "icx_t") in srv.tables, srv.tables.keys()
    assert srv.tables[("ADMIN", "icx_t")][0][0] == "id", srv.tables
    # "" inside a quoted name is one double quote; the SQL doubles it.
    res = load.load_rows(c, '"we""ird"', [(5,)], columns=["A"])
    assert ("ADMIN", 'we"ird') in srv.tables and res.table == '"ADMIN"."we""ird"'
    assert '"ADMIN"."we""ird"' in srv.created_sql[-1], srv.created_sql[-1]
    # Bad names are refused before any statement.
    sent = len(srv.sent)
    for bad in ('a"b', '"abc', '""', '"a"b"', 'abc"'):
        _raises(core.ProgrammingError, load.load_rows, c, bad, [(1,)],
                columns=["A"])
    _raises(core.ProgrammingError, load.load_rows, c, "ICX_T", [(1, 2)],
            columns=["id", "ID"])
    assert len(srv.sent) == sent, srv.sent[sent:]
    # The connection reads identifier_case ONCE, through the catalog path
    # (section 5.1): the catalog function reuses it, the load reuses it.
    assert [s for s in srv.sent if s.lower() == "select identifier_case"] == \
        ["SELECT identifier_case"], srv.sent
    assert catalog.identifier_case(c) == "UPPERCASE"
    assert len([s for s in srv.sent if s.lower() == "select identifier_case"]) \
        == 1, srv.sent
    # A lower-case server folds to lower case.
    srv2, c2 = _conn()
    srv2.identifier_case = "LOWERCASE"
    res = load.load_rows(c2, "Mixed", [(1,)], columns=["Id"])
    assert res.created and ("ADMIN", "mixed") in srv2.tables, srv2.tables
    assert srv2.tables[("ADMIN", "mixed")][0][0] == "id"
    # An identifier_case that no rule of the file knows is an error.
    srv3, c3 = _conn()
    srv3.identifier_case = "MIXEDCASE"
    sent3 = len(srv3.sent)
    _raises(catalog.CatalogError, load.load_rows, c3, "t", [(1,)], columns=["A"])
    assert not [x for x in srv3.sent[sent3:] if x.lower().startswith(
        ("create", "insert", "begin")) ], srv3.sent[sent3:]
    print("ok   B1: a plain name folds to identifier_case, a quoted name "
          "keeps its case, \"\" is a quote; bad names are refused")


# Contract section 5.1: the load and the catalog fold a name with ONE
# function, smartwire.catalog.fold_name, which folds each character on its
# own and keeps a character with no single-character form (ss in Strasse).
# NPS stores icx_load_straße as ICX_LOAD_STRAßE, not ICX_LOAD_STRASSE.

def test_load_folds_with_the_catalog_function():
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_LOAD_STRA\u00dfE", [("ID", "INTEGER")])
    res = load.load_rows(c, "icx_load_stra\u00dfe", [(1,)], columns=["id"])
    assert not res.created and res.inserted == 1, res
    assert res.table == '"ADMIN"."ICX_LOAD_STRA\u00dfE"', res.table
    assert srv.data[("ADMIN", "ICX_LOAD_STRA\u00dfE")] == [(1,)]
    assert ("ADMIN", "ICX_LOAD_STRASSE") not in srv.tables, srv.tables.keys()
    # A new table gets the same name the catalog would look for.
    res = load.load_rows(c, "icx_load_ma\u00dfe", [(1,)], columns=["a"])
    assert res.created and ("ADMIN", "ICX_LOAD_MA\u00dfE") in srv.tables, \
        srv.tables.keys()
    doc = catalog.document()
    assert catalog.fold_name(doc, "UPPERCASE", "icx_load_ma\u00dfe") == \
        "ICX_LOAD_MA\u00dfE"
    # One source: the load has no fold rows of its own.
    assert "identifier_folds" not in load.document()
    # Mutation proof (the load must call catalog.fold_name): when the
    # catalog fold is broken, the load result changes.
    real = catalog.fold_name
    try:
        catalog.fold_name = lambda d, case, text: text + "_BROKEN"
        srv2, c2 = _conn()
        res = load.load_rows(c2, "icx_one", [(1,)], columns=["a"])
        assert res.created and ("ADMIN", "icx_one_BROKEN") in srv2.tables, \
            srv2.tables.keys()
    finally:
        catalog.fold_name = real
    print("ok   5.1: the load folds with catalog.fold_name (sharp s stays, "
          "one source, the mutation shows)")


# Review of PR #1110, N2: catalog.fold_name is the ONLY parser of a quoted
# name. The load adds three refusals BEFORE the call (a ProgrammingError,
# no statement sent): an empty quoted name, a plain name with a double
# quote inside, and a quoted name that is not complete. The catalog gives
# a name for the first two, so the load must refuse them itself.

def test_one_parser_for_names_and_three_extra_refusals():
    assert not hasattr(load, "_QUOTED_NAME_RE"), "a second quoted-name parser"
    srv, c = _conn()
    doc = catalog.document()
    # The catalog accepts these, the load must not.
    assert catalog.fold_name(doc, "UPPERCASE", '""') == ""
    assert catalog.fold_name(doc, "UPPERCASE", 'abc"') == 'ABC"'
    assert catalog.fold_name(doc, "UPPERCASE", 'a"b') == 'A"B'
    catalog.identifier_case(c)              # the read of the case is no write
    sent = len(srv.sent)
    for bad in ('""', 'abc"', 'a"b', '"abc', '"a"b"'):
        for kw in ({"table": bad}, {"schema": bad}):
            args = dict(table="ICX_T", schema=None, columns=["A"])
            args.update(kw)
            exc = _raises(core.ProgrammingError, load.load_rows, c,
                          args["table"], [(1,)], columns=args["columns"],
                          schema=args["schema"])
            assert repr(bad) in str(exc) or bad in str(exc), exc
        _raises(core.ProgrammingError, load.load_rows, c, "ICX_T", [(1,)],
                columns=[bad])
    assert len(srv.sent) == sent, srv.sent[sent:]
    assert not srv.created_sql and not srv.inserts
    # A valid quoted name is read by catalog.fold_name and by nothing else:
    # when the catalog function changes, the load result changes.
    real = catalog.fold_name
    seen = []
    try:
        def fake(d, case, text):
            seen.append(text)
            return "FROM_CATALOG"
        catalog.fold_name = fake
        srv2, c2 = _conn()
        res = load.load_rows(c2, '"we""ird"', [(1,)], columns=["A"])
        assert res.table == '"ADMIN"."FROM_CATALOG"', res.table
        assert '"we""ird"' in seen, seen
    finally:
        catalog.fold_name = real
    print("ok   N2: one parser (catalog.fold_name); the load refuses \"\", "
          "abc\" , a\"b and a lone quote before any statement")


# N3: two names that are one column never reach the server.

def test_duplicate_column_names_are_refused_before_the_file():
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_D", [("A", "INTEGER"), ("B", "INTEGER")])
    before = bl._leftovers()
    sent = len(srv.sent)
    path = os.path.join(bl.tempfile.mkdtemp(), "d.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("a,a\n1,2\n")
        exc = _raises(core.ProgrammingError, load.load_csv, c, "icx_d", path)
        assert "given twice" in str(exc), exc
        # Also a new table (the check was only there before).
        exc = _raises(core.ProgrammingError, load.load_csv, c, "icx_new", path)
        assert "given twice" in str(exc), exc
    finally:
        bl.shutil.rmtree(os.path.dirname(path))
    for cols in (["a", "A"], ["a", "a"], ["A", "a"]):
        for table in ("icx_d", "icx_new_d"):
            _raises(core.ProgrammingError, load.load_rows, c, table,
                    [(1, 2)], columns=cols)
    assert not srv.inserts and not srv.created_sql, (srv.inserts, srv.created_sql)
    assert not [x for x in srv.sent[sent:] if x.lower().startswith(
        ("insert", "create")) ], srv.sent[sent:]
    assert bl._leftovers() == before, "a temporary file was written"
    print("ok   N3: a,a (or a and A) into an existing or a new table is "
          "refused before any file is written")


# N4: with autocommit off the INSERT ran in the caller's transaction, so
# the message must say that and name rollback().

def test_not_served_message_names_rollback_without_autocommit():
    srv, c = _conn(autocommit=False)
    srv.read_file = False
    srv.add_table("ADMIN", "ICX_NS", [("I", "INTEGER")])
    exc = _raises(core.OperationalError, load.load_rows, c, "ICX_NS", [(1,)])
    assert "nothing is loaded" not in str(exc), exc
    assert "rollback()" in str(exc) and "open transaction" in str(exc), exc
    c.rollback()
    srv2, c2 = _conn()         # autocommit: the helper's own transaction
    srv2.read_file = False
    srv2.add_table("ADMIN", "ICX_NS", [("I", "INTEGER")])
    exc = _raises(core.OperationalError, load.load_rows, c2, "ICX_NS", [(1,)])
    assert "rolled back" in str(exc) and "nothing is loaded" not in str(exc), exc
    print("ok   N4: the not-served message says where the rows are")


# N6: the login read of identifier_case is kept, so the load (and the
# catalog) send no second query. core.py names the same attribute as
# catalog.py; a change of one name must break this test.

def test_login_value_seeds_the_catalog_cache():
    src = open(os.path.join(HERE, "..", "driver-src", "smartwire",
                            "core.py"), encoding="utf-8").read()
    assert "self.%s = c1.strip()" % catalog._CASE_ATTR in src, \
        "the login does not keep identifier_case for the catalog"
    srv, c = _conn()
    setattr(c, catalog._CASE_ATTR, "LOWERCASE")    # what the login sets
    res = load.load_rows(c, "Seeded", [(1,)], columns=["Id"])
    assert ("ADMIN", "seeded") in srv.tables, srv.tables
    assert not [x for x in srv.sent if x.lower() == "select identifier_case"], \
        srv.sent
    print("ok   N6: a connection that knows identifier_case sends no "
          "second query")


# NPS ends a '--' comment at a bare CR as well as at LF (proven live on NPS
# 7.2 and 11.2: 'SELECT 1 AS a --x\\r, 2 AS b' gives two columns). A driver
# scanner that waits for LF alone reads code as comment: a lexer differential.
# Three scanners of core.py, each with a test that fails when its site goes
# back to LF only.

def test_dash_comment_ends_at_cr_in_the_fragment_check():
    # catalog._check_fragment and core._code_positions.
    for bad in ('x --c\r; DROP TABLE t', 'x --c\r\n; DROP TABLE t',
                'x --c\n; DROP TABLE t'):
        _raises(catalog.CatalogError, catalog._check_fragment, "f", bad, False)
    # the ';' after the CR is code; after only a LF-less comment it is not
    assert 13 in core._code_positions("SELECT 1 --c\r; SELECT 2")
    assert 13 not in core._code_positions("SELECT 1 --c;; SELECT 2")
    _raises(catalog.CatalogError, catalog._check_fragment, "f", "x --c", False)
    print("ok   CR: a '--' comment ends at CR in the fragment check")


def test_dash_comment_ends_at_cr_in_the_placeholder_converter():
    out, _ = core.convert_paramstyle("format", "SELECT 1 --c\r, %s")
    assert out == "SELECT 1 --c\r, $1", out
    out, _ = core.convert_paramstyle("format", "SELECT 1 --c\n, %s")
    assert out == "SELECT 1 --c\n, $1", out
    out, _ = core.convert_paramstyle("format", "SELECT 1 --c, %s")
    assert out == "SELECT 1 --c, %s", out     # still a comment: no CR, no LF
    assert core._placeholder_positions("SELECT 1 --c\r, ?") == [15]
    assert core._placeholder_positions("SELECT 1 --c, ?") == []
    print("ok   CR: the placeholder converter binds a ? and a %s after '--c' CR")


def test_dash_comment_ends_at_cr_in_the_first_keyword_scanner():
    assert core._first_keyword("--c\r SELECT 1") == "SELECT"
    assert core._first_keyword("--c\rCOMMIT") == "COMMIT"
    assert core._first_keyword("--c\nCOMMIT") == "COMMIT"
    assert core._first_keyword("--c COMMIT") == ""
    print("ok   CR: the first-keyword scanner sees the keyword after '--c' CR")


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


# N1: during a load of the helper, the server may write only into the
# helper's private work directory: no log file elsewhere, no unload.

def _expecting(tmp):
    work = os.path.join(tmp, "work")
    os.mkdir(work, 0o700)
    data = os.path.join(work, "rows.txt")
    with open(data, "wb") as f:
        f.write(b"1\n")
    return work, data


def test_load_writes_only_into_its_work_directory():
    with bl.tempfile.TemporaryDirectory() as tmp:
        tmp = os.path.realpath(tmp)
        work, data = _expecting(tmp)
        other = os.path.join(tmp, "other")
        os.mkdir(other)
        # A log file outside the work directory: refused, nothing written.
        conn, _w, stream = ldd._conn(
            ldd._e_frame(other, "T", b"LOG") + ldd.READY, None)
        conn._ext_expect(data)
        exc = ldd._run(conn)
        assert exc is not None and "work directory" in str(exc), exc
        assert os.listdir(other) == [], os.listdir(other)
        assert stream.read() == b"", "the driver did not read to 'Z'"
        # A relative name that leaves the work directory: refused.
        conn, _w, stream = ldd._conn(
            ldd._e_frame(work, "../T", b"LOG") + ldd.READY, None)
        conn._ext_expect(data)
        assert ldd._run(conn) is not None
        assert sorted(os.listdir(tmp)) == ["other", "work"], os.listdir(tmp)
        # The log file inside the work directory is written.
        conn, _w, stream = ldd._conn(
            ldd._e_frame(work, "T", b"LOG") + ldd.READY, None)
        conn._ext_expect(data)
        assert ldd._run(conn) is None
        assert open(os.path.join(work, "T.nzlog"), "rb").read() == b"LOG"
        # An unload during the load: refused, no file is created.
        target = os.path.join(tmp, "unload.txt")
        conn, _w, stream = ldd._conn(
            ldd._u_frame(target, b"EVIL") + ldd.READY, None)
        conn._ext_expect(data)
        exc = ldd._run(conn)
        assert exc is not None and "unload" in str(exc), exc
        assert not os.path.exists(target), "the unload wrote a file"
        assert stream.read() == b"", "the driver did not read to 'Z'"
        # With no load of the helper, the old rules apply (no root set).
        conn, _w, stream = ldd._conn(
            ldd._e_frame(other, "T", b"LOG") + ldd.READY, None)
        assert ldd._run(conn) is None and os.listdir(other) == ["T.nzlog"]
    # End to end: the server writes the .nzlog of a bad row elsewhere.
    with bl.tempfile.TemporaryDirectory() as other:
        srv, c = _conn()
        srv.log_dir_override = os.path.realpath(other)
        srv.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
        exc = _raises(core.ProgrammingError, load.load_rows, c, "ICX_E",
                      [(1, "a"), (2, "toolong")], max_errors=1)
        assert "work directory" in str(exc), exc
        assert os.listdir(other) == [], os.listdir(other)
        assert srv.data[("ADMIN", "ICX_E")] == [], "the load kept rows"
        assert c._ext_expected_load is None and c._ext_expected_dir is None
    print("ok   N1: during a load the server writes only into the work "
          "directory: no log file elsewhere, no unload")


# N2: the executemany bulk path serves only its own file too.

class BulkPathNps(bl.LoadNps):
    """LoadNps plus the table probe and the SAMEAS INSERT of the #842
    executemany bulk path, through the real 'l' file exchange."""

    def _run(self, stmt):
        if stmt.lower() == "select * from icx_b limit 0":
            # One INT4 column (type 23), no row.
            body = bl.tx.struct.pack("!h", 1) + b"I\x00" + \
                bl.tx.struct.pack("!ihic", 23, -1, -1, b"\x00")
            self._frame(b"T", body)
            self._tag("SELECT 0")
            return True
        m = bl.re.match(r"(?is)INSERT INTO icx_b SELECT \* FROM EXTERNAL " +
                        bl.LIT + r" SAMEAS icx_b USING \((.*)\)$", stmt)
        if m:
            path = bl._unlit(m.group(1))
            opts = m.group(2)
            self.inserts.append(stmt)
            self.ext = {"buf": b"", "key": ("ADMIN", "ICX_B"),
                        "defs": [("I", "INTEGER")],
                        "maxerr": int(bl.re.search(r"MAXERRORS (\d+)", opts).group(1)),
                        "logdir": bl._unlit(bl.re.search(r"LOGDIR " + bl.LIT, opts).group(1))}
            asked = self.ask_path or path
            self.out += (b"l" + bl.MARK + bl.MARK + asked.encode() + b"\x00" +
                         bl.i32(1) + bl.i32(0) + bl.i32(65536))
            return "ext"
        m = bl.re.match(r"(?i)insert into icx_b values \(\s*(\d+)\)$", stmt)
        if m:
            if self.in_tx and self.aborted:
                return bl.tx.FakeNps._run(self, stmt)
            self.data[("ADMIN", "ICX_B")].append((int(m.group(1)),))
            self._tag("INSERT 0 1")
            return True
        return bl.LoadNps._run(self, stmt)


def test_executemany_bulk_serves_only_its_file():
    sets = [(k,) for k in range(25)]
    # The bulk path works and serves its own file.
    srv = BulkPathNps()
    srv.add_table("ADMIN", "ICX_B", [("I", "INTEGER")])
    c = bl.tx._connection(srv, autocommit=True)
    c.cursor().executemany("INSERT INTO icx_b VALUES (?)", sets)
    assert len(srv.inserts) == 1 and len(srv.files) == 1, srv.sent
    assert sorted(srv.data[("ADMIN", "ICX_B")]) == sets
    assert c._ext_expected_load is None and c._ext_expected_dir is None
    # A server that asks for another client file gets no byte of it.
    with bl.tempfile.TemporaryDirectory() as tmp:
        secret = os.path.join(tmp, "secret.txt")
        with open(secret, "wb") as f:
            f.write(b"DUMMY-SECRET-1110\n")
        srv = BulkPathNps()
        srv.ask_path = secret
        srv.add_table("ADMIN", "ICX_B", [("I", "INTEGER")])
        c = bl.tx._connection(srv, autocommit=True)
        try:
            c.cursor().executemany("INSERT INTO icx_b VALUES (?)", sets)
        except core.Error:
            pass  # a refusal may end the batch; the file is the point
        assert not any(b"DUMMY-SECRET" in f for f in srv.files), srv.files
        assert srv.files == [], "the driver served a file"
        assert c._ext_expected_load is None and c._ext_expected_dir is None
    print("ok   N2: the executemany bulk path serves only its own file")


# N3: transaction() of a pooled connection gives the pooled connection.

def test_pooled_transaction_yields_the_lease():
    from pool_977_test import _pool
    from smartwire import pool as pool_mod
    pool = _pool(max_size=1)
    lease = pool.acquire()
    with lease.transaction() as conn:
        assert conn is lease, "transaction() gave %r, not the lease" % (conn,)
        assert isinstance(conn, pool_mod.PooledConnection)
        cur = conn.cursor()
        cur.execute("SELECT 1")
    lease.close()
    # The cursor of the block is tracked by the lease: it is closed now.
    _raises(core.InterfaceError, cur.execute, "SELECT 1")
    # A block on a returned lease raises; it never reaches the session.
    _raises(core.InterfaceError, lease.transaction)
    pool.close()
    print("ok   N3: pooled.transaction() gives the lease; its cursors end "
          "with the lease")


# N4: statusmessage as NPS gives it (the docstring says the same).

def test_statusmessage_timing():
    import api_items_test as api
    import stream_408_test as st
    # A result that came whole in execute(): the tag is there at once.
    srv, c = api._conn()
    cur = c.cursor()
    cur.execute("select 5")
    assert cur.statusmessage == "SELECT 1", cur.statusmessage
    # A streamed result: None until the last row is read.
    srv2 = st.StreamNps()
    c2 = st.base._connection(srv2)
    cur2 = c2.cursor()
    cur2.fetch_size = 10
    cur2.execute("SELECT GEN 50")
    assert cur2.statusmessage is None, cur2.statusmessage
    cur2.fetchall()
    assert cur2.statusmessage == "SELECT", cur2.statusmessage
    # A failed later statement of a SQL text keeps the earlier tag.
    try:
        cur.execute("insert into t values (3); select 1/0")
    except core.DatabaseError:
        pass
    assert cur.statusmessage == "INSERT 0 1", cur.statusmessage
    # A failed single statement leaves None.
    try:
        cur.execute("select 1/0")
    except core.DatabaseError:
        pass
    assert cur.statusmessage is None, cur.statusmessage
    doc = core.Cursor.statusmessage.__doc__
    assert "only after the caller has read it to the end" not in doc, doc
    assert "keeps the tag" in doc and "fetch_size" in doc, doc
    print("ok   N4: statusmessage: at once for a whole result, after the "
          "last row of a streamed one; a failed later statement keeps the "
          "earlier tag")


# N5: an empty load gives no value to take a column type from.

def test_empty_load_needs_the_types():
    srv, c = _conn()
    exc = _raises(core.ProgrammingError, load.load_rows, c, "ICX_EMPTY", [],
                  columns=["A", ("B", "INTEGER")])
    assert "column A" in str(exc) and "B" not in str(exc).split("column")[1], exc
    assert ("ADMIN", "ICX_EMPTY") not in srv.tables and not srv.created_sql
    # load_csv with a header and no row: the same.
    path = os.path.join(bl.tempfile.mkdtemp(), "e.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("A,B\n")
        exc = _raises(core.ProgrammingError, load.load_csv, c, "ICX_EMPTY",
                      path)
        assert "column A" in str(exc), exc
        assert not srv.created_sql
    finally:
        bl.shutil.rmtree(os.path.dirname(path))
    # With every type given, the empty load creates the table.
    res = load.load_rows(c, "ICX_EMPTY", [], columns=[("A", "NVARCHAR(5)"),
                                                      ("B", "INTEGER")])
    assert res.created and (res.sent, res.inserted) == (0, 0), res
    # Rows whose values are all NULL still take the null_kind rule.
    res = load.load_rows(c, "ICX_NULLS", [(None,)], columns=["A"])
    assert res.created and res.inserted == 1, res
    print("ok   N5: an empty load that must create a table refuses a column "
          "with no type and no value")


# N6: NPS nests block comments (live on NPS 7.2 and 11.2):
#   SELECT 1 /* a /* nested */ abort */  -> one row
#   SELECT 2 /* a /* b */                -> ERROR: Unterminated /* comment

def test_nested_block_comments_as_the_server():
    sql = "SELECT 1 /* a /* nested */ abort */"
    assert core._tx_end_statements(sql, rollback_fast_path=True) == (0, 0)
    assert core._tx_end_statements("COMMIT; /* a /* b */ */ ROLLBACK") == (1, 1)
    assert core._first_keyword("/* a /* b */ x */ COMMIT") == "COMMIT"
    q = "SELECT ? /* a /* ? */ ? */ , ?"
    assert core._placeholder_positions(q) == [q.index("?"), q.rindex("?")]
    _raises(core.ProgrammingError, core._code_positions, "SELECT 2 /* a /* b */")
    # In a transaction() block the text runs: no false ROLLBACK refusal.
    import api_items_test as api
    srv, c = api._conn()
    with c.transaction():
        c.cursor().execute(sql)
    assert sql in srv.sent, srv.sent
    print("ok   N6: block comments nest as on NPS; a word in a nested "
          "comment is no statement")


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
