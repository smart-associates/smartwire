# tap-smartwire — Smart Associates Singer tap for IBM Netezza (NPS).
#
# A Singer (https://www.singer.io) tap that extracts from Netezza and emits
# the Singer message stream (SCHEMA / RECORD / STATE as JSON lines on
# stdout) that any Singer target — or Meltano — consumes. Pure Python on our
# smartwire_async driver (no ODBC), so it plugs Netezza into the code-first ELT
# ecosystem with no native client to install.
#
# Config (JSON via --config): host, database, user, password, and either
# `streams` (a list of {stream, sql} or {stream, table}) or a single
# `table`/`sql`. Optional: port, security_level, char_varchar_encoding
# (latin9 default, latin1 or utf8; #959).
#
#   tap-smartwire --config config.json                # full extract
#   tap-smartwire --config config.json --discover      # emit a catalog
#
# Verified live against NPS 7.2 and NPS 11.2: emits spec-compliant Singer
# messages that target-smartwire round-trips exactly.

import argparse
import asyncio
import base64
import datetime as _dt
import decimal as _decimal
import json
import math
import re
import sys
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
        # #785: smartwire_async is not on PyPI, so pip cannot fetch it as a
        # dependency. Name the package and the install command, and drop the
        # chained traceback, which hides the fix.
        raise ImportError(
            "smartwire-singer needs the smartwire_async package, which is not installed. "
            "It is not on PyPI. Install it from the smartwire repository: "
            "pip install /path/to/smartwire-drivers/smartwire-python-async"
        ) from None

try:
    from . import _sigterm
except ImportError:  # run as a script from this directory
    import _sigterm

# PG-style type OIDs → JSON-Schema types for the Singer SCHEMA message.
# #810: BYTEINT is OID 2500 (measured on NPS 7.2 and 11.2). It was typed string.
_INT = {2500, 21, 23, 20}
_NUM = {700, 701, 1700}
_BOOL = {16}
_DATE = {1082}
_TIME = {1083}
# NPS reports TIMESTAMP with OID 1184, not 1114 (Issue #444). Accept both.
_TS = {1114, 1184}
# #810: VARBINARY and BINARY 2568, hex literal 2569, ST_GEOMETRY 2552. They
# travel as base64 text: JSON has no bytes type, and the tap stopped with a
# TypeError after the SCHEMA message.
_BINARY = {2568, 2569, 2552}


def _json_schema(oid: int) -> Dict[str, Any]:
    """JSON-Schema property for one NPS column type (all nullable — SQL
    columns can carry NULL, and Singer represents that as a type union)."""
    if oid in _INT:
        return {"type": ["integer", "null"]}
    if oid == 1700:
        # NUMERIC travels as a JSON STRING, exactly: floats cannot hold
        # NUMERIC(38) and the record values below emit the exact text. The
        # schema previously declared plain "number" while the record emitted
        # a string for any non-integral value — strict Singer targets
        # validating records against the schema rejected every such row.
        return {"type": ["string", "number", "null"]}
    if oid in _NUM:
        return {"type": ["number", "null"]}
    if oid in _BOOL:
        return {"type": ["boolean", "null"]}
    if oid in _DATE:
        return {"type": ["string", "null"], "format": "date"}
    if oid in _TS:
        return {"type": ["string", "null"], "format": "date-time"}
    if oid in _BINARY:
        return {"type": ["string", "null"], "contentEncoding": "base64"}
    return {"type": ["string", "null"]}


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


def _emit(msg: Dict[str, Any]) -> None:
    """Write one Singer message as a JSON line to stdout. allow_nan=False:
    bare NaN is not JSON; _record_value maps NaN to null before this."""
    sys.stdout.write(json.dumps(msg, allow_nan=False) + "\n")
    sys.stdout.flush()


def _iso_date(text: str) -> str:
    """NPS date text -> ISO 8601. A BC date becomes the ISO 8601 form with
    an astronomical year: '0044-03-15 BC' and the table-scan form
    '-043-03-15' both give '-0043-03-15'. The old output '0044-03-15 BC'
    was not a date at all (Issue #444). target-smartwire reads it back."""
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
    if year >= 1:
        return "%04d-%s" % (year, rest)
    return "-%04d-%s" % (-year, rest)


def _iso_timestamp(text: str) -> str:
    """NPS timestamp text -> ISO 8601 'YYYY-MM-DDTHH:MM:SS[.f]'. NPS sends a
    space instead of 'T' and drops zero seconds ('12:00')."""
    text = text.strip()
    bc = text.endswith(" BC")
    if bc:
        text = text[:-3].strip()
    date, _, clock = text.partition(" ")
    if clock.count(":") == 1:
        head, dot, frac = clock.partition(".")
        clock = head + ":00" + dot + frac
    return _iso_date(date + (" BC" if bc else "")) + ("T" + clock if clock else "")


def _record_value(oid: int, v: Optional[str]) -> Any:
    """Coerce a text cell to the JSON type declared in the schema."""
    if v is None:
        return None
    if oid in _INT:
        return int(v)
    if oid == 1700:
        # exact NUMERIC: integral values as JSON int, everything else as the
        # exact string — both covered by the ["string","number"] schema.
        try:
            d = _decimal.Decimal(v)
            return int(d) if d == d.to_integral_value() else v
        except _decimal.InvalidOperation:
            return v
    if oid in _NUM:
        f = float(v)
        # NaN and Infinity have no JSON form: emit null (documented).
        return None if math.isnan(f) or math.isinf(f) else f
    if oid in _BOOL:
        return v.strip() in ("t", "true", "1", "T", "TRUE")
    if oid in _DATE:
        return _iso_date(v)
    if oid in _TS:
        return _iso_timestamp(v)
    if oid in _BINARY:
        # The driver gives bytes (table path) or the text X'00FF' (no FROM).
        if isinstance(v, (bytes, bytearray)):
            raw = bytes(v)
        elif len(v) >= 3 and v[:2] in ("X'", "x'") and v[-1] == "'":
            raw = bytes.fromhex(v[2:-1])
        else:
            # No value in the text: it can be personal data (#991).
            raise ValueError("VARBINARY text does not have the form X'..'")
        return base64.b64encode(raw).decode("ascii")
    return v   # dates/times/strings as ISO text (matches the schema format)


def _streams_from_config(cfg: Dict[str, Any]) -> List[Dict[str, str]]:
    if "streams" in cfg:
        return cfg["streams"]
    if "sql" in cfg:
        return [{"stream": cfg.get("stream", "query"), "sql": cfg["sql"]}]
    if "table" in cfg:
        return [{"stream": cfg["table"], "table": cfg["table"]}]
    raise SystemExit("tap-smartwire: config needs 'streams', 'sql', or 'table'")


_IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_$]{0,127}$")


def _ident(name: str) -> str:
    """Strict check of a column name from the config or the catalog,
    because it goes into the SQL text."""
    if not isinstance(name, str) or not _IDENT_RE.match(name):
        raise ValueError("unsafe column name %r" % (name,))
    return name


def _stream_meta(entry: Dict[str, Any]) -> Dict[str, Any]:
    for m in entry.get("metadata", []):
        if m.get("breadcrumb") == []:
            return m.get("metadata", {})
    return {}


def _plan(cfg: Dict[str, Any], catalog: Optional[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """The streams to extract, with SQL, key_properties and replication key.

    Without --catalog every configured stream runs. With --catalog only the
    selected streams run, and a selected stream that is not in the config
    is an error, not a silent skip."""
    plan = []
    for s in _streams_from_config(cfg):
        plan.append({"stream": s["stream"],
                     "sql": s.get("sql") or f'SELECT * FROM {s["table"]}',
                     "key_properties": [_ident(k) for k in s.get("key_properties", [])],
                     "replication_key": s.get("replication_key")})
    if catalog is None:
        return plan
    by_name = {p["stream"]: p for p in plan}
    out = []
    for entry in catalog.get("streams", []):
        name = entry.get("tap_stream_id") or entry.get("stream")
        meta = _stream_meta(entry)
        if not (entry.get("selected") or meta.get("selected")):
            continue
        if name not in by_name:
            raise ValueError("catalog stream %r is not in the tap config" % (name,))
        p = dict(by_name[name])
        if entry.get("key_properties"):
            p["key_properties"] = [_ident(k) for k in entry["key_properties"]]
        if meta.get("replication-key"):
            p["replication_key"] = meta["replication-key"]
        if meta.get("replication-method") == "FULL_TABLE":
            p["replication_key"] = None
        out.append(p)
    return out


def _wrap(body: str, alias: str) -> str:
    """The stream SQL as a subquery. The ")" goes on a new line: a "--"
    comment at the end of the stream SQL must not hide it."""
    return f"SELECT * FROM ({body}\n) {alias}"


def _row_record(name: str, cols: List[str], oids: List[int], row) -> Dict[str, Any]:
    """One RECORD from one row. A value that does not convert raises with
    the stream, the column and the type, never the value: a value can be
    personal data, and the error goes to the pipeline logs (#991)."""
    rec = {}
    for i, col in enumerate(cols):
        try:
            rec[col] = _record_value(oids[i], row[i])
        except (ValueError, ArithmeticError, TypeError) as e:
            raise ValueError(f"stream {name}: column {col} (type OID {oids[i]}): a value does"
                             f" not convert ({type(e).__name__})") from None
    return rec


def _stream_head(name: str, p: Dict[str, Any], rows, rkey: Optional[str]):
    """#991: emit the SCHEMA message of a stream from the columns of its
    RowStream, and return (column names, type OIDs, index of the
    replication key or None)."""
    schema = {"type": "object", "properties": _schema_props(rows)}
    cols = [c[0] for c in rows.columns]
    oids = [c[1] for c in rows.columns]
    kidx = None
    if rkey:
        up = [c.upper() for c in cols]
        if rkey.upper() not in up:
            raise ValueError("replication_key %r is not a column of stream %r"
                             % (rkey, name))
        kidx = up.index(rkey.upper())
    _emit({"type": "SCHEMA", "stream": name, "schema": schema,
           "key_properties": p["key_properties"],
           **({"bookmark_properties": [rkey]} if rkey else {})})
    return cols, oids, kidx


async def _run(cfg: Dict[str, Any], discover: bool,
               catalog: Optional[Dict[str, Any]] = None,
               state: Optional[Dict[str, Any]] = None) -> None:
    conn = await smartwire_async.connect(
        host=cfg["host"], database=cfg["database"], user=cfg["user"],
        # password is optional when "kerberos": true -- the caller's
        # ticket cache (kinit) authenticates instead. See smartwire_async's
        # kerberos=True docs.
        password=cfg.get("password"), port=cfg.get("port", 5480),
        security_level=cfg.get("security_level", 0),
        kerberos=cfg.get("kerberos", False),
        # GH #55: pass the TLS verification and external-table containment
        # options through; omitting them silently meant "no verification".
        ssl_verify=cfg.get("ssl_verify", "none"),
        ssl_root_cert=cfg.get("ssl_root_cert"),
        local_data_dir=cfg.get("local_data_dir"),
        # #959: a site that stores LATIN1 or UTF-8 bytes in CHAR and VARCHAR
        # needs this key, or the tap emits wrong text. The driver refuses an
        # unknown value (or null) before any network I/O, so a typo never
        # falls back to LATIN9 in silence.
        char_varchar_encoding=cfg.get("char_varchar_encoding", "latin9"),
        # #453: smartwire_async gives typed values since 0.3.9. This
        # connector parses the server's text by type OID, and that text
        # keeps BC dates and the exact bookmark text, which typed values
        # cannot hold. So it asks for the text form.
        text_values=True)
    bookmarks = dict((state or {}).get("bookmarks", {}))
    try:
        out_catalog = {"streams": []}
        for p in _plan(cfg, None if discover else catalog):
            name, sql, rkey = p["stream"], p["sql"], p["replication_key"]
            params: List[Any] = []
            if rkey and not discover:
                # INCREMENTAL: rows from the bookmark on, in key order, so the
                # last row gives the next bookmark.
                rk = _ident(rkey)
                body = sql.strip().rstrip(";")
                # #991: check the replication key with the columns (LIMIT 0)
                # before the stream starts. An error inside the stream
                # comes only after the server has begun to send rows.
                probe = await conn.query(_wrap(body, "_sw_probe") + " LIMIT 0")
                if rk.upper() not in [c[0].upper() for c in probe.columns]:
                    raise ValueError("replication_key %r is not a column of stream %r"
                                     % (rkey, name))
                sql = _wrap(body, "_sw_inc")
                bm = bookmarks.get(name, {})
                if bm.get("replication_key") == rkey and \
                        bm.get("replication_key_value") is not None:
                    # #811: ">=", the Singer convention (an inclusive
                    # bookmark). With ">" a row written later with the same
                    # key value as the bookmark was never read. The same rows
                    # arrive again at each run; a target that upserts on
                    # key_properties drops the repeats. A row with a NULL key
                    # never matches a comparison: it is read only by a run
                    # with no bookmark (documented in the README).
                    sql += f" WHERE {rk} >= ?"
                    params.append(bm["replication_key_value"])
                sql += f" ORDER BY {rk}"
            if discover:
                # #991: the catalog needs the columns, not the rows. The
                # full query read every row of the table into memory.
                body = sql.strip().rstrip(";")
                res = await conn.query(_wrap(body, "_sw_disc") + " LIMIT 0")
                schema = {"type": "object", "properties": _schema_props(res)}
                meta = {"selected-by-default": True,
                        "table-key-properties": p["key_properties"],
                        "forced-replication-method":
                            "INCREMENTAL" if rkey else "FULL_TABLE"}
                if rkey:
                    meta["valid-replication-keys"] = [rkey]
                out_catalog["streams"].append({
                    "tap_stream_id": name, "stream": name, "schema": schema,
                    "key_properties": p["key_properties"],
                    "metadata": [{"breadcrumb": [], "metadata": meta}],
                })
                continue
            if params:
                # #991: conn.stream() takes SQL text only. This is the
                # rendering of query_params (quotes doubled), so the bound
                # bookmark stays a literal.
                sql = smartwire_async._render_params(sql, params)
            # #991: the rows come as the tap reads them, and each RECORD goes
            # out before the next row is read: memory does not grow with the
            # table. An early end (an error here) drains the rest of the
            # answer with no cancel request (#816 owner rule).
            last_key = None
            async with conn.stream(sql) as rows:
                head = None
                async for row in rows:
                    if head is None:
                        head = _stream_head(name, p, rows, rkey)
                    cols, oids, kidx = head
                    rec = _row_record(name, cols, oids, row)
                    _emit({"type": "RECORD", "stream": name, "record": rec})
                    if kidx is not None and row[kidx] is not None:
                        # The last non-NULL key: a NULL key (where the
                        # server sorts NULL last) never ends the bookmark.
                        last_key = row[kidx]
                if head is None:
                    # No row: the driver knows the columns at the end.
                    head = _stream_head(name, p, rows, rkey)
            if rkey:
                # The bookmark is the raw NPS text of the last key, which
                # NPS reads back in the WHERE above. NPS sorts NULL first,
                # so the last row has the largest key. A run with no new
                # rows keeps the old bookmark.
                if last_key is not None:
                    bookmarks[name] = {"replication_key": rkey,
                                       "replication_key_value": last_key}
                _emit({"type": "STATE", "value": {"bookmarks": bookmarks}})
        if discover:
            _emit(out_catalog)
    finally:
        await conn.close()


def _load(path: Optional[str]) -> Optional[Dict[str, Any]]:
    if not path:
        return None
    with open(path) as fh:
        return json.load(fh)


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(prog="tap-smartwire",
                                 description="Singer tap for IBM Netezza")
    ap.add_argument("--config", required=True, help="path to config JSON")
    ap.add_argument("--discover", action="store_true",
                    help="emit a catalog instead of records")
    # Singer and Meltano pass these two; they were rejected (Issue #444).
    ap.add_argument("--catalog", "--properties", dest="catalog",
                    help="Singer catalog: run only the selected streams")
    ap.add_argument("--state", help="Singer STATE from the last run")
    args = ap.parse_args(argv)
    cfg = _load(args.config)
    state = _load(args.state)
    if state and "value" in state and "bookmarks" not in state:
        state = state["value"]          # a saved STATE message
    catalog = _load(args.catalog)
    try:
        # #991: a SIGTERM cancels the running statement and drains its
        # answer before the socket closes (NPS 7.2 restarts, #188).
        _sigterm.run("tap-smartwire", lambda: _run(cfg, args.discover, catalog, state))
    except _sigterm.Terminated as e:
        sys.stderr.write(f"tap-smartwire: {e}\n")
        return 143
    return 0


if __name__ == "__main__":
    sys.exit(main())
