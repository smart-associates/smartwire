# smartwire_async - async-native Python driver for IBM® Netezza®

What asyncpg is to PostgreSQL, **smartwire_async** is to Netezza: the NPS wire
protocol implemented directly on asyncio - no threads, no thread-pool
bottleneck, no ODBC, and **zero dependencies** (pure standard library,
Python ≥ 3.9). Built for FastAPI/Quart/aiohttp services that need to
stream warehouse data at high concurrency (`conn.stream()`, flat memory, #816).

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) - with both exercised concurrently on a single
event loop, because that is the point.

## Install

Install it from PyPI. It has no dependencies.

```bash
pip install smartwire-async
```

The PyPI project is `smartwire-async`. The import name is `smartwire_async`.
To install the source of a checkout instead, run
`pip install /path/to/smartwire-drivers/smartwire-python-async`.

The first PyPI release is 0.3.29. Before, the driver was only in the
repository: a source install shows a version from 0.2.0 to 0.3.28. Each
section below names the version that brought its feature.

## Quick start

```python
import smartwire_async

async def main():
    conn = await smartwire_async.connect(host="nps-host", database="DEVELOPMENT",
                                    user="admin", password="secret")

    res = await conn.query("SELECT id, name FROM customers")
    for row in res.rows:          # typed values; None = SQL NULL (#453)
        print(row)

    # injection-safe '?' parameters
    res = await conn.query_params(
        "SELECT * FROM customers WHERE name = ?", ["O'Brien"])

    n = await conn.execute("UPDATE customers SET active = false")

    await conn.close()
```

One in-flight statement per connection (the protocol is request/response);
open a connection per task, or several, and `asyncio.gather` them - the
asyncpg model.

## Statements, notices and transactions

- `query(sql)` runs ONE statement and returns one `Result`. SQL text with
  more than one statement raises `SmartWireError`: the server has run all
  of them, and `e.results` holds every result.
- `query_all(sql)` runs SQL text with one or more statements and returns
  one `Result` per statement, in order. On an error in statement k,
  `e.results` holds the results before k.
- `execute(sql)` returns the affected-row count. For SQL text with several
  statements it is the TOTAL of the INSERT, UPDATE and DELETE statements
  (`insert 3 rows; update 2 rows; select 1` gives 5). A text with none of
  them gives the count of the last statement. Before, `execute()` raised
  for a text with more than one statement (#635).
- Empty or blank SQL raises `SmartWireError` and the driver sends nothing.
- `Result.notices` holds the server notices of a statement, for example
  the plan of `EXPLAIN` and the answer of `SHOW`. `conn.notices` holds the
  notices of the last call. Both keep at most 100.
- `Result.command_tag` holds the server tag, for example `INSERT 0 5`.

```python
async with conn.transaction():          # commits at the end of the block,
    await conn.execute("INSERT ...")    # rolls back if the block raises

await conn.begin()
await conn.execute("UPDATE ...")
await conn.commit()                     # or await conn.rollback()
```

`conn.transaction()` (0.3.30) follows these rules:

- NPS has no savepoints. A nested block raises `SmartWireError`
  (`sqlstate` `25001`). So does a block that starts while a transaction is
  open or failed: its `COMMIT` would commit the work of the caller too.
  Nothing is sent.
- Inside the block, `commit()`, `rollback()` and SQL text with a `COMMIT`,
  `END`, `ROLLBACK` or `ABORT` statement raise. Only the end of the block
  ends the transaction. SQL text that has these words only in a literal,
  a comment or a name runs.
- When a statement of the block failed and the block swallowed the error,
  the end of the block rolls back and raises `TransactionRolledBackError`
  (`sqlstate` `40000`, a subclass of `SmartWireError`).
- When the block raises, the driver rolls back and the error of the block
  propagates. A `ROLLBACK` that fails then is a WARNING in the log; it does
  not replace the error of the block.
- On a pooled connection the block gives the pooled connection itself.

Without `begin()` each statement commits on its own. SQL text `BEGIN`,
`COMMIT` and `ROLLBACK` share the state of the API (`conn.in_transaction`).
After an error inside a transaction, NPS ignores later statements and
answers `COMMIT` with a rollback, with no error. The driver therefore:

- refuses every statement except `ROLLBACK` with `sqlstate` `25P02` and
  does not send it;
- answers `COMMIT` (API or SQL text) with a `ROLLBACK` and raises with
  `sqlstate` `40000`.

A `COMMIT` (API or SQL text, also `COMMIT WORK` and `END`) whose answer has
the tag `ROLLBACK` or the notice `COMMIT ignored` raises with `sqlstate`
`40000`: the server rolled back. When the connection is lost before the
`COMMIT` answer arrives, the driver raises `CommitOutcomeUnknownError`
(`sqlstate` `08007`): the server may have committed. Read the data again
before you run the transaction again. The driver sends nothing on the dead
connection. `commit()` on a closed connection raises.

When a `commit()` is cancelled (a task cancel or `asyncio.wait_for`), treat
the outcome as unknown: the COMMIT may still complete on the server while
the driver drains its answer. Read the data again before you retry.

## Large results: stream() (0.3.24, #816)

`query()` and `query_all()` keep the whole result in memory. For a large
SELECT, use `stream()`. It gives the rows as you read them, and memory
stays flat (at most three batches of `fetch_size` rows, default 1000).

```python
async with conn.stream("SELECT id, name FROM big_table", timeout=60) as rows:
    async for row in rows:
        handle(row)
print(rows.result.command_tag)
```

To bind values, give them as the second argument (0.3.27, #978). The
binding is the one of `query_params()`: a string is quoted with every quote
doubled, and a bad value raises before anything is sent.

```python
async with conn.stream("SELECT id, name FROM big_table WHERE id >= ?", [last_id]) as rows:
    async for row in rows:
        handle(row)
```

- `stream()` runs ONE statement. A text with more statements raises.
- While a stream is open, the connection is busy: another call raises
  "connection busy". Read the stream to its end, or close it.
- A close before the end (the end of `async with`, or `await rows.aclose()`)
  sends no cancel request. It reads the rest of the answer and drops it.
  The socket never closes in the middle of an answer (NPS 7.2 restarts,
  #188). The connect option `drain_timeout` (default 60 s) limits the
  time with no message from the server. The limit starts again at each
  message, and it also applies before the first message. When it passes,
  the driver closes the connection and `aclose()` raises `SmartWireError`
  with sqlstate `08006`: the server may still run the statement, and it
  rolls back an open transaction. A sort longer than `drain_timeout` fails
  this way: raise the option when you expect long sorts, for example
  `connect(..., drain_timeout=600)`. To stop a long query early, cancel your task or use
  `timeout`.
- `conn.close()` with an open stream reads the rest the same way, with no
  cancel request. The next read of the stream raises "the connection was
  closed before the end of the stream".
- A cancel of your task during a stream sends the cancel request, then
  drains. Inside a transaction it drains with no cancel.
- `timeout` counts only the time that you wait for the server. Your own
  time between two rows does not count. When it expires, the driver
  cancels the statement and raises `SmartWireError` with sqlstate `57014`.
  When the cancel request cannot be sent, the stream reads on with no
  limit. Without a cancel key from the server, a stream with a timeout is
  refused before the send.
- A `break` out of a plain `async for` drops the stream: the driver reads
  the rest when Python collects it, and logs a warning. `async with` or
  `aclose()` is the clear way.

## Server errors and SQLSTATE (0.3.24, #817)

NPS sends an error as text only. The driver maps the text to a SQLSTATE
with `error-rules.json`, the same file as the sync Python driver. A missing
table gives `e.sqlstate == "42P01"`, `e.sqlstate_source == "rule"`, and
`e.rule` (the rule number). The message text stays the server's text. A
text that no rule matches gives `None` in all three attributes.

## Cancel and timeout

`asyncio.wait_for(conn.query(sql), timeout)` and a task cancel stop the
caller at once. The driver then does these steps in a background task:

1. It sends the NPS cancel request for the running statement (a new
   plaintext connection to the same port, with the session key from the
   login). NPS ends the statement with `Query was cancelled.`
2. It reads the rest of the answer, for at most 10 s from the start of
   the cancel request. When no answer has come at 5 s, it sends the cancel
   request once more.
3. It closes the connection only if step 2 fails.

When no cancel request goes out (the server sent no cancel key, or the
cancel connection fails at the start and again at 5 s), no time limit
applies: the driver reads the answer to its end, however long the
statement runs. It never closes the socket mid-query.

The connection stays busy until these steps end. The next call on it waits
for them and then runs. If a `transaction()` block was cancelled, the driver
rolls the transaction back after the drain. `close()` during a running
statement also cancels and drains first.

The reason: NPS 7.2 aborts the backend and restarts the whole system when a
client closes its socket while a query runs.

### No cancel after the complete answer (0.3.28, #1051)

A cancel request that reaches NPS after the end of the statement finds an
idle session. Inside a transaction, NPS 11.2 then aborts the transaction
(measured). So the driver does not send the cancel request of a timeout or
a task cancel while the answer can already be complete in its buffers:

- The cancel request goes out at once when the driver waits for the
  server, when a cancel request already went out for the statement, or
  while an external-table load sends its file.
- Otherwise the driver holds the cancel request and reads the bytes that
  are already received. When it reads the end of the answer, it sends
  nothing: `query()` returns the rows, and the transaction stays good.
- The held cancel request goes out when 5 ms bring no new byte, after
  8 MiB or 1 s of reads with no end of the answer, or 30 s after the
  timeout (a timer, also when the caller of a stream stopped reading).

A cancel request and the end of the answer can still cross. Inside a
transaction the driver then reads the late error of the server, marks the
transaction failed and raises sqlstate `57014`; `e.results` holds the
rows. The connection stays open. `commit()` of such a transaction raises
sqlstate `40000` (rolled back), never a commit. Call `rollback()`.

Run `await conn.close()` before the event loop ends. At the end of
`asyncio.run()` the loop cancels every task that still runs, also a drain.
The driver must then close the socket while a query may still run, and it
logs a WARNING. A protocol or decode error
still closes the connection at once, because the stream position is unknown.

## Session settings and query_timeout (0.3.27, #978)

The driver reads the shared catalog `session-settings.json` with the same
rules as smartwire-python (`docs/session-settings.md`): the machine file,
the user file, the `SMARTWIRE_SESSION_*` environment variables and
`connect(session=...)`, in that order of precedence.

```python
conn = await smartwire_async.connect(..., session={
    "time_zone": "Europe/Warsaw", "client_application_name": "etl",
    "priority": "normal", "query_timeout": 300})
```

- A bad name, value or file raises `SmartWireError` before any network I/O.
- After login the driver first sends `SET CLIENT_VERSION = 'Release 12.0.5.0'`,
  the value of every smartwire driver (#1024). Without it, NPS 11.2 refuses
  JSON, JSONB and JSONPATH values ("Client does not support JSON
  datatype"). With it, they come as text, with their own type names.
- Then the driver runs one `SET` for each setting, in catalog order.
  A failed `SET` fails `connect()`, and the driver closes the socket.
- `query_timeout` (seconds, 0 = no limit) is a client setting. It becomes
  `conn.query_timeout`, which you can also set. The limit applies to the
  SQL text of one call as a whole: for text with more than one statement,
  all statements together. A call that runs longer is cancelled with the
  NPS cancel request and drained to its end (as in
  [Cancel and timeout](#cancel-and-timeout)). Then the call raises
  `SmartWireError` with sqlstate `57014`, and the connection stays usable.
  When the cancel request cannot be sent, the driver logs a WARNING and the
  statement runs on: the call gives its result, or raises its own error,
  never `57014`.
  It applies to `query()`, `query_all()`, `execute()`, `query_params()` and
  each set of `executemany()`. It is the default `timeout` of `stream()`.
  SQL text with BEGIN, COMMIT, ROLLBACK, ABORT, END or START is never timed
  out: a cancel there leaves the outcome of the transaction unknown.
  Without a cancel key from the server, a statement or a `stream()` with a
  timeout is refused before the send.

## Batches: executemany() (0.3.27, #978)

```python
n = await conn.executemany("INSERT INTO t VALUES (?, ?)", rows)
```

`rows` is any iterable of lists or tuples, read lazily. Each set goes
through the same quoting as `query_params()`. Two or more INSERT, UPDATE or
DELETE sets in autocommit run in ONE transaction with one COMMIT (a commit
per row is slow on NPS). A failure at set k then rolls back every set. In a
transaction that you opened, the sets run in it, and you decide the
COMMIT. The error names the failed set and states what is committed;
`e.executemany_failed_set` and `e.executemany_rowcount` carry the same
facts. `conn.notices` holds the notices of every set.

## Connection pool (0.3.27, #978)

```python
async with smartwire_async.create_pool(host="nps-host", database="DEV", user="etl",
                                       password=pw, min_size=1, max_size=10) as pool:
    async with pool.acquire() as conn:
        rows = (await conn.query("SELECT 1")).rows
```

- The other keyword arguments of `create_pool()` go to `connect()`.
- `acquire()` gives the most recently released idle connection, or opens
  a new one up to `max_size`. At `max_size` it waits; after
  `acquire_timeout` (default 60 s) it raises `SmartWireError`.
- A connection that was idle for `health_check_after` seconds (default 30;
  `None` = never) gets `SELECT 1` first. A failed check closes it, and the
  pool takes another one.
- `release()` (the end of `async with`) reads an open stream to its end,
  waits for a cancel drain, rolls back an open or failed transaction, and
  puts `query_timeout` back to the session value. A connection that cannot
  be made clean is closed, never given to the next caller.
- The pool cannot undo `SET` statements or temporary tables. So a
  connection that ran `SET`, `ALTER SESSION`, `CALL`, `EXEC`, `EXECUTE`,
  `CREATE TEMP TABLE`, `SELECT ... INTO TEMP` or a statement that the
  driver does not know is closed at `release()`, and the next caller gets
  a new connection (0.3.28). The rule fails closed: a statement is clean
  only when the driver knows that it cannot change the session. After a
  statement that changes the session in a way the driver cannot see (a
  procedure called inside a `SELECT`), call `conn.mark_session_dirty()`.
  Use `session=` for settings that every connection needs.
- `pool.stats()` (0.3.30) gives one dict: `size`, `idle`, `in_use`,
  `min_size`, `max_size`, `waits` (calls of `acquire()` that had to wait),
  `timeouts` (calls that raised the pool timeout), `discarded`
  (connections that `release()` closed instead of keeping) and `closed`.
  The counts only grow.
- `on_connect=` goes through `create_pool()` to `connect()` and runs for
  each new connection (see "Small API items" below). Its statements are the
  base state of the connection: the pool does not count them as a session
  change.
- Do not use a connection after you released it: the pool gives the same
  object to the next caller.
- `close()` (the end of `async with`) closes the idle connections at
  once. A connection in use closes when you release it.

## TLS version floor

The driver offers TLS 1.2 and TLS 1.3 only, with OpenSSL security level 1.
It still offers `AES256-SHA256`, the suite that NPS 7.2 negotiates. An NPS
7.x rack that sets only `ssl = true` offers only SSLv3 or TLS 1.0, so the
TLS connection fails with an error that names the fix: set
`enable_tls_v12 = true` in `$NZ_DATA_DIR/postgresql.conf` and restart NPS.
The driver never goes on in cleartext after a failed TLS handshake.

## TLS forward secrecy

After the TLS handshake the driver checks the session. TLS 1.3 and an
ECDHE or DHE key exchange have forward secrecy. NPS 7.2 negotiates
`TLSv1.2 AES256-SHA256`, which uses RSA key transport: anyone who later
gets the server's RSA key can decrypt a recorded session. NPS 11.2
negotiates `ECDHE-RSA-AES256-GCM-SHA384`.

- Default: the driver connects and logs one WARNING per connection
  (logger `smartwire_async`).
- `require_forward_secrecy=True`: the driver refuses such a session and
  closes the socket before the login sends a user name, a password or a
  Kerberos token.
- The option demands TLS. At the default `security_level=0` it asks the
  server for TLS, as level 2 does. When the server declines TLS, the
  driver refuses before any login byte. With `security_level=1` (never TLS) it refuses
  before any network I/O. Cleartext is worse than TLS without forward
  secrecy.

## Dead connection detection and failed loads

- TCP keepalive is on by default (#257): `tcp_keepalive=True`,
  `tcp_keepalive_idle=60`, `tcp_keepalive_interval=15`,
  `tcp_keepalive_count=4`. NPS sends no signal when a connection dies, and
  the OS default waits over 2 hours. Pass `tcp_keepalive=False` to turn it
  off. The names are the same as in the smartwire (sync) driver.
- A load from a client file that the driver cannot read (a missing file, a
  read error, a refused path) raises `SmartWireError` with the local reason
  and the server text, and keeps the connection (#292). The server gets a
  fixed 12-byte frame with no path and no errno. If the server does not end
  the load, the driver sends a cancel at 5 s and at 10 s, then closes.
- A wrong database name shows the server's reason in the connect error
  (#273).

## Client files of an unload or a load log (#656)

The server names the client file of an unload. An unload never replaces
a file that exists: the query raises `SmartWireError` with the path, and
the file stays as it was. `connect(unload_overwrite=True)` replaces the
file, but never through a symbolic link. `connect(unload_timestamp=True)`
writes the data to `NAME.YYYYMMDD-HHMMSS` (local time), then `.2`, `.3`,
..., with a WARNING and a notice that name the new file; overwrite wins.
A FIFO is opened without create
or truncate, and the driver writes only when the opened handle is a FIFO.

A load log, bad-row or statistics file (`.nzlog`, `.nzbad`, `.nzstats`)
never replaces or extends a file that exists. The driver writes the new
file to a fresh name (`T.nzlog.2`, ...), and the WARNING and the notice
name it.

On Windows, `O_NOFOLLOW` does not exist: the link check of the open does
not apply there. Set `local_data_dir` on Windows to keep the server-named
files in one directory.

## Kerberos authentication

```python
conn = await smartwire_async.connect(host="nps-host.example.com", database="SYSTEM",
                                user="alice", kerberos=True)   # no password
```

Authenticates from the caller's Kerberos ticket cache (`kinit`) instead of
a password. `host` doubles as the SPN's host component
(`netezza/<host>@<REALM>`), so it must be the appliance's FQDN exactly as
it appears in its own keytab. Kerberos is a **runtime-only** capability —
implemented via `ctypes` against the system `libgssapi_krb5.so.2`, never
the `gssapi` PyPI package (which needs krb5-devel and a compiler at
install time). This adds **no new dependency**: a host with no Kerberos
runtime installs and runs password-auth connections identically; only an
actual `kerberos=True` connect attempt fails there, with a clear message.
`kerberos=True` is an explicit opt-in — if the server offers Kerberos
auth without it (or vice versa), you get an actionable error rather than
a silent fallback.

## Behaviour changes in 0.3.30

- **The named catalog functions fold a plain name.** `tables()`,
  `columns()`, `ddl()` and the other functions that take a name now fold a
  plain name and a plain LIKE pattern to the `identifier_case` of the
  server, as SQL does. Before, they used the name as it was. A caller that
  passes a stored mixed-case name (for example `MixedCase` from a list)
  must now put it in double quotes: `'"MixedCase"'`, with `""` for a double
  quote inside. This also applies to a pattern from
  `catalog.escape_like()`: write `'"' + catalog.escape_like(name).replace('"', '""') + '"'`.
  An upper-case stored name works with no change.
- **conn.transaction() refuses COMMIT and ROLLBACK in the SQL text.** A
  procedure body (`AS BEGIN_PROC ... END_PROC`) is exempt; the statements
  around it are not.

## Behaviour changes in 0.2.9

- **VARBINARY, BINARY and ST_GEOMETRY return `bytes` (#449).** Before, they
  returned Latin-1 text. A `bytes` parameter goes to the server as an `x'..'`
  literal.
- **Connect checks (#447).** A port outside 1 to 65535, or a string, boolean or
  float port, raises before any network call. `password=None` raises
  `SmartWireError`. A login that fails before the handshake ends (a Kerberos
  error or a TCP reset) raises `SmartWireError` and closes the socket.

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Kerberos authentication (`kerberos=True`, ticket-cache) | ✅ NPS 7.2 and NPS 11.2, both with a Kerberos-mapped user |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ NUMERIC(38) exact |
| Injection-safe `?` parameters | ✅ |
| Affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`security_level=` 2/3, incl. NPS 7 self-signed certs) | ✅ mid-stream start_tls |
| Concurrency | ✅ pure asyncio, zero threads; connection pool (`create_pool`) |
| Batches (`executemany`) | ✅ one transaction per DML batch |
| Session settings and `query_timeout` | ✅ shared catalog, as smartwire-python |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

PyPI: [smartwire-async](https://pypi.org/project/smartwire-async/).

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

## Typed values (0.3.9, #453)

Since 0.3.9, rows hold Python types, as the sync smartwire driver:
`int` (BYTEINT to BIGINT), `float` (REAL, DOUBLE), `bool`, `Decimal`
(NUMERIC), `date`, `time`, `datetime`, `bytes` (VARBINARY, ST_GEOMETRY) and
`str` for the other types. INTERVAL and TIME WITH TIME ZONE stay `str`.
NCHAR(n) is padded to n characters. A BC DATE or TIMESTAMP raises
`SmartWireError` (sqlstate 22008), because Python dates cannot hold it; the
connection stays usable. `connect(..., text_values=True)` gives every value
as `str`, the form of 0.3.8 and older. This is a breaking change.

## Row decode speed (0.3.30, #1112)

A table row is now decoded straight to its Python values. Before, each
value went through text (a number was printed and parsed again, a date went
through the calendar code and a regular expression), and each row cost four
socket reads. The values, the types and the errors do not change.
Measured on 1.5 million rows of 9 column types (median of 3 runs, NPS 7.2
hardware): SELECT * took 64 s and now takes 23 s (client CPU 63 s, now 19 s);
SELECT id of one column took 15 s and now takes 11 s (client CPU 13 s, now 11 s).

## Text encoding of CHAR and VARCHAR (#945)

NPS stores CHAR, VARCHAR and VARFIXEDCHAR as LATIN9 (ISO-8859-15). The
driver decodes them as LATIN9 by default. When your site stores other
bytes in these types, set `char_varchar_encoding` in `connect()`:

```python
conn = await smartwire_async.connect(host="nps-host", database="DEVELOPMENT",
                                     user="admin", password="secret",
                                     char_varchar_encoding="utf8")
```

- `latin9` (default; also `latin-9`, `iso-8859-15`): ISO-8859-15. `€uro Š ž œ Ÿ` reads back unchanged.
- `latin1` (also `latin`, `iso-8859-1`): ISO-8859-1. The same bytes read back as `¤uro ¦ ¸ ½ ¾`.
- `utf8` (also `utf-8`): UTF-8.

Case does not matter. NCHAR and NVARCHAR stay UTF-8. An untyped literal
(`select 'é'` from a table) decodes with this encoding too. Any other
value raises `SmartWireError` before any network I/O; the driver never
falls back to LATIN9. With `utf8`, bytes that are not valid UTF-8 raise
`SmartWireError` (sqlstate 22021) after the end of the answer. The message
names the column. The connection stays usable, and `e.results` keeps the
bad value as raw `bytes`. The driver never returns NULL, an empty string
or a replacement character for such a value.

NCHAR and NVARCHAR values, and the values of a query with no FROM (text
rows) other than the JSON types, are always UTF-8 (#997, 0.3.25). Bytes
that are not valid UTF-8 there raise `SmartWireError` (sqlstate 22021) in
the same way: after the end of the answer, with the column in the
message, the raw `bytes` in `e.results` and the connection usable. Before
0.3.25 such bytes became U+FFFD with no error. A 22021 is a client-side
read error: it does not mark an open transaction failed. A stream that you
close before it reaches the bad value does not raise.

### JSON, JSONB and JSONPATH (0.3.28, #1063)

NPS 11.2 has no fixed encoding for these types. When every character of a
value exists in LATIN9, the server sends LATIN9 bytes (`é` is `e9`). When
one character does not exist in LATIN9, the server sends the UTF-8 bytes of
the whole value. The answer has no marker for the encoding. The option
`json_encoding` in `connect()` selects the decode:

- `auto` (default): decode as UTF-8; when the bytes are not valid UTF-8,
  decode as LATIN9. This never raises 22021.
- `utf8` (also `utf-8`): strict UTF-8. Bytes that are not valid UTF-8 raise
  sqlstate 22021, as for NVARCHAR.
- `latin9` (also `latin-9`, `iso-8859-15`): always LATIN9.

Any other value raises `SmartWireError` before any network I/O.

Limit of the server: a LATIN9 value whose bytes are also valid UTF-8 reads
as the UTF-8 text with `auto`. Example: the stored text `Ã©` (bytes
`c3 a9`) reads as `é`. The bytes cannot show this case. When your site
stores only LATIN9 text in the JSON types, set `json_encoding="latin9"`.
NPS 7.2 has no JSON types.

## Catalog and DDL (0.3.28, #1011)

`smartwire_async.catalog` lists the objects of a database and writes the
CREATE statement of an object. Every query and every DDL rule comes from
the file `catalog-queries.json` in the package; the module holds no SQL.

```python
from smartwire_async import catalog

tables = await catalog.tables(conn, schema_pattern="ADMIN")       # a list of dict rows
cols = await catalog.columns(conn, "ORDERS", schema="ADMIN")
keys = await catalog.keys(conn, "ORDERS", schema="ADMIN")
print(await catalog.ddl(conn, "table", "ORDERS", schema="ADMIN"))
```

| Function | Result |
|---|---|
| `databases(conn, pattern=None)` | The databases. |
| `schemas(conn, pattern=None, database=None, include_system=False)` | The schemas of a database. |
| `tables(conn, pattern=None, schema_pattern=None, database=None, objtype_pattern=None, include_system=False)` | The tables. |
| `views(conn, pattern=None, schema_pattern=None, database=None, include_system=False)` | The views. |
| `columns(conn, relation, schema, database=None)` | The columns of one table or view, in column order. |
| `procedures(conn, pattern=None, schema_pattern=None, database=None)` | The stored procedures, one row for each overload. |
| `synonyms(conn, pattern=None, schema_pattern=None, database=None)` | The synonyms. |
| `sequences(conn, pattern=None, schema_pattern=None, database=None, include_system=False)` | The sequences. |
| `keys(conn, relation, schema, database=None)` | A dict with the lists `primary_key`, `unique_keys`, `foreign_keys` and `referencing_keys`. |
| `ddl(conn, kind, name, schema, database=None, **more)` | The DDL text of a `table`, `external_table`, `view`, `procedure`, `synonym` or `sequence`. |
| `ddl_statements(...)` | The same DDL as a list of statements, in run order. |
| `query(conn, key, **params)` | The rows of any query row of the file. |
| `server_version(conn)` | The NPS version as a tuple, for example `(11, 2, 1, 10)`. |

- All functions are coroutines. Each row is a `dict`; its keys are the
  lower-case column names of the query row in the file.
- A name follows the rule of an SQL statement (0.3.30). The functions that
  take a name (the lists, `columns`, `keys`, `external_table`, `ddl`,
  `ddl_statements` and `export_ddl`) fold a plain name, and a plain LIKE
  pattern, to the `identifier_case` of the server. NPS stores an unquoted
  name in upper case, so `columns(conn, "orders", "admin")` finds
  `ADMIN.ORDERS`. A name in double quotes keeps its case, with `""` as one
  quote: `'"MixedCase"'` finds `MixedCase`. A single quote inside is a
  normal character (`'"O'Brien"'`). The driver reads `identifier_case` once
  for each connection; a call with only quoted names reads nothing. The fold
  works on each character on its own: `icx_straße` becomes `ICX_STRAßE`, as
  NPS stores it. A server with an `identifier_case` that the file does not
  know raises `CatalogError`. `query()` is the generic call: it does not
  fold. A tool that lists objects and then asks for the DDL of each one must
  put each stored name in double quotes.
- A pattern is a LIKE pattern, and `None` matches every name.
  `catalog.escape_like(name)` gives the pattern that matches one name.
- A value goes through the literal rules of `query_params()`. The module
  checks and quotes a database name that becomes an identifier.
- A failed read raises `SmartWireError`. A lookup of an object that does
  not exist raises `catalog.ObjectNotFoundError`. A call never returns an
  empty list for a failed read.
- The table DDL has the columns, types, NOT NULL, DEFAULT, the constraints,
  `DISTRIBUTE ON` and `ORGANIZE ON`, then the comments. The rules refuse a
  temporary table with `catalog.CatalogError`. The `external_table` kind
  refuses a fixed-length or compressed external table in the same way.
- A procedure needs `arguments=`, the ARGUMENTS text of `procedures()`, for
  example `"(INTEGER, CHARACTER VARYING(20))"`. A sequence needs
  `database=`.
- To run the DDL, send each statement of `ddl_statements()` on its own: the
  body of a procedure holds `;` characters.
- A catalog call runs its queries one after the other on your connection.
  Do not use that connection in another task at the same time.

### Catalog extension: monitoring lists and DDL export (CATALOG-AND-LOAD.md)

New coroutines in `smartwire_async.catalog`. Each runs one query row of
`catalog-queries.json` and gives a list of `dict` rows.

```python
await catalog.table_sizes(conn, "ORD%", schema_pattern="ADMIN")   # ALLOCATED_BYTES, USED_BYTES, SKEW
await catalog.sessions(conn, user_pattern="ADM%")
await catalog.running_queries(conn)
await catalog.query_history(conn, user_pattern="ADM%")             # newest first
await catalog.users(conn)
await catalog.groups(conn)
await catalog.group_members(conn, group_pattern="ANALYSTS")
await catalog.functions(conn, "F%", schema_pattern="ADMIN")        # user-defined functions
await catalog.aggregates(conn, "A%", schema_pattern="ADMIN")
await catalog.objects(conn, "ORD%", objtype_pattern="VIEW")        # a search over all object types
await catalog.external_table(conn, "EXT1", "ADMIN")                # the options of one external table
print(await catalog.ddl(conn, "external_table", "EXT1", "ADMIN"))
statements = await catalog.export_ddl(conn, "ADMIN", objects=["table", "view"])
statements = await catalog.export_ddl(conn, "admin")               # a plain name folds: ADMIN
```

- `external_table()` raises `ObjectNotFoundError` when there is no such
  external table. The other lists may give an empty list.
- A user without the ADMIN privilege sees only some rows of the session,
  user and query history lists. That is a valid answer, not an error.
- `export_ddl(conn, schema, database=None, objects=None)` gives the DDL of
  one schema as a list of statements, in run order. The order comes from the
  `ddl.export` rows of the file, not from the code.
- `export_ddl` first reads the schema. A schema that does not exist raises
  `ObjectNotFoundError`. An empty `objects` list, or a text instead of a
  list, raises `CatalogError`. `objects` matches the kinds in any letter
  case.
- A rule that refuses an object (for example a fixed-length external table)
  stops the export with an error that names the object. The export never
  skips an object.
- `export_ddl` covers six kinds: `sequence`, `table`, `external_table`,
  `view`, `procedure` and `synonym`. It does not export functions,
  aggregates, libraries or materialized views.

## Small API items (0.3.30, CATALOG-AND-LOAD.md section 6)

```python
async def setup(conn):                       # a function or an async function
    await conn.execute("SET SCHEMA etl")

conn = await smartwire_async.connect(..., on_connect=setup)
r = await conn.callproc("etl.load_day", [date.today()])    # CALL etl.load_day(?)
async with conn.stream("SELECT * FROM t") as rows:
    async for row in rows:
        print(rows.rownumber, row)           # the index of the next row
print(pool.stats())
```

- `connect(on_connect=callable)`: the driver calls it with the new connection
  after the login and the session settings, and before `connect()` returns.
  A coroutine is awaited. A value that is not callable raises
  `SmartWireError` before any network I/O. When the callable raises, the
  driver closes the connection and the error goes to the caller. When it
  leaves a transaction open, `connect()` closes the connection and raises:
  call `commit()` or `rollback()` in it.
- `conn.callproc(name, params=None)` runs `CALL name(?, ...)` with the
  values bound by `query_params()`. The name is `NAME` or `SCHEMA.NAME`; a
  part in double quotes may hold any character except NUL. Any other text
  raises before anything is sent. It returns the `Result`. NPS has no OUT
  parameters.
- `RowStream.rownumber` is the 0-based index of the next row: the number of
  rows that you read. It is `None` while the result set is not known (before
  the first row or the end arrives) and for a statement that failed.
- `Result.command_tag` is the status message of a statement, for example
  `INSERT 0 5`. The async driver has no cursor object, so it has no
  `statusmessage`. A stream gives its tag in `rows.result.command_tag` after
  the last row. When a later statement of a SQL text fails, `e.results`
  holds the results of the statements before it.
- `pool.stats()` and `conn.transaction()`: see "Connection pool" and
  "Statements, notices and transactions".

## Statement scanners and nested comments (0.3.30)

NPS nests block comments: `SELECT 1 /* a /* b */ c */` gives one row, and
`SELECT 2 /* a /* b */` is an unterminated comment (checked on NPS 7.2 and
11.2). Every scanner of the driver counts the depth of `/* */`: the
placeholder scan, the COMMIT and ROLLBACK count, the pool session rule,
the SET DATESTYLE guard and the checks of the catalog text. A `;`, a `?`
or a COMMIT inside a nested comment is no statement end, no placeholder and
no COMMIT. Before 0.3.30 a nested comment raised an error. smartwire_arrow
reads the ORDER BY of an unload the same way.

A `--` comment ends at the first CR or LF, as on NPS (checked on NPS 7.2
and 11.2: `SELECT 1 AS a --x` CR `, 2 AS b` gives two columns). Every
scanner uses this rule. So a `?` after `--c` CR is bound, and the text
`SELECT 1 --'` CR `, '` LF ` ?` is refused before the send: after the CR
the server reads an unterminated literal, and the driver does too. The SET
DATESTYLE guard reads the words of each statement with the same scanner,
so `SET /* c */ DATESTYLE` and `SET --c` CR `DATESTYLE` are refused before
the send.

## Bulk load: load_rows() and load_csv() (0.3.30, CATALOG-AND-LOAD.md section 7)

```python
from smartwire_async import load

res = await load.load_rows(conn, "orders", [(1, "a"), (2, "b")],
                           columns=["id", "name"])
print(res.inserted, res.rejected)            # 2 0

res = await load.load_csv(conn, "orders", "/data/orders.csv", max_errors=5)
for bad in res.bad_rows:                     # up to 5 bad rows are left out
    print(bad["line"], bad["column"], bad["reason"])
```

- Each call runs ONE statement, `INSERT INTO t SELECT * FROM EXTERNAL
  '<file>' (...) USING (...)`, from a private temporary file with
  `REMOTESOURCE 'odbc'`. It works on NPS 7.2 and 11.2. The rules (the SQL,
  the USING options, the type of a new column, the CSV reading, the
  encoding and the escaping of a value) are rows of `bulk-load.json` in the
  package.
- `inserted` comes from the INSERT command tag, never from the rows sent.
  `rejected` is `sent - inserted`. With `max_errors=0` (the default) one bad
  row fails the load and nothing is inserted (`BadRowsError`, with
  `bad_rows`). With `max_errors=n` up to n bad rows are left out, and the
  result counts and names them. A row is never dropped in silence. A
  failed INSERT raises `BadRowsError` only when the server logged more bad
  rows than `max_errors`. Another server error (a cancel, 57014) keeps its
  own SQLSTATE, and its `bad_rows` lists the rows that the server logged.
- A table that does not exist is created (`create="if_missing"`, the
  default; `create="never"` raises). The type of each column comes from
  `columns=[("id", "INTEGER"), ...]` or from every value of the rows or the
  file. For an existing table, the table's types decide. A view is refused.
- Names: a plain name folds to the `identifier_case` of the server, so
  `orders` loads ORDERS. A name in double quotes keeps its case. An empty
  quoted name, a plain name with a double quote, a lone quote and a plain
  name with a dot (`sales.orders`) are refused before any statement. Give
  the schema with `schema=`, or write `'"a.b"'` when the dot is part of the
  name. Two column names that are one name are refused before any file is
  written.
- Transactions: with no open transaction, the helper runs CREATE TABLE and
  the INSERT in one transaction of its own. In your transaction (`begin()`
  or `async with conn.transaction()`) it never commits. A table that the
  helper created does not stay after a failed load.
- Values: CHAR and VARCHAR go as LATIN9, NCHAR, NVARCHAR and JSON as UTF-8.
  A character that LATIN9 cannot hold, a NUL, an infinite REAL and a
  datetime with a time zone raise `DataError` with the row and the column;
  nothing is sent. In a CSV file an unquoted empty field is NULL and `""`
  is the empty string.
- Files: the temporary directory (mode 0700) and file (mode 0600) are
  inside `local_data_dir` when it is set, and are deleted in every case.
  During the load the driver serves only that file, takes the server's log
  files only into that directory, and refuses any other file and any
  unload; the load then fails. When you cancel the load during the INSERT,
  this rule stays until the driver has read the rest of the server answer.
- The event loop: the rows (also a generator) and the CSV file are read,
  and the temporary file is written, in a worker thread
  (`asyncio.to_thread`). An iterable that is not a list or a tuple must
  allow a read from another thread. A database cursor (for example
  `sqlite3`) often does not: pass `list(cursor)`. Otherwise the load raises
  `load.ProgrammingError`. The driver
  sends the file one server block at a time and gives the other tasks a
  turn after each block. Do not change the list of rows until the call
  returns.
- Errors: `load.ProgrammingError`, `load.DataError`, `load.BadRowsError`,
  `load.OperationalError`, `load.ClientFileError` and `load.LoadRulesError`.
  Each one is a `SmartWireError`. A refusal of a server file request and a
  server error are `SmartWireError`.

## Column sizes (0.3.14, #577)

`Result.column_info` holds one `Column` per result column: `name`,
`type_oid`, `precision` and `scale` (NUMERIC), and `length` (CHAR, VARCHAR,
NCHAR, NVARCHAR, VARBINARY). A size the server did not send is `None`.
`Result.columns` keeps its `(name, type_oid)` pairs.

## API reference

The package exports `connect`, `create_pool`, `Pool`, `Connection`, `Result`, `Column` and `SmartWireError` (`__all__`). `RowStream`, `CommitOutcomeUnknownError` and `ERROR_RULES` are public names of the module too. For the rules of each topic, follow the links to the sections above.

### connect()

```python
conn = await smartwire_async.connect(host="nps-host", database="DEVELOPMENT",
                                     user="admin", password="secret")
```

All arguments are keyword-only. `connect()` returns a `Connection`. It raises `SmartWireError` for a bad option value before any network I/O. A failed or cancelled `connect()` closes its socket first.

| Argument | Type | Default | Purpose |
|---|---|---|---|
| `host` | `str` | required | Host name or address of the appliance. |
| `database` | `str` | required | Database to open. |
| `user` | `str` | required | User name. |
| `password` | `str` | `None` | Password. The driver ignores it when `kerberos=True`. |
| `port` | `int` | `5480` | Port, 1 to 65535. A `bool`, `str` or `float` raises `SmartWireError`. |
| `security_level` | `int` | `0` | `0` prefer unsecured, `1` only unsecured, `2` prefer TLS, `3` only TLS. Other values raise `SmartWireError`. |
| `kerberos` | `bool` | `False` | Log in with the Kerberos ticket cache. See [Kerberos authentication](#kerberos-authentication). |
| `ssl_verify` | `str` | `"none"` | `"none"` encrypts without a check, `"ca"` checks the chain, `"full"` adds a host name check. A check needs TLS: with level `0` the driver asks for TLS, with level `1` it raises. |
| `ssl_root_cert` | `str` | `None` | PEM file with the appliance certificate or its CA. Setting it implies `ssl_verify="ca"`. |
| `local_data_dir` | `str` | `None` | Confines the local file I/O of external tables to this directory. `None` keeps the behaviour unchanged. |
| `require_forward_secrecy` | `bool` | `False` | `True` refuses a TLS session without forward secrecy before the login. See [TLS forward secrecy](#tls-forward-secrecy). |
| `tcp_keepalive` | `bool` | `True` | Turns TCP keepalive on. `False` keeps the OS socket defaults. |
| `tcp_keepalive_idle` | `int` | `60` | Seconds of idle time before the first probe. |
| `tcp_keepalive_interval` | `int` | `15` | Seconds between probes. |
| `tcp_keepalive_count` | `int` | `4` | Number of lost probes before the connection counts as dead. |
| `text_values` | `bool` | `False` | `True` returns every value as `str` in the text format of the appliance (the form of 0.3.8 and older). See [Typed values](#typed-values-039-453). A non-`bool` raises. |
| `char_varchar_encoding` | `str` | `"latin9"` | Encoding of CHAR, VARCHAR and VARFIXEDCHAR bytes: `"latin9"`, `"latin1"` or `"utf8"`. Other values raise. See [Text encoding](#text-encoding-of-char-and-varchar-945). |
| `json_encoding` | `str` | `"auto"` | Decode of JSON, JSONB and JSONPATH values: `"auto"` (UTF-8, else LATIN9), `"utf8"` or `"latin9"`. Other values raise. See [JSON, JSONB and JSONPATH](#json-jsonb-and-jsonpath-0328-1063). |
| `drain_timeout` | `float` | `60.0` | Seconds without a server message before an early stream end closes the connection. See [Large results](#large-results-stream-0324-816). |
| `unload_overwrite` | `bool` | `False` | `True` replaces an existing client file of an unload. See [Client files](#client-files-of-an-unload-or-a-load-log-656). |
| `unload_timestamp` | `bool` | `False` | `True` writes an unload whose file exists to `NAME.YYYYMMDD-HHMMSS`. `unload_overwrite` wins. |
| `session` | `dict` | `None` | NPS session settings from the shared catalog. See [Session settings](#session-settings-and-query_timeout-0327-978). |

### Connection

A `Connection` runs one statement at a time. A second call from another task raises `SmartWireError` ("connection busy").

| Member | Type or signature | Purpose |
|---|---|---|
| `host`, `database`, `user` | `str` | The values of `connect()`. |
| `port` | `int` | The port of the connection. |
| `notices` | `List[str]` | Notices of the last `query()` or `query_all()` call, at most 100. |
| `cancels_sent` | `int` | Number of cancel requests the driver sent. |
| `in_transaction` | property, `bool` | `True` while a transaction is open. |
| `transaction_failed` | property, `bool` | `True` when a statement of the open transaction failed. Only `ROLLBACK` can run then. |
| `await query(sql)` | `-> Result` | Runs ONE statement. More than one statement raises `SmartWireError`. |
| `await query_all(sql)` | `-> List[Result]` | Runs one or more statements, one `Result` each. Comment-only SQL gives `[]`. |
| `await query_params(sql, params)` | `-> Result` | Binds `?` placeholders by client-side quoting. Placeholders in literals, quoted identifiers and comments stay unchanged. |
| `await execute(sql)` | `-> int` | Affected-row count. For several statements: total of INSERT, UPDATE and DELETE. |
| `await executemany(sql, param_sets)` | `-> int` | Runs a `?` statement once per set; total row count. See [Batches](#batches-executemany-0327-978). |
| `query_timeout` | property, `float` | Seconds per call (the whole SQL text), 0 = no limit. See [Session settings](#session-settings-and-query_timeout-0327-978). |
| `stream(sql, params=None, *, fetch_size=1000, timeout=None)` | `-> RowStream` | Runs ONE SELECT and gives rows as you read them. Not a coroutine: use `async for` or `async with`. `params` binds `?` placeholders as `query_params()` does. |
| `await begin()` | `-> None` | Opens a transaction. Raises with sqlstate `25001` when one is open. |
| `await commit()` | `-> None` | Commits. Raises with sqlstate `40000` when the server rolled back, and `CommitOutcomeUnknownError` (`08007`) when the link broke during COMMIT. No open transaction: no-op. |
| `await rollback()` | `-> None` | Rolls back. No open transaction: no-op. |
| `transaction()` | `async with` | Commits at the end of the block, rolls back when the block raises. |
| `await close()` | `-> None` | Cancels and drains a running statement, then closes the socket. |

```python
async with conn.transaction():
    await conn.execute("DELETE FROM customers WHERE active = false")
res = await conn.query_params("SELECT * FROM customers WHERE name = ?", ["O'Brien"])
```

See [Statements, notices and transactions](#statements-notices-and-transactions) and [Cancel and timeout](#cancel-and-timeout).

### Result and Column

`Result` is a dataclass.

| Field | Type | Meaning |
|---|---|---|
| `columns` | `List[Tuple[str, int]]` | `(name, type_oid)` for each column. |
| `rows` | `List[List[Any]]` | Typed values. `None` is SQL NULL. |
| `update_count` | `int` | Affected rows for DML. `-1` when the command tag has none. |
| `command_tag` | `str` | The server tag, for example `INSERT 0 5`. |
| `notices` | `List[str]` | Server notices of the statement, at most 100. |
| `column_info` | `List[Column]` | Columns with size information, in column order. |

`Column` is a dataclass with `name: str`, `type_oid: int`, `precision: Optional[int] = None`, `scale: Optional[int] = None` and `length: Optional[int] = None`. `precision` and `scale` are set for NUMERIC. `length` is set for CHAR, VARCHAR, NCHAR, NVARCHAR and VARBINARY. `None` means the server sent no size.

### RowStream

`conn.stream(sql)` returns a `RowStream`. See [Large results](#large-results-stream-0324-816) for the memory, cancel and close rules.

| Member | Purpose |
|---|---|
| `async for row in stream` | Yields each row as a list of typed values. |
| `async with stream` | Starts the statement. The end of the block drains an unfinished stream. |
| `columns` | Property, `List[Tuple[str, int]]`. Set when the first row or the end arrives. |
| `column_info` | Property, `List[Column]`. Set at the same time as `columns`. |
| `result` | Property, `Optional[Result]`. The `Result` (tag and notices, no rows) when the stream ends. |
| `await aclose()` | Ends the stream and reads the rest of the answer with no cancel. Safe to call twice. Raises `SmartWireError` (`08006`) when the drain fails. |

The `timeout` argument limits the time the caller waits for the server. When it ends, the driver cancels the statement and raises `SmartWireError` with sqlstate `57014`.

```python
async with conn.stream("SELECT * FROM big_table", fetch_size=5000, timeout=300) as rows:
    async for row in rows:
        handle(row)
```

### Errors

`SmartWireError(Exception)` carries the server text, or a clear client message.

| Attribute | Type | Meaning |
|---|---|---|
| `results` | `List[Result]` | Results of the statements that completed before the error. |
| `sqlstate` | `Optional[str]` | Set for driver transaction errors (`25P02`, `40000`, `25001`), for value errors (`22008` a BC date, `22021` CHAR or VARCHAR bytes that the encoding cannot decode, or NCHAR, NVARCHAR, JSON or text-row bytes that are not valid UTF-8) and for server errors that a row of `error-rules.json` matches. `None` when no rule matches, because NPS sends no SQLSTATE. |
| `sqlstate_source` | `Optional[str]` | `"rule"` when a rule gave `sqlstate`. |
| `rule` | `Optional[int]` | The `rule_order` of that rule. |

`CommitOutcomeUnknownError` is a subclass with sqlstate `08007`. Read the data again before you run the transaction again. `ERROR_RULES` is the list of rules the driver reads. See [Server errors and SQLSTATE](#server-errors-and-sqlstate-0324-817).
