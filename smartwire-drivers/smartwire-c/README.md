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

## API reference

All declarations are in `include/smartwire.h`. Every call blocks. One thread uses one handle at a time, with two exceptions: `smartwire_cancel()` may run from another thread. The sections below link to the topic sections of this README instead of repeating them.

Result values are UTF-8 C strings. A `NULL` pointer is SQL NULL.

### Types and constants

| Name | Kind | Meaning |
|---|---|---|
| `SMARTWIRE_VERSION` | macro | Version the caller compiled against, for example `"0.2.12"`. It equals the libnz release version (#1046). |
| `smartwire_conn` | opaque struct | An open connection. One statement in flight at a time. |
| `smartwire_result` | opaque struct | A fully fetched result set. Free it with `smartwire_result_free()`. |
| `smartwire_stream` | opaque struct | A row-by-row reader. See [Large results: streams](#large-results-streams-816). |
| `smartwire_notice_fn` | typedef | `void (*)(void *arg, const char *message)`. |
| `SMARTWIRE_REQUIRE_FORWARD_SECRECY` | flag `0x1u` | Connect flag. Refuse a TLS session without forward secrecy. |
| `SMARTWIRE_TX_IDLE` / `SMARTWIRE_TX_ACTIVE` / `SMARTWIRE_TX_FAILED` | `0` / `1` / `2` | Values of `smartwire_transaction_status()`. |

### Connect and close

| Function | Returns | Purpose |
|---|---|---|
| `smartwire_conn *smartwire_connect(const char *host, int port, const char *database, const char *user, const char *password, int security_level, char *errbuf, size_t errlen)` | handle, or `NULL` | Open a connection with a password. On failure the reason is in `errbuf`. |
| `smartwire_conn *smartwire_connect_kerberos(const char *host, int port, const char *database, const char *user, int security_level, char *errbuf, size_t errlen)` | handle, or `NULL` | Open a connection with the Kerberos ticket cache (`KRB5CCNAME`). `host` must be the fully qualified name in the appliance keytab. The GSSAPI library loads at run time on the first call. |
| `smartwire_conn *smartwire_connect_opts(const smartwire_opts *opts, char *errbuf, size_t errlen)` | handle, or `NULL` | Open a connection from an options struct. Reads the 0.2.8 fields only. Keepalive uses the defaults. |
| `smartwire_conn *smartwire_connect_opts_flags(const smartwire_opts *opts, unsigned int flags, char *errbuf, size_t errlen)` | handle, or `NULL` | As `smartwire_connect_opts()`, plus connect flags. An unknown flag bit fails the connect. |
| `smartwire_conn *smartwire_connect_opts2(const smartwire_opts *opts, size_t opts_size, unsigned int flags, char *errbuf, size_t errlen)` | handle, or `NULL` | As above, and reads the keepalive fields when `opts_size` covers them. Pass `sizeof(smartwire_opts)`. |
| `void smartwire_close(smartwire_conn *c)` | none | Close and free the handle. Safe on `NULL`. A second call on the same handle is undefined. |
| `const char *smartwire_libversion(void)` | static string | Version compiled into the library file, not the header. |

`security_level` values: `0` prefer unsecured (default), `1` only unsecured, `2` prefer TLS, `3` only TLS.

`errbuf` receives a human-readable reason on failure. The caller owns `errbuf`.

### smartwire_opts fields

Zero the struct with `memset(&o, 0, sizeof o)` and set only what you need. Every `0` or `NULL` is the default.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `host` | `const char *` | none, required | Appliance host. A fully qualified name when `kerberos` is 1. |
| `port` | `int` | none, required | 1 to 65535. `0` or a value above 65535 is refused. |
| `database` | `const char *` | none | Database name. |
| `user` | `const char *` | none | User name. |
| `password` | `const char *` | none | Password. Ignored when `kerberos` is 1. |
| `security_level` | `int` | `0` | 0 to 3, see above. |
| `kerberos` | `int` | `0` | `1` uses Kerberos instead of a password. |
| `ssl_verify` | `const char *` | `NULL` (same as `"none"`) | `"none"` encrypts and does not verify. `"ca"` validates the chain against `ssl_root_cert`, or the system store when it is unset. `"full"` adds a host name check. `"ca"` and `"full"` require TLS at every `security_level`. |
| `ssl_root_cert` | `const char *` | `NULL` | PEM file with the appliance certificate or its CA. Setting it implies `ssl_verify = "ca"`. |
| `local_data_dir` | `const char *` | `NULL` (no limit) | The driver refuses an external-table path outside this directory. |
| `tcp_keepalive` | `int` | `0` (on) | `0` or `1` is on, `-1` is off. Read only by `smartwire_connect_opts2()`. |
| `tcp_keepalive_idle` | `int` | `0` (60 s) | Idle seconds before the first probe. Allowed 1 to 32767. |
| `tcp_keepalive_interval` | `int` | `0` (15 s) | Seconds between probes. Allowed 1 to 32767. |
| `tcp_keepalive_count` | `int` | `0` (4) | Unanswered probes before the OS drops the link. Allowed 1 to 127. |
| `char_varchar_encoding` | `const char *` | `NULL` (LATIN9) | The decode of CHAR and VARCHAR table columns: `"latin9"`, `"latin1"` or `"utf8"`. Read only by `smartwire_connect_opts2()`. See [CHAR and VARCHAR encoding](#char-and-varchar-encoding-948). |
| `session` | `const char *const *` | `NULL` (none) | Session settings of this connection: name, value pairs that end with a `NULL` name. Read only by `smartwire_connect_opts2()`. See [Session settings](#session-settings-981). |
| `json_encoding` | `const char *` | `NULL` (auto) | The decode of JSON, JSONB and JSONPATH values: `"auto"`, `"utf8"` or `"latin9"`. Read only by `smartwire_connect_opts2()`. See [JSON, JSONB and JSONPATH encoding](#json-jsonb-and-jsonpath-encoding-1063). |

A value out of range fails the connect. See [TCP keepalive](#tcp-keepalive-257), [TLS floor](#tls-floor-179) and [TLS forward secrecy](#tls-forward-secrecy-134).

```c
smartwire_opts o;
memset(&o, 0, sizeof o);
o.host = "nps.example.com"; o.port = 5480; o.database = "DEVELOPMENT";
o.user = "admin"; o.password = "secret"; o.security_level = 3;
o.ssl_verify = "ca"; o.ssl_root_cert = "/etc/smartwire/appliance.pem";
char err[512];
smartwire_conn *c = smartwire_connect_opts2(&o, sizeof o,
        SMARTWIRE_REQUIRE_FORWARD_SECRECY, err, sizeof err);
```

### Connection settings

| Function | Returns | Purpose |
|---|---|---|
| `void smartwire_set_query_timeout(smartwire_conn *c, int timeout_ms)` | none | Statement timeout in ms. `0` (default) is none. On timeout the library cancels and the connection stays usable. See [Timeout and cancel](#timeout-and-cancel-188). |
| `void smartwire_set_drain_timeout(smartwire_conn *c, int timeout_ms)` | none | Longest wait for data while a stream closes early. Default 60000 ms. `0` or less is no limit. |
| `int smartwire_set_unload_overwrite(smartwire_conn *c, int on)` | `0`, or `-1` for a `NULL` handle | `on = 1` lets an unload replace an existing client file. Default off: an unload fails when the file exists. |
| `int smartwire_set_unload_timestamp(smartwire_conn *c, int on)` | `0`, or `-1` for a `NULL` handle | `on = 1` writes `NAME.YYYYMMDD-HHMMSS` when the name is taken. Default off. Overwrite wins when both are on. |
| `void smartwire_set_notice_callback(smartwire_conn *c, smartwire_notice_fn fn, void *arg)` | none | Call `fn(arg, text)` once for each kept notice at the end of each query call. `fn = NULL` removes it. `fn` must not call back into the library with this connection. |

### TLS information

| Function | Returns | Purpose |
|---|---|---|
| `char *smartwire_tls_peer_cert_pem(smartwire_conn *c)` | PEM text, or `NULL` without TLS | The certificate the appliance presented. The caller frees it with `smartwire_free_string()`. |
| `void smartwire_free_string(char *s)` | none | Free a string the library returned. |
| `const char *smartwire_tls_protocol(const smartwire_conn *c)` | `"TLSv1.2"`, `"TLSv1.3"`, or `NULL` | Static string. Do not free it. |
| `const char *smartwire_tls_cipher(const smartwire_conn *c)` | OpenSSL cipher name, or `NULL` | Static string. Do not free it. |
| `int smartwire_tls_forward_secret(const smartwire_conn *c)` | `1`, `0` or `-1` | `1` forward secret, `0` not, `-1` no TLS (or `c` is `NULL`). |

### Run SQL

| Function | Returns | Purpose |
|---|---|---|
| `smartwire_result *smartwire_query(smartwire_conn *c, const char *sql)` | result, or `NULL` on error | Run SQL. DDL and DML give an empty result with 0 columns. A multi-statement text gives the result of the last statement that returns rows. The caller frees the result. |
| `smartwire_result *smartwire_query_params(smartwire_conn *c, const char *sql, int nparams, const char *const *params)` | result, or `NULL` | Run SQL with `?` placeholders. The library quotes each value on the client. A `NULL` entry is SQL NULL. |
| `smartwire_result *smartwire_query_multi(smartwire_conn *c, const char *sql)` | first result, or `NULL` | Run SQL and read one result per statement. |
| `smartwire_result *smartwire_next_result(smartwire_conn *c)` | next result, or `NULL` | The next result of the last `smartwire_query_multi()`. Read to `NULL`, then check `smartwire_error()`. |
| `long long smartwire_update_count(const smartwire_conn *c)` | row count, `-1` if none | Affected rows of the last statement. For a multi-statement text it is the total of the INSERT, UPDATE and DELETE counts. `-1` for a `NULL` handle. |
| `int smartwire_cancel(smartwire_conn *c, char *errbuf, size_t errlen)` | `0`, `1` or `-1` | Cancel the running statement. Thread-safe. `0` request sent or held, `1` no statement runs or its answer is complete, `-1` error (`errbuf` may be `NULL`). Do not call `smartwire_close()` while another thread is in a call on `c`. See [Cancel and the complete answer](#cancel-and-the-complete-answer-1065). |
| `int smartwire_cancel_signal(smartwire_conn *c)` | `0`, or `-1` for `NULL` | The cancel for a signal handler: it sets one atomic flag (async-signal-safe). The query thread takes the flag at its next read or within 200 ms, then cancels as `smartwire_cancel()` does. |

`smartwire_query()`, `smartwire_query_params()` and `smartwire_query_multi()` return `NULL` for an empty SQL text, a `NULL` `sql`, a statement in a failed transaction (SQLSTATE `25P02`) and a statement error. Read the reason with `smartwire_error()`. After a server error the connection stays usable. After an I/O error the connection closes and the error ends with `; connection closed`. The rules for COMMIT and multi-statement text are in [Multi-statement SQL, transactions and notices](#multi-statement-sql-transactions-and-notices-153).

```c
smartwire_result *r = smartwire_query_multi(c, "SELECT 1; SELECT 2");
for (; r; r = smartwire_next_result(c)) {
    printf("%d rows, tag %s\n", smartwire_nrows(r), smartwire_result_tag(r));
    smartwire_result_free(r);
}
if (*smartwire_error(c)) fprintf(stderr, "%s\n", smartwire_error(c));
```

### Errors

| Function | Returns | Purpose |
|---|---|---|
| `const char *smartwire_error(const smartwire_conn *c)` | text, never `NULL` | Last error on the connection. Empty when there is none. For a `NULL` handle: a fixed text that names the `NULL` handle. |
| `const char *smartwire_sqlstate(const smartwire_conn *c)` | 5 characters, or `""` | SQLSTATE of the last error. NPS sends none, so the library maps the server text. `""` when no row matches. The pointer is valid until the next call on the connection. See [SQLSTATE of an error](#sqlstate-of-an-error-817). |

### Transactions and notices

| Function | Returns | Purpose |
|---|---|---|
| `int smartwire_transaction_status(const smartwire_conn *c)` | `SMARTWIRE_TX_IDLE`, `_ACTIVE` or `_FAILED` | Transaction state, kept from command tags and errors. |
| `int smartwire_notice_count(const smartwire_conn *c)` | count | Number of kept notices of the last query call. The library keeps the newest 100, at most 1 MiB of text. |
| `int smartwire_notices_dropped(const smartwire_conn *c)` | count | Notices not in the list. `0` means the list is complete. |
| `const char *smartwire_notice(const smartwire_conn *c, int i)` | text, or `NULL` | Notice `i` (0 is the oldest kept). Owned by the connection. Valid until the next query call or `smartwire_close()`. |

### Result accessors

The result owns every pointer it returns. The pointers stay valid until `smartwire_result_free()`. A `NULL` result or an index out of range gives `NULL` or `-1`.

| Function | Returns | Purpose |
|---|---|---|
| `int smartwire_ncols(const smartwire_result *r)` | count | Number of columns. |
| `int smartwire_nrows(const smartwire_result *r)` | count | Number of rows. |
| `const char *smartwire_col_name(const smartwire_result *r, int col)` | name, or `NULL` | Column name. |
| `int smartwire_col_oid(const smartwire_result *r, int col)` | type OID, or `-1` | PG-style type OID (INT4 23, VARCHAR 1043, NUMERIC 1700, DATE 1082, TIMESTAMP 1184 (as NPS 7.2 and 11.2 send it, #985), BOOL 16). |
| `const char *smartwire_value(const smartwire_result *r, int row, int col)` | UTF-8 text, or `NULL` | Cell value. `NULL` is SQL NULL, and also a bad index. |
| `long long smartwire_value_len(const smartwire_result *r, int row, int col)` | byte length, or `-1` | Byte length. Use it for BINARY and VARBINARY values that hold a NUL byte. `-1` is SQL NULL or a bad index. |
| `const char *smartwire_result_tag(const smartwire_result *r)` | tag, or `NULL` | Command tag of the statement, for example `"INSERT 0 5"`. `NULL` for comment-only SQL. |
| `long long smartwire_result_update_count(const smartwire_result *r)` | count, or `-1` | Affected rows of the statement that gave this result. |
| `void smartwire_result_free(smartwire_result *r)` | none | Free the result. |

### Streams

A stream reads rows from the socket one at a time, so memory stays flat. Details and limits are in [Large results: streams](#large-results-streams-816).

| Function | Returns | Purpose |
|---|---|---|
| `smartwire_stream *smartwire_stream_open(smartwire_conn *c, const char *sql)` | stream, or `NULL` | Send the SQL and read up to the row descriptor. |
| `int smartwire_stream_next(smartwire_stream *s)` | `1`, `0` or `-1` | `1` a row is ready, `0` end, `-1` error. |
| `const smartwire_result *smartwire_stream_result(const smartwire_stream *s)` | result | Holds the columns and the current row as row 0. The stream owns it: never free it. |
| `int smartwire_stream_close(smartwire_stream *s)` | `0`, `1` or `-1` | Read the rest of the answer and free the stream. `0` ready again, `1` the server reported an error in the rest, `-1` the connection closed. |
| `const char *smartwire_stream_error(const smartwire_stream *s)` | text, never `NULL` | Error of the stream. |

While a stream is open, every other query call on the connection returns `NULL` with "a stream is open on this connection".

```c
smartwire_stream *s = smartwire_stream_open(c, "SELECT id, name FROM t");
if (!s) { fprintf(stderr, "%s\n", smartwire_error(c)); return 1; }
const smartwire_result *row = smartwire_stream_result(s);
int rc;
while ((rc = smartwire_stream_next(s)) == 1)
    printf("%s\n", smartwire_value(row, 0, 0));
if (rc < 0) fprintf(stderr, "%s\n", smartwire_stream_error(s));
smartwire_stream_close(s);
```

### Transactions, typed values, prepared statements and batches (#981)

The header `smartwire.h` has the full contract of each function.

| Function | Returns | Purpose |
|---|---|---|
| `int smartwire_begin(smartwire_conn *c)` | `0` or `-1` | Send BEGIN. With a transaction open, nothing is sent (SQLSTATE `25001`). |
| `int smartwire_commit(smartwire_conn *c)` | `0` or `-1` | Send COMMIT. With no transaction, nothing is sent (`25P01`). A FAILED transaction is rolled back and the call fails (`40000`). |
| `int smartwire_rollback(smartwire_conn *c)` | `0` or `-1` | Send ROLLBACK, also with no transaction open. |
| `int smartwire_transaction(smartwire_conn *c, smartwire_tx_fn fn, void *arg)` | `0` or `-1` | BEGIN, call `fn`, then COMMIT when `fn` returned 0 and no statement failed; else ROLLBACK. Nested blocks and COMMIT or ROLLBACK inside `fn` are refused. |
| `smartwire_result *smartwire_callproc(c, name, nparams, params)` | result or `NULL` | `CALL name(?, ...)` with bound values. `name` is `NAME` or `SCHEMA.NAME`; any other text is refused and nothing is sent. |
| `int smartwire_get_int64`, `_get_double`, `_get_bool`, `_get_numeric`, `_get_bytes`, `_get_datetime` | `SMARTWIRE_OK`, `SMARTWIRE_NULL`, `SMARTWIRE_EINDEX` or `SMARTWIRE_ECONVERT` | Typed value of a cell. A value that does not convert exactly is an error, never a zero. |
| `smartwire_stream *smartwire_stream_open_params(...)` | stream, or `NULL` | A stream with `?` parameters. |
| `smartwire_stmt *smartwire_prepare(smartwire_conn *c, const char *sql)` | statement, or `NULL` | Scan the SQL once for reuse. |
| `smartwire_stmt_execute`, `smartwire_stmt_stream`, `smartwire_stmt_nparams`, `smartwire_stmt_free` | | Run, stream, count or free a prepared statement. |
| `int smartwire_execute_batch(c, st, nsets, params, counts, failed_set)` | `0` or `-1` | Many parameter sets of ONE INSERT, UPDATE or DELETE. All or none: a failed set rolls back every set. Use an external table for bulk data. |

### Catalog and DDL (#948)

| Function | Returns | Purpose |
|---|---|---|
| `smartwire_result *smartwire_catalog_query(c, key, params)` | result, or `NULL` | Run one query of `catalog-queries.json` by its key. `params` is a NULL-ended list of name, value pairs. |
| `smartwire_catalog_databases(c, pattern)` | result, or `NULL` | The databases. |
| `smartwire_catalog_schemas(c, database, schema_pattern)` | result, or `NULL` | The schemas. |
| `smartwire_catalog_tables`, `_views`, `_procedures`, `_synonyms`, `_sequences` `(c, database, schema_pattern, name_pattern)` | result, or `NULL` | The objects of one kind. A pattern `NULL` matches every name. |
| `smartwire_catalog_columns(c, database, schema, relation)` | result, or `NULL` | The columns of one table or view. |
| `smartwire_catalog_keys(c, kind, database, schema, relation)` | result, or `NULL` | The key columns of one table. `kind` is `"primary"`, `"unique"`, `"foreign"` or `"referencing"`. |
| `smartwire_result *smartwire_catalog_ddl(c, object, params)` | result, or `NULL` | The DDL of one table, external table, view, procedure, synonym or sequence: one row for each statement. |
| `smartwire_catalog_plain_views(c, database, schema_pattern, view_pattern)` | result, or `NULL` | The plain views only (never a materialized, system or management view). |
| `smartwire_catalog_table_sizes(c, database, schema_pattern, table_pattern)` | result, or `NULL` | The storage of each table: allocated bytes, used bytes and skew. |
| `smartwire_catalog_sessions(c, user_pattern, database_pattern)` | result, or `NULL` | The sessions. |
| `smartwire_catalog_running_queries(c)` | result, or `NULL` | The queries that run now. |
| `smartwire_catalog_query_history(c, user_pattern, database_pattern)` | result, or `NULL` | The recent queries, newest first. |
| `smartwire_catalog_users(c, user_pattern)`, `_groups(c, group_pattern)` | result, or `NULL` | The users and the groups. |
| `smartwire_catalog_group_members(c, group_pattern, user_pattern)` | result, or `NULL` | The (group, user) pairs. |
| `smartwire_catalog_functions`, `_aggregates` `(c, database, schema_pattern, name_pattern)` | result, or `NULL` | The user-defined functions and aggregates, one row for each signature. |
| `smartwire_catalog_objects(c, database, schema_pattern, object_pattern, objtype_pattern)` | result, or `NULL` | A search across the object types. |
| `smartwire_catalog_external_table(c, database, schema, relation)` | result, or `NULL` | The options of one external table. No such table is an error. |
| `smartwire_result *smartwire_catalog_export_ddl(c, database, schema, objects)` | result, or `NULL` | The DDL of the objects of one schema, in the order of the file: one row for each statement. |

## Session settings (#981)

The library applies NPS session settings (time zone, client name, priority, optimizer switches, query timeout and more) to every new connection. `smartwire-drivers/session-settings.json` is the list of settings, and `docs/session-settings.md` is the contract that all drivers follow. The library carries a copy of the catalog; `make check` fails when the copy differs (`tools/gen_session_catalog.py` writes it).

Four sources give settings, lowest first. A higher source replaces the value of a lower one, setting by setting.

1. The machine file `/etc/smartwire/session.conf`.
2. The user file `~/.smartwire/session.conf`.
3. The environment variables `SMARTWIRE_SESSION_<NAME>`, for example `SMARTWIRE_SESSION_TIME_ZONE=Europe/Warsaw`.
4. The connection: `smartwire_opts.session` with `smartwire_connect_opts2()`.

The files and the environment apply to every connect entry point. `SMARTWIRE_SESSION_MACHINE_FILE` and `SMARTWIRE_SESSION_USER_FILE` replace the file paths, and an empty value switches the file off. `SMARTWIRE_SESSION_CATALOG` names a site catalog that switches rows on or off or adds `SET` rows.

```c
const char *const sess[] = { "time_zone", "Europe/Warsaw",
                             "client_application_name", "Finance ETL",
                             "query_timeout", "600", NULL };
o.session = sess;
smartwire_conn *c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
```

- The library checks every name, value and file before any network I/O. An unknown name, an inactive row, a bad value, a name given twice in one source, or an unsafe file fails the connect, and no socket opens.
- A file is unsafe when it or its folder is a symbolic link, when it is group-writable or world-writable, or when its owner is wrong. The machine file and the site catalog must be owned by root. The user file must be owned by the current user or root.
- After the login the library runs one `SET` statement for each setting, in the `rule_order` of the catalog. A failed `SET` closes the connection, and the error gives the setting name, the server text and the source.
- No setting means no extra statement.
- `query_timeout` (seconds) is the default of `smartwire_set_query_timeout()`, which replaces it.
- The file format is the Python `configparser` format, as the Python driver reads it: `[section]` headers, `key = value`, `#` and `;` comments (also after a header), and an indented line continues the value of the key above it. Text after a header that is not a comment is refused.
- An older library ignores `smartwire_opts.session`. Check that `smartwire_libversion()` is 0.2.12 or later before you rely on it.
- (#1024) Before the settings, the library sends `SET CLIENT_VERSION = 'Release 12.0.5.0'` as the first statement of each session. NPS 11.2 refuses JSON, JSONB and JSONPATH columns to an older or missing client version.
- Limits: the library writes no DEBUG log of the applied settings (it has no logger), and it parses the site catalog on every connect.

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
| UTF-8 everywhere (LATIN9 transcoded in-library; LATIN1 or UTF-8 with `char_varchar_encoding`) | ✅ |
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

## CHAR and VARCHAR encoding (#948)

An NPS database stores CHAR, VARCHAR and VARFIXEDCHAR in one byte per
character, normally LATIN9 (ISO 8859-15). The library decodes these bytes to
UTF-8 with the encoding that `smartwire_opts.char_varchar_encoding` names.
NCHAR and NVARCHAR are always UTF-8, and this option does not change
them. JSON, JSONB and JSONPATH follow `json_encoding`
([JSON, JSONB and JSONPATH encoding](#json-jsonb-and-jsonpath-encoding-1063)).

| Value (case is ignored) | Decode |
|---|---|
| `NULL` (default), `"latin9"`, `"latin-9"`, `"iso-8859-15"` | LATIN9. Byte 0xA4 is `€`. |
| `"latin1"`, `"latin"`, `"iso-8859-1"` | LATIN1 (ISO 8859-1). Byte 0xA4 is `¤`. |
| `"utf8"`, `"utf-8"` | The bytes are UTF-8 text. Use this when an application wrote raw UTF-8 bytes into CHAR or VARCHAR columns. |

- Any other value, also `""`, fails the connect before any network I/O.
- Under `"utf8"`, a value whose bytes are not valid UTF-8 fails the
  statement. The error names the column and the first bad byte, and starts
  with `invalid character data (SQLSTATE 22021)`; `smartwire_sqlstate()`
  gives `22021`. The value never becomes NULL, an empty string or a
  replacement character. The library reads the server answer to its end
  first, so the next statement on the same connection works.
- When the server also sends an error after the bad value (for example a
  division by zero in a later row), the server error comes first, with its
  SQLSTATE, and the decode error follows after `; also: `. In a
  transaction, the transaction is then failed, as after any server error.
- In a stream, `smartwire_stream_next()` returns -1 at the bad row, but
  only after it has read and dropped the rest of the statement. It sends no
  cancel (the #816 decision: only `smartwire_cancel()` and the query timeout
  cancel). So a bad byte early in a big stream blocks the call for the whole
  transfer. Use `smartwire_set_query_timeout()` to limit that time.
- Only `smartwire_connect_opts2(opts, sizeof *opts, flags, ...)` reads the
  field, and only when the stated size covers it. The other entry points use
  LATIN9.
- Text rows (a SELECT with no FROM) carry the session encoding, UTF-8, so
  the option does not apply to them.

```c
smartwire_opts o;
memset(&o, 0, sizeof o);
o.host = "nps.example.com"; o.port = 5480; o.database = "DEVELOPMENT";
o.user = "admin"; o.password = "secret";
o.char_varchar_encoding = "utf8";
char err[512];
smartwire_conn *c = smartwire_connect_opts2(&o, sizeof o, 0, err, sizeof err);
```

## Catalog API and DDL reconstruction (#948)

The catalog queries and the DDL rules are data. The library holds a copy of
the shared file `smartwire-drivers/catalog-queries.json` (`make check` fails
when the copy is stale) and holds no catalog SQL of its own. For each key,
the library takes the first active row, in `rule_order`, whose `min_nps` and
`max_nps` hold the NPS version of the session. The library reads the version
once for each connection, with the query `nps_version` of the file.

```c
smartwire_result *t = smartwire_catalog_tables(c, NULL, "ADMIN", "SALES%");
for (int i = 0; t && i < smartwire_nrows(t); i++)
    printf("%s.%s\n", smartwire_value(t, i, 1), smartwire_value(t, i, 2));
smartwire_result_free(t);

const char *p[] = { "schema", "ADMIN", "relation", "SALES_2026", NULL };
smartwire_result *d = smartwire_catalog_ddl(c, "table", p);
if (!d) fprintf(stderr, "%s\n", smartwire_error(c));
for (int i = 0; d && i < smartwire_nrows(d); i++)
    puts(smartwire_value(d, i, 0));        /* CREATE TABLE ...; COMMENT ON ...; */
smartwire_result_free(d);
```

- A named function reads a name the way an SQL statement reads it. A plain
  name, and a plain LIKE pattern, folds to the case of the server (upper case
  on NPS): `"admin"` finds ADMIN. A name in double quotes keeps its case:
  `"\"MixedCase\""` finds MixedCase, and `""` is one quote. A quoted name
  that is not complete is an error and the library sends nothing. The
  library reads the `identifier_case` of the server once for each
  connection, and only for a plain name. `smartwire_catalog_query()` does not
  fold: it takes a name as NPS stores it. To use a name that a list
  returned, put it in double quotes. The library quotes an identifier and
  binds every other value as a literal.
- A pattern is a LIKE pattern. NPS takes the backslash as the escape
  character: `I948\_%` matches `I948_T` and not `I948XT`.
- `database` names another database of the same appliance. `NULL` is the
  current database.
- A failure is never an empty result. An unknown key or parameter, a
  required parameter with no value and an empty identifier return `NULL`,
  and the library sends nothing. A server error returns `NULL` with the
  server text. A lookup of one object that finds no row returns `NULL`
  ("no such object"). A list with no match returns a result with 0 rows.
- The result columns of each key are the `columns` of its row in the file.
- The DDL parameters: `table` and `external_table` take `schema` and
  `relation`; `view` takes `schema` and `view`; `procedure` takes `schema`, `procedure` and
  `arguments` (the text of the ARGUMENTS column, for example `(INTEGER)`);
  `synonym` takes `schema` and `synonym`; `sequence` takes `database`,
  `schema` and `sequence`.
- The DDL names the schema and not the database. A rule refuses an object
  that it cannot rebuild (a TEMP TABLE, an external table of the wrong kind
  for `"table"`, a fixed-length or compressed external table). The DDL of a
  table with a foreign key needs the referred table first.
- **Review the DDL of an object that another user owns before you run it.**
  A column default, a view definition and a procedure source are text that
  the owner wrote, and they run with your rights. The library refuses
  catalog text that would end its statement and start another one: a `;`
  outside a literal or a comment (one `;` at the end of a view definition
  is allowed), a literal, a quoted name or a comment with no end, and
  `END_PROC` in a procedure source. The library cannot judge what the text
  itself does.
- The new lists show the user-defined objects. To list the system objects
  too, call `smartwire_catalog_query()` with `"min_objid", "0"`. A user
  without the ADMIN privilege sees only some sessions, users and recent
  queries: a short list is a valid answer, not an error.
- A list reads the view of one database. The file also names an `_xdb` view
  for some lists; the library does not use it.
- Live proof on NPS 7.2 and 11.2 (`build/live_948_catalog_e2e`): for a
  table with keys, defaults, comments, DISTRIBUTE ON and ORGANIZE ON, a
  view, a synonym, a sequence and a procedure, the library built the DDL,
  dropped the object, ran the DDL and got the same DDL and the same catalog
  rows again.

### More lists, external table DDL and DDL export of a schema

Each call below returns a result, or `NULL` with `smartwire_error()`.

```c
smartwire_result *s = smartwire_catalog_table_sizes(c, NULL, "admin", "sales%");
smartwire_result *e = smartwire_catalog_external_table(c, NULL, "admin", "ext_sales");

const char *p[] = { "schema", "admin", "relation", "ext_sales", NULL };
smartwire_result *d = smartwire_catalog_ddl(c, "external_table", p);

const char *kinds[] = { "table", "view", NULL };          /* NULL: every kind */
smartwire_result *x = smartwire_catalog_export_ddl(c, NULL, "admin", kinds);
for (int i = 0; x && i < smartwire_nrows(x); i++)
    puts(smartwire_value(x, i, 0));                       /* one statement each */
```

- The DDL of an external table holds `DATAOBJECT` and the options of the
  `USING` clause. A rule refuses a fixed-length or compressed external
  table, a table with an option that the rule does not render, and a
  `DATAOBJECT` path with a single quote. The error gives the reason.
- `smartwire_catalog_export_ddl()` takes the order from the section
  `ddl.export` of the file: sequences, tables, external tables, views,
  procedures, synonyms. It does not export functions, aggregates, libraries
  or materialized views, and a schema that holds them is not an error.
- A schema that does not exist is an error (`"admin"` finds ADMIN;
  `"\"admin\""` finds no schema on an upper-case system). An existing schema
  with no object of the six kinds gives 0 rows.
- An empty `objects` list (`{ NULL }`) and a kind that the export does not
  hold are errors. The case of a kind does not matter.
- A rule that refuses a listed object, or a listed object that is gone, is
  an error that names the object. The call never skips an object and never
  returns a partial export.

## JSON, JSONB and JSONPATH encoding (#1063)

NPS 11.2 has no fixed wire encoding for JSON, JSONB and JSONPATH values
(measured). When every character of a value exists in LATIN9, the server
sends the value in LATIN9. When one character does not, the server sends the
UTF-8 bytes of the whole value. The wire has no marker. NPS 7.2 has no JSON
types.

`smartwire_opts.json_encoding` selects the decode:

| Value (case is ignored) | Decode |
|---|---|
| `NULL`, `"auto"` | UTF-8 when the bytes are valid UTF-8, else LATIN9. Never an error. The default. |
| `"utf8"`, `"utf-8"` | UTF-8 only. Other bytes fail the statement with `(SQLSTATE 22021)` and the column. The connection stays open, and the error alone does not fail an open transaction. |
| `"latin9"`, `"latin-9"`, `"iso-8859-15"` | LATIN9 only. Never an error. |

- Any other value, also `""`, fails the connect before any network I/O.
- The rule is the same for table rows and for text rows (a cast with no
  FROM).
- Limit of the server under `auto`: a LATIN9 value whose bytes are also
  valid UTF-8 (for example the two characters of the bytes `c3 a9`) reads as
  the UTF-8 character. The bytes cannot show this case.
- Only `smartwire_connect_opts2()` reads the field, and only when the stated
  size covers it. The other entry points use `auto`.

## Cancel and the complete answer (#1065)

A CancelRequest that reaches NPS after the end of a statement, while a
transaction is open, aborts that transaction (measured on NPS 11.2). The
server then sends a late error after the answer. So the query timeout,
`smartwire_cancel()` and `smartwire_cancel_signal()` follow these rules:

- The library sends the cancel at once when the query thread waits for the
  server, when an external-table load sends its file, or when a cancel of
  this statement went out before.
- When bytes of the answer are already received, the library holds the
  cancel and reads on. It sends the held cancel at the first of: no byte for
  5 ms; 8 MiB read; 1 s of reading; 30 s of wall-clock time. A timer thread
  of the library keeps the 30 s bound, also when the caller does not read (a
  paused stream).
- When the reader reads the end of the answer first, the cancel is void:
  nothing is sent, and the call returns its result.
- A held cancel that cannot be sent later gives a WARNING on stderr, and the
  statement runs on. The same holds for the cancel of a query timeout.
- A cancel can still cross a complete answer, for example at the 30 s
  bound. In a transaction the library then reads the late error: it waits at
  most 0.5 s at the end of the call and looks again before the next
  statement. The call fails as a cancelled call (SQLSTATE `57014`), the
  transaction is FAILED, and the connection stays open. The next statement
  fails with `25P02`. A COMMIT is rolled back and fails with `40000`.
  ROLLBACK works.

## Failed local-file load (#292)

When the library cannot read the client file of a load (or `local_data_dir`
refuses it), it sends the fixed 12-byte ERROR frame (no path, no errno text),
reads the answer of the server to its end and keeps the connection. The error
holds the local reason and the server text.

## Parser abort and the load guard (batch B2)

A load that reaches its `MAXERRORS` limit gets `x` (parser abort), `e` (log
files), `E` (the reason) and `Z` from the server. The library reads on to `Z`,
raises the server error and keeps the connection. It sends no cancel for an
answer that ends by itself. The drain after a cancel or an error also reads
`x`, `e` and a late `l` file request (answered with the ERROR frame) to `Z`.

A bulk load that a binding builds on this library calls:

```c
int smartwire_load_guard_begin(smartwire_conn *c, const char *file, const char *workdir);
int smartwire_load_guard_end(smartwire_conn *c);
```

Between the two calls the server may read only `file` (same device and inode;
a link or any other file is refused and the statement fails), may not unload,
and its `.nzlog` and `.nzbad` files go only into `workdir` (mode 0600, never
replaced, never into `local_data_dir`). A log that cannot be written is
skipped with a warning; the load stays a success. `smartwire_load_guard_end()`
returns 1 when the server read the file to its end, 0 when it never did (the
caller must treat that as an error), and -1 when no guard was set.

A `--` comment ends at the first CR or LF in every scanner of the library
(placeholders, first keyword, statement separators, DDL text check, SET
DATESTYLE guard), as NPS reads it. The SET DATESTYLE guard also reads a
double-quoted parameter name by its content.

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
