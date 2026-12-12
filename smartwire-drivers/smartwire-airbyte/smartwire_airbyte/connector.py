# smartwire-airbyte — Smart Associates Airbyte source + destination for IBM
# Netezza (NPS).
#
# Airbyte is the open-source standard for data integration. This module
# implements the Airbyte protocol (https://docs.airbyte.com/understanding-
# airbyte/airbyte-protocol) directly — spec / check / discover / read for the
# SOURCE, and write for the DESTINATION — as stdio JSON, on our smartwire_async
# driver (no ODBC). Package it in the tiny Airbyte Dockerfile and it drops
# into any Airbyte / Airbyte-Cloud deployment; run it bare for testing.
#
# One executable, mode chosen by argv[1]:
#   python -m smartwire_airbyte spec
#   python -m smartwire_airbyte check     --config cfg.json
#   python -m smartwire_airbyte discover  --config cfg.json
#   python -m smartwire_airbyte read      --config cfg.json --catalog cat.json
#   python -m smartwire_airbyte write     --config cfg.json --catalog cat.json  (destination; RECORDs on stdin)
#
# Verified live against NPS 7.2 and NPS 11.2: spec/check/discover/read and a
# read->write round-trip all exercised on the appliance.

import argparse
import base64 as _base64
import asyncio
import decimal as _decimal
import json
import math
import os
import re as _re
import shutil
import sys
import tempfile
import time
from typing import Any, Dict, List, Optional

try:
    import smartwire_async
except ImportError:  # dev-checkout convenience
    import os
    sys.path.insert(0, os.path.join(
        os.path.dirname(__file__), "..", "..",
        "smartwire-python-async"))
    import smartwire_async

try:
    from . import _sigterm
except ImportError:  # run as a script from this directory
    import _sigterm

_PROG = "smartwire-airbyte"

# PG-style OID → JSON-Schema (Airbyte uses JSON-Schema for stream types).
# #809: BYTEINT is OID 2500 (measured on NPS 7.2 and 11.2). It was typed string.
_INT = {2500, 21, 23, 20}
_FLOAT = {700, 701}
_NUMERIC = {1700}
_NUM = _FLOAT | _NUMERIC
_BOOL = {16}
_DATE = {1082}
# NPS reports TIMESTAMP with OID 1184, not 1114 (Issue #445). Accept both.
_TS = {1114, 1184}
# #809: VARBINARY and BINARY 2568, hex literal 2569, ST_GEOMETRY 2552. The
# connector emits the bytes as base64 text. Airbyte has no binary type; its
# convention is a string with contentEncoding base64.
_BINARY = {2568, 2569, 2552}



_IDENT_RE = _re.compile(r"^[A-Za-z_][A-Za-z0-9_$]{0,127}$")


def _safe_ident(name):
    """Validate an identifier that arrives from OUTSIDE this process.

    Stream and column names come from the upstream catalog/tap — attacker-
    influenceable data — and were interpolated raw into DROP/CREATE/INSERT,
    so a hostile stream name executed arbitrary SQL with the destination's
    credentials (2026-09 security review). Quoting alone is not enough when
    embedded quotes are not doubled; a strict allowlist is simpler and
    matches what NPS identifiers can be anyway.
    """
    if not _IDENT_RE.match(name):
        raise ValueError(
            "refusing unsafe identifier %r: stream/column names must match "
            "[A-Za-z_][A-Za-z0-9_$]* (this is a SQL-injection guard)" % (name,))
    return name

def _json_schema(oid: int) -> Dict[str, Any]:
    if oid in _INT:
        return {"type": ["null", "integer"]}
    if oid in _NUM:
        return {"type": ["null", "number"]}
    if oid in _BOOL:
        return {"type": ["null", "boolean"]}
    if oid in _DATE:
        return {"type": ["null", "string"], "format": "date"}
    if oid in _TS:
        return {"type": ["null", "string"], "format": "date-time"}
    if oid in _BINARY:
        return {"type": ["null", "string"], "contentEncoding": "base64"}
    return {"type": ["null", "string"]}


def _sized(schema: Dict[str, Any], col: Any) -> Dict[str, Any]:
    """#577: add the declared size of the column, when the driver sent it.
    NUMERIC(p,s) gets x-precision and x-scale (JSON Schema validators
    ignore unknown keys; the smartwire targets create NUMERIC(p,s) from
    them). A character column gets maxLength."""
    p, s, n = (getattr(col, "precision", None), getattr(col, "scale", None),
               getattr(col, "length", None))
    if p is not None and s is not None:
        schema["x-precision"], schema["x-scale"] = p, s
    elif (n is not None and "string" in schema.get("type", [])
            and "format" not in schema and "contentEncoding" not in schema):
        # A binary column has no maxLength: n counts bytes, not base64 text.
        schema["maxLength"] = n
    return schema


def _schema_props(res) -> Dict[str, Any]:
    """#577: one JSON Schema property per result column, with sizes."""
    info = getattr(res, "column_info", None) or [None] * len(res.columns)
    return {col: _sized(_json_schema(oid), ci) for (col, oid), ci in zip(res.columns, info)}


class _ExactNumber(str):
    """The NPS text of a NUMERIC value. _emit writes it as a bare JSON
    number with all its digits. A float keeps only 17 digits, so
    NUMERIC(38,x) values lost digits in silence (Issue #445)."""


def _dumps(msg: Dict[str, Any]) -> str:
    raw: List[str] = []

    def fix(o):
        if isinstance(o, _ExactNumber):
            raw.append(str(o))
            return "\x00N%d\x00" % (len(raw) - 1)
        if isinstance(o, dict):
            return {k: fix(v) for k, v in o.items()}
        if isinstance(o, list):
            return [fix(v) for v in o]
        return o
    # allow_nan=False: bare NaN is not JSON. _coerce maps NaN to null
    # first, so a stray NaN here is a bug and must fail loudly.
    text = json.dumps(fix(msg), allow_nan=False)
    for i, num in enumerate(raw):
        text = text.replace('"\\u0000N%d\\u0000"' % i, num, 1)
    return text


def _emit(msg: Dict[str, Any]) -> None:
    """Write one AirbyteMessage as a JSON line to stdout."""
    sys.stdout.write(_dumps(msg) + "\n")
    sys.stdout.flush()


def _trace_error(message: str) -> None:
    """Airbyte protocol TRACE error: the platform shows it as the failure."""
    _emit({"type": "TRACE", "trace": {
        "type": "ERROR", "emitted_at": float(_now_ms()),
        "error": {"message": message, "failure_type": "config_error"}}})


def _log(level: str, message: str) -> None:
    _emit({"type": "LOG", "log": {"level": level, "message": message}})


# ---- connector specification (the config form Airbyte renders) --------------

_SPEC = {
    "documentationUrl": "https://smart-associates.biz",
    "connectionSpecification": {
        "$schema": "http://json-schema.org/draft-07/schema#",
        "title": "IBM Netezza",
        "type": "object",
        # password is NOT unconditionally required -- see the if/then/else
        # below. A Kerberos deployment (kerberos: true) authenticates from
        # the caller's ticket cache and supplies no password at all; the
        # UI must be able to express that connection without forcing an
        # empty/dummy password into the form.
        "required": ["host", "database", "user"],
        "properties": {
            "host": {"type": "string", "title": "Host", "order": 0},
            "port": {"type": "integer", "title": "Port", "default": 5480, "order": 1},
            "database": {"type": "string", "title": "Database", "order": 2},
            "user": {"type": "string", "title": "Username", "order": 3},
            "password": {"type": "string", "title": "Password", "airbyte_secret": True, "order": 4},
            "kerberos": {"type": "boolean", "title": "Use Kerberos authentication "
                         "(caller's ticket cache; password not required)",
                         "default": False, "order": 5},
            "security_level": {"type": "integer", "title": "Security level (0 plain, 2/3 TLS)",
                               "default": 0, "order": 6},
            # SOURCE-only: streams to extract. Each {name, sql|table} and an
            # optional cursor_field (#992): the default cursor of the stream.
            "streams": {"type": "array", "title": "Streams (source)",
                        "items": {"type": "object"}, "order": 7},
            # GH #55: certificate verification and file containment.
            "ssl_verify": {"type": "string", "title": "TLS certificate verification",
                           "enum": ["none", "ca", "full"], "default": "none", "order": 8},
            "ssl_root_cert": {"type": "string", "title": "TLS root certificate (PEM path)",
                              "order": 9},
            "local_data_dir": {"type": "string", "title": "Confine external-table files "
                               "to this directory", "order": 10},
            # #960: a site that stores LATIN1 or UTF-8 bytes in CHAR and
            # VARCHAR needs this field, or the source reads wrong text. The
            # enum gives the UI the three values; a config file may also use
            # the other spellings that smartwire_async accepts.
            "char_varchar_encoding": {
                "type": "string", "title": "CHAR/VARCHAR encoding",
                "description": "The encoding of the stored bytes of CHAR and "
                               "VARCHAR columns. NCHAR and NVARCHAR are always UTF-8.",
                "enum": ["latin9", "latin1", "utf8"], "default": "latin9",
                "order": 11},
            # #992: DESTINATION-only: records for each external-table load.
            "batch_size": {"type": "integer", "title": "Records for each load (destination)",
                           "minimum": 1, "default": 1000, "order": 12},
        },
        # draft-07 conditional: password is required UNLESS kerberos=true.
        # "required": ["kerberos"] in the if-schema is load-bearing --
        # "properties" alone only constrains a key that IS present, so
        # without it this "if" would match vacuously (and thus skip the
        # password requirement) for configs that omit "kerberos" entirely.
        "if": {"properties": {"kerberos": {"const": True}}, "required": ["kerberos"]},
        "then": {},
        "else": {"required": ["password"]},
    },
    # This one artifact serves as both source and destination; Airbyte reads
    # supportsIncremental/supported_destination_sync_modes as needed.
    # #992: incremental reads with a cursor_field and per-stream STATE.
    "supportsIncremental": True,
    "supported_destination_sync_modes": ["overwrite", "append"],
}


# ---- shared connection helper ----------------------------------------------

async def _connect(cfg: Dict[str, Any]):
    return await smartwire_async.connect(
        host=cfg["host"], database=cfg["database"], user=cfg["user"],
        # password is optional when "kerberos": true -- the caller's
        # ticket cache (kinit) authenticates instead. The connector spec's
        # if/then/else makes "password" conditionally required in the
        # Airbyte UI/schema validator too (not required when kerberos is
        # set), so this matches what the UI will actually accept.
        password=cfg.get("password"), port=cfg.get("port", 5480),
        security_level=cfg.get("security_level", 0),
        kerberos=cfg.get("kerberos", False),
        # GH #55: pass the TLS verification and external-table containment
        # options through; omitting them silently meant "no verification".
        ssl_verify=cfg.get("ssl_verify", "none"),
        ssl_root_cert=cfg.get("ssl_root_cert"),
        local_data_dir=cfg.get("local_data_dir"),
        # #960: the driver refuses an unknown value (or null) before any
        # network I/O, so a typo never falls back to LATIN9 in silence.
        char_varchar_encoding=cfg.get("char_varchar_encoding", "latin9"),
        # #453: smartwire_async gives typed values since 0.3.9. This
        # connector parses the server's text by type OID, and that text
        # keeps BC dates and the exact bookmark text, which typed values
        # cannot hold. So it asks for the text form.
        text_values=True)


def _streams(cfg: Dict[str, Any]) -> List[Dict[str, Any]]:
    out = []
    for s in cfg.get("streams", []):
        name = s.get("name") or s.get("stream") or s.get("table")
        sql = s.get("sql") or f'SELECT * FROM {s["table"]}'
        cursor = s.get("cursor_field")
        if isinstance(cursor, str):
            cursor = [cursor]
        out.append({"name": name, "sql": sql, "cursor_field": cursor})
    return out


# ---- SOURCE: spec / check / discover / read --------------------------------

def cmd_spec() -> int:
    _emit({"type": "SPEC", "spec": _SPEC})
    return 0


def _probe_sql(sql: str) -> str:
    """Wrap the stream SQL so that it returns at most one row. Appending
    ' LIMIT 1' broke a stream that has its own LIMIT or a trailing ';'."""
    body = sql.strip().rstrip(";").strip()
    return _wrap(body, "_sw_probe") + " LIMIT 1"


def _wrap(body: str, alias: str) -> str:
    """The stream SQL as a subquery. The ")" goes on a new line: a "--"
    comment at the end of the stream SQL must not hide it."""
    return f"SELECT * FROM ({body}\n) {alias}"


def cmd_check(cfg: Dict[str, Any]) -> int:
    async def go():
        c = await _connect(cfg)
        try:
            await c.query("SELECT 1")
            # A check that passes while a stream names a missing table only
            # moves the failure to discover or read. Probe every stream.
            for s in _streams(cfg):
                try:
                    await c.query(_probe_sql(s["sql"]))
                except Exception as e:
                    raise RuntimeError(f"stream {s['name']}: {e}") from e
        finally:
            await c.close()
    try:
        # #992: a SIGTERM cancels the running statement and drains its
        # answer before the socket closes (NPS 7.2 restarts, #188).
        _sigterm.run(_PROG, go)
        status = {"status": "SUCCEEDED"}
    except Exception as e:                       # report, don't crash
        status = {"status": "FAILED", "message": str(e)}
    _emit({"type": "CONNECTION_STATUS", "connectionStatus": status})
    return 0


def cmd_discover(cfg: Dict[str, Any]) -> int:
    async def go():
        c = await _connect(cfg)
        streams = []
        try:
            for s in _streams(cfg):
                res = await c.query(_probe_sql(s["sql"]))
                props = _schema_props(res)
                entry = {
                    "name": s["name"],
                    "json_schema": {"type": "object", "properties": props},
                    # #992: incremental with a cursor that the user picks.
                    "supported_sync_modes": ["full_refresh", "incremental"],
                    "source_defined_cursor": False,
                }
                if s.get("cursor_field"):
                    entry["default_cursor_field"] = s["cursor_field"]
                streams.append(entry)
        finally:
            await c.close()
        return streams
    try:
        streams = _sigterm.run(_PROG, go)
    except Exception as e:
        _trace_error(f"discover failed: {e}")
        return 1
    _emit({"type": "CATALOG", "catalog": {"streams": streams}})
    return 0


def _now_ms() -> int:
    return int(time.time() * 1000)


def _iso_date(text: str) -> str:
    """NPS date text -> ISO 8601. A BC date gets the astronomical year, as
    tap-smartwire does (#444): '0044-03-15 BC' and the table-scan form
    '-043-03-15' both give '-0043-03-15'; 1 BC is year '0000'. The old
    text '0044-03-15 BC' is not a valid value of format "date" (#680)."""
    text = text.strip()
    bc = text.endswith(" BC")
    if bc:
        text = text[:-3].strip()
    neg = text.startswith("-")
    y, rest = text.lstrip("-").split("-", 1)
    year = int(y)
    if bc:
        year = 1 - year
    elif neg:
        year = -year
    if year >= 0:
        return "%04d-%s" % (year, rest)
    return "-%04d-%s" % (-year, rest)


def _to_nps_date(v: str) -> str:
    """Inverse of _iso_date: ISO 8601 with an astronomical year -> NPS text,
    so a sync from this source loads back as the same BC date (#680)."""
    if v.startswith("-") or v.startswith("0000-"):
        y, rest = v.lstrip("-").split("-", 1)
        year = -int(y) if v.startswith("-") else 0
        return "%04d-%s BC" % (1 - year, rest)
    return v


def _coerce(oid: int, v: Optional[str]) -> Any:
    if v is None:
        return None
    if oid in _INT:
        return int(v)
    if oid in _NUMERIC:
        # format(Decimal, "f") gives valid JSON number text ("0.5", not
        # ".5") with every digit kept.
        return _ExactNumber(format(_decimal.Decimal(v.strip()), "f"))
    if oid in _FLOAT:
        f = float(v)
        # NaN and Infinity have no JSON form; emit null (documented).
        return None if math.isnan(f) or math.isinf(f) else f
    if oid in _BOOL:
        return v.strip() in ("t", "true", "1", "T", "TRUE")
    if oid in _DATE:
        return _iso_date(v)
    if oid in _TS:
        # format date-time promises ISO 8601 / RFC 3339 text, which needs
        # a "T" between the date and the time. NPS sends a space.
        return v.replace(" ", "T", 1)
    if oid in _BINARY:
        # #809: the driver gives bytes (table path) or the text X'00FF' (no
        # FROM). json.dumps cannot write bytes: the sync stopped.
        if isinstance(v, (bytes, bytearray)):
            raw = bytes(v)
        elif len(v) >= 3 and v[:2] in ("X'", "x'") and v[-1] == "'":
            raw = bytes.fromhex(v[2:-1])
        else:
            # No value in the text: it can be personal data (#992).
            raise ValueError("VARBINARY text does not have the form X'..'")
        return _base64.b64encode(raw).decode("ascii")
    return v


def _stream_state(state: Any, name: str) -> Dict[str, Any]:
    """#992: the stream_state of one stream from the --state input. Airbyte
    sends a list of per-stream state messages ({"type": "STREAM", "stream":
    {"stream_descriptor": {"name"}, "stream_state"}}), alone or inside an
    AirbyteMessage. The legacy form is {"data": {name: {...}}}."""
    if isinstance(state, list):
        for m in state:
            st = m.get("state", m) if isinstance(m, dict) else {}
            if st.get("type") == "STREAM":
                s = st.get("stream") or {}
                if (s.get("stream_descriptor") or {}).get("name") == name:
                    return s.get("stream_state") or {}
        return {}
    if isinstance(state, dict):
        data = state.get("data", state)
        if isinstance(data, dict) and isinstance(data.get(name), dict):
            return data[name]
    return {}


def _state_message(name: str, stream_state: Dict[str, Any]) -> Dict[str, Any]:
    return {"type": "STATE", "state": {"type": "STREAM", "stream": {
        "stream_descriptor": {"name": name}, "stream_state": stream_state}}}


async def _cursor_column(c, body: str, name: str, cursor: Any) -> str:
    """#992: the result column of the cursor_field, with the case that the
    server gives. A cursor that is not ONE top-level column raises. A FLOAT
    or DOUBLE cursor raises: NPS writes a float as text with 15 or 6
    significant digits, so the saved cursor is rounded, and a ">=" with a
    rounded value up can skip the rows between the two values."""
    if (not isinstance(cursor, list) or len(cursor) != 1
            or not isinstance(cursor[0], str)):
        raise ValueError(f"stream {name}: incremental sync needs a cursor_field of one"
                         f" top-level column (got {cursor!r})")
    probe = await c.query(_wrap(body, "_sw_probe") + " LIMIT 0")
    hits = [(col, oid) for col, oid in probe.columns if col.upper() == cursor[0].upper()]
    if len(hits) != 1:
        raise ValueError(f"stream {name}: cursor_field {cursor[0]!r} is not one column"
                         f" of the stream")
    if hits[0][1] in _FLOAT:
        raise ValueError(f"stream {name}: cursor_field {cursor[0]!r} is a FLOAT or DOUBLE"
                         " column. Its text is rounded, so an incremental sync can skip"
                         " rows. Use an integer, NUMERIC, DATE or TIMESTAMP cursor, or cast"
                         " the column to NUMERIC in the stream SQL")
    # The name goes into the SQL text: validate it, then quote it.
    return _safe_ident(hits[0][0])


def _record_data(name: str, cols: List[str], oids: List[int], row) -> Dict[str, Any]:
    """The data of one RECORD. A value that does not convert raises with
    the stream, the column and the type, never the value: a value can be
    personal data, and the TRACE message goes to the platform logs."""
    data = {}
    for i, col in enumerate(cols):
        try:
            data[col] = _coerce(oids[i], row[i])
        except (ValueError, ArithmeticError, TypeError) as e:
            raise ValueError(f"stream {name}: column {col} (type OID {oids[i]}): a value does"
                             f" not convert ({type(e).__name__})") from None
    return data


def cmd_read(cfg: Dict[str, Any], catalog: Dict[str, Any], emitted_at: int,
             state: Any = None) -> int:
    # which streams did the user select in the configured catalog?
    selected = {s["stream"]["name"]: s for s in catalog.get("streams", [])}
    by_name = {s["name"]: s for s in _streams(cfg)}

    async def go():
        c = await _connect(cfg)
        try:
            missing = [n for n in selected if n not in by_name]
            if missing:
                # A wrong stream name must fail the sync, not look like a
                # good sync with zero records (Issue #445).
                raise ValueError("streams not in source config: "
                                 + ", ".join(sorted(missing)))
            for name in selected:
                spec, entry = by_name[name], selected[name]
                sql, cursor_col, cursor = spec["sql"], None, None
                params: Optional[List[Any]] = None
                old: Dict[str, Any] = {}
                if entry.get("sync_mode") == "incremental":
                    # #992: rows from the saved cursor on, in cursor order,
                    # so the last row gives the next cursor. ">=" as the
                    # Singer tap (#811): a row added later with the cursor
                    # value of the last run is not lost. Those rows come
                    # again; a destination that dedupes on the primary key
                    # drops the repeats. NPS sorts NULL first, and a row
                    # with a NULL cursor matches no ">=": only a run with
                    # no saved cursor reads it.
                    body = sql.strip().rstrip(";").strip()
                    cursor_col = await _cursor_column(
                        c, body, name, entry.get("cursor_field") or spec["cursor_field"])
                    sql = _wrap(body, "_sw_inc")
                    old = _stream_state(state, name)
                    saved = old.get("cursor_field")
                    if (isinstance(saved, list) and [str(x).upper() for x in saved]
                            == [cursor_col.upper()] and old.get("cursor") is not None):
                        cursor = old["cursor"]
                        # A bound value: smartwire_async 0.3.27 (#978)
                        # stream() binds it as query_params does.
                        sql += f' WHERE "{cursor_col}" >= ?'
                        params = [cursor]
                    sql += f' ORDER BY "{cursor_col}"'
                # #992: the rows come as the connector reads them; each
                # RECORD goes out before the next row is read. An early end
                # (an error) drains the rest with no cancel (#816 rule).
                count = 0
                async with c.stream(sql, params) as rows:
                    head = None
                    async for row in rows:
                        if head is None:
                            head = ([col for col, _ in rows.columns],
                                    [oid for _, oid in rows.columns])
                            kidx = ([x.upper() for x in head[0]].index(cursor_col.upper())
                                    if cursor_col else None)
                        cols, oids = head
                        data = _record_data(name, cols, oids, row)
                        _emit({"type": "RECORD",
                               "record": {"stream": name, "data": data,
                                          "emitted_at": emitted_at}})
                        count += 1
                        if kidx is not None and row[kidx] is not None:
                            # NPS text of the cursor, which NPS reads back.
                            cursor = row[kidx]
                if cursor_col:
                    st: Dict[str, Any] = {"cursor_field": [cursor_col]}
                    if cursor is not None:
                        st["cursor"] = cursor
                else:
                    st = {"rows": count}
                _emit(_state_message(name, st))
        finally:
            await c.close()
    try:
        _sigterm.run(_PROG, go)
    except Exception as e:
        _trace_error(f"read failed: {e}")
        return 1
    return 0


# ---- DESTINATION: write -----------------------------------------------------

# NPS limits one row to 65535 bytes and counts 4 bytes for each NVARCHAR
# character. Every string column was NVARCHAR(4000), so 5 string columns
# could not be created (Issue #445). Without a maxLength in the schema, the
# string columns share this character budget, at most 4000 each.
_ROW_CHAR_BUDGET = 15000
_MAX_NVARCHAR = 4000
_NUM_TYPE = "numeric(38,10)"
_NUM_SCALE = 10


def _base_type(prop: Dict[str, Any]) -> str:
    types = prop.get("type", ["string"])
    if isinstance(types, str):
        types = [types]
    non_null = [t for t in types if t != "null"]
    return non_null[0] if non_null else "string"


def _string_width(prop: Dict[str, Any], default: int) -> int:
    ml = prop.get("maxLength")
    if isinstance(ml, int) and ml > 0:
        return min(ml, _MAX_NVARCHAR)
    return default


def _column_types(props: Dict[str, Dict[str, Any]]) -> Dict[str, str]:
    """SQL type for each column of one stream."""
    plain = [c for c, p in props.items()
             if _base_type(p) == "string" and p.get("format") not in ("date", "date-time")]
    default = max(1, min(_MAX_NVARCHAR, _ROW_CHAR_BUDGET // max(1, len(plain))))
    return {c: _sql_type(p, default) for c, p in props.items()}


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
    m = _re.match(r"^numeric\((\d+),(\d+)\)$", typ)
    return int(m.group(2)) if m else None


def _sql_type(prop: Dict[str, Any], width: int = _MAX_NVARCHAR) -> str:
    t = _base_type(prop)
    fmt = prop.get("format")
    if t == "integer":
        return "bigint"
    if t == "number":
        return _declared_numeric(prop) or _NUM_TYPE
    if t == "boolean":
        return "boolean"
    if fmt == "date":
        return "date"
    if fmt == "date-time":
        return "timestamp"
    return "nvarchar(%d)" % _string_width(prop, width)


_TS_RE = _re.compile(
    r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?)"
    r"\s*(Z|[+-]\d{2}(?::?\d{2})?)?$", _re.IGNORECASE)


def _to_nps_timestamp(v: str) -> str:
    """ISO 8601 date-time -> NPS timestamp text in UTC. NPS rejects the "T"
    and the zone suffix that real sources send (Issue #445)."""
    import datetime as _dt
    m = _TS_RE.match(v.strip())
    if not m:
        return v      # let NPS judge other forms; its error names the value
    date, clock, zone = m.groups()
    if not zone or zone.upper() == "Z":
        return f"{date} {clock}"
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


def _bind_value(col: str, typ: str, v: Any) -> Any:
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
            # No value in the text: it can be personal data (#992).
            raise ValueError(f"column {col}: a value needs more than "
                             f"{scale} decimal places of {typ}")
        # The value at the scale of the column: its text then fits the
        # tight field width (precision + 3). "1.50000000000000" for a
        # numeric(5,2) becomes "1.50"; the value does not change.
        return d.quantize(_decimal.Decimal(1).scaleb(-scale), context=ctx) if d.is_finite() else d
    # #992: a Python parse error quotes the value ("invalid literal for
    # int() with base 10: 'x'"), so it is replaced with a text with no value.
    try:
        if typ == "timestamp" and isinstance(v, str):
            return _to_nps_timestamp(v)
        if typ == "date" and isinstance(v, str):
            return _to_nps_date(v)
    except ValueError:
        raise ValueError(f"column {col}: a value is not a valid {typ}") from None
    if typ.startswith("nvarchar(") and isinstance(v, str):
        width = int(typ[9:-1])
        if len(v) > width:
            raise ValueError(f"column {col}: value of {len(v)} characters is "
                             f"longer than {typ}")
    return v


# #992: the text width of the external-table field of each non-text column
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
_DEFAULT_BATCH = 1000


def _field_text(col: str, v: Any) -> str:
    """#992: one value as its field of the load file, in the text that the
    INSERT literal held before. NPS reads a '\\' before '|', '\\', LF and CR
    as the character itself, and the NULL token with no regard to case, so
    a string equal to it gets a '\\' in front (measured on NPS 7.2 and 11.2)."""
    import datetime as _dt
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
    elif isinstance(v, _decimal.Decimal):
        if not v.is_finite():
            raise ValueError(f"column {col}: a decimal value is NaN or infinite, not a"
                             " finite number")
        # "f": never the exponent form ("1E+5"), which is longer than the
        # field and which the server may refuse.
        s = format(v, "f")
    elif isinstance(v, (dict, list)):
        s = json.dumps(v, ensure_ascii=False, allow_nan=False)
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
    """#992: the external-table column type that carries a column's text."""
    if typ.startswith("nvarchar("):
        return typ
    m = _re.match(r"^numeric\((\d+),(\d+)\)$", typ)
    if m:
        # The digits, a sign, a decimal point and a leading "0".
        return "varchar(%d)" % (int(m.group(1)) + 3)
    return "varchar(%d)" % _FIELD_WIDTH[typ]


def _sql_text(text: str) -> str:
    return "'" + text.replace("'", "''") + "'"


# Row values can hold personal or secret data, and an error text goes to the
# logs of the platform. So no error or log text of a load quotes a value.
# The .nzlog file of NPS gives each reject as
#   1: 2(22) [2, VARCHAR(20)] text field too long for column, "SECRET..."[O]
# (measured on NPS 11.2): the input row, the field, its declaration and the
# reason, then the consumed text. Only the parts before the text are used.
# The .nzbad file holds the rejected rows themselves: it is never read.
_NZLOG_REJECT = _re.compile(
    r'^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([A-Za-z0-9_(), ]{1,40})\]\s+'
    r'([A-Za-z][A-Za-z0-9 _()/.:-]{0,120}?),\s+"', _re.M)
_NZLOG_BAD_COUNT = _re.compile(r"number of bad records:\s+(\d+)")


def _reject_report(batch_dir: str) -> str:
    """#992: the counts and the first reject of the .nzlog file, with no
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
    """#992: the text of a load error up to its first quote. NPS quotes the
    bad value at the end ('Bad int8 external representation "abc"'). A
    value can hold a quote itself, so all text from the first quote on goes."""
    state = getattr(e, "sqlstate", None)
    text = str(e)
    cut = min((i for i in (text.find('"'), text.find("'")) if i >= 0), default=-1)
    if cut >= 0:
        text = text[:cut].rstrip() + " <value removed>"
    return f"{text} (SQLSTATE {state})" if state else text


async def _load_rows(c, work: str, name: str, cols: List[str], types: Dict[str, str],
                     rows: List[List[Any]]) -> None:
    """#992: load the rows with ONE transient external table statement. The
    row count that the server reports must equal len(rows): a lost row
    raises, never reads as a good load."""
    batch_dir = tempfile.mkdtemp(prefix="batch_", dir=work)
    try:
        path = os.path.join(batch_dir, "rows.dat")
        fields = [(f"X{i + 1}", _field_type(types[col])) for i, col in enumerate(cols)]
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            for row in rows:
                texts = []
                for (_, ftype), col, v in zip(fields, cols, row):
                    t = _field_text(col, v)
                    if ftype.startswith("varchar(") and len(t) > int(ftype[8:-1]):
                        raise ValueError(f"column {col}: value of {len(t)} characters is "
                                         f"too long for {types[col]}")
                    texts.append(t)
                fh.write("|".join(texts) + "\n")
        collist = ", ".join(f'"{col}"' for col in cols)
        sql = (f"INSERT INTO {name} ({collist}) SELECT * FROM EXTERNAL {_sql_text(path)} ("
               + ", ".join(f"{n} {t}" for n, t in fields)
               + ") USING (REMOTESOURCE 'odbc' DELIMITER '|' ESCAPECHAR '\\'"
               # CTRLCHARS: without it NPS rejects a string with a control
               # character (codes 1-31 except TAB, LF, CR), which the INSERT
               # path stored (measured on NPS 7.2 and 11.2).
               f" NULLVALUE '{_NULL_TOKEN}' CTRLCHARS 'TRUE' MAXERRORS 1"
               f" LOGDIR {_sql_text(batch_dir)})")
        try:
            res = await c.query(sql)
        except Exception as e:
            # "from None": the cause holds the server text with the value,
            # and a traceback in a log would show it.
            raise RuntimeError(f"stream {name}: the load of {len(rows)} rows failed: "
                               f"{_server_text(e)}{_reject_report(batch_dir)}") from None
        got = getattr(res, "update_count", -1)
        if got != len(rows):
            raise RuntimeError(f"stream {name}: the load wrote {got} rows, not {len(rows)}"
                               f"{_reject_report(batch_dir)}")
    finally:
        shutil.rmtree(batch_dir, ignore_errors=True)


def cmd_write(cfg: Dict[str, Any], catalog: Dict[str, Any], stream_in) -> int:
    """Load RECORDs into tables, one transaction for the whole run.

    destination_sync_mode "overwrite" replaces the table; "append" adds rows
    to it. Only these two modes exist; other modes fail before any change.
    A failure rolls back everything, so an overwrite never leaves the
    table dropped and an append never leaves part of the rows.

    #992: the records of a stream go to the table in loads of batch_size
    records, each ONE transient external table statement. The load files
    go to a private temp directory, removed at the end. Without
    local_data_dir in the config, the driver gets that directory as
    local_data_dir, so the server can name no other client file."""
    batch_size = cfg.get("batch_size", _DEFAULT_BATCH)

    async def go(work: str, data_dir: str):
        if not isinstance(batch_size, int) or isinstance(batch_size, bool) or batch_size < 1:
            raise ValueError(f"batch_size must be an integer of 1 or more (got {batch_size!r})")
        c = await _connect({**cfg, "local_data_dir": data_dir})
        streams: Dict[str, Any] = {}
        pending: Dict[str, List[List[Any]]] = {}
        states: List[Dict[str, Any]] = []
        try:
            await c.execute("BEGIN")
            for s in catalog.get("streams", []):
                name = _safe_ident(s["stream"]["name"])
                props = s["stream"]["json_schema"].get("properties", {})
                cols = [_safe_ident(col) for col in props.keys()]
                types = _column_types(props)
                mode = s.get("destination_sync_mode", "append")
                if mode not in ("overwrite", "append"):
                    raise ValueError(f"stream {name}: destination_sync_mode "
                                     f"{mode!r} is not supported "
                                     f"(use overwrite or append)")
                ddl = ", ".join(f'"{col}" {types[col]}' for col in cols)
                if mode == "overwrite":
                    exists = await _table_exists(c, name)
                    if exists:
                        await c.execute(f"DROP TABLE {name}")
                    await c.execute(f"CREATE TABLE {name} ({ddl})")
                elif await _table_exists(c, name):
                    # Fail now, not at the first INSERT, when the table
                    # lacks a column of the stream.
                    collist = ", ".join(f'"{col}"' for col in cols)
                    await c.query(f"SELECT {collist} FROM {name} LIMIT 0")
                else:
                    await c.execute(f"CREATE TABLE {name} ({ddl})")
                streams[name] = (cols, types)
                pending[name] = []
            # #992: a SIGTERM while the destination waits for input ends
            # the run at once; no statement is in flight then.
            for line in _sigterm.blocking_lines(stream_in):
                line = line.strip()
                if not line:
                    continue
                msg = json.loads(line, parse_float=_decimal.Decimal)
                if msg.get("type") == "RECORD":
                    rec = msg["record"]
                    name = rec["stream"]
                    if name not in streams:
                        raise ValueError(f"RECORD for stream {name!r} that is "
                                         f"not in the configured catalog")
                    cols, types = streams[name]
                    data = rec["data"]
                    pending[name].append([_bind_value(col, types[col], data.get(col))
                                          for col in cols])
                    if len(pending[name]) >= batch_size:
                        await _load_rows(c, work, name, cols, types, pending[name])
                        pending[name] = []
                elif msg.get("type") == "STATE":
                    states.append(msg)
            for name, rows in pending.items():
                if rows:
                    cols, types = streams[name]
                    await _load_rows(c, work, name, cols, types, rows)
            await c.execute("COMMIT")
        except BaseException:
            try:
                await c.execute("ROLLBACK")
            except Exception as e:                 # keep the first error
                _log("WARN", f"rollback failed: {e}")
            raise
        finally:
            await c.close()
        return states
    try:
        base = cfg.get("local_data_dir")
        work = tempfile.mkdtemp(prefix="smartwire_airbyte_", dir=base)
        try:
            # #992: a SIGTERM cancels the running statement and drains its
            # answer before the ROLLBACK and the close (NPS 7.2, #188).
            states = _sigterm.run(_PROG, lambda: go(work, base or work))
        finally:
            shutil.rmtree(work, ignore_errors=True)
    except Exception as e:
        _trace_error(f"write failed, no row loaded: {e}")
        return 1
    for m in states:
        _emit(m)    # echo STATE only after the COMMIT made the rows durable
    return 0


async def _table_exists(c, name: str) -> bool:
    res = await c.query_params(
        "SELECT 1 FROM _v_table WHERE tablename = UPPER(?) LIMIT 1", [name])
    return bool(res.rows)


# ---- entry point ------------------------------------------------------------

def _load(path: Optional[str]) -> Dict[str, Any]:
    if not path:
        return {}
    with open(path) as fh:
        return json.load(fh)


def main(argv: Optional[List[str]] = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv:
        _log("FATAL", "usage: <spec|check|discover|read|write> [--config ...] [--catalog ...]")
        return 2
    command = argv[0]
    ap = argparse.ArgumentParser(prog="smartwire-airbyte")
    ap.add_argument("--config")
    ap.add_argument("--catalog")
    ap.add_argument("--state")
    args = ap.parse_args(argv[1:])

    cfg = _load(args.config)
    catalog = _load(args.catalog)
    # #992: the saved cursors (a per-stream list or the legacy dict).
    state = _load(args.state) if args.state else None

    if command == "spec":
        return cmd_spec()
    if command == "check":
        return cmd_check(cfg)
    if command == "discover":
        return cmd_discover(cfg)
    if command == "read":
        # emitted_at is passed in by callers/tests for determinism
        return cmd_read(cfg, catalog, _now_ms(), state)
    if command == "write":
        return cmd_write(cfg, catalog, sys.stdin)
    _log("FATAL", f"unknown command: {command}")
    return 2


if __name__ == "__main__":
    sys.exit(main())
