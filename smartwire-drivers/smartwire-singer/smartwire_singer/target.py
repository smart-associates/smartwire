# target-smartwire — Smart Associates Singer target for IBM Netezza (NPS).
#
# A Singer target that reads the Singer message stream (SCHEMA / RECORD /
# STATE JSON lines on stdin) and LOADS it into Netezza — the destination
# half of a code-first ELT pipeline. Pairs with tap-smartwire and any Singer
# tap (tap-salesforce, tap-stripe, tap-postgres, ...) or Meltano.
#
# For each SCHEMA it CREATE TABLE IF NOT EXISTS with columns inferred from
# the JSON-Schema types; RECORDs are buffered and flushed in batches via
# multi-value-free single-row INSERTs (safe on NPS 7 which lacks multi-row
# VALUES) using injection-safe parameter binding. A production high-volume
# target would stage to an external table; batched INSERT is the portable
# default and what this reference implementation ships.
#
# Config (JSON via --config): host, database, user, password. Optional:
# port, security_level, schema (target schema/prefix), batch_size.
#
#   tap-smartwire --config tap.json | target-smartwire --config target.json
#
# Verified live against NPS 7.2 and NPS 11.2 round-tripping tap-smartwire.

import argparse
import asyncio
import json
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
    import smartwire_async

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

def _sql_type(prop: Dict[str, Any]) -> str:
    """JSON-Schema property → an NPS column type."""
    types = prop.get("type", ["string"])
    if isinstance(types, str):
        types = [types]
    non_null = [t for t in types if t != "null"]
    t = non_null[0] if non_null else "string"
    fmt = prop.get("format")
    if t == "integer":
        return "bigint"
    if t == "number":
        return "numeric(38,10)"
    if t == "boolean":
        return "boolean"
    if fmt == "date":
        return "date"
    if fmt == "date-time":
        return "timestamp"
    return "nvarchar(4000)"   # generous default for text of unknown width


class _Stream:
    """Per-stream loading state: column order, types, and a pending batch."""
    __slots__ = ("table", "cols", "types", "batch")

    def __init__(self, table: str, props: Dict[str, Any]):
        self.table = table
        self.cols = list(props.keys())
        self.types = {c: _sql_type(props[c]) for c in self.cols}
        self.batch: List[Dict[str, Any]] = []


class Target:
    def __init__(self, conn, schema_prefix: str = "", batch_size: int = _DEFAULT_BATCH):
        self._conn = conn
        self._prefix = schema_prefix
        self._batch_size = batch_size
        self._streams: Dict[str, _Stream] = {}

    def _qualified(self, name: str) -> str:
        # Netezza folds unquoted identifiers to upper case; keep tables
        # unquoted so the stored name matches what a tap re-reads.
        base = name.replace('"', "")
        return f"{self._prefix}{base}"

    async def handle(self, msg: Dict[str, Any]) -> None:
        kind = msg.get("type")
        if kind == "SCHEMA":
            await self._on_schema(msg)
        elif kind == "RECORD":
            await self._on_record(msg)
        elif kind == "STATE":
            # flush everything so the bookmark we echo is truthful
            await self.flush_all()
            sys.stdout.write(json.dumps(msg) + "\n")   # targets re-emit STATE
            sys.stdout.flush()
        # ACTIVATE_VERSION and other message types are ignored by design.

    async def _on_schema(self, msg: Dict[str, Any]) -> None:
        name = _safe_ident(msg["stream"])
        props = {_safe_ident(c): t for c, t in
                 msg["schema"].get("properties", {}).items()}
        st = _Stream(self._qualified(name), props)
        self._streams[name] = st
        cols_ddl = ", ".join(f'"{c}" {st.types[c]}' for c in st.cols)
        # CREATE only if absent — a resumed pipeline reuses the table.
        try:
            await self._conn.execute(f'CREATE TABLE {st.table} ({cols_ddl})')
        except smartwire_async.SmartWireError as e:
            if "already exists" not in str(e).lower():
                raise

    async def _on_record(self, msg: Dict[str, Any]) -> None:
        st = self._streams[msg["stream"]]
        st.batch.append(msg["record"])
        if len(st.batch) >= self._batch_size:
            await self._flush(st)

    async def _flush(self, st: _Stream) -> None:
        if not st.batch:
            return
        collist = ", ".join(f'"{c}"' for c in st.cols)
        placeholders = ", ".join("?" for _ in st.cols)
        sql = f"INSERT INTO {st.table} ({collist}) VALUES ({placeholders})"
        for rec in st.batch:
            # bind by column order; missing keys -> NULL. query_params does
            # the injection-safe quoting.
            params = [rec.get(c) for c in st.cols]
            await self._conn.query_params(sql, params)
        st.batch = []

    async def flush_all(self) -> None:
        for st in self._streams.values():
            await self._flush(st)


async def _run(cfg: Dict[str, Any], stream) -> None:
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
        local_data_dir=cfg.get("local_data_dir"))
    target = Target(conn, cfg.get("schema", ""), cfg.get("batch_size", _DEFAULT_BATCH))
    try:
        for line in stream:
            line = line.strip()
            if not line:
                continue
            await target.handle(json.loads(line))
        await target.flush_all()
    finally:
        await conn.close()


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(prog="target-smartwire",
                                 description="Singer target for IBM Netezza")
    ap.add_argument("--config", required=True, help="path to config JSON")
    args = ap.parse_args(argv)
    with open(args.config) as fh:
        cfg = json.load(fh)
    asyncio.run(_run(cfg, sys.stdin))
    return 0


if __name__ == "__main__":
    sys.exit(main())
