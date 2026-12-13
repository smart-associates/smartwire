# netezza.R - pure base-R driver for IBM® Netezza®

Query IBM Netezza (NPS) from R with **zero packages**: no CRAN installs, no
ODBC, no RJDBC/Java. The NPS wire protocol is implemented in one base-R
file - including the login-handshake hashes, because base R has no
raw-bytes digest and enterprise networks often cannot reach CRAN.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

TLS and Kerberos login (#988) are the exception to "base R only": base R has
no TLS socket and no GSS-API. The installed package has a small C file that
links to OpenSSL and to the krb5 GSS-API library. See
[TLS](#tls-988) and [Kerberos](#kerberos-988).

## Install

The driver is an R package (#988): the DBI backend plus the low-level
`sw_*` functions. Install it from this folder:

```sh
R CMD INSTALL smartwire-drivers/smartwire-r
```

or, from R, `install.packages("smartwire-drivers/smartwire-r", repos = NULL,
type = "source")`. The package needs the CRAN packages DBI, bit64, blob and
hms.

The package has compiled code (`src/smartwire.c`, `src/decode.c`), so the
install needs a C compiler. For TLS and Kerberos it also needs the development files of two
system libraries:

| Feature | Debian, Ubuntu | RHEL, Fedora | macOS (Homebrew) |
|---|---|---|---|
| TLS (OpenSSL 1.1.1 or later) | `libssl-dev` | `openssl-devel` | `openssl` |
| Kerberos (krb5 GSS-API) | `libkrb5-dev` | `krb5-devel` | `krb5`, or the GSS framework of the system |

The `configure` script finds them with `pkg-config` (then `krb5-config`,
then a compile test) and prints one line with the result:

```
smartwire configure: TLS (OpenSSL): yes; Kerberos (GSS-API): yes
```

A library that is not found does not stop the install. The package then
builds without that feature and prints a note. `sw_connect()` refuses the
feature with a clear error before it opens a connection. It never gives an
unsecured session to a caller who asked for TLS. Password login over an
unsecured session needs no system library.

| Environment variable at install time | Effect |
|---|---|
| `OPENSSL_CFLAGS`, `OPENSSL_LIBS` | Replace the detection of OpenSSL. |
| `KRB5_CFLAGS`, `KRB5_LIBS` | Replace the detection of the GSS-API library. |
| `SMARTWIRE_R_WITHOUT_TLS=1`, `SMARTWIRE_R_WITHOUT_KERBEROS=1` | Build without the feature. |
| `SMARTWIRE_R_REQUIRE_TLS=1`, `SMARTWIRE_R_REQUIRE_KERBEROS=1` | Stop the install when the feature cannot be built. Use these in an automated build that must have the feature. |
| `SMARTWIRE_R_OPENSSL_DIRS` | The folders that configure searches for OpenSSL when pkg-config does not know it. The default is `/opt/R/<arch>` (the CRAN macOS toolchain), then the Homebrew folders. |

On Windows (`configure.win`) the package links the static OpenSSL of Rtools
(Rtools 4.5 or later), so TLS works there too. The transport uses Winsock.
For `ssl_verify` without `ssl_root_cert` the Windows build trusts the "ROOT"
certificate store of the current user. It skips a root certificate that is
also in the "Disallowed" store. This filter applies to root certificates
only: an intermediate or server certificate in "Disallowed" is not refused.
When the "Disallowed" store cannot be opened, the driver warns and loads
the roots without the filter. Windows downloads public roots on demand; a root that
Windows did not download yet is not in that store, so the verification
then fails closed. The Windows build never reads an OpenSSL configuration
file or the default certificate folder of OpenSSL, because on Windows any
local user can create that folder. This guard needs the static OpenSSL of
Rtools: with a shared OpenSSL that another package already initialised,
the configuration is read already. Rtools has no GSS-API library, so the Windows
build has no Kerberos: `kerberos = TRUE` stops with a clear error. Use Linux
or macOS for Kerberos login.

Where no package can be installed, the driver still works with base R and
one `source()` line. It gives the `sw_*` functions only (no DBI, no TLS, no
Kerberos: these stop with a clear error). Keep the
folders `R/` and `inst/` together: `R/smartwire.R` loads `R/session.R` (the
session settings), which reads `inst/session-settings.json`. For the catalog
functions, also run `source()` on `R/catalog.R`:

```r
source("/path/to/smartwire-drivers/smartwire-r/R/smartwire.R")
```

## DBI (#988)

```r
library(DBI)
con <- dbConnect(smartwire::Smartwire(), host = "nps-host", dbname = "DEV",
                 user = "admin", password = "secret")

dbGetQuery(con, "SELECT id, name, created FROM customers WHERE id = ?",
           params = list(42L))

res <- dbSendQuery(con, "SELECT * FROM big_table")
while (!dbHasCompleted(res)) {
  chunk <- dbFetch(res, n = 10000)     # at most 10000 rows in memory
}
dbClearResult(res)

dbWithTransaction(con, {
  dbExecute(con, "UPDATE t SET active = false WHERE id = ?", params = list(7L))
  dbWriteTable(con, "T_COPY", mtcars, overwrite = TRUE)
})
dbDisconnect(con)
```

- `dbConnect()` takes `host`, `dbname` (or `database`), `user`, `password`,
  `port` and every argument of `sw_connect()` (`query_timeout`,
  `char_varchar_encoding`, ...). `bigint` sets the R type of BIGINT:
  `"integer64"` (default, exact), `"numeric"`, `"integer"` (`NA` with a
  warning outside the 32-bit range) or `"character"`.
- NPS folds an unquoted name to upper case: `SELECT 1 AS a` gives the column
  `A`. `fold_names = TRUE` in `dbConnect()` gives such names in lower case,
  and quotes a lower-case name in upper case (`dbWriteTable(con, "sales", df)`
  makes `SALES`, which plain SQL finds). The default `FALSE` keeps the names
  of the server.
- Columns are typed from the type OID of each column: BOOLEAN is logical;
  BYTEINT, SMALLINT and INTEGER are integer; BIGINT follows `bigint`; REAL,
  DOUBLE and NUMERIC are numeric (NUMERIC above 15 digits loses precision:
  use the `sw_*` functions for the exact text); DATE is `Date`; TIMESTAMP is
  `POSIXct` in UTC; TIME is `hms`; VARBINARY is `blob`; INTERVAL, TIMETZ,
  JSON and the text types are character. A value that does not convert is an
  error, never a silent `NA`.
- `dbSendQuery()` streams one statement: `dbFetch(res, n)` reads at most `n`
  rows from the socket. A text of several statements is read whole, and the
  result holds the rows of the last row set. One result is open on a
  connection at a time: a new statement closes the open result with a
  warning. `dbClearResult()` before the end reads the rest and drops it, with
  no cancel. `sw_cancel(res)` cancels it on the server.
- Parameters use `?`. NPS has no server-side bind on this channel, so the
  driver writes each value as a SQL literal: strings with each quote
  doubled, numbers as the shortest text that reads back as the same double,
  `Date`, `POSIXct` and `hms` with a cast. `NaN` and `Inf` are errors. A
  parameter vector of length n runs the statement n times (500 statements in
  one round trip); `dbGetRowsAffected()` gives the total from the server
  tags.
- `dbBegin()`, `dbCommit()`, `dbRollback()` and `dbWithTransaction()` use the
  transaction rules below: a `dbCommit()` of a failed transaction rolls back
  and fails with SQLSTATE 40000.
- `dbWriteTable()` runs in one transaction (or in the open one of the
  caller): CREATE TABLE (or TEMP TABLE), then INSERT statements, 500 for each
  round trip. It checks the inserted count from the server. A character
  column becomes `NVARCHAR(n)` with n from the data (at least 255, at most
  16000), so every Unicode character fits.
- `dbListTables()` and `dbExistsTable()` read the catalog queries of
  `catalog-queries.json` (tables and views of the current schema). A string
  name is one identifier with its exact case; use `DBI::Id(schema = , table = )`
  for another schema.
- `sw_notices(con)` gives the NOTICE texts of the last statement (at most
  100), for a DBI connection too.

## Quick start

```r
source("R/smartwire.R")

con <- sw_connect("nps-host", "DEVELOPMENT", "admin", "secret")

df <- sw_query(con, "SELECT id, name FROM customers")
# a data.frame of character columns; NA = SQL NULL; attr(df, "oids") has types

# injection-safe '?' parameters
df <- sw_query_params(con, "SELECT * FROM customers WHERE name = ?",
                      list("O'Brien"))

n <- sw_execute(con, "UPDATE customers SET active = false WHERE id = 42")

sw_close(con)
```

## API reference

You load the driver with `source()`. It defines the public functions `sw_*`
and `print.smartwire_result`. Names that start with a dot are internal. For
the rules of transactions, timeout, cancel and unload, see
[Transactions, empty SQL and multi-statement text](#transactions-empty-sql-and-multi-statement-text)
and [Long statements, timeouts, interrupts and close](#long-statements-timeouts-interrupts-and-close).
For streaming, see [Streamed results](#streamed-results-816).

### `sw_connect()`

```r
sw_connect(host, database, user, password = NULL,
           port = 5480L, security_level = 0L,
           local_data_dir = NULL, query_timeout = NULL,
           unload_overwrite = FALSE, unload_timestamp = FALSE,
           drain_seconds = NULL, char_varchar_encoding = "latin9",
           json_encoding = "auto", session = NULL,
           ssl_verify = NULL, ssl_root_cert = NULL,
           require_forward_secrecy = FALSE, kerberos = FALSE)
```

Returns the connection, an environment. A bad argument stops with an error
before any network I/O.

| Argument | Type | Default | Purpose |
|---|---|---|---|
| `host` | character | required | Netezza host name. The driver resolves it once. |
| `database` | character | required | Database name. |
| `user` | character | required | User name. |
| `password` | character or `NULL` | `NULL` | Password. Not used with `kerberos = TRUE`. When the server asks for a password and there is none, the connect stops with an error. |
| `port` | integer | `5480L` | Appliance port. |
| `security_level` | whole number 0..3 | `0L` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` require TLS. See [TLS](#tls-988). |
| `local_data_dir` | character or `NULL` | `NULL` | Confines external-table file access to this directory. |
| `query_timeout` | positive number (s) or `NULL` | `NULL` | Longest run of a statement. `NULL` waits as long as the socket lives. At the limit the driver cancels and raises an error with sqlstate `57014`. |
| `unload_overwrite` | logical | `FALSE` | Replace an existing unload file. Only `TRUE` counts. |
| `unload_timestamp` | logical | `FALSE` | Write to `NAME.YYYYMMDD-HHMMSS` when the unload name is taken. Only `TRUE` counts. |
| `drain_seconds` | positive number (s) or `NULL` | `NULL` | Longest wait with no data when the driver drains an answer after an early end of a streamed result. `NULL` uses the R option `smartwire.drain_seconds`, else 60. |
| `char_varchar_encoding` | character | `"latin9"` | Encoding of the bytes of CHAR, VARCHAR and VARFIXEDCHAR columns: `"latin9"`, `"latin1"` or `"utf8"`. See [CHAR and VARCHAR encoding](#char-and-varchar-encoding-955). |
| `json_encoding` | character | `"auto"` | Decode of JSON, JSONB and JSONPATH values: `"auto"`, `"utf8"` or `"latin9"`. See [JSON, JSONB and JSONPATH](#json-jsonb-and-jsonpath-1063). |
| `session` | named list or `NULL` | `NULL` | NPS session settings for this connection. See [Session settings](#session-settings-988). |
| `ssl_verify` | `"none"`, `"ca"`, `"full"` or `NULL` | `NULL` | The check of the server certificate. `NULL` means `"none"`, or `"ca"` when `ssl_root_cert` is set. See [TLS](#tls-988). |
| `ssl_root_cert` | character or `NULL` | `NULL` | Path of a PEM file with the appliance certificate or its CA. |
| `require_forward_secrecy` | logical | `FALSE` | `TRUE` refuses a TLS session without forward secrecy, and an unsecured session. |
| `kerberos` | logical | `FALSE` | `TRUE` logs in with the Kerberos ticket of the caller. See [Kerberos](#kerberos-988). |

```r
con <- sw_connect("nps-host", "DEV", "admin", "secret", query_timeout = 300)
```

After the login, `sw_connect()` sends `SET CLIENT_VERSION = 'Release 12.0.5.0'`
as the first session statement (#1024). NPS 11.2 then sends JSON, JSONB and
JSONPATH values as their real types (OIDs 2652, 2653 and 2654). Without it,
NPS 11.2 refuses them with "Client does not support JSON datatype". NPS 7.2
accepts the statement. When the server refuses it, the connect fails.

### Functions

| Function | Returns | Purpose |
|---|---|---|
| `sw_query(con, sql)` | `data.frame`, or `NULL` invisibly | Run `sql`. Columns are character, `NA` is SQL NULL, and `attr(df, "oids")` holds the type OIDs. A text with several statements gives the rows of the last statement that returns rows. |
| `sw_query_multi(con, sql)` | list of lists | One list for each statement: `data` (data.frame or `NULL`), `tag` (command tag or `NA`) and `update_count`. |
| `sw_query_params(con, sql, params)` | as `sw_query` | Run `sql` with `?` placeholders. `params` is a list of single values. `NULL` and `NA` bind as NULL. A raw vector binds as bytes. |
| `sw_execute(con, sql)` | integer | Total row count of INSERT, UPDATE and DELETE (`0` when there is none). |
| `sw_update_count(con)` | integer | Row count of the last call. `-1` when there is none. |
| `sw_transaction_status(con)` | character | `"idle"`, `"active"`, `"failed"` or `"closed"`. |
| `sw_close(con)` | `TRUE`, invisibly | Close the connection. It cancels and drains a running statement first. |
| `sw_send_query(con, sql, timeout = con$query_timeout)` | `smartwire_result` | Start a streamed result for one statement. `timeout` is in seconds: the total wait for the server. |
| `sw_column_info(res)` | `data.frame` | Columns `name` and `oid` of a streamed result. |
| `sw_fetch(res, n = 1000L)` | `data.frame` | Next rows, at most `n`. `n = -1` or `Inf` reads all the rest. After the end, a data.frame with 0 rows. |
| `sw_has_completed(res)` | logical | `TRUE` when the answer has ended and every row was fetched. |
| `sw_clear_result(res)` | logical, invisibly | End a streamed result. It reads the rest of the answer and drops it, with no cancel. `TRUE` when the connection is usable. |
| `sw_cancel(res)` | logical, invisibly | Cancel a streamed result on the server, then drop the rest. `TRUE` when the connection is usable. A DBI result of `dbSendQuery()` works too. |
| `sw_notices(con)` | character | NOTICE texts of the last call, oldest first, at most 100 (#988). A DBI connection works too. |

Errors: every error of a query call has the class `smartwire_error`, with the
fields `message`, `results`, `sqlstate` and `rule`. `results` holds the results
of the statements before a failed one in a multi-statement text. `sqlstate`
comes from the `error-rules.json` table, or the driver sets it (`25P02`,
`40000`, `08006`, `57014`); it is `NULL` when no rule matches. Parameter errors
(a missing or extra parameter, `NaN`, `Inf`, a value that is not one item)
stop with an ordinary error.

```r
rs <- tryCatch(sw_query_multi(con, "SELECT 1 AS a; SELECT 2 AS b"),
               smartwire_error = function(e) e$results)

res <- sw_send_query(con, "SELECT id, name FROM big_table")
while (!sw_has_completed(res)) {
  df <- sw_fetch(res, 5000)
}
sw_clear_result(res)
```

### R options

| Option | Default | Purpose |
|---|---|---|
| `smartwire.cancel_seconds` | `5` | Seconds that the driver waits for the server to close the cancel connection. |
| `smartwire.drain_seconds` | `10` for the drain after a cancel or at close, `60` for the drain after an early end of a streamed result | Longest wait for the rest of an answer. The `drain_seconds` argument of `sw_connect()` overrides the value for streamed results. |

## CHAR and VARCHAR encoding (#955)

NPS stores CHAR, VARCHAR and VARFIXEDCHAR in one byte for each character.
The bytes are normally LATIN9. Some databases hold LATIN1 bytes or raw UTF-8
bytes in these types. The argument `char_varchar_encoding` of `sw_connect()`
tells the driver how to decode them. The driver returns each string marked
UTF-8.

| Value | Also accepted | Decode |
|---|---|---|
| `"latin9"` (default) | `"latin-9"`, `"iso-8859-15"` | ISO 8859-15. Byte `0xA4` is the euro sign. |
| `"latin1"` | `"latin"`, `"iso-8859-1"` | ISO 8859-1. Byte `0xA4` is the currency sign. |
| `"utf8"` | `"utf-8"` | UTF-8. |

- The driver ignores the case of the value.
- An unknown value stops `sw_connect()` with an error before any network I/O.
  The driver never uses LATIN9 in its place.
- NCHAR, NVARCHAR, JSON, JSONB and JSONPATH are always UTF-8. The argument
  does not change them.
- A query with no FROM sends its values as text in the session encoding
  (UTF-8). The argument does not change them.
- An untyped literal column (type code 18) decodes like VARCHAR, with this
  argument: NPS sends it in the database encoding.
- (#1004) Bytes that are not valid UTF-8 in an NCHAR, NVARCHAR, JSON, JSONB
  or JSONPATH value, or in a value of a query with no FROM, raise a
  `smartwire_error` with sqlstate `22021` under every value of the argument.
  The rules of the next item apply.
- Under `"utf8"`, bytes that are not valid UTF-8 raise a `smartwire_error`
  with sqlstate `22021`. The text names the column and the first bad byte.
  The driver reads the answer to its end before it raises, so the connection
  stays usable and an open transaction stays open. The driver never gives
  `NA`, an empty string or a replacement character for such bytes.

```r
con <- sw_connect("nps-host", "DEV", "admin", "secret", char_varchar_encoding = "utf8")
```

## JSON, JSONB and JSONPATH (#1063)

NPS 11.2 has no fixed encoding for these types. It sends a value in LATIN9
when every character of the value exists in LATIN9. It sends the value in
UTF-8 when one character does not exist in LATIN9. The wire has no marker.

With `json_encoding = "auto"` (the default) the driver decodes the bytes as
UTF-8. When the bytes are not valid UTF-8, it decodes them as LATIN9. This
never raises an error.

- `json_encoding = "utf8"` forces UTF-8. Bytes that are not valid UTF-8 raise
  an error with `sqlstate` 22021.
- `json_encoding = "latin9"` forces LATIN9.

Limit of `"auto"`: a LATIN9 value whose bytes are also valid UTF-8 reads as
the UTF-8 text. Example: the LATIN9 text `Ã©` has the bytes `c3 a9`, and the
driver returns `é`. The bytes cannot show this case.

NCHAR and NVARCHAR are always strict UTF-8. NPS 7.2 has no JSON types.

## Session settings (#988)

The driver can set NPS session settings on every new connection: time zone,
client names, priority, optimizer switches and more. `sw_session_settings()`
lists them.

```r
con <- sw_connect("nps-host", "DEV", "admin", "secret",
                  session = list(time_zone = "Europe/Warsaw", priority = "LOW"))
```

With DBI, give the same `session` argument to `dbConnect()`.

The driver reads settings from four places. A later place wins, setting by
setting:

1. The machine file `/etc/smartwire/session.conf`.
2. The user file `~/.smartwire/session.conf`.
3. Environment variables `SMARTWIRE_SESSION_<NAME>`, for example
   `SMARTWIRE_SESSION_TIME_ZONE=Europe/Warsaw`.
4. The `session` argument.

The files use INI format. A `[host:port/database]` section wins over
`[default]` for that connection.

```ini
[default]
time_zone = Europe/Warsaw

[nps-host:5480/DEV]
priority = LOW
```

The driver refuses a file that another user could change. Root must own the
machine file. You or root must own the user file. No file may be
group-writable or world-writable. The file and its folder must not be
symbolic links. Every folder on the path must belong to root or to the file
owner, and another user may write a folder only when it has the sticky bit.

On Windows the driver refuses every session file that exists, because base R
cannot read file owners and access rights. There, use the environment
variables or the `session` argument.

A bad name or value stops `sw_connect()` before it opens a socket. When the
server refuses a setting, the driver closes the connection. The error names
the setting, the server text and the source.

`query_timeout` is a client setting. The `query_timeout` argument wins over
it. `SMARTWIRE_SESSION_CATALOG` can name a site catalog that switches rows on
or off, or adds `SET` rows. `options(smartwire.debug = TRUE)` shows each
applied setting.

## Catalog and DDL (#1018)

These functions read the NPS catalog. Each takes an `sw_connect()` connection
or a DBI connection, and returns a data.frame of text columns.

```r
sw_databases(con)
sw_schemas(con)
sw_tables(con, pattern = "SALES%")            # a LIKE pattern
sw_views(con); sw_procedures(con); sw_synonyms(con); sw_sequences(con)
sw_columns(con, "ORDERS", schema = "ADMIN")
sw_keys(con, "ORDERS")                        # primary, unique and foreign keys
cat(sw_ddl(con, "table", "ORDERS", schema = "ADMIN"))
```

- Names are the names as NPS stores them: an unquoted name is upper case.
  `sw_like_escape()` makes a pattern that matches one name exactly.
- `all_databases = TRUE` lists the objects of every database, where the
  function has that argument.
- `sw_ddl()` gives the CREATE statement of a table (columns, types, NOT NULL,
  DEFAULT, constraints, DISTRIBUTE ON, ORGANIZE ON), a view, a procedure, a
  synonym or a sequence. `sw_ddl_statements()` gives the statements one by one.
- Every query and DDL rule comes from the file `inst/catalog-queries.json`.
  The R option `smartwire.catalog_file` names another file.
- A failed read is an error, never an empty result. An object that does not
  exist is an error of class `smartwire_not_found`.
- Booleans come back as the text `true` or `false`.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ exact BIGINT + NUMERIC(38) via digit arithmetic |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| Session settings, catalog functions and DDL reconstruction | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |
| TLS: security levels 0..3, `ssl_verify` none / ca / full, TLS 1.2 floor, forward-secrecy option | ✅ with the installed package on Linux and macOS (OpenSSL); see "TLS" below |
| Kerberos authentication (mutual authentication required) | ✅ with the installed package on Linux and macOS (krb5); see "Kerberos" below |

## Unload to an existing file (#656)

An unload (an external table or `REMOTESOURCE` write to a client file)
creates a new file. When the file exists, the statement fails with the path
and the option name, and the file keeps its content. Call
`sw_connect(..., unload_overwrite = TRUE)` to replace an existing file. An
existing FIFO is always accepted.
With `unload_timestamp = TRUE`, an unload to a taken name writes to `NAME.YYYYMMDD-HHMMSS`
(local time), then `.2`, `.3`, ..., and a warning names that file.
`unload_overwrite = TRUE` wins when both options are set.
When an unload fails, the driver removes the file that the statement
created (the default name or the timestamp name), so a retry works and no
partial file stays (#862). It removes the file only when the name still
points at that file: no symbolic link, the same mode, and exactly the bytes
that the driver wrote. Base R has no fstat() and shows no inode, so a file
swapped in with the same size and mode cannot be detected. The original
error stays the error; when the driver does not remove the file, a warning
joins the error text. Overwrite mode, a FIFO and the log, bad and stats
files are never removed.

Known limits: base R has no O_NOFOLLOW open and cannot fstat an open
connection. The driver checks the name (link, size, mtime, mode) before and
after the open. A symbolic link swapped in for the open and swapped back
before the second check is NOT detected: then the data goes to the link
target. Use a driver with O_NOFOLLOW (Julia, C, Python, Go) or
`local_data_dir` in a directory that other users cannot write when that
matters. A FIFO opens only when a reader is attached; when the reader leaves
during the open, the first write fails with an error. A log or bad file that the server names is
never replaced, never appended to and never follows a symbolic link. When
the name exists, the driver writes the log to the first free name of
`NAME.2`, `NAME.3`, ..., and a warning names that file. The load succeeds.

## Transactions, empty SQL and multi-statement text

NPS sends no transaction status, so the driver keeps it from the command
tags. `sw_transaction_status(con)` gives `"idle"`, `"active"`, `"failed"` or
`"closed"` (the connection is closed or broken).

- After a statement fails inside `BEGIN ... `, every later statement but
  `ROLLBACK` fails with SQLSTATE 25P02, and the driver sends nothing. NPS
  itself ignores such statements and answers them as if they worked.
- `COMMIT` of a failed transaction: the driver sends `ROLLBACK` in its place
  and fails with SQLSTATE 40000 ("rolled back, not committed").
- A `COMMIT` (also `COMMIT WORK`, also not the first statement of the text)
  that the server answers with the tag `ROLLBACK` fails with SQLSTATE 40000.
- NPS answers the `COMMIT` of a transaction that the server aborted with the
  tag `COMMIT` and the notice "transaction is aborted, COMMIT ignored". The
  server rolled back, so the driver fails with SQLSTATE 40000 and the notice
  text, also when the connection fails after the notice.
- When the connection fails before the answer to a `COMMIT` of the text
  arrives, the call fails with SQLSTATE 08007 ("commit outcome unknown"):
  the server may have committed. The driver sends nothing more, and later
  calls fail with "connection is closed". When the `COMMIT` tag arrived
  before the failure, the `COMMIT` is committed. Other link failures give
  SQLSTATE 08006 and `e$results` of the statements that completed.
- Empty or blank SQL fails with "empty SQL statement", and the driver sends
  nothing.
- A multi-statement text: `sw_query()` gives the rows of the LAST statement
  that returns rows. `sw_query_multi()` gives one result per statement, in
  order (`data`, `tag`, `update_count`). When a statement fails, the call
  fails with the first error. `e$results` holds the results before the
  failure.
- The row count of a multi-statement text (`sw_update_count()`, and the value
  of `sw_execute()`) is the TOTAL of its INSERT, UPDATE and DELETE statements
  (#635): `insert 3 rows; update 2 rows; select 1` gives 5. A text with none
  of them gives -1 (`sw_execute()`: 0). Before #635 it was the count of the
  last statement that had one.
- Every error of `sw_query()`, `sw_query_multi()`, `sw_execute()` and
  `sw_query_params()` has class `smartwire_error`. `e$sqlstate` is `"25P02"`,
  `"40000"`, `"08007"`, `"08006"` or `"57014"` for the errors in this file.
- (#817) A server error also has a SQLSTATE. NPS sends only the text, so the
  driver maps the text with the rows of `error-rules.json`, the same table as
  the sync Python driver: "relation does not exist" gives `"42P01"`, "Divide
  by 0" gives `"22012"`. `e$rule` is the `rule_order` of the row that matched.
  The message stays the server text. A text that no row matches gives
  `e$sqlstate` `NULL`.

## Streamed results (#816)

`sw_query()` reads the whole answer into memory: 1,000,000 narrow rows need
hundreds of MB. For a large result, read it in batches:

```r
res <- sw_send_query(con, "SELECT id, name FROM big_table")   # timeout = query_timeout
while (!sw_has_completed(res)) {
  df <- sw_fetch(res, 5000)        # at most 5000 rows, as sw_query() gives them
}
sw_clear_result(res)
```

- The driver reads rows from the socket only when `sw_fetch()` asks for them.
  It holds at most the rows of one fetch. `sw_fetch(res, -1)` reads all the
  rest, and memory grows again.
- `sw_column_info(res)` gives the column names and type OIDs.
- The `timeout` of `sw_send_query()` counts only the time that the driver
  waits for the server. The time of your code between two fetches does not
  count. At the timeout, the driver sends the cancel request, reads the rest,
  and fails with SQLSTATE 57014.
- `sw_clear_result()` before the end sends NO cancel. The driver reads the
  rest of the answer and drops it. A server error in the stream and
  `sw_close()` with an open result do the same. Only `sw_cancel(res)` and
  the timeout send a cancel.
- The drain has a no-data limit that restarts at each message:
  `sw_connect(..., drain_seconds = 120)`, else
  `getOption("smartwire.drain_seconds")`, else 60 s. A slow server that
  sends a message within each limit is no error. When the limit passes, the
  driver closes the connection and raises an error (SQLSTATE 08006) from
  `sw_clear_result()`, `sw_fetch()` or `sw_close()`. The server may still
  run the statement then, and it rolls back an open transaction. Garbage
  collection gives the same text as a warning.
- While a result is open, every other statement on the connection fails with
  a "busy" error and sends nothing. Fetch to the end, or clear the result.
- A Ctrl-C during `sw_fetch()` is an early end too: the driver reads the rest
  with no cancel, then signals the interrupt again.
- When the connection breaks in the middle, `sw_fetch()` fails with SQLSTATE
  08006. A broken stream never reads as a normal end.
- `sw_send_query()` takes one statement. Use `sw_query_multi()` for more.

## Long statements, timeouts, interrupts and close

- With no `query_timeout`, the driver waits for the answer as long as the
  socket is alive. A long `INSERT ... SELECT` or CTAS that sends nothing for
  minutes is not a failure.
- `sw_connect(..., query_timeout = 30)` stops a statement after 30 s. The
  driver sends the NPS cancel request (with the key of the session), reads
  the answer to its end, and fails with SQLSTATE 57014. The connection stays
  usable. An interrupt (Ctrl-C) does the same, on a cleartext connection
  and on a TLS connection: the driver sees it within the wait for the
  answer, not only when the answer comes. A second Ctrl-C does not
  stop this drain: the driver reads to the end of the answer, or to the
  drain deadline (`getOption("smartwire.drain_seconds", 10)` s; the cancel
  request goes once more at half of it). Only at the deadline does it close
  the connection.
- `sw_close()` of a connection that a statement may still use (after a
  broken answer, or after an interrupt in the cancel step) first sends the
  cancel request, then reads the answer to its end or to the same deadline,
  and only then closes. A Ctrl-C does not cut this. When the driver lost
  its place in the stream, it reads to end of file or to the deadline:
  silence alone does not end the wait. NPS 7.2 restarts when a client closes
  its socket during a statement.
- Garbage collection of an unreferenced connection does the same, so one
  garbage collection can wait for about 20 s in the worst case for a busy
  connection (two cancel requests of up to 10 s each: 5 s to connect and 5 s
  to wait for the close; the 10 s drain deadline begins before the first). Call
  `sw_close()` yourself.
- `sw_connect()` resolves the host name once (`utils::nsl()`, on Unix), and
  the session and the cancel request both use that IPv4 address. On Windows,
  or for a host with no IPv4 address, both use the host name, and the cancel
  request does its own lookup: with a round-robin name it can reach another
  server.
- With `options(warn = 2)`, the warnings of the cancel and close steps
  become messages, so that they cannot stop a close halfway.
- No cancel after the complete answer (#1069). A cancel request that
  reaches NPS after the end of a statement rolls back an open transaction.
  So before the first cancel of a statement, the driver reads the bytes that
  it has already received. When they hold the end of the answer, the driver
  sends no cancel and the result stands. It sends the cancel when the socket
  is empty for 5 ms, after 8 MiB, or after 1 s of reading.
- When a cancel still crosses the end of an answer inside a transaction, NPS
  11.2 sends one more error. The driver reads it, marks the transaction
  failed and raises SQLSTATE 57014. The connection stays open. Each later
  statement of the transaction looks for such an error first: a `COMMIT`
  then rolls back and raises SQLSTATE 40000.

## BOOLEAN and VARBINARY with no FROM (#669)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `"true"` or `"false"`, VARBINARY is lower-case hex text (`"00ff"`). A
VARBINARY text that is not `X'<hex>'` is an error.

## TCP keepalive (#257)

The R driver does not set TCP keepalive, and it has no `tcp_keepalive_idle`,
`tcp_keepalive_interval` or `tcp_keepalive_count` option. Base R
`socketConnection()` has no way to set `SO_KEEPALIVE`, `TCP_KEEPIDLE`,
`TCP_KEEPINTVL` or `TCP_KEEPCNT`, and this driver uses only base R. The
socket keeps the operating system default: no keepalive probe at all.

- The driver finds a dead peer on an idle connection only at the next
  statement. A system-wide keepalive setting (for example
  `net.ipv4.tcp_keepalive_time` on Linux) does not help: it applies only
  to sockets that set `SO_KEEPALIVE`.
- Keep a firewall or NAT idle timeout above your longest gap between
  statements. After a long gap, open a new connection.

## TLS (#988)

TLS needs the installed package, built with OpenSSL (see [Install](#install)).
The rules are those of the other SmartWire drivers.

| `security_level` | Meaning | Result when the server has no TLS |
|---|---|---|
| `0` (default) | Prefer an unsecured session. | Unsecured session. |
| `1` | Only an unsecured session. | Unsecured session. |
| `2` | Prefer TLS. | Unsecured session. |
| `3` | Require TLS. | Error. Nothing of the login is sent. |

```r
# TLS with a certificate check: the usual choice for an appliance
con <- sw_connect("nps-host", "DEV", "admin", "secret", security_level = 3,
                  ssl_verify = "ca", ssl_root_cert = "/etc/smartwire/nps-host.pem")
sw_tls_info(con)   # list(protocol, cipher, forward_secret, peer_cert_pem, min_protocol)
```

- **`ssl_verify = "none"`** (the default): TLS encrypts the session, and the
  driver does not check the certificate. An active attacker on the network
  can then take the place of the server. The driver prints one notice for
  each R session.
- **`ssl_verify = "ca"`**: the certificate of the server must chain to
  `ssl_root_cert`. Without `ssl_root_cert` the driver uses the trust store of
  the system. An appliance has a self-signed certificate that no system trust
  store contains: copy it from `<data-dir>/security/server-cert.pem` on the
  appliance, and give its path as `ssl_root_cert`. The pinned certificate
  itself is a trust anchor.
- **`ssl_verify = "full"`**: as `"ca"`, and the certificate must name the
  `host` of `sw_connect()` in its subjectAltName (a DNS name, or the IP
  address when you connect by address). A stock appliance certificate has
  `CN=dashDB` and no subjectAltName, so `"full"` cannot pass against it.
- `ssl_root_cert` alone means `ssl_verify = "ca"`.
- `ssl_verify` (other than `"none"`), `ssl_root_cert` and
  `require_forward_secrecy = TRUE` each demand TLS. With `security_level = 0`
  the driver then asks the server as with `2`; `security_level = 1` is an
  error. When the server answers that it has no TLS, the connect stops: the
  answer comes in cleartext, and an attacker could have changed it.
- **Protocol floor:** TLS 1.2. A server that offers only TLS 1.0 or 1.1 is
  refused (NPS 7.x: set `enable_tls_v12 = true` in `postgresql.conf`).
- **Forward secrecy:** NPS 7.2 picks a static-RSA cipher (`AES256-SHA256`).
  Who gets the RSA key of the server later can decrypt a recorded session.
  The driver prints a notice for each such connection.
  `require_forward_secrecy = TRUE` refuses the session before the login.
- After a failed TLS handshake or certificate check there is no fallback to
  an unsecured session, at any level.
- A server that requires TLS answers so also at level 0. The driver then
  connects once more and uses TLS (without a certificate check, unless you
  set one).
- **Cancel on a TLS session:** the cancel request (a `query_timeout`,
  `sw_cancel()`, the close of a busy connection) goes on a second connection
  in plaintext, because NPS accepts no TLS there. An observer on the network
  can learn the cancel key of the session and cancel its statements. The
  observer cannot read data. The driver gives a warning once for each
  connection.
- The notices of the driver are R messages (`suppressMessages()` hides them).

Design: a connection that can become TLS (level 2 or 3, or a server that
requires TLS) does all its socket I/O in the compiled code. Every other
connection stays on the base R socket, as before. The timeout, cancel, drain
and close rules are one R code path for both.

Fetch speed: the installed package decodes the data rows of a table in
compiled code (`src/decode.c`), a run of rows in one call, with the same
values as the R decoder. The compiled transport also reads the rows that are
received already in one call. Measured on NPS 11.2, 200,000 rows of 10
columns with `sw_query()`: 0.9 s over TLS, 4.9 s on the base R socket (it
reads each message in R). With `source()` alone, the R decoder runs (about
80 s). `options(smartwire.compiled_decode = FALSE)` turns the compiled
decoder off.

## Kerberos (#988)

Kerberos login needs the installed package, built with the krb5 GSS-API
library (see [Install](#install)), on Linux or macOS. On Windows (Rtools has
no GSS-API library), and with `source()` alone, `kerberos = TRUE` stops with
a clear error.

```r
# after kinit
con <- sw_connect("nps-host.example.com", "DEV", "jane", kerberos = TRUE)
con <- DBI::dbConnect(smartwire::Smartwire(), host = "nps-host.example.com",
                      dbname = "DEV", user = "jane", kerberos = TRUE)
```

- The driver uses the ticket cache of the caller (`KRB5CCNAME`, else the
  default cache). Run `kinit` first. With no ticket, or an expired one, the
  connect stops with a text that says so, and nothing of the Kerberos
  exchange goes to the server.
- `host` must be the name in the service principal of the appliance:
  `netezza/<host>@REALM`. An IP address or another alias gives "SPN
  netezza/<host> is not in the KDC".
- **Mutual authentication is required.** The server must prove with its
  AP-REP that it holds the key of the service. A server that sends "login
  OK" without that proof is refused.
- **No password fallback.** With `kerberos = TRUE` the driver never sends a
  password, also when you gave one. A user that the appliance authenticates
  with a password gets an error.
- Without `kerberos = TRUE`, a user that the appliance maps to Kerberos gets
  an error that names the option. NPS asks for Kerberos also when the user
  name does not exist, so check the name first.
- NPS offers two Kerberos exchanges. The driver announces the ODBC client
  type and gets authentication code 2 (`krb5_sendauth`), which passes
  mutual authentication on NPS 7.2 and 11.2. Code 7 (GSS-API) is
  implemented too; NPS sends no AP-REP on that path, so a login there fails
  closed.
- Kerberos works with every `security_level`. Use it with TLS and
  `ssl_verify` when the network is not trusted.

External tables (`REMOTESOURCE 'odbc'`):

```r
sw_execute(con, paste0(
  "CREATE EXTERNAL TABLE '/data/out.dat' ",
  "USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t"))
```

Values arrive as character columns rendered exactly like the appliance's
text output - coerce with `as.integer`/`as.numeric`/`as.Date` per
`attr(df, "oids")` as your analysis needs.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
