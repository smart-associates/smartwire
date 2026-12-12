"""Offline: the bulk-load helper load_rows / load_csv (CATALOG-AND-LOAD.md
section 7) and its rules file bulk-load.json (section 7.3).

Runs the REAL load module, catalog module, Cursor, Connection and the
external-table exchange (xferTable) against a scripted NPS server. The
server sends the 'l' frame, reads the file bytes that the driver sends,
parses them with the escape rules, checks each value against its column
type as NPS does, writes the .nzlog of the bad rows ('e' frame), and
answers MAXERRORS as NPS 7.2 and 11.2 do (a statement error when the bad
rows REACH the limit; MAXERRORS 0 = no limit). No appliance is necessary.
Run: python3 test/bulk_load_test.py
"""
import copy
import datetime
import glob
import json
import os
import re
import shutil
import sys
import tempfile
from decimal import Decimal

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import transactions_146_test as tx  # noqa: E402
from transactions_146_test import core  # noqa: E402
from smartwire import load, catalog  # noqa: E402

i32 = core.i_pack
MARK = b"\x00\x00\x00\x00"
TEXT = 25
COLUMN_NAMES = ["DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM",
                "ATTNAME", "FORMAT_TYPE", "ATTNOTNULL", "COLDEFAULT",
                "DESCRIPTION", "ATTTYPID", "ATTCOLLENG"]
LIT = r"'((?:[^']|'')*)'"
IDENT = r'"((?:[^"]|"")*)"'


def _unlit(text):
    return text.replace("''", "'")


def _unident(text):
    return text.replace('""', '"')


def _split_defs(text):
    """'"A" BIGINT, "B" NUMERIC(3,1)' -> [(A, BIGINT), (B, NUMERIC(3,1))]."""
    return [(_unident(n), t.strip()) for n, t in re.findall(
        r'"((?:[^"]|"")*)" ([A-Z][A-Z ]*(?:\([0-9, ]+\))?)', text)]


def parse_file(data):
    """The records of the load file, read with the escape rules of NPS:
    '\\' escapes the next byte; an unescaped '|' ends a field; an
    unescaped LF ends a record; the unescaped field \\N is NULL."""
    records, fields, buf, raw, i = [], [], bytearray(), bytearray(), 0
    while i < len(data):
        b = data[i:i + 1]
        if b == b"\\" and i + 1 < len(data):
            buf += data[i + 1:i + 2]
            raw += data[i:i + 2]
            i += 2
            continue
        i += 1
        if b in (b"|", b"\n"):
            fields.append(None if bytes(raw) == b"\\N" else bytes(buf))
            buf, raw = bytearray(), bytearray()
            if b == b"\n":
                records.append(fields)
                fields = []
            continue
        buf += b
        raw += b
    assert not fields and not buf, "the file does not end with a record end"
    return records


def check_value(sql_type, raw):
    """(value, None) or (None, reason) as the NPS external-table reader."""
    if raw is None:
        return None, None
    t = sql_type.upper()
    try:
        if t in ("BIGINT", "INTEGER"):
            if not re.fullmatch(rb"-?[0-9]+", raw):
                return None, "bad integer"
            return int(raw), None
        m = re.fullmatch(r"NUMERIC\((\d+),(\d+)\)", t)
        if m:
            mm = re.fullmatch(rb"-?([0-9]+)(?:\.([0-9]+))?", raw)
            if not mm or len(mm.group(2) or b"") > int(m.group(2)):
                return None, "bad numeric"
            return Decimal(raw.decode()), None
        if t in ("DOUBLE PRECISION", "REAL"):
            v = float(raw)
            if v != v:
                return None, "bad float"
            return (0.0 if t == "REAL" and v in (float("inf"), float("-inf"))
                    else v), None
        if t == "BOOLEAN":
            return {b"1": True, b"0": False}[raw], None
        if t.startswith(("VARCHAR", "CHARACTER VARYING", "CHAR")):
            v = raw.decode("iso8859_15")
        elif t.startswith(("NVARCHAR", "NATIONAL")) or \
                t in ("JSON", "JSONB", "JSONPATH"):
            # NPS 11.2 reads JSON, JSONB and JSONPATH as UTF-8 (live).
            v = raw.decode("utf-8")
        elif t.startswith(("VARBINARY", "BINARY")):
            v = bytes(raw)
        else:
            v = raw.decode("ascii")
        m = re.search(r"\((\d+)\)$", t)
        if m and len(v) > int(m.group(1)):
            return None, "value too long"
        return v, None
    except (ValueError, KeyError, UnicodeDecodeError):
        return None, "bad value"


class LoadNps(tx.FakeNps):
    """The scripted NPS session of the load tests."""

    def __init__(self):
        tx.FakeNps.__init__(self)
        self.version = "Release 11.2.1.10 [Build 300]"
        self.tables = {}           # (schema, table) -> [(name, type)]
        self.data = {}             # (schema, table) -> [row tuple]
        self.kinds = {}            # (schema, table) -> 'TABLE' or 'VIEW'
        self.tx_tables = None      # the table state at BEGIN
        self.ext = None
        self.ask_path = None       # ask for another file than the SQL names
        self.honour_maxerrors = True
        self.read_file = True      # False: answer the INSERT with no 'l'
        self.extra_count = 0       # added to the count of the INSERT tag
        self.log_dir_override = None  # write the .nzlog to another directory
        self.created_sql = []
        self.inserts = []
        self.files = []

    def add_table(self, schema, table, defs, kind="TABLE"):
        self.tables[(schema, table)] = list(defs)
        self.data[(schema, table)] = []
        self.kinds[(schema, table)] = kind

    # -- wire ----------------------------------------------------------
    def write(self, buf):
        buf = bytes(buf)
        if self.ext is not None:
            self.ext["buf"] += buf
            self._ext_progress()
            return
        if buf == core.TERMINATE_MSG:
            return
        assert buf[:1] == b"P", buf
        sql = buf[5:].rstrip(b"\x00").decode("utf-8")
        self.sent.append(sql)
        for stmt in [s.strip() for s in sql.split(";")]:
            if not stmt:
                continue
            r = self._run(stmt)
            if r == "ext":
                return          # 'Z' after the file exchange
            if not r:
                break
        self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"

    def _rows(self, names, rows):
        body = tx.struct.pack("!h", len(names))
        for n in names:
            body += n.encode() + b"\x00" + tx.struct.pack("!ihic", TEXT, -1, -1, b"\x00")
        self._frame(b"T", body)
        for row in rows:
            nb = (len(row) + 7) // 8
            present = sum(1 << (nb * 8 - 1 - i) for i, v in enumerate(row)
                          if v is not None)
            data = present.to_bytes(nb, "big")
            for v in row:
                if v is not None:
                    v = str(v).encode()
                    data += tx.struct.pack("!i", len(v) + 4) + v
            self._frame(b"D", data)
        self._tag("SELECT %d" % len(rows))

    # -- statements ----------------------------------------------------
    def _run(self, stmt):
        low = stmt.lower()
        head = low.split()[0]
        if head == "begin" and not self.in_tx:
            self.tx_tables = (copy.deepcopy(self.tables), copy.deepcopy(self.data))
        if head == "rollback" and self.in_tx and self.tx_tables is not None:
            self.tables, self.data = self.tx_tables
        if head == "commit" and self.in_tx and self.aborted and self.tx_tables:
            self.tables, self.data = self.tx_tables
        if head in ("begin", "commit", "rollback"):
            return tx.FakeNps._run(self, stmt)
        if self.in_tx and self.aborted:
            return tx.FakeNps._run(self, stmt)
        if low == "select version() as version":
            self._rows(["VERSION"], [[self.version]])
            return True
        if low == "select current_schema":
            self._rows(["CURRENT_SCHEMA"], [["ADMIN"]])
            return True
        m = re.match(r"(?is)select database, schema, name as relation.*from "
                     r"_v_relation_column where schema = \s*" + LIT +
                     r" and name = \s*" + LIT + r" order by attnum$", stmt)
        if m:
            key = (_unlit(m.group(1)), _unlit(m.group(2)))
            rows = []
            for k, (n, t) in enumerate(self.tables.get(key, ()), 1):
                rows.append(["DB1", key[0], key[1], self.kinds[key], k, n,
                             t, "f", None, None, 0, 0])
            self._rows(COLUMN_NAMES, rows)
            return True
        # The catalog 'tables' query (the case check of the target name).
        m = re.match(r"(?is)select database, schema, tablename, objtype.*"
                     r"from _v_table where schema like \s*" + LIT, stmt)
        if m:
            schema = _unlit(m.group(1)).replace("\\", "")
            rows = [["DB1", s, t, "TABLE", "ADMIN", None, 200001 + k]
                    for k, (s, t) in enumerate(sorted(self.tables))
                    if s == schema and self.kinds[(s, t)] != "VIEW"]
            self._rows(["DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER",
                        "DESCRIPTION", "OBJID"], rows)
            return True
        m = re.match(r"(?s)CREATE TABLE " + IDENT + r"\." + IDENT +
                     r" \((.*)\) DISTRIBUTE ON RANDOM$", stmt)
        if m:
            key = (_unident(m.group(1)), _unident(m.group(2)))
            if key in self.tables:
                return self._fail("table %s exists" % key[1])
            self.created_sql.append(stmt)
            self.add_table(key[0], key[1], _split_defs(m.group(3)))
            self._tag("CREATE TABLE")
            return True
        m = re.match(r"DROP TABLE " + IDENT + r"\." + IDENT + r"$", stmt)
        if m:
            key = (_unident(m.group(1)), _unident(m.group(2)))
            self.tables.pop(key, None)
            self.data.pop(key, None)
            self._tag("DROP TABLE")
            return True
        m = re.match(r"(?s)INSERT INTO " + IDENT + r"\." + IDENT +
                     r" \((.*?)\) SELECT \* FROM EXTERNAL " + LIT +
                     r" \((.*)\) USING \((.*)\)$", stmt)
        if m:
            self.inserts.append(stmt)
            key = (_unident(m.group(1)), _unident(m.group(2)))
            path = _unlit(m.group(4))
            defs = _split_defs(m.group(5))
            opts = m.group(6)
            maxerr = int(re.search(r"MAXERRORS (\d+)", opts).group(1))
            logdir = _unlit(re.search(r"LOGDIR " + LIT, opts).group(1))
            assert "REMOTESOURCE 'odbc'" in opts, opts
            if not self.read_file:
                self._tag("INSERT 0 %d" % 1)
                return True
            asked = self.ask_path or path
            self.ext = {"buf": b"", "key": key, "defs": defs,
                        "maxerr": maxerr, "logdir": logdir}
            self.out += (b"l" + MARK + MARK + asked.encode() + b"\x00" +
                         i32(1) + i32(0) + i32(65536))
            return "ext"
        return tx.FakeNps._run(self, stmt)

    def _ext_progress(self):
        buf = self.ext["buf"]
        i, data = 4, bytearray()         # the client version comes first
        while i + 4 <= len(buf):
            status = tx.struct.unpack("!i", buf[i:i + 4])[0]
            if status == core.EXTAB_SOCK_DATA:
                if i + 8 > len(buf):
                    return
                n = tx.struct.unpack("!i", buf[i + 4:i + 8])[0]
                if i + 8 + n > len(buf):
                    return
                data += buf[i + 8:i + 8 + n]
                i += 8 + n
            elif status == core.EXTAB_SOCK_DONE:
                self._ext_done(bytes(data))
                return
            elif status == core.EXTAB_SOCK_ERROR:
                if len(buf) < i + 12:
                    return
                self.ext = None
                self._fail("the client refused the load file")
                self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"
                return

    def _ext_done(self, data):
        ext, self.ext = self.ext, None
        self.files.append(data)
        good, bad = [], []
        for k, rec in enumerate(parse_file(data), 1):
            assert len(rec) == len(ext["defs"]), rec
            row, why = [], None
            for c, ((name, t), raw) in enumerate(zip(ext["defs"], rec), 1):
                v, why = check_value(t, raw)
                if why:
                    bad.append((k, c, t, why))
                    break
                row.append(v)
            if not why:
                good.append(tuple(row))
        if bad:
            log = "Found bad records\n\nbad #: input row #(byte offset)\n----\n"
            for n, (k, c, t, why) in enumerate(bad, 1):
                log += '%d: %d(1) [%d, %s] %s, "x"[|]\n' % (n, k, c, t, why)
            d = (self.log_dir_override or ext["logdir"]).encode() + b"\x00"
            body = log.encode()
            self.out += (b"e" + MARK + i32(len(d)) + d + b"T.ADMIN.DB1.nzlog\x00"
                         + i32(1) + i32(len(body)) + body + i32(0))
        if bad and self.honour_maxerrors and ext["maxerr"] and \
                len(bad) >= ext["maxerr"]:
            self._fail("External Table : count of bad input rows reached "
                       "maxerrors limit")
        else:
            self.data[ext["key"]].extend(good)
            self._tag("INSERT 0 %d" % (len(good) + self.extra_count))
        self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"


def _conn(autocommit=True, server=None, root=None):
    srv = server or LoadNps()
    c = tx._connection(srv, autocommit=autocommit)
    c._local_data_dir = root
    return srv, c


def _leftovers():
    return set(glob.glob(os.path.join(tempfile.gettempdir(), "smartwire-load-*")))


def _raises(exc_class, fn, *args, **kw):
    try:
        fn(*args, **kw)
    except exc_class as exc:
        return exc
    raise AssertionError("%s did not raise %s" % (fn.__name__, exc_class.__name__))


TEXTS = [None, "", "\\", "|", "\r", "\n", "\\N", "NULL", " a ", "x\r\ny",
         "€Š", "a\\|b"]


# ---------------------------------------------------------------- load_rows

def test_new_table_every_kind():
    before = _leftovers()
    srv, c = _conn()
    rows = [
        (1, 1.5, Decimal("12.345"), True, datetime.date(2024, 1, 2),
         datetime.datetime(2024, 1, 2, 3, 4, 5, 6), datetime.time(3, 4, 5),
         "a|b\\N\n", b"\x01|\\\n\xff"),
        (-9000000000, 1e-07, Decimal("-0.5"), False, datetime.date(1, 1, 1),
         datetime.datetime(1999, 12, 31, 23, 59, 59), datetime.time(0, 0),
         "€你", b""),
        (None, None, None, None, None, None, None, None, None),
    ]
    names = ["I", "F", "D", "B", "DT", "TS", "TM", "T", "BY"]
    res = load.load_rows(c, "ICX_NEW", rows, columns=names)
    assert (res.sent, res.inserted, res.rejected, res.created) == (3, 3, 0, True), res
    assert res.table == '"ADMIN"."ICX_NEW"', res.table
    want = ('CREATE TABLE "ADMIN"."ICX_NEW" ("I" BIGINT, "F" DOUBLE PRECISION, '
            '"D" NUMERIC(5,3), "B" BOOLEAN, "DT" DATE, "TS" TIMESTAMP, '
            '"TM" TIME, "T" NVARCHAR(6), "BY" VARBINARY(5)) DISTRIBUTE ON RANDOM')
    assert srv.created_sql == [want], srv.created_sql
    got = srv.data[("ADMIN", "ICX_NEW")]
    assert got[0][:4] == (1, 1.5, Decimal("12.345"), True), got[0]
    assert got[0][7] == "a|b\\N\n" and got[0][8] == b"\x01|\\\n\xff", got[0]
    assert got[1][7] == "€你" and got[1][8] == b"", got[1]
    assert got[2] == (None,) * 9, got[2]
    # One transaction of its own under autocommit: CREATE and INSERT.
    words = [s.split()[0].lower() for s in srv.sent]
    assert words[-4:] == ["begin", "create", "insert", "commit"], srv.sent
    assert "MAXERRORS 1 " in srv.inserts[0], srv.inserts[0]
    assert c.autocommit and not c.in_transaction
    assert _leftovers() == before, "the temporary directory is left"
    print("ok   load_rows: a new table from every kind, one transaction")


def test_existing_table_latin9_and_utf8():
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_TXT", [("ID", "INTEGER"),
                                       ("V", "CHARACTER VARYING(20)"),
                                       ("NV", "NATIONAL CHARACTER VARYING(20)")])
    rows = [(k, t, t) for k, t in enumerate(TEXTS)]
    res = load.load_rows(c, "ICX_TXT", rows)
    assert (res.inserted, res.created) == (len(TEXTS), False), res
    assert srv.created_sql == []
    got = sorted(srv.data[("ADMIN", "ICX_TXT")])
    assert [(r[1], r[2]) for r in got] == [(t, t) for t in TEXTS], got
    # The euro sign is the LATIN9 byte 0xA4 in V and UTF-8 in NV.
    data = srv.files[-1]
    assert b"|\xa4\xa6|\xe2\x82\xac\xc5\xa0\n" in data, data
    print("ok   load_rows: an existing table, VARCHAR as LATIN9, NVARCHAR as "
          "UTF-8, every special text")


def test_latin9_refusal_names_row_and_column():
    before = _leftovers()
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_TXT", [("ID", "INTEGER"), ("V", "VARCHAR(20)")])
    exc = _raises(core.DataError, load.load_rows, c, "ICX_TXT",
                  [(1, "ok"), (2, "你")])
    text = str(exc)
    assert "row 2" in text and "column V" in text and "LATIN9" in text, text
    assert srv.inserts == [] and srv.data[("ADMIN", "ICX_TXT")] == []
    assert _leftovers() == before
    # NUL and an infinite REAL are refused the same way.
    srv.add_table("ADMIN", "ICX_R", [("R", "REAL"), ("N", "NVARCHAR(5)")])
    exc = _raises(core.DataError, load.load_rows, c, "ICX_R",
                  [(float("inf"), "x")])
    assert "row 1" in str(exc) and "column R" in str(exc) and "0.0" in str(exc), exc
    exc = _raises(core.DataError, load.load_rows, c, "ICX_R", [(1.0, "a\x00b")])
    assert "column N" in str(exc) and "U+0000" in str(exc), exc
    assert srv.inserts == []
    print("ok   load_rows: LATIN9, NUL and REAL infinity refusals name the "
          "row and the column, nothing is sent")


def test_max_errors_zero_fails_and_leaves_no_table():
    srv, c = _conn()
    rows = [(1, "a"), (2, "b"), (3, "c")]
    srv.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
    rows_bad = [(1, "a"), (2, "toolong"), (3, "c")]
    exc = _raises(load.BadRowsError, load.load_rows, c, "ICX_E", rows_bad)
    assert exc.bad_rows and exc.bad_rows[0]["row"] == 2, exc.bad_rows
    assert exc.bad_rows[0]["column"] == "T", exc.bad_rows
    assert "row 2" in str(exc) and "nothing is loaded" in str(exc), exc
    assert srv.data[("ADMIN", "ICX_E")] == []
    # A new table: the failed load leaves no table (own transaction).
    exc = _raises(load.BadRowsError, load.load_rows, c, "ICX_NEW2",
                  [(1, Decimal("1.5")), (2, Decimal("1.25"))],
                  columns=[("I", "INTEGER"), ("D", "NUMERIC(5,1)")])
    assert ("ADMIN", "ICX_NEW2") not in srv.tables, srv.tables.keys()
    assert [s.split()[0].lower() for s in srv.sent][-4:] == \
        ["begin", "create", "insert", "rollback"], srv.sent[-4:]
    assert c.autocommit and not c.in_transaction
    # The good load after it works.
    assert load.load_rows(c, "ICX_E", rows).inserted == 3
    print("ok   max_errors=0: one bad row fails the load, nothing is "
          "inserted, a new table does not stay")


def test_max_errors_counts_rejected():
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
    res = load.load_rows(c, "ICX_E", [(1, "a"), (2, "toolong"), (3, "c")],
                         max_errors=1)
    assert (res.sent, res.inserted, res.rejected) == (3, 2, 1), res
    assert [(b["row"], b["column"]) for b in res.bad_rows] == [(2, "T")], res.bad_rows
    assert "MAXERRORS 2 " in srv.inserts[-1], srv.inserts[-1]
    assert sorted(srv.data[("ADMIN", "ICX_E")]) == [(1, "a"), (3, "c")]
    print("ok   max_errors=1: one bad row is left out, counted and named")


def test_server_that_ignores_maxerrors_is_caught():
    # The client check behind MAXERRORS: inserted < sent with max_errors=0
    # is a failure, and the own transaction rolls back.
    srv, c = _conn()
    srv.honour_maxerrors = False
    srv.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
    exc = _raises(load.BadRowsError, load.load_rows, c, "ICX_E",
                  [(1, "a"), (2, "toolong")])
    assert "inserted 1 of 2" in str(exc), exc
    assert srv.data[("ADMIN", "ICX_E")] == [], srv.data
    assert [s.split()[0].lower() for s in srv.sent][-1] == "rollback"
    print("ok   a count below the rows sent fails the load, also when the "
          "server ignores MAXERRORS")


def test_caller_transaction_never_commits():
    srv, c = _conn(autocommit=False)
    res = load.load_rows(c, "ICX_TX", [(1,), (2,)], columns=["I"])
    assert res.inserted == 2 and res.created
    words = [s.split()[0].lower() for s in srv.sent]
    assert "commit" not in words and c.in_transaction, srv.sent
    c.rollback()
    assert ("ADMIN", "ICX_TX") not in srv.tables, "rollback() kept the table"
    print("ok   autocommit off: the load runs in the caller's transaction "
          "and never commits")


def test_caller_transaction_drops_created_table_on_failure():
    # A client-side failure after CREATE TABLE: the transaction is healthy,
    # so the helper drops the table it created.
    srv, c = _conn(autocommit=False)
    srv.read_file = False         # the server answers without the file
    exc = _raises(core.OperationalError, load.load_rows, c, "ICX_TX",
                  [(1,)], columns=["I"])
    assert "did not read the client file" in str(exc), exc
    assert ("ADMIN", "ICX_TX") not in srv.tables, srv.tables.keys()
    assert srv.sent[-1].startswith('DROP TABLE "ADMIN"."ICX_TX"'), srv.sent[-1]
    assert "commit" not in [s.lower() for s in srv.sent]
    # A server error aborts the transaction: no DROP can run, and the
    # caller's rollback() removes the table.
    srv2, c2 = _conn(autocommit=False)
    _raises(load.BadRowsError, load.load_rows, c2, "ICX_TX2",
            [(1, "toolong")], columns=[("I", "INTEGER"), ("T", "VARCHAR(1)")])
    assert c2._tx_failed and not srv2.sent[-1].startswith("DROP"), srv2.sent
    c2.rollback()
    assert ("ADMIN", "ICX_TX2") not in srv2.tables
    print("ok   autocommit off: a created table does not stay after a "
          "failed load")


def test_only_the_helper_file_is_served():
    tmp = tempfile.mkdtemp()
    try:
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        other = os.path.join(root, "other.txt")
        with open(other, "wb") as f:
            f.write(b"DUMMY-SECRET-123\n")
        for local_root in (root, None):
            srv, c = _conn(root=local_root)
            srv.add_table("ADMIN", "ICX_G", [("T", "NVARCHAR(30)")])
            srv.ask_path = other
            _raises(core.ProgrammingError, load.load_rows, c, "ICX_G", [("x",)])
            assert b"DUMMY-SECRET" not in b"".join(srv.files), srv.files
            assert srv.data[("ADMIN", "ICX_G")] == []
            assert not c._ext_expected_load and not c.in_transaction
        # With local_data_dir set, the helper's own file is inside it and
        # loads; the directory is removed.
        srv, c = _conn(root=root)
        srv.add_table("ADMIN", "ICX_G", [("T", "NVARCHAR(30)")])
        assert load.load_rows(c, "ICX_G", [("y",)]).inserted == 1
        assert sorted(os.listdir(root)) == ["other.txt"], os.listdir(root)
    finally:
        shutil.rmtree(tmp)
    print("ok   the server may read the helper's own file and no other "
          "(local_data_dir set or not)")


def test_inserted_row_type_rule_changes_create_table():
    # A new type_rules row in a copy of the file changes the CREATE TABLE
    # with no code change.
    with open(load._file_path(), encoding="utf-8") as f:
        doc = json.load(f)
    row = copy.deepcopy([r for r in doc["type_rules"] if r["template"] == "BIGINT"][0])
    row.update(rule_order=5, template="INTEGER",
               limits=[{"stat": "min_value", "min": -2147483648},
                       {"stat": "max_value", "max": 2147483647}],
               source="test row")
    doc["type_rules"].append(row)
    tmp = tempfile.mkdtemp()
    saved = load._file_path
    try:
        path = os.path.join(tmp, "bulk-load.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(doc, f)
        load._file_path = lambda: path
        srv, c = _conn()
        load.load_rows(c, "ICX_S", [(1,), (2,)], columns=["I"])
        load.load_rows(c, "ICX_B", [(1,), (2 ** 40,)], columns=["I"])
        assert srv.created_sql == [
            'CREATE TABLE "ADMIN"."ICX_S" ("I" INTEGER) DISTRIBUTE ON RANDOM',
            'CREATE TABLE "ADMIN"."ICX_B" ("I" BIGINT) DISTRIBUTE ON RANDOM'], \
            srv.created_sql
    finally:
        load._file_path = saved
        load._doc_cache.clear()
        shutil.rmtree(tmp)
    srv, c = _conn()
    load.load_rows(c, "ICX_S", [(1,)], columns=["I"])
    assert "BIGINT" in srv.created_sql[0], srv.created_sql
    print("ok   a type_rules row added to the file changes CREATE TABLE, "
          "no code change")


def test_argument_and_shape_errors():
    srv, c = _conn()
    srv.add_table("ADMIN", "ICX_A", [("I", "INTEGER")])
    srv.add_table("ADMIN", "ICX_V", [("I", "INTEGER")], kind="VIEW")
    cases = [
        (core.ProgrammingError, dict(table="ICX_A", rows=[{"I": 1, "X": 2}])),
        (core.ProgrammingError, dict(table="ICX_A", rows=[(1, 2)])),
        (core.ProgrammingError, dict(table="ICX_A", rows=[(1,)], max_errors=-1)),
        (core.ProgrammingError, dict(table="ICX_A", rows=[(1,)], create="always")),
        (core.ProgrammingError, dict(table="ICX_A", rows=[(1,)], columns=["NOPE"])),
        (core.ProgrammingError, dict(table="ICX_V", rows=[(1,)])),
        (core.ProgrammingError, dict(table="ICX_N", rows=[(1,)])),
        (core.ProgrammingError, dict(table="ICX_N", rows=[(1,)],
                                     columns=[("I", "INT); DROP TABLE X; --")])),
        (core.ProgrammingError, dict(table="ICX_N", rows=[(1,), ("a",)], columns=["I"])),
        (core.DataError, dict(table="ICX_A", rows=[(object(),)])),
        (core.DataError, dict(table="ICX_A", rows=[(datetime.datetime(
            2024, 1, 1, tzinfo=datetime.timezone.utc),)])),
        (catalog.ObjectNotFoundError, dict(table="ICX_N", rows=[(1,)],
                                           columns=["I"], create="never")),
    ]
    for exc_class, kw in cases:
        _raises(exc_class, load.load_rows, c, **kw)
    assert srv.inserts == [] and srv.created_sql == [], srv.inserts
    # Mapping rows give the names.
    res = load.load_rows(c, "ICX_A", [{"I": 5}])
    assert res.inserted == 1 and srv.data[("ADMIN", "ICX_A")] == [(5,)]
    print("ok   bad arguments and row shapes are refused before any write")


# ---------------------------------------------------------------- load_csv

def _csv(text, name="in.csv", mode="w"):
    tmp = tempfile.mkdtemp()
    path = os.path.join(tmp, name)
    with open(path, "wb") as f:
        f.write(text.encode("utf-8") if isinstance(text, str) else text)
    return tmp, path


def test_csv_new_table_reads_every_row():
    body = ('﻿ID,CODE,AMOUNT,NOTE,WHEN\r\n'
            '1,00123,1.50,"a, ""quoted""\nline",2024-01-02 03:04:05\r\n'
            '2,77,-12.5,,2024-02-29 00:00:00\r\n'
            '\r\n'
            '3,78,0.25,"",2024-13-45 00:00:00\r\n')
    tmp, path = _csv(body)
    try:
        srv, c = _conn()
        res = load.load_csv(c, "ICX_CSV", path)
        assert (res.sent, res.inserted, res.created) == (3, 3, True), res
        # CODE: 00123 has a leading zero, so the column is text. WHEN: the
        # LAST row is not a valid timestamp, so the column is text: every
        # row counts, not a sample.
        assert srv.created_sql == [
            'CREATE TABLE "ADMIN"."ICX_CSV" ("ID" BIGINT, "CODE" NVARCHAR(5), '
            '"AMOUNT" NUMERIC(4,2), "NOTE" NVARCHAR(16), "WHEN" NVARCHAR(19)) '
            'DISTRIBUTE ON RANDOM'], srv.created_sql
        got = sorted(srv.data[("ADMIN", "ICX_CSV")])
        assert got[0] == (1, "00123", Decimal("1.50"), 'a, "quoted"\nline',
                          "2024-01-02 03:04:05"), got[0]
        assert got[1][3] is None and got[2][3] == "", got   # NULL and ''
    finally:
        shutil.rmtree(tmp)
    print("ok   load_csv: header, quotes, NULL and '', every row decides "
          "the type")


def test_csv_bad_row_names_the_line():
    tmp, path = _csv("I,T\n1,a\n2,toolong\n3,c\n")
    try:
        srv, c = _conn()
        srv.add_table("ADMIN", "ICX_C", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
        exc = _raises(load.BadRowsError, load.load_csv, c, "ICX_C", path)
        assert exc.bad_rows[0]["line"] == 3 and exc.bad_rows[0]["row"] == 2, exc.bad_rows
        assert "line 3" in str(exc), exc
        res = load.load_csv(c, "ICX_C", path, max_errors=1)
        assert (res.inserted, res.rejected) == (2, 1), res
        _raises(core.ProgrammingError, load.load_csv, c, "ICX_C",
                _csv("I,T\n1\n")[1])
        _raises(core.ProgrammingError, load.load_csv, c, "ICX_C",
                _csv('I,T\n1,"open\n')[1])
        _raises(core.DataError, load.load_csv, c, "ICX_C",
                _csv(b"I,T\n1,\xff\n")[1])
        # header=False with columns.
        tmp2, p2 = _csv("9;z\n")
        res = load.load_csv(c, "ICX_C", p2, header=False, delimiter=";",
                            columns=["I", "T"])
        assert res.inserted == 1 and (9, "z") in srv.data[("ADMIN", "ICX_C")]
        shutil.rmtree(tmp2)
    finally:
        shutil.rmtree(tmp)
    print("ok   load_csv: a bad row names its CSV line; width, quote and "
          "UTF-8 errors raise")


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
        print("%d of %d bulk-load tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d bulk-load tests passed" % len(tests))
