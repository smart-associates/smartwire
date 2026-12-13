# smartwire_arrow — Smart Associates Apache Arrow / Polars / DuckDB integration
# for IBM Netezza (NPS).
#
# Row-by-row fetching is the serialisation tax that slows every dataframe
# pipeline. This package pulls a Netezza query straight into Apache Arrow
# columnar memory — correctly typed per column — so it drops into the
# columnar analytics stack with no per-row Python objects in the way:
#
#   * pyarrow.Table              — the columnar result (to_arrow)
#   * Polars DataFrame           — zero-copy from Arrow (to_polars)
#   * DuckDB in-process SQL       — register the Arrow table and query it,
#                                   effectively querying Netezza data locally
#                                   (register_duckdb / query_duckdb)
#
# Transport is our async-native driver smartwire_async (pure stdlib, no ODBC);
# this package adds only the Arrow typing layer on top. Verified live
# against NPS 7.2 and NPS 11.2.
#
#   import smartwire_arrow as na
#   tbl = na.to_arrow(host="nps", database="DEV", user="admin",
#                     password="secret", sql="SELECT * FROM sales")
#   df  = na.to_polars(tbl)                      # Polars DataFrame
#   con = na.query_duckdb("SELECT region, sum(amt) FROM nz GROUP BY 1",
#                         host="nps", database="DEV", user="admin",
#                         password="secret",
#                         source="SELECT region, amt FROM sales")
#
# For a large result, unload_arrow and unload_parquet (#990) let the
# appliance write the rows through a transient external table, and pyarrow
# parses the file in C++ (see _unload.py).

import asyncio
import datetime as _dt
import decimal as _decimal
from typing import Any, List, Optional, Sequence

import pyarrow as pa

# smartwire_async is the sibling driver package. Add its directory to sys.path if
# it is not installed, so this works straight from the team-skills checkout.
try:
    import smartwire_async
except ImportError:  # pragma: no cover - dev-checkout convenience
    import os
    import sys
    sys.path.insert(0, os.path.join(
        os.path.dirname(__file__), "..", "..",
        "smartwire-python-async"))
    try:
        import smartwire_async
    except ImportError:
        # #785: name the package and the install command, and drop the
        # chained traceback, which hides the fix. smartwire-async is on PyPI
        # and smartwire-arrow declares it, so pip installs it. This
        # error comes only when someone removed it or copied this package
        # without pip.
        raise ImportError(
            "smartwire-arrow needs the smartwire_async package, which is not installed. "
            "Install it with: pip install smartwire-async"
        ) from None

__version__ = "0.3.30"
__all__ = ["to_arrow", "to_polars", "register_duckdb", "query_duckdb",
           "connect", "fetch_arrow", "unload_arrow", "unload_arrow_async",
           "unload_parquet", "unload_parquet_async", "stream_arrow",
           "stream_arrow_async", "ArrowBatchStream"]

# PG-style type OIDs (from the row descriptor / Wire.py) → Arrow types and a
# parser turning the appliance's text rendering into the native value.
_OID_INT2, _OID_INT4, _OID_INT8 = 21, 23, 20
_OID_FLOAT4, _OID_FLOAT8 = 700, 701
_OID_NUMERIC = 1700
_OID_BOOL = 16
_OID_DATE, _OID_TIME = 1082, 1083
# NPS reports a TIMESTAMP column with OID 1184 (the PG TIMESTAMPTZ number),
# not 1114, and sends the value without a zone offset. Accept both numbers,
# or every TIMESTAMP becomes a string column (Issue #443).
_OID_TIMESTAMPS = (1114, 1184)
_OID_CHAR, _OID_BPCHAR, _OID_VARCHAR = 18, 1042, 1043
_OID_NCHAR, _OID_NVARCHAR, _OID_TEXT = 2522, 2530, 25
# #808: BYTEINT (one signed byte) and the binary types. Measured on NPS 7.2
# and 11.2: BYTEINT 2500; VARBINARY and BINARY 2568; a hex literal 2569;
# ST_GEOMETRY 2552.
_OID_BYTEINT = 2500
_OID_BINARIES = (2568, 2569, 2552)


def _arrow_type(oid: int) -> pa.DataType:
    """Map an NPS type OID to the Arrow type we materialise it as."""
    # #808: without these two cases both types fell to string, and VARBINARY
    # became the Python repr text "b'\\x00..'", which no one can decode.
    if oid == _OID_BYTEINT:
        return pa.int8()
    if oid in _OID_BINARIES:
        return pa.binary()
    if oid == _OID_INT2:
        return pa.int16()
    if oid == _OID_INT4:
        return pa.int32()
    if oid == _OID_INT8:
        return pa.int64()
    if oid == _OID_FLOAT4:
        return pa.float32()
    if oid == _OID_FLOAT8:
        return pa.float64()
    if oid == _OID_NUMERIC:
        # Preserve exactness: NUMERIC becomes Arrow decimal128 with a wide
        # default scale, or falls back per-column once the values are seen.
        return pa.decimal128(38, 10)
    if oid == _OID_BOOL:
        return pa.bool_()
    if oid == _OID_DATE:
        return pa.date32()
    if oid in _OID_TIMESTAMPS:
        return pa.timestamp("us")
    # TIME, and all character types, are represented as UTF-8 strings — Arrow
    # has no plain TIME-of-day type that round-trips Netezza's text cleanly,
    # and strings are the honest, lossless representation.
    return pa.string()


_EPOCH_ORDINAL = _dt.date(1970, 1, 1).toordinal()
_DAYS_PER_400Y = 146097  # the proleptic Gregorian calendar repeats each 400 years


def _epoch_days(text: str) -> int:
    """'YYYY-MM-DD[ BC]' -> days since 1970-01-01 (proleptic Gregorian).

    Python's date type stops at year 1, but NPS stores BC dates. Arrow date32
    is a day count and holds them, so we compute the count ourselves: move
    the year into Python's range by whole 400-year cycles, then move back.
    Before this, one BC value raised ValueError and lost the whole result
    (Issue #443)."""
    text = text.strip()
    bc = text.endswith(" BC")
    if bc:
        text = text[:-3].strip()
    # The PG-style text row says '0044-03-15 BC'. The DBOS row decoder of
    # smartwire_async (table scans) gives the astronomical year with a sign
    # instead: '-043-03-15' is the same day. Accept both forms.
    neg = text.startswith("-")
    y, m, d = (int(x) for x in text.lstrip("-").split("-"))
    if neg:
        y = -y
    if bc:
        y = 1 - y  # astronomical year: 1 BC is year 0, 44 BC is year -43
    shift = 0
    if y < 1:
        shift = (1 - y) // 400 + 1
    return (_dt.date(y + 400 * shift, m, d).toordinal()
            - shift * _DAYS_PER_400Y - _EPOCH_ORDINAL)


def _epoch_micros(text: str) -> int:
    """'YYYY-MM-DD HH:MM[:SS[.f]][ BC]' -> microseconds since the epoch.

    NPS drops zero seconds ('12:00') and trims the fraction ('.5'), so we
    parse the parts ourselves instead of fromisoformat."""
    text = text.strip()
    bc = text.endswith(" BC")
    if bc:
        text = text[:-3].strip()
    date_part, _, time_part = text.partition(" ")
    if bc:
        date_part += " BC"
    days = _epoch_days(date_part)
    hms, _, frac = time_part.partition(".")
    parts = [int(x) for x in hms.split(":")] if hms else []
    parts += [0] * (3 - len(parts))
    h, mi, sec = parts[:3]
    micros = int((frac + "000000")[:6]) if frac else 0
    return ((days * 86400 + h * 3600 + mi * 60 + sec) * 1_000_000) + micros


def _parses(oid: int, v: Optional[str]) -> bool:
    try:
        _parse(oid, v)
        return True
    except ValueError:
        return False


class _FormError(ValueError):
    """A parse error whose text holds no value (#990)."""


def _parse(oid: int, v: Optional[str]) -> Any:
    """Parse one text value (None = SQL NULL) into the Arrow-native value.
    DATE and TIMESTAMP give an int (days or microseconds since the epoch),
    so BC values survive; _to_table casts the ints to the Arrow type."""
    if v is None:
        return None
    if oid in (_OID_BYTEINT, _OID_INT2, _OID_INT4, _OID_INT8):
        return int(v)
    if oid in _OID_BINARIES:
        # The table path gives bytes. The no-FROM path gives the text X'00FF'.
        if isinstance(v, (bytes, bytearray)):
            return bytes(v)
        if len(v) >= 3 and v[:2] in ("X'", "x'") and v[-1] == "'":
            return bytes.fromhex(v[2:-1])
        # Wrong bytes must never look like data: fail and name the column.
        # No value in the text: it can be personal data (#990).
        raise _FormError("VARBINARY text does not have the form X'..'")
    if oid in (_OID_FLOAT4, _OID_FLOAT8):
        return float(v)
    if oid == _OID_NUMERIC:
        return _decimal.Decimal(v)
    if oid == _OID_BOOL:
        return v.strip() in ("t", "true", "1", "T", "TRUE")
    if oid == _OID_DATE:
        return _epoch_days(v)
    if oid in _OID_TIMESTAMPS:
        return _epoch_micros(v)
    return v  # strings (incl. TIME text) pass through


async def _fetch(host: str, database: str, user: str, password: str,
                 sql: str, params: Optional[Sequence] = None,
                 port: int = 5480, security_level: int = 0,
                 char_varchar_encoding: str = "latin9", **connect_opts):
    """Open a connection, run the query, return (columns, rows).

    connect_opts (GH #55) go to smartwire_async.connect unchanged:
    ssl_verify, ssl_root_cert, local_data_dir, kerberos.

    char_varchar_encoding (#958): the encoding of the stored bytes of
    CHAR and VARCHAR columns: "latin9" (default), "latin1" or "utf8".
    smartwire_async.connect checks the value: an unknown value raises
    SmartWireError before any network I/O."""
    # #453: smartwire_async gives typed values since 0.3.9. _parse reads
    # the server's text by type OID, and that text keeps BC dates, which
    # Python dates cannot hold. So _fetch always asks for the text form.
    connect_opts = {**connect_opts, "text_values": True}
    conn = await smartwire_async.connect(host=host, database=database, user=user,
                                    password=password, port=port,
                                    security_level=security_level,
                                    # #958: a site that stores LATIN1 or
                                    # UTF-8 bytes in VARCHAR needs this
                                    # value, or its text reads wrong.
                                    char_varchar_encoding=char_varchar_encoding,
                                    **connect_opts)
    try:
        res = (await conn.query_params(sql, params) if params
               else await conn.query(sql))
        # #577: (name, oid, precision, scale), so NUMERIC(p,s) maps to
        # decimal128(p,s). An older driver has no column_info: 2 items.
        info = getattr(res, "column_info", None)
        if info and len(info) == len(res.columns):
            return [(c.name, c.type_oid, c.precision, c.scale) for c in info], res.rows
        return res.columns, res.rows
    finally:
        await conn.close()


def _to_table(columns, rows) -> pa.Table:
    """Build a typed pyarrow.Table from the driver's (columns, rows)."""
    arrays = []
    names = []
    for c, column in enumerate(columns):
        name, oid = column[0], column[1]
        typ = _arrow_type(oid)
        # #577: the declared NUMERIC(p,s), when the driver sent it.
        exact = (oid == _OID_NUMERIC and len(column) >= 4 and column[2] is not None
                 and column[3] is not None and 1 <= column[2] <= 38)
        if exact:
            typ = pa.decimal128(column[2], column[3])
        try:
            col = [_parse(oid, row[c]) for row in rows]
        except ValueError as e:
            # A value we cannot parse must fail loudly and name the column.
            # #990: the text of a Python parse error quotes the value
            # ("invalid literal for int(): 'x'"), and a value can be
            # personal data. So the error gives the row, not the value,
            # and it is not chained.
            r = next(i for i, row in enumerate(rows) if not _parses(oid, row[c]))
            why = str(e) if isinstance(e, _FormError) else "the value does not have its form"
            raise ValueError("smartwire_arrow: column %r (type OID %d), row %d: %s"
                             % (name, oid, r + 1, why)) from None
        if typ in (pa.date32(), pa.timestamp("us")):
            # Day and microsecond counts: build the int array, then cast.
            base = pa.int32() if typ == pa.date32() else pa.int64()
            arrays.append(pa.array(col, type=base).cast(typ))
            names.append(name)
            continue
        try:
            arrays.append(pa.array(col, type=typ))
        except (pa.ArrowInvalid, pa.ArrowTypeError) as e:
            if exact:
                # #577: the declared type holds every value; a failure here
                # is a defect, never a silent string column.
                # #990: no pyarrow text: it can quote the value.
                raise ValueError("smartwire_arrow: column %r NUMERIC(%d,%d): a value does"
                                 " not fit this type" % (name, column[2], column[3])) from None
            # No declared size (a driver before #577): a value that does not
            # fit decimal128(38,10) gives a string column, not a lost query.
            arrays.append(pa.array([None if v is None else str(v) for v in col],
                                   type=pa.string()))
        names.append(name)
    return pa.table(arrays, names=names)


def fetch_arrow(*, host: str, database: str, user: str, password: str,
                sql: str, params: Optional[Sequence] = None,
                port: int = 5480, security_level: int = 0,
                char_varchar_encoding: str = "latin9",
                **connect_opts) -> pa.Table:
    """Async-safe fetch: use this from inside an existing event loop by
    awaiting fetch_arrow_async instead. char_varchar_encoding and
    connect_opts: see _fetch."""
    columns, rows = asyncio.run(
        _fetch(host, database, user, password, sql, params, port, security_level,
               char_varchar_encoding, **connect_opts))
    return _to_table(columns, rows)


async def fetch_arrow_async(*, host: str, database: str, user: str,
                            password: str, sql: str,
                            params: Optional[Sequence] = None,
                            port: int = 5480,
                            security_level: int = 0,
                            char_varchar_encoding: str = "latin9",
                            **connect_opts) -> pa.Table:
    """Await this from within an async application (FastAPI etc.).
    char_varchar_encoding and connect_opts: see _fetch."""
    columns, rows = await _fetch(host, database, user, password, sql, params,
                                 port, security_level, char_varchar_encoding,
                                 **connect_opts)
    return _to_table(columns, rows)


# Public synonym — the natural verb for the common case.
to_arrow = fetch_arrow


def to_polars(table: pa.Table):
    """Convert a pyarrow.Table to a Polars DataFrame (zero-copy where Polars
    allows). Requires the `polars` package."""
    import polars as pl
    return pl.from_arrow(table)


def register_duckdb(con, name: str, table: pa.Table) -> None:
    """Register an Arrow table into a DuckDB connection under `name`, so it
    can be queried with DuckDB SQL. Arrow ⇄ DuckDB is zero-copy."""
    con.register(name, table)


def query_duckdb(duck_sql: str, *, host: str, database: str, user: str,
                 password: str, source: str, name: str = "nz",
                 params: Optional[Sequence] = None, port: int = 5480,
                 security_level: int = 0, char_varchar_encoding: str = "latin9",
                 **connect_opts):
    """One-shot convenience: pull `source` from Netezza into Arrow, register
    it in a fresh in-memory DuckDB connection as `name`, run `duck_sql`
    against it, and return the DuckDB result relation. Lets a data engineer
    query Netezza data with DuckDB's engine locally, bypassing row-by-row
    client fetching."""
    import duckdb
    table = to_arrow(host=host, database=database, user=user, password=password,
                     sql=source, params=params, port=port,
                     security_level=security_level,
                     char_varchar_encoding=char_varchar_encoding, **connect_opts)
    con = duckdb.connect()
    register_duckdb(con, name, table)
    return con.execute(duck_sql)


async def connect(**kwargs):
    """Passthrough to smartwire_async.connect() for callers that want the raw
    async driver alongside the Arrow helpers."""
    return await smartwire_async.connect(**kwargs)


# #990: the fast unload through a transient external table. Imported last:
# _unload reads the type map above.
from ._unload import (unload_arrow, unload_arrow_async, unload_parquet,  # noqa: E402
                      unload_parquet_async)
# #990: the result as record batches over conn.stream(), in bounded memory.
from ._stream import ArrowBatchStream, stream_arrow, stream_arrow_async  # noqa: E402
