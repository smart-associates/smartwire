"""#990: fast unload of a query to Arrow or Parquet through a transient
external table.

to_arrow() reads the rows through the query protocol and parses each value
in Python. An unload lets the appliance write its text format to a client
file (REMOTESOURCE 'odbc', handled by smartwire_async), and pyarrow parses
that file in C++. The driver code path of the file transfer is the one of
smartwire_async: this module only builds the SQL and reads the file.

Facts measured on NPS 7.2 and NPS 11.2 (2026-12-11), which decide the
design:

* With ESCAPECHAR '\\', NPS escapes the delimiter, the escape character,
  LF and CR in a value. QUOTEDVALUE has no effect on an unload.
* A NULL of a text column is the NULLVALUE token, and a string equal to
  the token is written with an escape (\\NULL). pyarrow removes the escape
  before it compares a value with its null tokens, so it cannot tell the
  two apart. Each text or binary column therefore gets a NULL indicator
  column ("col IS NULL") at the end of the row.
* A NULL of a non-text column is an empty field.
* A wrapping SELECT does not keep the ORDER BY of the inner query, so a
  top-level ORDER BY is refused.
* FLOAT8 is written with 15 and REAL with 6 significant digits, so a FLOAT
  column is refused unless the caller accepts the rounding.
* A BC date or timestamp is written with NUL bytes for the year. The cast
  fails and the error names the column.
* CHAR(n) and NCHAR(n) lose their trailing blanks; the reader pads them
  back to n characters, as to_arrow gives them.
* The CREATE EXTERNAL TABLE statement returns the row count it wrote.
"""

import asyncio
import codecs
import logging
import os
import re
import secrets
import shutil
import tempfile
import threading
from typing import Any, Callable, Dict, List, Optional, Sequence

import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.csv as pcsv

_log = logging.getLogger("smartwire_arrow")

_OID_FLOATS = (700, 701)
_OID_UTF8_TEXT = (2522, 2530)                 # NCHAR, NVARCHAR: always UTF-8
_OID_CHAR_TEXT = (18, 25, 1042, 1043)         # CHAR, VARCHAR: char_varchar_encoding
_OID_PADDED = (1042, 2522)                    # CHAR(n), NCHAR(n)
_OID_TIMES = (1083, 1266)                     # TIME, TIME WITH TIME ZONE
_OID_INTERVAL = 1186
# The INTERVAL words of an unload ("1 year 2 month ", "-2 day ") and the
# word that to_arrow (smartwire_async _fmt_interval) prints for each.
_INTERVAL_UNITS = {"year": "year", "years": "year", "month": "mon", "months": "mon",
                   "mon": "mon", "mons": "mon", "day": "day", "days": "day"}
# The Python codec of each char_varchar_encoding value. smartwire_async.connect
# checks the value first and raises for an unknown one.
_CODECS = {"iso8859-15": "iso8859-15", "iso8859-1": "iso8859-1", "utf-8": "utf-8"}
_SPELLINGS = {"latin9": "iso8859-15", "latin-9": "iso8859-15", "latin1": "iso8859-1",
              "latin": "iso8859-1", "latin-1": "iso8859-1", "utf8": "utf-8"}


def _codec(value: str) -> str:
    name = str(value).strip().lower()
    try:
        codec = codecs.lookup(_SPELLINGS.get(name, name)).name
    except LookupError:
        codec = None
    if codec not in _CODECS:
        raise ValueError("smartwire_arrow: char_varchar_encoding must be latin9, latin1 or"
                         " utf8 (got %r)" % (value,))
    return codec


_LINE_END = re.compile(r"[\r\n]")


def _has_top_level_order_by(sql: str) -> bool:
    """True when ORDER BY stands outside every parenthesis, literal, quoted
    identifier and comment. An unterminated literal or comment gives False:
    the server then rejects the SQL with its own error."""
    i, n, depth, prev = 0, len(sql), 0, ""     # depth: of parentheses
    while i < n:
        ch = sql[i]
        if ch in "'\"":
            j = i + 1
            while True:
                j = sql.find(ch, j)
                if j < 0:
                    return False
                if sql.startswith(ch + ch, j):
                    j += 2
                    continue
                break
            i, prev = j + 1, ""
        elif sql.startswith("--", i):
            # NPS ends a '--' comment at the first CR or LF (live on NPS 7.2
            # and 11.2). Waiting for LF alone read 'x --c' CR 'ORDER BY a'
            # as all comment, so an unload lost the order with no error.
            m = _LINE_END.search(sql, i + 2)
            i = m.start() if m else n
        elif sql.startswith("/*", i):
            # NPS nests block comments (live on NPS 7.2 and 11.2): count the
            # depth, or the text after the first */ of a nested comment
            # would read as code. The comment depth has its own variable:
            # sharing the parenthesis depth set it to 0 after a comment, so
            # the ORDER BY of a subquery read as a top-level ORDER BY.
            nest, j = 1, i + 2
            while j < n and nest:
                if sql.startswith("/*", j):
                    nest, j = nest + 1, j + 2
                elif sql.startswith("*/", j):
                    nest, j = nest - 1, j + 2
                else:
                    j += 1
            if nest:
                return False
            i = j
        elif ch.isalnum() or ch == "_":
            j = i
            while j < n and (sql[j].isalnum() or sql[j] in "_$"):
                j += 1
            word = sql[i:j].upper()
            if depth == 0 and prev == "ORDER" and word == "BY":
                return True
            i, prev = j, word
        else:
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            if not ch.isspace():
                prev = ""
            i += 1
    return False


def _sql_literal(text: str) -> str:
    return "'" + text.replace("'", "''") + "'"


class _Spec:
    """One result column: its Arrow type and the file fields it reads."""

    def __init__(self, info, pos: int, arrow_type, text: bool):
        self.name = info.name
        self.oid = info.type_oid
        self.length = getattr(info, "length", None)
        self.pos = pos
        self.type = arrow_type
        self.text = text
        self.null_pos: Optional[int] = None


def _specs(column_info) -> List[_Spec]:
    from . import _OID_NUMERIC, _arrow_type
    specs = []
    for k, c in enumerate(column_info):
        typ = _arrow_type(c.type_oid)
        if (c.type_oid == _OID_NUMERIC and c.precision is not None and c.scale is not None
                and 1 <= c.precision <= 38):
            typ = pa.decimal128(c.precision, c.scale)
        specs.append(_Spec(c, k, typ, typ in (pa.string(), pa.binary())))
    extra = len(specs)
    for s in specs:
        if s.text:
            s.null_pos = extra
            extra += 1
    return specs


def _unload_sql(path: str, logdir: str, body: str, specs: List[_Spec]) -> str:
    names = ["C%d" % (s.pos + 1) for s in specs]
    select = names + ["C%d IS NULL" % (s.pos + 1) for s in specs if s.text]
    # The file format: '|' between fields, '\' before a special character
    # in a value, NULL as the null token of text columns (the indicator
    # decides), booleans as 1 and 0. LOGDIR keeps any log file in the
    # temp directory, which the caller removes.
    return ("CREATE EXTERNAL TABLE %s USING (REMOTESOURCE 'odbc' DELIMITER '|'"
            " ESCAPECHAR '\\' NULLVALUE 'NULL' BOOLSTYLE '1_0' LOGDIR %s)"
            " AS SELECT %s FROM (%s\n) SW_UNLOAD_Q (%s)"
            % (_sql_literal(path), _sql_literal(logdir), ", ".join(select), body,
               ", ".join(names)))


def _error(text: str, sqlstate: Optional[str] = None) -> Exception:
    from . import smartwire_async
    return smartwire_async.SmartWireError(text, sqlstate=sqlstate)


def _decode(raw: pa.Array, spec: _Spec, codec: str) -> pa.Array:
    """Bytes of a text column to a string array. Bytes that the codec cannot
    decode raise SQLSTATE 22021 and name the column: never NULL or U+FFFD."""
    latin = spec.oid in _OID_CHAR_TEXT and codec != "utf-8"
    try:
        out = raw.cast(pa.string())
    except pa.ArrowInvalid:
        out = None
        if not latin:
            raise _error("smartwire_arrow: column %r (type OID %d) holds bytes that are not"
                         " valid UTF-8" % (spec.name, spec.oid), sqlstate="22021")
    # A latin codec maps a non-ASCII byte to another character than UTF-8
    # does, so only an all-ASCII column may skip the Python decode.
    if latin and (out is None or pc.all(pc.string_is_ascii(out)).as_py() is False):
        out = pa.array([None if v is None else v.decode(codec) for v in raw.to_pylist()],
                       type=pa.string())
    return out


def _time_text(values: pa.Array) -> pa.Array:
    """An unload writes a TIME or TIMETZ with zero seconds as HH:MM
    ('10:20+01'); to_arrow gives HH:MM:SS ('10:20:00+01')."""
    return pc.replace_substring_regex(values, pattern=r"^(\d+:\d\d)($|[+-].*$)",
                                      replacement=r"\1:00\2")


def _interval_text(text: str) -> str:
    """The unload text of an INTERVAL ('-1 day -02:00', '3 month 00:00:01',
    '1 year 2 month ') as to_arrow prints it ('-1 day -02:00:00',
    '3 mons 00:00:01', '1 year 2 mons'). Each part keeps its sign. Text
    that does not have this form raises: never a guess."""
    words = text.split()
    out, i = [], 0
    if not words:
        raise ValueError("empty INTERVAL text")
    while i < len(words):
        w = words[i]
        if ":" in w and i == len(words) - 1:
            sign, hms = ("-", w[1:]) if w.startswith("-") else ("", w)
            main, dot, frac = hms.partition(".")
            fields = main.split(":")
            if len(fields) == 2:
                fields.append("00")
            if len(fields) != 3 or not all(f.isdigit() for f in fields) or (
                    dot and not frac.isdigit()):
                # No value in the text: it can be personal data (#990).
                raise ValueError("an INTERVAL time part has an unknown form")
            out.append(sign + ":".join(fields) + dot + frac)
            i += 1
            continue
        unit = _INTERVAL_UNITS.get(words[i + 1].lower()) if i + 1 < len(words) else None
        if unit is None or not w.lstrip("-").isdigit():
            raise ValueError("an INTERVAL text has an unknown form")
        n = int(w)
        out.append("%d %s%s" % (n, unit, "" if abs(n) == 1 else "s"))
        i += 2
    return " ".join(out)


def _convert(batch: pa.RecordBatch, specs: List[_Spec], codec: str) -> pa.RecordBatch:
    arrays = []
    for s in specs:
        raw = batch.column(s.pos)
        if s.text:
            flag = batch.column(s.null_pos)
            ok = pc.is_in(flag, value_set=pa.array([b"0", b"1"], pa.binary()))
            if not pc.all(ok).as_py():
                # The indicator is 0 or 1. Another value means that the
                # fields moved: never guess which value is NULL.
                raise _error("smartwire_arrow: the unload file does not have the expected"
                             " fields (column %r)" % s.name)
            null = pc.equal(flag, pa.scalar(b"1", pa.binary()))
            values = raw if s.type == pa.binary() else _decode(raw, s, codec)
            # NULL first: the text of a NULL row is the null token, not a value.
            values = pc.if_else(null, pa.scalar(None, s.type), values)
            if s.oid in _OID_TIMES:
                values = _time_text(values)
            elif s.oid == _OID_INTERVAL:
                try:
                    values = pa.array([v if v is None else _interval_text(v)
                                       for v in values.to_pylist()], type=pa.string())
                except ValueError as e:
                    raise ValueError("smartwire_arrow: column %r (type OID %d): %s"
                                     % (s.name, s.oid, e)) from e
            if s.oid in _OID_PADDED and s.length:
                # The unload removes the trailing blanks of CHAR(n) and
                # NCHAR(n). to_arrow gives them padded to n characters.
                values = pc.utf8_rpad(values, width=s.length, padding=" ")
            arrays.append(values)
            continue
        text = raw.cast(pa.string()) if raw.type != pa.string() else raw
        text = pc.if_else(pc.equal(text, ""), pa.scalar(None, pa.string()), text)
        try:
            arrays.append(text.cast(s.type))
        except (pa.ArrowInvalid, pa.ArrowNotImplementedError) as e:
            hint = ""
            if s.type in (pa.date32(), pa.timestamp("us")):
                hint = ("; NPS writes the year of a BC date as NUL bytes in an external"
                        " table, so unload cannot read BC values: use to_arrow")
            # The pyarrow text quotes the value ("Failed to parse string:
            # 'x'"), and a value can be personal data: it is not chained.
            raise ValueError("smartwire_arrow: column %r (type OID %d): a value of the"
                             " unload file does not convert to %s%s"
                             % (s.name, s.oid, s.type, hint)) from None
    return pa.RecordBatch.from_arrays(arrays, schema=_schema(specs))


def _schema(specs: List[_Spec]) -> pa.Schema:
    return pa.schema([pa.field(s.name, s.type) for s in specs])


class _ReadStopped(Exception):
    """The caller was cancelled: the reader thread stops."""


def _read_file(path: str, specs: List[_Spec], codec: str,
               sink: Callable[[pa.RecordBatch], None],
               stop: Optional[threading.Event] = None) -> int:
    """Parse the unload file batch by batch; give each typed batch to sink.
    Return the number of rows read. When stop is set, the read ends after
    the current batch with _ReadStopped, and that batch does not go to
    sink: the caller was cancelled and closes the sink."""
    width = len(specs) + sum(1 for s in specs if s.text)
    if os.path.getsize(path) == 0:
        return 0
    names = ["f%d" % k for k in range(width)]
    reader = pcsv.open_csv(
        path,
        read_options=pcsv.ReadOptions(column_names=names),
        # quote_char=False: NPS writes a '"' in a value as it is.
        # ignore_empty_lines=False: one NULL in a one-column row is an
        # empty line, and it is a row.
        parse_options=pcsv.ParseOptions(delimiter="|", quote_char=False, escape_char="\\",
                                        newlines_in_values=True, ignore_empty_lines=False),
        convert_options=pcsv.ConvertOptions(column_types={n: pa.binary() for n in names},
                                            null_values=[], strings_can_be_null=False,
                                            quoted_strings_can_be_null=False))
    rows = 0
    for batch in reader:
        if stop is not None and stop.is_set():
            raise _ReadStopped()
        rows += batch.num_rows
        typed = _convert(batch, specs, codec)
        if stop is not None and stop.is_set():
            raise _ReadStopped()
        sink(typed)
    return rows


async def _read_in_thread(path: str, specs: List[_Spec], codec: str,
                          sink: Callable[[pa.RecordBatch], None]) -> int:
    """Run _read_file in a thread. pyarrow parses in C++ but blocks, so a
    thread keeps the event loop free.

    A thread cannot be stopped from outside. When the caller is cancelled
    (Ctrl-C, asyncio.wait_for), the thread must end BEFORE the caller
    removes the temp directory and closes the Parquet writer: else the
    thread reads a removed file and writes to a closed writer. So the
    thread future is shielded, the stop flag ends the read after the
    current batch, and the cancel is raised again after the thread ends."""
    stop = threading.Event()
    fut = asyncio.get_running_loop().run_in_executor(None, _read_file, path, specs, codec,
                                                     sink, stop)
    try:
        return await asyncio.shield(fut)
    except asyncio.CancelledError:
        stop.set()
        while not fut.done():
            try:
                await asyncio.wait({fut})
            except asyncio.CancelledError:
                # A second cancel does not end the wait: the cleanup must
                # come after the thread.
                pass
        if not fut.cancelled() and fut.exception() is not None and not isinstance(
                fut.exception(), _ReadStopped):
            _log.warning("smartwire_arrow: the unload reader ended with %s after the cancel",
                         type(fut.exception()).__name__)
        raise


async def _unload(host: str, database: str, user: str, password: str, sql: str,
                  params: Optional[Sequence], port: int, security_level: int,
                  char_varchar_encoding: str, allow_float_rounding: bool,
                  connect_opts: Dict[str, Any],
                  make_sink: Callable[[pa.Schema], Callable[[Optional[pa.RecordBatch]], None]]) -> int:
    from . import smartwire_async
    body = sql.strip()
    while body.endswith(";"):
        body = body[:-1].rstrip()
    if _has_top_level_order_by(body):
        raise ValueError("smartwire_arrow: an unload does not keep the row order of a top-level"
                         " ORDER BY. Remove it and sort the result with Table.sort_by(), or use"
                         " to_arrow")
    base = connect_opts.get("local_data_dir")
    tmp = tempfile.mkdtemp(prefix="smartwire_arrow_unload_", dir=base)
    opts = dict(connect_opts)
    if not base:
        # The server names the client file. local_data_dir lets the driver
        # write only inside the temp directory.
        opts["local_data_dir"] = tmp
    path = os.path.join(tmp, "unload.dat")
    try:
        conn = await smartwire_async.connect(
            host=host, database=database, user=user, password=password, port=port,
            security_level=security_level, char_varchar_encoding=char_varchar_encoding, **opts)
        try:
            codec = _codec(char_varchar_encoding)
            run = ((lambda q: conn.query_params(q, params)) if params
                   else (lambda q: conn.query(q)))
            # The ")" goes on a new line: a "--" comment at the end of
            # the caller's SQL must not hide it.
            desc = await run("SELECT * FROM (%s\n) SW_UNLOAD_Q LIMIT 0" % body)
            info = getattr(desc, "column_info", None)
            if not info or len(info) != len(desc.columns):
                raise _error("smartwire_arrow: the driver sent no column_info; unload needs"
                             " smartwire_async 0.3.10 or later")
            floats = [c.name for c in info if c.type_oid in _OID_FLOATS]
            if floats and not allow_float_rounding:
                raise ValueError(
                    "smartwire_arrow: column(s) %s are FLOAT. NPS writes FLOAT8 with 15 and"
                    " REAL with 6 significant digits in an external table, so the values"
                    " would change. Pass allow_float_rounding=True to accept that, cast the"
                    " column to NUMERIC in the SQL, or use to_arrow" % ", ".join(floats))
            specs = _specs(info)
            res = await run(_unload_sql(path, tmp, body, specs))
        finally:
            # The statement has ended (with its result or its error), so
            # the close sends no cancel to a running query.
            await conn.close()
        expected = res.update_count
        if expected is None or expected < 0:
            raise _error("smartwire_arrow: the server sent no row count for the unload"
                         " (tag %r)" % res.command_tag)
        sink = make_sink(_schema(specs))
        rows = await _read_in_thread(path, specs, codec, sink)
        if rows != expected:
            raise _error("smartwire_arrow: the server unloaded %d rows, but the file holds %d"
                         % (expected, rows))
        sink(None)
        return rows
    finally:
        try:
            shutil.rmtree(tmp)
        except OSError as e:
            _log.warning("smartwire_arrow: could not remove the unload directory %s: %s",
                         tmp, e)


async def unload_arrow_async(*, host: str, database: str, user: str, password: str,
                             sql: str, params: Optional[Sequence] = None, port: int = 5480,
                             security_level: int = 0, char_varchar_encoding: str = "latin9",
                             allow_float_rounding: bool = False, **connect_opts) -> pa.Table:
    """Await this from an async application. See unload_arrow."""
    batches: List[pa.RecordBatch] = []
    schema: List[pa.Schema] = []

    def make_sink(s):
        schema.append(s)
        return lambda b: b is not None and batches.append(b)

    await _unload(host, database, user, password, sql, params, port, security_level,
                  char_varchar_encoding, allow_float_rounding, connect_opts, make_sink)
    return pa.Table.from_batches(batches, schema=schema[0])


def unload_arrow(*, host: str, database: str, user: str, password: str, sql: str,
                 params: Optional[Sequence] = None, port: int = 5480, security_level: int = 0,
                 char_varchar_encoding: str = "latin9", allow_float_rounding: bool = False,
                 **connect_opts) -> pa.Table:
    """Run sql as an unload through a transient external table and return a
    pyarrow.Table with the column types of to_arrow.

    The appliance writes the rows to a file in a private temp directory;
    pyarrow parses the file in C++; the directory is removed in every case.
    The row count that the server reports must equal the rows read, or
    SmartWireError is raised.

    Limits (measured on NPS 7.2 and 11.2): a top-level ORDER BY raises
    ValueError (sort with Table.sort_by); a FLOAT column raises ValueError
    unless allow_float_rounding=True (15 or 6 significant digits); a BC
    DATE or TIMESTAMP raises ValueError. Use to_arrow for those cases.
    char_varchar_encoding and connect_opts: see fetch_arrow."""
    return asyncio.run(unload_arrow_async(
        host=host, database=database, user=user, password=password, sql=sql, params=params,
        port=port, security_level=security_level, char_varchar_encoding=char_varchar_encoding,
        allow_float_rounding=allow_float_rounding, **connect_opts))


async def unload_parquet_async(path: str, *, host: str, database: str, user: str,
                               password: str, sql: str, params: Optional[Sequence] = None,
                               port: int = 5480, security_level: int = 0,
                               char_varchar_encoding: str = "latin9",
                               allow_float_rounding: bool = False, overwrite: bool = False,
                               parquet_options: Optional[Dict[str, Any]] = None,
                               **connect_opts) -> int:
    """Await this from an async application. See unload_parquet."""
    import pyarrow.parquet as pq
    path = os.path.abspath(path)
    if not overwrite and os.path.lexists(path):
        raise FileExistsError("smartwire_arrow: %s exists; pass overwrite=True to replace it"
                              % path)
    part = _new_part_file(path)
    writer: List[Any] = []

    def make_sink(schema):
        writer.append(pq.ParquetWriter(part, schema, **(parquet_options or {})))

        def sink(batch):
            if batch is None:
                writer[0].close()
            else:
                writer[0].write_batch(batch)
        return sink

    done = False
    try:
        rows = await _unload(host, database, user, password, sql, params, port, security_level,
                             char_varchar_encoding, allow_float_rounding, connect_opts, make_sink)
        if overwrite:
            os.replace(part, path)
        else:
            _publish_no_replace(part, path)
        done = True
        return rows
    finally:
        if not done:
            if writer:
                try:
                    writer[0].close()
                except Exception as e:  # the primary error is raised below
                    _log.warning("smartwire_arrow: closing the partial Parquet file: %s", e)
            try:
                os.unlink(part)
            except FileNotFoundError:
                pass
            except OSError as e:
                # Windows refuses to remove a file that another process
                # (a virus scanner, an indexer) holds open. The error of
                # the unload (or the cancel) is the error that counts.
                _log.warning("smartwire_arrow: could not remove the partial Parquet file %s: %s",
                             part, e)


def _new_part_file(path: str) -> str:
    """Create an empty part file next to path and return its name.

    The file is created with mode 0666 and the umask applies, as for any
    file that the application writes. tempfile.mkstemp would give 0600, and
    the final Parquet file keeps the mode of the part file. O_EXCL and a
    random name keep the create safe in a shared directory."""
    head = os.path.join(os.path.dirname(path), "." + os.path.basename(path) + ".")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0)
    for _ in range(100):
        part = head + secrets.token_hex(6) + ".part"
        try:
            os.close(os.open(part, flags, 0o666))
            return part
        except FileExistsError:
            continue
    raise FileExistsError("smartwire_arrow: could not create a part file next to %s" % path)


def _publish_no_replace(part: str, path: str) -> None:
    """Give the finished part file the name path. A file that appeared at
    path during the unload is never replaced: FileExistsError."""
    try:
        # link() fails when the name exists.
        os.link(part, path)
    except FileExistsError:
        raise
    except (OSError, NotImplementedError, AttributeError) as e:
        # Some file systems have no hard links (exFAT, FAT32, some network
        # shares). Copy into a file that O_EXCL creates: it also refuses a
        # name that exists. Other processes can see the file before the
        # copy ends; a failed copy removes it.
        _log.info("smartwire_arrow: no hard link for %s (%s); the file is copied", path, e)
        try:
            dst = open(path, "xb")
        except FileExistsError:
            raise
        except OSError as e2:
            raise OSError(e2.errno, "smartwire_arrow: could not create %s: %s (the file system"
                          " also refused a hard link: %s)" % (path, e2.strerror, e)) from e2
        try:
            with dst, open(part, "rb") as src:
                shutil.copyfileobj(src, dst, 1 << 20)
        except BaseException:
            try:
                os.unlink(path)
            except OSError as e3:
                _log.warning("smartwire_arrow: could not remove the partial copy %s: %s",
                             path, e3)
            raise
    try:
        os.unlink(part)
    except OSError as e:
        # The file is in place; only the part name stays behind.
        _log.warning("smartwire_arrow: could not remove the part file %s: %s", part, e)


def unload_parquet(path: str, *, host: str, database: str, user: str, password: str,
                   sql: str, params: Optional[Sequence] = None, port: int = 5480,
                   security_level: int = 0, char_varchar_encoding: str = "latin9",
                   allow_float_rounding: bool = False, overwrite: bool = False,
                   parquet_options: Optional[Dict[str, Any]] = None, **connect_opts) -> int:
    """Unload sql through a transient external table into the Parquet file
    path and return the row count.

    The batches go to the Parquet writer one by one, so the memory use does
    not grow with the row count. The file appears only after the server row
    count and the file rows agree; a failure leaves no file. An existing file
    raises FileExistsError unless overwrite=True. The file gets the mode of
    a new file (0666 less the umask). On a file system with no hard links
    the finished file is copied into place. A cancel (Ctrl-C) waits for the
    file reader to stop, then removes the partial file. parquet_options go to
    pyarrow.parquet.ParquetWriter (for example compression="zstd"). The
    limits of unload_arrow apply."""
    return asyncio.run(unload_parquet_async(
        path, host=host, database=database, user=user, password=password, sql=sql,
        params=params, port=port, security_level=security_level,
        char_varchar_encoding=char_varchar_encoding, allow_float_rounding=allow_float_rounding,
        overwrite=overwrite, parquet_options=parquet_options, **connect_opts))
