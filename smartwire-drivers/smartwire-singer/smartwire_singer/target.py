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
import datetime as _dt
import decimal as _decimal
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
        d = _decimal.Decimal(str(v))
        ctx = _decimal.Context(prec=100)   # NUMERIC(38,x) needs 38 digits
        if d.is_finite() and d != d.quantize(
                _decimal.Decimal(1).scaleb(-scale), context=ctx):
            raise ValueError(f"column {col}: value {str(v)[:40]} needs more than "
                             f"{scale} decimal places of {typ}")
        return d
    if typ == "timestamp" and isinstance(v, str):
        return _nps_timestamp(v)
    if typ == "date" and isinstance(v, str):
        return _nps_date(v.strip())
    if typ.startswith("nvarchar(") and isinstance(v, str):
        width = int(typ[9:-1])
        if len(v) > width:
            raise ValueError(f"column {col}: value of {len(v)} characters is "
                             f"longer than {typ}")
    return v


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

    def __init__(self, conn, schema_prefix: str = "", batch_size: int = _DEFAULT_BATCH):
        self._conn = conn
        self._prefix = schema_prefix
        self._batch_size = batch_size
        self._streams: Dict[str, _Stream] = {}
        self._in_tx = False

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
        collist = ", ".join(_col(c) for c in st.cols)
        placeholders = ", ".join("?" for _ in st.cols)
        sql = f"INSERT INTO {st.table} ({collist}) VALUES ({placeholders})"
        delete = None
        if st.keys:
            where = " AND ".join(f"{_col(k)} = ?" for k in st.keys)
            delete = f"DELETE FROM {st.table} WHERE {where}"
        for rec in st.batch:
            if delete:
                kv = [_bind(k, st.types[k], rec.get(k)) for k in st.keys]
                if any(v is None for v in kv):
                    raise ValueError(f"stream {st.table}: RECORD has no value "
                                     f"for a key property")
                await self._conn.query_params(delete, kv)
            # bind by column order; missing keys -> NULL. query_params does
            # the injection-safe quoting.
            params = [_bind(c, st.types[c], rec.get(c)) for c in st.cols]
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
        local_data_dir=cfg.get("local_data_dir"),
        # #453: smartwire_async gives typed values since 0.3.9. This
        # connector parses the server's text by type OID, and that text
        # keeps BC dates and the exact bookmark text, which typed values
        # cannot hold. So it asks for the text form.
        text_values=True)
    target = Target(conn, cfg.get("schema", ""), cfg.get("batch_size", _DEFAULT_BATCH))
    try:
        for line in stream:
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
    asyncio.run(_run(cfg, sys.stdin))
    return 0


if __name__ == "__main__":
    sys.exit(main())
