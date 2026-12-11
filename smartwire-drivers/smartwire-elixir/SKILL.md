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
- (#1003) NCHAR, NVARCHAR, JSON* and text rows are strict UTF-8 (22021).
- Ported from the fully-debugged reference drivers — passed the full live
  E2E on the first run.
- **hex.pm publication is GATED** — nothing outside our GitHub until the
  user explicitly says. The blog says "coming soon".
- **Kerberos honestly unavailable** (2026-07-29 audit): calling
  `gss_init_sec_context()` from the BEAM needs a NIF or a Port, both of
  which require a C compiler and a build step — exactly the dependency
  `deps: []` + OTP-stdlib-only is built to avoid. See README.md's
  "Kerberos" section for the two workarounds (password auth; a
  Kerberos-capable driver).

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256):
- Both result formats (PG 'D' + dbos 'X'/'Y' full type matrix via binary
  pattern matching; numeric ≤38 via Elixir bignums; LATIN9 char/varchar
  by default, `char_varchar_encoding:` latin1 or utf8 (#954);
  UTF-8 n-types); error-drain on 'E'.
- Injection-safe `?` params (hostile input inert); real update counts.
- External tables both directions + .nzlog/.nzbad; NUL-in-path handled.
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
