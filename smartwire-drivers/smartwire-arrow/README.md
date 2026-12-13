# smartwire-arrow - Apache Arrow / Polars / DuckDB for IBM® Netezza®

Modern analytics is columnar; fetching Netezza row-by-row through a DB-API
cursor is a serialisation tax on every dataframe pipeline. **smartwire-arrow**
pulls a query straight into Apache Arrow memory, correctly typed, so it
drops into the columnar stack with no per-row Python objects in the way.

Built on `smartwire_async` (our pure-stdlib async driver - no ODBC). Verified
live against **NPS 7.2** and **NPS 11.2**.

## Install

```bash
pip install smartwire-arrow
pip install "smartwire-arrow[polars,duckdb]"   # optional extras
```

pip also installs `smartwire-async` (the driver) and `pyarrow`. To install
from a checkout instead, run this command from the `smartwire-drivers`
folder of the repository:

```bash
pip install ./smartwire-python-async ./smartwire-arrow
```

If `smartwire_async` is missing, `import smartwire_arrow` raises an
`ImportError` that names it and shows the install command.

## Quick start

```python
import smartwire_arrow as na

creds = dict(host="nps", database="DEV", user="admin", password="secret")

# → pyarrow.Table, typed per column (int/decimal/bool/date/timestamp/str)
tbl = na.to_arrow(sql="SELECT id, region, amt FROM sales", **creds)

# → Polars DataFrame (zero-copy from Arrow)
df = na.to_polars(tbl)

# query Netezza data with DuckDB's engine, in-process:
rel = na.query_duckdb(
    "SELECT region, sum(amt) FROM nz GROUP BY region",
    source="SELECT region, amt FROM sales", **creds)
print(rel.fetchall())
```

Inside an async app (FastAPI etc.) use `await na.fetch_arrow_async(...)`.

## What it maps

| Netezza type | Arrow type |
|---|---|
| byteint | int8 |
| smallint/int/bigint | int16 / int32 / int64 |
| varbinary, binary | binary (bytes) |
| real / double | float32 / float64 |
| numeric | decimal128 (exact) |
| boolean | bool |
| date / timestamp | date32 / timestamp(us) |
| char/varchar/nchar/nvarchar/time | utf8 (lossless text) |

BC dates and timestamps keep their exact value: date32 and timestamp(us)
are counts from 1970-01-01 in the proleptic Gregorian calendar, so a
negative count before year 1 is valid. Python `datetime` cannot hold
them, so `to_pylist()` on such a column raises; use the Arrow, Polars or
DuckDB value instead. A value that cannot be parsed raises `ValueError`
with the column name; the read never returns a partial table.

SQL NULL becomes Arrow null in every column. Column names come through as
the appliance reports them.

## Behaviour changes in 0.2.9 (#443)

TIMESTAMP columns map to `timestamp[us]`, whether the server reports type OID
1114 or 1184. DATE and TIMESTAMP values go through epoch counts, so a BC value
is exact in `date32` and `timestamp[us]`. Before, a TIMESTAMP with OID 1184 was
not mapped and a BC date was wrong.

## API reference

`smartwire_arrow.__all__` lists `to_arrow`, `to_polars`, `register_duckdb`,
`query_duckdb`, `connect` and `fetch_arrow`. The module also has
`fetch_arrow_async`, which this README documents because it is the async entry
point. Every function takes keyword arguments only, except `to_polars` and
`register_duckdb`. For the type rules, see [What it maps](#what-it-maps).

### Connection options

`to_arrow`, `fetch_arrow`, `fetch_arrow_async` and `query_duckdb` take these
connection options.

| Name | Type | Default | Purpose |
|---|---|---|---|
| `host` | `str` | required | Netezza host name. |
| `database` | `str` | required | Database to connect to. |
| `user` | `str` | required | User name. |
| `password` | `str` | required | Password. |
| `port` | `int` | `5480` | Appliance port. |
| `security_level` | `int` | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. Other values raise `SmartWireError`. |
| `char_varchar_encoding` | `str` | `"latin9"` | The encoding of the stored bytes of `CHAR` and `VARCHAR` columns: `"latin9"`, `"latin1"` or `"utf8"`. See below. |
| `**connect_opts` | keywords | none | Passed unchanged to `smartwire_async.connect`. |

`**connect_opts` accepts the other options of `smartwire_async.connect`. The
main ones, with their defaults in `smartwire_async`:

| Name | Type | Default | Purpose |
|---|---|---|---|
| `kerberos` | `bool` | `False` | Log in with Kerberos. |
| `ssl_verify` | `str` | `"none"` | `"none"`, `"ca"` or `"full"`. |
| `ssl_root_cert` | `str` | `None` | PEM file with the appliance certificate or its CA. |
| `local_data_dir` | `str` | `None` | Local directory for external-table data. |
| `require_forward_secrecy` | `bool` | `False` | Accept only forward-secret TLS suites. |
| `tcp_keepalive` | `bool` | `True` | Turn TCP keepalive on. |
| `tcp_keepalive_idle` | `int` | `60` | Seconds of idle time before the first probe. |
| `tcp_keepalive_interval` | `int` | `15` | Seconds between probes. |
| `tcp_keepalive_count` | `int` | `4` | Failed probes before the connection drops. |
| `drain_timeout` | `float` | `60.0` | Seconds to wait when the driver drains a result. |

`char_varchar_encoding` (#958): Netezza stores `CHAR` and `VARCHAR` as
LATIN9 bytes. Some sites store LATIN1 or UTF-8 bytes in these columns. Set
this option to the encoding of the stored bytes, and the string columns of
the table read correctly. `NCHAR` and `NVARCHAR` are always UTF-8. The case
does not matter, and the spellings `latin-9`, `iso-8859-15`, `latin`,
`iso-8859-1` and `utf-8` also work. An unknown value raises `SmartWireError`
before any network I/O. With `"utf8"`, bytes that are not valid UTF-8 raise
`SmartWireError` with the column name.

```python
tbl = na.to_arrow(host="nps", database="DEV", user="admin", password="secret",
                  sql="SELECT name FROM customers", char_varchar_encoding="utf8")
```

`text_values` is always set to `True` by this package, because the type
mapping reads the text form of each value. A value that you pass for it is
replaced. For the full option list, see the `smartwire_async.connect`
docstring.

### Fetch functions

| Signature | Returns | Purpose |
|---|---|---|
| `fetch_arrow(*, host, database, user, password, sql, params=None, port=5480, security_level=0, char_varchar_encoding="latin9", **connect_opts)` | `pyarrow.Table` | Open a connection, run `sql`, close the connection, return the typed table. Uses `asyncio.run`. |
| `to_arrow(...)` | `pyarrow.Table` | Same object as `fetch_arrow`. |
| `async fetch_arrow_async(*, host, database, user, password, sql, params=None, port=5480, security_level=0, char_varchar_encoding="latin9", **connect_opts)` | `pyarrow.Table` | Same as `fetch_arrow`, for use inside a running event loop. |

`sql` is the query text. `params` is a sequence of bound values. When
`params` is `None` or empty, the driver runs `sql` without binding.

Errors:

- `fetch_arrow` raises `RuntimeError` when you call it inside a running event
  loop (`asyncio.run` refuses). Use `fetch_arrow_async` there.
- A value that cannot be parsed raises `ValueError` with the column name and
  type OID. The call never returns a partial table.
- A `NUMERIC(p,s)` column maps to `decimal128(p,s)`. A failure to fit raises
  `ValueError`. Without a declared size, the default is `decimal128(38,10)`,
  and a value that does not fit gives a string column.

```python
tbl = na.to_arrow(host="nps", database="DEV", user="admin", password="secret",
                  sql="SELECT id, amt FROM sales WHERE region = ?",
                  params=["EMEA"])
```

### Stream functions (#990)

`fetch_arrow` keeps every row in memory before it builds the table. The
stream functions read the rows through `smartwire_async` `conn.stream()`
(#816) and give one `RecordBatch` for each `batch_rows` rows. At most one
batch of Python rows and the buffer of the driver (three `fetch_size`
batches) are in memory at one time. The types are the types of `to_arrow`.

| Signature | Returns | Purpose |
|---|---|---|
| `stream_arrow(*, host, database, user, password, sql, params=None, port=5480, security_level=0, char_varchar_encoding="latin9", batch_rows=10000, fetch_size=1000, timeout=None, **connect_opts)` | `pyarrow.RecordBatchReader` | Run ONE SELECT and read its rows as the caller reads the batches. Runs its own event loop: inside a running loop it raises `RuntimeError`. |
| `stream_arrow_async(...)` | `ArrowBatchStream` | The same for an async application: `async with stream_arrow_async(...) as s: async for batch in s`. `s.schema` is the Arrow schema. |

Rules:

- The row order is the order of `sql`, so an `ORDER BY` stays.
- `timeout` goes to `conn.stream()`: the driver cancels the statement when
  the server is slower than that, and raises `SmartWireError` (57014).
- An early end (`del reader`, a `break` and the end of `async with`, or
  `await s.aclose()`) reads the rest of the answer and drops it, with no
  cancel request. Then the connection closes. pyarrow keeps the batch
  source until the reader object goes, so `reader.close()` alone does not
  end the stream: drop the reader.
- A NUMERIC value that does not fit its Arrow type raises `ValueError`
  with the column name. A stream never changes a column type.

```python
reader = na.stream_arrow(host="nps", database="DEV", user="admin", password="secret",
                         sql="SELECT * FROM sales ORDER BY id", batch_rows=50000)
for batch in reader:
    handle(batch)
```

### Unload functions (#990)

An unload lets the appliance write the rows through a transient external
table (`REMOTESOURCE 'odbc'`) to a file in a private temp directory.
pyarrow parses the file in C++, so no Python object is made for each value.
The types are the types of `to_arrow`.

| Signature | Returns | Purpose |
|---|---|---|
| `unload_arrow(*, host, database, user, password, sql, params=None, port=5480, security_level=0, char_varchar_encoding="latin9", allow_float_rounding=False, **connect_opts)` | `pyarrow.Table` | Unload `sql` and return the typed table. Uses `asyncio.run`. |
| `async unload_arrow_async(...)` | `pyarrow.Table` | Same as `unload_arrow`, for use inside a running event loop. The file parse runs in a thread. |
| `unload_parquet(path, *, ..., overwrite=False, parquet_options=None, **connect_opts)` | `int` | Unload `sql` into the Parquet file `path` and return the row count. The batches go to the writer one by one, so the memory use does not grow with the row count. |
| `async unload_parquet_async(path, *, ...)` | `int` | Same as `unload_parquet`, for use inside a running event loop. |

Rules:

- The server reports the row count of the unload. When the file holds
  another number of rows, the call raises `SmartWireError`.
- A failed unload raises the server error. The temp directory is removed in
  every case. When you set `local_data_dir`, the temp directory goes below
  it; otherwise the driver gets the temp directory as `local_data_dir`.
- `unload_parquet` writes to a `.part` file next to `path` and moves it to
  `path` only after the row counts agree. A failure leaves no file. An
  existing `path` raises `FileExistsError` unless `overwrite=True`.
  `parquet_options` go to `pyarrow.parquet.ParquetWriter`, for example
  `{"compression": "zstd"}`.
- Each text and binary column gets a NULL indicator column in the unload.
  NPS writes a NULL and the string `'NULL'` in forms that pyarrow cannot
  tell apart, so the indicator decides.

Limits, measured on NPS 7.2 and NPS 11.2:

- A top-level `ORDER BY` raises `ValueError`: the wrapping `SELECT` does
  not keep the order. Sort the result with `Table.sort_by()`.
- A `REAL` or `DOUBLE PRECISION` column raises `ValueError` before the
  unload. NPS writes `DOUBLE PRECISION` with 15 and `REAL` with 6
  significant digits in an external table. Pass `allow_float_rounding=True`
  to accept that, or cast the column to `NUMERIC` in `sql`.
- A BC `DATE` or `TIMESTAMP` raises `ValueError` with the column name: NPS
  writes the year as NUL bytes. Use `to_arrow` for BC values.
- `CHAR(n)` and `NCHAR(n)` come back padded to `n` characters, `TIME`,
  `TIME WITH TIME ZONE` and `INTERVAL` in the text form of `to_arrow`.

```python
tbl = na.unload_arrow(host="nps", database="DEV", user="admin", password="secret",
                      sql="SELECT id, amt FROM sales WHERE region = ?",
                      params=["EMEA"]).sort_by("ID")
rows = na.unload_parquet("/data/sales.parquet", host="nps", database="DEV",
                         user="admin", password="secret", sql="SELECT * FROM sales",
                         parquet_options={"compression": "zstd"})
```

### Converters

| Signature | Returns | Purpose |
|---|---|---|
| `to_polars(table)` | `polars.DataFrame` | Calls `polars.from_arrow`. Needs the `polars` package, else `ImportError`. |
| `register_duckdb(con, name, table)` | `None` | Register `table` in the DuckDB connection `con` under `name`. |
| `query_duckdb(duck_sql, *, host, database, user, password, source, name="nz", params=None, port=5480, security_level=0, char_varchar_encoding="latin9", **connect_opts)` | DuckDB relation | Fetch `source` from Netezza, register it as `name` in a new in-memory DuckDB connection, run `duck_sql`, return the result. Needs the `duckdb` package, else `ImportError`. |
| `async connect(**kwargs)` | `smartwire_async.Connection` | Pass-through to `smartwire_async.connect`, for the raw async driver. |

```python
import duckdb
con = duckdb.connect()
na.register_duckdb(con, "sales", tbl)
con.execute("SELECT region, sum(amt) FROM sales GROUP BY 1").fetchall()
```

`__version__` is `"0.3.30"`, the version of smartwire-async.

## Scope

`query_duckdb` gives you DuckDB SQL over Netezza data today by registering
the Arrow table (Arrow⇄DuckDB is zero-copy). A full native DuckDB C++
scanner extension - speaking the wire protocol from inside DuckDB - is on
our roadmap; this covers the same practical need with far less to install.

Polars is an optional extra; the Arrow→Polars bridge is `pl.from_arrow`.

PyPI: [smartwire-arrow](https://pypi.org/project/smartwire-arrow/).

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
