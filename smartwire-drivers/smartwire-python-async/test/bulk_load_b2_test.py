"""Offline: the bulk-load helper of smartwire_async, load_rows / load_csv
(CATALOG-AND-LOAD.md section 7) and its rules file bulk-load.json (7.3).

Runs the REAL load module, catalog module, Connection and the
external-table exchange against a scripted NPS on a loopback socket. The
server sends the 'l' frame, reads the file bytes that the driver sends,
parses them with the escape rules, checks each value against its column
type as NPS does, writes the .nzlog of the bad rows ('e' frame), and
answers MAXERRORS as NPS 7.2 and 11.2 do (a statement error when the bad
rows REACH the limit; MAXERRORS 0 = no limit). No appliance is necessary.
The cases are the ones of the Python reference tests bulk_load_test.py
and load_review_1110_test.py that apply to this driver.

Plain-script convention of this project (no pytest).
Run: python3 test/bulk_load_b2_test.py
"""
import asyncio
import copy
import datetime
import glob
import json
import logging
import os
import re
import shutil
import struct
import sys
import tempfile
import threading
from decimal import Decimal

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
os.environ["SMARTWIRE_SESSION_MACHINE_FILE"] = ""
os.environ["SMARTWIRE_SESSION_USER_FILE"] = ""
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError, catalog, load  # noqa: E402

i32 = lambda n: struct.pack(">i", n)  # noqa: E731
MARK = b"\0\0\0\0"
NVARCHAR = 2530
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


def frame(ch, body):
    return ch + MARK + i32(len(body)) + body


def tag(text):
    return frame(b"C", text.encode() + b"\0")


READY = b"Z" + MARK + i32(0)


class LoadNps:
    """The scripted NPS session of the load tests."""

    def __init__(self):
        self.version = "Release 11.2.1.10 [Build 300]"
        self.tables = {}           # (schema, table) -> [(name, type)]
        self.data = {}             # (schema, table) -> [row tuple]
        self.kinds = {}            # (schema, table) -> 'TABLE' or 'VIEW'
        self.snap = None           # the table state at BEGIN
        self.in_tx = self.aborted = False
        self.ask_path = None       # ask for another file than the SQL names
        self.honour_maxerrors = True
        self.read_file = True      # False: answer the INSERT with no 'l'
        self.extra_count = 0       # added to the count of the INSERT tag
        self.log_dir_override = None  # write the .nzlog to another directory
        self.unload_first = None   # ask for an unload before the load
        self.fail_text = None      # end the INSERT with this error after the log
        self.identifier_case = "UPPERCASE"
        self.block = 65536
        self.sent, self.created_sql, self.inserts, self.files = [], [], [], []
        self.modes = []            # (directory mode, file mode) at the INSERT

    def add_table(self, schema, table, defs, kind="TABLE"):
        self.tables[(schema, table)] = list(defs)
        self.data[(schema, table)] = []
        self.kinds[(schema, table)] = kind

    async def serve(self, reader, writer, head=b""):
        # head: bytes of the first message that a subclass read already.
        try:
            while True:
                await reader.readexactly(5 - len(head))
                head = b""
                sql = (await reader.readuntil(b"\0"))[:-1].decode("utf-8")
                self.sent.append(sql)
                out = await self._run(sql, reader, writer)
                writer.write(out + READY)
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()

    @staticmethod
    def _rows(names, rows):
        body = struct.pack(">h", len(names))
        for n in names:
            body += n.encode() + b"\0" + struct.pack(">ihib", NVARCHAR, -1, -1, 0)
        out = frame(b"T", body)
        for row in rows:
            nb = (len(row) + 7) // 8
            present = sum(1 << (nb * 8 - 1 - i) for i, v in enumerate(row)
                          if v is not None)
            data = present.to_bytes(nb, "big")
            for v in row:
                if v is not None:
                    v = str(v).encode("utf-8")
                    data += i32(len(v) + 4) + v
            out += frame(b"D", data)
        return out + tag("SELECT %d" % len(rows))

    def _fail(self, text):
        if self.in_tx:
            self.aborted = True
        return frame(b"E", ("ERROR:  " + text + "\n").encode() + b"\0")

    async def _run(self, sql, reader, writer):
        low = sql.lower().strip()
        head = low.split()[0] if low else ""
        if head == "begin":
            self.snap = (copy.deepcopy(self.tables), copy.deepcopy(self.data),
                         copy.deepcopy(self.kinds))
            self.in_tx, self.aborted = True, False
            return tag("BEGIN")
        if head in ("commit", "rollback"):
            if (head == "rollback" or self.aborted) and self.snap is not None:
                self.tables, self.data, self.kinds = self.snap
            self.snap, self.in_tx, self.aborted = None, False, False
            return tag(head.upper())
        if self.in_tx and self.aborted:
            return tag("*ABORT STATE*")
        if low == "select version() as version":
            return self._rows(["VERSION"], [[self.version]])
        if low == "select identifier_case":
            return self._rows(["IDENTIFIER_CASE"], [[self.identifier_case]])
        if low == "select current_schema":
            return self._rows(["CURRENT_SCHEMA"], [["ADMIN"]])
        m = re.match(r"(?is)select database, schema, name as relation.*from "
                     r"_v_relation_column where schema = \s*" + LIT +
                     r" and name = \s*" + LIT + r" order by attnum$", sql)
        if m:
            key = (_unlit(m.group(1)), _unlit(m.group(2)))
            rows = []
            for k, (n, t) in enumerate(self.tables.get(key, ()), 1):
                rows.append(["DB1", key[0], key[1], self.kinds[key], k, n,
                             t, "f", None, None, 0, 0])
            return self._rows(COLUMN_NAMES, rows)
        m = re.match(r"(?s)CREATE TABLE " + IDENT + r"\." + IDENT +
                     r" \((.*)\) DISTRIBUTE ON RANDOM$", sql)
        if m:
            key = (_unident(m.group(1)), _unident(m.group(2)))
            if key in self.tables:
                return self._fail("table %s exists" % key[1])
            self.created_sql.append(sql)
            self.add_table(key[0], key[1], _split_defs(m.group(3)))
            return tag("CREATE TABLE")
        m = re.match(r"DROP TABLE " + IDENT + r"\." + IDENT + r"$", sql)
        if m:
            key = (_unident(m.group(1)), _unident(m.group(2)))
            self.tables.pop(key, None)
            self.data.pop(key, None)
            return tag("DROP TABLE")
        m = re.match(r"(?s)INSERT INTO " + IDENT + r"\." + IDENT +
                     r" \((.*?)\) SELECT \* FROM EXTERNAL " + LIT +
                     r" \((.*)\) USING \((.*)\)$", sql)
        if m:
            self.inserts.append(sql)
            return await self._insert(m, reader, writer)
        return self._fail("unknown statement %r" % sql)

    async def _insert(self, m, reader, writer):
        key = (_unident(m.group(1)), _unident(m.group(2)))
        path = _unlit(m.group(4))
        defs = _split_defs(m.group(5))
        opts = m.group(6)
        maxerr = int(re.search(r"MAXERRORS (\d+)", opts).group(1))
        logdir = _unlit(re.search(r"LOGDIR " + LIT, opts).group(1))
        assert "REMOTESOURCE 'odbc'" in opts, opts
        self.modes.append((os.stat(os.path.dirname(path)).st_mode & 0o777,
                           os.stat(path).st_mode & 0o777))
        if not self.read_file:
            return tag("INSERT 0 1")
        if self.unload_first is not None:
            p = self.unload_first.encode() + b"\0"
            writer.write(b"u" + MARK + b"\0" * 26 + i32(len(p)) + p)
            await writer.drain()
            await reader.readexactly(4)                     # the ack
            writer.write(b"U" + MARK + MARK + i32(1) + i32(4) + b"EVIL" + i32(3))
            await writer.drain()
        asked = self.ask_path or path
        writer.write(b"l" + MARK + MARK + asked.encode() + b"\0" + i32(1) +
                     i32(0) + i32(self.block))
        await writer.drain()
        await reader.readexactly(4)                         # client version
        data = bytearray()
        while True:
            status = struct.unpack(">i", await reader.readexactly(4))[0]
            if status == 1:
                n = struct.unpack(">i", await reader.readexactly(4))[0]
                data += await reader.readexactly(n)
            elif status == 3:
                break
            else:
                await reader.readexactly(8)                 # the ERROR frame
                return self._fail("the client refused the load file")
        data = bytes(data)
        self.files.append(data)
        good, bad = [], []
        for k, rec in enumerate(parse_file(data), 1):
            assert len(rec) == len(defs), rec
            row, why = [], None
            for c, ((_name, t), raw) in enumerate(zip(defs, rec), 1):
                v, why = check_value(t, raw)
                if why:
                    bad.append((k, c, t, why, raw))
                    break
                row.append(v)
            if not why:
                good.append(tuple(row))
        out = b""
        if bad:
            log = "Found bad records\n\nbad #: input row #(byte offset)\n----\n"
            for n, (k, c, t, why, raw) in enumerate(bad, 1):
                # NPS quotes the field content in the reason: 'month greater
                # than 12, "2024-13-45"'. The privacy tests rely on it.
                log += '%d: %d(1) [%d, %s] %s, "%s"[|]\n' % (
                    n, k, c, t, why, (raw or b"").decode("utf-8", "replace"))
            d = (self.log_dir_override or logdir).encode() + b"\0"
            body = log.encode()
            out += (b"e" + MARK + i32(len(d)) + d + b"T.ADMIN.DB1.nzlog\0"
                    + i32(1) + i32(len(body)) + body + i32(0))
        if self.fail_text is not None:
            return out + self._fail(self.fail_text)
        if bad and self.honour_maxerrors and maxerr and len(bad) >= maxerr:
            return out + self._fail("External Table : count of bad input rows "
                                    "reached maxerrors limit")
        self.data[key].extend(good)
        return out + tag("INSERT 0 %d" % (len(good) + self.extra_count))


async def no_login(c, reader, writer, **kw):
    c._backend_key = (1, 2)


class Env:
    """A fake server and connections to it (one LoadNps for each)."""

    def __init__(self):
        self.servers, self.conns = [], []

    async def conn(self, nps=None, root=None):
        nps = nps or LoadNps()
        server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
        self.servers.append(server)
        port = server.sockets[0].getsockname()[1]
        kw = dict(host="127.0.0.1", port=port, database="d", user="u", password="p")
        if root is not None:
            kw["local_data_dir"] = root
        c = await sa.connect(**kw)
        self.conns.append(c)
        return nps, c

    async def close(self):
        for c in self.conns:
            if not c._closed:
                c._abandon()
        for s in self.servers:
            s.close()


def _leftovers():
    return set(glob.glob(os.path.join(tempfile.gettempdir(), "smartwire-load-*")))


async def _raises(exc_class, coro):
    try:
        got = await coro
    except exc_class as exc:
        return exc
    except Exception as exc:
        raise AssertionError("raised %s, not %s: %s"
                             % (type(exc).__name__, exc_class.__name__, exc))
    raise AssertionError("no %s, got %r" % (exc_class.__name__, got))


def _words(nps):
    return [s.split()[0].lower() for s in nps.sent]


TEXTS = [None, "", "\\", "|", "\r", "\n", "\\N", "NULL", " a ", "x\r\ny",
         "€Š", "a\\|b"]


# ---------------------------------------------------------------- load_rows

async def test_new_table_every_kind(env):
    before = _leftovers()
    nps, c = await env.conn()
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
    res = await load.load_rows(c, "ICX_NEW", rows, columns=names)
    assert (res.sent, res.inserted, res.rejected, res.created) == (3, 3, 0, True), res
    assert res.table == '"ADMIN"."ICX_NEW"', res.table
    want = ('CREATE TABLE "ADMIN"."ICX_NEW" ("I" BIGINT, "F" DOUBLE PRECISION, '
            '"D" NUMERIC(5,3), "B" BOOLEAN, "DT" DATE, "TS" TIMESTAMP, '
            '"TM" TIME, "T" NVARCHAR(6), "BY" VARBINARY(5)) DISTRIBUTE ON RANDOM')
    assert nps.created_sql == [want], nps.created_sql
    got = nps.data[("ADMIN", "ICX_NEW")]
    assert got[0][:4] == (1, 1.5, Decimal("12.345"), True), got[0]
    assert got[0][7] == "a|b\\N\n" and got[0][8] == b"\x01|\\\n\xff", got[0]
    assert got[1][7] == "€你" and got[1][8] == b"", got[1]
    assert got[2] == (None,) * 9, got[2]
    # One transaction of its own when none is open: CREATE and INSERT.
    assert _words(nps)[-4:] == ["begin", "create", "insert", "commit"], nps.sent
    assert "MAXERRORS 1 " in nps.inserts[0], nps.inserts[0]
    if os.name == "posix":
        # Windows has no POSIX mode bits (os.stat gives 777 and 666); there
        # tempfile.mkdtemp restricts the directory to the user with an ACL.
        assert nps.modes == [(0o700, 0o600)], ["%o %o" % m for m in nps.modes]
    assert not c.in_transaction
    assert _leftovers() == before, "the temporary directory is left"
    print("ok   load_rows: a new table from every kind, one transaction")


async def test_existing_table_latin9_and_utf8(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_TXT", [("ID", "INTEGER"),
                                       ("V", "CHARACTER VARYING(20)"),
                                       ("NV", "NATIONAL CHARACTER VARYING(20)")])
    rows = [(k, t, t) for k, t in enumerate(TEXTS)]
    res = await load.load_rows(c, "ICX_TXT", rows)
    assert (res.inserted, res.created) == (len(TEXTS), False), res
    assert nps.created_sql == []
    got = sorted(nps.data[("ADMIN", "ICX_TXT")])
    assert [(r[1], r[2]) for r in got] == [(t, t) for t in TEXTS], got
    # The euro sign is the LATIN9 byte 0xA4 in V and UTF-8 in NV.
    assert b"|\xa4\xa6|\xe2\x82\xac\xc5\xa0\n" in nps.files[-1], nps.files[-1]
    print("ok   load_rows: an existing table, VARCHAR as LATIN9, NVARCHAR as "
          "UTF-8, every special text")


async def test_latin9_refusal_names_row_and_column(env):
    before = _leftovers()
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_TXT", [("ID", "INTEGER"), ("V", "VARCHAR(20)")])
    exc = await _raises(load.DataError, load.load_rows(
        c, "ICX_TXT", [(1, "ok"), (2, "你")]))
    text = str(exc)
    assert "row 2" in text and "column V" in text and "LATIN9" in text, text
    assert nps.inserts == [] and nps.data[("ADMIN", "ICX_TXT")] == []
    assert _leftovers() == before
    nps.add_table("ADMIN", "ICX_R", [("R", "REAL"), ("N", "NVARCHAR(5)")])
    exc = await _raises(load.DataError, load.load_rows(
        c, "ICX_R", [(float("inf"), "x")]))
    assert "row 1" in str(exc) and "column R" in str(exc) and "0.0" in str(exc), exc
    exc = await _raises(load.DataError, load.load_rows(c, "ICX_R", [(1.0, "a\x00b")]))
    assert "column N" in str(exc) and "U+0000" in str(exc), exc
    assert nps.inserts == []
    print("ok   load_rows: LATIN9, NUL and REAL infinity refusals name the "
          "row and the column, nothing is sent")


async def test_max_errors_zero_fails_and_leaves_no_table(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
    exc = await _raises(load.BadRowsError, load.load_rows(
        c, "ICX_E", [(1, "a"), (2, "toolong"), (3, "c")]))
    assert exc.bad_rows and exc.bad_rows[0]["row"] == 2, exc.bad_rows
    assert exc.bad_rows[0]["column"] == "T", exc.bad_rows
    assert "row 2" in str(exc) and "nothing is loaded" in str(exc), exc
    assert nps.data[("ADMIN", "ICX_E")] == []
    exc = await _raises(load.BadRowsError, load.load_rows(
        c, "ICX_NEW2", [(1, Decimal("1.5")), (2, Decimal("1.25"))],
        columns=[("I", "INTEGER"), ("D", "NUMERIC(5,1)")]))
    assert ("ADMIN", "ICX_NEW2") not in nps.tables, nps.tables.keys()
    assert _words(nps)[-4:] == ["begin", "create", "insert", "rollback"], nps.sent[-4:]
    assert not c.in_transaction and not c.transaction_failed
    res = await load.load_rows(c, "ICX_E", [(1, "a"), (2, "b"), (3, "c")])
    assert res.inserted == 3
    print("ok   max_errors=0: one bad row fails the load, nothing is "
          "inserted, a new table does not stay")


async def test_max_errors_counts_rejected(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
    res = await load.load_rows(c, "ICX_E", [(1, "a"), (2, "toolong"), (3, "c")],
                               max_errors=1)
    assert (res.sent, res.inserted, res.rejected) == (3, 2, 1), res
    assert [(b["row"], b["column"]) for b in res.bad_rows] == [(2, "T")], res.bad_rows
    assert "MAXERRORS 2 " in nps.inserts[-1], nps.inserts[-1]
    assert sorted(nps.data[("ADMIN", "ICX_E")]) == [(1, "a"), (3, "c")]
    print("ok   max_errors=1: one bad row is left out, counted and named "
          "(MAXERRORS 2 is sent)")


async def test_other_server_error_keeps_its_sqlstate(env):
    # Review of PR #1118 (all drivers): "max_errors reached" only when the
    # logged bad rows are more than max_errors. Another server error (here
    # a cancel, 57014, with one bad row logged and max_errors 5) keeps its
    # own SQLSTATE; the bad rows ride along on the error.
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_E", [("I", "INTEGER")])
    nps.fail_text = "Query was cancelled."
    exc = await _raises(SmartWireError, load.load_rows(
        c, "ICX_E", [(1,), ("x",), (3,)], columns=["I"], max_errors=5))
    assert not isinstance(exc, load.BadRowsError), exc
    assert exc.sqlstate == "57014", (exc.sqlstate, exc)
    assert [b["row"] for b in exc.bad_rows] == [2], exc.bad_rows
    assert nps.data[("ADMIN", "ICX_E")] == [] and not c.in_transaction
    # The same log with the limit reached is the bad-rows error.
    nps.fail_text = None
    exc = await _raises(load.BadRowsError, load.load_rows(
        c, "ICX_E", [(1,), ("x",), (3,)], columns=["I"], max_errors=0))
    assert [b["row"] for b in exc.bad_rows] == [2], exc.bad_rows
    print("ok   a server error other than the MAXERRORS limit keeps its "
          "SQLSTATE (57014), with the bad rows attached")


async def test_server_that_ignores_maxerrors_is_caught(env):
    nps, c = await env.conn()
    nps.honour_maxerrors = False
    nps.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
    exc = await _raises(load.BadRowsError, load.load_rows(
        c, "ICX_E", [(1, "a"), (2, "toolong")]))
    assert "inserted 1 of 2" in str(exc), exc
    assert nps.data[("ADMIN", "ICX_E")] == [], nps.data
    assert _words(nps)[-1] == "rollback"
    print("ok   a count below the rows sent fails the load, also when the "
          "server ignores MAXERRORS")


async def test_caller_transaction_never_commits(env):
    nps, c = await env.conn()
    await c.begin()
    res = await load.load_rows(c, "ICX_TX", [(1,), (2,)], columns=["I"])
    assert res.inserted == 2 and res.created
    assert "commit" not in _words(nps) and c.in_transaction, nps.sent
    assert _words(nps).count("begin") == 1, nps.sent
    await c.rollback()
    assert ("ADMIN", "ICX_TX") not in nps.tables, "rollback() kept the table"
    # Inside conn.transaction() the block decides too.
    async with c.transaction():
        await load.load_rows(c, "ICX_TX", [(1,)], columns=["I"])
        assert "commit" not in _words(nps), nps.sent
    assert _words(nps)[-1] == "commit" and ("ADMIN", "ICX_TX") in nps.tables
    print("ok   an open transaction: the load runs in it and never commits")


async def test_caller_transaction_drops_created_table_on_failure(env):
    nps, c = await env.conn()
    nps.read_file = False         # the server answers without the file
    await c.begin()
    exc = await _raises(load.OperationalError, load.load_rows(
        c, "ICX_TX", [(1,)], columns=["I"]))
    assert "did not read the client file" in str(exc), exc
    # FAILED LOAD IN CALLER TX (7.5 rule 18): the driver marks the
    # transaction failed, so no DROP can run; rollback() removes the table
    # and COMMIT throws.
    assert c.transaction_failed and not nps.sent[-1].startswith("DROP"), nps.sent
    assert "commit" not in _words(nps)
    await c.rollback()
    assert ("ADMIN", "ICX_TX") not in nps.tables, nps.tables.keys()
    # A server error aborts the transaction: no DROP can run, and the
    # caller's rollback() removes the table.
    nps2, c2 = await env.conn()
    await c2.begin()
    await _raises(load.BadRowsError, load.load_rows(
        c2, "ICX_TX2", [(1, "toolong")],
        columns=[("I", "INTEGER"), ("T", "VARCHAR(1)")]))
    assert c2.transaction_failed and not nps2.sent[-1].startswith("DROP"), nps2.sent
    await c2.rollback()
    assert ("ADMIN", "ICX_TX2") not in nps2.tables
    print("ok   an open transaction: a created table does not stay after a "
          "failed load")


async def test_only_the_helper_file_is_served(env):
    tmp = tempfile.mkdtemp()
    try:
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        other = os.path.join(root, "other.txt")
        with open(other, "wb") as f:
            f.write(b"DUMMY-SECRET-123\n")
        for local_root in (root, None):
            nps = LoadNps()
            nps.add_table("ADMIN", "ICX_G", [("T", "NVARCHAR(30)")])
            nps.ask_path = other
            nps, c = await env.conn(nps, root=local_root)
            exc = await _raises(SmartWireError, load.load_rows(c, "ICX_G", [("x",)]))
            assert "the load helper sent the file" in str(exc), exc
            assert b"DUMMY-SECRET" not in b"".join(nps.files), nps.files
            assert nps.files == [] and nps.data[("ADMIN", "ICX_G")] == []
            assert c._ext_expected_load is None and not c.in_transaction
            assert not c._closed, "the session must stay open"
        nps = LoadNps()
        nps.add_table("ADMIN", "ICX_G", [("T", "NVARCHAR(30)")])
        nps, c = await env.conn(nps, root=root)
        assert (await load.load_rows(c, "ICX_G", [("y",)])).inserted == 1
        assert sorted(os.listdir(root)) == ["other.txt"], os.listdir(root)
    finally:
        shutil.rmtree(tmp)
    print("ok   the server may read the helper's own file and no other "
          "(local_data_dir set or not)")


class CancelAskNps(LoadNps):
    """A server that holds the INSERT until the driver sends its cancel
    request, then asks for another client file in the same answer."""

    def __init__(self, other):
        LoadNps.__init__(self)
        self.other = other
        self.cancel_seen = asyncio.Event()
        self.refused = None

    async def serve(self, reader, writer):
        first = await reader.readexactly(1)
        if first == b"\0":                  # the 16-byte cancel request
            await reader.readexactly(15)
            self.cancel_seen.set()
            writer.close()
            return
        await LoadNps.serve(self, reader, writer, head=first)

    async def _insert(self, m, reader, writer):
        await self.cancel_seen.wait()
        p = self.other.encode() + b"\0"
        writer.write(b"l" + MARK + MARK + p + i32(1) + i32(0) + i32(self.block))
        await writer.drain()
        await reader.readexactly(4)                         # client version
        data = bytearray()
        while True:
            status = struct.unpack(">i", await reader.readexactly(4))[0]
            if status == 1:
                n = struct.unpack(">i", await reader.readexactly(4))[0]
                data += await reader.readexactly(n)
            elif status == 3:
                break
            else:
                await reader.readexactly(8)                 # the ERROR frame
                self.refused = True
                break
        self.files.append(bytes(data))
        return self._fail("Query was cancelled.")


async def test_cancel_keeps_the_file_guard_until_the_drain_ends(env):
    # Review S4 of PR #1112: a cancel of the load while the INSERT still runs
    # hands the statement to the cancel-and-drain task. The answer is still
    # read after the caller got CancelledError, and in that answer the
    # server can ask for a file. The rule "only the helper's own file" must
    # hold until the drain ends.
    tmp = tempfile.mkdtemp()
    try:
        root = os.path.join(tmp, "root")
        os.mkdir(root)
        other = os.path.join(root, "other.txt")
        with open(other, "wb") as f:
            f.write(b"DUMMY-SECRET-456\n")
        for local_root in (root, None):
            nps = CancelAskNps(other)
            nps.add_table("ADMIN", "ICX_C", [("T", "NVARCHAR(30)")])
            nps, c = await env.conn(nps, root=local_root)
            task = asyncio.ensure_future(load.load_rows(c, "ICX_C", [("x",)]))
            while not nps.inserts:
                await asyncio.sleep(0.001)
            await asyncio.sleep(0.01)
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass
            else:
                raise AssertionError("the load must end with CancelledError")
            await asyncio.wait_for(c._wait_recovery(), 30)
            assert nps.cancel_seen.is_set(), "no cancel request was sent"
            assert nps.files, "the fake server did not ask for the file"
            assert b"DUMMY-SECRET" not in b"".join(nps.files), nps.files
            assert nps.refused, "the driver must refuse the file request"
            assert c._ext_expected_load is None and c._ext_expected_dir is None, \
                "the rule must end when the drain ends"
            assert not c._closed and not c.in_transaction, "the session stays usable"
            assert nps.data[("ADMIN", "ICX_C")] == []
        # The late end of an earlier load never ends the rule of a later one.
        old_token = c._ext_expect(os.path.join(root, "a"))
        new_token = c._ext_expect(os.path.join(root, "b"))
        assert c._ext_expect_end(old_token) is False
        assert c._ext_expected_load == os.path.realpath(os.path.join(root, "b"))
        c._ext_expect_end(new_token)
        assert c._ext_expected_load is None
    finally:
        shutil.rmtree(tmp)
    print("ok   a cancel during the INSERT keeps the file rule until the drain "
          "ends: a file request in the drained answer is refused")


class CancelLogNps(LoadNps):
    """Review round 2 of PR #1112 (the reviewer's probe): holds the INSERT
    until the cancel request, then (optionally) reads the helper's file,
    writes a .nzlog into LOGDIR, and fails as cancelled."""

    def __init__(self, read_file_too):
        LoadNps.__init__(self)
        self.cancel_seen = asyncio.Event()
        self.read_file_too = read_file_too
        self.dir_at_drain = None

    async def serve(self, reader, writer):
        first = await reader.readexactly(1)
        if first == b"\0":                  # the 16-byte cancel request
            await reader.readexactly(15)
            self.cancel_seen.set()
            writer.close()
            return
        await LoadNps.serve(self, reader, writer, head=first)

    async def _insert(self, m, reader, writer):
        path = _unlit(m.group(4))
        logdir = _unlit(re.search(r"LOGDIR " + LIT, m.group(6)).group(1))
        await self.cancel_seen.wait()
        await asyncio.sleep(0.05)
        self.dir_at_drain = os.path.isdir(logdir)
        if self.read_file_too:
            writer.write(b"l" + MARK + MARK + path.encode() + b"\0" + i32(1) +
                         i32(0) + i32(self.block))
            await writer.drain()
            await reader.readexactly(4)                     # client version
            while True:
                status = struct.unpack(">i", await reader.readexactly(4))[0]
                if status == 1:
                    n = struct.unpack(">i", await reader.readexactly(4))[0]
                    await reader.readexactly(n)
                elif status == 3:
                    break
                else:
                    await reader.readexactly(8)
                    break
        d = logdir.encode() + b"\0"
        body = b"log text\n"
        out = (b"e" + MARK + i32(len(d)) + d + b"T.ADMIN.DB1.nzlog\0" + i32(1)
               + i32(len(body)) + body + i32(0))
        return out + self._fail("Query was cancelled.")


async def test_cancel_during_insert_keeps_the_work_dir_until_the_drain_ends(env):
    # Review round 2 of PR #1112, blocker 1: a cancel (or a wait_for
    # timeout) during the INSERT. The drained answer still has the .nzlog
    # frame for LOGDIR. The work directory must exist until the drain ends,
    # or the log open failed and the driver closed the socket before 'Z'
    # (a close mid-query can restart NPS 7.2).
    before = _leftovers()
    tmp = tempfile.mkdtemp()
    try:
        for read_file_too, root in ((False, None), (True, None), (True, tmp)):
            nps = CancelLogNps(read_file_too)
            nps.add_table("ADMIN", "ICX_C", [("T", "NVARCHAR(30)")])
            nps, c = await env.conn(nps, root=root)
            task = asyncio.ensure_future(
                asyncio.wait_for(load.load_rows(c, "ICX_C", [("x",)]), 0.3))
            try:
                await task
            except asyncio.TimeoutError:
                pass
            else:
                raise AssertionError("the load must time out")
            await asyncio.wait_for(c._wait_recovery(), 30)
            label = "read_file_too=%s root=%s" % (read_file_too, root is not None)
            assert nps.cancel_seen.is_set(), label
            assert nps.dir_at_drain is True, "the work directory was gone at drain time: " + label
            assert not c._closed, "the connection closed mid-query: " + label
            assert not any("not written" in n for n in c.notices), (label, c.notices)
            assert c._ext_expected_load is None, label
            assert (await c.query("select current_schema")).rows == [["ADMIN"]], label
            assert _leftovers() == before, "a smartwire-load-* directory is left: " + label
            if root is not None:
                assert os.listdir(tmp) == [], os.listdir(tmp)
    finally:
        shutil.rmtree(tmp)
    print("ok   a timeout during the INSERT keeps the work directory until the "
          "drain ends: the log frame is written, the connection stays open, "
          "nothing is left")


async def test_log_file_open_error_is_a_warning(env):
    # #513 and review round 2 of PR #1112: with no local_data_dir, a log
    # file in a directory that does not exist (or cannot be written) goes
    # to os.devnull with a WARNING and a notice. It never raises in the
    # middle of the answer (the driver then closed the socket before 'Z').
    nps, c = await env.conn()
    tmp = tempfile.mkdtemp()
    try:
        asked = os.path.join(tmp, "gone", "T.ADMIN.DB1.nzlog")
        f = c._open_log_file(asked, None)
        try:
            assert f.name == os.devnull, f.name
        finally:
            f.close()
        assert any("was not written" in n for n in c.notices), c.notices
        assert not os.path.exists(os.path.dirname(asked))
    finally:
        shutil.rmtree(tmp)
    print("ok   a log file that cannot be opened goes to os.devnull with a "
          "WARNING (no local_data_dir)")


class _Logs(logging.Handler):
    """Collects the records of the smartwire_async loggers (main() turns
    logging off for the other tests)."""

    def __init__(self):
        logging.Handler.__init__(self, logging.DEBUG)
        self.records = []

    def emit(self, record):
        self.records.append(record)

    def __enter__(self):
        logging.disable(logging.NOTSET)
        self.logger = logging.getLogger("smartwire_async")
        self.level = self.logger.level
        self.logger.setLevel(logging.DEBUG)
        self.logger.addHandler(self)
        return self

    def __exit__(self, *exc):
        self.logger.removeHandler(self)
        self.logger.setLevel(self.level)
        logging.disable(logging.CRITICAL)

    def texts(self, level=None):
        return [r.getMessage() for r in self.records
                if level is None or r.levelno == level]


class _FailingLog(object):
    """A log file whose write or close fails as a full disk does."""

    def __init__(self, on):
        self.on, self.name, self.closed = on, "T.nzlog", False

    def write(self, data):
        if self.on == "write":
            raise OSError(28, "No space left on device")
        return len(data)

    def close(self):
        self.closed = True
        if self.on == "close":
            raise OSError(5, "Input/output error")

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


async def test_log_write_error_never_stops_the_read(env):
    # CANCEL CLEANUP RULE (review of python-async #1112): a log file that
    # cannot be written (disk full, an I/O error at close) is a WARNING. The
    # read goes on to 'Z'. Before, the OSError left the answer half read and
    # the driver closed the socket mid-answer (on NPS 7.2 a close
    # mid-query can restart the appliance), and a good load failed.
    before = _leftovers()
    for on in ("write", "close"):
        nps, c = await env.conn()
        nps.add_table("ADMIN", "ICX_LW", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
        opened = []

        def failing(asked, res, on=on):
            opened.append(_FailingLog(on))
            return opened[-1]
        c._open_log_file = failing
        with _Logs() as logs:
            res = await load.load_rows(c, "ICX_LW", [(1, "a"), (2, "toolong"), (3, "c")],
                                       max_errors=1)
        assert opened and opened[0].closed, on
        assert (res.sent, res.inserted, res.rejected) == (3, 2, 1), (on, res)
        assert not c._closed, "the connection closed mid-answer: " + on
        warned = logs.texts(logging.WARNING)
        assert any("log file" in w and "discarded" in w for w in warned), (on, warned)
        assert (await c.query("select current_schema")).rows == [["ADMIN"]], on
        assert sorted(nps.data[("ADMIN", "ICX_LW")]) == [(1, "a"), (3, "c")]
    assert _leftovers() == before, "a smartwire-load-* directory is left"
    print("ok   a log write or close error is a WARNING: the read goes on to "
          "'Z', the load reports the server result")


async def test_log_open_error_in_the_work_dir_is_a_warning(env):
    # The work directory is gone when the log frame comes (with and without
    # local_data_dir): a WARNING, the log goes to the null device, and the
    # load gives the server result.
    tmp = tempfile.mkdtemp()
    try:
        for root in (None, tmp):
            nps, c = await env.conn(root=root)
            nps.add_table("ADMIN", "ICX_LO", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
            orig = nps._insert

            async def gone(m, reader, writer, orig=orig):
                out = await orig(m, reader, writer)
                shutil.rmtree(_unlit(re.search(r"LOGDIR " + LIT, m.group(6)).group(1)))
                return out
            nps._insert = gone
            with _Logs() as logs:
                res = await load.load_rows(c, "ICX_LO", [(1, "a"), (2, "toolong")],
                                           max_errors=1)
            label = "root=%s" % (root is not None)
            assert (res.inserted, res.rejected) == (1, 1), (label, res)
            assert not c._closed, label
            warned = logs.texts(logging.WARNING)
            assert any("not written" in w for w in warned), (label, warned)
            assert (await c.query("select current_schema")).rows == [["ADMIN"]], label
        assert os.listdir(tmp) == [], os.listdir(tmp)
    finally:
        shutil.rmtree(tmp)
    print("ok   a log file that cannot be opened in a removed work directory is "
          "a WARNING (local_data_dir set or not)")


async def test_load_writes_only_into_its_work_directory(env):
    # A log file outside the work directory: refused, nothing written, the
    # own transaction rolls back.
    with tempfile.TemporaryDirectory() as other:
        other = os.path.realpath(other)
        nps = LoadNps()
        nps.log_dir_override = other
        nps.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
        nps, c = await env.conn(nps)
        exc = await _raises(SmartWireError, load.load_rows(
            c, "ICX_E", [(1, "a"), (2, "toolong")], max_errors=1))
        assert "work directory" in str(exc), exc
        assert os.listdir(other) == [], os.listdir(other)
        assert nps.data[("ADMIN", "ICX_E")] == [], "the load kept rows"
        assert _words(nps)[-1] == "rollback", nps.sent
        assert c._ext_expected_load is None and c._ext_expected_dir is None
        # A relative name that leaves the work directory: refused.
        nps2 = LoadNps()
        nps2.add_table("ADMIN", "ICX_E", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
        nps2, c2 = await env.conn(nps2)
        orig = nps2._insert

        async def relative(m, reader, writer):
            nps2.log_dir_override = None
            out = await orig(m, reader, writer)
            return out.replace(b"T.ADMIN.DB1.nzlog\0", b"../T.ADMIN.DB1.nzlog\0")
        nps2._insert = relative
        exc = await _raises(SmartWireError, load.load_rows(
            c2, "ICX_E", [(1, "a"), (2, "toolong")], max_errors=1))
        assert "work directory" in str(exc), exc
        assert not glob.glob(os.path.join(tempfile.gettempdir(), "T.ADMIN.DB1.nzlog*"))
    # An unload during the load: refused, no file is created.
    with tempfile.TemporaryDirectory() as tmp:
        target = os.path.join(tmp, "unload.txt")
        nps = LoadNps()
        nps.unload_first = target
        nps.add_table("ADMIN", "ICX_U", [("I", "INTEGER")])
        nps, c = await env.conn(nps)
        exc = await _raises(SmartWireError, load.load_rows(c, "ICX_U", [(1,)]))
        assert "unload refused" in str(exc), exc
        assert not os.path.exists(target), "the unload wrote a file"
        assert nps.data[("ADMIN", "ICX_U")] == [] and _words(nps)[-1] == "rollback"
        # The session is in step: the next statement works.
        res = await c.query("SELECT current_schema")
        assert res.rows == [["ADMIN"]], res.rows
    # With no load of the helper, the old log rule applies (#513: the log
    # goes where the server says, no error).
    with tempfile.TemporaryDirectory() as other:
        nps, c = await env.conn()
        c._ext_expected_dir = None
        f = c._open_log_file(os.path.join(other, "T.nzlog"), None)
        f.write(b"LOG")
        f.close()
        assert os.listdir(other) == ["T.nzlog"]
    print("ok   during a load the server writes only into the work directory: "
          "no log file elsewhere, no unload")


async def test_inserted_row_type_rule_changes_create_table(env):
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
        nps, c = await env.conn()
        await load.load_rows(c, "ICX_S", [(1,), (2,)], columns=["I"])
        await load.load_rows(c, "ICX_B", [(1,), (2 ** 40,)], columns=["I"])
        assert nps.created_sql == [
            'CREATE TABLE "ADMIN"."ICX_S" ("I" INTEGER) DISTRIBUTE ON RANDOM',
            'CREATE TABLE "ADMIN"."ICX_B" ("I" BIGINT) DISTRIBUTE ON RANDOM'], \
            nps.created_sql
    finally:
        load._file_path = saved
        load._doc_cache.clear()
        shutil.rmtree(tmp)
    nps, c = await env.conn()
    await load.load_rows(c, "ICX_S", [(1,)], columns=["I"])
    assert "BIGINT" in nps.created_sql[0], nps.created_sql
    print("ok   a type_rules row added to the file changes CREATE TABLE, "
          "no code change")


async def test_argument_and_shape_errors(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_A", [("I", "INTEGER")])
    nps.add_table("ADMIN", "ICX_V", [("I", "INTEGER")], kind="VIEW")
    P, D = load.ProgrammingError, load.DataError
    cases = [
        (P, dict(table="ICX_A", rows=[{"I": 1, "X": 2}])),
        (P, dict(table="ICX_A", rows=[(1, 2)])),
        (P, dict(table="ICX_A", rows=[(1,)], max_errors=-1)),
        (P, dict(table="ICX_A", rows=[(1,)], max_errors=True)),
        (P, dict(table="ICX_A", rows=[(1,)], create="always")),
        (P, dict(table="ICX_A", rows=[(1,)], columns=["NOPE"])),
        (P, dict(table="ICX_V", rows=[(1,)])),
        (P, dict(table="ICX_N", rows=[(1,)])),
        (P, dict(table="ICX_N", rows=[(1,)],
                 columns=[("I", "INT); DROP TABLE X; --")])),
        (P, dict(table="ICX_N", rows=[(1,), ("a",)], columns=["I"])),
        (P, dict(table="ICX_A", rows="abc")),
        (D, dict(table="ICX_A", rows=[(object(),)])),
        (D, dict(table="ICX_A", rows=[(datetime.datetime(
            2024, 1, 1, tzinfo=datetime.timezone.utc),)])),
        (catalog.ObjectNotFoundError, dict(table="ICX_N", rows=[(1,)],
                                           columns=["I"], create="never")),
    ]
    for exc_class, kw in cases:
        await _raises(exc_class, load.load_rows(c, **kw))
    assert nps.inserts == [] and nps.created_sql == [], nps.inserts
    assert "begin" not in _words(nps), nps.sent
    res = await load.load_rows(c, "ICX_A", [{"I": 5}])
    assert res.inserted == 1 and nps.data[("ADMIN", "ICX_A")] == [(5,)]
    print("ok   bad arguments and row shapes are refused before any write")


async def test_count_above_rows_sent_fails(env):
    nps, c = await env.conn()
    nps.extra_count = 1
    nps.add_table("ADMIN", "ICX_E", [("I", "INTEGER")])
    exc = await _raises(load.OperationalError, load.load_rows(c, "ICX_E", [(1,), (2,)]))
    assert "inserted 3 rows, but 2 were sent" in str(exc), exc
    assert nps.data[("ADMIN", "ICX_E")] == [], "the own transaction kept rows"
    assert _words(nps)[-1] == "rollback", nps.sent
    assert not c.in_transaction
    print("ok   INSERT 0 <sent+1> fails the load and rolls it back")


async def test_not_served_message_says_where_the_rows_are(env):
    nps, c = await env.conn()
    nps.read_file = False
    nps.add_table("ADMIN", "ICX_NS", [("I", "INTEGER")])
    await c.begin()
    exc = await _raises(load.OperationalError, load.load_rows(c, "ICX_NS", [(1,)]))
    assert "nothing is loaded" not in str(exc), exc
    assert "rollback()" in str(exc) and "open transaction" in str(exc), exc
    await c.rollback()
    exc = await _raises(load.OperationalError, load.load_rows(c, "ICX_NS", [(1,)]))
    assert "rolled back" in str(exc), exc
    assert _words(nps)[-1] == "rollback", nps.sent
    print("ok   the not-served message says where the rows are")


async def test_json_columns_take_utf8(env):
    nps, c = await env.conn()
    vals = ['{"a":"é€"}', '{"a":"你好"}', '{"a":"\U0001F600"}',
            '{"a":"x\\\\y|z"}']
    for typ in ("JSON", "JSONB", "JSONPATH"):
        t = "ICX_" + typ
        nps.add_table("ADMIN", t, [("ID", "INTEGER"), ("J", typ)])
        res = await load.load_rows(c, t, [(k, v) for k, v in enumerate(vals)])
        assert res.inserted == len(vals), res
        assert sorted(nps.data[("ADMIN", t)]) == list(enumerate(vals)), \
            nps.data[("ADMIN", t)]
        assert "€".encode("utf-8") in nps.files[-1], nps.files[-1]
    rows = [r for r in load.document()["column_encodings"]
            if r["is_active"] and r["encoding"] == "utf-8"
            and re.match(r["format_type_pattern"], "JSONB")]
    assert rows, "no column_encodings row maps JSONB to utf-8"
    print("ok   JSON, JSONB and JSONPATH values go as UTF-8 (a data row)")


async def test_empty_load_needs_the_types(env):
    nps, c = await env.conn()
    exc = await _raises(load.ProgrammingError, load.load_rows(
        c, "ICX_EMPTY", [], columns=["A", ("B", "INTEGER")]))
    assert "column A" in str(exc) and "B" not in str(exc).split("column")[1], exc
    assert ("ADMIN", "ICX_EMPTY") not in nps.tables and not nps.created_sql
    d = tempfile.mkdtemp()
    path = os.path.join(d, "e.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("A,B\n")
        exc = await _raises(load.ProgrammingError, load.load_csv(c, "ICX_EMPTY", path))
        assert "column A" in str(exc), exc
        assert not nps.created_sql
    finally:
        shutil.rmtree(d)
    res = await load.load_rows(c, "ICX_EMPTY", [], columns=[("A", "NVARCHAR(5)"),
                                                            ("B", "INTEGER")])
    assert res.created and (res.sent, res.inserted) == (0, 0), res
    assert not nps.inserts, "a 0-row load sends no INSERT"
    res = await load.load_rows(c, "ICX_NULLS", [(None,)], columns=["A"])
    assert res.created and res.inserted == 1, res
    print("ok   an empty load that must create a table refuses a column with "
          "no type and no value")


# ---------------------------------------------------------------- names

async def test_names_follow_identifier_rules(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_T", [("ID", "INTEGER"), ("NAME", "VARCHAR(10)")])
    res = await load.load_rows(c, "icx_t", [(1, "a")], columns=["id", "name"],
                               schema="admin")
    assert not res.created and res.inserted == 1, res
    assert res.table == '"ADMIN"."ICX_T"', res.table
    assert nps.data[("ADMIN", "ICX_T")] == [(1, "a")]
    assert not nps.created_sql and ("ADMIN", "icx_t") not in nps.tables
    await load.load_rows(c, "Icx_T", [{"id": 2, "Name": "b"}])
    d = tempfile.mkdtemp()
    path = os.path.join(d, "t.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("id,name\n3,c\n")
        assert (await load.load_csv(c, "icx_t", path)).inserted == 1
    finally:
        shutil.rmtree(d)
    assert sorted(nps.data[("ADMIN", "ICX_T")]) == [(1, "a"), (2, "b"), (3, "c")]
    res = await load.load_rows(c, '"icx_t"', [(4,)], columns=['"id"'])
    assert res.created and ("ADMIN", "icx_t") in nps.tables, nps.tables.keys()
    assert nps.tables[("ADMIN", "icx_t")][0][0] == "id", nps.tables
    res = await load.load_rows(c, '"we""ird"', [(5,)], columns=["A"])
    assert ("ADMIN", 'we"ird') in nps.tables and res.table == '"ADMIN"."we""ird"'
    sent = len(nps.sent)
    for bad in ('a"b', '"abc', '""', '"a"b"', 'abc"'):
        await _raises(load.ProgrammingError, load.load_rows(c, bad, [(1,)], columns=["A"]))
    await _raises(load.ProgrammingError, load.load_rows(
        c, "ICX_T", [(1, 2)], columns=["id", "ID"]))
    assert len(nps.sent) == sent, nps.sent[sent:]
    # identifier_case is read ONCE for the connection, through the catalog.
    assert [s for s in nps.sent if s.lower() == "select identifier_case"] == \
        ["SELECT identifier_case"], nps.sent
    assert await catalog.identifier_case(c) == "UPPERCASE"
    assert len([s for s in nps.sent if s.lower() == "select identifier_case"]) == 1
    nps2 = LoadNps()
    nps2.identifier_case = "LOWERCASE"
    nps2, c2 = await env.conn(nps2)
    res = await load.load_rows(c2, "Mixed", [(1,)], columns=["Id"])
    assert res.created and ("ADMIN", "mixed") in nps2.tables, nps2.tables
    assert nps2.tables[("ADMIN", "mixed")][0][0] == "id"
    nps3 = LoadNps()
    nps3.identifier_case = "MIXEDCASE"
    nps3, c3 = await env.conn(nps3)
    await _raises(catalog.CatalogError, load.load_rows(c3, "t", [(1,)], columns=["A"]))
    assert not [x for x in nps3.sent if x.lower().startswith(
        ("create", "insert", "begin"))], nps3.sent
    print("ok   names: a plain name folds to identifier_case, a quoted name "
          "keeps its case, \"\" is a quote; bad names are refused")


async def test_load_folds_with_the_catalog_function(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_LOAD_STRAßE", [("ID", "INTEGER")])
    res = await load.load_rows(c, "icx_load_straße", [(1,)], columns=["id"])
    assert not res.created and res.inserted == 1, res
    assert res.table == '"ADMIN"."ICX_LOAD_STRAßE"', res.table
    assert ("ADMIN", "ICX_LOAD_STRASSE") not in nps.tables, nps.tables.keys()
    assert "identifier_folds" not in load.document()
    real = catalog.fold_name
    try:
        catalog.fold_name = lambda d, case, text: text + "_BROKEN"
        nps2, c2 = await env.conn()
        res = await load.load_rows(c2, "icx_one", [(1,)], columns=["a"])
        assert res.created and ("ADMIN", "icx_one_BROKEN") in nps2.tables, \
            nps2.tables.keys()
    finally:
        catalog.fold_name = real
    print("ok   the load folds with catalog.fold_name (sharp s stays, one "
          "source, the mutation shows)")


async def test_one_parser_for_names_and_three_extra_refusals(env):
    assert not hasattr(load, "_QUOTED_NAME_RE"), "a second quoted-name parser"
    nps, c = await env.conn()
    doc = catalog.document()
    assert catalog.fold_name(doc, "UPPERCASE", '""') == ""
    assert catalog.fold_name(doc, "UPPERCASE", 'abc"') == 'ABC"'
    await catalog.identifier_case(c)
    sent = len(nps.sent)
    for bad in ('""', 'abc"', 'a"b', '"abc', '"a"b"'):
        for kw in ({"table": bad}, {"schema": bad}):
            args = dict(table="ICX_T", schema=None)
            args.update(kw)
            exc = await _raises(load.ProgrammingError, load.load_rows(
                c, args["table"], [(1,)], columns=["A"], schema=args["schema"]))
            assert repr(bad) in str(exc), exc
        await _raises(load.ProgrammingError, load.load_rows(c, "ICX_T", [(1,)],
                                                            columns=[bad]))
    assert len(nps.sent) == sent, nps.sent[sent:]
    real = catalog.fold_name
    seen = []
    try:
        def fake(d, case, text):
            seen.append(text)
            return "FROM_CATALOG"
        catalog.fold_name = fake
        nps2, c2 = await env.conn()
        res = await load.load_rows(c2, '"we""ird"', [(1,)], columns=["A"])
        assert res.table == '"ADMIN"."FROM_CATALOG"', res.table
        assert '"we""ird"' in seen, seen
    finally:
        catalog.fold_name = real
    print("ok   one parser (catalog.fold_name); the load refuses \"\", abc\", "
          "a\"b and a lone quote before any statement")


async def test_plain_dotted_name_is_refused_before_any_statement(env):
    # Review of PR #1118 (all drivers): sales.orders is a schema and a
    # table to the caller. The load would quote it as ONE name and create
    # the table "SALES.ORDERS". It is refused before any statement; a
    # quoted "a.b" stays allowed.
    nps, c = await env.conn()
    await catalog.identifier_case(c)
    sent = len(nps.sent)
    tmp = tempfile.mkdtemp()
    try:
        csv_path = os.path.join(tmp, "in.csv")
        with open(csv_path, "w", encoding="utf-8") as f:
            f.write("A\n1\n")
        for bad in ("sales.orders", "a.", ".b", "ADMIN.ICX_T"):
            exc = await _raises(load.ProgrammingError, load.load_rows(
                c, bad, [(1,)], columns=["A"]))
            assert repr(bad) in str(exc) and "dot" in str(exc), exc
            await _raises(load.ProgrammingError, load.load_rows(
                c, "ICX_T", [(1,)], columns=["A"], schema=bad))
            await _raises(load.ProgrammingError, load.load_rows(
                c, "ICX_T", [(1,)], columns=[bad]))
            await _raises(load.ProgrammingError, load.load_csv(c, bad, csv_path))
    finally:
        shutil.rmtree(tmp)
    assert len(nps.sent) == sent, nps.sent[sent:]
    assert nps.created_sql == [] and nps.inserts == []
    res = await load.load_rows(c, '"sales.orders"', [(1,)], columns=["A"])
    assert res.table == '"ADMIN"."sales.orders"' and res.inserted == 1, res
    assert ("ADMIN", "sales.orders") in nps.tables, nps.tables
    print("ok   a plain name with a dot is refused before any statement; "
          "a quoted \"a.b\" loads")


async def test_windows_paths_rules(env):
    # Review of PR #1118 (all drivers): no \\?\ verbatim prefix in the SQL
    # path; a refused server write goes to the platform null sink.
    sp = load._sql_path
    assert sp("\\\\?\\C:\\Temp\\smartwire-load-1\\rows.txt") == \
        "C:\\Temp\\smartwire-load-1\\rows.txt"
    assert sp("\\\\?\\UNC\\srv\\share\\w\\rows.txt") == "\\\\srv\\share\\w\\rows.txt"
    assert sp("C:\\a\\rows.txt") == "C:\\a\\rows.txt" and sp("/tmp/w/rows.txt") == "/tmp/w/rows.txt"
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_W", [("I", "INTEGER")])
    await load.load_rows(c, "ICX_W", [(1,)])
    assert "\\\\?\\" not in nps.inserts[-1], nps.inserts[-1]
    pkg = os.path.join(HERE, "..", "smartwire_async")
    for name in sorted(os.listdir(pkg)):
        if name.endswith(".py"):
            with open(os.path.join(pkg, name), encoding="utf-8") as f:
                assert "/dev/null" not in f.read(), \
                    "%s names /dev/null; use os.devnull" % name
    print("ok   Windows paths: no \\\\?\\ prefix in the SQL; os.devnull, "
          "never /dev/null")


class _WindowsOs(object):
    """The os module as the driver sees it on Windows: ntpath (backslash
    paths, \\\\?\\ verbatim prefix) and sep '\\'. ntpath.realpath off Windows
    is abspath, and it leaves a \\\\?\\ path unchanged ('..' stays), as the
    Windows realpath does for a verbatim path that does not exist."""

    def __init__(self):
        import ntpath
        self.__dict__.update(vars(os))
        self.path = ntpath
        self.sep = "\\"


async def test_windows_containment_strips_the_prefix_before_resolve(env):
    # WINDOWS CONTAINMENT (review of #1126): strip \\?\ BEFORE the resolve
    # and again after it. realpath leaves '..' inside a \\?\ path; a strip
    # only after the resolve gave C:\root\..\..\evil, which starts with
    # C:\root\ and passed the inside-root check.
    nps, c = await env.conn()
    real_os = sa._os
    sa._os = _WindowsOs()
    try:
        assert sa._realpath("\\\\?\\C:\\root\\..\\..\\evil") == "C:\\evil"
        assert sa._realpath("\\\\?\\UNC\\srv\\share\\a\\..\\b") == "\\\\srv\\share\\b"
        assert sa._realpath("\\\\?\\C:\\root") == "C:\\root"
        for root in ("\\\\?\\C:\\root", "C:\\root"):
            c._local_data_dir = root
            for asked in ("\\\\?\\C:\\root\\..\\..\\evil\\x.txt",
                          "\\\\?\\C:\\root\\..\\evil.txt",
                          "C:\\root\\..\\evil.txt"):
                c._ext_refused = None
                assert c._checked_ext_path(asked) is None, (root, asked)
                assert "outside the configured" in c._ext_refused, c._ext_refused
            c._ext_refused = None
            got = c._checked_ext_path("\\\\?\\C:\\root\\sub\\..\\in.txt")
            assert got == "C:\\root\\in.txt" and c._ext_refused is None, got
            assert c._inside_root("C:\\root\\in.txt")
        # The load file rule compares the server's request in the same form.
        token = c._ext_expect("\\\\?\\C:\\root\\w\\rows.txt")
        assert c._ext_expected_load == "C:\\root\\w\\rows.txt", c._ext_expected_load
        assert c._ext_expected_dir == "C:\\root\\w", c._ext_expected_dir
        assert c._in_expected_dir("C:\\root\\w\\T.nzlog")
        assert c._in_expected_dir("\\\\?\\C:\\root\\w\\T.nzlog")
        assert not c._in_expected_dir("\\\\?\\C:\\root\\w\\..\\T.nzlog")
        c._ext_expect_end(token)
    finally:
        sa._os = real_os
        c._local_data_dir = None
        c._ext_refused = None
    print("ok   Windows containment: \\\\?\\ is stripped before and after the "
          "resolve; '..' in a \\\\?\\ path cannot leave local_data_dir")


class _NoWalkOs(object):
    """The os module as on Windows for the secure open: no O_NOFOLLOW and
    no dir_fd, so _open_contained takes its lstat-and-compare branch."""

    def __init__(self):
        self.__dict__.update(vars(os))
        self.__dict__.pop("O_NOFOLLOW", None)
        self.supports_dir_fd = set()


async def test_local_data_dir_logs_without_the_secure_walk(env):
    # LOCAL_DATA_DIR LOGS OFF LINUX (review of jdbc #1117): with
    # local_data_dir set, the server's .nzlog must still be written on
    # Windows and macOS, where the driver has no openat walk and no kernel
    # path of a descriptor. Then the bad rows still read back: one bad row
    # with max_errors 0 gives the bad-rows error that names that row.
    tmp = tempfile.mkdtemp()
    real_os, real_fd_path = sa._os, sa.Connection.__dict__["_fd_real_path"]
    sa._os = _NoWalkOs()
    sa.Connection._fd_real_path = staticmethod(lambda fd: None)
    try:
        nps, c = await env.conn(root=tmp)
        nps.add_table("ADMIN", "ICX_NW", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
        with _Logs() as logs:
            exc = await _raises(load.BadRowsError, load.load_rows(
                c, "ICX_NW", [(1, "a"), (2, "toolong"), (3, "c")]))
        assert [(b["row"], b["column"]) for b in exc.bad_rows] == [(2, "T")], exc.bad_rows
        assert "row 2" in str(exc), exc
        assert not [m for m in logs.texts(logging.WARNING) if "not written" in m], logs.texts()
        res = await load.load_rows(c, "ICX_NW", [(1, "a"), (2, "toolong")], max_errors=1)
        assert [b["row"] for b in res.bad_rows] == [2], res.bad_rows
        assert os.listdir(tmp) == [], os.listdir(tmp)
    finally:
        sa._os, sa.Connection._fd_real_path = real_os, real_fd_path
        shutil.rmtree(tmp)
    print("ok   local_data_dir without the secure walk (Windows, macOS): the "
          ".nzlog is written and the bad row is named")


async def test_no_field_value_in_warnings_or_exception_texts(env):
    # LOG PRIVACY and EXCEPTION PRIVACY (security review of jdbc #1117): a
    # WARNING or INFO line and an exception text name the row, the line,
    # the column, the type and the error class, never a field value. The
    # NPS reason quotes the field ('value too long, "SECRET-1"'): the full
    # reason stays in bad_rows and in DEBUG.
    secret = "SECRET-1"
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_P", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
    with _Logs() as logs:
        exc = await _raises(load.BadRowsError, load.load_rows(
            c, "ICX_P", [(1, "a"), (2, secret)]))
    text = str(exc)
    assert secret not in text, text
    assert "row 2" in text and "column T" in text and "refused by the server" in text, text
    assert "value too long" not in text, text
    assert secret in exc.bad_rows[0]["reason"], exc.bad_rows
    assert not [m for m in logs.texts() if secret in m], logs.texts()
    with _Logs() as logs:
        res = await load.load_rows(c, "ICX_P", [(1, "a"), (2, secret)], max_errors=1)
    assert res.rejected == 1 and secret in res.bad_rows[0]["reason"], res.bad_rows
    loud = [m for r in logs.records if r.levelno >= logging.INFO
            for m in [r.getMessage()]]
    assert any("row 2" in m and "column T" in m for m in loud), loud
    assert not [m for m in loud if secret in m], loud
    assert [m for m in logs.texts(logging.DEBUG) if secret in m], logs.texts()
    # The server ignores MAXERRORS: the client check names no value either.
    nps.honour_maxerrors = False
    exc = await _raises(load.BadRowsError, load.load_rows(c, "ICX_P", [(2, secret)]))
    assert secret not in str(exc) and "row 1" in str(exc), exc
    nps.honour_maxerrors = True
    # Client-side refusals: the code point and the position, not the text.
    nps.add_table("ADMIN", "ICX_Q", [("V", "VARCHAR(20)"), ("R", "REAL")])
    exc = await _raises(load.DataError, load.load_rows(c, "ICX_Q", [("ab\u4f60", 1.0)]))
    assert "\u4f60" not in str(exc) and "U+4F60" in str(exc), exc
    assert "row 1" in str(exc) and "column V" in str(exc), exc
    tmp, path = _csv("V,R\nok,Infinity\n")
    try:
        exc = await _raises(load.DataError, load.load_csv(c, "ICX_Q", path))
        assert "Infinity" not in str(exc) and "column R" in str(exc), exc
        assert "0.0" in str(exc), exc        # the reason of the rule row
    finally:
        shutil.rmtree(tmp)
    tmp, path = _csv('V,R\n"a"Z-SECRET,1\n')
    try:
        exc = await _raises(load.ProgrammingError, load.load_csv(c, "ICX_Q", path))
        assert "Z-SECRET" not in str(exc) and "'Z'" not in str(exc), exc
        assert "line 2" in str(exc) and "U+005A" in str(exc), exc
    finally:
        shutil.rmtree(tmp)
    reader = load._TextRules({"text_rules": [
        {"rule_order": 1, "is_active": True, "kind": "integer",
         "pattern": "^[0-9]+$"}]}, (11, 2))
    try:
        reader.kind(secret)
        raise AssertionError("no text rule must raise")
    except load.LoadRulesError as e:
        assert secret not in str(e) and "8 characters" in str(e), e
    print("ok   no field value in a WARNING or INFO line or an exception text; "
          "the full reason is in bad_rows and DEBUG")


async def test_duplicate_column_names_are_refused_before_the_file(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_D", [("A", "INTEGER"), ("B", "INTEGER")])
    before = _leftovers()
    d = tempfile.mkdtemp()
    path = os.path.join(d, "d.csv")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("a,a\n1,2\n")
        for table in ("icx_d", "icx_new"):
            exc = await _raises(load.ProgrammingError, load.load_csv(c, table, path))
            assert "same name" in str(exc) or "given twice" in str(exc), exc
    finally:
        shutil.rmtree(d)
    for cols in (["a", "A"], ["a", "a"], ["A", "a"]):
        for table in ("icx_d", "icx_new_d"):
            await _raises(load.ProgrammingError, load.load_rows(
                c, table, [(1, 2)], columns=cols))
    assert not nps.inserts and not nps.created_sql
    assert _leftovers() == before, "a temporary file was written"
    print("ok   a,a (or a and A) into an existing or a new table is refused "
          "before any file is written")


# ---------------------------------------------------------------- load_csv

def _csv(text, name="in.csv"):
    tmp = tempfile.mkdtemp()
    path = os.path.join(tmp, name)
    with open(path, "wb") as f:
        f.write(text.encode("utf-8") if isinstance(text, str) else text)
    return tmp, path


async def test_csv_new_table_reads_every_row(env):
    body = ('﻿ID,CODE,AMOUNT,NOTE,WHEN\r\n'
            '1,00123,1.50,"a, ""quoted""\nline",2024-01-02 03:04:05\r\n'
            '2,77,-12.5,,2024-02-29 00:00:00\r\n'
            '\r\n'
            '3,78,0.25,"",2024-13-45 00:00:00\r\n')
    tmp, path = _csv(body)
    try:
        nps, c = await env.conn()
        res = await load.load_csv(c, "ICX_CSV", path)
        assert (res.sent, res.inserted, res.created) == (3, 3, True), res
        assert nps.created_sql == [
            'CREATE TABLE "ADMIN"."ICX_CSV" ("ID" BIGINT, "CODE" NVARCHAR(5), '
            '"AMOUNT" NUMERIC(4,2), "NOTE" NVARCHAR(16), "WHEN" NVARCHAR(19)) '
            'DISTRIBUTE ON RANDOM'], nps.created_sql
        got = sorted(nps.data[("ADMIN", "ICX_CSV")])
        assert got[0] == (1, "00123", Decimal("1.50"), 'a, "quoted"\nline',
                          "2024-01-02 03:04:05"), got[0]
        assert got[1][3] is None and got[2][3] == "", got
    finally:
        shutil.rmtree(tmp)
    print("ok   load_csv: header, quotes, NULL and '', every row decides the type")


async def test_csv_bad_row_names_the_line(env):
    tmp, path = _csv("I,T\n1,a\n2,toolong\n3,c\n")
    extra = []
    try:
        nps, c = await env.conn()
        nps.add_table("ADMIN", "ICX_C", [("I", "INTEGER"), ("T", "VARCHAR(1)")])
        exc = await _raises(load.BadRowsError, load.load_csv(c, "ICX_C", path))
        assert exc.bad_rows[0]["line"] == 3 and exc.bad_rows[0]["row"] == 2, exc.bad_rows
        assert "line 3" in str(exc), exc
        res = await load.load_csv(c, "ICX_C", path, max_errors=1)
        assert (res.inserted, res.rejected) == (2, 1), res
        for text, kind in (("I,T\n1\n", load.ProgrammingError),
                           ('I,T\n1,"open\n', load.ProgrammingError),
                           (b"I,T\n1,\xff\n", load.DataError)):
            t, p = _csv(text)
            extra.append(t)
            await _raises(kind, load.load_csv(c, "ICX_C", p))
        await _raises(load.ClientFileError, load.load_csv(
            c, "ICX_C", os.path.join(tmp, "missing.csv")))
        t, p2 = _csv("9;z\n")
        extra.append(t)
        res = await load.load_csv(c, "ICX_C", p2, header=False, delimiter=";",
                                  columns=["I", "T"])
        assert res.inserted == 1 and (9, "z") in nps.data[("ADMIN", "ICX_C")]
    finally:
        for t in [tmp] + extra:
            shutil.rmtree(t)
    print("ok   load_csv: a bad row names its CSV line; width, quote, UTF-8 "
          "and missing-file errors raise")


# ---------------------------------------------------------------- event loop

class _Row(object):
    """A row that records the thread that reads it."""
    seen = set()

    def __init__(self, v):
        self.v = (v,)

    def __len__(self):
        _Row.seen.add(threading.get_ident())
        return 1

    def __getitem__(self, i):
        return self.v[i]

    def __iter__(self):
        _Row.seen.add(threading.get_ident())
        return iter(self.v)


class _SlowRow(_Row):
    """A row that takes 0.5 ms to read: the write takes about 10 s."""

    def __init__(self):
        _Row.__init__(self, "x")

    def __len__(self):
        threading.Event().wait(0.0005)
        return 1


import collections.abc as _abc  # noqa: E402
_abc.Sequence.register(_Row)


async def test_rows_and_file_work_off_the_event_loop(env):
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_L", [("I", "INTEGER")])
    nps.block = 4096
    _Row.seen.clear()
    rows = [_Row(k) for k in range(20000)]
    real_sleep = asyncio.sleep
    yields = []

    async def counting_sleep(delay, *a, **kw):
        if delay == 0:
            yields.append(1)
        return await real_sleep(delay, *a, **kw)
    sa.asyncio.sleep = counting_sleep
    try:
        res = await load.load_rows(c, "ICX_L", rows)
    finally:
        sa.asyncio.sleep = real_sleep
    assert res.inserted == 20000, res
    loop_thread = threading.get_ident()
    assert _Row.seen and loop_thread not in _Row.seen, \
        "the rows were read on the event loop thread"
    blocks = len(nps.files[-1]) // 4096
    assert len(yields) >= blocks - 1, (len(yields), blocks)
    print("ok   the rows are read and the file is written in a worker thread; "
          "the send yields after each block (%d blocks)" % blocks)


async def test_iterator_rows_are_read_off_the_event_loop(env):
    # Review N6 of PR #1112: a generator (or another iterable that is not a
    # list) is read once into a list. That read runs user code and can take
    # long: it must run in the worker thread, never on the event loop.
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_L", [("I", "INTEGER")])
    seen = set()

    def gen():
        for k in range(1000):
            seen.add(threading.get_ident())
            yield (k,)
    res = await load.load_rows(c, "ICX_L", gen())
    assert res.inserted == 1000, res
    assert seen and threading.get_ident() not in seen, \
        "the iterator was read on the event loop thread"
    assert nps.data[("ADMIN", "ICX_L")] == [(k,) for k in range(1000)]
    print("ok   an iterator of rows is read in the worker thread")


async def test_thread_bound_iterator_gives_a_load_error(env):
    # Review round 2 of PR #1112, note 2: a non-list iterable is read in the
    # worker thread. A sqlite3 cursor refuses that thread. The caller gets
    # load.ProgrammingError that says to pass list(cursor), never the
    # foreign sqlite3.ProgrammingError; nothing is sent.
    import sqlite3
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_L", [("I", "INTEGER")])
    db = sqlite3.connect(":memory:")
    try:
        cur = db.execute("SELECT 1 UNION ALL SELECT 2")
        exc = await _raises(load.ProgrammingError, load.load_rows(c, "ICX_L", cur))
        assert "list(" in str(exc) and isinstance(exc.__cause__, sqlite3.ProgrammingError), exc
        assert nps.inserts == [] and "begin" not in _words(nps), nps.sent
        res = await load.load_rows(c, "ICX_L", list(db.execute("SELECT 1 UNION ALL SELECT 2")))
        assert res.inserted == 2, res
    finally:
        db.close()
    print("ok   a thread-bound iterator (sqlite3 cursor) gives load.ProgrammingError "
          "that says to pass list(cursor)")


async def test_cancel_waits_for_the_thread_and_removes_the_file(env):
    before = _leftovers()
    nps, c = await env.conn()
    nps.add_table("ADMIN", "ICX_L", [("T", "NVARCHAR(10)")])
    rows = [_SlowRow() for _k in range(20000)]     # about 10 s to write
    task = asyncio.ensure_future(load.load_rows(c, "ICX_L", rows))
    while not _leftovers() - before:
        await asyncio.sleep(0.001)
    t0 = asyncio.get_running_loop().time()
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    else:
        raise AssertionError("the load must end with CancelledError")
    assert asyncio.get_running_loop().time() - t0 < 5, "the cancel waited for the whole file"
    assert _leftovers() == before, "the temporary directory is left"
    assert nps.inserts == [], "nothing is sent after a cancel"
    print("ok   a cancel during the file write stops the thread and removes "
          "the temporary directory; nothing is sent")


# ----------------------------------------- rules 8, 11, 13-19 of section 7.5
# The cases of the sync Python reference test load_rules_8_19_test.py.

async def test_rule8_letters_only_reason_is_in_no_message(env):
    # SERVER REASON CLASS (7.5 rule 8): even a letters-only reason ("Bad
    # numeric value Smith in column 3") can hold a name, so no part of it
    # goes into a WARNING, an INFO line or an exception text.
    reason = "Bad numeric value Smith in column 3"
    orig = globals()["check_value"]

    def letters(sql_type, raw):
        v, why = orig(sql_type, raw)
        return v, (why and reason)
    nps, c = await env.conn()
    nps.add_table("ADMIN", "FU_R8", [("ID", "INTEGER")])
    globals()["check_value"] = letters
    try:
        with _Logs() as logs:
            res = await load.load_rows(c, "FU_R8", [(1,), ("x",)], max_errors=1)
            exc = await _raises(load.BadRowsError,
                                load.load_rows(c, "FU_R8", [(1,), ("x",)]))
    finally:
        globals()["check_value"] = orig
    assert reason in res.bad_rows[0]["reason"] and reason in exc.bad_rows[0]["reason"]
    loud = [r.getMessage() for r in logs.records if r.levelno >= logging.INFO]
    assert loud and not [m for m in loud if "Smith" in m], loud
    assert "Smith" not in str(exc), exc
    print("ok   rule 8: a letters-only reason is in no WARNING or exception")


def _doc_changed(change):
    with open(load._file_path(), encoding="utf-8") as f:
        doc = json.load(f)
    change(doc)
    tmp = tempfile.mkdtemp()
    path = os.path.join(tmp, "bulk-load.json")
    with open(path, "w", encoding="utf-8") as f:
        json.dump(doc, f)
    return tmp, path


async def test_rule11_five_checks_and_inactive_rows(env):
    # RULE KEYS AND is_active (7.5 rule 11): a bad value in an active row
    # is an error when the file loads; a row that is switched off may name
    # a value that this driver does not implement.
    def refused(change, want):
        tmp, path = _doc_changed(change)
        try:
            try:
                load.document(path)
            except load.LoadRulesError as e:
                assert want in str(e), (want, str(e))
                return
            raise AssertionError("no LoadRulesError for %s" % want)
        finally:
            shutil.rmtree(tmp)

    def stat(doc):
        doc["type_rules"][0]["limits"][0]["stat"] = "min_valu"

    def tmpl(doc):
        doc["type_rules"][0]["template"] = "NUMERIC({precison},0)"

    def opt(doc):
        doc["using_options"][0]["value"] = "{log_dir}"

    def icase(doc):
        doc["value_refusals"][0]["ignore_case"] = "yes"

    def esc(doc):
        doc["escape_rules"]["escape"] = "ab"
    refused(stat, "min_valu")
    refused(tmpl, "precison")
    refused(opt, "log_dir")
    refused(icase, "ignore_case")
    refused(esc, "escape")

    def off(doc):
        doc["type_rules"][0]["limits"][0]["stat"] = "min_valu"
        doc["type_rules"][0]["is_active"] = False
        doc["column_encodings"][0]["encoding"] = "ebcdic"
        doc["column_encodings"][0]["is_active"] = False
    tmp, path = _doc_changed(off)
    try:
        load.document(path)
    finally:
        shutil.rmtree(tmp)
    print("ok   rule 11: five checks refuse a bad copy; inactive rows pass")


async def test_rule13_17_same_file_needs_a_real_inode(env):
    import types
    from unittest import mock

    def st(dev, ino):
        return types.SimpleNamespace(st_dev=dev, st_ino=ino)
    assert sa._same_file(st(1, 5), st(1, 5)) is True
    assert sa._same_file(st(1, 0), st(1, 0)) is False
    assert sa._same_file(st(1, 5), st(2, 5)) is False
    assert sa._same_file(st(1, 5), st(1, 6)) is False
    # An unload file whose name now gives inode 0 is never removed.
    with tempfile.TemporaryDirectory() as d:
        name = os.path.join(d, "u.txt")
        fh = open(name, "wb")
        s = os.fstat(fh.fileno())
        _nps, c = await env.conn()
        c._unload_created = [(name, fh, s, None)]
        zero = types.SimpleNamespace(st_mode=s.st_mode, st_dev=s.st_dev, st_ino=0)
        with _Logs() as logs, mock.patch.object(os, "stat", return_value=zero):
            c._remove_failed_unloads(RuntimeError("x"))
        assert [m for m in logs.texts() if "cannot prove same file: inode 0" in m], logs.texts()
        assert os.path.exists(name), "a file of inode 0 was removed"
    print("ok   rules 13/17: inode 0 never proves the same file")


async def test_rule15_value_checks_for_each_kind(env):
    import datetime
    nps, c = await env.conn()
    nps.add_table("ADMIN", "FU_R15", [("R", "REAL")])
    # '1,5' for a REAL is a data error of the server, never 1.
    exc = await _raises(load.BadRowsError, load.load_rows(c, "FU_R15", [("1,5",)]))
    assert exc.bad_rows[0]["row"] == 1
    assert nps.data[("ADMIN", "FU_R15")] == []
    tmp, path = _csv('r\n"1,5"\n')
    try:
        await _raises(load.BadRowsError, load.load_csv(c, "FU_R15", path))
    finally:
        shutil.rmtree(tmp)
    assert nps.data[("ADMIN", "FU_R15")] == []

    class Ts(datetime.datetime):
        nanosecond = 123
    nps.add_table("ADMIN", "FU_R15T", [("T", "TIMESTAMP")])
    exc = await _raises(load.DataError, load.load_rows(
        c, "FU_R15T", [(Ts(2024, 1, 2, 3, 4, 5, 6),)]))
    assert "nanoseconds" in str(exc), exc
    assert nps.data[("ADMIN", "FU_R15T")] == []
    print("ok   rule 15: 1,5 for a float is an error; sub-microsecond refused")


async def test_rule18_failed_load_in_caller_tx_allows_only_rollback(env):
    other = tempfile.mkdtemp()
    try:
        cases = [("count above rows sent", dict(extra_count=1), [(1,), (2,)], 0),
                 ("file never read", dict(read_file=False), [(1,)], 0),
                 ("log outside the work dir",
                  dict(log_dir_override=os.path.realpath(other)), [(1,), ("x",)], 1)]
        for what, attrs, rows, max_errors in cases:
            nps, c = await env.conn()
            nps.add_table("ADMIN", "FU_R18", [("I", "INTEGER")])
            for k, v in attrs.items():
                setattr(nps, k, v)
            await c.begin()
            try:
                await load.load_rows(c, "FU_R18", rows, max_errors=max_errors)
            except sa.SmartWireError:
                pass
            else:
                raise AssertionError("the load must fail: " + what)
            sent = len(nps.sent)
            await _raises(sa.SmartWireError, c.commit())
            assert "commit" not in [w for w in _words(nps)[sent:]], (what, nps.sent)
            await c.rollback()
            assert not c.in_transaction and not c.transaction_failed, what
    finally:
        shutil.rmtree(other)
    print("ok   rule 18: a failed load in the caller's tx: COMMIT throws, "
          "ROLLBACK works")


def _e_frame(logdir=b"/w", cname=b"T", data=b"LOG"):
    return (b"e" + MARK + i32(len(logdir) + 1) + logdir + b"\0" + cname
            + b"\0" + i32(1) + i32(len(data)) + data + i32(0))


X_FRAME = b"x" + MARK + i32(7)


class FramesNps(LoadNps):
    """The reply to 'select 1' is the error and then `frames`, then 'Z'."""

    def __init__(self, frames):
        LoadNps.__init__(self)
        self.frames = frames

    async def _run(self, sql, reader, writer):
        if sql.lower().strip() == "select 1":
            return self._fail("load failed") + self.frames
        return await LoadNps._run(self, sql, reader, writer)


async def test_rule16_drain_after_e_error_reads_e_and_x(env):
    # DRAIN AFTER 'E': E, e, Z and E, x (non-zero field), Z drain to 'Z'.
    for frames in (_e_frame(), X_FRAME):
        nps, c = await env.conn(FramesNps(frames))
        exc = await _raises(sa.SmartWireError, c.query("select 1"))
        assert "load failed" in str(exc), exc
        assert not c._closed, "the drain closed the connection"
        res = await c.query("select current_schema")
        assert res.rows == [["ADMIN"]] or res.rows == [("ADMIN",)], res.rows
    print("ok   rule 16: E, e, Z and E, x, Z drain to Z, connection usable")


class LateFramesNps(LoadNps):
    """Holds the INSERT until the cancel request, then sends `frames`
    (frames of 'e', 'x' and a late 'l'), the cancel error and 'Z'. The
    status words that the driver sends for the 'l' are in `answers`."""

    def __init__(self, frames, ask):
        LoadNps.__init__(self)
        self.cancel_seen = asyncio.Event()
        self.frames, self.ask, self.answers = frames, ask, []

    async def serve(self, reader, writer):
        first = await reader.readexactly(1)
        if first == b"\0":
            await reader.readexactly(15)
            self.cancel_seen.set()
            writer.close()
            return
        await LoadNps.serve(self, reader, writer, head=first)

    async def _insert(self, m, reader, writer):
        path = _unlit(m.group(4))
        await self.cancel_seen.wait()
        writer.write(self.frames)
        if self.ask:
            writer.write(b"l" + MARK + MARK + path.encode() + b"\0" + i32(1)
                         + i32(0) + i32(self.block))
            await writer.drain()
            await reader.readexactly(4)                     # client version
            while True:
                status = struct.unpack(">i", await reader.readexactly(4))[0]
                self.answers.append(status)
                if status == 1:
                    n = struct.unpack(">i", await reader.readexactly(4))[0]
                    await reader.readexactly(n)
                elif status == 3:
                    break
                else:
                    await reader.readexactly(8)
                    break
        return self._fail("Query was cancelled.")


async def test_rule14_19_drain_after_cancel_reads_e_x_and_late_l(env):
    for frames, ask in ((_e_frame() + X_FRAME, False), (b"", True)):
        nps = LateFramesNps(frames, ask)
        nps.add_table("ADMIN", "FU_R19", [("T", "NVARCHAR(30)")])
        nps, c = await env.conn(nps)
        task = asyncio.ensure_future(load.load_rows(c, "FU_R19", [("x",)]))
        while not nps.inserts:
            await asyncio.sleep(0.001)
        await asyncio.sleep(0.01)
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
        await asyncio.wait_for(c._wait_recovery(), 30)
        assert nps.cancel_seen.is_set()
        assert not c._closed, "the drain closed the connection (frames %r)" % frames[:1]
        if ask:
            assert nps.answers and nps.answers[0] not in (1, 3), \
                "a late 'l' got data or DONE: %r" % nps.answers
        assert nps.data[("ADMIN", "FU_R19")] == []
    print("ok   rules 14/19: the cancel drain reads e, x and a late l to Z; "
          "the late l gets the error frame")


class LateAskAfterErrorNps(LoadNps):
    """The reply to 'select 1' is the error, then a late 'l' file request,
    then 'Z'. What the driver writes for the request goes to `got`."""

    def __init__(self):
        LoadNps.__init__(self)
        self.got = None

    async def _run(self, sql, reader, writer):
        if sql.lower().strip() != "select 1":
            return await LoadNps._run(self, sql, reader, writer)
        writer.write(self._fail("load failed") + b"l" + MARK + MARK
                     + b"/tmp/late\0" + i32(1))
        await writer.drain()
        version = await reader.readexactly(4)               # client version
        writer.write(i32(0) + i32(self.block))              # format, block
        await writer.drain()
        self.got = version + await reader.readexactly(len(sa._EXTAB_ERROR_FRAME))
        return b""


async def test_rule19_late_l_after_an_e_error_gets_the_error_frame(env):
    # A late 'l' in the drain after 'E': the driver sends its client
    # version, then the error frame, never data, and reads on to 'Z'.
    nps, c = await env.conn(LateAskAfterErrorNps())
    exc = await _raises(sa.SmartWireError, c.query("select 1"))
    assert "load failed" in str(exc), exc
    assert nps.got == i32(1) + sa._EXTAB_ERROR_FRAME, nps.got
    assert not c._closed, "the drain closed the connection"
    res = await c.query("select current_schema")
    assert [list(r) for r in res.rows] == [["ADMIN"]], res.rows
    print("ok   rule 19: a late l after an E error gets the error frame; "
          "the connection stays usable")


async def test_rule18_cancel_of_the_load_in_the_caller_tx(env):
    # FAILED LOAD IN CALLER TX, cancel path: the caller cancels the load
    # task after the INSERT started. The recovery drains the answer; the
    # transaction then allows only ROLLBACK.
    nps = CancelLogNps(False)
    nps.add_table("ADMIN", "FU_R18C", [("I", "INTEGER")])
    nps, c = await env.conn(nps)
    await c.begin()
    task = asyncio.ensure_future(load.load_rows(c, "FU_R18C", [(1,)]))
    while not nps.inserts:
        await asyncio.sleep(0.001)
    await asyncio.sleep(0.01)
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    await asyncio.wait_for(c._wait_recovery(), 30)
    assert not c._closed
    sent = len(nps.sent)
    exc = await _raises(sa.SmartWireError, c.commit())
    assert getattr(exc, "sqlstate", None) in ("40000", None), exc
    assert "40000" in str(exc) or getattr(exc, "sqlstate", None) == "40000", exc
    assert "commit" not in _words(nps)[sent:], nps.sent
    await c.rollback()
    assert not c.in_transaction and not c.transaction_failed
    print("ok   rule 18: a cancelled load in the caller's tx: COMMIT throws "
          "40000, no COMMIT is sent, ROLLBACK works")


async def main():
    logging.disable(logging.CRITICAL)
    # A private temp root: other test runs on the host also create
    # smartwire-load-* directories in the shared temp directory, and the
    # leftover checks must see only the directories of this run.
    private_tmp = tempfile.mkdtemp(prefix="pyasync-load-test-")
    tempfile.tempdir = private_tmp
    sa._login = no_login          # the fake server has no handshake
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        env = Env()
        try:
            await asyncio.wait_for(t(env), 120)
        except Exception as exc:  # report every test, then fail
            failed += 1
            import traceback
            traceback.print_exc()
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
        finally:
            await env.close()
            load._doc_cache.clear()
    tempfile.tempdir = None
    shutil.rmtree(private_tmp, ignore_errors=True)
    if failed:
        print("%d of %d bulk-load tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d bulk-load tests passed" % len(tests))


asyncio.run(main())
