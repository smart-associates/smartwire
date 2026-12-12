---
name: smartwire-r
description: Smart Associates pure base-R driver for IBM® Netezza® (NPS) — no CRAN packages, no ODBC/RJDBC, no Java. Use when building/continuing the R driver or connecting R analysts/scripts to Netezza. Driver #7 of the native-drivers program; announces as ODBC (the universal client type).
---
# Netezza R Driver (Smart Associates) — `R/smartwire.R`

Driver #7 of the native-drivers program. Pure **base R** — no CRAN packages
at all: the login-handshake MD5/SHA-256 and base64 are implemented in the
file (base R has no raw-bytes digest, and CRAN may be unreachable in
enterprise networks), self-tested against RFC 1321 / FIPS 180-4 / RFC 4648
vectors. `source()` one file and query.

## Design decisions (locked)
- **Announce as ODBC (client type 2) — the universal client type.** One code path for
  NPS 7 + NPS 11; `REMOTESOURCE 'odbc'` in external-table SQL.
- API: `sw_connect(host, database, user, password)` →
  `sw_query(con, sql)` returning a **data.frame** of character columns
  (NA = SQL NULL, `attr(df,"oids")` for type coercion),
  `sw_query_params(con, sql, list(...))` (injection-safe `?`),
  `sw_execute(con, sql)` (count), `sw_close(con)`.
- **TLS (#988)**: compiled code (`src/smartwire.c`, OpenSSL). Levels 0..3,
  `ssl_verify` none / ca / full, `ssl_root_cert`, TLS 1.2 floor,
  `require_forward_secrecy`. A connection that can become TLS does all its
  socket I/O in C; every other one stays on the base R socket. All I/O goes
  through `.sw_sel()`, `.sw_rd()`, `.sw_wr()`, `.sw_sock_close()`. A build
  without OpenSSL, Windows and `source()` alone REFUSE TLS before any I/O.
  NEVER fall back to an unsecured session. The socket pointer has NO C
  finalizer on purpose: only the R close path (cancel, drain, close) may
  close a socket (NPS 7.2 restarts on a close under a running statement).
- INT8/NUMERIC(38) rendered EXACTLY via digit-vector arithmetic (R has no
  int64; doubles hold 53 bits). GOTCHA: the multiply-by-2^32 step limits
  the digit base to 1e4 — base 1e7 overflows 2^53 and corrupts digits
  (caught live by a numeric(30,5) value).
- R string literals cannot contain NUL — truncate raw vectors at the first
  0x00 BEFORE rawToChar (`.raw_str`), never `sub("\0...")`.
- **Publication (CRAN or r-universe) is GATED** — nothing outside our
  GitHub until the user explicitly says. The blog says "coming soon".
- **Kerberos (#988)**: `kerberos = TRUE`, compiled code with the krb5
  GSS-API library (Linux, macOS). The driver announces ODBC and gets
  authentication code 2 (krb5_sendauth), which passes strict mutual
  authentication on NPS 7.2 and 11.2. Code 7 (GSS) gets NO AP-REP from NPS
  and fails closed. No password fallback. The wire exchange is R
  (`.sw_krb_sendauth()`, `.sw_krb_gss()`); the tests give it a false GSS
  object.

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256): both result formats (PG 'D' + dbos full
type matrix incl exact numeric ≤38 + exact BIGINT), error-drain on 'E',
injection-safe params (hostile input inert), real update counts, external
tables both directions + log files.

## Test
```bash
Rscript test/unit_tests.R   # offline: hash vectors, dates, decimals, int64
Rscript test/live_e2e.R     # full live matrix, both gens
Rscript test/tls_988_test.R             # offline TLS (builds the package, fake TLS appliance)
Rscript test/kerberos_988_test.R        # offline Kerberos exchange and guards
Rscript test/build_features_988_test.R  # a build without OpenSSL and krb5 refuses both
Rscript test/tls_kerberos_988_live.R    # live TLS and Kerberos, both gens
```

## Acceptance bar (met)
Connect + query + params on NPS 7.2 AND 11.2; multilingual round-trip incl.
LATIN9; external tables both gens; injection-safe params. Lab: the NPS 7.2 lab appliance / the NPS 11.2 lab appliance, DEVELOPMENT, the lab admin login (local config only); clean up
r_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
