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
# `table`/`sql`. Optional: port, security_level.
#
#   tap-smartwire --config config.json                # full extract
#   tap-smartwire --config config.json --discover      # emit a catalog
#
# Verified live against NPS 7.2 and NPS 11.2: emits spec-compliant Singer
# messages that target-smartwire round-trips exactly.

import argparse
import asyncio
import datetime as _dt
import decimal as _decimal
import json
import sys
from typing import Any, Dict, List, Optional

try:
    import smartwire_async
except ImportError:  # dev-checkout convenience
    import os
    sys.path.insert(0, os.path.join(
        os.path.dirname(__file__), "..", "..",
        "smartwire-python-async"))
    import smartwire_async

# PG-style type OIDs → JSON-Schema types for the Singer SCHEMA message.
_INT = {21, 23, 20}
_NUM = {700, 701, 1700}
_BOOL = {16}
_DATE = {1082}
_TIME = {1083}
_TS = {1114}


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
    return {"type": ["string", "null"]}


def _emit(msg: Dict[str, Any]) -> None:
    """Write one Singer message as a JSON line to stdout."""
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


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
        try:
            return float(v)
        except ValueError:
            return v
    if oid in _BOOL:
        return v.strip() in ("t", "true", "1", "T", "TRUE")
    return v   # dates/times/strings as ISO text (matches the schema format)


def _streams_from_config(cfg: Dict[str, Any]) -> List[Dict[str, str]]:
    if "streams" in cfg:
        return cfg["streams"]
    if "sql" in cfg:
        return [{"stream": cfg.get("stream", "query"), "sql": cfg["sql"]}]
    if "table" in cfg:
        return [{"stream": cfg["table"], "table": cfg["table"]}]
    raise SystemExit("tap-smartwire: config needs 'streams', 'sql', or 'table'")


async def _run(cfg: Dict[str, Any], discover: bool) -> None:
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
        local_data_dir=cfg.get("local_data_dir"))
    try:
        catalog = {"streams": []}
        for s in _streams_from_config(cfg):
            name = s["stream"]
            sql = s.get("sql") or f'SELECT * FROM {s["table"]}'
            res = await conn.query(sql)
            props = {col: _json_schema(oid) for col, oid in res.columns}
            schema = {"type": "object", "properties": props}
            if discover:
                catalog["streams"].append({
                    "tap_stream_id": name, "stream": name, "schema": schema,
                    "key_properties": [],
                })
                continue
            # SCHEMA, then one RECORD per row, then a STATE bookmark.
            _emit({"type": "SCHEMA", "stream": name, "schema": schema,
                   "key_properties": []})
            cols = [c[0] for c in res.columns]
            oids = [c[1] for c in res.columns]
            for row in res.rows:
                rec = {cols[i]: _record_value(oids[i], row[i])
                       for i in range(len(cols))}
                _emit({"type": "RECORD", "stream": name, "record": rec})
            _emit({"type": "STATE",
                   "value": {"bookmarks": {name: {"extracted": len(res.rows)}}}})
        if discover:
            _emit(catalog)
    finally:
        await conn.close()


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(prog="tap-smartwire",
                                 description="Singer tap for IBM Netezza")
    ap.add_argument("--config", required=True, help="path to config JSON")
    ap.add_argument("--discover", action="store_true",
                    help="emit a catalog instead of records")
    args = ap.parse_args(argv)
    with open(args.config) as fh:
        cfg = json.load(fh)
    asyncio.run(_run(cfg, args.discover))
    return 0


if __name__ == "__main__":
    sys.exit(main())
