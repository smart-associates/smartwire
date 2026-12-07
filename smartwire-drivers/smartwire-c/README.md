# smartwire - open-source C client library for IBM® Netezza®

PostgreSQL has libpq; MySQL has libmysqlclient. Netezza historically had
only proprietary ODBC/OLE-DB binaries. **smartwire** is the missing piece: a
single `.c`/`.h` pair that speaks the NPS wire protocol natively - no
ODBC, no IBM downloads - designed both for direct C/C++ use and as the
FFI foundation other languages bind instead of reinventing the protocol.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Build

```bash
make            # build/libsmartwire.so + build/libsmartwire.a   (needs OpenSSL for TLS)
make check      # offline checks — no appliance, no network, no credentials
make test       # the above plus the live E2E matrix (needs SMARTWIRE_TEST_HOSTS)
# or a ZERO-dependency build (TLS requests then fail cleanly):
cc -DSMARTWIRE_NO_TLS -O2 -fPIC -shared -o libsmartwire.so src/smartwire.c -Iinclude
```

## Use

```c
#include "smartwire.h"

char err[256];
smartwire_conn *c = smartwire_connect("nps-host", 5480, "DEVELOPMENT", "admin",
                        "secret", 0, err, sizeof err);
if (!c) { fprintf(stderr, "%s\n", err); return 1; }

smartwire_result *r = smartwire_query(c, "SELECT id, name FROM customers");
if (!r) fprintf(stderr, "%s\n", smartwire_error(c));
for (int i = 0; i < smartwire_nrows(r); i++)
    printf("%s | %s\n", smartwire_value(r, i, 0),
           smartwire_value(r, i, 1) ? smartwire_value(r, i, 1) : "NULL");
smartwire_result_free(r);

/* injection-safe parameters (NULL entry = SQL NULL) */
const char *params[] = { "O'Brien" };
r = smartwire_query_params(c, "SELECT * FROM customers WHERE name = ?", 1, params);
smartwire_result_free(r);

smartwire_close(c);
```

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Kerberos auth (`smartwire_connect_kerberos`) | ✅ legacy KRB5 (code 2) live on **both NPS 7.2 and NPS 11.2** — this driver announces CLIENT_TYPE=ODBC(2), which both generations offer code 2 for. GSSAPI (code 7) is also implemented but has never been exercised live on either generation: only client types 3/11 (JDBC/.NET) are offered code 7, and this driver doesn't announce those. |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ NUMERIC(38) exact via __int128 |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts (`smartwire_update_count`) | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| UTF-8 everywhere (LATIN9 transcoded in-library) | ✅ |
| Zero-dependency build (`-DSMARTWIRE_NO_TLS`) | ✅ |

## Timeout and cancel (#188)

```c
smartwire_set_query_timeout(c, 30000);          /* ms; 0 = none (default) */
smartwire_result *r = smartwire_query(c, "CALL long_job()");
/* after 30 s: r == NULL, smartwire_error(c) = "query timed out after 30000 ms
   and was cancelled: ERROR:  Query was cancelled." -- c stays usable */

/* from ANOTHER thread, while the query thread waits: */
smartwire_cancel(c, err, sizeof err);           /* 0 sent, 1 nothing runs, -1 error */
```

NPS 7.2 aborts the backend and restarts the whole system when a client closes
its socket while a query runs. So on a timeout or a cancel the library never
closes the socket first:

1. It sends the NPS CancelRequest (the key from the login) on a new socket,
   and waits at most 5 s until the server closes that socket. Only then can
   a later statement go out, so a late cancel never stops the next statement.
2. It reads the rest of the answer to ReadyForQuery within one deadline of
   10 s and drops it.
3. It closes the connection only if step 1 or 2 fails.

The server answers "Query was cancelled." or, inside an NZPLSQL procedure,
"Current transaction block is aborted. Must issue ROLLBACK to continue.".
If the cancelled call itself opened a transaction (`BEGIN; CALL ...`), the
library rolls it back. A transaction that the caller opened earlier stays
failed until the caller sends ROLLBACK. `smartwire_cancel` takes no lock and
does not touch the connection's socket. The cancel key goes in plaintext,
also on a TLS session: NPS has no TLS cancel.

## Multi-statement SQL, transactions and notices (#153)

```c
/* every statement result, in order; then check the error */
smartwire_result *r = smartwire_query_multi(c, "SELECT 1; SELECT 2");
for (; r; r = smartwire_next_result(c)) {
    printf("%s: %d row(s)\n", smartwire_result_tag(r), smartwire_nrows(r));
    smartwire_result_free(r);
}
if (*smartwire_error(c)) fprintf(stderr, "%s\n", smartwire_error(c));

/* EXPLAIN plans and SHOW answers arrive as notices, not rows */
r = smartwire_query(c, "SHOW DATESTYLE");
for (int i = 0; i < smartwire_notice_count(c); i++)
    fputs(smartwire_notice(c, i), stdout);     /* "NOTICE:  Output style is ISO, ..." */
smartwire_result_free(r);
```

- `smartwire_query` with a multi-statement string returns ONE result: the
  result of the LAST statement that returns rows (a SELECT, also with 0
  rows), or the last result if no statement returns rows. So
  `SELECT 7; COMMIT` gives the row 7. `smartwire_update_count` is the LAST
  non-negative row count of any statement, so `INSERT ...; SELECT ...` gives
  the INSERT count. This is what the library did before 0.2.8 whenever the
  call worked (measured live).
- `smartwire_query_multi` and `smartwire_next_result` return every result. A
  statement error is returned after the results of the statements before it.
- `smartwire_result_tag` and `smartwire_result_update_count` give the command
  tag and the row count of each result.
- `smartwire_notice_count` and `smartwire_notice` give the newest 100 notices
  (at most 1 MiB) of the last call. `smartwire_notices_dropped` counts the
  notices that are not kept. `smartwire_set_notice_callback` gets the kept
  notices at the end of each call.
- `smartwire_transaction_status` gives `SMARTWIRE_TX_IDLE`,
  `SMARTWIRE_TX_ACTIVE` or `SMARTWIRE_TX_FAILED`. NPS sends no transaction
  status, so the library keeps it from the command tags.

**Behaviour changes in 0.2.8.** These calls returned success before and now
return `NULL` with an error:

1. Empty or blank SQL (`""`, `"   "`). The library sends nothing. Before, the
   call succeeded and every later call on the connection read the answer of
   the call before it.
2. Any statement after a statement error inside `BEGIN`. The library sends
   nothing and the error text contains `SQLSTATE 25P02`. Send `ROLLBACK`.
   Before, NPS ignored such statements and the call read as success.
3. `COMMIT` of such a failed transaction. The library sends `ROLLBACK` and the
   error text contains `SQLSTATE 40000`. Before, the call read as success but
   NPS committed nothing.

4. A failure in the middle of the answer (I/O, a frame that cannot be
   decoded) closes the connection. Before, the next calls read the rest of the
   broken answer as their own.

A multi-statement string with two row-returning statements failed before with
`row descriptor 'T' after 1 row(s)` and left the connection out of step. It now
succeeds and gives the rows of the last SELECT.

All values arrive as UTF-8 C strings rendered exactly like the appliance's
text format; `NULL` pointer = SQL NULL. One connection = one thread at a
time (the protocol is strictly request/response).

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. The foundation piece of our native-drivers
programme (10 languages and counting).

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
