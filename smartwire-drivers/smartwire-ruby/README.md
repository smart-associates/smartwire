# smartwire.rb - pure-Ruby driver for IBM® Netezza®

Connect Ruby to IBM Netezza (NPS) with **no third-party gem**: the NPS wire
protocol implemented on the Ruby standard library alone (socket, digest, openssl).
No ODBC, no native client packages, nothing to compile.

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Install

From RubyGems (the gem `smartwire` is available after its first release):

```bash
gem install smartwire
# or, in a Gemfile:
gem 'smartwire'
```

The gem needs Ruby 3.0 or later. It declares one dependency, `bigdecimal`
(a default gem before Ruby 3.4, a bundled gem after). `bigdecimal` is a C
extension: when `gem install` installs a new release of it, the host needs a
C compiler and the Ruby headers. Kerberos login also needs the gem `fiddle`.
It is a default gem before Ruby 3.5. On a later Ruby under Bundler, add
`gem 'fiddle'` to the Gemfile.

From the source tree: put the `lib` folder of this driver on the Ruby load
path. Without it, `require 'smartwire'` fails with
`cannot load such file -- smartwire`.

```bash
ruby -I /path/to/smartwire-drivers/smartwire-ruby/lib your_script.rb
# or, for every Ruby command in the shell:
export RUBYLIB=/path/to/smartwire-drivers/smartwire-ruby/lib
```

## Quick start

```ruby
require 'smartwire'

c = SmartWire::Client.connect(host: 'nps-host', database: 'DEVELOPMENT',
                            user: 'admin', password: 'secret')

res = c.query('SELECT id, name FROM customers')
res.rows.each { |row| puts row.inspect }   # Strings; nil = SQL NULL

# injection-safe '?' parameters
c.query_params('SELECT * FROM customers WHERE name = ?', ["O'Brien"])

n = c.do('UPDATE customers SET active = false WHERE id = 42')  # row count
```

## Decode speed

Row decode is faster. The driver now reads the socket in blocks of up to 64 KiB (before, three system calls for each row), skips the wait logic for a message that is in the buffer, caches the text of each date, and decodes NUMERIC, TIMESTAMP and text with fewer copies. The values are the same. Measured on 1.5 million rows of nine column types: `SELECT *` 45.3 s to 32.2 s, `SELECT id` 11.9 s to 8.2 s (medians of 3 runs, wall time).

## Large results: stream the rows (#816)

`c.query(sql)` reads the WHOLE result into memory before it returns. For a
large result, use `c.each_row(sql)`. It reads each row from the socket when
your block asks for it, so memory stays flat (1,000,000 rows: see the PR).

```ruby
n = c.each_row('SELECT id, name FROM big', timeout: 60) { |row| out << row }
c.stream_columns                  # the columns of the row set
s = c.each_row('SELECT ...')      # no block: a SmartWire::RowStream (Enumerable)
s.next; s.first(10); s.close
```

- `timeout:` counts only the time that the driver waits for the server. The
  time that your block uses does not count. When the time is used, the
  driver cancels the statement, reads the answer to the end and raises
  `SmartWire::QueryTimeoutError` (`sqlstate` 57014).
- Early end (`break`, an exception in the block, `RowStream#close`): the
  driver never sends a cancel, in or out of a transaction. It reads the rest
  of the rows and drops them, and never closes the socket in the middle of
  an answer (NPS 7.2 restarts). The connection stays usable. When the server
  sends nothing for `drain_seconds` (a `connect` option, default 60 s; the
  limit restarts at each message), the driver closes the
  connection. To stop a long statement, use `c.cancel` or `timeout:`.
- Inside the `each_row` block, every other statement on the connection
  raises `SmartWire::Error` ("busy") and sends nothing.
- A `RowStream` that you stop reading (or drop) stays open until the next
  statement on the connection. That statement first reads the rest of the
  stream and drops it (no cancel). A later `next` on the stream raises
  `SmartWire::Error` ("a later statement ... ended this row stream").
  Call `RowStream#close` when you stop early. Any thread may call it.
- `c.close` drains an open `RowStream` first, from any thread. A later
  `next` on it raises `SmartWire::ConnectionLostError` ("the connection was
  closed before the end of the stream"), never `StopIteration`.
- When the rest of a stream does not arrive (no data for `drain_seconds`),
  the early end (`break`, `RowStream#close`) raises
  `SmartWire::ConnectionLostError`. The driver closed the connection. The
  server may still run the statement, and it rolls back an open transaction.
  `SmartWire::Client.drain_seconds` (class setting, default 10) is a
  different limit: the drain after a cancel.
- A network fault in the stream raises `SmartWire::ConnectionLostError` and
  marks the connection closed.
- A SQL text that gives two row sets raises `SmartWire::Error` at the second
  one. Use `query_multi`.

## Transactions, notices, batch, pool and typed values (#983)

```ruby
c.transaction { |t| t.do('INSERT ...'); t.do('UPDATE ...') }  # COMMIT; an error or an early exit: ROLLBACK
c.begin_transaction; c.do('INSERT ...'); c.commit             # or c.rollback
c.autocommit = false      # the driver sends BEGIN before the next statement; commit or rollback ends it
c.in_transaction?; c.transaction_failed?

c.on_notice { |text| log(text) }   # each NOTICE as it arrives
c.notices                          # the notices of the last call (at most 100)

st = c.prepare('INSERT INTO t VALUES (?, ?)')   # checks the template once
st.do(1, "O'Brien")
c.execute_batch('INSERT INTO t VALUES (?, ?)', [[1, 'a'], [2, 'b']])  # => [1, 1]

pool = SmartWire::Pool.new(size: 5, checkout_timeout: 5, host: 'nps-host', database: 'DB', user: 'u', password: 'p')
pool.with { |conn| conn.query('SELECT 1') }

c = SmartWire::Client.connect(..., typed: true)  # Integer, BigDecimal, Float, true/false, Date, Time
```

- **Transactions.** `begin_transaction` raises when a transaction is open: NPS has no nested transactions and no SAVEPOINT. `commit` and `rollback` send nothing when no transaction is open. `commit` of a failed transaction sends `ROLLBACK` and raises `TransactionRolledBackError` (40000). `transaction { }` rolls back when the block raises or leaves early (`break`, `return`, `throw`): an early exit is never a commit. `autocommit = true` while a transaction is open commits it. The connect option `autocommit:` sets the start value (only `true` or `false`). Inside the block only its end commits or rolls back: a nested `transaction`, `commit`, `rollback`, an `autocommit =` call and `COMMIT` or `ROLLBACK` in the SQL text raise `Error` and send nothing. A block that starts while a transaction is open (also one that `autocommit = false` opened) raises and sends nothing. A statement of the block that failed and was rescued makes the end of the block raise `TransactionRolledBackError`: NPS rolled the transaction back. On a pooled connection the block gets the lease.
- **Status message.** `c.status_message` is the command tag of the last statement of the last call that completed, for example `"INSERT 0 5"` or `"SELECT"`. It is `nil` before the first call, and `nil` when the first statement of a text failed. When a later statement fails, it keeps the tag of the last statement that completed. `Result#tag` holds the tag of each result of `query_multi`.
- **Procedures.** `c.call_procedure('ADMIN.P', 41, 'x')` runs `CALL ADMIN.P(41, 'x')` with bound values. The name must be `NAME` or `SCHEMA.NAME`; a part in double quotes keeps its case. Any other text raises `Error` before the send.
- **on_connect.** `SmartWire::Client.connect(..., on_connect: ->(c) { c.query('SET ...') })` runs the Proc after the login and the session settings, and before `connect` returns. When the Proc raises, the driver closes the connection and the error goes to the caller. A transaction that the Proc leaves open raises `Error` and closes the connection (with `autocommit: false`, call `commit` in the Proc). A value that is not callable raises before any network I/O. The statements of the Proc are part of the connect: they are no session change for a pool.
- **Notices.** `on_notice` (also the connect option `on_notice:`) gets each notice as a String such as `"NOTICE:  ..."`. An error in the handler is logged as a WARNING and the statement goes on. `notices` keeps the last 100 notices (at most 1 MiB) of the last call.
- **Batch.** `execute_batch(sql, sets)` binds each Array of values with the rules of `query_params` and returns one count per set. Under autocommit, a batch of two or more INSERT, UPDATE or DELETE sets runs in ONE transaction and commits once: a failed set rolls back every set, and the error says "set k of n failed; ... no set is committed". In an open transaction the driver opens none, and a failed set fails that transaction. The template must be one statement. The sets go in chunks of up to 1000 statements (about 1 MiB) in one SQL text.
- **Prepare.** NPS has no server-side prepare on this channel. `prepare(sql)` gives a `SmartWire::Statement` with `query`, `query_multi`, `do`, `each_row`, `execute_batch` and `render`.
- **Pool.** `SmartWire::Pool` is thread-safe and holds at most `size` connections. A checkout waits `checkout_timeout` seconds, then raises `SmartWire::PoolTimeoutError`. Checkin reads an open `RowStream` to its end, rolls back an open transaction, and puts back `autocommit`, `typed`, `on_notice` and `query_timeout`. A closed connection, or one whose reset fails, is closed and dropped. `pool.stats` gives one Hash read under the pool lock: `size`, `open`, `idle`, `in_use`, `waits` (checkouts that waited for a free connection), `timeouts` (checkouts that raised `PoolTimeoutError`), `discarded` (connections closed at their checkin) and `closed`. Every other keyword goes to `Client.connect` (also `on_connect:`). `checkout` and `with` give a `SmartWire::Pool::Lease`, a new one for each checkout: it passes every call to the `Client`. After `checkin`, each call through that lease raises, and a second `checkin` of it raises and changes nothing. So a late checkin can never roll back the work of the next caller. A `Statement` from `Lease#prepare`, a `RowStream` from `Lease#each_row` and the value that `Lease#transaction` gives to its block are bound to the lease, so they raise after the checkin too. A checkin cannot undo a change of the server session. The driver keeps a list of the first keywords that cannot change the session (SELECT, WITH, INSERT, UPDATE, DELETE, TRUNCATE, the transaction words, SHOW, EXPLAIN, DROP, GRANT, REVOKE, COMMENT, GROOM, GENERATE, and CREATE or ALTER other than CREATE TEMP and ALTER SESSION). Every other statement counts as a session change: `SET`, `RESET`, `ALTER SESSION`, `CREATE TEMP TABLE`, `SELECT ... INTO TEMP`, `CALL`, `EXEC`, `EXECUTE` and an unknown keyword. Then the pool closes the connection at checkin, and the next checkout logs in again. `Client#session_changed?` shows this state. A change inside a procedure that a `SELECT` calls is not seen: call `mark_session_dirty` on the client or the lease after it.
- **Typed values.** `typed: false` (the default) keeps every value a String. `typed: true` (connect option or `c.typed = true`) gives Integer (BYTEINT to BIGINT), BigDecimal (NUMERIC, every digit), Float (REAL, DOUBLE, also NaN and Infinity), true/false, Date and Time for DATE and TIMESTAMP. Both use the proleptic Gregorian calendar, as NPS does, and year 0 is 1 BC. A TIMESTAMP has no zone: the Time is UTC with the same wall clock. TIME, TIMETZ, INTERVAL and text stay Strings; VARBINARY is a binary String. Text that does not parse raises `SmartWire::ValueDecodeError` (22P02) after the answer is read. Bind a `Date` (BC too), a `Time` and `SmartWire::Blob.new(bytes)` (sent as `X'..'`).
- **Fiber scheduler.** Every wait for the server uses `IO#wait_readable` or `#wait_writable`, so under a Fiber scheduler (Ruby 3.0 and later) the wait yields to the other fibers. `IO.select` does not call the scheduler on Ruby 3.0.
- **Sequel.** The adapter is in `sequel-smartwire/` (its own README).

## Session settings (#983, contract #102)

The driver applies NPS session settings from the shared catalog `lib/smartwire/session-settings.json` (an exact copy of `smartwire-drivers/session-settings.json`; a test fails when they differ). The contract is `docs/session-settings.md`. The sources, from low to high: the machine file (`/etc/smartwire/session.conf`), the user file (`~/.smartwire/session.conf`), the variables `SMARTWIRE_SESSION_<NAME>`, and the connect option `session:`.

```ruby
c = SmartWire::Client.connect(..., session: { 'time_zone' => 'Europe/Warsaw', 'client_application_name' => 'ETL',
                                              'priority' => 'low', 'query_timeout' => 600 })
c.session_settings   # [[name, value, source], ...]
c.query_timeout      # 600; c.query_timeout = 0 switches it off
```

- A bad name, value or file raises `SmartWire::Session::SettingError` before any network I/O. A `SET` that the server refuses fails the connect and closes the connection.
- `query_timeout` counts the time that the driver waits for the server during a statement. Then the driver cancels the statement, reads the answer to its end and raises `QueryTimeoutError` (57014). The connection stays usable. A timeout during a `COMMIT` raises 40000 or 08007, as an interrupt does (#298). The `timeout:` of `each_row` replaces it for that call; `0` is no limit.
- The cancel after a timeout (#1026): when the answer is complete as the time runs out, the driver sends no cancel and returns the result. When the cancel cannot be sent, the driver logs a WARNING, and the statement runs on to its normal end. When the statement completes in spite of the cancel, the call raises `SmartWire::CompletedAfterTimeoutError` (SQLSTATE 01000, not 57014): the statement was not cancelled, and the message gives the state of its work from the tags of the answer (committed, rolled back, or in the open transaction). The rows after the timeout were not kept. A COMMIT that completes after the timeout follows the COMMIT rules: a ROLLBACK tag or a "COMMIT ignored" notice raises `TransactionRolledBackError` (40000), and a COMMIT with no tag raises `CommitOutcomeUnknownError` (08007). When a cancel reaches the server after the statement ended inside a transaction, NPS aborts the transaction; the driver reads that answer and marks the transaction failed (roll back). A Ctrl-C, `Timeout.timeout`, `Fiber#raise` or an exception in the `on_notice` handler cancels the statement, reads the answer to its end, and then raises. The driver closes the connection only when the answer does not end within the cancel deadline, or when a second interrupt (Ctrl-C again, or another `SignalException`) arrives during the drain: then it closes the socket at once and the second interrupt goes on. One `Client` runs one statement at a time: a call from another thread or fiber while a statement runs raises `Error` ("busy") and sends nothing.
- `time_zone` accepts only an IANA zone name that the client knows (the `tzinfo` gem, or the system zone folder), never an offset: NPS falls back to UTC in silence for an unknown name.
- File trust on Linux and macOS: the machine file and the site catalog (`SMARTWIRE_SESSION_CATALOG`) must belong to root, the user file to the current user or root; none may be group- or world-writable or a link. On Windows the driver cannot read a file ACL yet: it refuses an existing session file with an error and never reads it unchecked. Use the variables or `session:`, or switch the file off with `SMARTWIRE_SESSION_MACHINE_FILE=` and `SMARTWIRE_SESSION_USER_FILE=`.

## No cancel after the complete answer (#983)

A cancel request that reaches NPS after the end of a statement, while the session is idle in a transaction, aborts that transaction. The driver follows `docs/session-settings.md` section 9.10.1, for `Client#cancel` and for `query_timeout`:

- It sends the cancel at once when the reader waits on the server, when an external-table load sends its file, or when a cancel for the statement went out already.
- Otherwise it holds the cancel while the reader takes the bytes that have arrived. It sends the held cancel when a 5 ms probe finds no byte, after 8 MiB or 1 s of reading with no end of the answer, or after 30 s of wall-clock time. A timer applies the 30 s bound, also when the caller of `each_row` has stopped reading.
- When the reader reads the end of the answer, the held cancel is void: the driver sends nothing, and the statement returns its result.
- A held cancel can still cross a complete answer. In a transaction the server then aborts the transaction. The driver reads that late answer (it waits at most 0.5 s), marks the transaction failed and raises SQLSTATE `57014` (`QueryTimeoutError` for a timeout). The connection stays open: roll back. A late answer that arrives after that wait is read before the next statement, which then raises `25P02`; `COMMIT` raises `40000`.
- `Client#close` inside the `on_notice` handler raises `SmartWire::Error`: the statement that called the handler still runs, and a close under it restarts NPS 7.2. Close after the statement has ended.

## SQLSTATE of a server error (#817)

NPS sends no SQLSTATE. `SmartWire::Error#sqlstate` comes from the first
active row, in `rule_order`, of `lib/smartwire/error-rules.json` (a copy of
the table of the sync Python driver) whose `match` text is in the server
message (any case). No match gives `nil`. `Error#sqlstate_rule` names the
row. The message stays the server text. Example: "relation does not exist"
gives `42P01`, "Query was cancelled" gives `57014`.

## BOOLEAN and VARBINARY with no FROM (#665)

A query with no FROM clause gives the same value as the table path: BOOLEAN
is `"true"` or `"false"`, VARBINARY is a binary String of the raw bytes. A
VARBINARY text that is not `X'<hex>'` raises `SmartWire::Error`.

## Encoding of CHAR and VARCHAR (#950)

NPS stores `CHAR`, `VARCHAR` and `VARFIXEDCHAR` values as bytes in the encoding of the database, and does not convert them for the session. The connect option `char_varchar_encoding:` tells the driver how to decode these bytes. `NCHAR` and `NVARCHAR` are always UTF-8. For `JSON`, `JSONB` and `JSONPATH`, see [Encoding of JSON, JSONB and JSONPATH](#encoding-of-json-jsonb-and-jsonpath-1063).

| Value | Accepted spellings (any case, String or Symbol) | Decode |
|---|---|---|
| `latin9` (default) | `latin9`, `latin-9`, `iso-8859-15` | ISO-8859-15. The NPS default database encoding. |
| `latin1` | `latin1`, `latin`, `iso-8859-1` | ISO-8859-1. |
| `utf8` | `utf8`, `utf-8` | UTF-8. Use it when the application stores UTF-8 bytes in `CHAR` and `VARCHAR`. |

- Every returned String has the encoding `UTF-8`.
- Any other value raises `SmartWire::Error` at connect, before any network I/O. The driver never falls back to `latin9` in silence.
- With `utf8`, bytes that are not valid UTF-8 raise `SmartWire::CharDecodeError` (SQLSTATE `22021`). The message names the column, the byte and its offset. The value never becomes `nil`, an empty String or U+FFFD in silence. The driver reads the rest of the answer before it raises, so the connection stays usable. `each_row` gives the rows before the bad row, then raises.
- `Client#char_varchar_encoding` gives the canonical name of the connection: `'latin9'`, `'latin1'` or `'utf8'`.
- (#1000) `NCHAR`, `NVARCHAR` and every value of a text row (a query with no FROM) must be valid UTF-8 in every mode. `JSON`, `JSONB` and `JSONPATH` follow `json_encoding:`. Invalid bytes raise `SmartWire::CharDecodeError` (SQLSTATE `22021`) that names the column, after the driver reads the rest of the answer. The error does not mark a transaction failed: the next statement and `COMMIT` work.
- The option applies to table columns (the rows that NPS sends in its internal row format). A value that the server computes with no table (for example `SELECT 'abc'`) arrives as UTF-8 text of the session and does not use the option.

```ruby
c = SmartWire::Client.connect(host: 'nps-host', database: 'DEVELOPMENT', user: 'admin',
      password: 'secret', char_varchar_encoding: 'utf8')
c.query('SELECT name FROM customers').rows # => UTF-8 Strings, or CharDecodeError
c.char_varchar_encoding                     # => "utf8"
```

## Encoding of JSON, JSONB and JSONPATH (#1063)

NPS 11.2 has no fixed wire encoding for `JSON`, `JSONB` and `JSONPATH`. In a LATIN9 database the server stores and sends a value as LATIN9 bytes when every character of the value exists in LATIN9 (`é` is the byte `e9`). When one character does not exist in LATIN9, the server keeps the UTF-8 bytes of the whole value. The wire has no marker for the encoding. NPS 7.2 has no JSON types.

The connect option `json_encoding:` tells the driver how to decode these values, on the table path and on the text-row path.

| Value | Accepted spellings (any case, String or Symbol) | Decode |
|---|---|---|
| `auto` (default) | `auto` | UTF-8. If the bytes are not valid UTF-8, LATIN9. This never raises. |
| `utf8` | `utf8`, `utf-8` | UTF-8 only. Invalid bytes raise `SmartWire::CharDecodeError` (SQLSTATE `22021`), as for `NVARCHAR`. |
| `latin9` | `latin9`, `latin-9`, `iso-8859-15` | LATIN9 only. Use it when every JSON value holds only LATIN9 text. |

- Limit of the server with `auto`: a LATIN9 value whose bytes are also valid UTF-8 reads as the UTF-8 character. For example the LATIN9 text `Ã©` (bytes `c3 a9`) reads as `é`. The bytes cannot show this case. If all your JSON text is LATIN9, set `json_encoding: 'latin9'`.
- Any other value raises `SmartWire::Error` at connect, before any network I/O.
- `Client#json_encoding` gives the canonical name: `'auto'`, `'utf8'` or `'latin9'`.

```ruby
c = SmartWire::Client.connect(host: 'nps-host', database: 'DEVELOPMENT', user: 'admin', password: 'secret')
c.query('SELECT doc FROM events').rows   # '{"a":"é"}' and '{"a":"é ż"}' both read right
c.json_encoding                          # => "auto"
```

## Catalog API and DDL reconstruction (#1017)

`client.catalog` reads the NPS catalog and writes the `CREATE` statement of an object. Every query and every DDL rule is a row of `lib/smartwire/catalog-queries.json`, an exact copy of the shared file `smartwire-drivers/catalog-queries.json` (a gate fails when they differ). The driver code holds no catalog SQL.

```ruby
cat = c.catalog
cat.databases                                   # => [{database: "DEVELOPMENT", owner: "ADMIN", ...}, ...]
cat.schemas                                     # the schemas of the current database
cat.tables(schema: 'ADMIN')                     # one Hash per table
cat.tables('ORD%', schema: 'ADMIN', type: 'TABLE')
cat.views(schema: 'ADMIN')
cat.columns('ORDERS', schema: 'ADMIN')          # attname, format_type, attnotnull, coldefault, description, ...
cat.keys('ORDERS', schema: 'ADMIN')             # {primary_key: [...], unique_keys: [...], foreign_keys: [...], referencing_keys: [...]}
cat.procedures(schema: 'ADMIN')
cat.synonyms(schema: 'ADMIN')
cat.sequences(schema: 'ADMIN')

puts cat.ddl(:table, 'ORDERS', schema: 'ADMIN') # CREATE TABLE ... DISTRIBUTE ON ... ORGANIZE ON ...; COMMENT ON ...
cat.ddl(:view, 'V', schema: 'ADMIN')
cat.ddl(:procedure, 'P', schema: 'ADMIN', arguments: '(INTEGER, CHARACTER VARYING(20))')
cat.ddl(:synonym, 'S', schema: 'ADMIN')
cat.ddl(:sequence, 'SEQ', schema: 'ADMIN', database: 'DEVELOPMENT')
cat.ddl_statements(:table, 'ORDERS', schema: 'ADMIN')  # => Array, one statement per element
```

- **Rows.** Each reader gives an Array of Hash. The keys are the column names of the catalog row, as Symbols. The values are what `Client#query` gives: Strings, or Ruby values with `typed: true`.
- **Names.** A name follows the SQL rule. A plain name folds to the `identifier_case` of the server (upper case on both lab appliances), so `cat.tables(schema: 'admin')` lists ADMIN and `cat.columns('orders', schema: 'admin')` reads ADMIN.ORDERS. A name in double quotes keeps its exact case: `'"MixedCase"'` finds MixedCase, `""` is one quote, and `'"O'Brien"'` is the name O'Brien. A name that starts with a double quote must end with one. The same rule holds for a `LIKE` pattern (a plain pattern folds, a quoted pattern keeps its case) and for `database:`. The fold works on each character: `icx_straße` becomes `ICX_STRAßE`, as NPS stores it. The driver reads the `identifier_case` once for each connection, and only for a plain name; a case that the file `identifier_folds` does not know raises `CatalogError`. `cat.query` does not fold: it takes a name as NPS stores it, so a tool that lists objects and then asks for each DDL passes the stored name in double quotes. `SmartWire::Catalog.fold_name(doc, identifier_case, text)` and `cat.fold_name(text)` are the one fold function of the driver. The schema is a required argument of `columns`, `keys` and `ddl`: the catalog file has no query for the current schema.
- **Patterns.** The first argument of `tables`, `views`, `procedures`, `synonyms`, `sequences`, `schemas` and `databases`, and `schema:` of these readers, are `LIKE` patterns: `%` and `_` are wildcards, and `nil` means every name. `SmartWire::Catalog.like_exact('I943_T')` gives a pattern that matches the name as such.
- **Another database.** `database: 'OTHER'` reads the catalog view of that database (`"OTHER".._v_table`). `all_databases: true` reads the cross-database view (`tables`, `views`, `schemas`, `synonyms`, `sequences`). When NPS refuses that view (`Permission denied`), the driver reads the view of each database. A database that it cannot read raises: the driver never gives a partial list.
- **Safety.** A value goes to the server through the `?` parameters of the driver. An identifier is quoted (`"` doubled); an empty name and a NUL byte raise.
- **Errors.** A failed read raises the server error. `SmartWire::CatalogError` (a `SmartWire::Error`) is raised for an object that does not exist (`columns`, `keys`, `ddl`, `external_table`), a missing or unknown parameter, an answer whose columns are not the columns of the catalog row, and a DDL rule that refuses the object (an `EXTERNAL TABLE` or a `TEMP TABLE`). A reader never gives an empty list for a failed read. An empty list is a true answer only for a list (`tables`) and for keys.
- **DDL.** `ddl` gives the statements joined with a newline. A table gives `CREATE TABLE` with the columns, types, `DEFAULT`, `NOT NULL`, the primary, unique and foreign keys, `DISTRIBUTE ON` and `ORGANIZE ON`, then one `COMMENT ON` statement for each comment. NPS keeps a view as the text after its rewrite and a `DEFAULT 'x'` as `'x'::"NVARCHAR"`: the DDL holds that text. `CREATE SEQUENCE` has no `CACHE` clause on NPS. A table with a foreign key needs the referred table first.
- **Data, not code.** `cat.query('tables', schema_pattern: 'ADMIN')` runs any key of the file with its parameters by name, and `cat.query_keys` and `cat.ddl_kinds` list what the file holds. A row picks its server by `min_nps`, `max_nps`, `is_active` and `rule_order` (`cat.server_version`). `SmartWire::Catalog.new(client, file: path)` reads another file.
- **Storage, sessions, users and more.** These readers give an Array of Hash, like the others:

  ```ruby
  cat.table_sizes('ORD%', schema: 'ADMIN')       # allocated_bytes, used_bytes, skew; nil means "no storage"
  cat.sessions(user_pattern: 'AD%')              # a user without ADMIN sees only some sessions
  cat.running_queries                            # [] is a valid answer
  cat.query_history(user_pattern: 'AD%')         # newest first; NPS keeps only the recent ones
  cat.users('AD%')                               # without ADMIN: the own user
  cat.groups('G%')
  cat.group_members(group_pattern: 'G%')         # (groupname, username) pairs
  cat.functions('F%', schema: 'ADMIN')           # user-defined; include_system: true adds the built-in ones
  cat.aggregates(schema: 'ADMIN')
  cat.objects('ORD%', schema: 'ADMIN', type: 'VIEW')  # a search across the object types
  cat.plain_views(schema: 'ADMIN')               # OBJTYPE 'VIEW' only
  cat.external_table('X', schema: 'ADMIN')       # one Hash: dataobject and each option; no such table raises
  puts cat.ddl(:external_table, 'X', schema: 'ADMIN')  # CREATE EXTERNAL TABLE ... USING ( DATAOBJECT ... )
  ```

  The DDL of an external table needs `FORMAT TEXT` and no compression. A table with an option that the rule does not render (LAYOUT, RECORDLENGTH, a cloud connection string) or a DATAOBJECT path with a single quote raises `CatalogError` and names the reason.
- **Export.** `cat.export_ddl('ADMIN')` gives the statements of a whole schema, in the order in which they must run. The order is the section `ddl.export` of the catalog file: sequences, tables, external tables, views, procedures, synonyms. The export does not cover functions, aggregates, libraries or materialized views, and a schema that holds them is not an error.

  ```ruby
  cat.export_ddl('ADMIN')                                    # every kind
  cat.export_ddl('ADMIN', database: 'DEV', objects: %w[table view])  # some kinds; case does not matter
  ```

  `schema` and `database` follow the name rule: `cat.export_ddl('admin')` exports ADMIN, and `cat.export_ddl('"admin"')` finds no schema on an UPPERCASE system. A schema that does not exist raises `SmartWire::ObjectNotFoundError`. An empty `objects` list, a String, or a kind with no active row raises `CatalogError`. A rule that refuses a listed object raises an error that names the object: the call never returns a partial export. An existing schema with no object of the six kinds gives `[]`.
- **Pool.** `lease.catalog` reads through the lease and refuses after the checkin.
- **Sequel.** The adapter uses this API for `DB.tables`, `DB.views`, `DB.schema` and `DB.foreign_key_list` (see `sequel-smartwire/README.md`).

## Bulk load (CATALOG-AND-LOAD.md section 7)

`Client#load_rows` and `Client#load_csv` load many rows with one statement. The driver writes the rows to one private file (mode 0600) in a new temporary directory (mode 0700). The directory is inside `local_data_dir:` when you set it. The driver runs one `INSERT INTO ... SELECT * FROM EXTERNAL` and deletes the directory after it reads the answer to its end. During that statement the driver sends only that file, writes the server's log files only into that directory and refuses an unload. A `Pool` lease has the same two methods.

The rules come from `lib/smartwire/bulk-load.json`, a byte-equal copy of `smartwire-drivers/bulk-load.json`: the SQL text, the USING options, the column types of a new table, the CSV rules, the encodings, the escape rules and the value refusals. A change of a rule is a change of that file, not of the code.

- A missing table is created. `create: 'never'` refuses a missing table. The types of a new table come from the values, or from a `[name, type]` pair in `columns:`. An existing table keeps its types.
- Names follow the SQL identifier rules. `'orders'` loads `ORDERS` on a server that folds to upper case, and `'straße'` loads `STRAßE`. A name in double quotes keeps its case: `'"Orders"'`. The load refuses a plain name with a dot, for example `sales.orders`, before it sends a statement. Give the schema in `schema:`, or put the name in double quotes when the dot is part of the name. The same rule applies to a column name, a CSV header field and a key of a Hash row. In a CSV file the header field for the column `price.usd` is `"""price.usd"""`, because CSV doubles a quote inside a quoted field.
- `max_errors:` is the number of bad rows that the load may leave out. With `0` (the default), one bad row fails the load. The error is a `SmartWire::BadRowsError`. Its `bad_rows` lists each bad row with its row, CSV line, column, type and server reason. The load raises this error only when the server logged more bad rows than `max_errors:`. When the INSERT fails for another reason, for example a cancel, the error is the server error with its own SQLSTATE.
- `LoadResult#inserted` comes from the command tag of the server, never from the number of rows sent. `rejected` is `sent - inserted`.
- Without an open transaction, the load runs in its own transaction and rolls back on any failure: a table that it created does not stay. In an open transaction (`transaction { }`, `begin_transaction` or `autocommit = false`), the load never commits. You commit or roll back. After an error, rows of the load can stay in your transaction: roll it back.
- A value that cannot load raises `SmartWire::LoadValueError` before the driver sends anything. The message names the row and the column, never the value. A WARNING line, an INFO line and an exception text never hold a row value or a server reason: the reason is only in `bad_rows` and at DEBUG level of `SmartWire.logger`.
- Ruby values: `nil` is NULL. `true` and `false`, `Integer`, `BigDecimal`, `Float`, `Date`, `Time` and `DateTime` (a timestamp), `String` (text) and `SmartWire::Blob` (bytes) each get their own type rule. A `VARCHAR` column holds LATIN9 text. An `NVARCHAR` column holds UTF-8 text.
- `load_csv` reads a UTF-8 file. With `header: true` (the default) the first record names the columns. An unquoted empty field is NULL. A quoted empty field (`""`) is the empty string. For a new table the driver reads every record of the file before it decides a column type.

`SmartWire::LoadResult` has `table` (the quoted name), `sent`, `inserted`, `rejected`, `created` (true when the load made the table) and `bad_rows`. Set `SmartWire.logger = Logger.new($stdout)` to get one INFO line per load with the counts and a DEBUG line with the server reason of each bad row.

Rows:

```ruby
res = c.load_rows('orders', [
  [1, 'first',  BigDecimal('9.50')],
  [2, 'second', nil]
], columns: %w[id note amount])
puts "#{res.inserted} inserted, #{res.rejected} rejected"

# Hash rows: the keys of the first row name the columns.
c.load_rows('orders', [{ 'id' => 3, 'note' => 'third' }], create: 'never')
```

CSV (the first record names the columns):

```ruby
begin
  res = c.load_csv('orders', '/data/orders.csv', max_errors: 10)
  res.bad_rows.each { |b| puts "line #{b[:line]}, column #{b[:column]}" }
rescue SmartWire::BadRowsError => e
  puts "#{e.bad_rows.size} bad rows, nothing loaded"
end
```

## API reference

The source is `lib/smartwire.rb`. Everything is in the module `SmartWire`. Result values are Strings. A Ruby `nil` is SQL NULL. The behaviour of each area is in the linked sections of this README.

### Connect

`SmartWire::Client` has a private constructor. Use `SmartWire::Client.connect`. It raises `SmartWire::Error` when the connect fails or an option is invalid.

```ruby
SmartWire::Client.connect(host:, database:, user:, password: nil, port: 5480,
  security_level: 0, kerberos: false, ssl_verify: 'none', ssl_root_cert: nil,
  local_data_dir: nil, require_forward_secrecy: false, unload_overwrite: false,
  unload_timestamp: false, connect_timeout: 30, tcp_keepalive: true,
  tcp_keepalive_idle: 60, tcp_keepalive_interval: 15, tcp_keepalive_count: 4,
  drain_seconds: 60, char_varchar_encoding: 'latin9', json_encoding: 'auto', autocommit: true,
  on_notice: nil, typed: false, session: nil, on_connect: nil) # => SmartWire::Client
```

| Keyword | Type | Default | Meaning |
|---|---|---|---|
| `host:` | String | required | Appliance host name. With `kerberos: true`, the fully qualified name in the appliance keytab. |
| `database:` | String | required | Database name. |
| `user:` | String | required | User name. |
| `password:` | String or nil | `nil` | Password. Ignored when `kerberos: true`. |
| `port:` | Integer | `5480` | TCP port, 1 to 65535. Anything else (also a String) raises `Error` before any network I/O. |
| `security_level:` | Integer | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. |
| `kerberos:` | true or false | `false` | Authenticate with the ticket cache (`kinit`) and not a password. The GSSAPI library loads at run time. |
| `ssl_verify:` | String | `'none'` | `'none'` encrypts and does not verify. `'ca'` validates the chain against `ssl_root_cert` or the system store. `'full'` adds a host name check. |
| `ssl_root_cert:` | String or nil | `nil` | PEM file with the appliance certificate or its CA. Setting it implies `'ca'`. |
| `local_data_dir:` | String or nil | `nil` (no limit) | The driver refuses an external-table path outside this directory. |
| `require_forward_secrecy:` | true or false | `false` | `true` refuses a TLS session without forward secrecy, before any authentication byte. Level 0 then asks for TLS. Level 1 is refused. |
| `unload_overwrite:` | true or false | `false` | `true` lets an unload replace an existing client file. Only `true` counts. |
| `unload_timestamp:` | true or false | `false` | `true` writes `NAME.YYYYMMDD-HHMMSS` when the name is taken. Overwrite wins. Only `true` counts. |
| `connect_timeout:` | positive Numeric, or nil | `30` | Seconds for the whole handshake. `nil` is no deadline. |
| `tcp_keepalive:` | true, false, or a String (`'true'`, `'1'`, `'yes'`, `'on'`, `'false'`, `'0'`, `'no'`, `'off'`) | `true` | TCP keepalive. Any other value raises `Error`. |
| `tcp_keepalive_idle:` | Integer | `60` | Idle seconds before the first probe. 1 to 32767. |
| `tcp_keepalive_interval:` | Integer | `15` | Seconds between probes. 1 to 32767. |
| `tcp_keepalive_count:` | Integer | `4` | Unanswered probes before the OS drops the link. 1 to 127. |
| `drain_seconds:` | positive Numeric | `60` | No-data limit while a stream ends early. |
| `autocommit:` | true or false | `true` | `false`: the driver sends BEGIN before a statement (#983). |
| `on_notice:` | a Proc or nil | `nil` | Gets each NOTICE text (#983). |
| `typed:` | true or false | `false` | `true`: Ruby values in place of Strings (#983). |
| `on_connect:` | a Proc or nil | `nil` | Runs with the new `Client` after the login. A failure closes the connection. A transaction left open raises. See [Transactions](#transactions-notices-batch-pool-and-typed-values-983). |
| `session:` | Hash or nil | `nil` | Session settings (#983, #102). See [Session settings](#session-settings-983-contract-102). |
| `char_varchar_encoding:` | String or Symbol | `'latin9'` | The encoding of the stored bytes of `CHAR`, `VARCHAR` and `VARFIXEDCHAR` columns. See [Encoding of CHAR and VARCHAR](#encoding-of-char-and-varchar-950). An unknown value raises `Error` before any network I/O. |
| `json_encoding:` | String or Symbol | `'auto'` | How the driver decodes `JSON`, `JSONB` and `JSONPATH` values: `auto` (UTF-8, else LATIN9), `utf8` or `latin9`. See [Encoding of JSON, JSONB and JSONPATH](#encoding-of-json-jsonb-and-jsonpath-1063). An unknown value raises `Error` before any network I/O. |

See [Large results: stream the rows](#large-results-stream-the-rows-816).

```ruby
c = SmartWire::Client.connect(host: 'nps-host', database: 'DEVELOPMENT',
      user: 'admin', password: 'secret', security_level: 3,
      ssl_verify: 'ca', ssl_root_cert: '/etc/smartwire/appliance.pem',
      require_forward_secrecy: true)
```

### SmartWire::Client

| Member | Returns | Purpose and errors |
|---|---|---|
| `query(sql)` | `SmartWire::Result`, or `nil` | Run SQL. `nil` for DDL and DML: read `last_update_count`. Raises `Error` for empty SQL, for a SQL text with two or more row sets (`Error#results` holds every result), for a failed transaction (`TransactionAbortedError`) and for a server error. |
| `query_params(sql, params)` | as `query` | Run SQL with `?` placeholders. `params` is an Array. `nil` is SQL NULL. A Time or DateTime binds with microseconds. A Float binds as the shortest text that reads back equal. NaN, infinity, Rational and Complex raise `Error`. |
| `query_multi(sql)` | Array of `Result`, one per statement | Every result, in order. When a statement fails, the error holds the earlier results in `Error#results`. |
| `do(sql)` | Integer | Run DDL or DML. Returns the affected rows, `0` when the tag has none. |
| `each_row(sql, timeout: nil) { \|row\| ... }` | Integer (rows), or a `RowStream` without a block | Stream the rows with flat memory. `timeout:` is positive seconds that the driver waits for the server, or `nil`. Raises `QueryTimeoutError` when it passes. |
| `stream_columns` | Array of `SmartWire::Column`, or `nil` | Columns of the open or last stream. |
| `transaction { \|c\| }`, `begin_transaction`, `commit`, `rollback` | block value, `nil` | Transactions (#983). |
| `autocommit`, `autocommit=` | true or false | `false`: the driver sends BEGIN before a statement. |
| `in_transaction?`, `transaction_failed?`, `closed?` | true or false | The state of the connection. |
| `status_message` | String or `nil` | The command tag of the last statement of the last call that completed. |
| `call_procedure(name, *params)` | `Result` or `nil` | `CALL name(?, ...)` with bound values and a checked name. |
| `notices`, `on_notice { \|text\| }` | Array of String | The notices of the last call; a handler for each notice. |
| `prepare(sql)` | `SmartWire::Statement` | A checked template with `?` placeholders. |
| `execute_batch(sql, sets)` | Array of Integer | One count per set; one transaction under autocommit. |
| `typed`, `typed=` | true or false | `true`: Ruby values in place of Strings. |
| `query_timeout`, `query_timeout=` | Numeric | Seconds of server wait per statement; `0` is no limit. |
| `session_settings` | Array | The applied session settings with their sources. |
| `load_rows(table, rows, columns: nil, schema: nil, create: 'if_missing', max_errors: 0)` | `SmartWire::LoadResult` | Load rows (Arrays or Hashes) with one external-table INSERT. See [Bulk load](#bulk-load-catalog-and-loadmd-section-7). |
| `load_csv(table, path, header: true, delimiter: ',', quote: '"', columns: nil, schema: nil, create: 'if_missing', max_errors: 0)` | `SmartWire::LoadResult` | Load a UTF-8 CSV file with one external-table INSERT. |
| `cancel` | `true` or `false` | Ask the server to stop the running statement. Safe from another thread. `false` when no statement runs. The statement raises the server's cancel error (`Query was cancelled.`). `true` also when the driver holds the cancel: see [No cancel after the complete answer](#no-cancel-after-the-complete-answer-983). |
| `close` | `nil` | Close the connection. Drains an open `RowStream` first. Raises `Error` inside an `each_row` block. |
| `render_params(sql, params)` | String | The SQL text with the parameters bound. It sends nothing. Raises `Error` when the counts differ. |
| `last_update_count` | Integer | Affected rows of the last call. For a multi-statement text, the total of the INSERT, UPDATE and DELETE counts. `-1` when none. |
| `last_commit_outcome` | `:rolled_back`, `:unknown`, `:committed`, or `nil` | What an interrupt (Timeout, Interrupt) during a COMMIT left behind. |
| `host`, `database`, `user` | String | The connection values. |
| `unload_overwrite`, `unload_timestamp` | true or false | Read and write. Same meaning as the connect keywords. |
| `drain_seconds` | Numeric | The drain timeout of this connection. |
| `SmartWire::Client.drain_seconds` (class setting) | Numeric, default `10` | Seconds that the driver reads the answer of a cancelled statement before it closes the connection. A different limit from `drain_seconds:`. |

Transactions have methods (#983, see [Transactions, notices, batch, pool](#transactions-notices-batch-pool-and-typed-values-983)). `BEGIN`, `COMMIT` and `ROLLBACK` as SQL also work: the driver follows the server tags. After a statement fails in a transaction, the driver refuses every statement but `ROLLBACK` with `TransactionAbortedError`. A Timeout from `Timeout.timeout` during a statement cancels it, and the connection stays usable. `query()` and `query_multi()` refuse `SET DATESTYLE`.

```ruby
res = c.query('SELECT id, name FROM customers')
res.columns.map(&:name)            # ["ID", "NAME"]
res.rows.each { |id, name| puts "#{id} #{name.inspect}" }

c.query_params('SELECT * FROM customers WHERE name = ?', ["O'Brien"])
n = c.do('DELETE FROM t WHERE id < 10')

c.query_multi('SELECT 1 AS a; SELECT 2 AS b').map { |r| r.rows }   # [[["1"]], [["2"]]]
c.cancel   # from a watchdog thread
c.close
```

### SmartWire::Result and SmartWire::Column

| Member | Returns | Purpose |
|---|---|---|
| `Result#columns` | Array of `Column` | The columns. Empty for DDL and DML. |
| `Result#rows` | Array of Arrays of String or nil | The rows in column order. |
| `Result#tag` | String or nil | Command tag, for example `"INSERT 0 5"`. `nil` when the server sent none. |
| `Result#update_count` | Integer | Affected rows from the tag, `-1` when it has none. |
| `Result#row_set?` | true or false | `true` for a statement that returned a row description (a SELECT, also with 0 rows). |
| `Result#column_index(name)` | Integer or nil | Index of a column, case-insensitive. |
| `Column#name`, `Column#oid` | String, Integer | Column name and PG-style type OID. |

### SmartWire::RowStream

Returned by `each_row` without a block. It includes `Enumerable`.

| Method | Returns | Purpose |
|---|---|---|
| `next` | row (Array) | The next row. Raises `StopIteration` at the end. Raises `ConnectionLostError` after the connection closed, and `Error` after another statement ended the stream. |
| `each { \|row\| }` | self | Read every row. A `break` ends the stream early. |
| `columns` | Array of `Column`, or `nil` | Columns. `nil` before the first row arrives. |
| `close` | `nil` | End the stream. The driver reads the rest and drops it, and sends no cancel. Any thread may call it. Raises `ConnectionLostError` when the rest does not arrive within `drain_seconds`. |
| `closed?` | true or false | `true` when the stream is no longer open. |
| `reading?` | true or false | `true` while a thread reads a row through `next`. |

### Errors

All driver errors are `SmartWire::Error` (a `StandardError`) or a subclass.

| Class | SQLSTATE | When |
|---|---|---|
| `SmartWire::Error` | from the server text, or `nil` | The base class. `sqlstate` is the code. `sqlstate_rule` is the `rule_order` of the `error-rules.json` row that gave it. `results` holds the earlier results of a failed `query_multi`. The message is the server text, unchanged. |
| `SmartWire::TransactionAbortedError` | `25P02` | A statement was refused in a failed transaction. Send `ROLLBACK`. |
| `SmartWire::TransactionRolledBackError` | `40000` | A `COMMIT` did not commit. |
| `SmartWire::CommitOutcomeUnknownError` | `08007` | The connection was lost after a `COMMIT` went out. The server may or may not have committed. |
| `SmartWire::ConnectionLostError` | none | The server closed the connection, or a stream lost it. |
| `SmartWire::ConnectTimeoutError` | none | The `connect_timeout:` deadline ended the handshake. |
| `SmartWire::QueryTimeoutError` | `57014` | The `timeout:` of `each_row` ended the statement. |
| `SmartWire::CompletedAfterTimeoutError` | 01000 | The timeout expired, but the statement completed before the cancel took effect. It was not cancelled. |
| `SmartWire::CharDecodeError` | `22021` | The bytes of a value are not valid UTF-8: a `CHAR` or `VARCHAR` value with `char_varchar_encoding: 'utf8'`, a JSON value with `json_encoding: 'utf8'`, an `NCHAR` or `NVARCHAR` value, or a text-row value. The connection stays usable. |
| `SmartWire::CatalogError` | none | A catalog read cannot give a true answer: no such object, a wrong parameter, or a DDL rule that refuses the object. See [Catalog API and DDL reconstruction](#catalog-api-and-ddl-reconstruction-1017). |
| `SmartWire::LoadArgumentError` | none | A load call cannot run: a bad argument, a refused name, two names for one column, a row of the wrong shape. Nothing is sent. |
| `SmartWire::LoadRulesError` | none | `bulk-load.json` cannot be read, has a value that the driver does not know, or has no rule for the case. |
| `SmartWire::LoadValueError` | none | A row value cannot load. The message names the row and the column, never the value. Nothing is sent. |
| `SmartWire::BadRowsError` | none | The server logged more bad rows than `max_errors:`. Nothing is loaded. `bad_rows` lists the rows, `sent` is the rows sent. |
| `SmartWire::Kerberos::Unavailable` | none | No usable GSSAPI library is installed. Inherits `StandardError`. |
| `SmartWire::Kerberos::Error` | none | A GSSAPI call or the Kerberos exchange failed. Inherits `StandardError`. |

`SmartWire.error_rule(text)` gives the first active `error-rules.json` row whose `match` is in the text, or `nil`. See [SQLSTATE of a server error](#sqlstate-of-a-server-error-817).

```ruby
begin
  c.query('SELECT * FROM no_such_table')
rescue SmartWire::Error => e
  puts "#{e.sqlstate} #{e.message}"   # 42P01 ...
end
```

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `?` parameters | ✅ |
| Catalog API and DDL reconstruction (`client.catalog`, #1017) | ✅ |
| JSON, JSONB and JSONPATH: UTF-8, else LATIN9 (`json_encoding:`, #1063; NPS 11.2) | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level:` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| Forward-secrecy check (`require_forward_secrecy:`, #134) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

Connect errors (#238): `security_level:` must be an Integer from 0 to 3. Any
other value raises `SmartWire::Error` before any network I/O. A failed login
gives the server reason, for example `Database "X" does not exist.`. `connect_timeout:` (#271, default 30 s, `nil`
for none) bounds the whole handshake: a server that stops in the middle of
the login fails the connect and does not block it for ever.

A failed local-file load (#292, `REMOTESOURCE`; a file that cannot be opened,
or a path that `local_data_dir` refuses) raises `SmartWire::Error` with the
local reason and the server text. The connection stays open for the next
statement. The driver sends the fixed 12-byte EXTAB_ERROR frame, because NPS
reads exactly 12 bytes and takes a longer frame as a new command. A server
that does not end the statement gets two cancels (half and full of
`SmartWire::Client.drain_seconds`), then the close.

TCP keepalive (#257): NPS sends no signal when a connection dies, and the
Linux default waits 2 hours before the first probe. The driver turns keepalive
on by default, so a dead server of an idle connection is found in about 2
minutes.

| Option | Default | Meaning |
|---|---|---|
| `tcp_keepalive:` | `true` | `false` leaves the socket at the OS defaults. |
| `tcp_keepalive_idle:` | `60` | Seconds of idle time before the first probe (1 to 32767). |
| `tcp_keepalive_interval:` | `15` | Seconds between probes (1 to 32767). |
| `tcp_keepalive_count:` | `4` | Probes without an answer before the OS drops the link (1 to 127). |

Ruby sets `TCP_KEEPIDLE` (`TCP_KEEPALIVE` on macOS), `TCP_KEEPINTVL` and
`TCP_KEEPCNT` where the platform has them. An option that the platform lacks
gives one WARNING, and the OS default stays (older Windows cannot set the
count). A link that keepalive finds dead is a lost connection: the statement
raises, and a COMMIT in flight raises `CommitOutcomeUnknownError`.

Transactions, empty SQL and multi-statement SQL (#237): NPS sends no
transaction status, and after an error inside a transaction it ignores every
later statement without an error. The driver follows the transaction itself.
After a statement fails inside a transaction, every statement except
`ROLLBACK` raises `SmartWire::TransactionAbortedError` (`sqlstate` 25P02) and
is not sent. `COMMIT` then sends `ROLLBACK` in its place and raises
`SmartWire::TransactionRolledBackError` (`sqlstate` 40000). A timeout or a
cancel inside a transaction leaves it failed when the server answers the
cancel with an error. If the statement finished before the cancel arrived,
the transaction stays open and the statement is part of it: call `ROLLBACK`
after a timeout when you do not want it. Empty or blank SQL raises
`SmartWire::Error` and sends nothing. `c.query` gives the one row set of the
text. When two or more statements return rows, `c.query` raises
`SmartWire::Error` (#487): the server ran every statement, and
`error.results` holds all the results. `c.do` gives the TOTAL row count of the INSERT, UPDATE and DELETE
statements of the text (`insert 3 rows; update 2 rows; select 1` gives 5); a
text with none of them gives the count of the last statement (#635). Before
#635 it was always the count of the last statement. `c.query_multi(sql)` gives one `Result` per
statement, in order, each with `tag` and `update_count`. If a statement fails,
the call raises its error, and `error.results` holds the results of the
statements before it.

COMMIT outcome (#252): a `COMMIT` that the server answers with `ROLLBACK`
raises `SmartWire::TransactionRolledBackError` (`sqlstate` 40000), also as a
later statement of a multi-statement text. When the connection is lost after
the `COMMIT` went out and before its answer arrived, the driver raises
`SmartWire::CommitOutcomeUnknownError` (`sqlstate` 08007): the server may have
committed, so read the data again before you retry. A `COMMIT` tag that
arrived before the loss means committed. A `COMMIT` answered with the NOTICE
"transaction is aborted, COMMIT ignored" (#282) was rolled back by the server:
it raises `SmartWire::TransactionRolledBackError` (`sqlstate` 40000) with the
notice text.

```ruby
first, second = c.query_multi('SELECT 1 AS a; SELECT 2 AS b')
```

Cancel and timeout (#188): `c.cancel` (safe from another thread) asks the
server to stop the running statement, which then fails with
`Query was cancelled.`. A `Timeout.timeout`, `Interrupt` or `Thread#raise`
during a statement does not close the socket, because NPS 7.2 restarts when
a client closes mid-query. The driver sends the NPS cancel request on a new
connection (in plaintext, as NPS requires; it carries only the session key),
reads the answer to its end within 10 s, rolls back a transaction that a
cancelled `BEGIN` or `COMMIT` left open, and then raises the original
exception. Only if that fails does it close the connection. If the
statement has not ended after 5 s, the driver sends the cancel request once
more, because a first cancel can be lost. The cancel request goes to the
connected peer address, not to a new DNS lookup. `c.close` while a statement
runs in another thread cancels and drains that statement first.

Forward secrecy (#134): NPS 7.2 negotiates TLS 1.2 with RSA key exchange
(`AES256-SHA256`). A recorded session of that kind can be decrypted later with
the server's RSA key. The driver writes one warning per such connection to
`$stderr`. Pass `require_forward_secrecy: true` to refuse the session: the
driver closes the socket before any authentication byte and raises
`SmartWire::Error` with the protocol and cipher. The option also needs a TLS session. With it, `security_level:` 0 asks
for TLS as level 2 does, level 1 is refused before any network I/O, and a
server that declines TLS is refused before any authentication byte.

External tables (`REMOTESOURCE 'odbc'`):

```ruby
c.do("CREATE EXTERNAL TABLE '/data/out.dat' " \
     "USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM t")
```

Install the gem from [RubyGems](https://rubygems.org/gems/smartwire): `gem install smartwire`.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM®, Netezza® and PureData® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

After a Timeout or an Interrupt (Ctrl-C) during COMMIT, `client.last_commit_outcome` is `:rolled_back`, `:unknown` or `:committed`. A Timeout also raises 40000 or 08007; an Interrupt stays an Interrupt (#298).
