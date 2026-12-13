---
name: smartwire-ruby
description: Smart Associates pure-Ruby driver for IBM® Netezza® (NPS) — stdlib only, no gems, no ODBC. Use when building/continuing the Ruby driver or connecting Ruby/Rails services to Netezza. Driver #5 of the native-drivers program; announces as ODBC (the universal client type).
---
# Netezza Ruby Driver (Smart Associates) — `smartwire.rb`

Driver #5 of the native-drivers program. Single-file pure-Ruby driver using
ONLY the standard library (socket, digest, base64, openssl) — no gems, no
ODBC, no native client packages. `require 'smartwire'` and connect.

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type.** One code path for
  NPS 7 + NPS 11; `REMOTESOURCE 'odbc'` in external-table SQL.
- API: `SmartWire::Client.connect(host:, database:, user:, password:,
  port: 5480, security_level: 0)` → `#query` (Result: columns + rows of
  Strings, nil = NULL), `#query_params` (injection-safe `?`), `#do`
  (affected-row count), `#close`.
- Ported from the fully-debugged JDBC/Rust/.NET/Perl references — passed the
  full live E2E on the first run.
- **RubyGems publication is GATED** — nothing outside our GitHub until the
  user explicitly says. The blog says "coming soon".

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256):
- Both result formats (PG 'D' + dbos 'X'/'Y' full type matrix; numeric ≤38
  via Ruby bignums; char/varchar decode by char_varchar_encoding, default
  LATIN9 (#950); UTF-8 n-types; JSON types UTF-8 else LATIN9, option
  json_encoding (#1063)); error-drain on 'E'.
- Catalog API and DDL reconstruction: client.catalog (lib/smartwire/catalog.rb,
  #1017). Every query is a row of lib/smartwire/catalog-queries.json (a
  byte-equal copy of smartwire-drivers/catalog-queries.json): no catalog SQL
  in the code. Also table_sizes, sessions, running_queries, query_history,
  users, groups, group_members, functions, aggregates, objects, plain_views,
  external_table, ddl(:external_table, ...) and export_ddl(schema,
  database:, objects:) (the order comes from ddl.export in the file; a
  missing schema raises ObjectNotFoundError; functions, aggregates,
  libraries and materialized views are not exported).
- Names (contract 5.1): every named catalog function folds a plain name and a
  plain LIKE pattern to the identifier_case of the server (read once for each
  connection): cat.tables(schema: 'admin') lists ADMIN. A name in double
  quotes keeps its case ('"MixedCase"'). Catalog#query does not fold. One
  fold function: Catalog.fold_name(doc, case, text). A NULL in a literal or
  ident placeholder raises. Raw catalog text is checked (#944): a ';' outside
  a literal, text that does not end, a trailing -- comment and END_PROC in a
  body are refused. NPS nests /* */ comments: every SQL scanner counts the
  depth.
- Bulk load (CATALOG-AND-LOAD.md section 7, batch B2): Client#load_rows and
  Client#load_csv (lib/smartwire/load.rb). One external-table INSERT from a
  private file in a new work directory (0700, file 0600), deleted after the
  answer is read to its end. Every rule is a row of lib/smartwire/bulk-load.json
  (a byte-equal copy of smartwire-drivers/bulk-load.json). inserted comes from
  the command tag. MAXERRORS is max_errors + 1. BadRowsError only when the
  logged bad rows are more than max_errors. Own transaction under autocommit,
  never a commit in the caller's transaction. During the INSERT the driver
  serves only the helper file, refuses an unload and takes logs only into the
  work directory. No row value or server reason in a WARNING, INFO or
  exception text. A -- comment ends at CR or LF in every SQL scanner.
  identifier_case is kept on the Client, so every lease of a pool reads the
  value of its own session.
- Small API: Client#transaction refuses nesting and COMMIT or ROLLBACK
  inside; connect(on_connect:); Pool#stats (waits, timeouts, discarded,
  closed); Client#status_message (last command tag); Client#call_procedure.
- Injection-safe `?` params (hostile input inert); real update counts.
- External tables both directions + .nzlog/.nzbad; NUL-in-path handled.
- TLS security_level 2/3 via OpenSSL::SSL: TLS 1.2 minimum, @SECLEVEL=1,
  DEFAULT plus the static-RSA AES suites NPS 7.2 needs (#179). A TLS 1.0-only
  server fails with "set enable_tls_v12 = true in postgresql.conf (NPS 7.x)
  and restart". Both gens, both levels.

## Test
```bash
ruby test/live_e2e.rb   # full live matrix, both gens
ruby test/tls_e2e.rb    # TLS live, both gens
```

## Acceptance bar (met)
Connect + query + params on NPS 7.2 AND 11.2; multilingual round-trip incl.
LATIN9; external tables both gens; injection-safe params; TLS. Lab: the NPS 7.2 lab appliance / the NPS 11.2 lab appliance, DEVELOPMENT, the lab admin login (local config only); clean up
ruby_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
