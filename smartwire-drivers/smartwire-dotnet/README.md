# SmartAssociates.SmartWire - pure .NET ADO.NET driver for IBM® Netezza®

Connect C#/.NET to IBM Netezza (NPS) with **zero dependencies**: no ODBC, no
native client libraries, no DSNs. The provider implements the NPS wire
protocol directly over a `TcpClient` (BCL crypto + `SslStream` for TLS).

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Quick start

```csharp
using SmartAssociates.SmartWire;

using var conn = new SmartWireConnection(
    "Host=nps-host;Database=DEVELOPMENT;Username=admin;Password=secret");
conn.Open();

using var cmd = conn.CreateCommand();
cmd.CommandText = "SELECT id, name FROM customers WHERE name = @name";
((SmartWireParameterCollection)cmd.Parameters).AddWithValue("@name", "O'Brien");
using var rdr = cmd.ExecuteReader();
while (rdr.Read())
    Console.WriteLine($"{rdr.GetInt32(0)} {rdr.GetString(1)}");
```

Connection string keys: `Host`, `Port` (5480), `Database`, `Username`,
`Password`, `SecurityLevel` (0 prefer unsecured, 1 only unsecured,
2 prefer TLS, 3 require TLS).

Other keys: `User` (an alias of `Username`), `SslVerify` (none, ca or
full), `SslRootCert`, `RequireForwardSecrecy`, `Kerberos`,
`KerberosUsername`, `KerberosPassword`, `KerberosDomain`,
`RemoteSourceRewrite`, `LocalDataDir`, `UnloadOverwrite`, `UnloadTimestamp`, `TcpKeepalive`,
`TcpKeepaliveIdle`, `TcpKeepaliveInterval`, `TcpKeepaliveCount`, `DrainTimeout`,
`char_varchar_encoding`, `json_encoding`, `Pooling`, `MaxPoolSize`, `ConnectionIdleLifetime`,
`PoolTimeout` and `Session.<name>`. Keys are not
case-sensitive. `Open()` refuses an unknown key and a bad value of
`Port`, `SecurityLevel`, `SslVerify` or `RequireForwardSecrecy` before it
connects (#227). The error names the key and the allowed values, so a
typing error never gives a cleartext session. The error names an
unknown key only when it is close to a known key (a typing error), and it
never shows a value.

TCP keepalive (#257) is on by default: idle 60 s, interval 15 s, count 4
(`TcpKeepaliveIdle`, `TcpKeepaliveInterval`, `TcpKeepaliveCount`), so a
dead peer is found in about 2 minutes. `TcpKeepalive=false` turns it off.
A platform that cannot set one value keeps its OS default for it and the
driver writes a WARNING. A statement in flight then reports a closed
connection, and a COMMIT in flight reports "outcome unknown".

A failed local-file load (#292) keeps the session: the driver sends the
12-byte error frame, and the error has the local reason and the server text.

A value that contains `;` must be in quotes, as in ADO.NET:
`Password="a;b"` or `Password='a;b'`. Inside the quotes, write the quote
character two times for one quote (`Password="a""b"` gives `a"b`).
Each key may appear once: `Open()` refuses a repeated key (`User` and
`Username` count as one key), so a later `SecurityLevel=0` cannot undo an
earlier `SecurityLevel=3`.

Upgrade note (0.2.9): a value that starts with `"` or `'` is now a quoted
value. A password such as `"abc"` now loses its quotes, and a password
such as `"abc` (no closing quote) is refused. Write such a password in
the other quote character, or double the quote: `Password='"abc"'`.

## Text encoding of CHAR and VARCHAR (#949)

The appliance sends CHAR, VARCHAR and VARFIXEDCHAR values of a table in
the stored encoding of the database. The driver decodes them as LATIN9
(ISO-8859-15) by default. The connection string key
`char_varchar_encoding` selects another encoding:

| Value | Also accepted | Encoding |
|---|---|---|
| `latin9` (default) | `latin-9`, `iso-8859-15` | ISO-8859-15 |
| `latin1` | `latin`, `iso-8859-1` | ISO-8859-1 |
| `utf8` | `utf-8` | UTF-8 |

The key and the value are not case-sensitive. NCHAR and NVARCHAR
are always UTF-8. `Open()` refuses an unknown or empty value before it
connects. The driver never falls back to LATIN9 in silence.

With `utf8`, bytes that are not valid UTF-8 fail the statement with
SQLSTATE 22021. The error names the column. The driver never returns
NULL, an empty string or U+FFFD for such a value. The driver reads the
rest of the answer first, so the connection stays open. The server
statement did not fail, so an open transaction continues.

The same rule applies to NCHAR and NVARCHAR values and to every other
value of a text-format row (a SELECT with no FROM), whatever the key
says (#995). A data reader throws the error when `Read()` comes to the
refused row. A reader that you close before that row, or a result set
that you skip with `NextResult()`, does not throw it: you read no wrong
value. A server error is always thrown.

```csharp
var cs = "Host=nps-host;Database=DEVELOPMENT;Username=admin;Password=secret;char_varchar_encoding=utf8";
```

### JSON, JSONB and JSONPATH (#1063)

NPS 11.2 has no fixed encoding for these types. When every character of
a value exists in LATIN9, the server sends the value in LATIN9. When one
character does not exist in LATIN9, the server sends the whole value in
UTF-8. The bytes have no marker. The driver therefore decodes a JSON,
JSONB or JSONPATH value as UTF-8, and when the bytes are not valid UTF-8,
as LATIN9. It never fails such a value with SQLSTATE 22021.

The connection string key `json_encoding` forces one decoder:

| Value | Also accepted | Decoder |
|---|---|---|
| `auto` (default) | | UTF-8; LATIN9 when the bytes are not valid UTF-8 |
| `utf8` | `utf-8` | UTF-8 only; other bytes fail with SQLSTATE 22021 |
| `latin9` | `latin-9`, `iso-8859-15` | LATIN9 only |

Limit of the server: a LATIN9 value whose bytes are also valid UTF-8
reads as the UTF-8 text. For example, the LATIN9 text `Ã©` has the bytes
`c3 a9`, and the driver reads `é`. The bytes cannot show this case. Set
`json_encoding=latin9` when all JSON text of the database is LATIN9.
`char_varchar_encoding` does not change the JSON rule. NPS 7.2 has no
JSON types.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `@name` parameters | ✅ |
| `ExecuteNonQuery` affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`SecurityLevel` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |
| `BeginTransaction` / `Commit` / `Rollback`, and BEGIN/COMMIT/ROLLBACK SQL | ✅ |
| Notices (EXPLAIN plans, SHOW answers): `Notices`, `InfoMessage` | ✅ |
| Multi-statement text: `NextResult`, `RecordsAffected` | ✅ |
| `DbProviderFactory` (`SmartWireFactory`), `DbBatch`, `DbDataAdapter`, `Prepare` (#982) | ✅ |
| Exact NUMERIC(38): `GetSqlDecimal`, `GetFieldValue<SqlDecimal>` / `<BigInteger>` (#982) | ✅ |
| Connection pool, opt-in (`Pooling=true`) (#982) | ✅ |
| JSON, JSONB and JSONPATH columns on NPS 11.2 (#1024) | ✅ |
| Catalog API, `GetSchema` and DDL reconstruction (#1015) | ✅ |

The driver sends `SET CLIENT_VERSION = 'Release 12.0.5.0'` as the first
statement of each session (#1024). NPS 11.2 sends JSON, JSONB and
JSONPATH values only to a client of Release 11.2 or later; with no
client version it fails with "Client does not support JSON datatype".
NPS 7.2 accepts the statement. The values read as text.

## Catalog API and DDL reconstruction (#1015)

`connection.Catalog` lists the objects of the system and gives the CREATE
text of an object. `connection.GetSchema` gives the same lists through
the ADO.NET standard.

```csharp
using var conn = new SmartWireConnection(cs);
conn.Open();
var cat = conn.Catalog;

DataTable tables = cat.Tables(schemaPattern: "ADMIN", tablePattern: "SALES%");
DataTable columns = cat.Columns("ADMIN", "SALES_2026");
DataTable keys = cat.PrimaryKey("ADMIN", "SALES_2026");

string ddl = cat.TableDdl("ADMIN", "SALES_2026");
// CREATE TABLE "ADMIN"."SALES_2026" ( ... ) DISTRIBUTE ON ("ID") ORGANIZE ON ("DAY");
// COMMENT ON TABLE ... ; COMMENT ON COLUMN ... ;

DataTable same = conn.GetSchema("Tables", new[] { null, "ADMIN", "SALES%", null });
```

- Lists: `Databases`, `Schemas`, `Tables`, `Views`, `Columns`,
  `Procedures`, `Synonyms`, `Sequences`, `PrimaryKey`, `UniqueKeys`,
  `ForeignKeys` and `ReferencingKeys`. Each gives a `DataTable`.
  `Keys(schema, table)` gives the four key lists of one table in one call.
  The key functions throw when the table does not exist, so "no keys"
  never hides a wrong name; a table with no key gives an empty list. The
  column names are those of the catalog query, in lower case
  (`database`, `schema`, `tablename`, `attname`, `format_type`, ...).
- DDL: `TableDdl`, `ViewDdl`, `ProcedureDdl`, `SynonymDdl` and
  `SequenceDdl` give the statements as one text. `Ddl(kind, parameters)`
  gives them as a list. The table text has the columns, the types, NOT
  NULL, DEFAULT, the primary, unique and foreign keys, `DISTRIBUTE ON`,
  `ORGANIZE ON` and the `COMMENT` statements. The table DDL rule refuses
  an external table and a temporary table; `ExternalTableDdl` renders an
  external table (see below).
- `Query(key, parameters)` and `QueryAsync` run a query of the catalog
  file by its key (`QueryKeys` lists the keys). `DdlAsync` is the async
  form of `Ddl`.
- Every query and every DDL rule is a row of `catalog-queries.json`. The
  driver embeds a byte-equal copy of the file that all SmartWire drivers
  share, and picks the row for the version of the server. The driver code
  holds no catalog SQL.
- **Names follow the SQL rule.** Every named function (the lists,
  `Columns`, the keys, `ExternalTable`, `Ddl` and `ExportDdl`) reads a name
  the way an SQL statement reads it. A plain name folds to the case that
  the server uses for an unquoted name: the driver reads `identifier_case`
  once for each connection (`UPPERCASE` on NPS 7.2 and 11.2) and folds with
  the `identifier_folds` rows of the catalog file. So `cat.Columns("admin",
  "sales")` finds ADMIN.SALES. A name in double quotes keeps its exact
  case: the C# text `"\"MixedCase\""` finds MixedCase, and a doubled quote
  inside is one quote. A name that starts with a double quote must end with
  one, else the call throws. The fold works on each character on its own,
  so `icx_straße` becomes `ICX_STRAßE`, as NPS stores it. A pattern follows
  the same rule. The generic `Query` and `GetSchema` do not fold: they take
  a name as NPS stores it, so a tool that lists objects and then asks for
  each one must pass the stored name (in double quotes to a named function).
  `cat.FoldName(name)` and `cat.GetIdentifierCase()` are the public form of
  the rule. A pattern is a LIKE pattern: `%` and `_` match, and a backslash
  before `_` or `%` matches that character. A `null` pattern matches every
  name. A `null` database is the current database.
- A value goes into the SQL as a literal through the same function as a
  command parameter (quotes doubled, a NUL refused). A database, schema
  or sequence name that becomes an identifier is quoted.
- A failed catalog read throws. It never gives an empty table. A list
  with no match is an empty table with its columns. A lookup of one
  object (`Columns`, `TableDdl` and the other DDL methods) that finds no
  row throws "no such object".
- `GetSchema()` lists the collections: `MetaDataCollections`,
  `Restrictions`, `DataSourceInformation`, `Databases`, `Schemas`,
  `Tables`, `Views`, `Columns`, `Procedures`, `Synonyms`, `Sequences`,
  `PrimaryKeys`, `UniqueKeys`, `ForeignKeys`, `ReferencingKeys`, and
  every other query key of the file under its own name. The restrictions
  of a collection are the parameters of its query, in order (see the
  `Restrictions` collection): for `Tables` they are `database`,
  `schema_pattern`, `table_pattern` and `objtype_pattern`. `Columns` and
  the key collections need `schema` and `relation`.
- Limits: the lists read the catalog views of one database. The driver
  does not use the cross-database `_xdb` views. A sequence DDL starts at
  the next value of the sequence, as the catalog file says.

### Storage, sessions, accounts, routines and DDL export

Each function has an `Async` form (for example `TableSizesAsync`). A
pattern is a LIKE pattern; `null` matches every name.

```csharp
DataTable sizes = cat.TableSizes(schemaPattern: "ADMIN");   // ALLOCATED_BYTES, USED_BYTES, SKEW
DataTable sessions = cat.Sessions(userPattern: "ADMIN");
DataTable running = cat.RunningQueries();
DataTable recent = cat.QueryHistory(userPattern: "ADMIN");  // newest first
DataTable users = cat.Users();
DataTable groups = cat.Groups();
DataTable members = cat.GroupMembers(groupPattern: "DBA%");
DataTable funcs = cat.Functions(schemaPattern: "ADMIN");    // includeSystem: true adds built-ins
DataTable aggs = cat.Aggregates();
DataTable found = cat.Objects("SALES%", objTypePattern: "TABLE");
DataTable views = cat.PlainViews(schemaPattern: "ADMIN");   // OBJTYPE 'VIEW' only
DataTable ext = cat.ExternalTable("ADMIN", "EXT_SALES");    // one row: DATAOBJECT and the options

string extDdl = cat.ExternalTableDdl("ADMIN", "EXT_SALES"); // CREATE EXTERNAL TABLE ... USING (...)

IReadOnlyList<string> stmts = cat.ExportDdl("ADMIN");       // the DDL of a whole schema
IReadOnlyList<string> some = cat.ExportDdl("ADMIN", objects: new[] { "table", "view" });
```

- A user without the ADMIN privilege sees only some rows of `Sessions`,
  `Users` and `QueryHistory`. That is a valid answer, not an error.
  `RunningQueries` can be empty.
- `TableSizes`, `Functions`, `Aggregates` and `Objects` skip the system
  objects. Pass `includeSystem: true` to list them too.
- `ExternalTable` throws when the external table does not exist.
  `ExternalTableDdl` throws when the rule cannot rebuild the table: a
  fixed-length or compressed table, a table with an option that the rule
  does not render (a cloud connection string, LAYOUT or RECORDLENGTH), or a
  DATAOBJECT path that NPS stores one quote short.
- `ExportDdl(schema, database, objects)` returns the statements of one
  schema in the order in which they must run. The order is the
  `ddl.export` section of the catalog file: sequences, tables, external
  tables, views, procedures and synonyms. The export holds these six kinds
  only. It does not export functions, aggregates, libraries or
  materialized views, and a schema that holds them is not an error.
- `schema` and `database` are names as an SQL statement reads them:
  `ExportDdl("admin")` exports ADMIN, and `ExportDdl("\"admin\"")` finds no
  schema on an UPPERCASE system. A schema that does not exist throws; it
  never gives an empty list. A schema with none of the six kinds gives an empty
  list. `objects` limits the kinds (the case does not matter); an empty
  list or an unknown kind throws.
- A rule that refuses a listed object, or an object that is gone, throws
  an error that names the object. The call never gives a partial export.
- The DDL text comes from the catalog, and another user can own the object.
  The renderer therefore checks each raw text of the catalog (a column
  default, a view definition, a type text, RETURNS, a procedure body) and
  throws for: a `;` outside a literal, a quoted name or a comment; a literal,
  quoted name or block comment that does not end; a `--` comment that runs
  to the end of the text; a NUL character; and the word `END_PROC` inside a
  procedure body (in any letter case and any place). Only a view definition,
  which ends its statement, may end with one `;`. A NULL value in an
  identifier or literal place of a rule is an error, never an empty name or
  an empty literal. NPS block comments nest, so every SQL scanner of the
  driver (the statement splitter, the `@name` scanner, the REMOTESOURCE
  rewrite and this check) ends a comment at the `*/` that matches its own
  `/*`.

## ADO.NET provider parts (#982)

- **Provider factory.** `SmartWireFactory.Instance` makes connections,
  commands, parameters, data adapters and batches. .NET has no
  machine.config: call `SmartWireFactory.Register()` once at start, then
  `DbProviderFactories.GetFactory("SmartAssociates.SmartWire")` works.
  `DbProviderFactories.GetFactory(connection)` works with no
  registration. There is no command builder: the NPS row description
  names no base table and no key.
- **Batch.** `connection.CreateBatch()` gives a `SmartWireBatch`. Each
  `SmartWireBatchCommand` has its own parameters. The driver sends the
  whole batch as one text in one round trip. The first error stops the
  batch. Measured on NPS 7.2 and 11.2: outside a transaction, each
  statement before the error stays committed, and no statement after it
  runs. `ExecuteNonQuery` returns the sum of the INSERT, UPDATE and
  DELETE counts, or -1 when no statement of the batch has a count (only
  SELECT or DDL), as the other ADO.NET providers do. After
  `ExecuteNonQuery` or `ExecuteScalar`, each
  `RecordsAffected` holds the count of its own command; it is -1
  (unknown) after an error and after `ExecuteReader`.
- **Data adapter.** `SmartWireDataAdapter` fills a `DataTable` and runs
  your `InsertCommand`, `UpdateCommand` and `DeleteCommand` with
  `SourceColumn` parameters. An UPDATE or DELETE that changes no row
  gives `DBConcurrencyException`.
- **Prepare.** NPS has no server-side prepare on this protocol, because
  parameters bind as SQL literals on the client. `Prepare()` does the
  client-side work early. It refuses a closed connection, an empty text,
  `SET DATESTYLE`, an unterminated literal, identifier or comment, and a
  parameter value with no SQL literal. Each later run of the same text
  uses the kept scan.
- **Exact NUMERIC(38).** `System.Decimal` holds 28-29 digits, and NPS
  NUMERIC holds 38. `GetDecimal` and `GetValue` never round: a value that
  does not fit throws `SmartWireException` with SQLSTATE 22003. Read such
  a value exactly with `GetSqlDecimal` (or `GetFieldValue<SqlDecimal>`),
  with `GetBigInteger` (or `GetFieldValue<BigInteger>`) when it has no
  fraction, or with `GetString`. A NULL gives `SqlDecimal.Null` from
  `GetSqlDecimal` and `GetFieldValue<SqlDecimal>`, as in SqlClient. Server
  text that is not a number gives SQLSTATE 22P02; a number with more than
  38 digits gives 22003. A `SqlDecimal` or `BigInteger`
  parameter binds exactly.
- **Connection pool.** `Pooling=true` turns the pool on; it is off by
  default. One pool holds the sessions of one connection string and its
  session settings. `Close` and `Dispose` give a clean session back.
  An open or failed transaction is rolled back first. A session is
  closed, not pooled, when a data reader is open or a statement runs
  (the driver drains it first, #188), when a cancel request is still in
  progress (it could reach the next statement on the session), or when a
  statement can have changed the session. NPS has no `RESET ALL`.
  The check fails closed: a statement keeps the session in the pool only
  when its first keyword is `SELECT`, `WITH`, `INSERT`, `UPDATE`,
  `DELETE`, `TRUNCATE`, `BEGIN`, `START`, `COMMIT`, `END`, `ROLLBACK`,
  `ABORT`, `SHOW`, `EXPLAIN`, `DROP`, `GRANT`, `REVOKE`, `COMMENT`,
  `GROOM` or `GENERATE`, or when it is a `CREATE` that is not
  `CREATE TEMP`, `TEMPORARY`, `GLOBAL` or `LOCAL`, or an `ALTER` that is
  not `ALTER SESSION`. A `SELECT` or `WITH` with `INTO TEMP` (also
  `TEMPORARY`, `GLOBAL` or `LOCAL`) makes a temp table, so it closes the
  session too. Every other statement closes the session at
  `Close`: `SET`, `RESET`, `CALL`, `EXEC`, `EXECUTE` and any other
  keyword. Limit: a procedure called in a query (`SELECT my_proc()`) is
  not seen. After such a call, call `connection.MarkSessionDirty()`, and
  `Close` then closes the session. The pool key holds the OS identity
  (the Windows user, or the user and `KRB5CCNAME` on Linux and macOS), so
  two Kerberos identities never share a session. `Database` and
  `DataSource` keep their values after `Close`. `MaxPoolSize` (default
  100) limits the open sessions of one pool; an `Open` waits
  `PoolTimeout` seconds (default 15) for a free one and then fails.
  An idle session closes after `ConnectionIdleLifetime` seconds
  (default 300). `SmartWireConnection.ClearPool(connection)` and
  `ClearAllPools()` close the idle sessions.

## TLS, forward secrecy and cancel (#180, #134, #188)

- On Linux the driver offers its own cipher-suite list: TLS 1.3 and
  ECDHE/DHE suites first, then the static RSA suites that NPS 7.2 needs
  (`TLS_RSA_WITH_AES_256_CBC_SHA256`). Before, the list came from the host
  OpenSSL configuration, and a host with no system cipher list could not
  reach NPS 7.2. Windows and macOS use the OS defaults.
- A TLS handshake that fails before the server certificate (no shared
  protocol version or cipher suite) now says so. Only a rejected
  certificate gives "certificate verification failed".
- A rejected certificate names the cause (#1043). With `SslVerify=full`,
  a host-name mismatch names the host name that the driver checked and
  the DNS names and IP addresses in the certificate's subjectAltName. A
  chain that is not trusted asks for `SslRootCert`. The text says that a
  stock appliance certificate cannot pass `full` only when the
  certificate has no subjectAltName, and it gives the end date only when
  the certificate is expired.
- TLS 1.2 is the floor on every OS (#179, #982): the driver offers TLS
  1.2 and TLS 1.3 only, also on Windows and macOS, where the OS policy
  chose the versions before. An NPS 7 rack that speaks only TLS 1.0 or
  1.1 fails the handshake. Enable TLS 1.2 on such a rack: set
  `enable_tls_v12 = true` in `$NZ_DATA_DIR/postgresql.conf` and restart
  NPS (see `TLS-CERTIFICATES.md`, section 5).
- A server that closes the TCP connection during the TLS handshake gives
  "the server closed the connection during the TLS handshake". Every
  refused or failed handshake closes the socket at once.
- NPS 7.2 chooses static RSA key exchange, so its TLS sessions have no
  forward secrecy: anyone who records a session and later gets the
  server's RSA key can decrypt it. The driver writes one WARNING per such
  connection (stderr and `DebugLog`). Set `RequireForwardSecrecy=true` to
  refuse such a session: the driver closes the socket after the TLS
  handshake and sends no user name, password or Kerberos token.
  NPS 11.2 (ECDHE) passes.
- `RequireForwardSecrecy=true` demands TLS. If the server declines TLS,
  the driver closes the socket before the USER frame and fails with
  "require_forward_secrecy needs a TLS session, but the server declined
  TLS (or the security level allows cleartext); the connection was closed
  before authentication.". With the key, `SecurityLevel=0` (prefer
  unsecured, the default) asks the server for TLS, as `SecurityLevel=2`
  does. With `SecurityLevel=1` (only unsecured) the driver fails at once,
  with no network I/O. Every refusal closes the socket.
- Cancel and query timeout: the driver sends the NPS cancel request and
  reads the reply to its end, so the connection stays usable. If the
  server does not end the statement within 10 s, the driver closes the
  connection. NPS 7.2 restarts when a client closes its socket while a
  query runs, so the driver never closes first.
- After it sends the cancel request, the driver reads the cancel socket
  until the server closes it, as libpq does. One 5 s deadline covers the
  dial and the read. The statement call returns only after that, so a
  late cancel cannot fail the next statement. This applies to the query
  timeout and to `Cancel()` from another thread. `Cancel()` with no
  statement running sends nothing. A timeout can therefore take up to
  5 s longer when the server is slow to apply the cancel.
- No cancel after the complete answer (#1025). A cancel request that
  reaches NPS after the end of the statement aborts an open transaction.
  When the query timeout expires or `Cancel()` is called, the driver
  sends the cancel request at once only when the reader waits on the
  server or an external-table load sends its file. Else it holds the
  request while the reader takes bytes that are already received. The
  held request goes out when a read gets no byte within 5 ms, when the
  reader has read 8 MiB or for 1 s with no end of the answer, or after
  30 s (a timer, so it also applies when the application has stopped
  reading). When the reader finds the end of the answer first, the driver
  sends nothing, and the statement gives its result.
- A held request can still cross a complete answer. In a transaction,
  the driver then waits at most 0.5 s for the extra error of the server,
  marks the transaction failed and throws the timeout or cancel error
  (57014). The connection stays open. An extra error that comes later is
  read before the next statement, never as its answer. A `COMMIT` after
  such an abort fails with SQLSTATE 40000 (rolled back), and the text
  names the cancel request.
- A close that must end a read before the end of the answer sends a held
  cancel request first.
- A cancel can be lost (sent before the statement starts, or ignored).
  If the server has not ended the statement at half the drain deadline
  (5 s), the driver sends the cancel request once more. It closes only at
  the full deadline.
- The cancel request dials the connected address of the session socket,
  not a new DNS lookup of the host name.
- `Close()` or `Dispose()` while a statement runs on another thread
  (not a statement that streams to an open data reader, see #816)
  cancels the statement, waits for the drain, and closes only then. It
  sends no ROLLBACK after that cancel: the server rolls back an open
  transaction when the session ends.
- A cancel that lands during `BEGIN` or `COMMIT` leaves the transaction
  state unknown. The driver then sends `ROLLBACK` with a 5 s deadline and
  writes a WARNING, so the connection is in autocommit again.
- On NPS 7.2 a cancelled `CALL` can end with "Current transaction block
  is aborted" instead of "Query was cancelled.". The driver reports both
  as a query timeout.

## Transactions, notices and multi-statement text (#155)

- Outside a transaction, each statement commits on its own.
  `conn.BeginTransaction()` opens a real transaction. `Commit()` and
  `Rollback()` end it, and the connection can then begin the next one.
  `Dispose()` without `Commit()` rolls back. NPS runs every transaction as
  SERIALIZABLE, so `IsolationLevel` is always `Serializable`.
- NPS sends no transaction status. The driver follows the command tags.
  After a failed statement in a transaction, every statement except
  ROLLBACK throws `SmartWireException` with `SqlState` 25P02 and is not
  sent. A COMMIT (API or SQL text) of such a transaction sends ROLLBACK and
  throws with `SqlState` 40000.
- A COMMIT (`Commit()`, or COMMIT, COMMIT WORK or END as SQL text) that
  the server answers with the tag ROLLBACK throws with `SqlState` 40000
  "rolled back, not committed" (#248). NPS 7.2 and 11.2 refuse END as a
  syntax error, and they answer the COMMIT of an aborted transaction with
  the tag COMMIT and the NOTICE "transaction is aborted, COMMIT ignored".
  The driver's own tracking of failed statements catches most of these
  cases (40000, see above). A COMMIT answer with a NOTICE that contains
  "COMMIT ignored" also throws 40000 "rolled back, not committed", with
  the notice text in the message (#282).
- A connection lost during the COMMIT round trip throws with `SqlState`
  08007 "commit outcome unknown" (#248). The COMMIT can have landed before
  the loss. Check the data before you run the transaction again. The
  driver sends no ROLLBACK on the lost connection.
- `cmd.Notices`, `conn.Notices` and the reader's `Notices` hold the NOTICE
  texts of the last statement (at most 100). `conn.InfoMessage` fires for
  each statement that has notices. `ExecuteReader` of EXPLAIN or SHOW gives
  a reader with `FieldCount` 0.
- `SELECT 1; SELECT 2` gives two result sets: call `NextResult()`.
  `ExecuteNonQuery` and `RecordsAffected` add up the INSERT, UPDATE and
  DELETE counts of all statements. Both give -1 when no statement has a
  count. An error in any statement throws.
- An empty or blank `CommandText` throws, and nothing goes to the server.
- `cmd.Transaction` is not checked, as in Npgsql. NPS has one session per
  connection, so every command on a connection runs in that connection's
  open transaction, set or not.
- An `InfoMessage` handler runs after the driver has read the whole reply
  and updated the transaction state. An exception from the handler goes to
  stderr as a WARNING; it never replaces the server error.
- One connection runs one statement at a time. A second call from another
  thread fails at once with "connection busy". If a reply cannot be read to
  its end (a lost socket, a malformed message), the driver closes the
  connection, and the server rolls back an open transaction.
- `ServerVersion` is read once at `Open`, so it also works in a failed
  transaction. `Open` therefore runs `SELECT version()`.
- Notices: at most 100 and at most 1 MiB of text per statement; the oldest
  go first. A notice that comes after an error is kept.

### Release notes: behaviour changes in #155

- `ExecuteScalar` of a multi-statement text returns the value from the
  FIRST result set. Before, it returned the value from the last one.
- An error in statement k of a multi-statement text throws. The result sets
  of statements 1 to k-1 are not returned. This is deliberate: a failed
  text must never read as a partial success.
- `ExecuteReader` of a statement with no result set (INSERT, EXPLAIN, SHOW)
  returns a reader with `FieldCount` 0. Before, it threw "statement
  returned no result set".

## Streaming results (#816)

`ExecuteReader` returns at the first result set. The reader reads the rows
from the socket as `Read()` or `ReadAsync()` moves on, through a buffer of
at most 1024 rows. Memory stays flat: 1M rows need no more memory than 10.

- An error before the first result set throws from `ExecuteReader`. An
  error after some rows throws from `Read`, with its `SqlState`.
- Until the reader reaches the end of the last result set or is closed, the
  connection is busy. Another command on it throws `SmartWireException`
  "connection busy: a data reader is open on this connection". Nothing is
  sent, and the reader goes on. This is also true when the whole answer is
  already in the buffer. A reader that never reaches its end and is never
  closed keeps the connection busy until `Connection.Close`.
- `Close` or `Dispose` before the end reads the rest of the answer and drops
  it. The driver sends no cancel, so an open transaction stays usable, and it
  never closes the socket under a running answer (NPS 7.2 restarts then,
  #188). `Close` throws a server error in the rest; `Dispose` writes it to
  stderr as a WARNING. The transaction state has it in both cases. To stop
  a long result early, call `cmd.Cancel()` first.
- `DrainTimeout` (connection-string key, seconds, default 60) limits that
  drain. The limit starts again at each message from the server, so a slow
  but live answer does not fail. The limit counts whole messages: one very
  wide row on a slow link must arrive within the limit. When the server
  sends nothing for this time, the driver closes the connection. The reader's `Close`, and
  `Connection.Close` with an open reader, then throw an error. The
  server may still run the statement, and it rolls back an open transaction.
- The `CancellationToken` of `ReadAsync` covers the wait for a row. It sends
  the server cancel for this statement only. The driver then reads the
  answer to its end, and the connection stays usable.
- `CommandTimeout` counts only the time that the driver waits for the
  server, as in SqlClient. While the reader's buffer is full and the caller
  does not read, the timeout pauses: a slow caller is never timed out. When a
  server stalls longer than the timeout, the driver cancels the statement,
  drops the rest and reads the answer to its end. The next `Read` throws
  "query timeout expired" with `SqlState` 57014. After a `Cancel()` or a
  token cancel, the next `Read` throws "statement cancelled" with 57014.
  After any cancel, the reader never ends as a success.
- A reader that is never disposed keeps its producer thread (it wakes every
  100 ms) and keeps the connection busy. `Connection.Close` sends no cancel
  (an early end only drains): it drains the statement (with `DrainTimeout`), ends the thread and frees the connection. After
  `Connection.Close`, the reader throws on `Read`, also when the rest of the
  answer was already in its buffer.
- `RecordsAffected` and the reader's `Notices` are complete after the last
  row is read or the reader is closed.
- `ExecuteScalar` and `ExecuteNonQuery` still read the whole answer.

## SQLSTATE of a server error (#817)

NPS sends no SQLSTATE, only the error text. `SmartWireException.SqlState`
(the `DbException.SqlState` override) gives the code that the rows of
`error-rules.json` give for the text: for example 42P01 for "relation does
not exist" and 22012 for "Divide by 0". The message keeps the server text
unchanged. A text that matches no row gives `null`. The file is a copy of
the Python driver's `error-rules.json`; a test checks that the two are equal.

## Parameter values (#439)

The driver writes each `@name` value into the SQL text. The text never
depends on the thread culture: a `de-DE`, `ar-SA` or `th-TH` application
sends the same text as an `en-US` application.

| .NET type | SQL text |
|---|---|
| `string`, `char`, `Guid` | `'text'`, each quote doubled |
| integer types, `BigInteger`, `decimal`, `float`, `double` | the number, invariant culture |
| `bool` | `true` / `false` |
| `DateTime` | `TIMESTAMP 'yyyy-MM-dd HH:mm:ss.ffffff'` |
| `DateTimeOffset` | the same, for offset zero only; another offset throws |
| `DateOnly` | `DATE 'yyyy-MM-dd'` |
| `TimeOnly` | `TIME 'HH:mm:ss.ffffff'` (the fraction is kept) |
| `TimeSpan` | `'[-][d.]hh:mm:ss[.fffffff]'` |
| `byte[]` | `X'0102AB'` (VARBINARY) |
| an enum | its number |
| `null`, `DBNull.Value` | `NULL` |

### Release notes: behaviour changes in #439

- Before, a date, a time and a `DateTimeOffset` used the thread culture.
  Under `de-DE` the server stored a date with day and month swapped.
- A `DateTimeOffset` with an offset other than zero throws
  `NotSupportedException`: NPS TIMESTAMP has no time zone, and the server
  drops the offset in silence. Bind `value.UtcDateTime` instead.
- `TimeOnly` keeps its fraction. Before, `.5` was lost.
- `byte[]` binds as VARBINARY. Before, the text `System.Byte[]` was sent.
  A VARCHAR column now refuses a `byte[]` with a server error.
- An enum binds as its number. Before, it bound as its name. Bind
  `e.ToString()` to send the name.
- A value of any other type throws `NotSupportedException`. Before, the
  driver sent `ToString()` of the thread culture. Convert the value first.
- The decoded text of a negative number is ASCII under every culture.
  Before, `ar-SA` added U+061C, and `GetInt32` failed.

## Reader value types (#438)

`GetValue`, `GetFieldValue<T>`, the indexer and `ExecuteScalar` return the
CLR type that `GetFieldType` gives:

| NPS type | CLR type |
|---|---|
| BOOLEAN | `bool` |
| BYTEINT, SMALLINT | `short` |
| INTEGER | `int` |
| BIGINT | `long` |
| REAL / DOUBLE PRECISION | `float` / `double` |
| NUMERIC | `decimal` (a value that `decimal` cannot hold exactly, more than 28-29 significant digits, throws `SmartWireException` with SQLSTATE 22003; read it exactly with `GetSqlDecimal`, `GetFieldValue<SqlDecimal>`, `GetFieldValue<BigInteger>` or `GetString`, #982) |
| DATE, TIMESTAMP | `DateTime` |
| TIME | `TimeSpan` (also `GetTimeSpan`) |
| VARBINARY, ST_GEOMETRY | `byte[]` (also `GetBytes`) |
| other types (text, INTERVAL, TIMETZ) | `string` |

### Release notes: behaviour changes in #438

- `GetValue` and `ExecuteScalar` returned a `string` for every column.
  They now return the typed value. Code that cast the value to `string`
  must use `GetString` or `Convert.ToString(v, CultureInfo.InvariantCulture)`.
- `ExecuteScalar` returns `DBNull.Value` for a SQL NULL, and `null` only
  when there is no row.
- `GetDateTime` of a TIME column throws `InvalidCastException`. Before, it
  added the date of today.
- `GetBoolean` throws `InvalidCastException` for a text that is not a
  boolean. Before, it returned `false`.
- `GetChar` of an empty string throws `InvalidCastException`.
- `GetSchemaTable` returns a table, so `DataTable.Load` works. Size,
  precision and nullability are unknown and are DBNull or `true`.
- After `Close()`, `IsClosed` is `true`, and `Read()` throws
  `InvalidOperationException`.

### Release notes: behaviour changes in #440

- On NPS 11.2 a cancelled statement ends with the server text
  `Transaction rolled back by client`. After a `CommandTimeout` the error
  now says `query timeout expired`. After `Cancel()` it says
  `statement cancelled`. The server text stays in the message.
- A command whose `Transaction` belongs to another connection throws
  `InvalidOperationException` and sends nothing. Before, the command ran
  outside the transaction.

### Release notes: behaviour changes in #528

- A BC date or timestamp reads as the server writes it: `0044-03-15 BC`.
  Before, it read as `-0043-03-15`. `GetValue` of a BC value throws,
  because `System.DateTime` has no year before 1 AD; use `GetString`.
- A negative INTERVAL keeps its sign: `-22:00:00`. Before, the sign was
  lost.
- NCHAR(n) is padded to n characters, as CHAR(n) is.
- VARBINARY and ST_GEOMETRY are `byte[]` in `GetValue`, and `GetBytes`
  works. `GetString` gives one character per byte. Before, a computed
  value gave the text `X'FF01'`, and a table value gave the raw text.

### Release notes: behaviour changes in #656

- An unload refuses to replace a local file that exists. The statement
  fails with an error that names the file, and the file keeps its content.
  A load log, bad or stats file never replaces an existing file: the
  driver writes it to a fresh name (job.nzlog.2) and a notice names it. Set `UnloadOverwrite=true` in the connection
  string to replace the files. An existing FIFO still receives the rows.
  Set `UnloadTimestamp=true` to write a taken unload name to
  `NAME.YYYYMMDD-HHMMSS` (local time, then `.2`, `.3`) with a WARNING;
  `UnloadOverwrite` wins when both are set.

### Release notes: behaviour changes in #862

- When an unload fails, the driver removes the file that it created in
  that statement (the default exclusive create or an `UnloadTimestamp`
  name). It removes the file only while the name still points at that
  file. The server error stays the error; a failed removal adds a WARNING.
  `UnloadOverwrite=true`, a FIFO, and log, bad and stats files are never
  removed. An error in a later statement of the same SQL text keeps the
  file of an earlier statement that completed.

### Release notes: behaviour changes in #859

- macOS and Windows: an unload file opens with no link follow
  (O_NOFOLLOW on macOS; FILE_FLAG_OPEN_REPARSE_POINT on Windows). A link
  or junction at the name is refused, also with `UnloadOverwrite=true`.
  A device is refused. A FIFO with no reader is refused at once.
- macOS: an existing FIFO is refused as an existing file under the
  default unload. Set `UnloadOverwrite=true` to write to a FIFO on macOS.
  Linux keeps the #656 rule: an existing FIFO receives the rows.

### Release notes: behaviour changes in #518

- With `LocalDataDir` set, the server's load log (`.nzlog`, `.nzbad`)
  goes to the same file name inside `LocalDataDir`. The server's default
  directory (`/tmp`) is outside it. Before, the driver refused the path
  and the statement failed after the server had committed the rows.
- A load log that the driver cannot write (refused path, I/O error) is
  skipped. The driver writes a WARNING to stderr and adds a notice to
  `Notices`. The load result does not change.

## Small API items (batch B1)

- **Transactions.** `BeginTransaction()` already gives the pattern: `Commit()`
  commits, `Dispose()` without `Commit()` rolls back, a second
  `BeginTransaction()` on the connection throws, and the commit of a failed
  transaction throws (see Transactions above). The driver adds no second
  helper.
  ```csharp
  using (var tx = conn.BeginTransaction())
  {
      // commands on conn
      tx.Commit();   // without this line the Dispose rolls back
  }
  ```
- **`OnConnect`.** `conn.OnConnect = c => { /* set the session up */ };` runs
  after the login and before `Open` returns. If it throws, the driver closes
  the session (a pool never takes it back) and the exception reaches the
  caller of `Open`. It must not leave a transaction open: `Open` then throws
  `InvalidOperationException`. With `Pooling=true` it runs once for each new
  NPS session; a session that the pool lends again does not run it again.
- **`SmartWireConnection.GetPoolStats(conn)`** gives one snapshot of the pool
  of the connection string: `Size`, `Idle`, `InUse`, `MaxSize`, `Waits` (Open
  calls that found no free slot and waited) and `Timeouts` (Open calls that
  gave up after `PoolTimeout`).
- **`cmd.StatusMessage`** and **`reader.StatusMessage`** give the command tag
  of the last statement that the server completed, for example `INSERT 0 5`.
  The tag of a SELECT is `SELECT`, with no count. The value is null before
  the first run and when the first statement failed; after a failed later
  statement it keeps the tag of the last statement that completed. For a
  reader it is there after the last row is read. `ExecuteNonQuery` and
  `RecordsAffected` still give the count.
- **`CommandType.StoredProcedure`** runs `CALL name(@p1, @p2)` with the
  parameters, in order, as bound values: `cmd.CommandText = "ADMIN.MY_PROC"`.
  The name must be `NAME` or `SCHEMA.NAME` (a part in double quotes may hold
  any character except NUL); any other text throws before the send. NPS has
  no OUT parameters, so only `Input` is accepted. `CommandType.TableDirect`
  throws `NotSupportedException`; before, it ran the text as SQL.
- Not added: a row counter of the reader (ADO.NET has none; count the calls
  of `Read()`).

### Release notes: behaviour changes in batch B1

- Plain names in the named catalog functions now fold to the server case. A
  call that passed a mixed-case name as NPS stores it (`"MixedCase"`) must
  put it in double quotes. The generic `Query` and `GetSchema` are unchanged.
- The key functions throw for a table that does not exist. Before, they gave
  an empty table.
- The DDL renderer throws for unsafe catalog text (see the DDL export). An
  empty identifier in a rule is an error.
- A nested block comment is no longer refused by the `@name` scanner: it
  ends at its own `*/`, as on NPS.
- `CommandType.TableDirect` throws; `CommandType.StoredProcedure` works.

## Bulk load (batch B2)

`LoadRows` and `LoadCsv` load many rows with ONE external-table statement
(`INSERT INTO t SELECT * FROM EXTERNAL '<file>' ... USING (...)`) from a
private temporary file. The rules come from the embedded `bulk-load.json`, a
copy of the file that every SmartWire driver shares. Each method has an
`Async` form.

```csharp
// Rows from memory: a new table gets its column types from the values.
var r = conn.LoadRows("orders",
    new List<object?[]> { new object?[] { 1, "a", 9.5m }, new object?[] { 2, null, 12m } },
    columns: new SmartWireLoadColumn[] { "id", "name", ("amount", "NUMERIC(12,2)") });
Console.WriteLine($"{r.Inserted} of {r.Sent} rows into {r.Table}");

// A CSV file with a header line.
var c = conn.LoadCsv("orders", "/data/orders.csv", maxErrors: 10);
foreach (var bad in c.BadRows) Console.WriteLine($"line {bad.Line}: {bad.Column}: {bad.Reason}");
```

- **Names.** A plain name folds to the case of the server (`orders` loads
  ORDERS, `straße` loads STRAßE); a name in double quotes keeps its case.
  Blanks around a name are not part of it, as in SQL (the CSV header
  `id, name` gives ID and NAME); a quoted name keeps the blanks inside its
  quotes. The
  load uses `Catalog.FoldName`, the one fold of the driver. The load refuses
  these names before any statement, with `ArgumentException`: an empty quoted
  name, a plain name with a double quote, a quoted name that is not complete,
  and a plain name with a `.` (`sales.orders`): give `schema: "sales"` or
  write `"\"sales.orders\""`. Two column names that fold to one name are
  refused before any file or statement.
- **Rows.** `LoadRows` takes `object?[]` rows (in the order of `columns`, or
  of the columns of an existing table) or mapping rows
  (`IReadOnlyDictionary<string, object?>`; every row must have the same
  keys). Values: integers, `decimal`, `float`, `double`, `bool`, `DateTime`,
  `DateTimeOffset` with offset zero, `DateOnly`, `TimeOnly`, `TimeSpan` (a
  time of day), `string`, `char`, `Guid` and `byte[]`. Another type, a NUL
  character, a time with a part smaller than a microsecond, an infinite value
  for a REAL column and a character that a VARCHAR column (LATIN9) cannot
  hold throw a `SmartWireException` that names the row and the column. The
  load never changes or drops a value in silence.
- **CSV.** The file is UTF-8 (a BOM is removed). An unquoted empty field is
  NULL; a quoted empty field (`""`) is the empty string. Empty lines are
  skipped. For a new table the load reads every row before it picks the
  types. An error and a bad row name the CSV line.
- **New table.** `create: SmartWireLoadCreate.IfMissing` (the default)
  creates a missing table, `Never` throws (SQLSTATE 42P01). A column with a
  type in `columns` uses it; a column without one takes the type from the
  values (`BIGINT`, `NUMERIC(p,s)`, `DOUBLE PRECISION`, `BOOLEAN`, `DATE`,
  `TIMESTAMP`, `TIME`, `NVARCHAR(n)`, `VARBINARY(n)`). An empty load with a
  column that has no type throws. For an existing table its types decide.
- **Bad rows.** `maxErrors: 0` (the default): one bad row fails the load and
  nothing is inserted. `maxErrors: n`: up to n bad rows are left out, and
  `Rejected` and `BadRows` count and name them. When the server refuses more
  rows than `maxErrors` allows, the error has SQLSTATE 22000 and
  `SmartWireException.BadRows`. Any other server error (a cancel: 57014)
  keeps its own SQLSTATE, with the logged bad rows attached. Every load
  error also gives `RowsSent`. When the cancellation token of an Async load
  fires, the Task is Canceled with a `SmartWireLoadCanceledException` (an
  `OperationCanceledException`); it carries `BadRows` and `RowsSent` too.
  A log file that the driver cannot read is a WARNING and never replaces
  the error or the result. The WARNING about rejected rows names the row,
  the column, the type and the error class only, and so does the message
  of every load exception (a character that cannot load is named by its
  code point); the server reason, which can quote the value, is in
  `BadRows` and in `DebugLog`.
- **Transactions.** With no open transaction the load runs CREATE TABLE and
  the INSERT in one transaction of its own: a failure leaves neither the
  table nor rows. In your transaction (`BeginTransaction()`) the load never
  commits; after a failed load call `Rollback()`.
- **Rules file.** A key or a value of `bulk-load.json` that the driver does
  not implement (a new `csv_rules` key, an unknown encoding or float form)
  is an error at load time, never a silent default.
- **Files.** The temporary directory (mode 0700 on Unix; the user's
  temporary directory on Windows) and the file (mode 0600) are inside
  `LocalDataDir` when it is set. During the load the driver sends only that
  file, and the server may write its log files only into that directory. A
  request for another file, an unload and a log file in another place are
  refused, and the load fails. The directory is deleted after the server
  answer is read to its end, also after a cancel; a failed delete is a
  WARNING. A log file that the driver cannot write is a WARNING, not an
  error. The path in the SQL is a plain platform path (no `\\?\` prefix on
  Windows). On Windows and macOS the #122 rule (no write below a
  subdirectory of `LocalDataDir`) has one exception: the log of the load
  may go into the load's own directory. A directory that becomes a link
  during that write is refused. `SmartWireConnection.DebugLog` gets the
  INSERT text of each load (names and the file path, no row value).
- **Count.** `Inserted` comes from the command tag of the INSERT, never from
  the number of rows sent. A tag that gives fewer rows than were sent, with
  no bad row allowed, is an error.

### Release notes: behaviour changes in batch B2

- A `--` comment now ends at the first CR or LF in every SQL scanner of the
  driver, as on NPS. Before, the scanners waited for LF: code after a bare
  CR looked like a comment, so a `;` passed the DDL check and an `@name`
  after a CR inside a server literal was bound. Such a text now throws as an
  unterminated literal before it is sent.
- When the bad rows of an external-table load reach MAXERRORS, the driver
  now reads the server answer to its end, throws the server error and keeps
  the connection. Before, it closed the connection in the middle of the
  answer (on NPS 7.2 that can restart the appliance).
- A cancel (`Cancel()`, the command timeout or a cancellation token) that
  comes just before the reader starts to wait on the server now goes out
  within milliseconds. Before, the driver held such a cancel until its 30 s
  cap, so the statement ran on for up to 30 s after the cancel.
- The driver's own COMMIT and ROLLBACK (`Commit()`, `Rollback()`, `Dispose`
  and the rollback of a load) are never refused after a cancel or a
  timeout. A `Commit()` of a transaction that a cancel aborted sends
  ROLLBACK and throws SQLSTATE 40000.
- `SET "DATESTYLE"` and `SET "datestyle"` are now refused like
  `SET DATESTYLE`: NPS accepts the quoted name, and the driver then reads
  dates wrongly.
- `FoldName` (and so every catalog function) drops the blanks around a
  name: `" id "` finds ID.
- With `LocalDataDir` set, a server path with the Windows `\\?\` prefix is
  checked only in its normal form (prefix removed, `..` resolved). Before,
  a `..` in such a path could pass the check when `LocalDataDir` had the
  prefix too.

## Client type and REMOTESOURCE (#107)

Since 0.2.7 the driver announces client type 2 (ODBC), as every other
SmartWire driver does. With client type 3 (JDBC/.NET), NPS 7.2 and 11.2 run
Kerberos as GSS (code 7) and end it without an AP-REP, so the server never
proves its identity and `Kerberos=true` cannot pass. With ODBC, NPS runs
the KRB5 sendauth exchange (code 2), and the driver verifies the server's
AP-REP. `Kerberos=true` passes on both generations, from Linux (GSSAPI) and
from Windows (SSPI). Before 0.2.7 the .NET driver refused code 2.

An ODBC session refuses `REMOTESOURCE 'jdbc'`. The driver therefore rewrites
the external-table option value `jdbc` or `dotnet` to `odbc` before it sends
the SQL. It changes only that option value; text in string literals, quoted
identifiers and comments stays as written. Set `RemoteSourceRewrite=false`
to send the SQL unchanged. The appliance shows the session as ODBC.

## Install

```bash
dotnet add package SmartAssociates.SmartWire
```

The package version on nuget.org can differ from the assembly version of
`SmartAssociates.SmartWire.dll`: the assembly version changes only with a
release of the SmartWire installers.

The source is in the folder `smartwire-drivers/smartwire-dotnet` of the
repository <https://github.com/smart-associates/smartwire>. A checkout of
the repository works as a project reference to
`src/SmartAssociates.SmartWire`.

## API reference

All public types are in the namespace `SmartAssociates.SmartWire` and derive from the ADO.NET base classes in `System.Data.Common`. Members that this table does not list behave as the base class defines.

| Class | Base class |
|---|---|
| `SmartWireConnection` | `DbConnection` |
| `SmartWireCommand` | `DbCommand` |
| `SmartWireDataReader` | `DbDataReader` |
| `SmartWireParameter` | `DbParameter` |
| `SmartWireParameterCollection` | `DbParameterCollection` |
| `SmartWireTransaction` | `DbTransaction` |
| `SmartWireException` | `DbException` |
| `SmartWireNoticeEventArgs` | `EventArgs` |
| `SmartWirePoolStats`, `TableKeys` | `record` (result types) |

### Connection string keys

The format is `Key=Value;Key=Value`. Keys are not case-sensitive. `Open()` refuses an unknown key, a repeated key and a bad value before it connects. For quoting and the other rules, see [Quick start](#quick-start).

| Key | Type | Default | Meaning |
|---|---|---|---|
| `Host` | string | required | Host name or address of the appliance. |
| `Port` | integer, 1..65535 | `5480` | Port. |
| `Database` | string | required | Database to open. |
| `Username` (alias `User`) | string | required | User name. Both spellings count as one key. |
| `Password` | string | none | Password. `null` when absent; the driver refuses it if the server asks for one. |
| `SecurityLevel` | integer, 0..3 | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` require TLS. |
| `SslVerify` | `none`, `ca`, `full` | none | TLS server check. See [TLS, forward secrecy and cancel](#tls-forward-secrecy-and-cancel-180-134-188). |
| `SslRootCert` | file path | none | PEM file with the appliance certificate or its CA. |
| `RequireForwardSecrecy` | boolean | `false` | `true` refuses a session without forward secrecy, also a cleartext session. |
| `Kerberos` | boolean | `false` | `true` requires a completed Kerberos mutual authentication. |
| `KerberosUsername` | string | none | Explicit Kerberos principal for unattended use. |
| `KerberosPassword` | string | none | Password of that principal. |
| `KerberosDomain` | string | none | Realm, when the user name does not imply it. |
| `RemoteSourceRewrite` | boolean | `true` | `true` rewrites `REMOTESOURCE 'jdbc'` or `'dotnet'` to `'odbc'`. See [Client type and REMOTESOURCE](#client-type-and-remotesource-107). |
| `LocalDataDir` | directory | none | Confines the local file I/O of external tables to this directory. |
| `UnloadOverwrite` | boolean | `false` | `true` lets an unload replace an existing client file. |
| `UnloadTimestamp` | boolean | `false` | `true` writes an unload whose file exists to `NAME.YYYYMMDD-HHMMSS`. |
| `TcpKeepalive` | boolean | `true` | TCP keepalive on the session socket. |
| `TcpKeepaliveIdle` | integer, 1..32767 | `60` | Seconds of silence before the first probe. |
| `TcpKeepaliveInterval` | integer, 1..32767 | `15` | Seconds between probes. |
| `TcpKeepaliveCount` | integer, 1..127 | `4` | Probes with no answer before the OS drops the connection. |
| `DrainTimeout` | integer seconds, 1..2000000 | `60` | Time without a server message before an early reader end closes the connection. See [Streaming results](#streaming-results-816). |
| `char_varchar_encoding` | `latin9`, `latin1`, `utf8` | `latin9` | The encoding of CHAR, VARCHAR and VARFIXEDCHAR bytes. See [Text encoding of CHAR and VARCHAR](#text-encoding-of-char-and-varchar-949). |
| `json_encoding` | `auto`, `utf8`, `latin9` | `auto` | The decoder of JSON, JSONB and JSONPATH bytes. See [JSON, JSONB and JSONPATH](#json-jsonb-and-jsonpath-1063). |
| `Pooling` | boolean | `false` | `true` turns on the connection pool. See [ADO.NET provider parts](#adonet-provider-parts-982). |
| `MaxPoolSize` | integer, 1..10000 | `100` | The most open sessions of one pool. |
| `ConnectionIdleLifetime` | integer seconds, 1..86400 | `300` | An idle pooled session older than this is closed. |
| `PoolTimeout` | integer seconds, 0..3600 | `15` | How long `Open` waits for a free pooled session. |
| `Session.<name>` | per setting | per setting | A session setting of the catalog `session-settings.json`, for example `Session.time_zone=Europe/Warsaw`. |

Boolean keys accept `true`, `false`, `1`, `0`, `yes`, `no`, `on` and `off` for `UnloadOverwrite`, `UnloadTimestamp`, `TcpKeepalive` and `Pooling`. `Kerberos`, `RemoteSourceRewrite` and `RequireForwardSecrecy` accept `true` and `false` only. The active `Session.<name>` settings are `time_zone`, `client_application_name`, `client_workstation_name`, `client_user_id`, `client_accounting_string`, `priority`, `query_timeout`, `inlist_threshold`, `show_deleted_records`, `serializable`, `max_query_restarts`, `enable_hashjoin`, `enable_mergejoin`, `enable_nestloop`, `enable_seqscan`, `enable_jit_stats`, `enable_jit_join`, `enable_factrel_planner` and `factrel_size_threshold`. The contract is in `docs/session-settings.md`. A value cannot contain `;`.

```csharp
var cs = "Host=nps-host;Database=DEVELOPMENT;Username=admin;Password=secret;"
       + "SecurityLevel=3;SslVerify=full;SslRootCert=/etc/ssl/nps-ca.pem;Session.query_timeout=300";
using var conn = new SmartWireConnection(cs);
conn.Open();
```

### SmartWireConnection

| Member | Type or signature | Purpose |
|---|---|---|
| `SmartWireConnection()`, `SmartWireConnection(string connectionString)` | constructors | Make a closed connection. |
| `ConnectionString` | `string` | The connection string. `null` reads as `""`. |
| `Database`, `DataSource` | `string` | The database and the host of the session. |
| `ServerVersion` | `string` | The `version()` text of the server, read at `Open()`. |
| `State` | `ConnectionState` | `Closed` or `Open`. It reads `Closed` when the server ended the session. |
| `Open()` | `void` | Connects. Throws `SmartWireException` for a bad key or value or a failed login. |
| `Close()` | `void` | Closes the connection. It drains a running statement first. It throws when a `DrainTimeout` ended an open reader. `Dispose` writes that error to stderr and never throws. |
| `CreateCommand()` | `SmartWireCommand` | A typed command on this connection. |
| `Catalog` | `SmartWireCatalog` | The catalog API and the DDL reconstruction. See [Catalog API and DDL reconstruction](#catalog-api-and-ddl-reconstruction-1015). |
| `GetSchema()`, `GetSchema(string)`, `GetSchema(string, string?[])` | `DataTable` | The ADO.NET schema collections. A failed read throws. |
| `BeginTransaction()`, `BeginTransaction(IsolationLevel)` | `SmartWireTransaction` via `DbTransaction` | Sends `BEGIN`. Every level but `Chaos` is accepted, and the transaction reports `Serializable`. A second transaction on the connection throws `InvalidOperationException`. |
| `ChangeDatabase(string)` | `void` | Throws `NotSupportedException`. Open a new connection. |
| `InTransaction` | `bool` | `true` while a transaction is open. |
| `Notices` | `IReadOnlyList<string>` | Notices of the last statement, at most 100. |
| `InfoMessage` | `event EventHandler<SmartWireNoticeEventArgs>` | Raised after each statement that has notices. |
| `LastKerberosAuthCode` | `int?` | The Kerberos auth code (`2` or `7`) of the connection, or `null` for a password login. |
| `DrainTimeoutSeconds` | `int` | The `DrainTimeout` of the connection. |
| `SessionQueryTimeout` | `int` | The `query_timeout` of the session in seconds. `0` is no limit. |
| `DebugLog` | `static Action<string>?` | Optional sink. The driver writes one line for each applied session setting. |

`OpenAsync`, `CloseAsync` and `DisposeAsync` use real async socket I/O (#1016). See [Async methods](#async-methods-1016).

### Async methods (#1016)

Each async method runs the same code as its sync method, with real async
socket I/O. No thread waits for the server, and the async producer of a
data reader is an async call, not a thread.

- `OpenAsync`: the pool wait, the TCP dial, the TLS handshake, the login
  and the session statements. Its token ends the pool wait and the login.
  No statement runs during the login, so the driver closes the socket
  then, and the Task ends as Canceled. The session statements after the
  login run to their end. The Kerberos exchange stays sync.
- `CloseAsync` and `DisposeAsync` of the connection: a statement that runs
  on another call gets the cancel request and drains first (#188); the
  ROLLBACK of a pooled session uses async I/O too.
- `ExecuteNonQueryAsync`, `ExecuteScalarAsync`, `ExecuteReaderAsync`,
  `ReadAsync`, `NextResultAsync`, the reader's `CloseAsync` and
  `DisposeAsync`, `BeginTransactionAsync`, the transaction's `CommitAsync`,
  `RollbackAsync` and `DisposeAsync`, and the batch methods.
- A cancelled token sends the NPS cancel request for the statement of
  that call only. The call reads the answer on to its end, as the sync
  path does (#188), and the Task ends as Canceled. The driver never
  closes the socket under a running statement. If the server does not
  end the statement within 10 s, the driver closes the connection.
- A token that fires when the complete answer is already received sends
  no cancel, and the call gives its result. The same applies to
  `Cancel()` and to the query timeout: a cancel request after the answer
  can reach the idle session and abort its open transaction (see
  "No cancel after the complete answer" above).
- The token callback does not send the cancel request on the thread that
  cancels the token: the send dials a socket and can take up to 5 s, so
  it runs on a pool thread. The error text of a token cancel says "the
  cancellation token fired"; the text of `Cancel()` says "Cancel() was
  called".
- An `InfoMessage` handler runs while the statement holds the connection.
  A statement that a task or thread from the handler runs on the same
  connection fails with "connection busy".
- `GetFieldValueAsync` and `IsDBNullAsync` complete at once: the row is in
  memory when `ReadAsync` returns.
- The external-table data channel (a load or unload with
  `REMOTESOURCE`) moves data between the socket and the local file with
  sync I/O, also in an async call.
- An async call runs on the caller's thread until its first wait for the
  server.

### SmartWireCommand

| Member | Type or signature | Purpose |
|---|---|---|
| `SmartWireCommand()`, `SmartWireCommand(SmartWireConnection)`, `SmartWireCommand(string, SmartWireConnection)` | constructors | Make a command. |
| `CommandText` | `string` | The SQL text. It can hold several statements. |
| `CommandTimeout` | `int` | Seconds before the driver cancels the statement. The default is the `Session.query_timeout` of the connection (`0`, no limit), not 30 s. A value below `0` or above `int.MaxValue / 1000` throws `ArgumentOutOfRangeException`. |
| `CommandType` | `CommandType` | Default `Text`. |
| `Connection`, `Transaction`, `Parameters` | base properties | The connection, the transaction and the `SmartWireParameterCollection` of the command. |
| `Notices` | `IReadOnlyList<string>` | Notices of the last execution, at most 100. |
| `ExecuteNonQuery()` | `int` | The total of the INSERT, UPDATE and DELETE counts of all statements. `-1` when no statement has a count (only SELECT, DDL, BEGIN, COMMIT or ROLLBACK), as the other ADO.NET providers do. `0` means that a statement with a count changed no row. |
| `ExecuteScalar()` | `object?` | The first column of the first row. `DBNull.Value` for SQL NULL, `null` when no row. |
| `ExecuteReader()`, `ExecuteReader(CommandBehavior)` | `SmartWireDataReader` via `DbDataReader` | Returns at the first result set and streams the rest. `CommandBehavior.CloseConnection` closes the connection when the reader closes. |
| `ExecuteNonQueryAsync(CancellationToken)`, `ExecuteScalarAsync(CancellationToken)`, `ExecuteReaderAsync(...)` | `Task` | Real async socket I/O (#1016): no thread waits for the server. The token sends the server cancel; the call reads the answer to its end, so the connection stays usable. See [Async methods](#async-methods-1016). |
| `Cancel()` | `void` | Sends the server cancel for the running statement. The next read throws with SQLSTATE `57014`. |
| `Prepare()` | `void` | Does nothing. The driver binds values on the client. |

```csharp
using var cmd = conn.CreateCommand();
cmd.CommandText = "UPDATE customers SET active = @a WHERE id = @id";
cmd.Parameters.Add(new SmartWireParameter("@a", false));
cmd.Parameters.Add(new SmartWireParameter("@id", 42));
int rows = await cmd.ExecuteNonQueryAsync();
```

### SmartWireParameter and SmartWireParameterCollection

The driver replaces each `@name` in the SQL text with a literal. It skips string literals, quoted identifiers and comments. The type table is in [Parameter values](#parameter-values-439).

| Member | Purpose |
|---|---|
| `new SmartWireParameter()`, `new SmartWireParameter(string name, object? value)` | Make a parameter. |
| `ParameterName` (default `""`), `Value`, `DbType`, `Direction` (default `Input`), `IsNullable` (default `true`), `Size`, `SourceColumn`, `SourceColumnNullMapping` | The `DbParameter` properties. |
| `Parameters.Add(SmartWireParameter)` | Adds the parameter and returns it. |
| `Parameters.AddWithValue(string name, object? value)` | Adds a new parameter and returns it. |
| `Parameters.Count`, `Clear()`, `Contains`, `IndexOf`, `Remove`, `RemoveAt` | The collection methods. Name lookup ignores case, and the leading `@` is optional. |

### SmartWireDataReader

The reader streams. See [Streaming results](#streaming-results-816) for the buffer, close and cancel rules, and [Reader value types](#reader-value-types-438) for the types.

| Member | Purpose |
|---|---|
| `Read()`, `ReadAsync(CancellationToken)` | Move to the next row. `ReadAsync` waits for the row without a thread. |
| `NextResult()`, `NextResultAsync(CancellationToken)` | Move to the next result set of a multi-statement text. It drops the rest of the current set. `NextResultAsync` waits without a thread. |
| `Close()`, `CloseAsync()`, `DisposeAsync()` | Read the rest of the answer and drop it (no cancel). The async forms wait without a thread. |
| `FieldCount`, `HasRows`, `IsClosed`, `Depth`, `RecordsAffected` | State. `RecordsAffected` is complete after the last row or `Close()`. |
| `Notices` | Notices of the statement. Complete after the last row or `Close()`. |
| `GetName(int)`, `GetOrdinal(string)`, `GetDataTypeName(int)`, `GetFieldType(int)`, `GetSchemaTable()` | Column metadata. |
| `IsDBNull(int)` | `true` for SQL NULL. |
| `GetValue(int)`, `GetValues(object[])`, `GetFieldValue<T>(int)`, `this[int]`, `this[string]` | Typed values. `GetFieldValue<T>` with a `Nullable<T>` gives `null` for SQL NULL. |
| `GetString`, `GetBoolean`, `GetByte`, `GetInt16`, `GetInt32`, `GetInt64`, `GetFloat`, `GetDouble`, `GetDecimal`, `GetDateTime`, `GetGuid`, `GetChar`, `GetTimeSpan` (all take `int ordinal`) | Typed getters. A getter of a NULL column throws `SmartWireException`: test `IsDBNull` first. `GetTimeSpan` is specific to this driver. |
| `GetBytes(int, long, byte[]?, int, int)` | Reads a VARBINARY or ST_GEOMETRY column. Another type throws `InvalidCastException`. |
| `GetChars(...)` | Throws `NotSupportedException`. Use `GetString`. |
| `GetEnumerator()` | A `DbEnumerator` over the rows. |
| `Close()` | Ends the reader. An early close reads the rest of the answer and drops it, with no cancel. |

```csharp
using var rdr = cmd.ExecuteReader();
do {
    while (await rdr.ReadAsync())
        Console.WriteLine(rdr.IsDBNull(1) ? "(null)" : rdr.GetString(1));
} while (rdr.NextResult());
```

### SmartWireTransaction

| Member | Purpose |
|---|---|
| `Commit()` | Commits. After a failed statement it sends `ROLLBACK` and throws `SmartWireException` with SQLSTATE `40000`. When the link broke during COMMIT it throws with `08007` (outcome unknown). A second call throws `InvalidOperationException`. |
| `Rollback()` | Rolls back. |
| `IsolationLevel` | Always `Serializable`. |
| `Dispose()` | Rolls back when the transaction has no `Commit()`. |

See [Transactions, notices and multi-statement text](#transactions-notices-and-multi-statement-text-155).

```csharp
using var tx = conn.BeginTransaction();
cmd.Transaction = tx;
cmd.ExecuteNonQuery();
tx.Commit();
```

### SmartWireException and SmartWireNoticeEventArgs

`SmartWireException(string message)`, `(string message, Exception inner)`, `(string message, string? sqlState)` and `(string message, string? sqlState, Exception inner)` make the exception. `SqlState` (`string?`, the `DbException.SqlState` override) is the code of a matching row of `error-rules.json`, or one of the driver codes: `25P02` (transaction aborted), `40000` (rolled back, not committed), `08007` (commit outcome unknown), `57014` (cancelled or timed out), and `null` when no rule matches. See [SQLSTATE of a server error](#sqlstate-of-a-server-error-817).

`SmartWireNoticeEventArgs` has `Notices` (`IReadOnlyList<string>`) and `Message` (`string`, the notices joined by newline).

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme (Python, Go,
Java/JDBC, Rust, .NET, and more).

*IBM®, Netezza® and PureData® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
