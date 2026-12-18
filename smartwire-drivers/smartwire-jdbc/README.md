# smartwire-jdbc - Smart Associates pure-Java JDBC driver for IBM® Netezza®

A Type 4 JDBC driver for IBM Netezza (NPS) that **any JVM tool discovers on
its own**. One small jar on the classpath, no JNI, no OS-level ODBC, no
manual driver registration. DBeaver, DataGrip, Trino, Spark, Flink and
Spring Boot pick it up through the JDBC 4.0 service-discovery contract.

Today, connecting a JVM tool to Netezza means fetching `nzjdbc.jar` from
IBM, matching the version to the appliance, dropping it somewhere the tool
can see, and registering it by hand, on every machine and in every container
image. This removes that.

Verified live against classic **NPS 7.2** (MD5 auth) and current **NPS 11.2**
(SHA-256 auth), from the same jar with no configuration flag.

## Quick start

```java
// No Class.forName needed - JDBC 4.0 auto-discovery finds the driver
Connection c = DriverManager.getConnection(
    "jdbc:smartwire://nps-host:5480/DEVELOPMENT?user=admin&password=...");

try (PreparedStatement ps = c.prepareStatement(
        "SELECT id, name FROM customers WHERE name = ?")) {
    ps.setString(1, "O'Brien");          // bound safely, never parsed as SQL
    ResultSet rs = ps.executeQuery();
}
```

URL form: `jdbc:smartwire://host[:port]/database[?user=&password=&securityLevel=]`

URL rules (#597):

- Write an IPv6 address in brackets: `jdbc:smartwire://[::1]:5480/<database>`.
- The driver decodes `%xx` escapes (UTF-8) in the database and in the query keys and values. Write `%26` for `&`, `%3D` for `=`, `%23` for `#` and `%25` for `%`. A `+` stays a `+`.
- The URL must name the database, or the `database` property must give it. One host only: the driver refuses a multi-host URL.

Connection property keys match without case (`sslverify` is `sslVerify`).
The driver refuses an unknown key with SQLSTATE HY024 before it opens a
socket, so a misspelt security setting cannot give a cleartext login. The
message names the key and a near match, never the value.
A key given twice (in the URL, in the Properties, or in both, after the
case match) fails with HY024. The driver always refuses a second
`securityLevel`, `sslVerify`, `sslRootCert`, `kerberos` or
`requireForwardSecrecy`, also with an equal value. For other keys it allows
only an equal value. A `session.<name>` key keeps the #102 rule: the
Properties value replaces the URL value.
`Driver.getPropertyInfo` lists every key with its description, its default
and its choices, and DBeaver shows them in its driver property dialog (#348).

Every `?` parameter must be set before `execute`, `executeQuery`,
`executeUpdate` or `addBatch`. An unset parameter throws SQLSTATE 07001 and
the driver sends nothing; use `setNull` for NULL. `clearParameters()` unsets
all parameters.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | Yes |
| Full type decoding, real-table scans (dbos tuples) | Yes: every integer width, numeric to 38 digits, float, bool, date/time/timestamp/interval, char/varchar (LATIN9 by default, see `char_varchar_encoding`), nchar/nvarchar/json (UTF-8) |
| `PreparedStatement` with injection-safe binding | Yes, verified against hostile input |
| External tables (bulk load and unload) + `.nzlog`/`.nzbad` retrieval | Yes, both directions |
| TLS (`securityLevel` 2/3), including old self-signed appliance certificates | Yes |
| `DatabaseMetaData` catalogue browsing | Yes: databases, schemas, tables, views, columns, types, nullability, primary keys |
| `SmartWireCatalog`: DDL, schema export, catalog lists | Yes: DDL of tables, views, procedures, synonyms, sequences and external tables; `exportDdl` of a schema; table sizes, sessions, queries, users, groups, functions, aggregates, objects |
| JDBC 4.0 auto-discovery | Yes |
| `DataSource` and `ConnectionPoolDataSource` | Yes (#989) |
| Batches on `Statement`, `PreparedStatement` and `CallableStatement` | Yes (`CallableStatement` since #989) |

## TLS forward secrecy (#134)

NPS 7.2 negotiates TLS 1.2 with RSA key exchange (`TLS_RSA_WITH_AES_256_CBC_SHA256`).
That session has no forward secrecy: anyone who records it and later gets the
server's RSA key can decrypt it. NPS 11.2 negotiates ECDHE, which is forward
secret.

- By default the driver connects and logs one WARNING per connection that has
  no forward secrecy. The WARNING names the protocol and the cipher.
- `requireForwardSecrecy=true` refuses such a session after the TLS handshake
  and before the user name, password or Kerberos token is sent. It also
  refuses a cleartext session: a server that declines TLS fails the connect.
  With `securityLevel=0` (the default) the driver then asks for TLS, as with
  `securityLevel=2`. `securityLevel=1` (only unsecured) fails before any
  network I/O.
- The database name goes to the server before TLS starts, in every mode.
  That is how the NPS handshake works.

## TLS 1.2 floor (#179)

The driver offers only TLS 1.3 and TLS 1.2, even when the JVM's
`java.security` re-enables TLS 1.0 or 1.1. A server that speaks only
TLS 1.0 or 1.1 fails the connect before any login byte. The error names the
fix: set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart.

## JVM requirement for NPS 7.x over TLS (#216)

NPS 7.x offers only static-RSA key exchange (`TLS_RSA_*`). Upstream JDK
builds, such as Temurin, disable `TLS_RSA_*` in `jdk.tls.disabledAlgorithms`,
so a TLS connection to NPS 7.x fails. RHEL OpenJDK follows the system crypto
policy, which allows it. NPS 11.x uses ECDHE and works with every JVM.

- The driver does not change `jdk.tls.disabledAlgorithms`: it applies to the
  whole JVM.
- When the handshake fails and the JVM disables `TLS_RSA_*`, the error names
  this cause and the fix. No login byte is sent, and there is no cleartext
  fallback.
- Fix: start the JVM with `-Djava.security.properties=<file>`. The file sets
  `jdk.tls.disabledAlgorithms` to the JVM's list without `TLS_RSA_*`.
  `smartwire-drivers/TLS-CERTIFICATES.md` section 5 gives the steps.

## Client type and REMOTESOURCE (#107)

Since 0.2.7 the driver announces client type 2 (ODBC), as every other
SmartWire driver does. With client type 3 (JDBC), NPS 7.2 and 11.2 run
Kerberos as GSS (code 7) and end it without an AP-REP, so the server never
proves its identity and `kerberos=true` cannot pass. With ODBC, NPS runs
the KRB5 sendauth exchange (code 2), and the driver verifies the server's
AP-REP. `kerberos=true` passes on both generations, from Linux (JGSS) and
from Windows (`winSsoHelper=true`).

With Kerberos and no `user`, the driver takes the user from the Kerberos
principal, the part before `@` (#141). The principal comes from
`krb5Principal`, else from the ticket cache or keytab. With the Windows
SSPI helper (`winSsoHelper=true` or `winSsoHelperPath`) and no Java ticket,
the user is the Windows logon name (`user.name`). Without Kerberos, a
connection with no user fails with SQLSTATE 28000 before any network I/O.

An ODBC session refuses `REMOTESOURCE 'jdbc'`. The driver therefore rewrites
the external-table option value `jdbc` or `dotnet` to `odbc` before it sends
the SQL. It changes only that option value; text in string literals, quoted
identifiers and comments stays as written. Set `remoteSourceRewrite=false`
to send the SQL unchanged. The appliance shows the session as ODBC.

## Stored procedures

`prepareCall` runs NZPLSQL procedures. The driver sends the JDBC call escape
as NPS `CALL`:

```java
try (CallableStatement cs = conn.prepareCall("{? = call MYDB.ADMIN.ADD_DAYS(?, ?)}")) {
    cs.registerOutParameter(1, Types.DATE);
    cs.setDate(2, Date.valueOf("2026-12-07"));
    cs.setInt(3, 30);
    cs.execute();
    Date due = cs.getDate(1);
}
```

- In `{? = call ...}`, parameter 1 is the procedure's RETURN value and the
  first argument is parameter 2. In `{call ...}`, the first argument is
  parameter 1.
- The server returns the RETURN value as a one-row result set, and
  `getResultSet()` gives it. A `RETURNS REFTABLE(...)` procedure returns its
  table rows there.
- NPS procedures have no OUT or INOUT arguments. `registerOutParameter` on
  any index other than the return value throws
  `SQLFeatureNotSupportedException`. Named parameters throw too, because NPS
  arguments are positional.
- Arguments bind with the same literal rules as `PreparedStatement`.
- SQL that is not a call escape, for example `EXEC p(?)`, goes to the server
  as written.
- `getProcedures` and `getProcedureColumns` read `_v_procedure` of the
  database you name, or of every database for a null catalog. The arguments
  have no names in NPS, so they are listed as `$1`, `$2`, ... (the NZPLSQL
  names), after the `RETURN_VALUE` row.
- `{? = call ...}` needs a scalar RETURN value. On a `RETURNS REFTABLE(...)`
  procedure it throws SQLSTATE 21000 after the procedure ran; use
  `{call ...}` and read `getResultSet()`.
- A null catalog in `getProcedures` reads `_v_procedure` of every database
  you can see, one query each. Pass the database name to read only that one.
- Spring `SimpleJdbcCall`: use `withFunctionName(...)` or
  `withReturnValue()`, and `withCatalogName(...)`. With
  `withProcedureName(...)` alone, Spring treats the `RETURN_VALUE` row as an
  OUT argument, and the driver refuses it.

### Batches of calls (#989)

`addBatch` and `executeBatch` work on a `{call ...}` statement:

```java
try (CallableStatement cs = conn.prepareCall("{call MYDB.ADMIN.LOAD_DAY(?)}")) {
    for (Date d : days) { cs.setDate(1, d); cs.addBatch(); }
    int[] counts = cs.executeBatch();   // each element: Statement.SUCCESS_NO_INFO
}
```

- The driver runs the calls in order, one statement each, as for a
  `PreparedStatement` batch. In auto-commit mode each call commits on its
  own. For all or nothing, call `setAutoCommit(false)` first.
- Each element counts as `Statement.SUCCESS_NO_INFO` (-2). The call ran, and
  NPS gives no row count for it. The driver drops the one-row RETURN value.
- A call that fails throws `BatchUpdateException` with the server SQLSTATE.
  `getUpdateCounts()` holds the counts of the calls before it.
- A `RETURNS REFTABLE(...)` procedure returns a result set, which JDBC
  refuses in a batch: `BatchUpdateException` with SQLSTATE 0A000, after
  that call ran.
- `{? = call ...}` has an OUT parameter (the return value), which JDBC
  refuses in a batch. `addBatch` throws SQLSTATE 0A000. Use `{call ...}`.

## DataSource and connection pools (#989)

`SmartWireDataSource` implements `javax.sql.DataSource`.
`SmartWireConnectionPoolDataSource` implements
`javax.sql.ConnectionPoolDataSource` for the pool of an application server.

```java
SmartWireDataSource ds = new SmartWireDataSource();
ds.setServerName("nps-host");          // portNumber defaults to 5480
ds.setDatabaseName("DEV");
ds.setUser("u");
ds.setPassword(secret);
ds.setProperty("sslVerify", "ca");     // any connection property
ds.setProperty("sslRootCert", "/etc/nps.pem");
try (Connection c = ds.getConnection()) { ... }
```

| Bean property | Meaning |
|---|---|
| `serverName`, `portNumber`, `databaseName` | The appliance. `portNumber` 0 means 5480. An IPv6 address needs no brackets. |
| `url` (also `URL`) | A full `jdbc:smartwire://...` URL, as an alternative to `serverName` and `portNumber`. Give one of the two forms. Both together fail with SQLSTATE 08001. |
| `user`, `password` | The login. The data source has no `getPassword`. |
| `loginTimeout` | `DataSource.setLoginTimeout`, in seconds. It sets the `loginTimeout` connection property. A login timeout from `setProperty` or the URL with another value fails with HY024. |
| `description` | Free text. |
| `setProperty(key, value)` | Any key of [Connection properties](#connection-properties). The driver checks the keys at `getConnection`. An unknown key fails with HY024, as in a URL. |

- `getConnection(user, password)` uses the given login, not the bean values.
- The data source is not `Serializable`, because it holds the password. For
  JNDI, use a bean factory (for example Tomcat
  `org.apache.naming.factory.BeanFactory`).
- A pool that takes a `jdbcUrl` (HikariCP, for example) can also use the
  driver directly with `DriverManager`.

A pooled connection (`getPooledConnection()`) lends out one logical
`Connection` at a time. When the application closes the logical handle,
the driver makes the physical connection clean for the next borrower:

1. When a statement of the handle still runs on another thread, it sends
   the cancel request and waits for the end of the run, at most the cancel
   and drain deadlines, as `Connection.close()` does (#188). When the
   server sent no cancel key, the driver cannot cancel: after the
   deadlines the close fails and the pool must drop the connection. The
   socket stays open under the query.
2. It closes each statement of the handle. An open result set reads the
   rest of its rows and drops them, so the socket never closes in the
   middle of an answer (#188).
3. It rolls back an open transaction.
4. It restores the session values that the handle changed through the
   `Connection` API: `setReadOnly`, `setCatalog`, `setSchema` and the
   client info `ApplicationName` get the values of the first handle.
5. It sets auto-commit on (it never sends COMMIT) and clears the warnings.
6. It sends `connectionClosed` to the listeners.

The first `setCatalog` or `setSchema` through a pooled handle reads the
current catalog and schema in one query before the change, so that the
close can restore both. After a `setCatalog`, the close restores the
catalog and then the schema. The listeners are called with no lock of the
driver held. A dead connection sends `connectionErrorOccurred` once.
`PooledConnection.close()` does not wait for a handle close: it starts the
physical close at once.

When a step fails, or a call through the handle fails with an SQLSTATE of
class 08, the listeners get `connectionErrorOccurred`, and the pool must
drop the connection. After a failed step, `Connection.close()` throws the
error, and `getConnection()` of the pooled connection refuses every new
handle with SQLSTATE 08003: the session can still hold the work of the
previous borrower. `Statement.getConnection()`,
`DatabaseMetaData.getConnection()` and
`ResultSet.getStatement().getConnection()` give the logical handle.
`ResultSet.getStatement()`, `unwrap(Statement.class)` and
`unwrap(DatabaseMetaData.class)` give the object of the handle. The
physical connection never reaches the application: the driver has no
public way to get it. After the handle closes, its
`DatabaseMetaData` refuses every call with SQLSTATE 08003, as the handle
does. The close does not reset what SQL text changed: a `SET` command
(for example `SET CATALOG`, `SET SCHEMA`, `SET TIME ZONE` or a
`SET ... TO` session setting) and a temporary table stay on the physical
connection for the next borrower. Use the `Connection` methods, or set the
value back before the close. The driver has no statement pooling, so it never calls a
`StatementEventListener`. NPS has no two-phase commit, so the driver has no
`XADataSource`.

## Transactions

Auto-commit is the default: every statement commits on its own. With
`setAutoCommit(false)`, statements run in one transaction until `commit()`
or `rollback()`:

```java
conn.setAutoCommit(false);
try (PreparedStatement ps = conn.prepareStatement("INSERT INTO orders VALUES (?, ?)")) {
    ps.setInt(1, 1); ps.setString(2, "a"); ps.executeUpdate();
    ps.setInt(1, 2); ps.setString(2, "b"); ps.executeUpdate();
    conn.commit();
} catch (SQLException e) {
    conn.rollback();
    throw e;
}
```

- The driver sends BEGIN before the first statement of a transaction, not at
  `setAutoCommit(false)`.
- DDL and external-table loads are part of the transaction and roll back too.
- After a statement fails inside a transaction, NPS ignores every later
  statement and turns COMMIT into a rollback. The driver therefore throws
  SQLSTATE 25P02 for every later statement, and `commit()` rolls back and
  throws SQLSTATE 40000. Call `rollback()` to start again.
- `commit()` and `rollback()` in auto-commit mode throw SQLSTATE 25000,
  unless SQL text opened a transaction with BEGIN.
- The driver follows BEGIN, COMMIT and ROLLBACK that you send as SQL text.
  A COMMIT or ROLLBACK inside a multi-statement text ends the transaction:
  in manual-commit mode, the statements after it in the same text run in
  auto-commit, and `rollback()` cannot undo them. The driver logs a warning.
- `executeUpdate` and `executeLargeUpdate` of a text with several statements
  return the total row count of its INSERT, UPDATE, DELETE and MERGE
  statements (#635). For example, `INSERT` 3 rows and `UPDATE` 2 rows
  return 5. A text with no such statement returns the count of its last
  statement, for example 0 for a text of DDL only. A text with a statement
  that returns rows throws SQLSTATE 07000; use `execute()` for it.
  `execute()`, `getUpdateCount()` and `getMoreResults()` still
  give one count for each statement, as JDBC specifies.
- `setAutoCommit(true)` commits an open transaction.
- The driver reads dates and timestamps only in the ISO style that it sets
  at login (#478). SQL `SET DATESTYLE` to another style, for example
  `SET DATESTYLE TO 'EUROPEAN'`, and `RESET DATESTYLE` throw SQLSTATE 0A000.
  Nothing is sent to the server. `SET DATESTYLE TO ISO` runs. Use `TO_CHAR`
  to format a date in SQL. The allowed styles come from the `datestyle` row
  of `session-settings.json`.
- Closing the connection with an open transaction rolls it back.
- NPS runs every transaction as SERIALIZABLE. `setTransactionIsolation`
  accepts the lower levels and runs them as SERIALIZABLE, as JDBC allows.
  `getTransactionIsolation()` returns `TRANSACTION_SERIALIZABLE`.
- NPS refuses some statements inside a transaction, for example
  `GROOM TABLE` and `GENERATE STATISTICS`. Run them in auto-commit mode.

## Honest edges

What is not implemented throws a clear exception naming the method, never a
silent wrong answer. The main edges are scrollable cursors and updatable
result sets. Each other method that is not implemented throws
`SQLFeatureNotSupportedException` with the method name. Batches (`addBatch`, `executeBatch`) run one statement at a
time by default. A large INSERT batch (1000 rows or more) loads through one external table by default, see the batch fast path below.

- **REAL denormals.** NPS accepts no SQL text form of a REAL denormal, for
  example `Float.MIN_VALUE` (1.4E-45). Every form gives "underflow" (live,
  NPS 7.2 and 11.2), so `setFloat` of such a value fails in a REAL column.
  Use a DOUBLE PRECISION column, or the batch fast path
  (a batch of 1000 rows or more, or a lower `batchLoadThreshold`), which stores the value exactly.
- **Result column sizes (#281).** `ResultSetMetaData.getPrecision`,
  `getScale` and `getColumnDisplaySize` come from the row descriptor: the
  declared NUMERIC(p,s) and the CHAR, VARCHAR, NCHAR, NVARCHAR and VARBINARY
  length. A NUMERIC that a query computes with no declared size reports 0
  ("not known"). The row descriptor has no NOT NULL flag, so `isNullable`
  returns `columnNullableUnknown`; `DatabaseMetaData.getColumns` gives it.
- **DOUBLE in a query with no table (#394).** NPS sends the value of a
  query that reads no table (for example `SELECT ?/3` or `SELECT 1::float8/3`)
  as text with 14 significant digits: `0.33333333333333`, and
  `3.3333333333333e+299` (live, NPS 7.2 and 11.2). The server computes the
  full value; only its text form is short, and NPS has no
  `extra_float_digits` option. The driver cannot get the lost digits back. A
  query that reads a table gets the full binary value
  (`0.3333333333333333`). To keep all digits, store the value in a DOUBLE
  PRECISION column and read it from there. A cast to NUMERIC does not help:
  the cast also gives 14 digits (`0.33333333333333000000`).

## Large results stream (#816)

A result set reads its rows from the socket as `next()` advances, in
batches of the fetch size. The default batch is 1000 rows. Set another size
with `Statement.setFetchSize` or `ResultSet.setFetchSize`. Measured with a
fake server: 1,000,000 one-column rows read in a 64 MB heap (`-Xmx64m`).

- The result set is `TYPE_FORWARD_ONLY`. The driver changes a request for a
  scrollable type to `TYPE_FORWARD_ONLY` and adds a warning to the connection.
- When you close a result set or its statement before the last row, the
  driver reads the rest of the answer and drops it. It never sends a cancel
  for a close (#828), and it never closes the socket in the middle of an
  answer, because that restarts NPS 7.2 (#188). The time of the close grows
  with the unread rows. To stop a large query, use `LIMIT`,
  `Statement.setMaxRows` or `Statement.cancel()`.
- `Statement.cancel()` also works between two `next()` calls. When the rest
  of the set is already here, the driver sends no cancel and `next()` gives
  the rows (#1064). Else the driver sends the cancel, and the next `next()`
  throws SQLSTATE 57014.
- When a second statement runs on the connection while a result set is
  open, the driver first reads the rest of the open set into memory. The
  open set stays readable. Memory then grows with the rest of that set, as
  in releases before #816.
- An error that the server sends after some rows (for example a division by
  zero in row 300) comes from `next()` after those rows, with its SQLSTATE.
  It never reads as the end of the set.
- Only one row set of an SQL text streams. In a text with several
  statements, the driver reads each result after the streamed set whole.
- `Connection.close()` reads the rest of an open set before it closes the
  socket. It sends no cancel.
- Each close drain (`ResultSet.close`, `Statement.close`,
  `Connection.close`) has a no-data limit: the connection property
  `drainTimeout`, in seconds, default 60. You can also set it in the URL
  (`?drainTimeout=120`). The limit restarts at each read, so a slow answer
  that keeps coming is read to its end. When the server sends no data for
  the full limit, the driver closes the socket. `Connection.close()` then
  throws SQLSTATE 08006. `ResultSet.close` and `Statement.close` log a
  warning, and the connection is closed. The server can still run the
  statement, and it rolls back an open transaction.
- The return row of a `CallableStatement` does not stream.
- `Statement.setQueryTimeout` applies to the execute and to EACH later
  batch read on its own. One read can wait up to the timeout. The total
  time of many batch reads can be longer. The time of your code between
  two `next()` calls never counts, so a slow reader of a finished query
  reads every row. A server stall in one batch read times out with
  SQLSTATE 57014. In `executeBatch`, the deadline of the batch stays the limit.
- Do not use one Connection from two threads at the same time. The rows
  of an open result set are not safe for use by two threads.
- The server error text stays unchanged in the message. The SQLSTATE is a
  separate field (`SQLException.getSQLState()`).

## Result types for Spark and other frameworks (#544, #506)

- A string literal or a NULL in a SELECT list with a FROM clause comes from NPS with the type "unknown" (OID 705). The driver reports it as `VARCHAR` (`CHARACTER VARYING`). Its precision is the length of the longest value in the result, or 0 when the result has no rows.
- `INTERVAL` stays `Types.OTHER`, because JDBC has no interval type. `getObject` returns the server text as a `String`, and the precision and display size are 49. Apache Spark refuses `Types.OTHER`. Cast the column in the query, for example `CAST(iv AS VARCHAR(49))`.
- `TIME WITH TIME ZONE` is `Types.TIME_WITH_TIMEZONE` (JDBC 4.2, #229). Spark 3.5 refuses this type too. Cast it in the query, for example `CAST(tz AS VARCHAR(21))`.

## Timestamp precision (#405)

NPS TIMESTAMP keeps microseconds. `setTimestamp` rounds a longer fraction to
microseconds, half to even, the same rule as the server's own cast (measured on
NPS 7.2 and 11.2): `.123456789` is stored as `.123457`, and `.1234565` as
`.123456`. A fraction such as `.9999995` carries into the next second.

## External-table files: no overwrite (#656)

The server sends the names of the local files that the driver writes. The
driver never replaces or follows an existing file:

- An unload to an existing file fails with an error that names the file. The
  file stays unchanged. Set the connection property `unloadOverwrite=true` to
  replace the file. Or set `unloadTimestamp=true`: the driver then writes the
  rows to a new file `NAME.YYYYMMDD-HHMMSS` (local time), or `.2`, `.3` when
  that name is taken too, and a `SQLWarning` names the new file. When both
  options are `true`, `unloadOverwrite` wins.
- The driver never follows a symbolic link, also with `unloadOverwrite=true`.
  An unload to an existing FIFO is accepted: the driver writes to the FIFO and
  does not create or truncate a file.
  The reader must be attached: after 5 seconds with no reader, the unload
  fails with an error that names the FIFO, and the session stays usable.
  Java has no non-blocking open for a FIFO. After a refusal at the time limit,
  the driver opens and closes the FIFO once to release its helper thread. A
  reader that attaches at that moment can see an empty stream (no data, then
  the end of the file). Start the reader before the unload.
- When an unload fails and the driver created the file in that statement
  (the default and the `unloadTimestamp` names), the driver removes the partial
  file, so the same unload can run again. It removes a file only when the name
  still points at the file that it created. A file that the unload replaced
  (`unloadOverwrite=true`), a FIFO, and the log, bad and stats files stay. A
  failed removal is a WARNING in the log and a note at the end of the error text.
- When a `.nzlog`, `.nzbad` or `.nzstats` name exists (a FIFO too), the driver writes the
  log to the first free name `NAME.2`, `NAME.3`, up to `NAME.1000`. A
  `SQLWarning` names the new file. The load does not fail.

## Batch fast path (automatic from 1000 rows)

By default a `PreparedStatement` batch of `INSERT INTO t [(cols)] VALUES (?, ..., ?)`
with at least `batchLoadThreshold` rows (default 1000) goes as ONE external-table
load (#184). Smaller batches run one INSERT per row (#138), as before. The rows
go from memory over the session socket. The driver reads and writes no file.

```
jdbc:smartwire://nps-host:5480/DEV?user=u&batchLoadThreshold=500
jdbc:smartwire://nps-host:5480/DEV?user=u&batchLoad=false
```

Set `batchLoad=false` to keep per-row commit and per-row update counts. `batchLoadThreshold` is the
smallest batch that uses it (1 or more). The old name `batchExternalTable=true`
still works: it means a threshold of 1 unless `batchLoadThreshold` is given;
`batchExternalTable=false` turns the fast path off.

Measured on the lab appliances (2026-12-08), narrow rows (INTEGER,
VARCHAR(20), NUMERIC(12,3)):

| Rows | Mode | NPS 11.2 loop | NPS 11.2 fast | NPS 7.2 loop | NPS 7.2 fast |
|---|---|---|---|---|---|
| 200 | auto-commit | 7.0 s | 0.42 s | 13.2 s | 0.78 s |
| 10 000 | one transaction | 83.5 s | 0.22 s | 274.9 s | 0.24 s |

What differs from the row-by-row loop:

- **All or nothing.** One bad row loads no row of the batch (MAXERRORS 1).
  `executeBatch` throws `BatchUpdateException` with no update counts. The
  message has the server error and the rejected-row lines of the `.nzlog`.
  The loop instead stops at the bad row, and in auto-commit mode the rows
  before it stay committed.
- **Update counts.** A successful batch returns 1 for each row.
- **Transactions.** In manual-commit mode the load runs in the transaction
  (#140). A failed load marks the transaction failed: the next statement gets
  SQLSTATE 25P02 and `commit()` rolls back. The query timeout and `cancel()`
  work as for one statement (#188).
- **Wider value range.** The loop cannot store some extreme REAL and DOUBLE
  values (for example `Float.MAX_VALUE` or `Double.MAX_VALUE`: NPS refuses
  the literal). The fast path stores them exactly.

The driver uses the fast path only when it can prove that every value loads
exactly as the loop would store it. Else the batch runs the loop, with no
error. The batch runs the loop when:

- the SQL is any other shape: a literal, a comment, more than one row, a
  three-part name, `RETURNING`, a second statement;
- the table is not a table or temporary table of the current database in
  `_v_relation_column` (a view, a synonym, another database), or a listed
  column is not in it;
- a target column has a type other than BYTEINT, SMALLINT, INTEGER, BIGINT,
  NUMERIC, REAL, DOUBLE PRECISION, BOOLEAN, DATE, TIME, TIMESTAMP, CHAR,
  VARCHAR, NCHAR or NVARCHAR;
- a value has a Java class that is not proven for its column (for example a
  String for an INTEGER, a Double for a REAL or a NUMERIC, a Timestamp for a
  DATE), a NUMERIC value that needs rounding, a TIMESTAMP with nanoseconds,
  a year outside 1 to 9999, a CHAR/VARCHAR character outside LATIN9, or
  NCHAR/NVARCHAR text that is not in Unicode NFC;
- the transaction already failed (the loop gives SQLSTATE 25P02 as before).

The driver reads the column types from `_v_relation_column` for every
batch (one small catalog query), so the next batch sees a change of the table.
The driver does not cache them: a stale type is not sure to fail the load.

## CHAR and VARCHAR encoding (#956)

The driver sets the UTF-8 session (`set nz_encoding to 'utf8'`) at every
login. Measured live on NPS 7.2 and NPS 11.2, the server then sends text in
two forms:

- A row that the server reads from a table (a dbos tuple) carries the
  CHAR and VARCHAR bytes as they are stored. The server does not convert
  them. NPS stores CHAR and VARCHAR as LATIN9 (ISO 8859-15), so `€` comes as
  the one byte `0xA4`.
- A row with no table (a query with no `FROM`, a catalog view) comes as
  UTF-8 text. The server converts it.

The connection property `char_varchar_encoding` sets how the driver decodes
the stored bytes of a table row. It has no effect on a row with no table:
the driver decodes that row as UTF-8 for every value. NCHAR and NVARCHAR
values are UTF-8 for every value. JSON, JSONB and JSONPATH values have their
own rule: see [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063).

The UTF-8 decode is strict (#996). When an NCHAR or NVARCHAR value, or a
value of a row with no table that is not JSON, is not valid UTF-8, the
statement fails with SQLSTATE 22021 (`SQLDataException`). The message names
the column and the type. The driver never puts U+FFFD in place of the bytes.
The driver reads the answer to its end before it raises, so the connection
stays open. As for `char_varchar_encoding=utf8`, the error does not mark the
transaction failed, and a row that an early close drops is not decoded.

| Value | What the driver does with the stored bytes | Use it when |
|---|---|---|
| `latin9` (default) | Decodes them as LATIN9. This is the behaviour before #956. | Always, unless you know that a loader stored other bytes. |
| `latin1` | Decodes them as ISO 8859-1. The eight LATIN9 positions give `¤ ¦ ¨ ´ ¸ ¼ ½ ¾`, not `€ Š š Ž ž Œ œ Ÿ`. | Only to get the result of a driver that reads Latin-1. |
| `utf8` | Decodes them as UTF-8. Bytes that are not valid UTF-8 fail the read with SQLSTATE 22021 (`SQLDataException`). The driver never puts U+FFFD in their place. | A loader (for example an external table of a UTF-8 file) stored UTF-8 bytes in CHAR or VARCHAR columns. |

The driver accepts the spellings of `smartwire-python`, matched as Python
matches a codec name. For example `ISO-8859-15`, `iso8859_15` and `l9` are
`latin9`; `latin`, `Latin-1`, `iso-8859-1` and `cp819` are `latin1`; `UTF-8`,
`utf_8` and `u8` are `utf8`. An empty value is the default. Any other value
fails the connect with SQLSTATE HY024 before a socket opens. The error does
not show the value.

```
jdbc:smartwire://nps-host:5480/DEV?user=u&char_varchar_encoding=utf8
```

### JSON, JSONB and JSONPATH encoding (#1063)

NPS 11.2 has no fixed wire encoding for a JSON, JSONB or JSONPATH value. When
every character of the value exists in LATIN9, the server sends LATIN9 bytes
(`é` is `e9`, `€` is `a4`). When one character does not exist in LATIN9, the
server sends the UTF-8 bytes of the whole value. The wire has no marker.

The connection property `json_encoding` sets the decode:

| Value | What the driver does |
|---|---|
| `auto` (default) | Decodes the bytes as UTF-8. When they are not valid UTF-8, it decodes them as LATIN9. It never raises 22021 for these types. |
| `utf8` | Decodes the bytes as UTF-8. Other bytes fail the read with SQLSTATE 22021, with the rules of the strict decode above. |
| `latin9` | Decodes each byte as LATIN9. |

Limit of the server: a LATIN9 value whose bytes are also valid UTF-8 reads as
the UTF-8 text with `auto`. For example the two LATIN9 characters `Ã©` (bytes
`c3 a9`) read as `é`. The bytes cannot show this case. Use
`json_encoding=latin9` when you know that every value is LATIN9.

`utf8` and `latin9` accept the `smartwire-python` spellings (`UTF-8`,
`ISO-8859-15`). Any other value fails the connect with SQLSTATE HY024 before
a socket opens. NPS 7.2 has no JSON types.

The option changes only the read. The driver sends SQL text as UTF-8, and
the server converts it to LATIN9 when it stores a CHAR or VARCHAR value. So
with `utf8`, a value that you write through the driver is read back with
error 22021 when it has a character above 127. Live results on both
appliances for `€uro Š ž œ Ÿ` (test `CharEncoding956E2E`):

| Stored bytes | `latin9` | `latin1` | `utf8` |
|---|---|---|---|
| LATIN9 (written through SQL) | `€uro Š ž œ Ÿ` | `¤uro ¦ ¸ ½ ¾` | error 22021 |
| UTF-8 (stored with `chr()`) | the UTF-8 bytes as LATIN9 characters | the UTF-8 bytes as Latin-1 characters | `€uro Š ž œ Ÿ` |
| no table (`SELECT '€uro Š ž œ Ÿ'`) | `€uro Š ž œ Ÿ` | `€uro Š ž œ Ÿ` | `€uro Š ž œ Ÿ` |
| UTF-8 of `café ż €` (stored with `chr()`) | `cafÃ© ÅŒ â` + U+0082 + `¬` | `cafÃ© Å¼ â` + U+0082 + `¬` | `café ż €` |
| no table (`SELECT 'café ż €'`) | `café ? €` | `café ? €` | `café ? €` |

The last row shows that the server converts SQL text to LATIN9 also for a
row with no table: `ż` is not in LATIN9, so the server gives `?`. Only bytes
that a loader stores as they are can hold such a character, and only `utf8`
reads them back.

After error 22021 the server has completed the SQL text, and the driver has
read the rest of the answer. The connection stays open. Error 22021 is a read
error of the driver, not of the server, so it does not mark the transaction
failed: inside a transaction, the next statement and `commit()` work, and no
25P02 follows. When the server also sends an error in the same SQL text (for
example `SELECT v FROM t; SELECT 1/0`), the driver reports the SQLSTATE of the
server error, and the transaction is failed as for every server error. An
early close of a result set (#816) reads the rest of the rows and drops them
without a decode, so a bad value in a row that you never read gives no error.

## DDL reconstruction (#956)

`connection.unwrap(SmartWireCatalog.class)` gives the DDL of an object from
the catalog. A pooled handle gives it too.

```java
SmartWireCatalog cat = conn.unwrap(SmartWireCatalog.class);
String ddl = cat.getDdl("table", "ADMIN", "ORDERS");          // one text, statements end with ';'
List<String> stmts = cat.getDdlStatements("procedure", null, "ADMIN", "LOAD_DAY", "(DATE)");
String ext = cat.getDdl("external_table", "ADMIN", "ORDERS_EXT");   // CREATE EXTERNAL TABLE ... USING (...)
List<String> kinds = cat.getDdlKinds();   // table, view, procedure, synonym, sequence, external_table
```

- The catalog queries and the DDL rules are data. The jar holds a byte-equal
  copy of `catalog-queries.json`, the file that every SmartWire driver
  ships. Each row has a version range, so the driver reads the server
  version once per connection and takes the row for it.
- Names (CATALOG-AND-LOAD.md 5.1): each method reads a name as an SQL
  statement reads it. A plain name folds to the identifier case of the
  server, so `cat.getDdl("table", "admin", "orders")` finds `ADMIN.ORDERS`
  on a default (UPPERCASE) system. A name in double quotes keeps its case:
  `"\"MixedCase\""` finds `MixedCase`, and `""` inside it is one quote. The
  fold works on each character: `icx_straße` finds `ICX_STRAßE`, as NPS
  stores it. `getIdentifierCase()` gives the case (read once for each
  connection), and `foldName(name)` gives the name that a method looks up.
  An unknown identifier case is an error, never a guess. Only
  `catalogQuery` does not fold: it takes a name as NPS stores it, so a tool
  that lists names and then asks for their DDL must quote them.
- `database`: `null` is the current database. `arguments` is only for a
  procedure: the argument list as the catalog shows it, for example
  `(INTEGER, CHARACTER VARYING(10))`.
- A table gives `CREATE TABLE` with the columns, defaults, `NOT NULL`, the
  primary, unique and foreign keys, `DISTRIBUTE ON` and `ORGANIZE ON`, then
  one `COMMENT ON` statement for each comment.
- The calls open no transaction. Inside a failed transaction they throw
  25P02, as a metadata call does.
- An external table gives `CREATE EXTERNAL TABLE` with the columns and
  `USING (DATAOBJECT (...) ...)` with every option that the catalog holds,
  then the comments. A fixed-length or compressed external table, an option
  that the rule does not render (for example LAYOUT or a cloud connection
  string), and a `DATAOBJECT` path with a single quote are 0A000: the
  catalog does not hold enough to rebuild them.
- An object that does not exist is SQLSTATE 42704. An object that the rules
  cannot rebuild (a temporary table, a fixed-length external table) is
  0A000. A failed catalog read is the error of the server. The methods
  never return empty DDL.
- The driver puts each value into the SQL as a literal with the rules of
  `PreparedStatement` (a quote is doubled, a NUL character is refused), and
  each identifier in double quotes.
- #944: a column default, a view definition and a procedure body are text
  of the owner of the object, and that can be another user. The driver
  refuses the DDL (0A000, the message names the field) when such text has a
  `;` outside a literal, a literal, quoted name or block comment that does
  not end, or a `--` comment at its end. Block comments nest, as on NPS.
  Only a view definition may end with one `;`. A procedure body that holds
  the word `END_PROC` in any place is refused: NPS ends a body at that word,
  also inside a name. A NULL in a field that the DDL needs as a name or a
  literal is an error, never the text `null`.

`DatabaseMetaData` stays the JDBC interface for lists (tables, columns,
`getPrimaryKeys`, `getImportedKeys`, `getExportedKeys`). As JDBC requires,
its names and patterns are names as NPS stores them: it does not fold.

### DDL export of a schema

`exportDdl(schema, database, objects)` gives the DDL of every object of one
schema, as statements in the order to run them.

```java
List<String> all = cat.exportDdl("admin", null, null);                    // every kind of ADMIN
List<String> some = cat.exportDdl("ADMIN", "SALES", List.of("table", "view"));
```

- The order is data (`ddl.export` in `catalog-queries.json`): sequences,
  tables, external tables, views, procedures, synonyms. Tables and views
  follow their creation order, so a view that reads another view comes
  after it.
- The export covers these six kinds only. Functions, aggregates, libraries
  and materialized views are not exported.
- A schema that does not exist is 42704. The driver folds a plain name, then
  checks the exact name, so a wrong name never gives an empty export:
  `exportDdl("admin", ...)` exports ADMIN, and `exportDdl("\"admin\"", ...)`
  is 42704 on an UPPERCASE system. An existing schema with no object gives
  an empty list.
- `objects`: `null` for every kind, or a list of kinds in any case. An empty
  list, and a kind with no export rule (for example `function`), are errors.
- An object that a rule refuses, or that is gone between the list and its
  DDL, stops the export. The error names the object. The call never returns
  a partial export.

## Transactions, onConnect and the command tag

CATALOG-AND-LOAD.md section 6 gives each driver a small API. JDBC has a
standard form for part of it: `callproc` is a `CallableStatement`, and
`rownumber` is `ResultSet.getRow()`. The driver adds the rest.

```java
SmartWireSession ses = conn.unwrap(SmartWireSession.class);
long deleted = ses.transaction(c -> {
    try (Statement s = c.createStatement()) {
        s.executeUpdate("INSERT INTO ARCHIVE SELECT * FROM ORDERS WHERE YEAR < 2020");
        return (long) s.executeUpdate("DELETE FROM ORDERS WHERE YEAR < 2020");
    }
});
```

- `transaction(work)` commits when the work returns. When the work throws,
  the driver rolls back and throws the same error again. When a statement
  of the work failed and the work caught the error, NPS rolled the
  transaction back, so the end of the work is SQLSTATE 40000, never a
  commit.
- Under auto-commit the driver switches auto-commit off for the work and
  back on at its end. NPS has no savepoints: a nested call, and a call
  while a transaction is open, are 25000 and send nothing.
- Inside the work, `commit()`, `rollback()`, `setAutoCommit` and COMMIT,
  END, ROLLBACK or ABORT in SQL text are 25000 and send nothing.
- On a pooled connection, the work gets the handle, not the physical
  connection. A work that closes its handle gets 08003, and the
  transaction is rolled back.
- `SmartWireDataSource.setOnConnect(c -> ...)` runs on each new physical
  connection, after the login and before `getConnection` (or
  `getPooledConnection`) returns. If it throws, the driver closes the
  connection and throws the same error. A transaction left open by it is
  25000, and the connection is closed: with auto-commit off, call
  `commit()` in it.
- `statement.unwrap(SmartWireStatus.class).getStatusMessage()` gives the
  last command tag of the last execute, for example `INSERT 0 5` or
  `UPDATE 3`. It is null before an execute, after a failed execute, after
  `executeBatch`, and while a row set streams.
- Pool statistics: the driver has no pool of its own. A pool of the
  application server (for example HikariCP) gives its own statistics.

## Catalog lists

The same interface gives lists that `DatabaseMetaData` has no method for.
Each list is a `ResultSet` in memory, as `DatabaseMetaData` gives. The
column names are the lower-case names of `catalog-queries.json`, and each
column has the type of the server. A `...Pattern` argument is a `LIKE`
pattern, and `null` matches every name. Names and patterns fold as the DDL
methods say: `"ord%"` matches `ORDERS`, and the escape character stays. `database` `null` is the current
database. `includeSystem` also lists the built-in objects. An empty list is
a valid answer. A failed read is an error, never an empty list.

```java
ResultSet sizes = cat.getTableSizes(null, "ADMIN", "ORD%", false);   // allocated_bytes, used_bytes, skew
ResultSet sess  = cat.getSessions(null, "SALES");                    // user pattern, database pattern
ResultSet run   = cat.getRunningQueries();                           // qs_sql, qs_state, qs_tstart ...
ResultSet hist  = cat.getQueryHistory("ETL%", null);                 // newest first (qh_tsubmit)
ResultSet users = cat.getUsers(null);
ResultSet grps  = cat.getGroups("PUB%");
ResultSet mem   = cat.getGroupMembers("PUBLIC", null);               // groupname, username
ResultSet fns   = cat.getFunctions(null, "ADMIN", null, false);      // one row for each signature
ResultSet aggs  = cat.getAggregates(null, "ADMIN", null, false);
ResultSet objs  = cat.getObjects(null, "ADMIN", "ORD%", "VIEW", false);   // search across object types
ResultSet views = cat.getPlainViews(null, "ADMIN", null);           // plain views only, no materialized view
ResultSet ext   = cat.getExternalTable(null, "ADMIN", "ORDERS_EXT"); // one row: dataobject and each option
ResultSet any   = cat.catalogQuery("users", Map.of("user_pattern", "A%"));   // any query key of the file
```

- `allocated_bytes`, `used_bytes` and `skew` are NULL for a table with no
  data on disk. NULL means "no storage", never 0.
- A user without the ADMIN privilege sees only some rows of the sessions,
  the users and the query history. That is a valid answer, not an error.
  NPS gives the history rows of other users with `qh_user`, `qh_database`
  and `qh_sql` NULL. A user or database pattern skips those rows.
- `getExternalTable` takes exact names, not patterns. No such external
  table is 42704.
- `catalogQuery(key, params)` runs any query of the file with its named
  parameters. A `null` value takes the default of the file.

## Bulk load: `loadRows` and `loadCsv`

`SmartWireLoad` (from `conn.unwrap(SmartWireLoad.class)`, also on a pooled
handle) loads many rows through ONE external-table statement:
`INSERT INTO t (...) SELECT * FROM EXTERNAL '<file>' (...) USING
(REMOTESOURCE 'odbc' ...)`. The driver writes the rows to a private
temporary file and serves that file to NPS. The same call works on NPS 7.2
and NPS 11.2. This is a driver extension: `DatabaseMetaData` does not
change.

Load rows:

```java
SmartWireLoad load = conn.unwrap(SmartWireLoad.class);
SmartWireLoad.Result r = load.loadRows("orders",
    List.of(new Object[]{1, "Café", new BigDecimal("9.50")},
            new Object[]{2, null, new BigDecimal("12.25")}),
    new SmartWireLoad.Options().columns("id", "name", "price"));
System.out.println(r.getSent() + " " + r.getInserted() + " " + r.isCreated());   // 2 2 true
```

Load a CSV file:

```java
SmartWireLoad.Result r = load.loadCsv("orders", Path.of("/data/orders.csv"),
    new SmartWireLoad.CsvOptions().maxErrors(10));
for (SmartWireLoad.BadRow bad : r.getBadRows())   // the rows that the server left out
    System.out.println(bad);                       // row 7 line 8 (column PRICE, NUMERIC(5,2)): ...
```

| Option | Default | Meaning |
|---|---|---|
| table name, `schema(s)` | the current schema | Names follow the SQL identifier rules. A plain name folds to the identifier case of the server, so `orders` loads `ORDERS` on a default NPS. A name in double quotes, for example `"\"orders\""`, keeps its case; `""` inside it is one double quote. Column names, map keys and CSV header names follow the same rule. |
| rows (`loadRows`) | required | A `List` of `Object[]`, of `List`, or of `Map`. Every map must have exactly the keys of the first row. |
| path (`loadCsv`) | required | A UTF-8 CSV file. `header(true)` (the default) reads the column names from the first record. `delimiter(',')` and `quote('"')` set the dialect; `quote(null)` turns quoting off. |
| `columns(names...)`, `column(name, sqlType)` | none | The loaded columns. `column` gives the type of a new column, for example `column("PRICE", "NUMERIC(12,2)")`. |
| `create(...)` | `IF_MISSING` | `IF_MISSING` creates a missing table. `NEVER` gives 42704 when the table does not exist. |
| `maxErrors(n)` | `0` | The number of bad rows that the load may leave out. With `0`, one bad row fails the whole load and nothing is inserted. |
| `queryTimeout(s)` | the connection's query timeout | The timeout in seconds of each statement of the load; `0` is no timeout. |

The `Result` gives `getTable()`, `getSent()`, `getInserted()`,
`getRejected()` (sent minus inserted), `isCreated()` and `getBadRows()`.

- `getInserted()` comes from the command tag of the INSERT, never from the
  number of rows sent. A load never drops a row in silence: each row that
  the server left out is in `getRejected()` and `getBadRows()`, and the
  driver logs a WARNING.
- More bad rows than `maxErrors` give `SmartWireLoad.BadRowsException`
  (SQLSTATE 22000, a `SQLDataException`) with the bad rows. Any other
  server error keeps its own SQLSTATE, for example 57014 after a timeout.
  The bad rows that the server logged are then its next exception
  (`getNextException()`).
- The load refuses these names before any statement, with 42602: an empty
  quoted name, a plain name with a double quote in it, a quoted name that
  is not complete, and a plain name with a `.` in it. For `sales.orders`,
  give `schema("sales")` or write `"\"sales.orders\""` for one name with a
  dot. Two names that are one column (`a` and `A`) are also refused, before
  the driver writes the file.
- Under auto-commit the load runs CREATE TABLE and the INSERT in one
  transaction of its own. So a failed load leaves no table and no row.
- With auto-commit off, the load runs in your transaction and never
  commits. A failed INSERT aborts your transaction on the server: call
  `rollback()`. The rollback also removes a table that the load created.
  Until you call `rollback()`, that table stays in your transaction, and
  the driver logs a WARNING that names it. When the load fails and your
  transaction is not aborted (the driver refuses the result of the INSERT),
  the load drops the table that it created.
- An existing table decides the types. For a new table, the type rules of
  `bulk-load.json` give the type of each column from every value: integers
  are `BIGINT`, `BigDecimal` values are `NUMERIC(p,s)`, `float` and
  `double` are `DOUBLE PRECISION`, text is `NVARCHAR(n)`, `byte[]` is
  `VARBINARY(n)`. The table is `DISTRIBUTE ON RANDOM`.
- `java.time` values with a time zone (`OffsetDateTime`, `ZonedDateTime`,
  `Instant`, `OffsetTime`) are refused: NPS has no time zone in a
  timestamp. Convert them to `LocalDateTime` first.
- `loadCsv` reads an unquoted empty field as NULL and a quoted empty field
  (`""`) as the empty string. A bad row names its CSV line.
- A value that the target column cannot hold fails before the load starts,
  and the error names the row and the column. Examples: a character that
  LATIN9 cannot hold in a `VARCHAR` column, a NUL character, and infinity
  for a `REAL` column.
- `VARCHAR` and `CHAR` values go as LATIN9. `NVARCHAR`, `NCHAR`, `JSON`,
  `JSONB` and `JSONPATH` values go as UTF-8.
- A load with no row into a new table needs the type of each column in
  `column(name, sqlType)`: no value can choose it.
- The temporary directory (mode 0700) and file (mode 0600) are deleted in
  every case; a failed delete logs a WARNING. With `localDataDir` set, they
  are inside that directory. During the load statement the driver serves
  only that file. It refuses every other file that the server names and
  every unload request, and the load fails. The server may write its log
  files only into that directory.
- After a timeout or a cancel, the driver reads the answer of the server to
  its end before it deletes the directory. A log file that the driver
  cannot write (a full disk, a missing directory) is discarded with a
  WARNING. It is never the error of the load.
- On Windows the SQL path has no `\\?\` prefix.

Every rule is data: `bulk-load.json` in the jar, a byte-equal copy of
`smartwire-drivers/bulk-load.json`. It holds the SQL text, the USING
options, the type rules, the CSV text rules and the escape rule. A new row
in the file changes the behaviour with no code change.

The escape rule, proven live on NPS 7.2 and NPS 11.2: the delimiter is
`|`, the escape character is `\`, and NULL is the bare marker `\N`. The
writer puts `\` before `\`, `|`, CR and LF. So the empty string, the text
`\N`, the text `NULL`, a backslash, the delimiter, CR and LF all load as
the same text.

## Query timeout and cancel: no cancel after the complete answer (#1064)

A cancel request that reaches NPS after the end of a statement, while the
session is idle in a transaction, makes NPS abort that transaction. So the
query timeout, `Statement.cancel()` and a close from another thread do this:

- When the driver waits for the server, the cancel request goes out at once.
- When bytes of the answer are already here, the driver holds the cancel
  while it reads them. The end of the answer voids the cancel. The driver
  sends the held cancel when a read finds no byte for 5 ms, after 8 MiB or
  1 s of reads with no end of the answer, or after 30 s (also when the
  application reads no more rows of an open result set).
- When the timeout or `cancel()` comes between the BEGIN of the driver and
  the statement, the driver sends no cancel request and does not send the
  statement. The call fails with SQLSTATE 57014.
- A cancel can still reach the server after the end of the answer. In a
  transaction NPS 11.2 then sends a late error. The driver waits at most
  0.5 s for it and reads it. The call fails with 57014 (the timeout error
  for a timeout), the transaction is failed (25P02 until `rollback()`, and
  `commit()` throws 40000), and the connection stays open. When the late
  error comes later, the next statement or `commit()` reads it first and
  fails in the same way; the driver does not send that statement.
- Metadata calls, `commit()`, `rollback()` and `isValid` are runs as a
  statement is (#1076). `close()` and `abort()` from another thread, and the
  close of a pooled connection, cancel them and read their answer before
  they close the socket.

## TCP keepalive (#257)

NPS sends no signal when a connection dies. Without keepalive, a pooled or
idle connection finds the loss only at the next statement, and a read can
wait for hours. The driver turns TCP keepalive on for every connection. With
the default values, the operating system finds a dead peer in about
2 minutes (60 s idle, then 4 probes 15 s apart). The driver sends no
heartbeat query.

| Property | Default | Range | Meaning |
|---|---|---|---|
| `tcpKeepAlive` | `true` | `true`, `false` | `false` turns keepalive off |
| `tcpKeepAliveIdle` | `60` | 1..32767 | seconds of silence before the first probe |
| `tcpKeepAliveInterval` | `15` | 1..32767 | seconds between probes |
| `tcpKeepAliveCount` | `4` | 1..127 | probes with no answer before the OS drops the connection |

```
jdbc:smartwire://nps-host:5480/DEV?user=u&tcpKeepAliveIdle=120
```

A bad value fails the connect with SQLSTATE HY024 before any socket opens.

### Common keys of JDBC tools (#381)

| Property | Meaning |
|---|---|
| `loginTimeout` (alias `connectTimeout`) | seconds for the TCP connect and each read of the login; `0` (default) is no limit; it never applies to a query |
| `drainTimeout` | seconds with no data from the server while a close reads the rest of an open result set; default `60`; the limit restarts at each read; after it the driver closes the socket (08006) (#828) |
| `socketTimeout` | alias of `session.query_timeout`: the driver cancels the statement and drains the answer; the socket stays open. It is never a socket read timeout, because a socket close mid-query restarts NPS 7.2 (#188) |
| `ApplicationName` | alias of `session.client_application_name` |

The driver refuses `ssl` and `sslMode`. Use `securityLevel=3` (only TLS) and
`sslVerify` with `sslRootCert`. A value-check error names the key and never
shows the value.
The driver sets the three values through `jdk.net.ExtendedSocketOptions`.
The JDK supports them on Linux and macOS (Java 11 and later) and on Windows
from Java 22. Where the JDK or the platform cannot set a value, keepalive
stays on with the operating-system value for it (Windows: 2 hours idle). The
driver then logs one WARNING that names the value. A Java runtime without
the `jdk.net` module gives the same result. On the Java module path, the jar is an automatic
module and the module system does not resolve `jdk.net` for it (#599). Add
`--add-modules jdk.net` to the `java` command to use the three values there.
The WARNING names this cause.

A connection that keepalive finds dead is a lost connection: the statement
in flight fails with SQLSTATE 08006, and a COMMIT in flight reports that its
outcome is unknown (08007).

## One-click DBeaver setup

The jar self-registers with DBeaver -- no hand-typed class name or URL
template, no separate download:

```
java -jar smartwirejdbc.jar --install-dbeaver
```

No Java on PATH? Use the equivalent setup scripts instead (see
[DBEAVER.md](DBEAVER.md) for full details, all platforms, and the
Kerberos/"leave the password empty" walkthrough):

```
setup/setup-dbeaver.sh --install-dbeaver      # macOS / Linux, no Java required
setup\setup-dbeaver.ps1 -InstallDbeaver        # Windows, no Java required
```

All three configure DBeaver for the **current user only** (no admin/root,
never another user's profile), refuse to run while DBeaver is open (it
would silently discard the change on next exit), and never touch DBeaver's
own bundled `netezza` driver entry.

## API reference

The driver class is `biz.smartassociates.smartwire.jdbc.SmartWireDriver`. It implements `java.sql.Driver`, and JDBC 4.0 service discovery registers it. The JDBC interfaces it implements are `Driver`, `Connection`, `Statement`, `PreparedStatement`, `CallableStatement`, `ResultSet`, `ResultSetMetaData` and `DatabaseMetaData`, plus in-memory `Clob`, `Blob` and `NClob` values. `jdbcCompliant()` returns `false`. Applications use the standard JDBC methods; the sections below list the SmartWire-specific parts.

### URL

```
jdbc:smartwire://host[:port]/database[?key=value&key=value]
```

`SmartWireDriver.URL_PREFIX` is `jdbc:smartwire:`. `acceptsURL(url)` is `true` for a URL that starts with it. `connect(url, info)` returns `null` for another URL. It throws SQLSTATE 08001 for a URL that is not well formed or has no database, and HY024 for a bad property. The default port is `5480`. The default host of `SmartWireDriver.parse` is `localhost`. For the URL rules, key matching and duplicate keys, see [Quick start](#quick-start).

### Connection properties

Give a property in the URL query or in the `Properties` object. The driver matches keys without case. It refuses an unknown key with HY024. `Driver.getPropertyInfo` returns this list with the descriptions.

| Property | Type | Default | Meaning |
|---|---|---|---|
| `user` | string | none | User name. With Kerberos, leave it empty to use the ticket principal. |
| `password` | string | none | Password for the MD5 or SHA-256 login. Not used with Kerberos. |
| `database` (alias `dbname`) | string | none | Database. Replaces the database of the URL path. |
| `securityLevel` | `0`, `1`, `2`, `3` | `0` | `0` prefer cleartext, `1` only cleartext, `2` prefer TLS, `3` only TLS. |
| `sslVerify` | `none`, `ca`, `full` | `none` | TLS server check. `ca` checks the chain (use with `sslRootCert`). `full` adds the host name. |
| `sslRootCert` | file path | none | PEM file with the appliance certificate or its CA. Implies `sslVerify=ca`. |
| `kerberos` | boolean | `false` | `true` requires a completed Kerberos mutual authentication. |
| `krb5Keytab` | file path | none | Keytab for an unattended Kerberos login. |
| `krb5Principal` | string | none | Principal for the keytab or the ticket cache. |
| `winSsoHelper` | boolean | unset | Windows SSPI helper. Unset tries it, `false` never, `true` requires it. |
| `winSsoHelperPath` | file path | none | Path of the Windows SSPI helper executable. |
| `requireForwardSecrecy` | boolean | `false` | `true` refuses cleartext and TLS sessions without forward secrecy. See [TLS forward secrecy](#tls-forward-secrecy-134). |
| `localDataDir` | directory | none | Confines the local file access of external tables to this directory. |
| `unloadOverwrite` | boolean | `false` | `true` lets an external-table unload replace an existing local file. |
| `unloadTimestamp` | boolean | `false` | `true` writes an unload whose file name is taken to `NAME.YYYYMMDD-HHMMSS`. See [External-table files](#external-table-files-no-overwrite-656). |
| `remoteSourceRewrite` | boolean | `true` | `true` rewrites `REMOTESOURCE 'jdbc'` or `'dotnet'` to `'odbc'`. See [Client type and REMOTESOURCE](#client-type-and-remotesource-107). |
| `batchLoad` | boolean | `true` | `false` turns off the automatic external-table load of a large `INSERT ... VALUES` batch. See [Batch fast path](#batch-fast-path-automatic-from-1000-rows). |
| `batchLoadThreshold` | integer | `1000` | A batch of at least this many rows uses the load. |
| `batchExternalTable` | boolean | `false` | Old name: `true` means a threshold of 1; `false` turns the fast path off. |
| `tcpKeepAlive` | boolean | `true` | TCP keepalive on the session socket. |
| `tcpKeepAliveIdle` | integer, 1..32767 | `60` | Seconds of silence before the first probe. |
| `tcpKeepAliveInterval` | integer, 1..32767 | `15` | Seconds between probes. |
| `tcpKeepAliveCount` | integer, 1..127 | `4` | Probes with no answer before the OS drops the connection. See [TCP keepalive](#tcp-keepalive-257). |
| `loginTimeout` (alias `connectTimeout`) | seconds | `0` | Limit of the TCP connect and each read of the login. `0` is no limit. It never applies to a query. |
| `socketTimeout` | seconds | `0` | Alias of `session.query_timeout`. The driver cancels the statement and drains the answer; the socket stays open. |
| `drainTimeout` | seconds, 1..2147483 | `60` | Time without data while a close reads the rest of an open result set. After it the driver closes the socket and the close throws 08006. |
| `ApplicationName` | string | none | Alias of `session.client_application_name`. |
| `char_varchar_encoding` | `latin9`, `latin1`, `utf8` (and the `smartwire-python` spellings) | `latin9` | Decode of the stored bytes of a CHAR or VARCHAR table value. `utf8` refuses bytes that are not UTF-8 with 22021. A row with no table is always UTF-8. See [CHAR and VARCHAR encoding](#char-and-varchar-encoding-956). |
| `json_encoding` | `auto`, `utf8`, `latin9` | `auto` | Decode of a JSON, JSONB or JSONPATH value: UTF-8, and LATIN9 when the bytes are not valid UTF-8. See [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063). |
| `session.<name>` | per setting | per setting | A session setting that the catalog `session-settings.json` lists. |

The catalog `smartwire-drivers/session-settings.json` defines the `session.<name>` keys. The active rows are `time_zone`, `client_application_name`, `client_workstation_name`, `client_user_id`, `client_accounting_string`, `priority`, `query_timeout`, `inlist_threshold`, `show_deleted_records`, `serializable`, `max_query_restarts`, `enable_hashjoin`, `enable_mergejoin`, `enable_nestloop`, `enable_seqscan`, `enable_jit_stats`, `enable_jit_join`, `enable_factrel_planner` and `factrel_size_threshold`. The contract is in `docs/session-settings.md`.

```java
Properties p = new Properties();
p.setProperty("user", "admin");
p.setProperty("password", "secret");
p.setProperty("securityLevel", "3");
p.setProperty("sslVerify", "full");
p.setProperty("sslRootCert", "/etc/ssl/nps-ca.pem");
p.setProperty("session.query_timeout", "300");
Connection c = DriverManager.getConnection("jdbc:smartwire://nps-host:5480/DEVELOPMENT", p);
```

### SmartWire-specific classes and methods

| Member | Purpose |
|---|---|
| `SmartWireDriver.URL_PREFIX` | `String` constant `jdbc:smartwire:`. |
| `SmartWireDriver.parse(String url, Properties info)` | Returns the public class `SmartWireDriver.Params` (the parsed host, port, database and options). Throws `SQLException` for a bad URL. |
| `SmartWireDriver.getParentLogger()` | Returns the `java.util.logging` logger `biz.smartassociates.smartwire.jdbc`, the parent of every driver logger. |
| `SmartWireCatalog` (public interface) | `getDdl`, `getDdlStatements`, `getDdlKinds`, `exportDdl`, the catalog lists, `getIdentifierCase` and `foldName` through `connection.unwrap(SmartWireCatalog.class)`. See [DDL reconstruction](#ddl-reconstruction-956). |
| `SmartWireSession` (public interface) | `transaction(work)` through `connection.unwrap(SmartWireSession.class)`. See [Transactions, onConnect and the command tag](#transactions-onconnect-and-the-command-tag). |
| `SmartWireStatus` (public interface) | `getStatusMessage()` through `statement.unwrap(SmartWireStatus.class)`: the last command tag, for example `INSERT 0 5`. |
| `SmartWireDataSource.setOnConnect(OnConnect)` | The set-up of each new physical connection. |
| `Connection.abort(Executor)` | Returns at once. The close (cancel, drain, close) runs on the executor. |
| `Connection.isValid(int timeout)` | Runs a probe query. Returns `false` when `timeout` seconds pass with no answer. A negative value throws HY024. |
| `SmartWireDataSource`, `SmartWireConnectionPoolDataSource`, `SmartWirePooledConnection` | `javax.sql.DataSource`, `ConnectionPoolDataSource` and `PooledConnection`. See [DataSource and connection pools](#datasource-and-connection-pools-989). |
| `Cli` (public class, `main(String[])`) | `java -jar smartwirejdbc.jar` with no argument or `--help` (also `-h`, `-?`, `/?`, `help`) prints how to use the jar as a JDBC driver and the DBeaver commands. A double-click on the jar (no console) shows the same help in a dialog. `--version` prints the driver, JDBC and Java versions. `--install-dbeaver` and `--uninstall-dbeaver` (each with optional `--dbeaver-config <path>`) set up DBeaver; see [One-click DBeaver setup](#one-click-dbeaver-setup). An unknown argument exits with code 2. |

### Optional methods that throw SQLFeatureNotSupportedException

These methods throw `SQLFeatureNotSupportedException` (SQLSTATE `0A000` for `Connection`, `ResultSet` and `DatabaseMetaData`).

| Interface | Methods |
|---|---|
| `Connection` | `setSavepoint()`, `setSavepoint(String)`, `rollback(Savepoint)`, `releaseSavepoint(Savepoint)`, `createSQLXML()`, `createArrayOf(...)`, `createStruct(...)`, `prepareStatement(String, int[])`, `prepareStatement(String, String[])`, and `setNetworkTimeout(Executor, int)` with a value above `0`. Use `isValid(timeout)` or `setQueryTimeout` instead of a network timeout. |
| `Statement` | `getGeneratedKeys()`, and `execute`, `executeUpdate` and `executeLargeUpdate` with `int[]` or `String[]` column arguments. `RETURN_GENERATED_KEYS` also throws, because NPS has no generated keys. `NO_GENERATED_KEYS` runs the plain call. |
| `PreparedStatement` | `setArray`, `setAsciiStream` (all three forms), `setRef`, `setRowId`, `setSQLXML`, `setUnicodeStream`, `setURL`. |
| `CallableStatement` | Every method with a parameter name (`getX(String)`, `setX(String, ...)`, `registerOutParameter(String, ...)`), and `getArray`, `getBlob`, `getClob`, `getNClob`, `getRef`, `getRowId`, `getSQLXML`, `getURL`, `getCharacterStream`, `getNCharacterStream` and `getObject` with a type map or a class. NPS has no OUT parameters other than the return value, so use the index forms. |
| `ResultSet` | All scroll methods (`absolute`, `relative`, `first`, `last`, `previous`, `beforeFirst`, `afterLast`), all `updateX` methods and `insertRow`, `updateRow`, `deleteRow`, `refreshRow`, `cancelRowUpdates`, `moveToInsertRow`, `moveToCurrentRow`, `rowInserted`, `rowUpdated`, `rowDeleted`, and `getArray`, `getRef`, `getRowId`, `getSQLXML`, `getURL`, `getAsciiStream`, `getUnicodeStream` and `getObject` with a type map. A result set is `TYPE_FORWARD_ONLY` and `CONCUR_READ_ONLY`. |
| `DatabaseMetaData` | `getAttributes(...)`. Every other method that the driver does not implement returns a conservative default (`false`, `0` or an empty string), never an exception. |

The driver accepts a request for a scrollable or updatable type on `createStatement`, `prepareStatement` and `prepareCall`. It runs the statement as `TYPE_FORWARD_ONLY` and `CONCUR_READ_ONLY` and adds a warning to the connection. See [Honest edges](#honest-edges) and [Large results stream](#large-results-stream-816).

## Licence and attribution

The driver implements the NPS wire protocol described in
`../smartwire-drivers-program/PROTOCOL.md`, which was compiled from the
published open-source Netezza drivers and from the observed behaviour of
appliances we have access to. No IBM proprietary binary was decompiled,
disassembled or inspected, and no non-public IBM material was used.

This is an independent implementation. It contains no code from any other
driver, and its protocol behaviour was verified against IBM's published
nzgo and nzpy drivers.

> **Published.** The jar is on
> [Maven Central](https://central.sonatype.com/artifact/biz.smart-associates/smartwire-jdbc)
> as `biz.smart-associates:smartwire-jdbc` (the groupId and the artifactId
> come from `pom.xml`). The Java module name is
> `biz.smartassociates.smartwire.jdbc`.

---

Built and maintained by [Smart Associates](https://smart-associates.biz) -
IBM Netezza engineering since 2003. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
