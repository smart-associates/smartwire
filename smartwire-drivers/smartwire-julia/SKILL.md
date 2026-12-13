---
name: smartwire-julia
description: Smart Associates pure-Julia driver for IBM® Netezza® (NPS) — stdlib only (Sockets/SHA/Base64), no registry packages, TLS via direct libssl ccall. Use when building/continuing the Julia driver or connecting Julia analytics to Netezza. Driver #8 of the native-drivers program; announces as ODBC (the universal client type).
---
# Netezza Julia Driver (Smart Associates) — `SmartWire.jl`

Driver #8 of the native-drivers program (the LAST of the original eight).
Pure Julia on the standard library: Sockets + SHA (sha256) + Base64. MD5
(absent from Julia's SHA stdlib) is implemented in-file, RFC 1321
self-tested. TLS is a direct `@ccall "libssl"` — no MbedTLS.jl/OpenSSL.jl,
because the Julia package registry is often unreachable in enterprise
networks. No build step.

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type.** One code path for
  NPS 7 + NPS 11; `REMOTESOURCE 'odbc'` in external-table SQL.
- API: `SmartWire.connect(host=,database=,user=,password=[,port,security_level])`
  → `query` (Result: columns `(name,oid)`, rows of `String|missing`),
  `query_multi` (one Result per statement, #237),
  `query_params` (injection-safe `?`), `execute` (count), `close`.
- NUMERIC ≤38 digits decoded exactly via native `Int128` (the 4-word case
  fits precisely).
- **TLS via ccall gotchas** (this drove the design): take the raw fd from
  libuv with `uv_fileno`, `fcntl` it back to BLOCKING (libuv keeps fds
  non-blocking; SSL_read would spin on WANT_READ), then do ALL further I/O
  through SSL_read/SSL_write — never touch the TCPSocket again.
  SSL_CTX_set_security_level(0) accepts NPS 7's weak self-signed certs.
- Julia parse gotcha: a `?:` ternary cannot span lines with a comment
  before the `:` — use if/else.
- Registry publication: the package is ready for the Julia General registry
  (registration with subdir=smartwire-drivers/smartwire-julia). Only the
  coordinator posts the JuliaRegistrator comment. Never change the uuid in
  Project.toml: General keys the package by that uuid.

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256): both result formats (PG 'D' + dbos full
type matrix), error-drain on 'E', injection-safe params (hostile input
inert), real update counts, external tables both directions + log files,
TLS security_level 2/3 both gens both levels.

## Catalog and DDL export
`SmartWire.Catalog` (see README, "Catalog and DDL"). Each query and DDL rule is
data in `src/catalog-queries.json`.
```julia
Cat = SmartWire.Catalog
Cat.table_sizes(conn; schema="ADMIN")       # also: sessions, running_queries, query_history,
Cat.users(conn)                             # users, groups, group_members, functions, aggregates,
Cat.objects(conn; objtype="VIEW")           # objects, plain_views, external_table(conn, schema, name)
Cat.ddl(conn, "external_table", "ADMIN", "EXT")
Cat.export_ddl(conn, "ADMIN"; objects=["table", "view"])   # DDL of a schema, in run order
```
A missing schema or object throws. A refused object throws and is named.
Names read as in SQL: a plain name folds to the server's identifier_case
(`export_ddl(conn, "admin")` exports ADMIN), a name in double quotes keeps its
case (`"\"admin\""`). `Cat.fetch` does not fold. The DDL renderer refuses a `;`
outside a literal, text that does not end and `END_PROC` in a body.

## Transactions, on_connect, status
```julia
SmartWire.transaction(conn) do ... end          # COMMIT, ROLLBACK on an exception
SmartWire.connect(...; on_connect = c -> SmartWire.query(c, "SET ..."))
SmartWire.status_message(conn)                  # "INSERT 0 5"
```
A nested block, an open transaction and COMMIT or ROLLBACK text in the block
throw and send nothing. NPS comments nest; a `--` comment ends at CR or LF.

## Bulk load
```julia
SmartWire.load_rows(conn, "orders", [(1, "a"), (2, "b")]; columns=["id", "name"])
SmartWire.load_csv(conn, "sales", "/data/sales.csv"; header=true, max_errors=5)
```
One external-table INSERT from a private 0600 file in a 0700 work directory.
The rules are data in `src/bulk-load.json` (a byte-equal copy of
`smartwire-drivers/bulk-load.json`). `max_errors=0`: one bad row fails the
load (sqlstate 22000, `e.bad_rows`). Names fold as in the catalog. No field
value in messages or logs.

## Test
```bash
julia test/unit_tests.jl   # offline: MD5 vectors, dates, decimals
julia test/live_e2e.jl     # full live matrix, both gens
julia test/tls_e2e.jl      # TLS live, both gens
```

## Acceptance bar (met)
Connect + query + params on NPS 7.2 AND 11.2; multilingual round-trip incl.
LATIN9; external tables both gens; injection-safe params; TLS. Lab: the NPS 7.2 lab appliance / the NPS 11.2 lab appliance, DEVELOPMENT, the lab admin login (local config only); clean up
julia_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
