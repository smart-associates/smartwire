# smartwire-arrow

`smartwire-arrow` reads query results from IBM Netezza Performance Server
(NPS) and IBM PureData System for Analytics straight into Apache Arrow,
with a type for each column, from Smart Associates. From Arrow, the data
goes to Polars and DuckDB with no copy. It runs on
[smartwire-async](https://pypi.org/project/smartwire-async/), which speaks
the NPS wire protocol directly: you need no ODBC driver and no vendor
client install.

- Python 3.9 or later. Import name: `smartwire_arrow`.
- Tested live on NPS 7.2 and NPS 11.2.
- Exact NUMERIC (decimal128), BC dates, binary columns, stream reads with
  flat memory, and fast unloads that pyarrow parses in C++.

## Install

```
pip install smartwire-arrow
pip install "smartwire-arrow[polars,duckdb]"   # optional extras
```

This also installs `smartwire-async` and `pyarrow`.

## Quick start

```python
import smartwire_arrow as na

creds = dict(host="nps-host", database="DEV", user="admin", password="secret")

tbl = na.to_arrow(sql="SELECT id, region, amt FROM sales", **creds)  # pyarrow.Table
df = na.to_polars(tbl)                                               # Polars DataFrame

rel = na.query_duckdb(
    "SELECT region, sum(amt) FROM nz GROUP BY region",
    source="SELECT region, amt FROM sales", **creds)
print(rel.fetchall())
```

In an async application, use `await na.fetch_arrow_async(...)`. For a large
result, `na.stream_arrow(...)` gives one `RecordBatch` at a time.

## Type mapping

| Netezza type | Arrow type |
|---|---|
| BYTEINT, SMALLINT, INTEGER, BIGINT | int8, int16, int32, int64 |
| REAL, DOUBLE PRECISION | float32, float64 |
| NUMERIC(p,s) | decimal128(p,s) |
| BOOLEAN | bool |
| DATE, TIMESTAMP | date32, timestamp(us) |
| CHAR, VARCHAR, NCHAR, NVARCHAR, TIME | utf8 |
| BINARY, VARBINARY | binary |

SQL NULL becomes an Arrow null. A value that cannot be converted raises
`ValueError` with the column name: a read never returns a partial table.

## Connection options

The functions take `host`, `database`, `user`, `password`, `port`
(default 5480), `security_level` and `char_varchar_encoding`. Every other
keyword goes to `smartwire_async.connect()`, for example `kerberos=True`
or `ssl_verify="full"`.

## Links

- Full documentation: [smartwire-arrow README](https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-arrow/README.md)
- Driver: [smartwire-async on PyPI](https://pypi.org/project/smartwire-async/)
- Source: [github.com/smart-associates/smartwire](https://github.com/smart-associates/smartwire)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)
- Smart Associates: [smart-associates.biz](https://smart-associates.biz)

## Licence

MIT. The full licence text is in the wheel.

IBM, Netezza and PureData are trademarks or registered trademarks of International Business Machines Corporation. The names are used only to describe compatibility. Not affiliated with or endorsed by IBM.
