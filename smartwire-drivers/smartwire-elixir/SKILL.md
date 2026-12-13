---
name: smartwire-elixir
description: Smart Associates pure-Elixir driver for IBM® Netezza® (NPS) — OTP stdlib only, no hex deps, no NIFs, no ODBC. Use when building/continuing the Elixir driver or connecting Elixir/Phoenix services to Netezza. Driver #6 of the native-drivers program; announces as ODBC (the universal client type).
---
# Netezza Elixir Driver (Smart Associates) — `:smart_wire`

Driver #6 of the native-drivers program. Pure Elixir on the OTP standard
library (`:gen_tcp`, `:crypto`, `:ssl`) — zero hex dependencies, no NIFs,
builds fully offline. Functional API: the connection is a plain struct used
from one process at a time (wrap in your own GenServer/pool for sharing).

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type.** One code path for
  NPS 7 + NPS 11; `REMOTESOURCE 'odbc'` in external-table SQL.
- API: `SmartWire.connect/1` → `SmartWire.query/2` (`%SmartWire.Result{columns,
  rows, update_count}`, values `String | nil`), `query_params/3`
  (injection-safe `?`), `execute/2` (count), `close/1`. Errors are
  `{:error, message}` with the server's text verbatim.
- (#987) Optional DBConnection layer: `SmartWire.Protocol` (behaviour),
  `SmartWire.Query`, `SmartWire.DB` (pool, transactions, streams) and
  `SmartWire.Types` (typed values). It compiles only when the application
  adds `db_connection`; NUMERIC needs `decimal` >= 3.2.1. The core keeps
  `deps` optional-only. A session-changing statement closes the pooled
  session; each statement runs in its own process (#188).
- (#1024) First session statement: `set client_version = 'Release 12.0.5.0'`.
- (#1003) NCHAR, NVARCHAR and text rows are strict UTF-8 (22021).
- (#1063) JSON, JSONB and JSONPATH decode as UTF-8 and then LATIN9
  (`json_encoding`: auto, utf8, latin9). In auto there is never a 22021.
- (#1068) No cancel request goes out after the complete answer is read.
  After a cancel in a transaction the driver looks for a late server error
  before the next statement; a COMMIT after a late abort is SQLSTATE 40000.
- (#1073) Session settings come from `priv/session-settings.json` (a copy of
  the shared catalog), the machine file, the user file, the environment and
  `session:`. `query_timeout` cancels at its moment. A result has `notices`.
- (#1039) `SmartWire.Catalog` reads every catalog query and DDL rule from
  `priv/catalog-queries.json` (a copy of the shared file). No catalog SQL
  in code. A failed read raises. Also the lists `table_sizes`, `sessions`,
  `running_queries`, `query_history`, `users`, `groups`, `group_members`,
  `functions`, `aggregates`, `objects`, `plain_views`, `external_table/2`,
  `ddl(conn, :external_table, ...)` and `export_ddl(conn, "SCHEMA",
  database: nil, objects: nil)` (the DDL of a schema in file order; a missing
  schema or a refused object raises and names it).
- Ported from the fully-debugged reference drivers — passed the full live
  E2E on the first run.
- **hex.pm publication is GATED** — nothing outside our GitHub until the
  user explicitly says. The blog says "coming soon".
- (#1072) **Kerberos** (`kerberos: true`) runs through a helper program
  (`c_src/smartwire_gss_helper.c`, a Port) on the system GSSAPI. Mutual
  authentication is required, and the driver never sends a password with
  `kerberos: true`. The core driver still has no NIF and no hex
  dependency; only the Kerberos login needs the compiled helper. Linux and
  macOS only. No connect option names the helper.

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256):
- Both result formats (PG 'D' + dbos 'X'/'Y' full type matrix via binary
  pattern matching; numeric ≤38 via Elixir bignums; LATIN9 char/varchar
  by default, `char_varchar_encoding:` latin1 or utf8 (#954);
  UTF-8 n-types); error-drain on 'E'.
- Injection-safe `?` params (hostile input inert); real update counts.
- Catalog names (section 5.1): a named catalog function folds a plain name
  and a LIKE pattern with the `identifier_case` of the server (`admin` finds
  ADMIN; per character, so `straße` stays `STRAßE`); a double-quoted name
  keeps its case; `Catalog.fold_name/2` is the one fold function.
  `Catalog.fetch/3` does not fold. `Catalog.keys/2` of a missing table raises.
- DDL render hardening (#944): a `;` outside a literal, text that does not
  end, a trailing `--` comment and `END_PROC` in a body are refused. NPS
  nests `/* */` and ends `--` at `\r` or `\n`: all scanners follow it.
- Section 6: `SmartWire.transaction/2`, `connect(on_connect: fun)`,
  `Result.command_tag`, `SmartWire.callproc/3`. No cursor, no own pool.
- External tables both directions + .nzlog/.nzbad; NUL-in-path handled.
- Bulk load (section 7): `load_rows/4` and `load_csv/4`, one external-table
  INSERT from a private file (0700 directory, 0600 file, always deleted);
  rules from `priv/bulk-load.json`; `max_errors` 0 by default, every bad row
  named, never a field value; the load guard serves only the load file and
  takes logs only for its directory (also on Windows: `\\?\` prefix
  stripped before the check); a parser abort fails the statement.
- TLS security_level 2/3 via `:ssl`. TWO OTP gotchas solved: (1)
  `Application.ensure_all_started(:ssl)` needed in plain-script runs
  (:ssl_not_started); (2) NPS 7 answers OTP 26's default ClientHello with
  handshake_failure — must offer `:ssl.cipher_suites(:all, ...)` explicitly.
  Since #179 `versions:` is [tlsv1.3/1.2] and RC4, DES, 3DES and MD5 suites
  are removed. A TLS 1.0-only server fails with "set enable_tls_v12 = true in
  postgresql.conf (NPS 7.x) and restart". Both gens, both levels.
  TLS 1.3 is offered since #134; both lab appliances still pick TLS 1.2.

## Test
```bash
elixir test/live_e2e.exs   # full live matrix, both gens
elixir test/tls_e2e.exs    # TLS live, both gens
mix compile                # library build
```

## Acceptance bar (met)
Connect + query + params on NPS 7.2 AND 11.2; multilingual round-trip incl.
LATIN9; external tables both gens; injection-safe params; TLS. Lab: the NPS 7.2 lab appliance / the NPS 11.2 lab appliance, DEVELOPMENT, the lab admin login (local config only); clean up
elixir_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
