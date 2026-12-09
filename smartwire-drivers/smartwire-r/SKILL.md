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
- **TLS honestly unavailable**: base R sockets cannot do TLS —
  security_level 2/3 stops with a clear message (suggest stunnel/ssh
  tunnel). NOT silently downgraded.
- INT8/NUMERIC(38) rendered EXACTLY via digit-vector arithmetic (R has no
  int64; doubles hold 53 bits). GOTCHA: the multiply-by-2^32 step limits
  the digit base to 1e4 — base 1e7 overflows 2^53 and corrupts digits
  (caught live by a numeric(30,5) value).
- R string literals cannot contain NUL — truncate raw vectors at the first
  0x00 BEFORE rawToChar (`.raw_str`), never `sub("\0...")`.
- **Publication (CRAN or r-universe) is GATED** — nothing outside our
  GitHub until the user explicitly says. The blog says "coming soon".
- **Kerberos honestly unavailable** (2026-07-29 audit): base R's `.C`/
  `.Call`/`dyn.load` load a compiled shared object exporting R-callable
  entry points; they cannot call an arbitrary existing C function (like
  `gss_init_sec_context`, which takes struct-by-pointer arguments) without
  first writing and compiling a C/Rcpp glue layer — a build-time
  dependency this driver exists to avoid. See README.md's "Kerberos"
  section for the two workarounds (password auth; a Kerberos-capable
  driver).

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256): both result formats (PG 'D' + dbos full
type matrix incl exact numeric ≤38 + exact BIGINT), error-drain on 'E',
injection-safe params (hostile input inert), real update counts, external
tables both directions + log files.

## Test
```bash
Rscript test/unit_tests.R   # offline: hash vectors, dates, decimals, int64
Rscript test/live_e2e.R     # full live matrix, both gens
```

## Acceptance bar (met, except TLS which base R cannot do)
Connect + query + params on NPS 7.2 AND 11.2; multilingual round-trip incl.
LATIN9; external tables both gens; injection-safe params. Lab: the NPS 7.2 lab appliance / the NPS 11.2 lab appliance, DEVELOPMENT, the lab admin login (local config only); clean up
r_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
