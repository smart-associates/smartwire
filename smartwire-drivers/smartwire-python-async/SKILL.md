---
name: smartwire-python-async
description: smartwire_async — Smart Associates async-native (asyncio) Python driver for IBM® Netezza®. Pure stdlib, zero deps, no threads (what asyncpg is to PostgreSQL). Use when connecting FastAPI/Quart/aiohttp services to Netezza or continuing the async driver. Phase-2 item #2; announces as ODBC (the universal client type).
---
# smartwire_async (Smart Associates) — async-native Python driver for Netezza

Phase-2 #2 of the native-drivers program. nzpy is PEP-249/synchronous — in
an async service every query burns a thread via run_in_executor. smartwire_async
implements the NPS wire protocol directly on asyncio streams: no threads,
no ODBC, ZERO dependencies (asyncio/hashlib/base64/ssl are stdlib),
Python ≥3.9.

## API
`await smartwire_async.connect(host=,database=,user=,password=[,port,
security_level,kerberos])` → `await conn.query(sql)` (Result: columns
[(name,oid)], rows of str|None, update_count), `await conn.query_params(sql,
[..])` (injection-safe `?`), `await conn.execute(sql)` (count),
`await conn.close()`. #156: `query()` runs ONE statement (multi-statement
SQL raises); `await conn.query_all(sql)` returns one Result per statement;
`Result.notices`/`conn.notices` hold server notices (EXPLAIN, SHOW);
`begin()`/`commit()`/`rollback()` and `async with conn.transaction():`;
after an error in a transaction only ROLLBACK runs (25P02), COMMIT rolls
back and raises (40000). Empty SQL raises and is not sent. One in-flight statement per connection — gather over
multiple connections for concurrency (asyncpg model).

## Kerberos (`kerberos=True`)
Authenticate from the caller's ticket cache instead of a password.
`_kerberos.py` holds the GSSAPI plumbing (ctypes against system
`libgssapi_krb5.so.2`/Heimdal `libgssapi.so.3` — never the `gssapi` PyPI
package, so this stays a zero-hard-dependency driver); the wire exchange
itself (`Connection._kerberos_sendauth` / `_kerberos_gss`) lives in
`__init__.py` next to the rest of the handshake. This driver announces
`CLIENT_TYPE_ODBC` (2), which the live auth-code matrix puts on the
**legacy `krb5_sendauth` exchange (code 2)** — not the GSS path (code 7,
also implemented, for a differently configured appliance). Two gotchas
ported byte-for-byte from the smartwire-c reference: the server's single
`0x00` ack byte between the two sendauth strings and the AP-REQ (skip it
and every later read desyncs by one byte), and the sendauth fields'
length-EXCLUSIVE framing vs. every other message's length-INCLUSIVE
framing on the same socket. Live-verified on NPS 7.2 with a
Kerberos-mapped user (`current_user` matches the ticket principal); no
Kerberos claim for NPS 11.2 (lab user there isn't Kerberos-mapped).

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type**; REMOTESOURCE
  'odbc' in external-table SQL.
- TLS upgrade mid-stream on Python 3.9: `loop.start_tls(transport,
  protocol, ctx)` then repoint `writer._transport`/`reader._transport`
  (StreamWriter.start_tls only exists from 3.11). ctx: CERT_NONE +
  `DEFAULT@SECLEVEL=0` ciphers for NPS 7's weak self-signed certs.
- External-table file I/O is plain blocking disk I/O between socket reads
  (same trade asyncpg makes for COPY).
- Ported from the debugged reference drivers — passed the full live E2E on
  the first run, with both generations exercised CONCURRENTLY via gather.
- PyPI publication: the tag `py-vasync-X.Y.Z` publishes smartwire-async,
  smartwire-arrow and smartwire-singer together through
  `.github/workflows/pypi-publish.yml`, after the owner approves. The
  three packages have one version.

## Status — COMPLETE & live-tested (2026-07-22)
Both the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2,
SHA-256), run concurrently on one event loop: full type matrix (D + dbos),
injection-safe params, update counts, external tables round-trip + log
files, TLS levels 2+3 (4 concurrent TLS sessions), error-drain on 'E'.

## Test
```bash
python3 test/live_e2e.py   # both gens CONCURRENTLY (asyncio.gather)
python3 test/tls_e2e.py    # 4 TLS combos concurrently
```

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

## Catalog extension and DDL export (CATALOG-AND-LOAD.md)

`smartwire_async.catalog` has these new coroutines. README.md, "Catalog
extension", has one example each.

- Lists: `table_sizes()`, `sessions()`, `running_queries()`,
  `query_history()`, `users()`, `groups()`, `group_members()`,
  `functions()`, `aggregates()`, `objects()`, `external_table()`.
- DDL of one object: `ddl_statements(conn, "external_table", name, schema)`.
- DDL of one schema: `await export_ddl(conn, schema, database=None,
  objects=None)`. It covers sequences, tables, external tables, views,
  procedures and synonyms only. It does not export functions, aggregates,
  libraries or materialized views.
- A schema that does not exist, an empty `objects` list and a refused object
  raise an error. No call returns an empty or partial answer for a failure.
- A user without ADMIN sees only some rows of the session, user and query
  history lists. That is a valid answer.

## Names, transactions and small API items (0.3.30, PR #1112)

- Names (CATALOG-AND-LOAD.md 5.1): a named catalog function folds a plain
  name and a plain LIKE pattern to the `identifier_case` of the server
  (`export_ddl(conn, "admin")` exports ADMIN). A name in double quotes keeps
  its case; `""` is one quote. `query()` does not fold. `catalog.fold_name`
  and `catalog.identifier_case` are the one fold of the driver; the bulk
  load uses them too.
- `async with conn.transaction()` refuses a nested block, an open or failed
  transaction, `commit()`, `rollback()` and COMMIT or ROLLBACK as SQL text
  inside it. A failed statement makes the end raise
  `TransactionRolledBackError`. A failed ROLLBACK after an error of the
  block is a WARNING.
- `connect(on_connect=)`, `conn.callproc()`, `Pool.stats()` and
  `RowStream.rownumber` exist. `Result.command_tag` is the status message.
- Every statement scanner counts the depth of nested `/* */` comments.
- A `--` comment ends at the first CR or LF in every scanner, as on NPS.
  The SET DATESTYLE guard uses the scanner, so a comment between the words
  does not hide the statement.

## Bulk load (0.3.30, CATALOG-AND-LOAD.md section 7)

`smartwire_async.load` has two coroutines. README.md, "Bulk load", has the
rules.

```python
from smartwire_async import load
res = await load.load_rows(conn, "orders", [(1, "a")], columns=["id", "name"])
res = await load.load_csv(conn, "orders", "/data/orders.csv", max_errors=5)
res.inserted, res.rejected, res.bad_rows
```

- One external-table INSERT from a private temporary file. `inserted` is
  from the command tag. `max_errors=0` fails the load on one bad row.
- No open transaction: CREATE and INSERT run in the helper's own
  transaction. An open transaction: the helper never commits.
- Names fold like SQL (`catalog.fold_name`). A plain name with a dot
  (`sales.orders`) is refused: use `schema=` or `'"a.b"'`. During the load
  the server can read only the helper's file and write logs only into its
  directory, also while the driver drains the answer after a cancel.
- `BadRowsError` only when the logged bad rows are more than `max_errors`.
  Another server error keeps its SQLSTATE and carries `bad_rows`.
- The rows, the CSV file and the temporary file are handled in a worker
  thread, so the event loop stays free. Pass `list(cursor)`, not a
  database cursor that works only in its own thread.
