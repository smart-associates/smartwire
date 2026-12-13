---
name: smartwire-c
description: smartwire — Smart Associates open-source C client library for IBM Netezza (the "libpq of Netezza"). Single .c/.h pair, no ODBC/IBM binaries; OpenSSL only for TLS (-DSMARTWIRE_NO_TLS drops it). The FFI foundation for PHP/Lua/Nim/Wasm bindings. Phase-2 item #1 of the native-drivers program; announces as ODBC (the universal client type).
---
# smartwire (Smart Associates) — C client library for IBM® Netezza®

Phase-2 foundation of the native-drivers program: what libpq is to
PostgreSQL. ONE vendorable pair — `include/smartwire.h` + `src/smartwire.c` — that
speaks the NPS wire protocol natively. In-file MD5/SHA-256/base64 (the
`-DSMARTWIRE_NO_TLS` build has ZERO dependencies); TLS via system OpenSSL.
Intended both for direct C/C++ use and as the FFI base for PHP
(PDO_NETEZZA), Lua, Nim, legacy Python, and the WebAssembly build.

## API (see smartwire.h for full docs)
`smartwire_connect(host,port,db,user,pw,security_level,errbuf,errlen)` (or
`smartwire_connect_kerberos(host,port,db,user,security_level,errbuf,errlen)` — no
password, ambient kinit ticket; `host` must be the appliance FQDN, it is the SPN
host component) →
`smartwire_query` / `smartwire_query_params` (injection-safe `?`, NULL param = SQL NULL)
→ `smartwire_result` accessors (`smartwire_ncols/smartwire_nrows/smartwire_col_name/smartwire_col_oid/
smartwire_value` — UTF-8, NULL = SQL NULL) → `smartwire_result_free` / `smartwire_close`;
`smartwire_update_count`, `smartwire_error`. DDL/DML return an EMPTY result (0 cols),
NULL return = error (connection stays usable after server errors — the
library drains to ReadyForQuery).
(#153) `smartwire_query_multi` + `smartwire_next_result` return one result per
statement (`smartwire_query` returns the last row-returning result, and the last non-negative count); `smartwire_result_tag`,
`smartwire_result_update_count`; `smartwire_notice_count` / `smartwire_notice` /
`smartwire_set_notice_callback` for EXPLAIN, SHOW and other notices;
`smartwire_transaction_status`. Empty SQL is refused; after an error inside
BEGIN every statement but ROLLBACK is refused (25P02) and COMMIT becomes
ROLLBACK plus an error (40000). EmptyQueryResponse 'I' carries a length (1)
like every other frame on NPS 7.2 and 11.2.

## Catalog, DDL and DDL export (data-driven)
`smartwire_catalog_*` functions read rows of the shared `catalog-queries.json` (the
library holds a copy). Lists: `databases schemas tables views plain_views procedures
synonyms sequences functions aggregates objects table_sizes sessions running_queries
query_history users groups group_members`; lookups: `columns keys external_table`.
`smartwire_catalog_ddl(c, "table"|"external_table"|"view"|"procedure"|"synonym"|"sequence", params)`
returns one row for each statement. `smartwire_catalog_export_ddl(c, database, schema, kinds)`
returns the DDL of a whole schema in the order of the file (`kinds` NULL = every kind;
`{ NULL }` is an error). Every call returns NULL with `smartwire_error()` on a failure; a list
with no row is a result with 0 rows. Names: a plain name folds to the server case
(`"admin"` finds ADMIN), `"\"Mixed\""` keeps its case; `smartwire_catalog_query()` does not fold.
Never edit the generated catalog block of `src/smartwire.c`: run `tools/gen_catalog_queries.py`.

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type.** One code path for
  NPS 7 + NPS 11; `REMOTESOURCE 'odbc'` in external-table SQL.
- **Kerberos is a RUNTIME capability**: GSSAPI is `dlopen`ed on first use, so the
  package declares no Kerberos dependency and a host without it still does
  password auth. Both auth codes are implemented — legacy KRB5 (2, MIT
  `krb5_sendauth`) and GSSAPI (7); announcing ODBC means NPS 7.2 offers **2**.
- NUMERIC ≤38 decoded exactly via GCC/clang `__int128`.
- LATIN9→UTF-8 transcoding in-library (dbos char/varchar); 'D'-format rows
  are UTF-8 already (session bootstrap).
- Blocking I/O, one handle per thread — the protocol is request/response.
- Ported from the 8 debugged language drivers; passed the full live E2E on
  the FIRST run.
- **Publication is GATED** — nothing outside our GitHub until the user
  explicitly says.

## Build / test
```bash
make                       # build/libsmartwire.so + build/libsmartwire.a
make check                 # offline checks: error-frame decode, exported version
make test                  # check + live E2E + TLS against both lab generations
make build/protocol_sync_e2e # opt-in (#153): SMARTWIRE_TEST_HOSTS/_USER/_PASSWORD/_DB
make build/verify_e2e      # opt-in: proves ssl_verify + exttab containment are enforced
                           #   SMARTWIRE_TEST_HOSTS="a,b" ./build/verify_e2e
make build/krb_e2e         # opt-in: needs a kinit'd ticket and a Kerberos-mapped user
cc -DSMARTWIRE_NO_TLS ...  # zero-dependency build (TLS requests then error cleanly)
```

## Status — COMPLETE & live-tested (2026-07-22)
Both the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2,
SHA-256): full type matrix (D + dbos), injection-safe params, update
counts, external tables round-trip + log files, TLS levels 2+3 (OpenSSL
verify-none; since #179 TLS 1.2+ at OpenSSL security level 1, which still
accepts NPS 7's RSA-1024/MD5 certs), error-drain.
Compiles -Wall -Wextra clean.

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
