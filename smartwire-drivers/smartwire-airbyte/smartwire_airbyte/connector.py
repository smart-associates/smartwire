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
import re as _re
import sys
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
            # SOURCE-only: streams to extract. Each {name, sql|table}.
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
    "supportsIncremental": False,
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


def _streams(cfg: Dict[str, Any]) -> List[Dict[str, str]]:
    out = []
    for s in cfg.get("streams", []):
        name = s.get("name") or s.get("stream") or s.get("table")
        sql = s.get("sql") or f'SELECT * FROM {s["table"]}'
        out.append({"name": name, "sql": sql})
    return out


# ---- SOURCE: spec / check / discover / read --------------------------------

def cmd_spec() -> int:
    _emit({"type": "SPEC", "spec": _SPEC})
    return 0


def _probe_sql(sql: str) -> str:
    """Wrap the stream SQL so that it returns at most one row. Appending
    ' LIMIT 1' broke a stream that has its own LIMIT or a trailing ';'."""
    body = sql.strip().rstrip(";").strip()
    return f"SELECT * FROM ({body}) _sw_probe LIMIT 1"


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
        asyncio.run(go())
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
                streams.append({
                    "name": s["name"],
                    "json_schema": {"type": "object", "properties": props},
                    "supported_sync_modes": ["full_refresh"],
                })
        finally:
            await c.close()
        return streams
    try:
        streams = asyncio.run(go())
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
            raise ValueError("VARBINARY text is not X'..': %r" % (v[:40],))
        return _base64.b64encode(raw).decode("ascii")
    return v


def cmd_read(cfg: Dict[str, Any], catalog: Dict[str, Any], emitted_at: int) -> int:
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
                spec = by_name[name]
                res = await c.query(spec["sql"])
                cols = [col for col, _ in res.columns]
                oids = [oid for _, oid in res.columns]
                for row in res.rows:
                    data = {cols[i]: _coerce(oids[i], row[i]) for i in range(len(cols))}
                    _emit({"type": "RECORD",
                           "record": {"stream": name, "data": data,
                                      "emitted_at": emitted_at}})
                _emit({"type": "STATE",
                       "state": {"data": {name: {"rows": len(res.rows)}}}})
        finally:
            await c.close()
    try:
        asyncio.run(go())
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
        d = _decimal.Decimal(str(v))
        ctx = _decimal.Context(prec=100)   # NUMERIC(38,x) needs 38 digits
        if d.is_finite() and d != d.quantize(
                _decimal.Decimal(1).scaleb(-scale), context=ctx):
            raise ValueError(f"column {col}: value {str(v)[:40]} needs more than "
                             f"{scale} decimal places of {typ}")
        return d
    if typ == "timestamp" and isinstance(v, str):
        return _to_nps_timestamp(v)
    if typ == "date" and isinstance(v, str):
        return _to_nps_date(v)
    if typ.startswith("nvarchar(") and isinstance(v, str):
        width = int(typ[9:-1])
        if len(v) > width:
            raise ValueError(f"column {col}: value of {len(v)} characters is "
                             f"longer than {typ}")
    return v


def cmd_write(cfg: Dict[str, Any], catalog: Dict[str, Any], stream_in) -> int:
    """Load RECORDs into tables, one transaction for the whole run.

    destination_sync_mode "overwrite" replaces the table; "append" adds rows
    to it. Only these two modes exist; other modes fail before any change.
    A failure rolls back everything, so an overwrite never leaves the
    table dropped and an append never leaves part of the rows."""
    async def go():
        c = await _connect(cfg)
        streams: Dict[str, Any] = {}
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
            for line in stream_in:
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
                    collist = ", ".join(f'"{col}"' for col in cols)
                    ph = ", ".join("?" for _ in cols)
                    await c.query_params(
                        f'INSERT INTO {name} ({collist}) VALUES ({ph})',
                        [_bind_value(col, types[col], data.get(col)) for col in cols])
                elif msg.get("type") == "STATE":
                    states.append(msg)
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
        states = asyncio.run(go())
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

    if command == "spec":
        return cmd_spec()
    if command == "check":
        return cmd_check(cfg)
    if command == "discover":
        return cmd_discover(cfg)
    if command == "read":
        # emitted_at is passed in by callers/tests for determinism
        return cmd_read(cfg, catalog, _now_ms())
    if command == "write":
        return cmd_write(cfg, catalog, sys.stdin)
    _log("FATAL", f"unknown command: {command}")
    return 2


if __name__ == "__main__":
    sys.exit(main())
