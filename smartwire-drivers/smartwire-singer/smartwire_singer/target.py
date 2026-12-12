# target-smartwire — Smart Associates Singer target for IBM Netezza (NPS).
#
# A Singer target that reads the Singer message stream (SCHEMA / RECORD /
# STATE JSON lines on stdin) and LOADS it into Netezza — the destination
# half of a code-first ELT pipeline. Pairs with tap-smartwire and any Singer
# tap (tap-salesforce, tap-stripe, tap-postgres, ...) or Meltano.
#
# For each SCHEMA it CREATE TABLE IF NOT EXISTS with columns inferred from
# the JSON-Schema types; RECORDs are buffered, and each batch is loaded with
# ONE transient external table statement (#991): the target writes the batch
# to a file in a private temp directory and NPS reads it through
# REMOTESOURCE 'odbc'. A stream with key_properties loads into a temp stage
# table first and replaces the rows with the same key.
#
# Config (JSON via --config): host, database, user, password. Optional:
# port, security_level, schema (target schema/prefix), batch_size,
# local_data_dir (the temp directory goes below it).
#
#   tap-smartwire --config tap.json | target-smartwire --config target.json
#
# Verified live against NPS 7.2 and NPS 11.2 round-tripping tap-smartwire.

import argparse
import asyncio
import datetime as _dt
import decimal as _decimal
import json
import os
import re
import shutil
import sys
import tempfile
from typing import Any, Dict, List, Optional

try:
    import smartwire_async
except ImportError:  # dev-checkout convenience
    import os
    sys.path.insert(0, os.path.join(
        os.path.dirname(__file__), "..", "..",
        "smartwire-python-async"))
    try:
        import smartwire_async
    except ImportError:
        # #785: name the package and the install command, and drop the
        # chained traceback, which hides the fix. smartwire-async is on PyPI
        # and smartwire-singer declares it, so pip installs it. This
        # error comes only when someone removed it or copied this package
        # without pip.
        raise ImportError(
            "smartwire-singer needs the smartwire_async package, which is not installed. "
            "Install it with: pip install smartwire-async"
        ) from None

try:
    from . import _sigterm
except ImportError:  # run as a script from this directory
    import _sigterm

_DEFAULT_BATCH = 1000



_IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_$]{0,127}$")


def _safe_ident(name):
    """SCHEMA messages arrive from the upstream tap — attacker-influenceable
    data — and their stream/column names were interpolated raw into
    CREATE/INSERT, so a hostile name executed arbitrary SQL with the
    target's credentials (2026-09 security review). Strict allowlist."""
    if not _IDENT_RE.match(name):
        raise ValueError(
            "refusing unsafe identifier %r: stream/column names must match "
            "[A-Za-z_][A-Za-z0-9_$]* (this is a SQL-injection guard)" % (name,))
    return name

# NPS limits one row to 65535 bytes and counts 4 bytes for each NVARCHAR
# character. Every string column was NVARCHAR(4000), so 5 string columns
# could not be created (Issue #444). Without a maxLength in the schema, the
# string columns share this character budget, at most 4000 each.
_ROW_CHAR_BUDGET = 15000
_MAX_NVARCHAR = 4000
_NUM_TYPE = "numeric(38,10)"
_NUM_SCALE = 10


def _types_of(prop: Dict[str, Any]) -> List[str]:
    types = prop.get("type", ["string"])
    if isinstance(types, str):
        types = [types]
    return [t for t in types if t != "null"]


def _declared_numeric(prop: Dict[str, Any]) -> Optional[str]:
    """#577: "numeric(p,s)" from the x-precision and x-scale keys that
    tap-smartwire and source-smartwire write for an NPS NUMERIC(p,s).
    None when the schema has no valid pair: the column is then numeric(38,10)."""
    p, s = prop.get("x-precision"), prop.get("x-scale")
    if (isinstance(p, int) and isinstance(s, int) and not isinstance(p, bool)
            and not isinstance(s, bool) and 1 <= p <= 38 and 0 <= s <= p):
        return "numeric(%d,%d)" % (p, s)
    return None


def _numeric_scale(typ: str) -> Optional[int]:
    """#577: the scale of a "numeric(p,s)" column type, else None."""
    m = re.match(r"^numeric\((\d+),(\d+)\)$", typ)
    return int(m.group(2)) if m else None


def _sql_type(prop: Dict[str, Any], width: int = _MAX_NVARCHAR) -> str:
    """JSON-Schema property -> an NPS column type.

    tap-smartwire sends NUMERIC as ["string","number","null"]. The first
    type won, so NUMERIC became text (Issue #444). A schema that allows a
    number is numeric, whatever the order of the types."""
    types = _types_of(prop)
    fmt = prop.get("format")
    if "integer" in types and "number" not in types and "string" not in types:
        return "bigint"
    if "number" in types or "integer" in types:
        return _declared_numeric(prop) or _NUM_TYPE
    if "boolean" in types and len(types) == 1:
        return "boolean"
    if fmt == "date":
        return "date"
    if fmt == "date-time":
        return "timestamp"
    ml = prop.get("maxLength")
    if isinstance(ml, int) and ml > 0:
        width = min(ml, _MAX_NVARCHAR)
    return "nvarchar(%d)" % width


_TS_RE = re.compile(
    r"^(-?\d{4,}-\d{2}-\d{2})[T ](\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?)"
    r"\s*(Z|[+-]\d{2}(?::?\d{2})?)?$", re.IGNORECASE)


def _nps_date(date: str) -> str:
    """ISO 8601 date, also with an astronomical year ('-0043-03-15', as
    tap-smartwire sends a BC date) -> NPS date text ('0044-03-15 BC')."""
    if date.startswith("-") or date.startswith("0000-"):
        y, rest = date.lstrip("-").split("-", 1)
        year = -int(y) if date.startswith("-") else 0
        return "%04d-%s BC" % (1 - year, rest)
    return date


def _nps_timestamp(v: str) -> str:
    """ISO 8601 date-time -> NPS timestamp text in UTC. NPS rejects the "T"
    and the zone suffix that real taps send (Issue #444)."""
    m = _TS_RE.match(v.strip())
    if not m:
        return v      # let NPS judge other forms; its error names the value
    date, clock, zone = m.groups()
    if zone and zone.upper() != "Z" and not date.startswith("-"):
        frac = ""
        if "." in clock:
            clock, frac = clock.split(".", 1)
        if clock.count(":") == 1:
            clock += ":00"
        z = zone.replace(":", "")
        off = _dt.timedelta(hours=int(z[1:3]), minutes=int(z[3:5] or 0))
        local = _dt.datetime.fromisoformat(f"{date}T{clock}")
        utc = local - off if z[0] == "+" else local + off
        return utc.strftime("%Y-%m-%d %H:%M:%S") + ("." + frac if frac else "")
    nd = _nps_date(date)
    if nd.endswith(" BC"):
        return nd[:-3] + " " + clock + " BC"
    return f"{date} {clock}"


def _bind(col: str, typ: str, v: Any) -> Any:
    """Check and convert one value before the INSERT. A value that the
    column cannot hold raises a clear error. It never loses digits in
    silence and never puts a long value into the error text."""
    if v is None:
        return None
    scale = _numeric_scale(typ)          # #577: the column's own scale
    if scale is not None and not isinstance(v, bool):
        try:
            d = _decimal.Decimal(str(v))
        except _decimal.InvalidOperation:
            raise ValueError(f"column {col}: a value is not a number for {typ}") from None
        ctx = _decimal.Context(prec=100)   # NUMERIC(38,x) needs 38 digits
        if d.is_finite() and d != d.quantize(
                _decimal.Decimal(1).scaleb(-scale), context=ctx):
            # No value in the text: it can be personal data (#991).
            raise ValueError(f"column {col}: a value needs more than "
                             f"{scale} decimal places of {typ}")
        # The value at the scale of the column: its text then fits the
        # tight field width (precision + 3). "1.50000000000000" for a
        # numeric(5,2) becomes "1.50"; the value does not change.
        return d.quantize(_decimal.Decimal(1).scaleb(-scale), context=ctx) if d.is_finite() else d
    # #991: a Python parse error quotes the value ("invalid literal for
    # int() with base 10: 'x'"), so it is replaced with a text with no value.
    try:
        if typ == "timestamp" and isinstance(v, str):
            return _nps_timestamp(v)
        if typ == "date" and isinstance(v, str):
            return _nps_date(v.strip())
    except ValueError:
        raise ValueError(f"column {col}: a value is not a valid {typ}") from None
    if typ.startswith("nvarchar(") and isinstance(v, str):
        width = int(typ[9:-1])
        if len(v) > width:
            raise ValueError(f"column {col}: value of {len(v)} characters is "
                             f"longer than {typ}")
    return v


# #991: the text width of the external-table field of each non-text column
# type. The server casts the text to the column type, as it cast the INSERT
# literal before. The widths are tight: NPS limits the row of the external
# table to 65535 bytes too, and wide fields (120 for each NUMERIC) made a
# stream with long strings and many numbers pass that limit. A value that
# is longer than its field raises before the load, with no value in the
# text. bigint: "-9223372036854775808"; boolean: "false"; date:
# "0044-03-15 BC"; timestamp: "0044-03-15 10:00:00.123456789 BC".
_FIELD_WIDTH = {"bigint": 20, "integer": 11, "smallint": 6, "boolean": 5, "date": 16,
                "timestamp": 32, "float": 32, "double precision": 32, "real": 32}
_NULL_TOKEN = "NULL"


def _field_text(col: str, v: Any) -> str:
    """#991: one value as its field of the load file, in the text that the
    INSERT literal held before. NPS reads '\\' before '|', '\\', LF and CR
    as the character itself, and the NULL token without regard to case, so
    a string equal to it gets a '\\' in front (measured on NPS 7.2 and 11.2)."""
    if v is None:
        return _NULL_TOKEN
    if isinstance(v, bool):
        s = "true" if v else "false"
    elif isinstance(v, int):
        s = int.__repr__(v)
    elif isinstance(v, float):
        if v != v or v in (float("inf"), float("-inf")):
            raise ValueError(f"column {col}: a value is NaN or infinite, not a finite number")
        s = float.__repr__(v)
    elif isinstance(v, (dict, list)):
        s = json.dumps(v, ensure_ascii=False, allow_nan=False)
    elif isinstance(v, _decimal.Decimal):
        if not v.is_finite():
            # NaN and Infinity have no NPS NUMERIC form: fail before the load.
            raise ValueError(f"column {col}: a decimal value is NaN or infinite, not a"
                             " finite number")
        # "f": never the exponent form ("1E+5"), which is longer than the
        # field and which the server may refuse.
        s = format(v, "f")
    elif isinstance(v, (str, _dt.date, _dt.time)):
        s = str(v)
    else:
        raise ValueError(f"column {col}: unsupported value type {type(v).__name__}")
    if "\0" in s:
        # NPS cannot store a NUL character; the INSERT path refused it too.
        raise ValueError(f"column {col}: value contains a NUL character")
    if s.upper() == _NULL_TOKEN:
        return "\\" + s
    return (s.replace("\\", "\\\\").replace("|", "\\|")
            .replace("\n", "\\\n").replace("\r", "\\\r"))


def _field_type(typ: str) -> str:
    """#991: the external-table column type that carries a column's text."""
    if typ.startswith("nvarchar("):
        return typ
    m = re.match(r"^numeric\((\d+),(\d+)\)$", typ)
    if m:
        # The digits, a sign, a decimal point and a leading "0".
        return "varchar(%d)" % (int(m.group(1)) + 3)
    return "varchar(%d)" % _FIELD_WIDTH[typ]


def _sql_text(text: str) -> str:
    return "'" + text.replace("'", "''") + "'"


# Row values can hold personal or secret data, and an error text goes to the
# logs of the pipeline. So no error or log text of a load quotes a value.
# The .nzlog file of NPS gives each reject as
#   1: 2(22) [2, VARCHAR(20)] text field too long for column, "SECRET..."[O]
# (measured on NPS 7.2 and 11.2): the input row, the field, its declaration
# and the reason, then the consumed text. Only the parts before the text
# are used. The .nzbad file holds the rejected rows themselves: it is never
# read.
_NZLOG_REJECT = re.compile(
    r'^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([A-Za-z0-9_(), ]{1,40})\]\s+'
    r'([A-Za-z][A-Za-z0-9 _()/.:-]{0,120}?),\s+"', re.M)
_NZLOG_BAD_COUNT = re.compile(r"number of bad records:\s+(\d+)")


def _reject_report(batch_dir: str) -> str:
    """#991: the counts and the first reject of the .nzlog file, with no
    row content. An unreadable log is said, never hidden."""
    try:
        names = sorted(f for f in os.listdir(batch_dir) if ".nzlog" in f)
    except OSError as e:
        return f"; the reject log cannot be read ({type(e).__name__})"
    for f in names:
        try:
            with open(os.path.join(batch_dir, f), encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError as e:
            return f"; the reject log cannot be read ({type(e).__name__})"
        parts = []
        count = _NZLOG_BAD_COUNT.findall(text)
        if count:
            parts.append(f"NPS rejected {count[-1]} row(s)")
        m = _NZLOG_REJECT.search(text)
        if m:
            parts.append(f"first reject: input row {m.group(1)} of the batch, field"
                         f" {m.group(2)} ({m.group(3)}): {m.group(4)}")
        if parts:
            return "; " + "; ".join(parts)
    return "; NPS wrote no reject details"


def _server_text(e: Exception) -> str:
    """#991: the text of a load error up to its first quote. NPS quotes the
    bad value at the end ('Bad int8 external representation "abc"'). A
    value can hold a quote itself, so all text from the first quote on goes."""
    state = getattr(e, "sqlstate", None)
    text = str(e)
    cut = min((i for i in (text.find('"'), text.find("'")) if i >= 0), default=-1)
    if cut >= 0:
        text = text[:cut].rstrip() + " <value removed>"
    return f"{text} (SQLSTATE {state})" if state else text


class _Stream:
    """Per-stream loading state: column order, types, keys, pending batch."""
    __slots__ = ("table", "cols", "types", "keys", "batch")

    def __init__(self, table: str, props: Dict[str, Any], keys: List[str]):
        self.table = table
        self.cols = list(props.keys())
        plain = [c for c in self.cols
                 if _sql_type(props[c]).startswith("nvarchar")
                 and not isinstance(props[c].get("maxLength"), int)]
        width = max(1, min(_MAX_NVARCHAR, _ROW_CHAR_BUDGET // max(1, len(plain))))
        self.types = {c: _sql_type(props[c], width) for c in self.cols}
        self.keys = keys
        self.batch: List[Dict[str, Any]] = []


def _col(c: str) -> str:
    """NPS folds unquoted names to upper case. Columns were quoted with the
    tap's case ("id"), so a later `select id` failed (Issue #444). Quote the
    upper-case name: it matches an unquoted reference and still allows a
    reserved word as a name."""
    return '"%s"' % c.upper()


class Target:
    """Loads the Singer stream. The whole run is one transaction, committed
    at each STATE and at the end, so a failure leaves no partial batch.

    Load mode per stream: with key_properties, a RECORD replaces the row
    with the same key (DELETE then INSERT). Without key_properties, the
    RECORDs are appended, and a second run of the same input adds the rows
    again (documented in the README)."""

    def __init__(self, conn, schema_prefix: str = "", batch_size: int = _DEFAULT_BATCH,
                 work_dir: Optional[str] = None):
        self._conn = conn
        self._prefix = schema_prefix
        self._batch_size = batch_size
        self._streams: Dict[str, _Stream] = {}
        self._in_tx = False
        # #991: the load files go below work_dir, one directory per batch.
        # The connection must accept files there (local_data_dir).
        self._work = work_dir

    def _qualified(self, name: str) -> str:
        # Netezza folds unquoted identifiers to upper case; keep tables
        # unquoted so the stored name matches what a tap re-reads.
        base = name.replace('"', "")
        return f"{self._prefix}{base}"

    async def _begin(self) -> None:
        if not self._in_tx:
            await self._conn.execute("BEGIN")
            self._in_tx = True

    async def commit(self) -> None:
        await self.flush_all()
        if self._in_tx:
            await self._conn.execute("COMMIT")
            self._in_tx = False

    async def rollback(self) -> None:
        if self._in_tx:
            self._in_tx = False
            await self._conn.execute("ROLLBACK")

    async def handle(self, msg: Dict[str, Any]) -> None:
        kind = msg.get("type")
        if kind == "SCHEMA":
            await self._on_schema(msg)
        elif kind == "RECORD":
            await self._on_record(msg)
        elif kind == "STATE":
            # commit everything so the bookmark we echo is truthful
            await self.commit()
            sys.stdout.write(json.dumps(msg) + "\n")   # targets re-emit STATE
            sys.stdout.flush()
        # ACTIVATE_VERSION and other message types are ignored by design.

    async def _on_schema(self, msg: Dict[str, Any]) -> None:
        await self._begin()
        name = _safe_ident(msg["stream"])
        props = {_safe_ident(c): t for c, t in
                 msg["schema"].get("properties", {}).items()}
        upper = [c.upper() for c in props]
        if len(set(upper)) != len(upper):
            raise ValueError(f"stream {name}: column names differ only in case")
        keys = [_safe_ident(k) for k in msg.get("key_properties", []) or []]
        for k in keys:
            if k.upper() not in upper:
                raise ValueError(f"stream {name}: key property {k} is not a column")
        st = _Stream(self._qualified(name), props, keys)
        if name in self._streams:
            await self._flush(self._streams[name])
        self._streams[name] = st
        res = await self._conn.query_params(
            "SELECT 1 FROM _v_table WHERE tablename = UPPER(?) LIMIT 1", [st.table])
        if res.rows:
            # A resumed pipeline reuses the table. Fail now, not at the
            # first INSERT, when the table lacks a column of the stream.
            collist = ", ".join(_col(c) for c in st.cols)
            await self._conn.query(f"SELECT {collist} FROM {st.table} LIMIT 0")
        else:
            cols_ddl = ", ".join(f"{_col(c)} {st.types[c]}" for c in st.cols)
            await self._conn.execute(f"CREATE TABLE {st.table} ({cols_ddl})")

    async def _on_record(self, msg: Dict[str, Any]) -> None:
        st = self._streams.get(msg.get("stream"))
        if st is None:
            raise ValueError(f"RECORD for stream {msg.get('stream')!r} before "
                             f"its SCHEMA message")
        st.batch.append(msg["record"])
        if len(st.batch) >= self._batch_size:
            await self._flush(st)

    async def _flush(self, st: _Stream) -> None:
        if not st.batch:
            return
        await self._begin()
        recs = st.batch
        if st.keys:
            # The old path ran DELETE and INSERT for each record, so the last
            # record of a key won. One load must do the same: keep the last.
            last: Dict[Any, Dict[str, Any]] = {}
            for rec in recs:
                kv = tuple(_bind(k, st.types[k], rec.get(k)) for k in st.keys)
                if any(v is None for v in kv):
                    raise ValueError(f"stream {st.table}: RECORD has no value "
                                     f"for a key property")
                last.pop(kv, None)
                last[kv] = rec
            recs = list(last.values())
        # bind by column order; missing keys -> NULL. _bind checks each value.
        rows = [[_bind(c, st.types[c], rec.get(c)) for c in st.cols] for rec in recs]
        await self._load(st, rows)
        st.batch = []

    async def _load(self, st: _Stream, rows: List[List[Any]]) -> None:
        """#991: load the rows with ONE external-table statement (two more
        for a keyed stream). The row count that the server reports must
        equal len(rows): a lost row raises, never reads as a good load."""
        if self._work is None:
            raise RuntimeError("target-smartwire: no work directory for the load files")
        batch_dir = tempfile.mkdtemp(prefix="batch_", dir=self._work)
        try:
            path = os.path.join(batch_dir, "rows.dat")
            fields = [(f"X{i + 1}", _field_type(st.types[c])) for i, c in enumerate(st.cols)]
            with open(path, "w", encoding="utf-8", newline="\n") as fh:
                for row in rows:
                    texts = []
                    for (name, ftype), c, v in zip(fields, st.cols, row):
                        t = _field_text(c, v)
                        if ftype.startswith("varchar(") and len(t) > int(ftype[8:-1]):
                            raise ValueError(f"column {c}: value of {len(t)} characters is "
                                             f"too long for {st.types[c]}")
                        texts.append(t)
                    fh.write("|".join(texts) + "\n")
            # CTRLCHARS: without it NPS rejects a string with a control
            # character (codes 1-31 except TAB, LF, CR), which the INSERT
            # path stored (measured on NPS 7.2 and 11.2).
            ext = ("EXTERNAL %s (%s) USING (REMOTESOURCE 'odbc' DELIMITER '|' ESCAPECHAR '\\'"
                   " NULLVALUE '%s' CTRLCHARS 'TRUE' MAXERRORS 1 LOGDIR %s)"
                   % (_sql_text(path), ", ".join(f"{n} {t}" for n, t in fields), _NULL_TOKEN,
                      _sql_text(batch_dir)))
            collist = ", ".join(_col(c) for c in st.cols)
            if not st.keys:
                await self._count(f"INSERT INTO {st.table} ({collist}) SELECT * FROM {ext}",
                                  len(rows), st, batch_dir)
                return
            stage = "SW_SINGER_STAGE"
            await self._conn.execute(
                f"CREATE TEMP TABLE {stage} ("
                + ", ".join(f"{n} {st.types[c]}" for (n, _), c in zip(fields, st.cols)) + ")")
            try:
                await self._count(f"INSERT INTO {stage} SELECT * FROM {ext}", len(rows), st,
                                  batch_dir)
                xs = {c: n for (n, _), c in zip(fields, st.cols)}
                match = " AND ".join(f"{stage}.{xs[k]} = {st.table}.{_col(k)}" for k in st.keys)
                await self._conn.execute(
                    f"DELETE FROM {st.table} WHERE EXISTS (SELECT 1 FROM {stage} WHERE {match})")
                await self._count(f"INSERT INTO {st.table} ({collist}) SELECT "
                                  + ", ".join(n for n, _ in fields) + f" FROM {stage}",
                                  len(rows), st, batch_dir)
            finally:
                # The public flag of the driver: a DROP inside a failed
                # transaction fails too and hides the load error.
                if not self._conn.transaction_failed:
                    await self._conn.execute(f"DROP TABLE {stage}")
        finally:
            shutil.rmtree(batch_dir, ignore_errors=True)

    async def _count(self, sql: str, want: int, st: _Stream, batch_dir: str) -> None:
        try:
            res = await self._conn.query(sql)
        except Exception as e:
            # "from None": the cause holds the server text with the value,
            # and the traceback in the log would show it.
            raise RuntimeError(f"stream {st.table}: the load of {want} rows failed: "
                               f"{_server_text(e)}{_reject_report(batch_dir)}") from None
        got = getattr(res, "update_count", -1)
        if got != want:
            raise RuntimeError(f"stream {st.table}: the load wrote {got} rows, not {want}"
                               f"{_reject_report(batch_dir)}")

    async def flush_all(self) -> None:
        for st in self._streams.values():
            await self._flush(st)


async def _run(cfg: Dict[str, Any], stream) -> None:
    # #991: the load files go to a private temp directory, removed at the
    # end. Without local_data_dir in the config, the driver gets this
    # directory as local_data_dir, so the server can name no other file.
    base = cfg.get("local_data_dir")
    work = tempfile.mkdtemp(prefix="smartwire_singer_", dir=base)
    try:
        await _run_in(cfg, stream, work, base or work)
    finally:
        shutil.rmtree(work, ignore_errors=True)


async def _run_in(cfg: Dict[str, Any], stream, work: str, data_dir: str) -> None:
    conn = await smartwire_async.connect(
        host=cfg["host"], database=cfg["database"], user=cfg["user"],
        # password is optional when "kerberos": true -- see tap.py's _run.
        password=cfg.get("password"), port=cfg.get("port", 5480),
        security_level=cfg.get("security_level", 0),
        kerberos=cfg.get("kerberos", False),
        # GH #55: pass the TLS verification and external-table containment
        # options through; omitting them silently meant "no verification".
        ssl_verify=cfg.get("ssl_verify", "none"),
        ssl_root_cert=cfg.get("ssl_root_cert"),
        local_data_dir=data_dir,
        # #453: smartwire_async gives typed values since 0.3.9. This
        # connector parses the server's text by type OID, and that text
        # keeps BC dates and the exact bookmark text, which typed values
        # cannot hold. So it asks for the text form.
        text_values=True)
    target = Target(conn, cfg.get("schema", ""), cfg.get("batch_size", _DEFAULT_BATCH), work)
    try:
        # #991: a SIGTERM while the target waits for input ends the run at
        # once; no statement is in flight then.
        for line in _sigterm.blocking_lines(stream):
            line = line.strip()
            if not line:
                continue
            # parse_float=Decimal keeps every digit of a JSON number.
            await target.handle(json.loads(line, parse_float=_decimal.Decimal))
        await target.commit()
    except BaseException:
        try:
            await target.rollback()
        except Exception as e:                 # keep the first error
            sys.stderr.write(f"target-smartwire: rollback failed: {e}\n")
        raise
    finally:
        await conn.close()


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(prog="target-smartwire",
                                 description="Singer target for IBM Netezza")
    ap.add_argument("--config", required=True, help="path to config JSON")
    args = ap.parse_args(argv)
    with open(args.config) as fh:
        cfg = json.load(fh)
    try:
        # #991: a SIGTERM cancels the running statement and drains its
        # answer before the rollback and the close (NPS 7.2 restarts, #188).
        _sigterm.run("target-smartwire", lambda: _run(cfg, sys.stdin))
    except _sigterm.Terminated as e:
        sys.stderr.write(f"target-smartwire: {e}; no row of this run was committed after"
                         " the last STATE\n")
        return 143
    return 0


if __name__ == "__main__":
    sys.exit(main())
