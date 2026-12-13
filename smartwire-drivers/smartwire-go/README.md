# smartwire-go — Smart Associates build of IBM/nzgo for IBM® Netezza® (`12.0.12+smart.15`)

A maintained build of **[IBM/nzgo](https://github.com/IBM/nzgo)**, the
open-source Go driver for IBM Netezza, carrying fixes for six defects.
Wires into Go's standard `database/sql`. Verified live against classic
**NPS 7.2** (MD5 auth) and current **NPS 11.2** (SHA-256 auth).

We do not write Go ourselves. We found these while fixing the equivalent
defects in the Python drivers, discovered most of them were present here
too, and fixed them because they were worth fixing.

## What this build fixes

| Defect | Stock nzgo | This build |
|---|---|---|
| Parameter escaping | `fmt.Sprintf("'%s'", arg)` with no escaping at all: `O'Brien` produced broken SQL, and a crafted value could break out of its string literal | Single quotes doubled; backslashes left alone, since NPS treats them as literal characters |
| Parameter types | `nil`, `bool` and `time.Time` all failed with "unknown type of parameter" | All render correctly |
| Parameterised queries on NPS 7.x | Failed outright: the prepare/describe round-trip is refused by NPS below 11 for Go clients | Server generation probed once per connection and cached; the describe is skipped where it is refused |
| CHAR/VARCHAR character set | Returned as invalid UTF-8, corrupting `€ Š ž` and accented European text | Decoded as LATIN9 (ISO 8859-15) via a dependency-free table |
| Containers under an arbitrary UID | Two connect-time `user.Current()` results dereferenced without a nil check, so the driver **panicked on every connection** where the process user has no passwd entry. The normal case on OpenShift and scratch images | Guarded |
| Quoted identifiers | The whole statement was lowercased for a keyword check, so `"MyTable"` became `"mytable"` and the query failed | Only a throwaway copy is lowercased; the executed SQL is untouched |
| External tables on NPS 7.x | Failed outright, same compiled-in `REMOTESOURCE` client literal list as the Python driver | The literal is adapted to the server generation; load and unload verified on both |

## Install

The module path is `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12`.
It follows the folder of the module in this repository, so `go get` and the
Go module proxy can find it. The tag form is
`smartwire-drivers/smartwire-go/driver-src/vMAJOR.MINOR.PATCH`.

```bash
go get github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12@latest
```

To build from a local clone before a release exists, use a `replace` directive.
Run these commands in your own module:

```bash
go mod edit -require=github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12@v12.0.0 \
            -replace=github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12=/path/to/smartwire-drivers/smartwire-go/driver-src
go mod tidy
```

Go ignores the version after `@` when a `replace` directive names a folder.
`go mod tidy` adds the dependencies of the driver (`golang-jwt/jwt/v5`, and
`jcmturner/gokrb5/v8` with `golang.org/x/crypto` for Kerberos) to your `go.mod`. Go 1.26 or later is needed. Then import the driver as shown
in the next section. Or vendor the `driver-src` folder into your own tree.

## Use

```go
import _ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"   // this build, vendored

db, err := sql.Open("smartwire", "host=nps-host port=5480 dbname=DEV user=admin password=... sslmode=require")   // require demands TLS; an unknown key or value fails before the dial (#226)
rows, err := db.Query("SELECT id, name FROM customers WHERE name = ?", "O'Brien")
```

**Migrating from `nzgo`:** the API is identical, but the module path and the
registered driver name are ours, because this build is distributed under a
Smart Associates name rather than upstream's (see `../../NOTICE`):

```go
import _ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"   // was: github.com/IBM/nzgo/v12
db, err := sql.Open("smartwire", dsn)              // was: sql.Open("nzgo", dsn)
```

Beyond those two lines the API is unchanged from stock nzgo, so existing code needs no
modification.

## TLS 1.2 floor

The driver refuses TLS 1.0 and TLS 1.1. The driver's `tls.Config` sets
`MinVersion` to TLS 1.2, and no option takes a user `tls.Config`. An NPS 7.x
rack that sets only `ssl = true` offers only SSLv3/TLS 1.0, so a TLS
connection to it fails. The error names the fix: set
`enable_tls_v12 = true` in `postgresql.conf` (NPS 7.x) and restart.

## TLS forward secrecy

After the TLS handshake, the driver reads the negotiated protocol and cipher.
A TLS 1.2 session with the RSA key exchange (`TLS_RSA_*`) has no forward
secrecy: whoever records the session and later gets the server's RSA key can
decrypt it. NPS 7.2 negotiates `TLS_RSA_WITH_AES_128_CBC_SHA256` with this
driver. NPS 11.2 negotiates ECDHE, which is forward secret.

- By default the driver connects and writes one line per connection that
  starts with `WARNING: TLS session without forward secrecy`. The line goes
  to `smartwire.SecurityWarnings`, a standard library `*log.Logger` that
  writes to stderr, also when `logLevel` is off. When `logLevel` is `Info` or
  `Debug`, the driver log gets the line too.
- To silence the warning, call
  `smartwire.SecurityWarnings.SetOutput(io.Discard)`. To route it, give
  `SetOutput` any `io.Writer`.
- With `require_forward_secrecy=true` in the DSN, the driver refuses such a
  session before it sends any authentication data. The error names the
  protocol and the cipher.
- The key also demands TLS, because cleartext is worse than TLS without
  forward secrecy. At `securityLevel=0` (prefer unsecured, the default) the
  driver then asks for TLS, as at level 2. When the server declines TLS, the
  driver closes the connection before it sends any login data. With
  `securityLevel=1` (only unsecured), the driver refuses at once, before any
  network I/O.

## Cancel

A context cancel or timeout sends the NPS cancel request (a new plaintext
socket, also on a TLS connection) while a statement runs. The driver waits
until the server closes the cancel socket, so a late cancel cannot stop the
next statement. One 5 s deadline covers the whole cancel exchange. The
driver then reads the answer to the end for 10 s at most and keeps the
connection. It
closes the connection only when that read fails.

When a context ends while your code still reads the rows, the driver
first reads what the server already sent. On NPS a cancel that comes after
the whole answer aborts an open transaction, so no cancel goes out when
the answer ends there. The cancel goes out at the first of these events:

- A read finds no byte within 5 ms: the driver must wait for the server.
- The driver read 8 MiB after the context ended, and the answer did not
  end.
- The driver was busy reading for 1 s after the context ended, and the
  answer did not end. A pause of 10 ms or more between two reads is the
  time of your code with a row, and it does not count.
- The connection cannot set a read deadline.
- 30 s passed since the context ended. This is a hard cap: the held cancel
  goes out whether your code reads rows or not.

A cancel goes out at once when the driver waits for the server, or when an
external-table load sends a file. A held cancel goes out at the latest 30 s
after the timeout. After the cancel, the next `Next` reads the rest of the
answer at once and returns the error (SQLSTATE 57014). The 10 s read limit
starts at that read, so code that comes back late keeps its connection.

A cancel at the cap can reach the server after a complete answer. Outside
a transaction NPS ignores it. In a transaction NPS aborts the transaction
and sends an error. The driver reads that error before your next
statement. The statement fails with SQLSTATE 57014 and does not run.
COMMIT rolls back and fails with SQLSTATE 40000: nothing was committed.
The connection stays open. Roll back and run the transaction again.

## Kerberos

The driver supports Kerberos login with no cgo (#979). It builds the Kerberos
AP-REQ with the pure-Go library `github.com/jcmturner/gokrb5/v8` (Apache-2.0),
so `CGO_ENABLED=0` builds and cross-compiles still work.

```go
db, err := sql.Open("smartwire",
    "host=nps.example.com port=5480 dbname=SALES user=alice kerberos=true")
```

1. Run `kinit` to get a ticket in a FILE ticket cache.
2. Set `kerberos=true` in the connection string.
3. Give the appliance name as `host`, exactly as the appliance keytab holds it (`netezza/<host>@REALM`). An IP address does not work.

| Key | Purpose |
|---|---|
| `kerberos` | `true` asks for Kerberos login. The server must then prove its identity (mutual authentication). The driver refuses a server that asks for a password (it sends no password) or that sends AUTH_OK with no Kerberos exchange. Without `kerberos=true`, a Kerberos request of the server is an error: NPS sends it also for a user name that does not exist. |
| `krb5ccache` | The ticket cache file. The default is `KRB5CCNAME`, then `/tmp/krb5cc_<uid>`. Only a FILE cache can be read: a `KEYRING:`, `KCM:`, `API:` or `MSLSA:` cache gives an error that says so (run `kinit -c FILE:/path`). On Windows there is no default cache file: set `krb5ccache` or `KRB5CCNAME` to a FILE cache, for example `FILE:C:\Users\alice\krb5cc` after `kinit -c FILE:C:\Users\alice\krb5cc`. The driver cannot read the Windows logon (LSA) cache. |
| `krb5keytab`, `krb5principal` | Log in from a keytab instead of a ticket cache. `krb5principal` is `user@REALM`. This needs a KDC in `krb5.conf`. |

The driver reads `krb5.conf` from `KRB5_CONFIG`, else `/etc/krb5.conf`, to find the KDC and the realms. On Windows the default is `%ProgramData%\MIT\Kerberos5\krb5.ini` (the MIT Kerberos for Windows file), and a `KRB5_CONFIG` list uses `;` between the files. A service ticket that is already in the cache needs no KDC.

The driver announces the client type ODBC, so NPS offers the KRB5 sendauth exchange (auth code 2). Its AP-REP lets the driver check the server, and the driver refuses an AP-REP that does not decrypt with the session key or does not answer this request. NPS 7.2 and 11.2 end the GSS exchange (auth code 7) with no AP-REP, so there the server does not prove its identity: the driver refuses it. Code 7 is offered only for some client types; check `NZGO_CLIENT_TYPE` if you see that error.

## Session settings

The driver applies the shared Smart Associates session settings (#979), as
the Python, .NET and JDBC drivers do. The catalog
`smartwire-drivers/session-settings.json` lists each setting, its SQL, its
value type and its limits. The driver embeds a copy of it, and a test fails
when the copy and the shared file differ. The full contract is in
`docs/session-settings.md`.

The driver reads the settings from four sources. A later source wins:

1. The machine file: `/etc/smartwire/session.conf` (Windows:
   `%ProgramData%\SmartWire\session.conf`). `SMARTWIRE_SESSION_MACHINE_FILE`
   names another file; an empty value switches it off.
2. The user file: `~/.smartwire/session.conf` (Windows:
   `%APPDATA%\SmartWire\session.conf`). `SMARTWIRE_SESSION_USER_FILE`
   names another file.
3. The environment: `SMARTWIRE_SESSION_<NAME>=value`.
4. The connection string: `session.<name>=value`.

A file has a `[default]` section and `[host:port/database]` sections. The
section of the target wins over `[default]`.

```go
db, err := sql.Open("smartwire",
    "host=nps-host dbname=SALES user=alice session.time_zone=Europe/Warsaw session.priority=low session.query_timeout=600")
```

After the login the driver runs one `SET` statement for each setting, in
the catalog order. It checks each value against the catalog and builds the
SQL literal from the checked value only. An unknown or switched-off name,
a bad value, an unsafe file or a failed `SET` fails the connection with an
error that names the setting and its source. The driver never skips a
setting. A machine file, and a site catalog that
`SMARTWIRE_SESSION_CATALOG` names, must be a regular file that root owns
and that only root can write (Windows: SYSTEM, Administrators or
TrustedInstaller). The driver refuses a symbolic link.

`query_timeout` (alias `statement_timeout`, seconds, 0 is no limit) is a
client setting. The driver cancels a statement that runs longer, with the
cancel of the "Cancel" section, and the error names `query_timeout`. A
context with an earlier deadline keeps its deadline.

The scope of `query_timeout`:

- It applies to each call of `Query`, `Exec` and a prepared statement.
- For `Query`, the timer runs until `rows.Close`, so it also covers the
  time that your code takes to fetch the rows.
- When the timer expires, the driver applies the rules of the "Cancel"
  section. When the server already sent the whole answer, the driver
  sends no cancel, and you can read the rest of the rows with no error. A
  late cancel would abort an open transaction on NPS, and the next
  statement or `COMMIT` would fail.
- `ExecBatch` sends the sets in round trips of up to 1000 sets. The
  timeout applies to each round trip, not to the whole batch.

## Catalog and DDL

The package `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog` lists the objects
of a database and returns the DDL text that makes an object again (#1012).

```go
import "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/catalog"

cat, err := catalog.Open(ctx, db) // *sql.DB, *sql.Conn or *sql.Tx
tables, err := cat.Tables(ctx, "", "ADMIN", "ORD%")
for _, t := range tables {
    fmt.Println(t.String("tablename"), t.String("objtype"))
}
ddl, err := cat.TableDDL(ctx, "", "ADMIN", "ORDERS") // []string, one statement each
```

- **Lists:** `Databases`, `Schemas`, `Tables`, `Table`, `Views`, `Columns`,
  `Procedures`, `Synonyms`, `Sequences`, `PrimaryKey`, `UniqueKeys`,
  `ForeignKeys`, `ReferencingKeys`, `Keys`, `DistributionColumns` and
  `OrganizeColumns`. Each row is a `catalog.Row`: a map from the column
  name in lower case to the value, with the helpers `String`, `Bool` and
  `Int64`.
- **DDL:** `TableDDL` (columns, types, `NOT NULL`, `DEFAULT`, constraints,
  `DISTRIBUTE ON`, `ORGANIZE ON`, comments), `ViewDDL`, `ProcedureDDL`,
  `SynonymDDL` and `SequenceDDL`. Each returns the statements in order,
  each with its `;`. `SequenceDDL` needs the database name.
- **Administration lists:** `TableSizes` (`allocated_bytes`, `used_bytes`
  and `skew` are `nil` for a table with no data on disk: `nil` means no
  storage, never 0), `Sessions`, `RunningQueries`, `QueryHistory`, `Users`,
  `Groups`, `GroupMembers`, `Functions`, `Aggregates`, `Objects` and
  `ExternalTable` (the `DATAOBJECT` and the `USING` options of one external
  table). A user without the `ADMIN` privilege sees only the own sessions
  and the own user: a short list is a valid answer.
- **External table DDL:** `ExternalTableDDL` gives `CREATE EXTERNAL TABLE`.
  The rule refuses an external table that it cannot rebuild without loss
  (fixed-length, compressed, cloud or `LAYOUT` tables): that is an error.
- **Export of a schema:** `ExportDDL(ctx, database, schema, objects)` gives
  the DDL of every object of one schema, in the order that the section
  `ddl.export` of the file sets (sequences, tables, external tables, views,
  procedures, synonyms). `objects` limits the kinds, for example
  `[]string{"table", "view"}`; `nil` means all, and an empty slice is an
  error. A kind is matched without case. A schema that does not exist is an
  error that wraps `ErrNotFound`. A rule that refuses an object is an error
  that names the object: the export never skips an object. The export
  covers these six kinds only. It does not export functions, aggregates,
  libraries or materialized views.

```go
sizes, err := cat.TableSizes(ctx, "", "ADMIN", "ORD%")
ddl, err := cat.ExportDDL(ctx, "", "ADMIN", []string{"table", "view"})
```

- **Names.** A named function reads a name as an SQL statement reads it.
  A plain name folds to the `identifier_case` of the server: on the
  default NPS, `"admin"` finds `ADMIN`. A name in double quotes keeps its
  case: `` `"admin"` `` finds only `admin`, and `""` inside is one quote
  (`` `"O'Brien"` `` is fine: a single quote needs no escape). Each
  character folds on its own, and a character with no single-character
  form stays as it is: `icx_straße` finds `ICX_STRAßE`, as NPS stores it.
  The rule covers every list function, `Columns`, the key functions,
  `ExternalTable`, the DDL functions, `DDL` and `ExportDDL`, for each name
  and each `LIKE` pattern. The fold is data: the section
  `identifier_folds` of `catalog-queries.json` chooses it by the
  `identifier_case` of the server, which the `Catalog` reads once, at the
  first plain name (`cat.IdentifierCase(ctx)`). An unknown
  `identifier_case` is an error. A call with only quoted names sends no
  `identifier_case` query. `cat.FoldName(ctx, name)` gives the folded
  name, for other code that needs the same rule. `Query` is the generic
  call: it does not fold, so it takes the name as NPS stores it. To give a
  stored name exactly, write it with `catalog.QuoteIdent(name)`. A
  database `""` means the database of the connection. A pattern is a
  `LIKE` pattern, and `""` means every name. In a pattern `_` matches one
  character: `catalog.EscapeLike(name)` gives the pattern of one exact
  name.
- **Errors.** A failed catalog read is an error. It is never an empty
  list. A lookup of one object that finds no row gives an error for which
  `errors.Is(err, catalog.ErrNotFound)` is true. A list with no row gives
  an empty list and no error.
- **The queries are data.** Every catalog query and every DDL rule comes
  from `catalog-queries.json`, the file that all SmartWire drivers share.
  The package has no catalog SQL of its own. It reads the release of the
  server once and picks the rows for that release. `Query(ctx, key,
  params)` and `DDL(ctx, object, params)` run a row of the file by its
  name. `catalog.Load` and `catalog.OpenFile` use another file, for a site
  that must change a query before the next release.
- **Values and identifiers.** A value goes to the server as a `?`
  parameter of the driver. A database, schema or sequence name that
  becomes an identifier is quoted, and a double quote in it is doubled. A
  name with a NUL byte is refused before anything is sent.
- **Every database.** `QueryAllDatabases(ctx, "tables", params)` reads the
  cross-database view. NPS refuses that view to a user without the right;
  the function then reads each database in turn. If one database refuses
  the read, the call fails: a part of the answer is never returned as the
  answer.
- **Review the DDL of objects that another user owns.** A column default,
  a view definition, a type text and a procedure body come from the
  catalog as text that the owner of the object wrote. The package refuses
  an object when such a value could end its place in the DDL text: a `;`
  outside literals, a literal, quoted name or comment with no end, a `--`
  comment at the end of the value, a NUL byte, or the text `END_PROC`
  inside a procedure body. Block comments nest on NPS, so the package
  counts their depth: a `;` inside a nested comment is data. A NULL value
  in a name or literal place of a DDL rule is an error
  (`DDL field "x" is NULL and cannot be a literal`), never an empty text. The error wraps
  `catalog.ErrUnsafeDDL`. These checks do not make the DDL safe to run. A
  default expression, a view query and a procedure body still run with
  your rights when you run the DDL or use the object. Read the DDL of an
  object that you do not own before you run it.
- **Limits.** The table rule refuses an external table and a temporary
  table. A view text is the text that NPS keeps after it rewrites the
  view. `CREATE SEQUENCE` starts at the next value of the sequence. A table
  with a foreign key needs the referred table first.

## Transactions, command tag and connect hook

Go has `database/sql` for transactions and pool statistics, so only what
it does not give is here. `smartwire.Transaction(ctx, db, nil, fn)` runs
`fn(tx)` in one transaction. It commits when `fn` returns `nil`. It rolls
back when `fn` returns an error or panics, and it gives the error of `fn`
back as it is. NPS has no savepoints, so a transaction cannot nest: `fn`
gets only the `*sql.Tx`, and a `*sql.Conn` that is already in a
transaction gives `ErrTransactionOpen` before anything is sent. Only the
end of `fn` commits or rolls back: a statement of `fn` with `COMMIT`,
`END`, `ROLLBACK` or `ABORT` in its SQL text gives
`smartwire.ErrTransactionControl`, and the driver sends nothing. When a
statement of `fn` failed and `fn` went on, NPS has rolled the transaction
back: the commit at the end is an error
(`errors.Is(err, smartwire.ErrInFailedTransaction)`), never a success.
The check applies only to the SQL text of your statements. When `fn`
calls `tx.Commit()` or `tx.Rollback()`, the driver sends it, and
`Transaction` then returns `sql.ErrTxDone`. When `ctx` ends while `fn`
runs, `database/sql` rolls back at once, and the connection stays usable.
With a `*sql.DB`, a pooled connection that is bad before `BEGIN` is
replaced once.

```go
err := smartwire.Transaction(ctx, db, nil, func(tx *sql.Tx) error {
    _, err := tx.ExecContext(ctx, "INSERT INTO t VALUES (1)")
    return err
})
```

`smartwire.LastCommandTag(ctx, conn)` gives the command tag of the last
statement of a `*sql.Conn`, for example `INSERT 0 5`. The tag of a `SELECT`
has no count. It is empty when the first statement of the call failed.
`Connector.SetOnConnect(fn)` sets a function that runs on each new
connection, after the login and before the pool gets it. A failure, a
panic or a transaction that `fn` leaves open closes the connection and
fails the connect. A procedure runs with `db.ExecContext(ctx, "CALL
p(?)", v)`, and `db.Stats()` gives the pool statistics: the driver adds no
second API for them.

## Bulk load

`smartwire.LoadRows`, `smartwire.LoadMaps` and `smartwire.LoadCSV` load
many rows in one statement. Each call takes a `*sql.Conn`. The driver
writes the rows to one private file in a new temporary directory, inside
`localdatadir` when it is set. It runs one `INSERT INTO ... SELECT * FROM
EXTERNAL` and deletes the directory after the statement. During that
statement the driver sends only that file, writes the server's log files
only into that directory and refuses an unload.

The rules come from `bulk-load.json`, which the driver embeds: the column
types of a new table, the text and escape rules, the encodings and the
value refusals. A value that cannot load gives an error that names the row
and the column (`errors.Is(err, smartwire.ErrLoadValue)`), and the driver
sends nothing.

- A missing table is created (`Create: "never"` refuses it). The types of
  a new table come from the values, or from `LoadColumn.Type`.
- Names follow the SQL identifier rules: `"orders"` loads `ORDERS`, and a
  name in double quotes keeps its case. The load refuses a plain name with
  a dot, for example `sales.orders`, before it sends a statement. Give the
  schema in `Schema`, or put the name in double quotes when the dot is part
  of it. The same rule applies to a column name, a CSV header and a key of
  a map row, because a plain SQL name cannot hold a dot. For the column
  `price.usd`, give `"\"price.usd\""` in Go. In a CSV file the header
  field is `"""price.usd"""`, because CSV doubles a quote inside a quoted
  field.
- `MaxErrors` is the number of bad rows that the load may leave out. With
  0, one bad row fails the load. The error is a `*smartwire.BadRowsError`
  that lists each bad row with its row, CSV line, column and reason. The
  load gives this error only when the server logged more bad rows than
  `MaxErrors`. When the INSERT fails for another reason, for example a
  cancel, the error is the server error with its own SQLSTATE.
- `LoadResult.Inserted` comes from the command tag of the server, never
  from the rows sent. `Rejected` is `Sent - Inserted`.
- Without an open transaction, the load runs in its own transaction and
  rolls back on any failure: a table that it created does not stay. In an
  open transaction (`conn.BeginTx` or `BEGIN`), the load never commits.
  You commit or roll back. After an error, rows of the load can stay in
  your transaction: roll it back.
- Go has no standard type for an exact decimal, a date or a time of day.
  Use `smartwire.Decimal("12.345")`, `smartwire.Date{Year: 2024, Month: 1,
  Day: 2}` and `smartwire.TimeOfDay{Hour: 3, Minute: 4, Second: 5}`.
- A `time.Time` must be in `time.UTC` or in a fixed zone, for example the
  zone of the values that this driver returns. The load refuses
  `time.Local` and a named zone such as `Europe/London` in every season,
  also when the offset at the instant is 0: their offset changes with the
  date. Use `t.UTC()`. A timestamp must have the offset 0. A `time.Time`
  loads as a timestamp, with three exceptions, so that the rows of a
  `SELECT` load back as they are:
  - A `time.Time` on 0000-01-01 is the form in which the driver returns a
    `TIME` or a `TIMETZ` value. It loads as a time of day. In a `TIMETZ`
    column it keeps its offset (`03:04:05+00`, `03:04:05-05:30`). In any
    other column the offset must be 0. A `TIME` value and a `TIMETZ`
    value at `+00` look the same, so a new column gets `TIME`; give
    `LoadColumn.Type: "TIMETZ"` to make a `TIMETZ` column.
  - In an existing `DATE` column, a `time.Time` at midnight loads as its
    date. The load refuses a `time.Time` with a time of day, because the
    time would be lost.
  - In an existing `TIME` column, only a `time.Time` on 0000-01-01 loads.
    NPS refuses a full timestamp in a `TIME` column as a bad row.

Rows:

```go
conn, err := db.Conn(ctx)
if err != nil {
    return err
}
defer conn.Close()
res, err := smartwire.LoadRows(ctx, conn, "orders", [][]any{
    {int64(1), "first", smartwire.Decimal("9.50")},
    {int64(2), "second", nil},
}, &smartwire.LoadOptions{Columns: []smartwire.LoadColumn{
    {Name: "id"}, {Name: "note"}, {Name: "amount"},
}})
if err != nil {
    return err
}
fmt.Println(res.Inserted, res.Rejected)
```

CSV (the first record names the columns):

```go
res, err := smartwire.LoadCSV(ctx, conn, "orders", "/data/orders.csv",
    &smartwire.CSVOptions{LoadOptions: smartwire.LoadOptions{MaxErrors: 10}})
var bad *smartwire.BadRowsError
if errors.As(err, &bad) {
    for _, r := range bad.BadRows {
        fmt.Println(r.Line, r.Column, r.Reason)
    }
}
```

## Behaviour changes in 0.2.9

These changes alter what your code receives. Read them before you upgrade.

- **Read-only transactions (#429).** `BeginTx` with `ReadOnly: true` sends
  `SET TRANSACTION READ ONLY` after `BEGIN`. If the server refuses it, `BeginTx`
  rolls back and returns the error. A writable transaction never stands in for a
  read-only one. NPS runs every isolation level as SERIALIZABLE.
- **One Go type for each column type (#374, #428).** A table column gives the
  same Go type as an expression. DATE, TIME, TIMETZ and TIMESTAMP are
  `time.Time` (a BC year uses the astronomical year, so 1 BC is year 0).
  DOUBLE PRECISION is `float64`, FLOAT4 is `float64`, VARBINARY is `[]byte`,
  BOOLEAN is `bool`, and INTEGER, SMALLINT and BYTEINT are `int64`. NUMERIC and
  NVARCHAR are `string`. Before, a `Scan` into the natural Go type failed.
- **Text dates (#374).** A date or timestamp text has a four-digit year and a
  ` BC` marker. TIMETZ keeps its offset and its seconds. TIME keeps its
  microseconds.
- **NCHAR (#376).** NCHAR(n) is padded to n characters, not n bytes.
- **Load log (#333).** The driver writes the server's load log files inside
  `localdatadir` only.
- **Unload to an existing file (#656).** An unload (`CREATE EXTERNAL TABLE ...
  REMOTESOURCE`) refuses to replace an existing client file, and the
  statement fails with an error that names the file. Set the connection option
  `unloadoverwrite=true` to replace the file. An existing FIFO still receives
  the rows. Set `unloadtimestamp=true` to write a taken name to
  `NAME.YYYYMMDD-HHMMSS` (local time, then `.2`, `.3`) with a WARNING
  notice; `unloadoverwrite` wins when both are set. A load log, bad or stats file never replaces an existing file:
  the driver writes it to a fresh name (job.nzlog.2) and a notice names it.

## API reference

Everything below is read from `driver-src` on `main` (`go doc -all`). The package is `smartwire`, in the module `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12`. Most programs use only `database/sql`: import the package for its side effect and call `sql.Open("smartwire", dsn)`. See "Use" above. The sub-packages are `smartwire/catalog` (see "Catalog and DDL"), `smartwire/hstore` (type `Hstore`, a `sql.Scanner` and `driver.Valuer` for `hstore`) and `smartwire/oid` (type `Oid` and the `T_*` constants of the type OIDs, and `TypeName`).

### Connection string

A connection string is `key=value` pairs separated by spaces. A value with a space is in single quotes (`password='a b'`). A backslash escapes the next character. A URL with the scheme `postgres://` or `postgresql://` also works (`ParseURL` converts it). An unknown key, or a value outside the range below, returns an error before the driver opens a socket. Key names are case sensitive.

```go
db, err := sql.Open("smartwire",
    "host=nps-host port=5480 dbname=SALES user=alice password=secret sslmode=verify-full sslrootcert=/etc/pki/ca.pem")
```

| Key | Type | Default | What it does |
|---|---|---|---|
| `host` | string | `localhost` | Server host. A value that starts with `/` is a Unix socket directory. |
| `port` | int, 1 to 65535 | `5480` | Server port. |
| `dbname` | string | none | Database name. |
| `user` | string | the operating system user | User name. |
| `password` | string | none | Password. |
| `sslmode` | `disable`, `require`, `verify-ca`, `verify-full` | none | `require`, `verify-ca` and `verify-full` demand TLS (`securityLevel` 0 then acts as 2). `verify-ca` checks the chain. `verify-full` also checks the host name. See "TLS 1.2 floor". |
| `sslcert`, `sslkey` | path | none | Client certificate and key (PEM). |
| `sslrootcert` | path | none | Root certificate file (PEM). A file that does not exist is an error. |
| `securityLevel` | 0, 1, 2 or 3 | `0` | 0 prefer cleartext, 1 cleartext only, 2 prefer TLS, 3 TLS only. |
| `require_forward_secrecy` | bool | `false` | Refuse a TLS session without forward secrecy before any login data. Also demands TLS. See "TLS forward secrecy". |
| `connect_timeout` | int seconds, 0 or more | none | Timeout of the whole connection set-up. 0 means none. |
| `tcp_keepalive` | bool (`true`, `false`, `on`, `off`, `yes`, `no`, `1`, `0`) | `true` | TCP keepalive. |
| `tcp_keepalive_idle` | int seconds, 1 to 32767 | `60` | Idle time before the first probe. |
| `tcp_keepalive_interval` | int seconds, 1 to 32767 | `15` | Time between probes. |
| `tcp_keepalive_count` | int, 1 to 127 | `4` | Number of lost probes before the connection is dropped. |
| `localdatadir` | path | none | Confine the client files that the server names in external-table frames to this directory. |
| `unloadoverwrite` | bool | `false` | `true` lets an unload replace an existing client file. See "Behaviour changes in 0.2.9". |
| `unloadtimestamp` | bool | `false` | `true` writes a taken unload name to `NAME.YYYYMMDD-HHMMSS`. `unloadoverwrite` wins. |
| `kerberos`, `krb5ccache`, `krb5keytab`, `krb5principal` | see "Kerberos" | `false` | Kerberos login (#979). |
| `session.<name>` | see "Session settings" | none | A session setting from the shared catalog (#979). |
| `char_varchar_encoding` | `latin9`, `latin1`, `utf8` (case ignored; also `latin-9`, `iso-8859-15`, `latin`, `iso-8859-1`, `utf-8`) | `latin9` | Decode of `CHAR`, `VARCHAR` and `VARFIXEDCHAR` table columns. Set it to the encoding of the bytes that the database holds. An unknown value fails before the connection opens. Under `utf8`, bytes that are not valid UTF-8 make `rows.Next` return an error with SQLSTATE `22021` that names the column; the connection stays usable. `NCHAR` and `NVARCHAR` are always UTF-8, and invalid bytes in them give the same error (#999). A computed value (no table column) arrives in the session encoding, UTF-8, and the key does not apply to it. |
| `json_encoding` | `auto`, `utf8`, `latin9` (case ignored) | `auto` | Decode of `JSON`, `JSONB` and `JSONPATH` values (NPS 11 and later). NPS sends such a value in LATIN9 when all its characters exist in LATIN9, and in UTF-8 when one character does not. `auto` decodes UTF-8, and LATIN9 when the bytes are not valid UTF-8; it never fails. `latin9` always decodes LATIN9. `utf8` is strict: invalid bytes give SQLSTATE `22021`. An unknown value fails before the connection opens. Limit of the server: under `auto`, a LATIN9 value whose bytes are also valid UTF-8 (for example `Ã©`, bytes `c3 a9`) reads as the UTF-8 character (`é`). The bytes cannot show this case. |
| `logLevel` | `OFF`, `DEBUG`, `INFO`, `FATAL` | none (the driver logs at `INFO` to the current directory) | Process-wide log level. A later connection with a different `logLevel`, `logPath` or `additionalLogFile` returns an error. |
| `logPath` | path | current directory | Directory of the log file. |
| `additionalLogFile` | path or `stdout` | none | A second log destination. `additionalLogPath` is an alias. |
| `application_name`, `fallback_application_name` | string | none | Application name that the server shows. `fallback_application_name` is used when `application_name` is absent. |
| `client_encoding` | `UTF8` | `UTF8` | Any other value is an error. |
| `datestyle` | `ISO, MDY` | `ISO, MDY` | Any other value is an error. |
| `extra_float_digits` | int, -15 to 3 | `2` | Sent to the server. |
| `binary_parameters` | `yes` or `no` | `no` | Send parameters in binary mode (kept from lib/pq). |
| `disable_prepared_binary_result` | `yes` or `no` | `no` | Do not ask for binary results of a prepared statement (kept from lib/pq). |
| `options`, `timezone`, `geqo` | string | none | Passed to the server in the startup message. |

The driver also reads the environment variable `PGSSLMODE` (`require` or `disable`) and `NZGO_CLIENT_TYPE` (see `AnnouncedClientType`). A `sslmode` in the connection string wins over `PGSSLMODE`.

### Opening a connection

| Function | Purpose |
|---|---|
| `Open(dsn string) (driver.Conn, error)` | Opens one connection. Most programs use `sql.Open` instead. |
| `DialOpen(d Dialer, dsn string) (driver.Conn, error)` | As `Open`, with your own `Dialer`. |
| `NewConnector(dsn string) (*Connector, error)` | Checks the connection string once and returns a `Connector` for `sql.OpenDB`. Returns an error for a bad key or value. |
| `(*Connector).Connect(ctx context.Context) (driver.Conn, error)` | Opens a connection with the fixed configuration. |
| `(*Connector).Driver() driver.Driver` | The underlying driver. |
| `(*Connector).SetNoticeHandler(h func(notice string))` | Sets a function that the driver calls for each server notice of the connections that this connector opens later (at most 100 for each statement). The function must not block or use the connection. |
| `(*Driver).Open(name string) (driver.Conn, error)` | The `driver.Driver` method. |
| `ParseURL(url string) (string, error)` | Converts a `postgres://` URL to a connection string. |

```go
c, err := smartwire.NewConnector("host=nps-host dbname=SALES user=alice password=secret")
c.SetNoticeHandler(func(n string) { log.Println(n) })
db := sql.OpenDB(c)
```

The `Dialer` and `DialerContext` interfaces let you control how the driver creates the network connection.

### Connection behaviour (`database/sql`)

The connection implements `driver.Conn`, `driver.ConnBeginTx`, `driver.ExecerContext`, `driver.QueryerContext`, `driver.Pinger`, `driver.Validator` (`IsValid`), `driver.SessionResetter` (`ResetSession`) and `NoticeReader`.

| Item | Purpose |
|---|---|
| `NoticeReader` (interface, `Notices() []string`) | The server notices of the last statement (at most 100). Use it through `sql.Conn.Raw`. |
| `BeginTx` with `ReadOnly: true` | Sends `SET TRANSACTION READ ONLY` after `BEGIN`. If the server refuses, the driver rolls back and returns the error. The four ANSI isolation levels and the default are accepted, and NPS runs each as SERIALIZABLE. Any other level returns an error. |
| `?` markers | The driver replaces each `?` with the quoted argument. `nil`, `bool` and `time.Time` arguments are accepted. |
| `Exec` of several statements | A failure after one or more statements ran returns a `*BatchError`. |
| `ExecBatch(ctx, conn *sql.Conn, query string, sets [][]any) (BatchResult, error)` | Runs one `INSERT`, `UPDATE` or `DELETE` statement once for each parameter set, many sets in one round trip (#979). Outside a transaction it opens one transaction for the batch and commits once: a failure rolls back every set. Inside a transaction of the same connection the sets run in that transaction. The driver builds the SQL text of each set with the `?` rules, so a value never ends its literal. A text with a `;` outside literals is refused. A failed set gives a `*BatchError` (`SetsRun` = sets before it). `BatchResult` has `Sets int` and `RowsAffected int64`. |
| `Rows.Next` | Streams: the driver reads one server message for each row and keeps no rows, so a result of any size reads in bounded memory. |
| Context cancel or timeout | Sends the NPS cancel request. See "Cancel". |

### Errors

| Item | Purpose |
|---|---|
| `Error` (struct) | A server error. Fields: `Severity`, `Code` (`ErrorCode`), `Message`, `Detail`, `Hint`, `Position`, `InternalPosition`, `InternalQuery`, `Where`, `Schema`, `Table`, `Column`, `DataTypeName`, `Constraint`, `File`, `Line`, `Routine`. |
| `(Error).Error() string` | The error text. |
| `(*Error).Fatal() bool` | `true` when the severity is fatal. |
| `(*Error).Get(k byte) string` | A field by its protocol letter (legacy `PGError`). |
| `(*Error).SQLState() string` | The five-character SQLSTATE, or `""` when there is none. It comes from `error-rules.json`. |
| `(*Error).Is(target error) bool` | `errors.Is(err, ErrInFailedTransaction)` is `true` for SQLSTATE 25P02 and 40000. |
| `ErrorCode` (string) | A five-character code. `Class() ErrorClass` and `Name() string` give the class and the condition name. |
| `ErrorClass` (string) | The class part. `Name() string` gives the condition name. |
| `PGError` (interface) | Legacy interface: `Error()`, `Fatal()`, `Get(k byte)`. |
| `BatchError` (struct) | Fields `Err error`, `SetsRun int`, `RowsRun int64`, `Note string`. `Error() string` and `Unwrap() error`: `errors.Is` and `errors.As` see the server error. |
| `ErrNotSupported`, `ErrInFailedTransaction`, `ErrSSLNotSupported`, `ErrSSLKeyHasWorldPermissions`, `ErrCouldNotDetectUsername`, `ErrChannelAlreadyOpen`, `ErrChannelNotOpen` | Sentinel errors for `errors.Is`. |

```go
var nzErr *smartwire.Error
if errors.As(err, &nzErr) {
    log.Println(nzErr.SQLState(), nzErr.Message)
}
```

### Package variables and constants

| Name | Type | Default | Purpose |
|---|---|---|---|
| `SecurityWarnings` | `*log.Logger` | writes to stderr | Receives the security warnings (for example a TLS session without forward secrecy). `SetOutput(io.Discard)` silences it. |
| `AnnouncedClientType` | int | `NPSCLIENT_TYPE_ODBC` (2) | The client type that a new connection announces. The environment variable `NZGO_CLIENT_TYPE=golang` (or `12`) selects `NPSCLIENT_TYPE_GOLANG`. The driver reads it once, at package load. |
| `NPSCLIENT_TYPE_ODBC`, `NPSCLIENT_TYPE_GOLANG` | const | 2, 12 | The client types. |
| `SmartVersion` | const string | `"12.0.12+smart.15"` | The build version. |
| `Debug`, `Info`, `Fatal` | `*log.Logger` | | Loggers of the driver. |

### Types for query values

| Name | Purpose |
|---|---|
| `Array(a interface{})` | Returns a `driver.Valuer` and `sql.Scanner` for a slice of any dimension. |
| `BoolArray`, `ByteaArray`, `Float64Array`, `Int64Array`, `StringArray`, `GenericArray` | Array types (`Scan` and `Value`). `ArrayDelimiter` is an optional interface for the delimiter. |
| `NullTime` | `time.Time` that can be NULL (`Scan` and `Value`). |
| `QuoteIdentifier(name string) string` | Quotes an identifier. Double quotes in `name` are doubled. |
| `FormatTimestamp(t time.Time) []byte`, `ParseTimestamp(loc *time.Location, str string) (time.Time, error)` | Convert a time to and from the text form. |
| `EnableInfinityTs(negative, positive time.Time)` | Maps `-infinity` and `infinity` to the two times. Call it once, before you connect. |
| `CopyIn(table string, columns ...string) string`, `CopyInSchema(schema, table string, columns ...string) string` | Build a `COPY FROM` statement for `Tx.Prepare`. |

Values that a table column returns: byteint, smallint, integer and bigint as `int64`; real and double precision as `float64`; char, varchar, nchar, nvarchar, numeric and geometry as `string`; date, time, timetz and timestamp as `time.Time`; varbinary as `[]byte`; boolean as `bool`; interval as `string`. See "Behaviour changes in 0.2.9".

### LISTEN and NOTIFY

| Name | Purpose |
|---|---|
| `NewListener(name string, minReconnectInterval, maxReconnectInterval time.Duration, eventCallback EventCallbackType) *Listener` | A connection dedicated to LISTEN and NOTIFY. `name` is a connection string. |
| `NewDialListener(d Dialer, name string, minReconnectInterval, maxReconnectInterval time.Duration, eventCallback EventCallbackType) *Listener` | As `NewListener`, with a `Dialer`. |
| `(*Listener).Listen(channel string) error`, `Unlisten(channel string) error`, `UnlistenAll() error` | Subscribe and unsubscribe. `Listen` returns `ErrChannelAlreadyOpen` for an open channel. |
| `(*Listener).NotificationChannel() <-chan *Notification` | The channel of notifications. |
| `(*Listener).Ping() error`, `Close() error` | Check and close the listener. |
| `Notification` | Fields `BePid int`, `Channel string`, `Extra string`. |
| `ListenerEventType`, `EventCallbackType` | Event enumeration (`ListenerEventConnected`, `ListenerEventDisconnected`, `ListenerEventReconnected`, `ListenerEventConnectionAttemptFailed`) and the callback `func(event ListenerEventType, err error)`. |
| `NewListenerConn(name string, c chan<- *Notification) (*ListenerConn, error)` | The low-level connection (`Listen`, `Unlisten`, `UnlistenAll`, `Ping`, `ExecSimpleQuery`, `Err`, `Close`). |

### Logger

`NZLogger` has the methods `Debugf`, `Debugln`, `Infof`, `Infoln`, `Fatalf`, `Fatalln` and `Initialize(logLevel, logPath, additionalLogFile string) error`. `Init()` creates the default handlers. `Initialize` sets the logger of the whole process. Connections do not call it: they read `logLevel`, `logPath` and `additionalLogFile` from the connection string.

### Low-level protocol items

The package also exports the helpers of the wire protocol that upstream exported: `CTable_FieldAt`, `CTable_i_fixedFieldPtr`, `CTable_i_varFieldPtr`, `CTable_i_fieldType`, `CTable_i_fieldSize`, `CTable_i_fieldPrecision`, `CTable_i_fieldScale`, `CTable_i_fieldNumericDigit32Count`, `GOLANG_numeric_load_var`, `EncodeTimeOnly`, `EncodeTimeSpan`, `IntervalToText`, the types `DbosTupleDesc`, `NumericVar`, `TNumericData`, `TNumericDigit`, `TimeTzADT`, `Interval`, `DATE_STRUCT`, `TIME_STRUCT`, `TIMESTAMP_STRUCT`, `HsVersion`, `HSV2Msg`, and the constants `EXTAB_SOCK_*`, `PGRES_*`, `NzType*`, `CONN_*` and `NUMERIC_*`. Application code does not need them.

## Changes from IBM nzgo

Compared with IBM nzgo at fork point `8c25d58` (tag v12.0.12). Rows are verified against `git show 8c25d58:<file>` and `go doc -all` of both trees.

| Kind | Item | IBM nzgo | This build |
|---|---|---|---|
| CHANGED | Module path and package name | `github.com/IBM/nzgo/v12`, package `nzgo` | `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12`, package `smartwire` |
| CHANGED | `database/sql` driver name | `sql.Register("nzgo", ...)` | `sql.Register("smartwire", ...)` |
| CHANGED | Go version in `go.mod` | `go 1.15` | `go 1.26.0` |
| CHANGED | Default `port` | `5432` | `5480` |
| CHANGED | Unknown connection key | Sent to the server in the startup message | Error before any network I/O (`NewConnector` and `Connect`) |
| CHANGED | `securityLevel`, `port`, `connect_timeout`, `extra_float_digits` values | Not checked | Checked before any network I/O; `securityLevel` must be 0 to 3 |
| CHANGED | `sslmode` `require`, `verify-ca`, `verify-full` with `securityLevel` 0 | `sslmode` set only how a negotiated TLS session was verified; it did not demand TLS, so the session could stay cleartext | Demands TLS (`securityLevel` then acts as 2); `securityLevel=1` is an error |
| CHANGED | Client type that a connection announces | `NPSCLIENT_TYPE_GOLANG` (12) | `NPSCLIENT_TYPE_ODBC` (2); `NZGO_CLIENT_TYPE=golang` restores 12 |
| CHANGED | `logLevel`, `logPath`, `additionalLogFile` | Each connection called `Initialize` and reset the process-wide logger | The first connection that sets `logLevel` wins; a different later setting is an error; `additionalLogPath` is read as an alias |
| CHANGED | `NZLogger` methods (`Debugf`, `Debugln`, `Infof`, `Infoln`, `Fatalf`, `Fatalln`) | Value receiver | Pointer receiver |
| CHANGED | `BeginTx` with `ReadOnly: true` | Ignored (`BEGIN` only) | `SET TRANSACTION READ ONLY` after `BEGIN`; error and rollback if refused |
| CHANGED | `?` parameters | `fmt.Sprintf("'%s'", arg)`: no quote escaping; `nil`, `bool`, `time.Time` failed | Single quotes doubled; `nil`, `bool`, `time.Time` accepted |
| CHANGED | Table column `DATE`, `TIME`, `TIMESTAMP` | `string` | `time.Time` |
| CHANGED | Table column `TIMETZ` | `string` | `time.Time` |
| CHANGED | Table column `DOUBLE PRECISION` | `string` (`%.15g`) | `float64` |
| CHANGED | Table column `FLOAT4` | `float32` | `float64` |
| CHANGED | Table column `INTEGER`, `SMALLINT`, `BYTEINT` | `int32`, `int16`, `int8` | `int64` |
| CHANGED | Table column `BOOLEAN` | `byte` | `bool` |
| CHANGED | Table column `CHAR`, `VARCHAR` text | Invalid UTF-8 for LATIN9 characters | Decoded as LATIN9 |
| CHANGED | Row decode speed | A disabled log level still ran a `runtime.Caller` lookup and formatted a Debug line for every field of every row | The level is checked first. Measured on a real NPS 7.2 appliance, 1,500,160 rows of 10 types, median of 3 runs: `SELECT *` 123.4 s to 9.4 s wall (126 s to 8.1 s CPU), `SELECT id` 17.6 s to 6.7 s wall |
| NEW | Connection keys | None | `localdatadir`, `unloadoverwrite`, `unloadtimestamp`, `tcp_keepalive`, `tcp_keepalive_idle`, `tcp_keepalive_interval`, `tcp_keepalive_count`, `require_forward_secrecy`, `char_varchar_encoding`, `json_encoding` |
| NEW | `Connector.SetNoticeHandler()`, `NoticeReader` | None | Server notices |
| NEW | `Error.SQLState()`, `Error.Is()` | None | SQLSTATE from `error-rules.json`; `errors.Is(err, ErrInFailedTransaction)` |
| NEW | `BatchError` | None | Error of a multi-statement `Exec` that failed part way |
| NEW | `SecurityWarnings` | None | Logger of security warnings |
| NEW | `AnnouncedClientType`, `NPSCLIENT_TYPE_ODBC`, `SmartVersion` | None | See above |
| NEW | Connection methods `IsValid()`, `ResetSession()` | None | `driver.Validator` and `driver.SessionResetter` |
| NEW | Package `catalog` | None | Catalog lists and DDL text from the shared file `catalog-queries.json` (see "Catalog and DDL") |
| NEW | `catalog` functions `TableSizes`, `Sessions`, `RunningQueries`, `QueryHistory`, `Users`, `Groups`, `GroupMembers`, `Functions`, `Aggregates`, `Objects`, `ExternalTable`, `ExternalTableDDL`, `ExportDDL` | None | See "Catalog and DDL" |
| CHANGED | `catalog` named functions | A name was taken as NPS stores it | A plain name and a plain `LIKE` pattern fold to the `identifier_case` of the server; `"quoted"` keeps its case (see "Catalog and DDL", Names). `Query` does not fold |
| CHANGED | Block comments in the SQL scanners | A nested `/* */` comment was refused | Nested comments count their depth, as NPS reads them: the placeholder scan, the `;` scan of `ExecBatch`, the first-word scan and the `SET DATESTYLE` guard |
| CHANGED | `SET DATESTYLE` guard | `SELECT 1 /* c */; SET DATESTYLE SQL` was not refused | Refused: the guard reads a `;` after a comment |
| NEW | `Transaction(ctx, db, opts, fn)`, `ErrTransactionOpen` | None | One transaction around `fn`: commit on `nil`, rollback on an error or a panic. A failed statement that `fn` swallowed makes the commit an error (`errors.Is(err, ErrInFailedTransaction)`) |
| NEW | `CommandTagReader`, `LastCommandTag(ctx, conn)` | None | The command tag of the last statement, for example `INSERT 0 5` |
| NEW | `Connector.SetOnConnect(fn)` | None | A function that runs on each new connection. A failure, a panic or an open transaction closes the connection and fails the connect |
| REMOVED | `Sock_clear_socket()` method of the connection type (reachable only through an interface assertion) | Present | Gone. No exported package-level name of upstream is removed |

## Licence and attribution

This is a derivative work of IBM/nzgo, used and redistributed under the
**MIT Licence**. The upstream `LICENSE.md` is retained in the source tree
with its copyright notices intact:

```
Copyright (c) 2019 IBM Corp.
Copyright (c) 2011-2013, 'pq' Contributors
Portions Copyright (C) 2011 Blake Mizerany
```

MIT requires that the copyright notice and permission notice travel with
the software, which they do. `README-SMART.md` in the source tree records
what we changed.

The `+smart.N` version suffix marks this as a modified build and keeps it
distinguishable from any upstream release.

We would rather these fixes were upstream than carried here. See the
Netezza community post for the contribution offer.

---

Built and maintained by [Smart Associates](https://smart-associates.biz) -
IBM Netezza engineering since 2003. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
