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

char err[512];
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
| TLS (`security_level` 2/3, incl. NPS 7 self-signed certs) | ✅ TLS 1.2 or later, OpenSSL security level 1 (#179) |
| UTF-8 everywhere (LATIN9 transcoded in-library) | ✅ |
| Zero-dependency build (`-DSMARTWIRE_NO_TLS`) | ✅ |

## TCP keepalive (#257)

NPS sends no signal when a connection dies. The library turns TCP keepalive on
by default, so the OS finds a dead peer in about 2 minutes. Set the fields of
`smartwire_opts` (a zeroed struct gives the defaults):

| Field | Default | Meaning |
|---|---|---|
| `tcp_keepalive` | 0 (on) | `-1` turns keepalive off. |
| `tcp_keepalive_idle` | 60 | Seconds of idle time before the first probe (1 to 32767). |
| `tcp_keepalive_interval` | 15 | Seconds between probes (1 to 32767). |
| `tcp_keepalive_count` | 4 | Probes without an answer before the OS drops the link (1 to 127). |

Only `smartwire_connect_opts2(opts, sizeof *opts, flags, ...)` reads these fields: it takes the size of your struct, so a program built against the 0.2.8 header stays safe. `smartwire_connect()`, `smartwire_connect_kerberos()`, `smartwire_connect_opts()` and `smartwire_connect_opts_flags()` always use the defaults. A
value out of range fails the connect. Linux sets all three values. macOS sets
the idle time with `TCP_KEEPALIVE`. A platform that lacks an option fails the
connect for a non-default value of it, and keeps the OS value for a default.
A statement in flight on a link that keepalive found dead reports a lost
connection; a COMMIT reports that its outcome is unknown.

## Failed local-file load (#292)

When the library cannot read the client file of a load (or `local_data_dir`
refuses it), it sends the fixed 12-byte ERROR frame (no path, no errno text),
reads the answer of the server to its end and keeps the connection. The error
holds the local reason and the server text.

## Float text (#308)

DOUBLE PRECISION and REAL values come back as the shortest text that reads
back as the same number (up to 17 and 9 significant digits).

## BOOLEAN and VARBINARY with no FROM (#663)

A query with no FROM clause gives the same value as the table path. BOOLEAN
is `true` or `false`, not `t` or `f`. VARBINARY is the raw bytes, not the
text `X'00FF'`: read them with `smartwire_value_len()`. A VARBINARY text that
is not `X'<hex>'` is a protocol error.

## TLS floor (#179)

The library offers TLS 1.2 and later only, at OpenSSL security level 1. Both
lab appliances (NPS 7.2 and NPS 11.2) negotiate TLS 1.2 and refuse TLS 1.0
and 1.1. Level 1 still accepts the stock NPS 7.x certificate (RSA 1024, MD5
signature), unverified or pinned with `ssl_verify="ca"`. It refuses a
verified key below 1024 bits and the anonymous (aNULL) suites, also with
`ssl_verify="none"`. An appliance that offers only TLS 1.0/1.1 now fails the
connect with "TLS handshake failed": set `enable_tls_v12 = true` in its
`postgresql.conf` (see `../TLS-CERTIFICATES.md`, section 5).
A server that accepts TLS ('S') and then sends non-TLS bytes (a cleartext
error, a proxy, the wrong port) fails with "the server answered with non-TLS
bytes after accepting TLS; check the host and port". That error does not name
`enable_tls_v12`, because a server setting does not fix it.

## TLS forward secrecy (#134)

NPS 7.2 picks TLS 1.2 `AES256-SHA256`: a static RSA key exchange. Anyone who
records such a session and later gets the appliance's RSA private key can
decrypt it. NPS 11.2 picks `ECDHE-RSA-AES256-GCM-SHA384`, which is forward
secret.

```c
smartwire_opts o; memset(&o, 0, sizeof o);
o.host = "nps.example.com"; o.database = "DB"; o.user = "U"; o.password = pw;
o.security_level = 3;                               /* TLS only */
smartwire_conn *c = smartwire_connect_opts_flags(&o,
        SMARTWIRE_REQUIRE_FORWARD_SECRECY, err, sizeof err);
/* NPS 7.2: c == NULL, err = "TLS session has no forward secrecy (protocol
   TLSv1.2, cipher AES256-SHA256); require_forward_secrecy refuses it. ..." */
if (c) printf("%s %s forward_secret=%d\n", smartwire_tls_protocol(c),
              smartwire_tls_cipher(c), smartwire_tls_forward_secret(c));
```

- Default: the library connects, and writes ONE warning per connection to
  stderr: `smartwire: WARNING - TLS session without forward secrecy
  (TLSv1.2 AES256-SHA256): ...`. stderr is the channel of the library's other
  TLS warning. A program reads the same fact from
  `smartwire_tls_forward_secret()` (1 yes, 0 no, -1 no TLS).
- `SMARTWIRE_REQUIRE_FORWARD_SECRECY` (flag of `smartwire_connect_opts_flags`):
  the library closes a non-forward-secret session after the TLS handshake,
  BEFORE it sends the user name, the password or a Kerberos token. The flag
  also demands TLS. At `security_level` 0 ("prefer unsecured") it asks for
  TLS like level 2. When the server declines TLS, the connect fails before
  any login byte ("require_forward_secrecy needs a TLS session, ..."), and
  `security_level` 1 fails before any network I/O.
- The flag is a new function, not a new `smartwire_opts` field: the caller
  allocates that struct, so a new field would break programs that were built
  against an older header. An unknown flag bit fails the connect.

## Large results: streams (#816)

`smartwire_query()` reads the WHOLE result into memory before it returns. Its memory grows with the row count: 1,000,000 one-column rows need about 343 MB. For a large result, use a stream. A stream reads one row from the socket for each `smartwire_stream_next()` call, so the memory stays flat.

```c
smartwire_stream *s = smartwire_stream_open(c, "SELECT id FROM big_table");
if (!s) { fprintf(stderr, "%s\n", smartwire_error(c)); return 1; }
const smartwire_result *row = smartwire_stream_result(s);   /* owned by the stream */
int rc;
while ((rc = smartwire_stream_next(s)) == 1)
    printf("%s\n", smartwire_value(row, 0, 0));
if (rc < 0) fprintf(stderr, "%s\n", smartwire_error(c));
smartwire_stream_close(s);
```

- A stream gives the rows of one statement.
- While a stream is open, every other query call on the connection fails with "a stream is open on this connection". Nothing is sent.
- `smartwire_stream_close()` before the end never closes the socket mid-answer (NPS 7.2 restarts when a client does that, #188). It reads the rest of the answer and drops it, and it sends no cancel, in or out of a transaction. To stop a long statement, use `smartwire_cancel()` or a query timeout. When the server sends no data for the drain timeout (`smartwire_set_drain_timeout()`, default 60 s, counted again from each read), the library closes the connection, with no cancel. The error says that the server may still run the statement and rolls back an open transaction. A server that keeps sending rows is read to the end, however long that takes.
- `smartwire_close()` with an open stream reads the rest and drops it. The stream then fails: `smartwire_stream_next()` returns -1, and `smartwire_stream_error()` says that the connection was closed before the end of the stream.
- The query timeout counts only the time that the library waits for the server. The time of the caller between two `smartwire_stream_next()` calls does not count.

The full rules are in `include/smartwire.h`.

## SQLSTATE of an error (#817)

`smartwire_sqlstate(c)` gives the SQLSTATE of the last error, or `""` when it has none. NPS sends no SQLSTATE, so the library maps the server text with the rows of the sync Python driver's `error-rules.json` (for example, "relation does not exist" gives `42P01`). A text that matches no row gives `""`. The codes that the library makes itself (`25P02`, `40000`, `08007`) also come from this call. `smartwire_error()` keeps the text unchanged. After a change of `error-rules.json`, run `python3 tools/gen_sqlstate_rules.py`; `make check` fails while the copy is stale.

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
  `SELECT 7; COMMIT` gives the row 7. `smartwire_update_count` is the TOTAL
  of the row counts of the INSERT, UPDATE and DELETE statements (#635):
  `INSERT 3 rows; UPDATE 2 rows; SELECT 1` gives 5. A text with none of
  them gives the last non-negative row count of any statement. Before #635
  it was always the last one (the UPDATE count 2). After
  `smartwire_next_result`, it follows the result most recently returned.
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
