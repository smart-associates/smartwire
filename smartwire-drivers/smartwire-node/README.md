# smartwire - Node.js driver for IBM® Netezza®

`smartwire` is a pure JavaScript driver for Netezza Performance Server (NPS).
It implements the NPS wire protocol directly over `node:net` and `node:tls`.
It has no native module, no ODBC layer and no runtime dependency. Kerberos
login needs the optional package `kerberos`. It is
written in TypeScript and ships its type definitions.

It needs Node.js 18 or later. It is tested live on NPS 7.2 and NPS 11.2.

## Install

The package is not on npm yet. Build it from this folder:

```bash
cd smartwire-drivers/smartwire-node
npm ci
npm run build          # writes dist/
npm pack               # writes smartwire-0.1.0.tgz
npm install /path/to/smartwire-0.1.0.tgz   # in your project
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
| `session` | | Session settings by name (see below). |
| `rowMode` | `"object"` | `"object"` (keyed by column name) or `"array"`. |
| `connectTimeout` | `30000` | Milliseconds for the whole connect: the TCP connect, the login and the session statements. A session statement that is still running at the deadline is cancelled and drained, then the connect fails (08001). |
| `drainTimeout` | `60000` | See "Cancel and close". |
| `tcpKeepAlive` | `true` | TCP keepalive, first probe after 60 s. |
| `logger` | `process.emitWarning` | An object with `warn(message)` and an optional `debug(message)`. |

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
| `begin()`, `commit()`, `rollback()`, `transaction(fn)` | Transactions. |
| `cancel()` | Cancel the running statement. |
| `close()` | Close the connection. |
| `inTransaction`, `transactionFailed`, `isClosed`, `notices` | State. |

Query options: `rowMode`, `timeout` (milliseconds; 0 is no limit) and `signal`
(an `AbortSignal`).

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
(default 30000 ms). A connection that comes back with an open transaction
gets a ROLLBACK first.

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
NCHAR, NVARCHAR, JSON, JSONB, JSONPATH, unknown types and the cells of a
text row are always UTF-8. Bytes that are not valid UTF-8 in them also
give 22021, after the answer ends. The error names the column. No value
of a failed decode reaches the caller, and an open transaction stays open.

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
the ISO DateStyle.

The driver applies the settings of the shared catalog `session-settings.json`
after the login. The sources, from lowest to highest: the machine file
(`/etc/smartwire/session.conf`), the user file (`~/.smartwire/session.conf`),
`SMARTWIRE_SESSION_<NAME>` environment variables, and `connect({ session })`.
The rules are in `docs/session-settings.md` of the repository. The setting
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
| `localDataDir` | | The only directory for the files. A path outside it, a symlink at the last component and a file with more than one hard link are refused. A relative name is below it. |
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

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
