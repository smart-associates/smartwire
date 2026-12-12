---
name: smartwire-arrow
description: Apache Arrow / Polars / DuckDB integration for IBM® Netezza® — materialise query results into columnar memory and register into DuckDB for in-process SQL. Use for dataframe/OLAP pipelines. Phase-2 item built on smartwire_async; announces as ODBC (the universal client type) via that driver.
---
# smartwire-arrow (Smart Associates) — Arrow/Polars/DuckDB for Netezza

Phase-2 analytics integration. Pulls a Netezza query straight into Apache
Arrow columnar memory (typed per column), then:
- `to_arrow(...)` → `pyarrow.Table`
- `to_polars(table)` → Polars DataFrame (zero-copy from Arrow)
- `register_duckdb(con, name, table)` / `query_duckdb(...)` → query Netezza
  data with DuckDB's engine in-process (Arrow⇄DuckDB is zero-copy)

Transport is smartwire_async (our async-native pure-stdlib driver); this package
adds only the Arrow typing layer. No ODBC.

## Design decisions (locked)
- Types mapped from PG-style OIDs: int2/4/8→int16/32/64, float4/8→
  float32/64, numeric→decimal128(38,10) (falls back to string column if a
  value exceeds the scale — future: derive scale from atttypmod), bool→
  bool, date→date32, timestamp→timestamp(us); TIME + all char types→utf8
  (lossless text). Column names preserved as the server reports them
  (upper-case for unquoted identifiers).
- SQL NULL → Arrow null everywhere (verified with a NULL numeric).
- `to_arrow` uses asyncio.run; `fetch_arrow_async` for inside an existing
  loop (FastAPI).
- **The full native DuckDB C++ scanner extension remains roadmap** — this
  delivers the same practical outcome (query Netezza in DuckDB) via
  Arrow registration, which is testable and dependency-light.
- PyPI publication: the tag `py-vasync-X.Y.Z` publishes smartwire-async,
  smartwire-arrow and smartwire-singer together through
  `.github/workflows/pypi-publish.yml`, after the owner approves. The
  three packages have one version.

## Status — COMPLETE & live-tested (2026-07-22)
Both the NPS 7.2 lab appliance (NPS 7.2) and the NPS 11.2 lab appliance (NPS 11.2): typed
Arrow materialisation (int32/decimal128/bool/date32, NULL numeric), and a
DuckDB GROUP BY aggregation over Netezza data (EMEA sum=300.75/n=2,
APAC sum=50.00/n=2 with NULL excluded). NOTE: Polars API is provided
(`to_polars`) but Polars itself could not run in THIS lab (its wheel needs
AVX2; CPU lacks it — Illegal instruction) — the Arrow→Polars bridge is
`pl.from_arrow`, exercised wherever Polars imports.

## Test
```bash
python3 test/live_e2e.py   # Arrow typing + DuckDB aggregation, both gens
```

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
