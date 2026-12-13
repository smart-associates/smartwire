# smartwire - Node.js driver for IBM® Netezza®

`smartwire` is a pure JavaScript driver for Netezza Performance Server (NPS).
It implements the NPS wire protocol directly over `node:net` and `node:tls`.
It has no native module, no ODBC layer and no runtime dependency. Kerberos
login needs the optional package `kerberos`. It is
written in TypeScript and ships its type definitions.

It needs Node.js 18 or later. It is tested live on NPS 7.2 and NPS 11.2.

## Install

```bash
npm install smartwire
```

The source is in the folder `smartwire-drivers/smartwire-node` of the
repository <https://github.com/smart-associates/smartwire>. To build the
package from a checkout of the repository:

```bash
cd smartwire-drivers/smartwire-node
npm ci
npm run build          # writes dist/
npm pack               # writes smartwire-<version>.tgz
npm install /path/to/smartwire-<version>.tgz   # in your project
```

## Quick start

```js
const { connect } = require("smartwire");

const conn = await connect({ host: "nps.example.com", database: "SALES", user: "etl", password: process.env.NZ_PASSWORD });

// One statement. '?' parameters become safe literals (NPS has no bind step).
const { rows } = await conn.query("SELECT id, name FROM customers WHERE name = ?", ["O'Brien"]);

// DDL and DML: the affected-row count.
const n = await conn.execute("UPDATE customers SET active = false WHERE id = ?", [42]);

// A transaction: commit when the function returns, roll back when it throws.
await conn.transaction(async (tx) => {
  await tx.execute("DELETE FROM customers WHERE active = false");
});

// A large result as an async iterator, with backpressure.
for await (const row of conn.stream("SELECT * FROM big_table", [], { fetchSize: 1000 })) {
  if (done(row)) break;   // the driver reads the rest of the answer and drops it (no cancel)
}

await conn.close();
```

## API

### `connect(options): Promise<Connection>`

| Option | Default | Meaning |
|---|---|---|
| `host`, `database`, `user`, `password` | | The target and the login. |
| `kerberos` | `false` | Log in with the Kerberos ticket (see "Kerberos login"). |
| `localDataDir`, `unloadOverwrite`, `unloadTimestamp` | | The files of external tables (see "External tables"). |
| `port` | `5480` | |
| `securityLevel` | `0` | 0 prefer cleartext, 1 only cleartext, 2 prefer TLS, 3 only TLS. |
| `sslVerify` | `"full"` | `"full"`: chain and host name. `"ca"`: chain only. `"none"`: no check (warns once). |
| `sslRootCert` | | PEM text, a Buffer or a PEM file path: the appliance certificate or its CA. It implies `"ca"`. |
| `requireForwardSecrecy` | `false` | Refuse a TLS session without forward secrecy, before any login byte. |
| `charVarcharEncoding` | `"latin9"` | The decode of CHAR and VARCHAR bytes: `latin9`, `latin1` or `utf8`. |
| `jsonEncoding` | `"auto"` | The decode of JSON, JSONB and JSONPATH bytes: `auto`, `utf8` or `latin9` (see "Values"). |
| `session` | | Session settings by name (see below). |
| `rowMode` | `"object"` | `"object"` (keyed by column name) or `"array"`. |
| `connectTimeout` | `30000` | Milliseconds for the whole connect: the TCP connect, the login and the session statements. A session statement that is still running at the deadline is cancelled and drained, then the connect fails (08001). |
| `drainTimeout` | `60000` | See "Cancel and close". |
| `tcpKeepAlive` | `true` | TCP keepalive, first probe after 60 s. |
| `onConnect` | | A function that gets the new connection after the login (see below). |
| `logger` | `process.emitWarning` | An object with `warn(message)`, an optional `info(message)` and an optional `debug(message)`. |

Every option is checked before any network I/O. A wrong value throws; it
never weakens a check.

TLS: the certificate check is on by default, and TLS 1.2 is the minimum. A
stock appliance certificate is self-signed and has no host name that a check
can match. Pin it with `sslRootCert` (copy `<data-dir>/security/server-cert.pem`
from the appliance). `sslRootCert` and an explicit `sslVerify` of `"ca"` or
`"full"` demand TLS: at `securityLevel` 0 the driver asks for TLS, and a
cleartext answer from the server fails the connect. Pinning a certificate
that is not self-signed needs Node.js 22.9 or later.

### `Connection`

| Member | Meaning |
|---|---|
| `query(sql, params?, options?)` | Run ONE statement. Returns `{ columns, rows, rowCount, command, notices }`. |
| `queryAll(sql, params?, options?)` | Run SQL text with several statements. One result per statement. |
| `execute(sql, params?, options?)` | The total affected-row count of the INSERT, UPDATE and DELETE statements. |
| `stream(sql, params?, options?)` | The rows of ONE SELECT as an async iterator (`fetchSize`, default 1000). |
| `executeBatch(sql, parameterSets, options?)` | Run ONE statement for each parameter set, in one transaction (see "Batches"). |
| `begin()`, `commit()`, `rollback()` | Transactions. |
| `transaction(fn)` | Run `fn(conn)` in one transaction (see "Transactions"). |
| `cancel()` | Cancel the running statement. |
| `close()` | Close the connection. |
| `inTransaction`, `transactionFailed`, `isClosed`, `notices` | State. |
| `sessionDirty`, `markSessionDirty()` | See "Pool". |

Query options: `rowMode`, `timeout` (milliseconds; 0 is no limit) and `signal`
(an `AbortSignal`).

`Result.command` is the command tag of the statement, for example
`INSERT 0 5` or `CREATE TABLE`. `Result.rowCount` is the count in that tag.

`onConnect` is an option of `connect()` and of `Pool`: a function that gets
the new connection after the login and before `connect()` returns, for
example to set the session up. If it throws, the driver closes the
connection and the error goes to the caller. It must not leave a
transaction open: the driver refuses that (sqlstate `25001`) and closes the
connection. A value that is no function fails before any network I/O.

```js
const conn = await connect({ host, database, user, password,
  onConnect: async (c) => { await c.query("SELECT CURRENT_SCHEMA"); /* set the session up here */ } });
```

### Transactions

`conn.transaction(fn)` begins a transaction, calls `fn(conn)`, commits when
`fn` returns and rolls back when `fn` throws. The error of `fn` reaches the
caller. A failed ROLLBACK is a warning. Rules:

- The block must start with no open transaction. NPS has no savepoints:
  a nested `transaction()`, or a call while a transaction is open, throws
  sqlstate `25001` and sends nothing.
- Inside the block, `begin()`, `commit()`, `rollback()` and COMMIT or
  ROLLBACK as SQL text throw (sqlstate `25001`). Only the end of the block
  ends the transaction.
- If a statement of the block failed and `fn` caught the error, the end of
  the block rolls back and throws `TransactionRolledBackError` (sqlstate
  `40000`). Nothing reads as committed.
- On a pooled connection, `fn` gets the connection of the caller (the
  lease), never the raw connection.

One connection runs one statement at a time. A second call while one runs
fails with "connection busy". Use a `Pool` for concurrency.

### `Pool`

```js
const { Pool } = require("smartwire");
const pool = new Pool({ host, database, user, password, max: 10 });
const { rows } = await pool.query("SELECT 1");
await pool.use(async (conn) => { /* several statements on one connection */ });
await pool.end();
```

`max` (default 10), `idleTimeout` (default 30000 ms) and `acquireTimeout`
(default 30000 ms). `pool.executeBatch()` runs a batch on one connection.

`pool.stats()` gives one object: `size` (connections open or opening),
`idle`, `inUse`, `max`, `waits` (`acquire()` calls that had to wait),
`timeouts` (`acquire()` calls that gave up after `acquireTimeout`),
`discarded` (connections closed when they came back) and `ended`.

The pool never gives the session state of one user to the next user:

- A connection that comes back with an open transaction gets a ROLLBACK
  first. If the ROLLBACK fails, the pool closes the connection.
- The pool closes a connection whose session a statement changed, and the
  next user gets a new session. Only statements that the driver knows to
  leave the session as it was keep the connection: SELECT without INTO,
  INSERT, UPDATE, DELETE, TRUNCATE, MERGE, the transaction statements,
  EXPLAIN, SHOW, and CREATE, ALTER, DROP, COMMENT, GRANT, REVOKE and
  GENERATE STATISTICS on permanent objects. Each other statement marks the
  session: SET, CREATE TEMP TABLE, SELECT ... INTO TEMP, ALTER SESSION, a
  procedure call, and text that the driver cannot split. `conn.sessionDirty`
  shows the mark. Call `conn.markSessionDirty()` when you change the session
  in a way that the driver cannot see.
- The object that `acquire()` and `use()` give is a lease. After
  `release()`, or after the `use()` callback ends, each call on it fails
  with "this connection was released to its pool". A stream that started
  on the lease cannot read on after the release.

### Batches

```js
const r = await conn.executeBatch("INSERT INTO t (id, name) VALUES (?, ?)", [[1, "a"], [2, "b"]]);
// r.rowCount: all rows; r.rowCounts: one count per set; r.bulk: sets that went through an external table
```

`executeBatch` runs the statement one time for each parameter set. All sets
succeed or none stays: the driver opens a transaction and commits it at the
end, and after a failure it rolls back. Inside a transaction of the caller,
it does not commit and does not roll back; after a failure the transaction
of the caller is in the aborted state.

An `INSERT INTO table [(columns)] VALUES (?, ...)` with only `?` values and
`bulkRows` or more sets (default 20) loads through ONE transient external
table: the driver writes the sets to a file with mode 0600 in a new
directory with mode 0700, inside `localDataDir` when it is set, and deletes
both at the end. A statement with another form uses statements. So does a
set with a value that a text file cannot carry exactly as a literal does:
text that is not ASCII, a `Buffer`, a NUMERIC with more digits after the
point than the scale of the column. That set and the sets after it run as
statements, in the same transaction. The stored values are the same on both
paths.

The error of a failed batch names the set: `error.batchIndex` (the first
failed set, from 0), `error.batchIndexes` (all sets that the external table
refused) and `error.batchRowCount`. Options: `timeout` and `signal` for the
whole batch, and `bulkRows` (0 turns the external-table path off).

### Bulk load: `loadRows` and `loadCsv`

```js
const { loadRows, loadCsv } = require("smartwire");

// Rows from memory. The table ORDERS does not exist: the load creates it.
const r = await loadRows(conn, "orders", [[1, "Anna", 12.5], [2, "Ben", null]], { columns: ["id", "name", "amount"] });
// r.inserted: 2, r.rejected: 0, r.created: true, r.table: '"ADMIN"."ORDERS"'

// A CSV file with a header line, into the same table.
const c = await loadCsv(conn, "orders", "/data/orders.csv", { maxErrors: 10 });
// c.badRows: the rows that the server refused, each with its CSV line
```

Both functions load through ONE external-table statement
`INSERT INTO t (...) SELECT * FROM EXTERNAL '<file>' (...) USING (...)`.
The driver writes the rows to a file with mode 0600 in a new directory with
mode 0700 (inside `localDataDir` when it is set) and removes both at the end.
The rules come from the file `bulk-load.json` of the package: the USING
options, the type of a new column, the reading of a CSV value and the
escapes of a value.

- Names follow the catalog rule: a plain name folds to the
  identifier_case of the server (`orders` loads ORDERS), and a name in
  double quotes keeps its case (`'"Orders"'`). The load refuses `""`, a
  plain name with a double quote inside, a quote with no end and a plain
  name with a `.` (`sales.orders`): use the option `schema`, or write the
  name in double quotes. Two names that are one column are an error. SQL
  ignores the blanks around a name, and so do the load and the catalog:
  the CSV header `id, name` gives the columns ID and NAME. A quoted name
  keeps the blanks inside its quotes.
- `inserted` comes from the command tag of the INSERT. `maxErrors` (default
  0) is the number of bad rows that the load may leave out: with 0, one bad
  row fails the load and no row is inserted. A row is never dropped in
  silence: a refused row is in `result.badRows` or in `error.badRows`.
- With no open transaction, the load runs CREATE TABLE and the INSERT in
  one transaction of its own. In your open transaction, the load never
  commits. When the load fails after its INSERT, the driver marks your
  transaction failed: `commit()` then rolls back and throws, so the rows
  of a failed load are never committed. Call `rollback()`. A table that the
  load created does not stay after a failed load.
- A new table takes its types from `columns` pairs (`["amount",
  "NUMERIC(12,2)"]`) or from every value of the rows or the file: integer
  BIGINT (NUMERIC beyond it), other numbers DOUBLE PRECISION, booleans
  BOOLEAN, text NVARCHAR, a `Buffer` VARBINARY. An existing table keeps its
  types. A `Date` is refused, as in a parameter: give the timestamp as text
  and the column type in `columns`. A plain object or an array loads as
  JSON text.
- VARCHAR and CHAR get LATIN9 bytes, NVARCHAR, NCHAR and the JSON types get
  UTF-8. A character that the column cannot hold is an error that names the
  row and the column; the driver never replaces a character.
- loadCsv reads UTF-8 (a BOM is removed). An unquoted empty field is NULL,
  a quoted empty field (`""`) is the empty string, and an empty line is
  skipped. Options: `header` (default true), `delimiter` (default `,`),
  `quote` (default `"`, null for none).
- During the load statement the server may read only the file of the load
  and may write its log files only into the directory of the load. A
  request for another file and an unload are refused, and the load fails.
- Options of both functions: `columns`, `schema` (default: the current
  schema), `create` (`"if_missing"` or `"never"`), `maxErrors`, `timeout`
  and `signal`. The timeout and the signal also stop the catalog reads of
  the load. Errors: `LoadError` (a wrong call or value; nothing is
  loaded), `BadRowsError` (more bad rows than `maxErrors`), `LoadRulesError`
  (the rules file), `CatalogNotFoundError` (a missing table with
  `create: "never"`). Another server error keeps its own text and
  `sqlstate` (57014 after a cancel), with the bad rows in `error.badRows`.
- The logger gets the counts of each load (rows sent, inserted, rejected)
  through `info` (or `debug` when the logger has no `info`). A warning and
  an error text name a bad row by its row number, its column and the class
  of the reason, never by a value. The full reason of the server, which can
  quote the field, is in `badRows` and in a `debug` line.
- An unknown value in `bulk-load.json` (an encoding, a CSV rule, a float
  form or a text kind) is a `LoadRulesError`; the driver never falls back to
  a default.

### `Catalog`

```js
const { Catalog } = require("smartwire");
const cat = new Catalog(conn);
await cat.tables({ schemaPattern: "ADMIN", tablePattern: "SALES%" });
await cat.columns({ schema: "ADMIN", relation: "SALES" });
const statements = await cat.ddl("table", { schema: "ADMIN", relation: "SALES" });
```

`databases`, `schemas`, `tables`, `views`, `columns`, `procedures`,
`synonyms`, `sequences`, `distributionColumns`, `organizeColumns` and `keys`
read the catalog of NPS 7.2 and NPS 11.2. Each row is an object with
lower-case keys. `keys` of a table that does not exist throws
`CatalogNotFoundError` (a `CatalogError`). `ddl(kind, params)` gives the statements that make a
`table`, `view`, `procedure`, `synonym` or `sequence` again. `run(key,
params)` runs one query of the file by its key.

Monitoring and security lists, one call each:

```js
await cat.tableSizes({ schemaPattern: "ADMIN" });   // allocatedBytes, usedBytes, skew (NULL: no storage)
await cat.sessions({ userPattern: "ADMIN" });       // without ADMIN: only some sessions
await cat.runningQueries();                         // an empty list is a valid answer
await cat.queryHistory({ userPattern: "ADMIN" });   // newest first
await cat.users({ userPattern: "A%" });
await cat.groups();
await cat.groupMembers({ groupPattern: "ANALYSTS" });
await cat.functions({ schemaPattern: "ADMIN" });    // minObjid: 0 also lists built-in ones
await cat.aggregates();
await cat.objects({ objtypePattern: "VIEW" });     // one search across all object types
await cat.externalTable({ schema: "ADMIN", relation: "EXT1" }); // the options of one external table
```

A user without the ADMIN privilege sees only some rows of `sessions`,
`users` and `queryHistory`. That is a valid answer, not an error.
`externalTable` raises when the external table does not exist.

`ddlExternalTable({ schema, relation })` gives the `CREATE EXTERNAL TABLE`
statement of one external table. It refuses a fixed-length or compressed
external table, and an external table with an option that the rule does not
render. Run `exportDdl` to get the DDL of a whole schema:

```js
const statements = await cat.exportDdl("ADMIN");                           // in run order
const only = await cat.exportDdl("ADMIN", { objects: ["table", "view"] }); // limit the kinds
```

- `exportDdl` takes its order from the rows of `ddl.export` in
  `catalog-queries.json`: sequences, tables, external tables, views,
  procedures and synonyms. It covers these six kinds only. Functions,
  aggregates, libraries and materialized views are not exported.
- A schema that does not exist is an error. An empty `objects` list is an
  error. A kind name is not case sensitive.
- A rule that refuses an object, or an object that is gone, is an error
  that names the object. The call never skips an object and never returns a
  partial export.

- The catalog SQL and the DDL rules are data: the file
  `catalog-queries.json` in the package. The driver holds no catalog SQL.
  `new Catalog(conn, doc)` reads another copy of the file.
- A `...Pattern` parameter is a LIKE pattern (`\_` is a literal `_`).
  `database` reads another database; `{ allDatabases: true }` reads all
  databases (lists only).
- A name is read the way an SQL statement reads it. A plain name folds to
  the `identifier_case` of the server, which the driver reads once for each
  connection (`UPPERCASE` on NPS 7.2 and 11.2): `cat.columns({ schema:
  "admin", relation: "orders" })` finds `ADMIN.ORDERS`, and `exportDdl("admin")`
  exports `ADMIN`. A name in double quotes keeps its case, with `""` for one
  quote: `'"MixedCase"'`. A plain LIKE pattern folds in the same way. The
  fold works on each character on its own: `icx_straße` becomes
  `ICX_STRAßE`, as NPS stores it. A name that starts with a double quote
  and is not complete is an error, and so is an unknown `identifier_case`.
  A number, an object type and the `arguments` of a procedure stay as they
  are. `run(key, params)` is the generic call: it does not fold, and takes a
  name as NPS stores it. A tool that lists objects and then asks for the DDL
  of each one must put the stored name in double quotes.
- A failed read is an error. An object that does not exist is an error for
  `columns` and `ddl`; it is never an empty list. `ddl("table", ...)` refuses
  an external table and a temporary table; use `ddlExternalTable` for an
  external table.
- `ddl` refuses an object when a column default, a type text, a view
  definition or a procedure body could end its place in the statement: a
  `;` outside a literal, a literal, a quoted name or a block comment with
  no end, a `--` comment that runs to the end of the value, a NUL character,
  and `END_PROC` inside a procedure body. Block comments nest, as they do on
  NPS: `/* a /* b */ ; */` is one comment. A NULL value in a `{field:literal}`
  or `{field:ident}` place of a DDL rule is an error, never empty text. That does not make the DDL safe to run:
  a default, a view query and a procedure body run with the rights of the
  user who uses the object. Read the DDL of an object that another user
  owns before you run it.

## Values

| NPS type | JavaScript value |
|---|---|
| BYTEINT, SMALLINT, INTEGER | `number` |
| BIGINT | `bigint` |
| REAL, DOUBLE PRECISION | `number` |
| NUMERIC | `string` with every digit (up to 38). Never a lossy `number`. |
| BOOLEAN | `boolean` |
| DATE, TIME, TIMESTAMP, INTERVAL, TIME WITH TIME ZONE | ISO `string` as the server prints it; a BC date ends in ` BC` |
| CHAR, VARCHAR, NCHAR, NVARCHAR, JSON, JSONB, JSONPATH | `string` |
| VARBINARY, ST_GEOMETRY | `Buffer` |
| NULL | `null` |

Parameters: `null`, `boolean`, `number`, `bigint`, `string`, `Buffer` or
`Uint8Array`, and plain objects or arrays (as JSON text). A string is quoted
with each `'` doubled; a backslash is a plain character in NPS. A NUL
character, `NaN`, `Infinity`, `undefined` and a `Date` are refused. Pass a
timestamp as text: NPS TIMESTAMP has no time zone, so the driver does not
choose one.

CHAR and VARCHAR: a table row sends these bytes in the stored encoding of
the database, LATIN9 by default. Set `charVarcharEncoding` to `latin1` or
`utf8` when the database stores that. With `utf8`, bytes that are not valid
UTF-8 fail the statement (sqlstate 22021); the connection stays usable.
NCHAR, NVARCHAR, unknown types and the cells of a text row are always
UTF-8. Bytes that are not valid UTF-8 in them also give 22021, after the
answer ends. The error names the column. No value of a failed decode
reaches the caller, and an open transaction stays open.

JSON, JSONB and JSONPATH: NPS sends the bytes that the client stored, in no
fixed encoding. With `jsonEncoding: "auto"` the driver decodes a value as
UTF-8 and, when the bytes are not valid UTF-8, as LATIN9. It never fails. A
limit that no client can remove: LATIN9 text whose bytes are also valid
UTF-8 (for example the two bytes C3 A9) reads as UTF-8. Set `"latin9"` when
all JSON text in the database is LATIN9, or `"utf8"` to get 22021 for bytes
that are not valid UTF-8.

## Errors

Every error is a `SmartWireError`. The server's text is the message; NPS sends
no SQLSTATE. The driver sets `sqlstate` for its own errors:

| sqlstate | Meaning |
|---|---|
| `25P02` | The transaction is aborted. Roll back. |
| `40000` | The transaction was rolled back, not committed. |
| `25001` | A transaction is already open. |
| `57014` | The statement was cancelled or timed out. |
| `08006` | The connection is lost or closed. |
| `08007` | `CommitOutcomeUnknownError`: the link was lost during COMMIT. Read the data again before you retry. |
| `22021` | CHAR or VARCHAR bytes are not valid in `charVarcharEncoding`, or the bytes of an always-UTF-8 value are not valid UTF-8. |

`error.results` holds the results of the statements that ran before the error.

## Cancel and close

NPS 7.2 restarts when a client closes its socket while a query runs. So the
driver never closes in the middle of an answer:

- A timeout, `cancel()`, an aborted `signal` and `close()` send the NPS cancel
  request on a new socket, then read the answer to its end. If the answer has
  not ended after 5 s, the driver sends the cancel again. Only after 10 s does
  it close the connection.
- A cancel request has no statement number: a request that arrives after the
  statement ended cancels the NEXT statement, or aborts the open transaction.
  So the driver holds a cancel while the complete answer can be in its
  buffers: while received bytes wait for the reader, and while the caller
  does not read a stream. It sends the held cancel when the server sends
  nothing for 5 ms with all bytes read, after 8 MiB of answer, after 1 s of
  reading, and at the latest 30 s after the request. A statement whose
  complete answer arrived gives its result; no cancel goes out.
- A cancel can still cross the end of the statement on the network. Then the
  server answers "Query was cancelled" after the statement, and inside a
  transaction it aborts the transaction. The driver reads that late answer
  before the next statement and never gives it to that statement. When the
  late answer aborted the open transaction, the statement or the next call
  fails with 25P02, and COMMIT fails with 40000: a commit never reads as
  done when the server rolled back.
- A `break` out of a `stream()` loop sends no cancel, inside or outside a
  transaction. The driver reads the rest of the answer to its end and drops
  it. It closes the connection only when the server sends nothing for
  `drainTimeout` milliseconds. The reason: on NPS 7.2 a cancel request that
  reaches a SELECT while the server sends its rows can restart the system.
  Inside a transaction, a cancel would also abort the transaction. So a
  `break` out of a very large SELECT takes as long as the server needs to
  send the rest: limit the SELECT (`LIMIT`, `WHERE`) when you need only the
  first rows.
- The cancel request goes in cleartext also for a TLS session (NPS has no TLS
  on the cancel socket). It carries the cancel key, no data.

**Warning:** if you stop reading a stream without `break`, `return()` or
`close()`, the connection stays busy, and its statement keeps its server
resources. Every later call on the connection fails with "connection busy".
The driver drains such a stream only when the garbage collector finds it, and
that can take a long time. Always end a stream: use `for await` with `break`,
or call `await stream.close()` in a `finally` block.

## Session settings

After the login, the driver first sends
`SET CLIENT_VERSION = 'Release 12.0.5.0'`. With an older client version,
NPS 11.2 refuses JSON, JSONB and JSONPATH columns. Then it sets UTF-8 and
the ISO DateStyle. The driver reads dates in that style, so it refuses SET
DATESTYLE in your SQL, also with the name in double quotes (`SET
"datestyle" TO 'SQL'`), and sends nothing.

The driver applies the settings of the shared catalog `session-settings.json`
after the login. The sources, from lowest to highest: the machine file
(`/etc/smartwire/session.conf`), the user file (`~/.smartwire/session.conf`),
`SMARTWIRE_SESSION_<NAME>` environment variables, and `connect({ session })`.
The rules are in
[docs/session-settings.md](https://github.com/smart-associates/smartwire/blob/main/docs/session-settings.md)
of the repository. The setting
`query_timeout` (seconds) gives the default query timeout. On Windows the
driver refuses the machine and user files, because it cannot check their owner
and access rights in pure JavaScript. Use the environment or
`connect({ session })` there.

## Kerberos login

```bash
npm install kerberos      # the optional GSSAPI binding (MongoDB, Apache-2.0)
kinit user@REALM
```

```js
const conn = await connect({ host: "nps.example.com", database: "SALES", user: "etl", kerberos: true });
```

The driver uses the ticket cache of the caller (`KRB5CCNAME`). `host` must
be the host name of the appliance principal `netezza/<host>`, never an IP
address. The package `kerberos` is an optional peer dependency: the driver
installs and works without it, and a connect with `kerberos: true` then
fails before any network I/O with the install hint. On Linux the package
also needs the system GSSAPI library (RHEL: `krb5-libs`; Debian and
Ubuntu: `libgssapi-krb5-2`). On Windows it uses SSPI.

The driver checks the reply of the server (mutual authentication): a
server that cannot prove its identity is refused. With `kerberos: true`
the driver never falls back to a password login, and it never sends a
password. Without `kerberos: true`, a Kerberos-mapped user is refused with
a hint. The driver refuses crypt password authentication (code 4).

## External tables

`REMOTESOURCE 'odbc'` moves the data of an external table through the
connection, from and to files on the client host.

```js
// Unload: the server sends the rows; the driver writes a NEW local file.
await conn.execute("CREATE EXTERNAL TABLE '/data/out/sales.dat' USING (REMOTESOURCE 'odbc' DELIMITER '|') " +
  "AS SELECT * FROM sales");
// Load: the driver reads the local file and sends it.
await conn.execute("INSERT INTO sales SELECT * FROM EXTERNAL '/data/in/sales.dat' SAMEAS sales " +
  "USING (REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '/data/logs')");
```

The server names the files, so the driver treats each name as untrusted.
Without `localDataDir`, the server chooses the path of each file that the
driver reads or writes: a false server (or an attacker between client and
server) can then ask for any file that the client user can read. Against a
server that you do not fully trust, set `localDataDir` and use TLS with a
certificate check.

| Option | Default | Meaning |
|---|---|---|
| `localDataDir` | | The only directory for the files. A path outside it, a symlink at the last component and a file with more than one hard link are refused. A relative name is below it. On Windows the driver removes a `\\?\` prefix before and after it resolves a path, so `..` cannot leave the directory. |
| `unloadOverwrite` | `false` | An unload replaces a regular file that exists (never through a symlink, never a device). |
| `unloadTimestamp` | `false` | When the unload file exists, write to `NAME.YYYYMMDD-HHMMSS` (local time), then `.2`, `.3`, and so on. |

- An unload creates its file with `O_EXCL` and `O_NOFOLLOW`. Without
  `unloadOverwrite` it never replaces a file, also not one that appears
  during the statement. A FIFO with a reader is written, never created.
- A failed statement removes the unload file that it created, but only
  when the name still points at that same file.
- The `.nzlog`, `.nzbad` and `.nzstats` files of a load never replace a
  file: the driver writes to `NAME.2`, `NAME.3`, and so on, with a warning
  and a notice. A log file that cannot be written never fails the load
  (its rows are committed in autocommit); the driver logs a warning and
  adds a notice. With `localDataDir`, a log file outside it goes to the
  same name inside it.
- A load file that cannot be read gets the error frame, never an empty
  end: the load fails and loads no row. The session stays usable. When
  the server does not end a failed load, the driver sends a cancel request
  at half the drain time and at the full drain time, and closes the
  connection only after both.
- A load reads its file in the thread pool, never on the event loop. A
  FIFO with a slow or silent writer does not stop the timers: the query
  timeout, `cancel()` and an `AbortSignal` still end the statement. Only a
  read of 0 bytes ends the file. A cancelled read of a FIFO whose writer
  stays open and silent holds one thread of the pool until the writer
  writes or closes.
- An unload into a FIFO whose reader does not read stops at the query
  timeout, `cancel()` or an `AbortSignal`.
- A refusal never stops the protocol in the middle: the driver reads the
  answer to its end, then the statement fails with the reason.

Node.js has no `openat()`. The driver checks the directory components with
the canonical path before the open, and the opened file after it (with
`/proc/self/fd` on Linux; on macOS and Windows with a second resolve and a
device and inode compare).

## Tests

```bash
npm ci
npm run lint && npm run typecheck && npm test   # offline, with a fake NPS server
npm run live    # needs SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD
npx tsc -p tsconfig.json && node build/test/live970.js   # Kerberos and external tables; also SMARTWIRE_TEST_KRB_USER
```

## Licence

MIT. Copyright (c) 2026 Smart Associates Limited. Contact:
smartwire-support@smart.associates.

*IBM®, Netezza® and PureData® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
