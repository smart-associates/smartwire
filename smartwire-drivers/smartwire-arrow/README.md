# smartwire-arrow - Apache Arrow / Polars / DuckDB for IBM® Netezza®

Modern analytics is columnar; fetching Netezza row-by-row through a DB-API
cursor is a serialisation tax on every dataframe pipeline. **smartwire-arrow**
pulls a query straight into Apache Arrow memory, correctly typed, so it
drops into the columnar stack with no per-row Python objects in the way.

Built on `smartwire_async` (our pure-stdlib async driver - no ODBC). Verified
live against **NPS 7.2** and **NPS 11.2**.

## Install

`smartwire_async` is not on PyPI, so `pip` does not fetch it as a dependency.
Install it first, then smartwire-arrow. Run both commands from the
`smartwire-drivers` folder of the repository:

```bash
pip install ./smartwire-python-async ./smartwire-arrow
pip install ./smartwire-arrow[polars,duckdb]   # optional extras
```

If `smartwire_async` is missing, `import smartwire_arrow` raises an
`ImportError` that names it and shows this command.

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

## Scope

`query_duckdb` gives you DuckDB SQL over Netezza data today by registering
the Arrow table (Arrow⇄DuckDB is zero-copy). A full native DuckDB C++
scanner extension - speaking the wire protocol from inside DuckDB - is on
our roadmap; this covers the same practical need with far less to install.

Polars is an optional extra; the Arrow→Polars bridge is `pl.from_arrow`.

PyPI publication coming soon.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
