---
name: smartwire-rust
description: Smart Associates pure-Rust driver for IBM® Netezza® (NPS) — zero dependencies, no ODBC, no C client libraries. Use when building/continuing the Rust driver or connecting Rust services/CLIs to Netezza. Driver #2 of the native-drivers program; implements the wire protocol in ../smartwire-drivers-program/PROTOCOL.md, announcing as ODBC (the universal client type).
---
# Netezza Rust Driver (Smart Associates) — crate `smartwire`

Driver #2 of the native-drivers program. Pure-Rust, **zero runtime
dependencies** (MD5/SHA-256 for the handshake are implemented in-crate, with
official test vectors), so it builds fully offline and produces static/musl
binaries for scratch containers. TLS is an optional `tls` cargo feature that
binds the system OpenSSL directly (~10 FFI functions, no crates).

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type.** One code path for
  NPS 7 and NPS 11; `REMOTESOURCE 'odbc'` in external-table SQL.
- **Ported from the fully-debugged JDBC driver** (../smartwire-jdbc)
  — every framing rule was verified there by raw wire capture, so this port
  passed its full live E2E on the first run.
- **Values are `Option<String>`** (None = SQL NULL), rendered by the dbos
  decoder exactly like the appliance's own text format; `Rows::column_index`
  for name lookup. No ORM ambitions — this is the honest wire layer.
- **crates.io publication is GATED** — nothing outside our GitHub until the
  user explicitly says. The blog says "coming soon".

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, CP_VERSION 3, MD5) and
the NPS 11.2 lab appliance (NPS 11.2, CP_VERSION 5, SHA-256):
- connect/auth/bootstrap; version negotiation walks 6 → server pick.
- `query()` — both result formats: PG-style 'D' rows AND dbos 'X'/'Y' tuples
  (full type matrix: int1/2/4/8, float4/8, numeric ≤38 digits via i128,
  bool, date/time/timestamp/interval/timetz, char/varchar LATIN9 (or LATIN1/UTF-8 via char_varchar_encoding, #947),
  nchar/nvarchar UTF-8, json/jsonb/jsonpath UTF-8 else LATIN9 (json_encoding, #1063)); error-drain on 'E' (connection stays usable).
- `execute()` — affected-row counts from command tags.
- `query_params()` — injection-safe `?` binding (quote doubling; hostile
  input round-trips as inert data; placeholders inside literals untouched).
- External tables both directions + `.nzlog`/`.nzbad` retrieval; NUL-in-path
  gotcha handled.
- TLS securityLevel 2/3 (`--features tls`): OpenSSL FFI, SSL_CTX security
  level 0 to accept NPS 7's weak self-signed certs. Both gens, both levels.
- Windows: no TLS. `upgrade_tls` takes a Unix fd (the connect passes -1 on
  Windows), so a session that negotiates TLS fails there. Use level 0 or 1.

## Build / test
```bash
cargo test                                  # unit tests incl. hash vectors
cargo test --features tls
cargo run --example live_e2e                # full live matrix, both gens
cargo run --features tls --example tls_e2e  # TLS live, both gens
```

## Catalog extension (CATALOG-AND-LOAD.md sections 3 to 5)
`conn.catalog()` has `table_sizes`, `sessions`, `running_queries`,
`query_history`, `users`, `groups`, `group_members`, `functions`,
`aggregates`, `objects`, `plain_views`, `external_table`,
`ddl_external_table` and `export_ddl(schema, database, objects)`. All SQL and
the export order are rows of `src/catalog-queries.json`; the code holds no
catalog SQL. Offline tests: `src/conn/tests/catalog_ext.rs`. Live check:
`cargo run --example catalog_ext_e2e` (objects `ICX_RUST_*`).

## Names and small API (batch B1)
A plain catalog name folds like SQL: `identifier_case` is read once for each connection, then `catalog::fold_name(case, name)` folds each plain name and LIKE pattern (`admin` finds `ADMIN`, `icx_straße` finds `ICX_STRAßE`). A double-quoted name keeps its case (`"\"admin\""`). `query()` does not fold. `keys()` of a missing table is an error. `Connection::status_message()`, `ConnectOpts::with_on_connect(f)` and the refusals of `transaction()` (nested, COMMIT or ROLLBACK SQL inside) are in the README. Block comments nest: every scanner uses `src/sqllex.rs`. Offline tests: `src/conn/tests/catalog_ext.rs` (names) and `src/conn/tests/small_api_b1.rs`. Live check: `cargo run --example names_b1_e2e` (objects `ICX_RUST_B1_*`).

## Bulk load and the CR rule (batch B2)
`Connection::load_rows`, `load_maps` and `load_csv` (and the same calls on `AsyncConnection`, through `interact`) load rows through one external-table INSERT. The code is `src/conn/load.rs`; every SQL text, option, type rule and CSV rule is a row of `src/bulk-load.json` (a byte-equal copy of `smartwire-drivers/bulk-load.json`). The patterns of the rules run on `src/minire.rs`, a small regex with no dependency. During the INSERT, `Connection::load_expect` lets the server read only the load file and write logs only into the private work directory; an unload is refused. `inserted` comes from the `INSERT 0 n` tag. Names go through `catalog::fold_name`; a plain name with a `.` is refused (the fourth load refusal). `conn::load::plain_path` strips the Windows `\\?\` prefix before a path goes into SQL, and the log of the load is built with `Path::join`. A refused log goes to `std::io::sink()`, which cannot fail before 'Z'. On Windows with `local_data_dir` set, the work directory is a subdirectory of it, and a write there by name is refused (GH #122); so the load keeps the directory open (`extopen::WorkDir`, no FILE_SHARE_DELETE) and creates the server log relative to that handle (`NtCreateFile` with `RootDirectory`). A parser abort ('x') no longer closes the connection: the reader reads on to 'Z'. Every scanner ends a `--` comment at the first CR or LF (`sqllex::line_comment_end`). Offline tests: `src/conn/tests/bulk_load_b2.rs` and `src/conn/tests/line_end_b2.rs`. Live check: `cargo run --example bulk_load_b2_e2e` (objects `ICX_RUST_B2_*`).

## Layout
- `src/conn.rs` — protocol: handshake/auth/query/dbos/exttab (the core)
- `src/hash.rs` — in-crate MD5/SHA-256/base64 (RFC/FIPS test vectors)
- `src/latin9.rs` — CHAR/VARCHAR decoders: LATIN9 (8 substitutions over LATIN1), LATIN1, strict UTF-8 (#947)
- `src/tls.rs` — OpenSSL FFI (feature `tls`)
- `examples/live_e2e.rs`, `examples/tls_e2e.rs` — the live acceptance tests

## Acceptance bar (met)
Connect + query + params on NPS 7.2 AND NPS 11; multilingual round-trip
(incl. LATIN9 CHAR/VARCHAR); external tables both gens; injection-safe
params; TLS; container-safe (no OS user lookups, no C libs in core).
Lab: the NPS 7.2 lab appliance, the NPS 11.2 lab appliance; the lab admin login (local config only); clean up
rust_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
