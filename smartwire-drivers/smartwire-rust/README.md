# smartwire - Smart Associates pure-Rust driver for IBM® Netezza®

Talk to an IBM Netezza (NPS) appliance from Rust with **zero dependencies**:
no ODBC, no C client libraries, no build scripts. The crate implements the
NPS wire protocol directly over a `TcpStream` - including the handshake
hashes - so it builds fully offline and links into static (musl) binaries
that run in scratch containers.

Verified live against both appliance generations: classic **NPS 7.2** (MD5
auth) and current **NPS 11.2** (SHA-256 auth), from the same code path.

## Quick start

The package name on crates.io is `smartwire`. The library name, which you
import in Rust, is `smartwire_rs`.

```bash
cargo add smartwire
```

The source is in the folder `smartwire-drivers/smartwire-rust` of the
repository <https://github.com/smart-associates/smartwire>. A checkout of
the repository works as a path dependency:

```toml
[dependencies]
smartwire = { path = "/path/to/smartwire-drivers/smartwire-rust" }
```

```rust
use smartwire_rs::{Connection, ConnectOpts, Value};

let mut conn = Connection::connect(&ConnectOpts::new(
    "nps-host", "DEVELOPMENT", "admin", "password"))?;

// Query - values are Option<String> (None = SQL NULL)
let rows = conn.query("SELECT id, name FROM customers")?.unwrap();
for row in &rows.rows {
    println!("{:?} {:?}", row[0], row[1]);
}

// Injection-safe parameters
let rows = conn.query_params(
    "SELECT * FROM customers WHERE name = ?",
    &[Value::Text("O'Brien".into())])?.unwrap();

// DDL/DML - returns the affected-row count. For SQL text with several
// statements it is the TOTAL of the INSERT, UPDATE and DELETE statements
// (3 inserted + 2 updated + a SELECT gives 5); a text with none of them
// gives the count of the last statement (#635). `last_update_count` has
// the same value; every `StatementResult` of query_all() has its own count.
let n = conn.execute("UPDATE customers SET active = false WHERE id = 42")?;
```

## Transactions, notices and multi-statement SQL (#158)

```rust
// Transactions: the guard rolls back when it is dropped without commit().
let mut tx = conn.transaction()?;
tx.execute("INSERT INTO t VALUES (1)")?;
tx.commit()?;
// Or: conn.begin()?; ...; conn.commit()?; / conn.rollback()?;

// EXPLAIN and SHOW answer with notices.
conn.query("EXPLAIN SELECT 1")?;
for n in conn.notices() { println!("{n}"); }

// Every result of multi-statement SQL, in order.
for r in conn.query_all("INSERT INTO t VALUES (2); SELECT * FROM t")? {
    println!("{} {} {:?}", r.tag, r.update_count, r.rows.map(|x| x.rows.len()));
}
```

- After an error inside a transaction, NPS ignores every later statement and
  turns COMMIT into a rollback. The driver follows the state from the command
  tags. It refuses every statement except ROLLBACK with SQLSTATE `25P02` and
  sends nothing. A COMMIT (the API or SQL text) of a failed transaction sends
  ROLLBACK and fails with `40000`. Read the code with `Error::sqlstate()`.
- A COMMIT (the API, or COMMIT and COMMIT WORK as SQL text) also fails with
  `40000` "rolled back, not committed" when the server answers it with the
  tag ROLLBACK, or with the notice "transaction is aborted, COMMIT ignored"
  (NPS 7.2 and 11.2 send this notice when the server aborted the
  transaction). The error keeps the notice text.
- When the connection is lost during COMMIT, before its answer arrives, the
  error is `08007` "commit outcome unknown": the COMMIT may have landed.
  Check the data before you run the transaction again. The driver sends no
  ROLLBACK on the dead socket. When the COMMIT tag arrived before the loss,
  the server committed and the call succeeds.
- `query()` returns one result set. For SQL that gives more than one, it
  fails and names `query_all()`. The driver can count the result sets only
  after the server ran the SQL, so the statements DID run. Read their
  results with `take_partial_results()`.
- After an error in statement k, `take_partial_results()` gives the results
  of the statements before it.
- Measured on NPS 7.2 and 11.2: the server stops at the first failed
  statement and runs none after it. Outside a transaction, each statement
  commits on its own: `INSERT ...; SELECT 1/0` keeps the row. Inside a
  transaction, the error fails it, and the rollback drops the changes.
- `notices()` holds the notices of the last call, for all its statements, at
  most 100 notices and 1 MiB. The oldest drop first.
- Empty or blank SQL, and SQL with a NUL byte, fail on the client and send
  nothing. They do not fail an open transaction.
- An error before the end of the server answer (an I/O error, an unknown
  message, a server cancel) closes the connection. The server then rolls
  back an open transaction.

## Streaming rows (#816)

`query()` reads the whole result into memory. `query_iter()` reads the rows
from the socket one at a time, as you iterate, so memory stays flat for any
count of rows. Measured on NPS 11.2 with 1,000,000 one-column rows: `query()`
raised the peak memory by about 86 MB; `query_iter()` did not raise it.

```rust
let mut rows = conn.query_iter("SELECT id, name FROM big_table")?;
println!("{} columns", rows.columns().len());
for row in rows.by_ref().take(10) {
    let row = row?;               // Vec<Option<String>>, None = SQL NULL
    println!("{:?}", row[0]);
}
rows.finish()?;                   // or drop(rows)
```

- The iterator borrows the connection mutably. The compiler refuses a second
  statement on the connection while the iterator lives.
- A server error ends the iteration with an `Err` item. Then the iterator
  gives `None`, and the connection stays usable.
- A drop (or `finish()`) before the last row reads the rest of the answer and
  drops it. The driver never closes the socket in the middle of an answer:
  on NPS 7.2 that restarts the system (#188). To stop a long answer fast,
  call `rows.cancel_handle()` and `cancel()` before the drop.
- An early end never sends a cancel. The driver only reads the rest.
- `ConnectOpts::drain_timeout` (default 60 s; `Connection::set_drain_timeout`
  changes it) limits that read. The limit starts again at each message from
  the server, so a slow but live answer does not fail. When the server sends
  nothing for this time, the driver closes the connection with an error. The
  server may still run the statement, and it rolls back an open transaction.
- `finish()` gives the outcome of the rest of the answer. A drop cannot.
- The iterator streams ONE result set. SQL with two or more gives an error
  item after the rows of the first. All statements ran. Use `query_all()`.
- The query timeout counts only the time that the driver waits for the
  server (#822). The clock stops while your code holds a row, so a slow
  consumer gets every row. A server that stalls still times out.

## SQLSTATE of an error (#817)

`Error::sqlstate()` gives the SQLSTATE, and `Error::message()` gives the text.
NPS sends no SQLSTATE, so the driver maps the server text with the rows of
`src/error-rules.json`. That file is the same table as the sync Python driver
(#337), and a test fails when the two differ. For example, "relation does not
exist" gives `42P01` and "Divide by 0" gives `22012`. A text that no row
matches gives `None`. The text stays exactly as the server sent it: the code
is not added to it. Driver codes (for example `[25P02] ...`) stay in the text,
as before.

**Breaking change in 0.2.9:** `Error` was the tuple struct `Error(pub String)`.
It is now a struct with private fields. Replace `Error(text)` with
`Error::new(text)`, and `e.0` with `e.message()` (or `e.to_string()`).
`Display` prints the same text as before.

## BOOLEAN with no FROM (#670)

A query with no FROM clause gives BOOLEAN as `"true"` or `"false"`, as the
table path does. VARBINARY is the text `X'00FF'` on both paths (#482); read
the bytes with `Rows::get_bytes`.

## CHAR and VARCHAR encoding (#947)

NPS sends CHAR, VARCHAR and VARFIXEDCHAR values of a table in the character
set of the database, with no conversion. `ConnectOpts::char_varchar_encoding`
selects the decoder. Set it to the character set of the database.

| Value (case-insensitive) | Decoder |
|---|---|
| `latin9` (default), `latin-9`, `iso-8859-15` | ISO 8859-15 |
| `latin1`, `latin`, `iso-8859-1` | ISO 8859-1 |
| `utf8`, `utf-8` | UTF-8, strict |

- NCHAR and NVARCHAR are always UTF-8. JSON, JSONB and JSONPATH have their own rule: see [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063).
- `Connection::connect` refuses any other value before any network I/O.
- With `utf8`, a value that is not valid UTF-8 fails the call with SQLSTATE
  `22021`. The error names the column. The driver never gives NULL, an empty
  string or a replacement character for it. The driver reads the answer to
  its end, so the connection stays usable. `take_partial_results()` holds
  only the results before the failed result set.
- In a `query_iter()` stream, the rows before the bad value come back, then
  the error.

```rust
let mut opts = ConnectOpts::new("nps-host", "DEVELOPMENT", "admin", "password");
opts.char_varchar_encoding = "utf8".into();
let mut conn = Connection::connect(&opts)?;
```

## JSON, JSONB and JSONPATH encoding (#1063)

NPS 11.2 has no fixed wire encoding for JSON, JSONB and JSONPATH values. Measured in a LATIN9 database: when every character of a value exists in LATIN9, the server sends LATIN9 bytes (`é` is `e9`). When one character does not exist in LATIN9, the server sends the UTF-8 bytes of the whole value. `ConnectOpts::json_encoding` selects the decoder. The rule is the same for a table column and for an expression with no FROM.

| Value (case-insensitive) | Decoder |
|---|---|
| `auto` (default) | UTF-8. When the bytes are not valid UTF-8: LATIN9. It never fails. |
| `utf8`, `utf-8` | UTF-8, strict. A value that is not valid UTF-8 fails the call with SQLSTATE `22021`. |
| `latin9`, `latin-9`, `iso-8859-15` | ISO 8859-15 for every value. |

- Limit of the server: a LATIN9 value whose bytes are also valid UTF-8 reads as the UTF-8 text with `auto`. Example: the stored text `Ã©` has the bytes `c3 a9` and reads as `é`. The bytes cannot show this case. Use `latin9` if your data holds such values and no character outside LATIN9.
- `Connection::connect` refuses any other value before any network I/O.
- A `22021` error never fails an open transaction.
- NPS 7.2 has no JSON types.

```rust
let mut opts = ConnectOpts::new("nps-host", "DEVELOPMENT", "admin", "password");
opts.json_encoding = "utf8".into();
```

## Catalog and DDL (#1013)

`Connection::catalog()` gives the catalog API. Every catalog query and every DDL rule comes from the shared file `catalog-queries.json`, which the crate embeds. The driver holds no catalog SQL in its code.

```rust
let mut cat = conn.catalog();
for t in cat.tables(None, Some("ADMIN"), None)?.iter() {
    println!("{:?} {:?}", t.get("schema"), t.get("tablename"));
}
let cols = cat.columns(None, "ADMIN", "CUSTOMERS")?;      // attname, format_type, attnotnull, coldefault ...
let keys = cat.keys(None, "ADMIN", "CUSTOMERS")?;         // primary, unique, foreign, referencing
for statement in cat.ddl_table(None, "ADMIN", "CUSTOMERS")? {
    println!("{statement}");
}
```

| Method of `Catalog` | Result |
|---|---|
| `nps_version()` | The version numbers of the server, for example `[11, 2, 1, 10]`. |
| `databases(pattern)` | The databases. |
| `schemas(database, schema_pattern)` | The schemas. |
| `tables(database, schema_pattern, table_pattern)` | The tables of every table type. |
| `views(database, schema_pattern, view_pattern)` | The views. |
| `columns(database, schema, relation)` | The columns of one table or view. |
| `procedures(database, schema_pattern, procedure_pattern)` | The stored procedures. |
| `synonyms(database, schema_pattern, synonym_pattern)` | The synonyms. |
| `sequences(database, schema_pattern, sequence_pattern)` | The sequences. |
| `keys(database, schema, relation)` | `Keys`: the primary key, the unique keys, the foreign keys, and the foreign keys that refer to the table. |
| `ddl_table`, `ddl_view`, `ddl_procedure`, `ddl_synonym`, `ddl_sequence` | The CREATE statements of one object, and its COMMENT statements, each with its terminator. |
| `ddl(kind, params)` | The same for a rule of the file, by name. |
| `ddl_external_table(database, schema, table)` | The CREATE EXTERNAL TABLE statement and the table comment. It refuses a fixed-length or compressed table, and one with an option that the rule does not render. |
| `table_sizes(database, schema_pattern, table_pattern, include_system)` | `allocated_bytes`, `used_bytes` and `skew` of each table. NULL means "no storage". |
| `sessions(user_pattern, database_pattern)` | The sessions. Without the ADMIN privilege the list is short: that is valid. |
| `running_queries()` | The queries that run now. An empty list is valid. |
| `query_history(user_pattern, database_pattern)` | The recent queries, newest first. |
| `users(pattern)`, `groups(pattern)`, `group_members(group_pattern, user_pattern)` | The users, the groups and their members. |
| `functions(database, schema_pattern, function_pattern, include_system)`, `aggregates(...)` | The user-defined functions and aggregates, one row for each signature. |
| `objects(database, schema_pattern, object_pattern, objtype_pattern, include_system)` | A search across all object types. |
| `plain_views(database, schema_pattern, view_pattern)` | The plain views only (no materialized, system or management view). |
| `external_table(database, schema, relation)` | The options of one external table. No such table is an error. |
| `export_ddl(schema, database, objects)` | The DDL of one schema, in the order of the file. See below. |
| `query(key, params)` | Any query of the file, by key, for example `distribution_columns`. |
| `query_all_databases(key, params)` | A list query for all databases. When NPS refuses the cross-database view, the driver reads each database in turn. |

- `database: None` reads the current database. A pattern is a LIKE pattern; `None` matches every name. `_` and `%` are wildcards: use `catalog::escape_like(name)` to match a name as such.
- A plain name folds like an unquoted name in SQL. The driver reads the `identifier_case` of the server once for each connection and folds each plain name and each plain LIKE pattern: `admin` finds `ADMIN` on a default NPS system. A name in double quotes keeps its case, and `""` inside is one quote: `"\"admin\""` is the lower-case schema `admin`. A name with an incomplete quote is an error, and so is an unknown `identifier_case`. The fold works on each character alone and keeps a character that has no one-character form: `icx_straße` finds `ICX_STRAßE`. `query(key, params)` does not fold: it takes the name as NPS stores it. `catalog::fold_name(case, name)` is the one fold function of the crate; `Catalog::fold(name)` calls it with the case of the connection.
- A value is a bound parameter. A database, schema or sequence name that becomes an identifier is quoted, with `"` doubled. An empty identifier and a NUL byte are refused before anything is sent.
- The rows are `CatalogRows`. The column names are those of the `columns` list of the query in the file. `row.get("name")` gives `None` for SQL NULL.
- `keys` of a table that does not exist is an error (`no such object`); a table with no key gives empty lists.
- A failed read is an error, never an empty list. A lookup of one object that finds no row is an error (`no such object`). A list with no match is an empty list.
- `ddl_table` renders a permanent table: columns, types, NOT NULL, DEFAULT, constraints, `DISTRIBUTE ON` and `ORGANIZE ON`. It refuses an external table and a temporary table.
- NPS keeps the text of a procedure signature as the CREATE statement wrote it. The rendered DDL quotes the name, so the `proceduresignature` column of a recreated procedure holds the quotes.

### Catalog lists and DDL export

```rust
let mut cat = conn.catalog();
let big = cat.table_sizes(None, Some("ADMIN"), None, false)?;   // allocated_bytes, used_bytes, skew
let who = cat.sessions(None, None)?;                           // a user without ADMIN sees few rows
let ext = cat.ddl_external_table(None, "ADMIN", "SALES_EXT")?;
let all = cat.export_ddl("ADMIN", None, None)?;                // every kind, in order
let some = cat.export_ddl("ADMIN", None, Some(&["table", "view"]))?;
```

- `export_ddl` exports six kinds: sequence, table, external_table, view, procedure and synonym. The order is the `ddl.export` order of the shared file. It does not export functions, aggregates, libraries or materialized views, and a schema that holds them is not an error.
- A plain schema name folds (`export_ddl("admin", ...)` exports `ADMIN`). The quoted form `"\"admin\""` names the lower-case schema: when it does not exist, the call returns an error, not an empty list. An existing schema with no object of the six kinds gives an empty list.
- `objects` limits the kinds. Case does not matter. An empty list and an unknown kind are errors.
- A rule that refuses a listed object, or a listed object that is gone, is an error that names the object. The call never returns a partial export.
- `include_system: true` also lists the system objects.

**Review the DDL of objects that another user owns.** A column default, a
view definition, a type text and a procedure body come from the catalog as
text that the owner of the object wrote. The driver refuses an object when
such a value could end its place in the DDL text: a `;` outside literals, a
literal, quoted name or comment with no end, a `--` comment that runs to the
end of the value, a NUL byte, or the text `END_PROC` inside a procedure body.
Block comments nest on NPS, so the driver counts the depth in every SQL
scanner (the catalog check, `?` binding, the guards for COMMIT and SET
DATESTYLE, and the pool). The error message contains `catalog::UNSAFE_DDL`. These
checks do not make the DDL safe to run. A default expression, a view query
and a procedure body still run with your rights when you run the DDL or use
the object. Read the DDL of an object that you do not own before you run it.

### Small API: status message, on_connect, transaction

```rust
// The command tag of the last statement.
conn.execute("INSERT INTO t VALUES (1)")?;
assert_eq!(conn.status_message(), Some("INSERT 0 1"));

// Run a function on each new connection, after the login.
let opts = ConnectOpts::new("host", "db", "user", "pw")
    .with_on_connect(|c| { c.execute("SET TIME ZONE 'UTC'")?; Ok(()) });
```

- `status_message()` is the tag of the last completed statement. It is `None` before the first statement and after a failed one.
- `with_on_connect` runs the function after the login and the session settings, before `connect` returns. A pool runs it for each connection that it opens. When the function fails, the driver closes the connection and `connect` returns the error. When it leaves a transaction open, the driver rolls it back, closes the connection and returns `25001`. Its statements are the base session: they do not make the connection "changed" for a pool.
- `transaction()` returns a guard. A nested call fails (`25001`), and so does a call in a failed transaction (`25P02`). While the guard lives, SQL text with COMMIT, ROLLBACK, END or ABORT is refused and nothing is sent: use `Transaction::commit` and `Transaction::rollback`. A commit of a failed transaction rolls back and returns `40000`. A dropped guard rolls back.
- Not added, because the language or the crate has them: `callproc` (run `CALL name(?)` with `execute_params`), `rownumber` (use the iterator, `enumerate()`), and `pool.stats()` (the pools of `r2d2`, `bb8` and `deadpool` have `state()` or `status()`).

## Connection pool (#1014)

The feature `r2d2` adds `pool::R2d2Manager` for the `r2d2` pool:

```rust
use smartwire_rs::{ConnectOpts, pool::R2d2Manager};
let pool = r2d2::Pool::builder().max_size(8)
    .build(R2d2Manager::new(ConnectOpts::new("nps-host", "DEV", "admin", "pw")))?;
let mut conn = pool.get()?;
conn.query("SELECT 1")?;
```

A pooled session goes to the next borrower only when it is the session that a new connect gives:

1. At checkin the driver rolls back an open transaction. When the ROLLBACK fails, the driver closes the connection.
2. A session that a statement can have changed is discarded, not reused. The check is an allowlist and it fails closed: `SET`, `RESET`, `ALTER SESSION`, `CALL`, `EXEC`, `EXECUTE`, `CREATE TEMP TABLE`, `SELECT ... INTO TEMP`, an unknown keyword and text that the driver cannot read all mark the session. `pool::changes_session(sql)` is the check.
3. The driver cannot see a change inside a procedure that a SELECT calls. Call `conn.mark_session_dirty()` after such a statement.
4. The query timeout and the drain timeout go back to the values of the connect.
5. At checkout the pool runs `Connection::ping()` (r2d2 `test_on_check_out`, on by default).

For another pool library, call `Connection::recycle()` at checkin and discard the connection when it gives an error.

## Session settings (#980)

The driver applies NPS session settings (time zone, client name, priority, optimizer switches, query timeout and more) to every new connection. The settings come from the shared catalog `session-settings.json`, which the crate embeds. The contract is `docs/session-settings.md` in the repository. The driver reads four sources. A higher source replaces the value of a lower source, setting by setting:

1. The machine file `/etc/smartwire/session.conf`. It must be owned by root.
2. The user file `~/.smartwire/session.conf`. It must be owned by you or by root.
3. The environment variables `SMARTWIRE_SESSION_<NAME>`, for example `SMARTWIRE_SESSION_TIME_ZONE=Europe/Warsaw`.
4. `ConnectOpts::session`.

```rust
let mut opts = ConnectOpts::new("nps-host", "DEVELOPMENT", "admin", "password");
opts.session = vec![("time_zone".into(), "Europe/Warsaw".into()),
                    ("client_application_name".into(), "Finance ETL".into()),
                    ("query_timeout".into(), "600".into())];
let mut conn = Connection::connect(&opts)?;
```

The files are INI files with a `[default]` section and an optional `[host:port/database]` section, which wins over `[default]`. The driver refuses a file that is a symbolic link, that is group-writable or world-writable, or that has the wrong owner. `SMARTWIRE_SESSION_MACHINE_FILE` and `SMARTWIRE_SESSION_USER_FILE` replace the two paths; an empty value switches that file off. `SMARTWIRE_SESSION_CATALOG` names a site catalog that can switch a row off or add a `SET` row.

`connect()` checks every name and value of every source before it opens the socket. An unknown name, a value out of range, an offset as a time zone, or a bad file is an error, and no connection opens. After the login, the driver runs one `SET` statement for each setting, in the `rule_order` of the catalog. If a statement fails, `connect()` closes the connection and the error names the setting, the server text and the source. `query_timeout` (seconds, 0 = no limit) becomes the default of `set_query_timeout()`. A query timeout with no cancel key from the server fails each statement before the driver sends it.

On Windows the driver cannot check the file security without a dependency, so it refuses a machine file, user file or site catalog that exists. Use the environment variables or `ConnectOpts::session` there.

## Bulk load: `load_rows`, `load_maps` and `load_csv`

`load_rows`, `load_maps` and `load_csv` load many rows through ONE external-table statement: `INSERT INTO t SELECT * FROM EXTERNAL '<file>' (...) USING (REMOTESOURCE 'odbc' ...)`. The driver writes the rows to a private temporary file and serves it to NPS. The same call works on NPS 7.2 and NPS 11.2.

```rust
use smartwire_rs::{CsvFormat, LoadOptions, Value};

let rows = vec![
    vec![Value::Int(1), Value::Text("Café".into()), Value::Float(9.5)],
    vec![Value::Int(2), Value::Null, Value::Float(12.25)],
];
let res = conn.load_rows("orders", &rows, &LoadOptions::new().columns(["ID", "NAME", "PRICE"]))?;
println!("{} {} {} {}", res.sent, res.inserted, res.rejected, res.created);   // 2 2 0 true

let res = conn.load_csv("orders", "/data/orders.csv", &CsvFormat::default(),
                        &LoadOptions::new().max_errors(10))?;
for bad in &res.bad_rows {      // the rows that the server left out
    println!("{bad:?}");
}
```

| Argument | Default | Meaning |
|---|---|---|
| `table`, `LoadOptions::schema` | the current schema | The target. Names follow the SQL identifier rules: a plain name folds to the server's identifier case with `catalog::fold_name` (upper case on default NPS), so `"orders"` loads `ORDERS`. A name in double quotes, for example `"\"orders\""`, keeps its case; `""` inside it is one double quote. Column names, map keys and CSV header names follow the same rule. Before any statement, the load refuses an empty quoted name (`"\"\""`), a plain name with a double quote inside, a quoted name that is not complete, a plain name with a `.` (`"sales.orders"`: give the schema in `LoadOptions::schema`, or write `"\"a.b\""` when the `.` is part of the name), and two names that are one column (`a,a`, or `a` and `A`). |
| `rows` (`load_rows`) | required | A slice of rows. Each row is a `Vec<Value>` or a `[Value; N]`. |
| `rows` (`load_maps`) | required | A slice of `(name, Value)` lists. Every row must have exactly the keys of the first row. |
| `path` (`load_csv`) | required | A UTF-8 CSV file. `CsvFormat { header: true, delimiter: ',', quote: Some('"') }` is the default. With `header`, the first record gives the column names. |
| `LoadOptions::columns` | none | Names, or `(name, type)` pairs. A pair gives the type of a new column. |
| `LoadOptions::create` | `Create::IfMissing` | `Create::IfMissing` creates a missing table. `Create::Never` fails (`42P01`) when the table does not exist. |
| `LoadOptions::max_errors` | `0` | The number of bad rows that the load may leave out. `0`: one bad row fails the whole load and nothing is inserted. |

The result is a `LoadResult` with `table` (the quoted `"SCHEMA"."TABLE"`), `sent`, `inserted`, `rejected` (`sent - inserted`), `created` and `bad_rows`.

- `inserted` comes from the command tag of the INSERT, never from the count of rows sent. A row is never dropped in silence: each left-out row is in `rejected`, and the driver writes a WARNING (stderr, the `log` crate and `notices()`).
- More bad rows than `max_errors` fail the call with SQLSTATE `22000`. `Error::bad_rows()` lists the rows that the server logged, with the row number, the CSV line, the column, its type and the reason. Another server error (for example a cancel, `57014`) keeps its own text and SQLSTATE, and `bad_rows()` gives the rows that the server logged before it. A server log that the driver cannot read gives a WARNING with the I/O error.
- The load runs in your transaction. In a transaction that you opened with `begin()` or `transaction()`, the load never commits. With no open transaction, the load runs CREATE TABLE and the INSERT in one transaction of its own. A table that the load created does not stay after a failed load. In your transaction, after a server error, `rollback()` removes it.
- An existing table decides the types. For a new table the type of each column comes from the type rules in `bulk-load.json`: integers are `BIGINT` (or `NUMERIC(p,0)` above the `BIGINT` limit), `Numeric` values are `NUMERIC(p,s)`, floats are `DOUBLE PRECISION`, text is `NVARCHAR(n)`, bytes are `VARBINARY(n)`. The load reads every value before it decides. The table is `DISTRIBUTE ON RANDOM`.
- `load_csv` reads an unquoted empty field as NULL and a quoted empty field (`""`) as the empty string. It removes a UTF-8 BOM and skips empty lines. A bad row names its CSV line.
- A value that the target column cannot hold fails the call before the load starts, and the error names the row and the column. Examples: a character that LATIN9 cannot hold in a `VARCHAR` column, a NUL character, and infinity for a `REAL` column (NPS stores 0.0 in silence). `TimeTz` and `Interval` values are refused.
- The temporary directory (mode 0700) and file (mode 0600) are deleted in every case; a failed delete writes a WARNING. With `ConnectOpts::local_data_dir` set, they are inside that directory. On Windows the SQL text names the plain path (`C:\...`), never the `\\?\` form. During the load statement the driver serves exactly that file and refuses every other file that the server names. The server may write its log files only into that directory, and an unload request in the statement is refused.
- `VARCHAR` and `CHAR` values go as LATIN9; `NVARCHAR`, `NCHAR`, `JSON`, `JSONB` and `JSONPATH` values go as UTF-8.
- A load with no row into a new table needs the type of each column in `columns`: no value can choose it.
- `AsyncConnection` (feature `tokio`) has the same three calls. Like every other async call, each one runs the sync call on the thread of the connection.

Every rule is data: the file `src/bulk-load.json`, a byte-equal copy of `smartwire-drivers/bulk-load.json`, built into the crate. It holds the SQL text, the USING options, the type rules, the CSV text rules and the escape rule. A changed row changes the behaviour with no code change.

The escape rule, proven live on NPS 7.2 and NPS 11.2: the delimiter is `|`, the escape character is `\`, and NULL is the bare marker `\N`. The writer puts `\` before `\`, `|`, CR and LF. So the empty string, the text `\N`, the text `NULL`, a backslash, the delimiter, CR and LF all load as the same text.

## API reference

The package is `smartwire`. The library you import is `smartwire_rs`. Everything below is exported from the crate root: `Connection`, `ConnectOpts`, `Value`, `Rows`, `Row`, `FromSql`, `ColumnIndex`, `Numeric`, `Date`, `Time`, `Timestamp`, `TimeTz`, `Interval`, the `params!` macro, `CLIENT_VERSION`, `Column`, `StatementResult`, `QueryIter`, `Transaction`, `TlsInfo`, `CancelHandle`, `Error`, `Result`, `MAX_NOTICES`, `MAX_NOTICE_BYTES` and `DEFAULT_DRAIN_TIMEOUT`. The source is `src/conn.rs` and `src/cancel.rs`. For the behaviour of each area, see the linked sections of this README.

The default build has no dependency. Each cargo feature is off by default:

| Feature | What it adds | Dependency |
|---|---|---|
| `tls` | TLS (`security_level` 2 or 3). Without it, such a connect fails with an error and does not downgrade. | the system OpenSSL |
| `r2d2` | `pool::R2d2Manager`, a pool of sync connections. See [Connection pool](#connection-pool-1014). | `r2d2` |
| `log` | One DEBUG line for each applied session setting, through the `log` facade. | `log` |
| `tokio`, `bb8`, `deadpool` | `AsyncConnection`, `RowStream` and two async pool adapters. They run the sync client on one thread per connection. They are extras: the sync client is the supported interface. | `tokio` (channels only), `futures-core`, `bb8`, `deadpool` |

### ConnectOpts

`ConnectOpts` has public fields. Build it with a constructor, then change fields, or use struct update syntax with `..Default::default()`.

| Constructor | Purpose |
|---|---|
| `ConnectOpts::new(host: &str, database: &str, user: &str, password: &str) -> ConnectOpts` | Password login with every default in the table below. |
| `ConnectOpts::new_kerberos(host: &str, database: &str, user: &str) -> ConnectOpts` | Same defaults, with `kerberos = true` and an empty password. `host` must be the fully qualified name in the appliance keytab. |
| `ConnectOpts::default()` | Same as `new("", "", "", "")`. |

| Field | Type | Default | Meaning |
|---|---|---|---|
| `host` | `String` | from constructor | Appliance host name. |
| `port` | `u16` | `5480` | TCP port. |
| `database` | `String` | from constructor | Database name. |
| `user` | `String` | from constructor | User name. |
| `password` | `String` | from constructor | Password. Empty for Kerberos. |
| `security_level` | `i32` | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. Any other value is refused before any network I/O. |
| `ssl_verify` | `String` | `"none"` | `"none"` encrypts and does not verify. `"ca"` validates the chain against `ssl_root_cert` or the system store. `"full"` adds a host name check. Any other value is an error. |
| `ssl_root_cert` | `Option<String>` | `None` | PEM file with the appliance certificate or its CA. Setting it implies `"ca"`. |
| `local_data_dir` | `Option<String>` | `None` (no limit) | The driver refuses an external-table path outside this directory. |
| `unload_overwrite` | `bool` | `false` | `true` lets an unload replace an existing client file. |
| `unload_timestamp` | `bool` | `false` | `true` writes `NAME.YYYYMMDD-HHMMSS` when the name is taken. `unload_overwrite` wins when both are set. |
| `kerberos` | `bool` | `false` (`true` from `new_kerberos`) | Authenticate with the ticket cache (`KRB5CCNAME`) and not a password. |
| `require_forward_secrecy` | `bool` | `false` | Refuse a TLS session without forward secrecy, before any login message. Needs the `tls` feature. |
| `tcp_keepalive` | `bool` | `true` | TCP keepalive on the query socket. |
| `tcp_keepalive_idle` | `u32` | `60` | Idle seconds before the first probe. Valid 1 to 32767. |
| `tcp_keepalive_interval` | `u32` | `15` | Seconds between probes. Valid 1 to 32767. |
| `tcp_keepalive_count` | `u32` | `4` | Unanswered probes before the OS drops the link. Valid 1 to 127. |
| `drain_timeout` | `std::time::Duration` | `DEFAULT_DRAIN_TIMEOUT` (60 s) | No-data limit while a `query_iter()` stream ends early. Must be greater than 0. |
| `char_varchar_encoding` | `String` | `"latin9"` | Decoder of CHAR, VARCHAR and VARFIXEDCHAR values. See [CHAR and VARCHAR encoding](#char-and-varchar-encoding-947). |
| `json_encoding` | `String` | `"auto"` | Decoder of JSON, JSONB and JSONPATH values. See [JSON encoding](#json-jsonb-and-jsonpath-encoding-1063). |
| `session` | `Vec<(String, String)>` | empty | Session settings of this connection, for example `("time_zone", "Europe/Warsaw")`. See [Session settings](#session-settings-980). |

See [TLS](#tls), [TLS 1.2 floor](#tls-12-floor-179), [TCP keepalive](#tcp-keepalive-257) and [CHAR and VARCHAR encoding](#char-and-varchar-encoding-947).

```rust
let mut opts = ConnectOpts::new("nps-host", "DEVELOPMENT", "admin", "password");
opts.security_level = 3;
opts.ssl_verify = "ca".into();
opts.ssl_root_cert = Some("/etc/smartwire/appliance.pem".into());
opts.require_forward_secrecy = true;
let mut conn = Connection::connect(&opts)?;
```

### Connection

`Connection::connect(opts: &ConnectOpts) -> Result<Connection>` opens the connection. There is no `close()` method: drop the `Connection` to end the session. The fields and methods below are public.

| Item | Returns | Purpose |
|---|---|---|
| `last_update_count` (public field) | `i64` | Affected rows of the last call. For a multi-statement text, the total of the INSERT, UPDATE and DELETE counts. |
| `query(&mut self, sql: &str)` | `Result<Option<Rows>>` | Run SQL. `Some(Rows)` for a statement that returns rows, `None` for DDL and DML. An error when the text gives two or more result sets: use `query_all()`. |
| `query_params(&mut self, sql: &str, params: &[Value])` | `Result<Option<Rows>>` | Run SQL with `?` placeholders. The driver quotes each value on the client. Placeholders in string literals, double-quoted identifiers and comments are not changed. |
| `execute_params(&mut self, sql: &str, params: &[Value])` | `Result<i64>` | `execute` with `?` placeholders (#980). |
| `execute_batch<P: AsRef<[Value]>>(&mut self, sql: &str, param_sets: &[P])` | `Result<Vec<i64>>` | One statement for each parameter set, in one transaction for a DML batch. See [Batch execution](#batch-execution-980). |
| `execute(&mut self, sql: &str)` | `Result<i64>` | Run DDL or DML. Returns the affected rows, `0` when the tag has none. |
| `query_all(&mut self, sql: &str)` | `Result<Vec<StatementResult>>` | One result per statement, in order. When a statement fails, the earlier results are in `take_partial_results()`. |
| `take_partial_results(&mut self)` | `Vec<StatementResult>` | Results of the statements before a failure. Each call takes them out. |
| `query_iter(&mut self, sql: &str)` | `Result<QueryIter<'_>>` | Stream the rows of one statement with flat memory. See [Streaming rows](#streaming-rows-816). |
| `begin(&mut self)` | `Result<()>` | Send `BEGIN`. SQLSTATE `25001` when a transaction is open, `25P02` when it failed. |
| `commit(&mut self)` | `Result<()>` | Commit. SQLSTATE `25000` without a transaction, `40000` when the transaction was rolled back, `08007` when the outcome is unknown. |
| `rollback(&mut self)` | `Result<()>` | Roll back. Does nothing when no transaction is open. |
| `transaction(&mut self)` | `Result<Transaction<'_>>` | Begin and return a guard. |
| `in_transaction(&self)` | `bool` | A transaction is open. |
| `transaction_failed(&self)` | `bool` | A statement failed in the open transaction. Every statement but `ROLLBACK` then fails with `25P02`. |
| `notices(&self)` | `&[String]` | Notices of the last call, oldest first. At most `MAX_NOTICES` (100) notices and `MAX_NOTICE_BYTES` (1 MiB). |
| `tls_info(&self)` | `Option<&TlsInfo>` | The TLS session, or `None` without TLS. |
| `set_query_timeout(&mut self, timeout: Option<Duration>)` | none | Statement timeout. `None` or zero removes it. On timeout the call fails with SQLSTATE `57014` and the connection stays usable. |
| `query_timeout(&self)` | `Option<Duration>` | The current query timeout. |
| `set_drain_timeout(&mut self, d: Duration)` | `Result<()>` | Set the drain timeout. Zero is an error. |
| `drain_timeout(&self)` | `Duration` | The current drain timeout. |
| `char_varchar_encoding(&self)` | `&'static str` | The CHAR and VARCHAR decoder: `"latin9"`, `"latin1"` or `"utf8"`. |
| `json_encoding(&self)` | `&'static str` | The JSON decoder: `"auto"`, `"utf8"` or `"latin9"`. |
| `catalog(&mut self)` | `Catalog<'_>` | The catalog API and the DDL reconstruction. See [Catalog and DDL](#catalog-and-ddl-1013). |
| `recycle(&mut self)` | `Result<()>` | The checkin of a pool: rollback, reset, idle check. An error means: discard the connection. |
| `ping(&mut self)` | `Result<()>` | The health check of a pool checkout: one `SELECT 1` round trip. |
| `session_changed(&self)` | `bool` | True when a statement can have changed the session. |
| `mark_session_dirty(&mut self)` | `()` | Mark the session as changed, so that a pool discards the connection. |
| `is_closed(&self)` | `bool` | True when the connection is closed. |
| `cancel_handle(&self)` | `Option<CancelHandle>` | A handle that cancels the running query from another thread. `None` when the server sent no cancel key. |

`query()` and `execute()` refuse `SET DATESTYLE` before anything is sent, because the driver reads ISO dates only.

See [Transactions, notices and multi-statement SQL](#transactions-notices-and-multi-statement-sql-158) and [Query timeout and cancel](#query-timeout-and-cancel-188).

```rust
let rows = conn.query("SELECT id, name FROM customers")?.unwrap();
for row in &rows.rows { println!("{:?} {:?}", row[0], row[1]); }

let n = conn.execute("DELETE FROM t WHERE id < 10")?;

let mut tx = conn.transaction()?;
tx.execute("INSERT INTO t VALUES (1)")?;
tx.commit()?;                      // a drop without commit rolls back

let all = conn.query_all("SELECT 1; SELECT 2")?;
```

### Value

`Value` is the parameter type of `query_params()`.

| Variant | Rendered as |
|---|---|
| `Value::Null` | `NULL` |
| `Value::Bool(bool)` | `true` or `false` |
| `Value::Int(i64)` | the number |
| `Value::Float(f64)` | a `DOUBLE PRECISION` cast of the shortest text that reads back equal. NaN and infinity are an error. |
| `Value::Text(String)` | a single-quoted string with each quote doubled. A NUL byte is an error. |
| `Value::Numeric(Numeric)` | the exact decimal, for example ` -12.50` (#980) |
| `Value::Date(Date)` | `CAST('2024-02-29' AS DATE)`; a BC date keeps ` BC` |
| `Value::Time(Time)` | `CAST('12:34:56.5' AS TIME)` |
| `Value::Timestamp(Timestamp)` | `CAST('2024-01-02 03:04:05.000006' AS TIMESTAMP)` |
| `Value::TimeTz(TimeTz)` | `CAST('12:00:00-05:30' AS TIME WITH TIME ZONE)` |
| `Value::Interval(Interval)` | `CAST('1 year 2 mons -01:00:00' AS INTERVAL)` |
| `Value::Bytes(Vec<u8>)` | `hex_to_binary('C3A9')` (BINARY and VARBINARY) |

Every variant has a `From` conversion: `bool`, the integer types up to `i64` and `u32`, `f32`, `f64`, `&str`, `String`, `&[u8]`, `Vec<u8>`, the typed values below, and `Option<T>` (`None` is `NULL`). The `params!` macro builds a list: `conn.query_params("SELECT * FROM t WHERE id = ? AND d > ?", params![42, Date::new(2024, 1, 1).unwrap()])`. `execute_params(sql, params)` returns the affected-row count.

### Typed values (#980)

`Rows::get::<T, _>(row, column)` reads one value as `T`, by position or by name. `Rows::iter()` gives each row as a `Row`, and `Row::get::<T, _>(column)` reads from it. Wrap a `QueryIter` item with `Row::new(iter.columns(), &values)`. SQL NULL needs `Option<T>`; a NULL read as `T`, a value that does not fit `T` (for example `128` as `i8`, `1.5` as `i64`) and an unknown column are errors.

| Rust type | NPS types |
|---|---|
| `i8` to `i128`, `u8` to `u64` | BYTEINT, SMALLINT, INTEGER, BIGINT, NUMERIC with scale 0 |
| `f32`, `f64` | REAL, DOUBLE PRECISION (`NaN`, `Infinity`, `-Infinity` included) |
| `Numeric` | NUMERIC, exact: `unscaled()`, `scale()`, `to_string()`, `to_f64()` |
| `bool` | BOOLEAN |
| `String` | every type, as its text |
| `Vec<u8>` | BINARY, VARBINARY |
| `Date`, `Time`, `Timestamp`, `TimeTz`, `Interval` | DATE, TIME, TIMESTAMP, TIME WITH TIME ZONE, INTERVAL |

`Date` uses the astronomical year (year 0 is 1 BC). `TimeTz::offset_seconds()` is east of UTC. `Interval` holds months and microseconds, as NPS stores it. Each type converts to and from the text that the server prints. Implement `FromSql` for your own type to read a column into it.

```rust
use smartwire_rs::{Date, Numeric};
let rows = conn.query("SELECT id, amount, booked FROM payments")?.unwrap();
for r in rows.iter() {
    let id: i64 = r.get("ID")?;
    let amount: Numeric = r.get("AMOUNT")?;
    let booked: Option<Date> = r.get(2)?;
}
```

### Batch execution (#980)

`execute_batch(sql, &[params![..], params![..]])` runs one statement once for each parameter set and returns the affected-row count of each set. The driver renders every set first, so a bad value fails the call before any statement is sent. A batch of two or more INSERT, UPDATE or DELETE sets, with no transaction open and no `;` in the SQL, runs in one transaction that the driver opens and commits. If a set fails, the driver rolls back, so no set is committed, and the error names the set. In a transaction that you opened, the sets run in your transaction.

### Result types

| Type | Member | Meaning |
|---|---|---|
| `Rows` | `columns: Vec<Column>`, `rows: Vec<Vec<Option<String>>>` | A fully fetched result. `None` is SQL NULL. |
| `Rows` | `column_index(&self, name: &str) -> Option<usize>` | Index of a column, case-insensitive. |
| `Rows` | `get<T: FromSql, I: ColumnIndex>(&self, row: usize, col: I) -> Result<T>` | A typed value (#980). See [Typed values](#typed-values-980). |
| `Rows` | `row(&self, row: usize) -> Option<Row<'_>>`, `iter(&self)` | The rows as `Row`, for typed reads. |
| `Rows` | `get_bytes(&self, row: usize, col: usize) -> Result<Option<Vec<u8>>>` | Bytes of a BINARY or VARBINARY value. `Ok(None)` is SQL NULL. An error for a bad index or a value that is not in the `X'...'` form. |
| `Column` | `name: String`, `oid: i32` | Column name and PG-style type OID. |
| `StatementResult` | `rows: Option<Rows>` | The result set, for a statement that returns rows. |
| `StatementResult` | `tag: String` | Command tag, for example `"INSERT 0 5"`. Empty when the server sent none. |
| `StatementResult` | `update_count: i64` | Affected rows from the tag, `-1` when it has none. |
| `TlsInfo` | `protocol: String`, `cipher: String`, `forward_secret: bool` | The TLS session. |

### QueryIter

`QueryIter` implements `Iterator` with `Item = Result<Vec<Option<String>>>`, one row per item. While it lives, the connection is borrowed, so a second statement does not compile.

| Method | Returns | Purpose |
|---|---|---|
| `columns(&self)` | `&[Column]` | Columns of the result set. Empty for a statement with no rows. |
| `cancel_handle(&self)` | `Option<CancelHandle>` | Handle that cancels this query. |
| `finish(self)` | `Result<()>` | Read the rest of the answer, drop its rows, and report the error of the rest, if any. A plain drop does the same and cannot report. |

```rust
let mut rows = conn.query_iter("SELECT id FROM big_table")?;
for row in rows.by_ref().take(10) { println!("{:?}", row?[0]); }
rows.finish()?;
```

### Transaction

`Transaction` comes from `Connection::transaction()`. It dereferences to `Connection`, so run statements through it.

| Method | Returns | Purpose |
|---|---|---|
| `commit(self)` | `Result<()>` | Commit. See `Connection::commit()`. |
| `rollback(self)` | `Result<()>` | Roll back. |

A drop without either call rolls back. When that rollback fails, the connection closes.

### CancelHandle

`CancelHandle` is `Clone` and may move to another thread.

| Method | Returns | Purpose |
|---|---|---|
| `cancel(&self)` | `Result<bool>` | Send the cancel request and wait at most 5 s for the server to confirm. `Ok(true)` request sent, `Ok(false)` no statement runs and nothing was sent. The blocked call then fails and the connection stays usable. |

### Error

| Member | Returns | Purpose |
|---|---|---|
| `Error::new(message: impl Into<String>)` | `Error` | A message that starts with `[CODE] ` gets that code as its SQLSTATE. |
| `message(&self)` | `&str` | The error text. `Display` prints the same. |
| `sqlstate(&self)` | `Option<&str>` | SQLSTATE, for example `25P02`, `40000` or `42P01`. NPS sends none, so the driver maps the server text. `None` when no rule matches. See [SQLSTATE of an error](#sqlstate-of-an-error-817). |
| `bad_rows(&self)` | `&[BadRow]` | The rows that the server left out of a failed bulk load. Empty for every other error. See [Bulk load](#bulk-load-load_rows-load_maps-and-load_csv). |

`Error` implements `std::error::Error` and `Clone`. `Result<T>` is `std::result::Result<T, Error>`.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding, real-table scans (dbos tuples) | ✅ int1/2/4/8, float4/8, numeric ≤38 digits, bool, date/time/timestamp/interval/timetz, char/varchar (LATIN9 default, LATIN1 or UTF-8, #947), nchar/nvarchar/json (UTF-8) |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload, `REMOTESOURCE 'odbc'`) + .nzlog/.nzbad | ✅ |
| TLS (`security_level` 2/3) | ✅ with `--features tls` (system OpenSSL) |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

## External tables (bulk load/unload)

```rust
// Unload a query result to a local file at wire speed:
conn.execute("CREATE EXTERNAL TABLE '/data/out.dat' \
    USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM big_table")?;

// Load a local file into a table:
conn.execute("INSERT INTO big_table SELECT * FROM EXTERNAL '/data/in.dat' \
    (id int, name varchar(100)) USING (REMOTESOURCE 'odbc' DELIMITER '|')")?;
```

An unload refuses to replace a local file that exists (#656). The statement
fails with an error that names the file, and the file keeps its content. Set
`ConnectOpts::unload_overwrite = true` to replace the file. An existing FIFO
still receives the rows. Set `ConnectOpts::unload_timestamp = true` to write a
taken name to `NAME.YYYYMMDD-HHMMSS` (local time, then `.2`, `.3`) with a
WARNING; `unload_overwrite` wins when both are set. The same rule applies to the server's load log
files: an existing name is kept, and the new log goes to a fresh name
(job.nzlog.2). A WARNING names the new file.

## TLS

```rust
let mut opts = ConnectOpts::new("nps-host", "DB", "user", "pass");
opts.security_level = 3;   // 2 = prefer TLS, 3 = require TLS
```

Build with `--features tls`. This links the system OpenSSL (present on every
mainstream Linux). The appliance's self-signed certificate is accepted
without chain verification - the goal is wire encryption, matching every
reference Netezza client. Without the feature the driver refuses a TLS
request honestly instead of silently downgrading.

**Windows: no TLS.** The `tls` feature hands a Unix file descriptor to
OpenSSL, so on Windows a session that negotiates TLS fails with an error. On
Windows use `security_level` 0 or 1 (a cleartext session).

### TLS 1.2 floor (#179)

The driver offers TLS 1.2 and TLS 1.3 only, with OpenSSL security level 1
(never 0). NPS 7.2 and NPS 11.2 both negotiate TLS 1.2 (measured). A stock
NPS 7.x certificate (RSA 1024, MD5) still connects with `ssl_verify` none.

An NPS 7.x rack that sets only `ssl = true` in `postgresql.conf` offers only
SSLv3 and TLS 1.0, so a TLS connection to it fails with this error:
"... Fix: set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and
restart". To fix the rack:

1. Set `enable_tls_v12 = true` in `$NZ_DATA_DIR/postgresql.conf`.
2. Restart the NPS system.

## TCP keepalive (#257)

NPS sends no signal when a connection dies. The driver turns TCP keepalive on by default, so the OS finds a dead peer without a statement: `tcp_keepalive` (true), `tcp_keepalive_idle` (60 s), `tcp_keepalive_interval` (15 s) and `tcp_keepalive_count` (4). A dead peer is found in about 2 minutes. Set `tcp_keepalive = false` to turn it off. A statement in flight then fails with an I/O error and the driver closes the connection. A COMMIT in flight reports "commit outcome unknown". Linux, macOS and Windows 10 1709 and later set all three timers. An older Windows and other Unix systems keep SO_KEEPALIVE with the OS timers, and the driver prints a warning.

## Query timeout and cancel (#188)

```rust
conn.set_query_timeout(Some(std::time::Duration::from_secs(30)));
let handle = conn.cancel_handle().unwrap();   // Send + Clone, for another thread
std::thread::spawn(move || { let _ = handle.cancel(); });
```

On NPS 7.2 a socket that closes under a running query aborts the backend,
and the whole system restarts (measured). So the driver never closes the
socket first:

1. It sends the CancelRequest (pid and key from the login) on a new socket
   and waits up to 5 s until the server confirms it.
2. It reads the answer of the cancelled query to its end, within one 10 s
   deadline. A cancel can be lost, so when the answer has not ended after
   5 s, the driver sends the CancelRequest once more.
3. Only when that drain does not end in time does it close the connection.

The cancel goes to the connected peer address, not to a new DNS lookup of
the host name. Only a cancel request that was really sent counts. A close
or drop cannot cut a running query: a call holds `&mut Connection`, and
`Connection` is not `Send`.

A timed-out call fails with SQLSTATE `57014`, and the connection stays
usable. A call stopped by a `CancelHandle` fails with `57014` too. The
error text says that the query was cancelled and gives the transaction
state; the server text follows only as a detail. When the cancel lands after a BEGIN of the same call, or on a
COMMIT, the driver rolls the open transaction back. The ROLLBACK must end
by the same 10 s drain deadline, so a call ends at the latest after the
timeout + 5 s + 10 s. The crate is synchronous: a running call cannot be
dropped half-way, so cancel it from another thread with the `CancelHandle`.

`CancelHandle::cancel()` returns `Ok(false)` and sends nothing when no
statement runs. The end of each call waits for a cancel request in flight,
so a cancel never stops the next statement.

### No cancel after the complete answer (#1070)

A cancel request that reaches NPS after the complete answer, while the
session is idle in a transaction, aborts that transaction. NPS 11.2 then
sends one more error after the answer. So the driver sends a cancel only
when the answer cannot be complete:

- When the reader waits on the server, the cancel goes out at once, and
  `cancel()` waits until the server confirms it.
- When bytes of the answer are already received, the driver holds the
  cancel and reads on. `cancel()` then returns `Ok(true)` at once. At the
  end of the answer the held cancel is void, and nothing is sent.
- The driver sends a held cancel when a 5 ms look at the socket finds no
  byte, after 8 MiB or 1 s of reading, or 30 s after the request. The 30 s
  limit also applies when the caller has stopped reading a row iterator. A
  held cancel that cannot be sent is a WARNING on stderr.

A cancel can still cross a complete answer. In a transaction the driver
then reads the late error of the server (it waits at most 0.5 s). The call
fails with SQLSTATE `57014`, the transaction is failed, and the connection
stays usable: roll back. When the late error comes later, the next
statement reads it first and fails with `57014`; it is never read as the
answer of that statement. A COMMIT after such an abort fails with `40000`
(rolled back), never as committed.

### Forward secrecy (#134)

After the TLS handshake the driver reads the negotiated protocol and cipher.
`Connection::tls_info()` gives them, with `forward_secret`.

- TLS 1.3 and TLS 1.2 with ECDHE or DHE are forward secret. NPS 11.2
  negotiates `ECDHE-RSA-AES256-GCM-SHA384`.
- TLS 1.2 with RSA key exchange is not forward secret: whoever records the
  session and later gets the server's RSA key can decrypt it. NPS 7.2
  negotiates `AES256-SHA256`. The driver connects and writes one warning
  per connection to stderr.
- Set `opts.require_forward_secrecy = true` to refuse such a session. The
  driver closes the socket after the TLS handshake, before any
  authentication message. The error names the protocol and the cipher.
  The option demands TLS. With `security_level` 0 (prefer unsecured, the
  default) the driver asks for TLS as level 2 does. When the server declines
  TLS, the driver refuses before any login byte. With `security_level` 1
  (only unsecured) it refuses before any network I/O. Each refusal closes
  the socket.

## Why not ODBC?

IBM's ODBC driver works, but it means installing and configuring native
client libraries on every machine and in every container image. This crate
is one `cargo add` - a static binary you can drop into a scratch container -
which is where Rust services actually live.

---

Built and maintained by [Smart Associates](https://smart-associates.biz) -
two decades of IBM Netezza engineering. Part of our native-drivers programme
(Python, Go, Java/JDBC, Rust, and more).

*IBM®, Netezza® and PureData® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
