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

`smartwire_async` is not on PyPI. Install it from the folder of this driver.
It has no dependencies.

```bash
pip install /path/to/smartwire-drivers/smartwire-python-async
```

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
2. It reads the rest of the answer, for at most 10 s.
3. It closes the connection only if step 2 fails.

The connection stays busy until these steps end. The next call on it waits
for them and then runs. If a `transaction()` block was cancelled, the driver
rolls the transaction back after the drain. `close()` during a running
statement also cancels and drains first.

The reason: NPS 7.2 aborts the backend and restarts the whole system when a
client closes its socket while a query runs.

Run `await conn.close()` before the event loop ends. At the end of
`asyncio.run()` the loop cancels every task that still runs, also a drain.
The driver must then close the socket while a query may still run, and it
logs a WARNING. A protocol or decode error
still closes the connection at once, because the stream position is unknown.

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
| Concurrency | ✅ pure asyncio, zero threads |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

PyPI publication coming soon. Until then add this directory to your path.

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

Case does not matter. NCHAR, NVARCHAR and JSON stay UTF-8. Any other
value raises `SmartWireError` before any network I/O; the driver never
falls back to LATIN9. With `utf8`, bytes that are not valid UTF-8 raise
`SmartWireError` (sqlstate 22021) after the end of the answer. The message
names the column. The connection stays usable, and `e.results` keeps the
bad value as raw `bytes`. The driver never returns NULL, an empty string
or a replacement character for such a value.

NCHAR, NVARCHAR, JSON, JSONB and JSONPATH values, and the values of a
query with no FROM (text rows), are always UTF-8 (#997, 0.3.25). Bytes
that are not valid UTF-8 there raise `SmartWireError` (sqlstate 22021) in
the same way: after the end of the answer, with the column in the
message, the raw `bytes` in `e.results` and the connection usable. Before
0.3.25 such bytes became U+FFFD with no error. A 22021 is a client-side
read error: it does not mark an open transaction failed. A stream that you
close before it reaches the bad value does not raise.

## Column sizes (0.3.14, #577)

`Result.column_info` holds one `Column` per result column: `name`,
`type_oid`, `precision` and `scale` (NUMERIC), and `length` (CHAR, VARCHAR,
NCHAR, NVARCHAR, VARBINARY). A size the server did not send is `None`.
`Result.columns` keeps its `(name, type_oid)` pairs.

## API reference

The package exports `connect`, `Connection`, `Result`, `Column` and `SmartWireError` (`__all__`). `RowStream`, `CommitOutcomeUnknownError` and `ERROR_RULES` are public names of the module too. For the rules of each topic, follow the links to the sections above.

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
| `drain_timeout` | `float` | `60.0` | Seconds without a server message before an early stream end closes the connection. See [Large results](#large-results-stream-0324-816). |
| `unload_overwrite` | `bool` | `False` | `True` replaces an existing client file of an unload. See [Client files](#client-files-of-an-unload-or-a-load-log-656). |
| `unload_timestamp` | `bool` | `False` | `True` writes an unload whose file exists to `NAME.YYYYMMDD-HHMMSS`. `unload_overwrite` wins. |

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
| `stream(sql, *, fetch_size=1000, timeout=None)` | `-> RowStream` | Runs ONE SELECT and gives rows as you read them. Not a coroutine: use `async for` or `async with`. |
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
