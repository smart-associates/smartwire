# smartwire (smartwire-python) - Smart Associates build for IBM® Netezza® (`0.2.15`)

The Python DB-API 2.0 driver for IBM Netezza Performance Server (NPS) and
IBM PureData System for Analytics. Install it with `pip install smartwire`
and import it as `smartwire`. The PyPI page of the package is
[`driver-src/PYPI.md`](driver-src/PYPI.md).

A maintained build of **[IBM/nzpy](https://github.com/IBM/nzpy)**, the
open-source Python DB-API driver for IBM Netezza (NPS), carrying many fixes
for defects we hit using it in production. `driver-src/README-SMART.md` lists
every fix by release. Verified live against classic
**NPS 7.2** (MD5 auth) and current **NPS 11.2** (SHA-256 auth).

## What this build fixes

| Defect | Stock nzpy (upstream) | This build |
|---|---|---|
| CHAR/VARCHAR character set | Decoded as Latin-1, silently corrupting `€ Š š Ž ž Œ œ Ÿ` on every read | Decoded as LATIN9 (ISO 8859-15), which is what the appliance stores |
| Parameter escaping | No quote escaping: `O'Brien` produced broken SQL, and the same gap is an injection route | Single quotes doubled; backslashes left alone, since NPS treats them as literal characters |
| Parameterised queries on NPS 7.x | Failed outright: the prepare/describe round-trip is refused by NPS below 11 for python clients | Server generation probed once per connection; the describe is skipped where it is refused |
| External tables on NPS 7.x | Failed outright: the backend accepts `REMOTESOURCE` only from a compiled-in list of client literals, and `'python'` is not in the 7.x list | The driver announces client type ODBC and sends `REMOTESOURCE 'odbc'`, which both generations accept, so the same SQL works on 7.x and 11.x, load and unload |
| Install on Python 3.9 | The `scramp==1.4.12` pin requires Python 3.10+, so pip silently backtracks to a years-old nzpy release | Relaxed to `scramp>=1.4.5` |
| Containers under an arbitrary UID | `getpass.getuser()` raises at import where the process user has no passwd entry, which is the OpenShift default | Guarded, plus an abstime handling fix |
| No Kerberos support | Password/MD5/SHA-256 only — `AUTH_REQ_KRB5` was a silent no-op that hung the connection | `smartwire.connect(..., kerberos=True)` authenticates from the caller's ticket cache (`kinit`), no password needed |
| Transactions with `autocommit=False` | Only the first transaction was real: after the first `commit()` every statement committed at once and `rollback()` undid nothing. After an error in a transaction, later statements and `commit()` read as success | Each transaction starts with `BEGIN`. After an error, later statements raise `TransactionAbortedError` until `rollback()`, and `commit()` rolls back and raises `TransactionRolledBackError` |

## Transactions

`autocommit=True` is the default: each statement commits. With
`conn.autocommit = False` the driver sends `BEGIN` before the first
statement of each transaction, and `commit()` or `rollback()` ends it.
The driver follows the server's `BEGIN`, `COMMIT` and `ROLLBACK` tags, also
when your SQL text sends them.

### The transaction block: `conn.transaction()`

```python
with conn.transaction():
    cur = conn.cursor()
    cur.execute("INSERT INTO t VALUES (?)", [1])
    cur.execute("UPDATE u SET n = n + 1")
# The block committed. An exception in the block rolls back and propagates.
```

- The block works with `autocommit` on or off. It sends `BEGIN` before
  the first statement, `COMMIT` at the end, and `ROLLBACK` when an
  exception leaves the block. After the block, `autocommit` has its old
  value.
- A failed statement in the block fails the whole transaction. The
  `COMMIT` at the end then raises `TransactionRolledBackError`: a failed
  block never reads as success.
- NPS has no savepoints. A nested `conn.transaction()` raises
  `ProgrammingError`. So does a block that starts while a transaction is
  open: call `commit()` or `rollback()` first.
- Inside the block, `commit()`, `rollback()`, a change of `autocommit` and
  `COMMIT` or `ROLLBACK` as SQL text raise `ProgrammingError`. The block
  owns the end of the transaction.
- When the `ROLLBACK` after an exception fails, the driver logs a WARNING
  and raises the exception of the block.
- On a pooled connection, `with lease.transaction() as conn` gives the
  lease, so the cursors of the block end with the lease.

- With no open transaction, `commit()` and `rollback()` send nothing.
- After a statement fails inside a transaction, NPS ignores every later
  statement. The driver raises `TransactionAbortedError` (an
  `InternalError`, `sqlstate` 25P02) for each one. Call `rollback()` or
  send `ROLLBACK` as SQL to continue.
- `commit()` of a failed transaction sends `ROLLBACK` and raises
  `TransactionRolledBackError` (an `OperationalError`, `sqlstate` 40000).
  Nothing is committed. `COMMIT` or `COMMIT WORK` as SQL text in a failed
  transaction does the same.
- When the connection is lost during the COMMIT round trip, `commit()`
  raises `CommitOutcomeUnknownError` (an `OperationalError`, `sqlstate`
  08007). The server may have committed: read the data again before you
  run the transaction again (#242).
- `COMMIT` or `COMMIT WORK` as SQL text that the server answers with
  the tag ROLLBACK raises `TransactionRolledBackError`, as `commit()` does
  (#243). This also applies to a COMMIT inside multi-statement text.
- A row value that the driver cannot read raises a `ClientReadError` (a
  `DataError`, `sqlstate_source` "client"). `CharacterDecodeError`
  (`sqlstate` 22021) is for CHAR or VARCHAR bytes that
  `char_varchar_encoding` cannot decode, and for NCHAR, NVARCHAR or
  text-row bytes that are not valid UTF-8. A JSON, JSONB or JSONPATH
  value raises it only with `json_encoding='utf8'`. `DateValueError` (`sqlstate`
  22008) is for a BC date in typed mode. The driver reads the answer to
  its end with no cancel. The error does not fail the transaction: the
  next statement, `commit()` and `rollback()` work. When the server also
  sent an error, the server error is raised and the transaction is
  failed. Unfetched rows that a `close()` or a new `execute()` discards
  raise nothing (#972).
- The statements of a SQL text after the one with the bad row still run
  on the server. The error text says how many ran, and whether they are
  committed (autocommit) or in the open transaction.
- A COMMIT that NPS answers with the notice "COMMIT ignored" (the server
  aborted the transaction) raises `TransactionRolledBackError` with the
  notice text, for `commit()` and for COMMIT as SQL text (#282).
- `conn.autocommit = True` with an open transaction commits it. If the
  transaction failed, the driver rolls it back, raises
  `TransactionRolledBackError`, and `autocommit` stays False (as JDBC
  `setAutoCommit(true)`).
- A session that announces the PYTHON client type reads the NPS version
  once, before the first `BEGIN`. This read never runs inside your
  transaction.
- `close()` with an open transaction never commits: the server rolls it
  back.
- A `COMMIT` in the middle of SQL text ends the transaction. The
  statements after it commit at once, and the driver warns.
- NPS refuses `GROOM` and `GENERATE STATISTICS` inside a transaction. NPS
  runs every transaction as SERIALIZABLE.

## Did the lost session still run? (#258)

After a connection breaks during a statement (for example `CommitOutcomeUnknownError`), ask the server whether the old session still exists. Read `conn.session_id` before the loss (it stays readable after it). Then call `smartwire.session_state()` with that id and the same options as `connect()`:

```python
res = smartwire.session_state(session_id, host=..., database=..., user=..., password=...)
res.state    # 'running', 'gone' or 'unknown'
res.status   # 'active' when the old statement still runs
```

The helper opens a new connection and reads the one `_V_SESSION` row of that id. It stops nothing. `gone` means the session ended; it does not prove that a COMMIT landed, so read your data before you run the transaction again. `unknown` (no connect, a failed read, or a user that cannot read its own session row) never reads as `gone`.

## Large results stream (#408)

`execute()` returns after the first batch of rows (`cursor.fetch_size`,
default 1000). Each fetch reads the next batch from the socket, so memory
does not grow with the result. Set `cursor.fetch_size = 0` to read the
whole result in `execute()`. A new statement, `commit()` or `rollback()` on
the connection reads the rest of an open result first. The rows of another
cursor stay readable, in memory. An error after rows raises at the fetch
that meets it. One thread at a time may use the connection, also while a
result is open. `cursor.rowcount` is -1 after a SELECT in every mode, also with `fetch_size = 0` and after the last row: NPS sends no row count for a SELECT (as before #408). INSERT, UPDATE and DELETE give their count. `commit()`, `rollback()` and `close()` may run on another thread (for example a SQLAlchemy pool reset) when the owner thread does not read at that time.

## Connection pool (#977)

`smartwire.create_pool()` keeps NPS sessions for reuse. It is thread-safe.
The keyword arguments of `smartwire.connect()` go to each new session.

```python
import smartwire

pool = smartwire.create_pool(max_size=8, host="nps", database="DB",
                             user="u", password="p")
with pool.acquire() as conn:          # a lease: one checkout
    cur = conn.cursor()
    cur.execute("SELECT 1")
pool.close()
```

| Option | Default | Meaning |
|---|---|---|
| `min_size` | 0 | Sessions that `create_pool()` opens at the start. |
| `max_size` | 10 | The most sessions. At the limit, `acquire()` waits. |
| `acquire_timeout` | 60 s | `acquire()` raises `PoolTimeoutError` (an `OperationalError`) after this wait. `acquire(timeout=...)` sets it for one call. |
| `health_check_after` | 30 s | A session idle this long runs `SELECT 1` at `acquire()`. A session that fails is closed and replaced. `None` turns the check off. |
| `max_idle` | 600 s | A session idle this long is closed at `acquire()`. |

- A lease ends with the `with` block, `conn.close()` or `pool.release(conn)`. After that, the lease and every cursor that it made raise `InterfaceError`.
- At the return the pool rolls back an open or failed transaction, and puts `autocommit` and `query_timeout` back to their values at the login.
- An open result is read to its end when its answer is already complete. When the server still works on it, the driver cancels it and reads the answer to ReadyForQuery, and the pool closes the session (#188, #1025).
- The pool closes, and never reuses, a session that ran SQL that can change the session: any first keyword outside SELECT, WITH, INSERT, UPDATE, DELETE, TRUNCATE, BEGIN, START, COMMIT, END, ROLLBACK, ABORT, SHOW, EXPLAIN, DROP, GRANT, REVOKE, COMMENT, GROOM, GENERATE, CREATE and ALTER. So SET, RESET, CALL, EXEC, EXECUTE and LOCK close the session. So do `ALTER SESSION`, `CREATE TEMP` (also TEMPORARY, GLOBAL, LOCAL) and `SELECT ... INTO TEMP`. SQL text that the driver cannot split counts as a change.
- A procedure that runs SET inside `SELECT my_proc()` is not visible to the driver. Call `conn.mark_session_dirty()` after it.
- The pool also closes a session with a cancel request in flight, or one that sent a cancel during its last statement.
- `pool.size`, `pool.idle`, `pool.in_use` and `pool.discarded` show the state.
- `pool.stats()` returns the state as one dict, read under the pool lock:
  `size` (sessions open or opening), `idle`, `in_use`, `min_size`,
  `max_size`, `waits` (`acquire()` calls that waited), `timeouts`
  (`acquire()` calls that raised `PoolTimeoutError`), `discarded` and
  `closed`.
- `create_pool(..., on_connect=setup)` runs `setup(conn)` for each new
  session (see `on_connect` in the `connect()` table).

```python
>>> pool.stats()
{'size': 2, 'idle': 1, 'in_use': 1, 'min_size': 0, 'max_size': 8,
 'waits': 0, 'timeouts': 0, 'discarded': 0, 'closed': False}
```

SQLAlchemy has its own pool; use it with the `smartwire-sqlalchemy` dialect.

## Multi-statement SQL and `nextset()`

SQL text with more than one statement gives one result set for each
statement, in order (DB-API `nextset()`). Before, all statements shared one
set: the description of the last statement over the rows of all of them.

```python
cur.execute("SELECT 1 AS x; INSERT INTO t VALUES (2); SELECT 'a' AS p")
cur.fetchall()      # ([1],)        set 1, description (X)
cur.nextset()       # True
cur.rowcount        # 1             set 2, the INSERT, description None
cur.nextset()       # True
cur.fetchall()      # (['a'],)      set 3, description (P)
cur.nextset()       # None          no more sets
```

- `execute()` makes the FIRST set current. Every statement is a set, also
  `BEGIN`, `SET` or `INSERT`: its description is None and `fetchall()`
  raises `ProgrammingError`. Call `nextset()` to reach the next statement.
  Code that read the rows of a later `SELECT` directly after `execute()`
  must call `nextset()` now.
- Right after `execute()`, `rowcount` is the TOTAL of the INSERT, UPDATE
  and DELETE statements of the text (`insert 3 rows; update 2 rows; select 1`
  gives 5), the same rule as the Go driver (#635). A text with none of them
  gives -1. After `nextset()`, `rowcount` is the update count of that
  statement.
- An error in statement k: NPS stops the statement list there, and
  `execute()` raises. Statements 1 to k-1 stay done; with autocommit they
  are committed. Their sets stay readable with `fetch*()` and `nextset()`.
  The failed statement gives no set.
- `cursor.notices` holds the notices of ALL statements of the `execute()`.
  `nextset()` does not change it.
- Empty or blank SQL raises `ProgrammingError` and sends nothing (#187).

## TLS forward secrecy (#134)

NPS 7.2 negotiates TLS 1.2 with RSA key exchange (`AES256-SHA256`). Such a
session has no forward secrecy: anyone who records it and later gets the
server's RSA private key can decrypt it. NPS 11.2 negotiates ECDHE.

- By default the driver connects and logs one WARNING per connection on the
  `smartwire` logger. The WARNING names the protocol and the cipher.
- `require_forward_secrecy=True` refuses such a session. The driver closes
  the socket after the TLS handshake and before it sends the user name, the
  password or a Kerberos token, and raises `InterfaceError`.
- The option demands TLS. When the server declines TLS, the driver refuses
  the cleartext session before any login byte. With `securityLevel=1`
  ("only unsecured") it refuses at once, before any network I/O. At the
  default `securityLevel=0` the option asks for TLS, as level 2 does. On
  every refusal the driver closes the TCP session at once. The strings `true` and `false` are accepted (`None` means not set), so the option
  also works in a SQLAlchemy URL query and in a smartwire-pyida dsn dict.

## TLS cipher list (#202)

The driver sets its own TLS 1.2 cipher list: the forward-secret ECDHE and
DHE suites first, then the static-RSA AES suites that NPS 7.2 needs
(`AES256-GCM-SHA384`, `AES128-GCM-SHA256`, `AES256-SHA256`,
`AES128-SHA256`). Before, the list came from the Python build, and stock
CPython 3.10+ (python.org, Ubuntu, Windows, macOS) has no static-RSA suite,
so TLS to NPS 7.2 failed with "Error in handshake". TLS 1.3 suites and
the security level do not change. Like the stock
CPython list, the driver's list has no SHA-1 MAC, DSS or AES-CCM suite. A
handshake that fails now names the cause (no shared cipher, no shared
protocol version, certificate verification, or a non-TLS answer from the
server) and never falls back to cleartext. A non-TLS answer (the wrong
port, a proxy, or a plaintext error message) shows the server bytes that
OpenSSL did not read, when there are some.

The driver's list replaces the cipher list of the system crypto policy
(for example on RHEL, or in FIPS mode). To use another list, pass
`ssl={'ciphers': '<OpenSSL cipher string>'}`. To restore the system
policy, pass `ssl={'ciphers': 'PROFILE=SYSTEM'}` where the system OpenSSL
supports it. An invalid string raises `InterfaceError` before any login
byte.

## TLS 1.2 minimum (#179)

The driver refuses TLS 1.0 and TLS 1.1. It sets the TLS 1.2 minimum
itself, because Python 3.9 sets no minimum unless a system crypto policy
does. An `ssl={'ciphers': ...}` override never lowers this minimum.

An NPS 7.x server with only `ssl = true` in `postgresql.conf` offers only
TLS 1.0. TLS to such a server fails with `InterfaceError` "no shared TLS
protocol version with the server". To fix it, set
`enable_tls_v12 = true` in `$NZ_DATA_DIR/postgresql.conf` and restart NPS.
The driver never falls back to cleartext after this failure, also at
`securityLevel=2`.

`securityLevel` must be the integer 0, 1, 2 or 3. Any other value (for
example -1, 4, `True` or the string `'2'`) raises `ProgrammingError`
before the driver opens a socket (#231).

## Kerberos authentication

```python
conn = smartwire.connect(user="alice", host="nps-host.example.com", database="SYSTEM",
                    kerberos=True)   # uses the current KRB5CCNAME ticket cache
```

Requires a valid Kerberos ticket (`kinit`) for a principal the appliance
maps to a database user; `host` must be the appliance's FQDN exactly as
it appears in its own keytab (`netezza/<host>@<REALM>`). This is a
**runtime-only** capability implemented via `ctypes` against the system
`libgssapi_krb5.so.2` — it adds **no new hard dependency**; a host with
no Kerberos runtime installs and runs password-auth connections exactly
as before, and only fails (with an actionable message) if `kerberos=True`
is actually used. See `README-SMART.md` in the fork source for the full
wire-level design (ported from, and verified consistent with, the
`smartwire-c` reference driver).

## Install

```bash
pip install smartwire                                        # from PyPI, from 0.2.12
pip install wheels/smartwire-0.2.15-py3-none-any.whl         # the wheel in this folder
```

### Optional native row decoder: `smartwire-speedups`

```bash
pip install smartwire smartwire-speedups
```

`smartwire-speedups` is a separate, optional package. It decodes result rows
in Rust (`speedups/`). Pure Python stays the default and the fallback:

- `import smartwire` works without it, and every feature works without it.
- When `smartwire_speedups` imports, the driver uses it. Then
  `smartwire.core.native_decoder_active()` is true.
- `SMARTWIRE_NO_NATIVE=1` forces the pure-Python decoder.
- For an error, a rare type (INTERVAL, TIMETZ, MONEY), DEBUG logging or
  `text_values=True`, the driver decodes the frame in Python, so every error
  text comes from one place.

The wheels are abi3: one wheel for each platform serves Python 3.9 and
later (Linux x86_64 and aarch64 manylinux, macOS Intel and Apple silicon,
Windows x86_64). On another platform, pip builds the source package and needs
a Rust toolchain: skip the package there. The tag `py-vspeedups-X.Y.Z`
publishes it (`.github/workflows/pypi-speedups-publish.yml`).

`smartwire-python` on PyPI is an alias: it installs `smartwire` of the same
version. From 0.2.12 the version is the SmartWire release number; before, it
was `1.17.6+smart.N` and the wheel was `smartwire_python-1.17.6+smart.N`.
That old wheel holds the same `smartwire` module: read "Upgrade from a
repository wheel" below before you install `smartwire`.

```python
import smartwire

conn = smartwire.connect(host="nps-host", port=5480, database="MYDB",
                         user="myuser", password="...")
with conn.cursor() as cur:
    cur.execute("SELECT CURRENT_TIMESTAMP")
    print(cur.fetchone())
conn.close()
```

The `port` argument of `connect()` defaults to 5480, the NPS port. A SQLAlchemy
URL without a port uses it too.

Add `--no-deps` on air-gapped hosts that already have `scramp` and
`looseversion`.

**Migrating from `nzpy`:** the method, exception and DB-API names are the
same, but a few results differ (see "Behaviour changes in 0.2.9"), and the
**import name has changed**,
because this build is distributed under a Smart Associates name rather than
upstream's (see [`../../NOTICE`](../../NOTICE) for why). One line per module:

```python
import smartwire        # was: import nzpy
```

Nothing else in calling code changes.

### Upgrade from a repository wheel

Before 0.2.12, the SmartWire repository shipped the wheels
`smartwire_python-1.17.6+smart.N`, `smartwire_sqlalchemy-11.1.1+smart.N` and
`smartwire_pyida-1.2+smart.N`. The old `smartwire-python` and the new
`smartwire` hold the same `smartwire` module files.

**Warning:** if you install `smartwire-python` 0.2.15 while the old
`smartwire-python` is installed, pip removes the `smartwire` module and
reports success. The same occurs if you install `smartwire` and then remove
the old `smartwire-python`. After that, `import smartwire` fails with
`ModuleNotFoundError`.

Do these steps once, in this order:

1. Remove all the old distributions:

   ```
   pip uninstall -y smartwire-python smartwire-sqlalchemy smartwire-pyida
   ```

2. Install the package with the version pinned. pip sorts 0.2.15 below the
   old version numbers, so `pip install --upgrade` keeps an old wheel:

   ```
   pip install "smartwire==0.2.15"
   ```

3. Make sure that the import works:

   ```
   python -c "import smartwire; print(smartwire.__version__)"
   ```

If `import smartwire` fails after an upgrade in another order, install the
module files again:

```
pip install --force-reinstall --no-deps smartwire
```

## External tables (the reason most people want this build)

```python
cur.execute("""CREATE EXTERNAL TABLE '/data/out.dat'
    USING (REMOTESOURCE 'python' DELIMITER '|') AS SELECT * FROM big_table""")
```

A relative file name resolves against `local_data_dir` when you set that
option, not against the working directory. `local_data_dir=<dir>` confines
every client file of a load or unload to that directory.

An unload never replaces a file that exists (#656). The server names the
client file, so without `local_data_dir` it can name any file of your user.
The driver creates the file with `O_CREAT|O_EXCL`. When the file or a link
of that name exists, the file stays as it was and `execute()` raises
`ClientFileError` with the path. Remove the file first, or connect with
`unload_overwrite=True` to replace it. Or connect with
`unload_timestamp=True`: the driver then writes the data to
`NAME.YYYYMMDD-HHMMSS` (local time), or `NAME.YYYYMMDD-HHMMSS.2` and so on
when that name is taken too, and the WARNING and the cursor notice name the
new file. `unload_overwrite=True` wins over `unload_timestamp=True`. A FIFO
is always written.

A load log, bad-row or statistics file (`.nzlog`, `.nzbad`, `.nzstats`)
never replaces or extends a file that exists. The driver writes the new
file to a fresh name (`T.nzlog.2`, `T.nzlog.3`, ...), and the WARNING and
the cursor notice name it.

The driver opens these files without following a symbolic link at the
final name (`O_NOFOLLOW`). A FIFO is opened without create or truncate,
and the driver writes only when the opened handle is a FIFO. On Windows,
`O_NOFOLLOW` does not exist: the link check of the open does not apply
there. Set `local_data_dir` on Windows to keep the server-named files in
one directory.

Write it once, in one dialect. The driver rewrites the `REMOTESOURCE` value
to `odbc`, which every appliance generation accepts from this driver.

A load from a client file that does not open, fails in the middle, or that
`local_data_dir` refuses raises `ProgrammingError` with the local reason and
the server text. The connection stays open and runs the next statement
(#292). In a transaction, call `rollback()` first.
If the server sends no answer within 10 s, the driver sends two cancels and
then closes the connection with `OperationalError`. This can also happen
when the server needs longer to roll back a large failed load.

## TCP keepalive (#257)

NPS sends no signal when a connection dies. The driver turns TCP keepalive
on by default, so a dead server of an idle connection is found in about 2
minutes (the Linux default is 2 hours).

| Option | Default | Meaning |
|---|---|---|
| `tcp_keepalive` | `True` | `False` turns keepalive off. |
| `tcp_keepalive_idle` | `60` | Seconds of idle time before the first probe (1 to 32767). |
| `tcp_keepalive_interval` | `15` | Seconds between probes (1 to 32767). |
| `tcp_keepalive_count` | `4` | Probes without an answer before the OS drops the link (1 to 127). |

The driver uses `TCP_KEEPIDLE`, `TCP_KEEPINTVL` and `TCP_KEEPCNT` on Linux and
on Windows 10 version 1709 or later; `TCP_KEEPALIVE` (the idle time),
`TCP_KEEPINTVL` and `TCP_KEEPCNT` on macOS. Older Windows sets idle and
interval with `SIO_KEEPALIVE_VALS` and cannot set the count (Windows uses
10): the driver logs a WARNING. A `unix_sock` connection gets
`SO_KEEPALIVE` only. A link that keepalive finds dead is a lost connection:
the statement raises, and a COMMIT in flight raises
`CommitOutcomeUnknownError`.

## Dates and `connect()` options

- `SET DATESTYLE` raises `NotSupportedError` before the driver sends it. The
  driver reads only ISO date text (#488). The check also reads a comment
  between the words and a quoted name: `SET "datestyle" TO 'SQL'` is
  refused too.
- `datestyle` is a `connect()` key. The default `'ISO'` is the only value the
  driver reads. `'MDY'` and `'DMY'` make the connect send `set DateStyle` to
  `US` or `EUROPEAN`, which the driver does not support. Do not use them.
- The `application_name` and `max_prepared_statements` arguments of
  `connect()` are accepted for compatibility with upstream nzpy. The driver
  does not use them. To set the client application name, use
  `session={"application_name": "..."}`. The driver then sends
  `SET CLIENT_APPLICATION_NAME`.
- `pgOptions` is sent to the server in the startup message. `logOptions`
  (`LogOptions.Inherit` by default, or `LogOptions.Logfile`) chooses where
  driver log records go.
- `securityLevel` is an integer, 0 to 3. `security_level` is not a key.

## Behaviour changes in 0.2.9

These changes alter what your code receives. Read them before you upgrade.

- **Table results are typed (#342).** For a query on a table, NUMERIC, DATE,
  TIME and TIMESTAMP columns return `Decimal`, `date`, `time` and `datetime`,
  as a query with no table does. Before, a table gave strings. Connect with
  `text_values=True` to get the old strings. `cursor.description` has seven
  items. NCHAR(n) is padded to n characters in every mode (#376).
- **BC dates (#340).** A DATE or TIMESTAMP keeps a four-digit year and the
  ` BC` marker. A BC value in typed mode raises `DateValueError` (a `DataError`, `sqlstate` 22008), not a wrong AD
  date. The years 1 to 99 come back as real dates.
- **VARBINARY and ST_GEOMETRY return `bytes` (#341).** All 256 byte values
  stay intact. Before, the driver decoded them as text.
- **Error classes (#337, #409).** A server error maps to a PEP 249 class with
  a `sqlstate`, and the NUL byte at the end of the text is gone. A failed
  login is `OperationalError` (28P01). Input format, numeric overflow,
  invalid date, square root of a negative number and log of zero are
  `DataError`.
- **Cursor rules (#407).** `arraysize` stays set after `clear()`. A negative
  fetch size raises `ProgrammingError`. A closed cursor or connection raises
  `InterfaceError`.
- **TIMETZ keeps its offset (#375).** A table value reads as `23:59:59+00`,
  as a query with no table does.
- **Parameters (#406).** A timezone-aware `datetime` parameter raises
  `InterfaceError`, so that the offset is never lost without notice. `pandas.NaT` binds as
  NULL.
- **Negative INTERVAL (#489).** A negative INTERVAL from a table keeps its
  sign (`-3 mons`, `-00:00:01`).
- **Logs (#343, #392).** The DEBUG log holds no bound value and no result
  value, only types and lengths.
- **Streaming (#408).** `execute()` returns after the first batch of rows. See
  "Large results stream".
- **executemany() is one transaction under autocommit (#835).** A batch of
  two or more INSERT, UPDATE or DELETE sets runs in one transaction with one
  COMMIT. 1000 rows on NPS 11.2 take 13 s, not 53 s. A failure at set k rolls
  back ALL sets: none is committed, `rowcount` is 0, and the error text says
  so. Before, sets 1 to k-1 stayed committed. A batch in an open transaction
  (`autocommit=False`) is not changed. SQL text with its own COMMIT or
  ROLLBACK, DDL and `WITH ... INSERT` also keep one commit for each set. When
  the ROLLBACK after a failure is not confirmed, the driver closes the
  connection, and the server rolls back the transaction.
- **executemany() of a large INSERT batch is a bulk load (#842).** Under
  autocommit, a plain `INSERT INTO t VALUES (?, ...)` (or with a column
  list that names every column of the table in order) with 20 or more
  positional sets loads through an external table: the driver writes the
  sets to a temporary file (a private directory, inside `local_data_dir`
  when it is set) and sends one statement. NPS 11.2: 1000 rows in 0.7 s
  instead of 12 s, 10000 rows in 0.6 s instead of 146 s. NPS 7.2: 100 rows
  in 0.6 s instead of 4.8 s. All sets are one transaction. A bad row rolls
  back every set; the `DataError` names each failed set with its column
  and the server reason (`executemany_failed_sets`). A set with bytes,
  non-ASCII text, a NUL, NaN or infinity, or an aware datetime or time,
  keeps the per-set path, as do a dict set and a statement of other shapes.
  `connect(executemany_bulk_rows=N)` sets the threshold; 0 turns the bulk
  path off. The driver deletes the temporary file after the load.

## Authentication

- **Password.** Give `user` and `password`. The driver answers the password,
  MD5 or SHA-256 request that the server sends. A failed login raises
  `OperationalError` with `sqlstate` 28P01.
- **Kerberos.** See "Kerberos authentication" above. The driver loads the
  system GSSAPI library on Linux and macOS. This driver has no Windows
  single sign-on (SSPI): on Windows, use a password.

## Session settings

The driver applies NPS session settings to every new connection, after login.
Give them per connection:

```python
conn = smartwire.connect(..., session={"time_zone": "Europe/Warsaw",
                                       "query_timeout": 600})
```

Or set them once for all connections, from the lowest to the highest source:
the machine file (`/etc/smartwire/session.conf`, on Windows
`%ProgramData%\SmartWire\session.conf`), the user file
(`~/.smartwire/session.conf`, on Windows `%APPDATA%\SmartWire\session.conf`),
the environment variables `SMARTWIRE_SESSION_<NAME>`, and `session=`.
The settings are: `time_zone`, `client_application_name`,
`client_workstation_name`, `client_user_id`, `client_accounting_string`,
`priority` (`LOW`, `NORMAL`, `HIGH`, `CRITICAL`), `query_timeout`,
`inlist_threshold`, `show_deleted_records`, `serializable`,
`max_query_restarts`, `enable_hashjoin`, `enable_mergejoin`,
`enable_nestloop`, `enable_seqscan`, `enable_jit_stats`, `enable_jit_join`,
`enable_factrel_planner` and `factrel_size_threshold`. An unknown name is an
error at connect time. The file format and the rules are in
[session-settings.md](https://github.com/smart-associates/smartwire/blob/main/docs/session-settings.md).


## Type mapping

| NPS type | Python type |
|---|---|
| BYTEINT, SMALLINT, INTEGER, BIGINT | `int` |
| REAL, DOUBLE PRECISION | `float` |
| NUMERIC | `decimal.Decimal` |
| DATE, TIME, TIMESTAMP | `datetime.date`, `datetime.time`, `datetime.datetime` |
| TIME WITH TIME ZONE | `str`, for example `23:59:59+00` |
| INTERVAL | `str`, for example `-3 mons` |
| BOOLEAN | `bool` |
| CHAR, VARCHAR | `str`, decoded with `char_varchar_encoding` (default `'latin9'`) |
| JSON, JSONB, JSONPATH (NPS 11.2) | `str`: the JSON text, decoded as UTF-8, or as LATIN9 when the bytes are not valid UTF-8 (`json_encoding`) |
| NCHAR, NVARCHAR | `str` (UTF-8). NCHAR(n) is padded to n characters. |
| VARBINARY, ST_GEOMETRY | `bytes` |
| NULL | `None` |

`text_values=True` returns NUMERIC, DATE, TIME and TIMESTAMP as strings. A
BC date raises `DateValueError` (`sqlstate` 22008), because Python cannot hold
it. A timezone-aware `datetime` parameter raises `InterfaceError`, so the
offset is never lost without notice.


Fetch speed: the row decoder asks once per row whether DEBUG logging is on,
reads NUMERIC with Python integers, and builds DATE and TIMESTAMP values
without a text round trip. A fetch of 1.5 million rows of nine types
(median of three runs, real appliance) fell from 144 s to 40 s; a fetch of
one INTEGER column fell from 17 s to 9 s. The values are unchanged.

## Catalog API and DDL reconstruction (#944)

`smartwire.catalog` reads the NPS catalog and reconstructs DDL on an open
connection. It works on NPS 7.2 and NPS 11.2.

```python
import smartwire
from smartwire import catalog

conn = smartwire.connect(...)
catalog.tables(conn, "ORD%", schema_pattern="ADMIN")   # a list of dict rows
catalog.columns(conn, "ORDERS", schema="ADMIN")
catalog.keys(conn, "ORDERS", schema="ADMIN")["primary_key"]
print(catalog.ddl(conn, "table", "ORDERS", schema="ADMIN"))
```

| Function | Result |
|---|---|
| `databases(conn, pattern=None)` | The databases. |
| `schemas(conn, pattern=None, database=None, include_system=False)` | The schemas of a database. |
| `tables(conn, pattern=None, schema_pattern=None, database=None, objtype_pattern=None, include_system=False)` | The tables. `objtype` is `TABLE`, `EXTERNAL TABLE` or `TEMP TABLE`. |
| `views(conn, pattern=None, schema_pattern=None, database=None, include_system=False)` | The views. |
| `columns(conn, relation, schema, database=None)` | The columns of one table, view or sequence, in column order. |
| `keys(conn, relation, schema, database=None)` | A dict with the lists `primary_key`, `unique_keys`, `foreign_keys` and `referencing_keys`. One row for each key column. |
| `procedures(conn, pattern=None, schema_pattern=None, database=None)` | The stored procedures, one row for each overload. |
| `synonyms(conn, pattern=None, schema_pattern=None, database=None)` | The synonyms. |
| `sequences(conn, pattern=None, schema_pattern=None, database=None, include_system=False)` | The sequences. |
| `table_sizes(conn, pattern=None, schema_pattern=None, database=None, include_system=False)` | The storage of each table and external table: `allocated_bytes`, `used_bytes` and `skew`. They are `None` for a table with no data on disk. |
| `sessions(conn, user_pattern=None, database_pattern=None)` | The sessions. |
| `running_queries(conn)` | The queries that run now. |
| `query_history(conn, user_pattern=None, database_pattern=None)` | The recent queries, newest first. |
| `users(conn, pattern=None)` | The users. |
| `groups(conn, pattern=None)` | The groups. |
| `group_members(conn, group_pattern=None, user_pattern=None)` | The group and user pairs. |
| `functions(conn, pattern=None, schema_pattern=None, database=None, include_system=False)` | The user-defined functions, one row for each signature. |
| `aggregates(conn, pattern=None, schema_pattern=None, database=None, include_system=False)` | The user-defined aggregates, one row for each signature. |
| `objects(conn, pattern=None, schema_pattern=None, objtype_pattern=None, database=None, include_system=False)` | A search across the object types of a database. NPS lists no synonym and no procedure here: use `synonyms()` and `procedures()`. |
| `plain_views(conn, pattern=None, schema_pattern=None, database=None)` | The plain views only (OBJTYPE `VIEW`): never a materialized, system or management view. |
| `external_table(conn, relation, schema, database=None)` | The `DATAOBJECT` and the options of one external table, as a list with one row. |
| `ddl(conn, kind, name, schema, database=None, **more)` | The DDL as one text. `kind` is `table`, `external_table`, `view`, `procedure`, `synonym` or `sequence`. |
| `ddl_statements(conn, kind, name, schema, database=None, **more)` | The same DDL as a list of statements, in the order to run them. |
| `export_ddl(conn, schema, database=None, objects=None)` | The DDL of the sequences, tables, external tables, views, procedures and synonyms of one schema, as a list of statements in the order to run them. `objects` limits the kinds, for example `["table", "view"]`. |
| `query(conn, key, **params)` | Any query row of the file by its key, for example `query(conn, "distribution_columns", schema="ADMIN", relation="ORDERS")`. |
| `server_version(conn)` | The NPS version as a tuple, for example `(11, 2, 1, 10)`. |
| `escape_like(name)` | A LIKE pattern that matches the name exactly. |

Rules:

- Each row is a dict. The keys are the lower-case column names of the query.
- A name reads as an SQL statement reads it. A plain name folds to the
  `identifier_case` of the server (`UPPERCASE` on NPS 7.2 and NPS 11.2), so
  `columns(conn, "orders", "admin")` finds ORDERS in ADMIN. A name in
  double quotes keeps its case: `'"MixedCase"'` finds MixedCase, and a
  doubled `""` is one quote. A name that starts with a double quote must
  end with one. The fold works on each character on its own and keeps a
  character that has no single-character form (NPS stores `icx_straße` as
  `ICX_STRAßE`). The same rule holds for each name and each LIKE pattern
  of every named function. The module reads `identifier_case` once for each
  connection, with the query `identifier_case` of the file. The generic
  `query()` does not fold: it takes a name as NPS stores it.
- A pattern is a LIKE pattern: `_` matches one character and `%` matches
  any text. `None` matches every name. Use `escape_like()` for an exact
  name: `catalog.tables(conn, catalog.escape_like("MY_TABLE"))`.
- `database=None` reads the catalog of the current database.
- `include_system=True` also lists the system objects (object id below
  200000).
- A failed read raises the driver error (for example
  `ServerProgrammingError`). It never returns an empty list.
- `columns()`, `keys()`, `ddl()` and `ddl_statements()` raise
  `catalog.ObjectNotFoundError` when the object is not there. A table with
  no key gives four empty lists.
- Values go to the server as bound parameters. The module checks and
  quotes each identifier.
- A user without the ADMIN privilege sees only some rows of `sessions()`,
  `users()`, `groups()` and `query_history()`. That is a valid answer, not
  an error. In `query_history()`, NPS gives the rows of other users with
  `qh_user`, `qh_database` and `qh_sql` set to `None`. A user or database
  pattern skips these rows.

DDL:

- A procedure needs `arguments=`, the `arguments` text of `procedures()`,
  for example `arguments="(INTEGER, CHARACTER VARYING(20))"`.
- A sequence needs `database=`.
- To run the DDL, execute each statement of `ddl_statements()` on its own.
  The body of a procedure holds `;` characters, so do not split the text
  of `ddl()`.
- The table rule renders a permanent table only. For an external table use
  `kind="external_table"`. For a temporary table the call raises
  `catalog.CatalogError` with the reason.
- The external table rule renders every option that the catalog holds, the
  defaults too. It refuses, with `catalog.CatalogError`, a fixed-length or
  compressed external table, a table with an option that the catalog does
  not give back (for example `LAYOUT`), and a table whose `DATAOBJECT` path
  holds a single quote: NPS stores such a path one character short.
- NPS keeps `TIMEROUNDNANOS` and `TIMEEXTRAZEROS` in one catalog column. The
  DDL gives `TIMEEXTRAZEROS TRUE` for both.
- The sequence DDL starts at the next value of the sequence. NPS has no
  CACHE clause.
- A table with a foreign key needs the referred table first.

DDL export:

- `export_ddl()` gives the statements in the order of the `ddl.export`
  rows of the file: sequences, tables in creation order, external tables,
  views in creation order, procedures, synonyms.
- The export holds these six kinds only. It does not export functions,
  aggregates, libraries or materialized views. A schema that holds them is
  not an error.
- A schema that does not exist raises `ObjectNotFoundError`. A plain name
  folds first, so `export_ddl(conn, "admin")` exports ADMIN on an UPPERCASE
  system. A quoted name keeps its case, so `export_ddl(conn, '"admin"')`
  raises on such a system.
- `objects` is a list of kinds; the case of a kind does not matter. A plain
  string, an empty list or an unknown kind raises `CatalogError`.
- A listed object that a rule refuses, or that another session drops
  during the export, raises an error that names the object. The call never
  returns a partial export. A schema that exists but holds no object of the
  six kinds gives an empty list.

**Warning: review reconstructed DDL before you run it, if another user
owns the object or can change it.** A column default, a view definition
and a procedure body are text that the owner of the object wrote. The DDL
contains that text, and it runs with your rights when you run the DDL.
Read the DDL of each such object before you execute it.

The module limits what this text can do, but it cannot judge its meaning:

- A name and a comment are always a quoted identifier or a quoted literal.
- A column default, a view definition and every other SQL fragment of the
  catalog must be one piece of one statement. The SQL lexer of the driver
  checks it. A `;` outside a literal, a literal or a comment that does not
  end, and a `--` comment at the end of the text are refused. A view
  definition may end with one `;`.
- A procedure body with the word `END_PROC` in it is refused, in any
  letter case and in any place. The word would close the body early.
- A refused object raises `catalog.CatalogError`. The call gives no DDL
  for it.

Every query and every DDL rule is data: the file `catalog-queries.json` in
the package, a copy of `smartwire-drivers/catalog-queries.json`. The file
holds one row for each query, with the NPS versions that it applies to.
The first active row in `rule_order` for the server version wins.

## Bulk load: `load_rows()` and `load_csv()`

`smartwire.load_rows()` and `smartwire.load_csv()` load many rows through
ONE external-table statement: `INSERT INTO t SELECT * FROM EXTERNAL
'<file>' (...) USING (REMOTESOURCE 'odbc' ...)`. The driver writes the rows
to a private temporary file and serves it to NPS. The same call works on
NPS 7.2 and NPS 11.2.

```python
import smartwire

conn = smartwire.connect(host="nps", database="DB", user="u", password="p")

res = smartwire.load_rows(conn, "ORDERS",
                          [(1, "Café", 9.5), (2, None, 12.25)],
                          columns=["ID", "NAME", "PRICE"])
print(res.sent, res.inserted, res.rejected, res.created)   # 2 2 0 True

res = smartwire.load_csv(conn, "ORDERS", "/data/orders.csv",
                         max_errors=10)
for bad in res.bad_rows:      # rows that the server left out
    print(bad)
```

| Argument | Default | Meaning |
|---|---|---|
| `table`, `schema` | `schema=None` | The target. Names follow the SQL identifier rules: a plain name folds to the server's identifier case (upper case on default NPS), so `"orders"` loads `ORDERS`. A name written in double quotes, for example `'"orders"'`, keeps its case; `""` inside it is one double quote. Column names, dict keys and CSV header names follow the same rule. The load refuses, with `ProgrammingError` and before any statement, an empty quoted name (`'""'`), a plain name with a double quote inside, a quoted name that is not complete, and a plain name that holds `.` in any position (table, schema, column, dict key, CSV header); it refuses two names that are one column (`a,a`, or `a` and `A`). `None` is the current schema. |
| `rows` (`load_rows`) | required | A list of sequences, or a list of dicts. Every dict must have exactly the keys of the first row. |
| `path` (`load_csv`) | required | A UTF-8 CSV file. `header=True` reads the column names from the first record. `delimiter=","` and `quote='"'` set the dialect. |
| `columns` | `None` | Names, or `(name, type)` pairs. A pair gives the type of a new column. |
| `create` | `'if_missing'` | `'if_missing'` creates a missing table. `'never'` raises when the table does not exist. |
| `max_errors` | `0` | The number of bad rows that the load may leave out. `0`: one bad row fails the whole load and nothing is inserted. |

The result is a `LoadResult` with `table`, `sent`, `inserted`, `rejected`
(`sent - inserted`), `created` and `bad_rows`.

- `inserted` comes from the command tag of the INSERT, never from the
  count of rows sent. A row is never dropped in silence: each left-out row
  is in `rejected`, and the driver logs a WARNING.
- More bad rows than `max_errors` raise `BadRowsError` (a `DataError`).
  Its `bad_rows` lists the rows that the server logged. Any other server
  error of the INSERT keeps its own class and SQLSTATE, with the logged
  bad rows in its `bad_rows` attribute.
- The WARNING of a left-out row and the message of `BadRowsError` name the
  row, the column and the type, then "refused by the server". They never
  carry the value or any part of the server reason. The full
  server reason (it can quote the field) is in `bad_rows` and in the DEBUG
  log. A value that the driver refuses is named by its row, its column and
  the code point of the character, never by its text.
- With autocommit off, a load that fails after the INSERT ran (bad rows,
  a count above the rows sent, a file the server never read, a log outside
  the work directory) marks your transaction failed. `commit()` raises
  `TransactionRolledBackError`; `rollback()` works and also removes a table
  that the load created.
- Blanks around a plain name are not part of it, as in SQL: the CSV header
  `id, name` loads the columns `ID` and `NAME`. A quoted name keeps the
  blanks inside its quotes.
- A plain SQL name cannot hold a dot. `sales.orders` is refused: pass the
  schema in `schema=`, or quote the name if the dot is part of it. A
  column such as `price.usd` must be quoted too:

  ```python
  smartwire.load_rows(conn, "ORDERS", [(1, 9.5)],
                      columns=["ID", '"price.usd"'])
  smartwire.load_rows(conn, "ORDERS", [(1, 9.5)], schema="SALES")
  # CSV header line: id,"""price.usd"""  (the field is "price.usd")
  ```
- The load runs in your transaction. With `autocommit=False` the helper
  never commits. Under autocommit the helper runs CREATE TABLE and the
  INSERT in one transaction of its own. A table that the helper created
  does not stay after a failed load.
- An existing table decides the types. For a new table the type of each
  column comes from the type rules in `bulk-load.json`: integers are
  `BIGINT`, `Decimal` values are `NUMERIC(p,s)`, floats are
  `DOUBLE PRECISION`, text is `NVARCHAR(n)`, bytes are `VARBINARY(n)`. The
  helper reads every value before it decides. The table is
  `DISTRIBUTE ON RANDOM`.
- `load_csv()` reads an unquoted empty field as NULL and a quoted empty
  field (`""`) as the empty string. A bad row names its CSV line.
- A key or a value of `bulk-load.json` that the driver does not implement
  raises `LoadRulesError` when the file loads.
- A value that the target column cannot hold raises before the load
  starts and names the row and the column. Examples: a character that
  LATIN9 cannot hold in a `VARCHAR` column, a NUL character, a
  timezone-aware `datetime`, and infinity for a `REAL` column (NPS stores
  0.0 in silence).
- The temporary directory (mode 0700) and file (mode 0600) are deleted in
  every case. With `local_data_dir` set, they are inside that directory.
  During the load statement the driver serves exactly that file and
  refuses every other file that the server names. The server may write
  its log files only into that directory, and an unload request in the
  statement is refused. The `executemany` bulk path uses the same guard.
- `VARCHAR` and `CHAR` values go as LATIN9; `NVARCHAR`, `NCHAR`, `JSON`,
  `JSONB` and `JSONPATH` values go as UTF-8.
- A load with no row into a new table needs the type of each column in
  `columns`: no value can choose it.

Every rule is data: the file `bulk-load.json` in the package, a byte-equal
copy of `smartwire-drivers/bulk-load.json`. It holds the SQL text, the
USING options, the type rules, the CSV text rules and the escape rule.
A new row in the file changes the behaviour with no code change.

The escape rule, proven live on NPS 7.2 and NPS 11.2: the delimiter is
`|`, the escape character is `\`, and NULL is the bare marker `\N`. The
writer puts `\` before `\`, `|`, CR and LF. So the empty string, the text
`\N`, the text `NULL`, a backslash, the delimiter, CR and LF all load as
the same text.

## Arrow and pandas: `load_arrow()`, `load_dataframe()`, `fetch_arrow()`, `fetch_dataframe()`

pyarrow and pandas are optional. Install `pip install 'smartwire[arrow]'` or
`pip install 'smartwire[pandas]'`. `import smartwire` works without them. A
function that needs a missing package raises `ImportError` with the pip
command.

```python
import smartwire, pyarrow as pa

smartwire.load_arrow(conn, table, "SALES")            # pyarrow Table, RecordBatch or RecordBatchReader
smartwire.load_dataframe(conn, df, "SALES")           # pandas DataFrame

cur.execute("SELECT * FROM SALES")
table = cur.fetch_arrow()                             # pyarrow Table, one typed column per column
cur.execute("SELECT * FROM SALES")
df = cur.fetch_dataframe()                            # pandas DataFrame, Arrow-backed dtypes
```

Both loads use the bulk load of `load_rows()` (same `schema`, `create` and
`max_errors` keywords, same result, same rules). A new table gets the NPS
type of each Arrow type. An existing table keeps its own types.

| Arrow type | NPS type |
|---|---|
| int8, int16, int32, int64 | BYTEINT, SMALLINT, INTEGER, BIGINT |
| float32, float64 | REAL, DOUBLE PRECISION |
| decimal128(p, s) | NUMERIC(p, s), p up to 38, s 0 or more |
| string, large_string | NVARCHAR(n), n from the longest value (NVARCHAR(255) when no value) |
| bool | BOOLEAN |
| date32 | DATE |
| time64[us] | TIME |
| timestamp[us], with or without a time zone | TIMESTAMP (a zone-aware value is stored as its UTC time) |
| timestamp[s], timestamp[ms] | TIMESTAMP (widened to microseconds, no loss) |
| timestamp[ns] | TIMESTAMP only when every value is a whole number of microseconds |
| binary, large_binary | VARBINARY(n) (a 0x00 byte cannot load: the bulk load refuses it) |

The load refuses, with a `ProgrammingError` that names the column and the
type and before it sends a row: unsigned integers, float16, decimal256 and
decimal precision above 38, date64, time32, duration, interval, dictionary
(cast it to its value type), list, struct, map, null and fixed-size binary
types, NaN in a float column, a timestamp that has nanoseconds, and a value
that Python cannot hold. The driver never rounds, widens, truncates or
turns a value into text to make it fit.

`load_dataframe()` does not load the index (call `df.reset_index()` first).
A column of only None (Arrow type null) loads as NULLs: an existing table keeps its own column type, a new table gets NVARCHAR(255).
As everywhere in pandas, NaN in a float column is a missing value and loads
as NULL. Column names must be strings.

`fetch_arrow()` and `fetch_dataframe()` read the rest of the result set. The
Arrow types are: BYTEINT int8, SMALLINT int16, INTEGER int32, BIGINT int64,
REAL float32, DOUBLE PRECISION float64, NUMERIC decimal128(38, s) with s the
largest scale among the values of that result (NPS sends no scale; two fetches of the same column can differ in scale), BOOLEAN bool, DATE
date32, TIME time64[us], TIMESTAMP timestamp[us] (no zone), binary types
binary. Character types and any other type (such as INTERVAL) are string.
`fetch_dataframe()` uses Arrow-backed dtypes, so an integer column with NULL
stays an exact integer and no value turns into a float.

## JSON values (#1063)

NPS 11.2 sends a JSON, JSONB or JSONPATH value with no fixed encoding.
When every character of the value exists in LATIN9, the bytes are LATIN9
(`é` is `e9`). When one character does not, the bytes are the UTF-8 form
of the whole value. The wire has no marker.

The driver decodes such a value as UTF-8. If the bytes are not valid
UTF-8, it decodes them as LATIN9. It never raises `CharacterDecodeError`
for these types in this mode. The value is the JSON text as `str`; use
`json.loads(value)` to parse it.

`connect(json_encoding=...)` forces one decode:

| Value | Decode |
|---|---|
| `'auto'` (default) | UTF-8, then LATIN9 when the bytes are not valid UTF-8 |
| `'utf8'` | UTF-8 only. Invalid bytes raise `CharacterDecodeError` (22021). |
| `'latin9'` | LATIN9 only |

Known limit of the server: a LATIN9 value whose bytes are also valid
UTF-8 reads as the UTF-8 text. Example: `Ã©` (bytes `c3 a9`) reads as
`é`. The bytes cannot show this case. If all your JSON text is LATIN9,
set `json_encoding='latin9'`.

NCHAR and NVARCHAR stay strict UTF-8. CHAR and VARCHAR use
`char_varchar_encoding`. NPS 7.2 has no JSON types.

## Cancel and timeouts

- `conn.cancel()` and `cursor.cancel()` send a cancel request for the
  running statement. They are safe to call from another thread.
- `conn.query_timeout` and `cursor.query_timeout` (seconds, 0 = no limit)
  end a statement that runs too long with `QueryTimeoutError`. The
  `query_timeout` session setting gives the start value.
- `timeout` in `connect()` is the socket timeout in seconds.
- TCP keepalive is on by default: a dead server of an idle connection is
  found in about 2 minutes (`tcp_keepalive_idle=60`,
  `tcp_keepalive_interval=15`, `tcp_keepalive_count=4`).


## Links

- PyPI: [smartwire](https://pypi.org/project/smartwire/), and the alias [smartwire-python](https://pypi.org/project/smartwire-python/)
- Change log: [`driver-src/README-SMART.md`](driver-src/README-SMART.md)
- SQLAlchemy dialect: [`../smartwire-sqlalchemy`](../smartwire-sqlalchemy/README.md)
- In-database analytics: [`../smartwire-pyida`](../smartwire-pyida/README.md)
- Issues: [github.com/smart-associates/smartwire/issues](https://github.com/smart-associates/smartwire/issues)

## API reference

Everything below is read from `driver-src/smartwire` on `main`. The module is `smartwire` (`import smartwire`). The DB-API values are `apilevel = "2.0"`, `threadsafety = 1` (share the module, not a connection or a cursor) and `paramstyle = "qmark"` (`?` markers). This section lists names, signatures and defaults. The sections above explain the behaviour in detail.

### `smartwire.connect(...)`

`connect()` returns a `Connection`. It validates every option before it opens a socket.

```python
import smartwire

conn = smartwire.connect(user="alice", host="nps-host.example.com",
                         database="SYSTEM", password="...", securityLevel=2)
```

| Option | Type | Default | What it does |
|---|---|---|---|
| `user` | str | required | Database user name. |
| `host` | str | `'localhost'` | Server host name. |
| `unix_sock` | str | `None` | Path of a Unix socket. Use it instead of `host`. |
| `port` | int | `5480` | NPS port. |
| `database` | str | `None` | Database name. |
| `password` | str | `None` | Password. The driver ignores it when `kerberos=True`. |
| `ssl` | bool or dict | `None` | Ask for TLS. A dict takes `ssl_verify` (`'none'`, `'ca'` or `'full'`), `ca_certs` (path of a CA file) and `ciphers` (OpenSSL cipher string). A TLS request at `securityLevel=0` raises the level to 2. At `securityLevel=1` it raises `InterfaceError`. See "TLS cipher list". |
| `securityLevel` | int | `0` | 0 prefer cleartext, 1 cleartext only, 2 prefer TLS, 3 TLS only. Any other value raises `ProgrammingError` before a socket opens. |
| `timeout` | float | `None` | Socket timeout in seconds. Must be `None` or a finite number above 0. |
| `application_name` | str | `None` | Accepted for upstream compatibility. The driver does not use it. Use `session={"application_name": ...}`. |
| `max_prepared_statements` | int | `1000` | Accepted for upstream compatibility. The driver does not use it. |
| `datestyle` | str | `'ISO'` | `'ISO'` is the only value the driver reads. See "Dates and `connect()` options". |
| `logLevel` | int or None | `-1` | `-1` or `None` sets no level (the application's logging decides). 0 DEBUG, 1 INFO, 2 WARNING, or a `logging` level. |
| `tcp_keepalive` | bool | `True` | TCP keepalive. See "TCP keepalive (#257)". |
| `char_varchar_encoding` | str | `'latin9'` | Python codec for CHAR and VARCHAR, in any case; `latin-9` is also accepted. An unknown codec raises before a socket opens. |
| `json_encoding` | str | `'auto'` | Decode of JSON, JSONB and JSONPATH values: `'auto'`, `'utf8'` or `'latin9'`. See "JSON values (#1063)". Another value raises before a socket opens. |
| `logOptions` | `LogOptions` | `LogOptions.Inherit` | `Inherit` follows the application's logging. `Logfile` also writes a log file. |
| `pgOptions` | str | `None` | Sent to the server in the startup message. |
| `kerberos` | bool | `False` | Authenticate from the Kerberos ticket cache. See "Kerberos authentication". |
| `local_data_dir` | str | `None` | Confine the client files of external tables to this directory. `None` accepts every server-named path. See "External tables". |
| `session` | dict | `None` | Session settings, for example `{"query_timeout": 30}`. The highest source of the settings in `docs/session-settings.md`. |
| `require_forward_secrecy` | bool | `False` | Refuse a TLS session without forward secrecy, and refuse cleartext. See "TLS forward secrecy (#134)". |
| `tcp_keepalive_idle` | int | `60` | Seconds of idle time before the first probe (1 to 32767). |
| `tcp_keepalive_interval` | int | `15` | Seconds between probes (1 to 32767). |
| `tcp_keepalive_count` | int | `4` | Number of probes (1 to 127). |
| `text_values` | bool | `False` | `True` returns the string form of NUMERIC, DATE, TIME and TIMESTAMP from a table. See "Behaviour changes in 0.2.9". |
| `unload_overwrite` | bool | `False` | `True` lets an external-table unload replace an existing client file. |
| `unload_timestamp` | bool | `False` | `True` writes an unload whose file exists to `NAME.YYYYMMDD-HHMMSS`. `unload_overwrite=True` wins. |
| `executemany_bulk_rows` | int | `20` | Bulk-load threshold of `executemany()`. 0 turns it off. |
| `on_connect` | callable | `None` | `on_connect(conn)` runs after the login and before `connect()` returns, for example to set the session up. When it raises, the driver closes the connection and raises the error. It must not leave a transaction open: then `connect()` raises `ProgrammingError`. A value that is not callable raises before a socket opens. |

Boolean options also accept the strings `'true'` and `'false'`. An unknown value raises before a socket opens.

### `smartwire.session_state(session_id, **connect_options)`

Returns a `SessionCheck` named tuple `(state, status, command, reason)`. `state` is `SESSION_RUNNING` (`'running'`), `SESSION_GONE` (`'gone'`) or `SESSION_UNKNOWN` (`'unknown'`). It opens a new connection with `connect_options`, reads one `_V_SESSION` row, and closes the connection. It never raises for a server or network problem: the state is `'unknown'` and `reason` says why. A `session_id` that is not an integer raises `ProgrammingError`. See "Did the lost session still run? (#258)".

```python
check = smartwire.session_state(conn.session_id, user="alice", host="nps-host.example.com",
                                database="SYSTEM", password="...")
```

### `Connection`

| Member | Signature or type | Purpose |
|---|---|---|
| `cursor()` | `-> Cursor` | Creates a cursor on this connection. |
| `commit()` | `-> None` | Commits the open transaction. With none open, it sends nothing. Raises `TransactionRolledBackError` for a failed transaction and `CommitOutcomeUnknownError` when the link breaks during the COMMIT. |
| `rollback()` | `-> None` | Rolls back the open transaction. With none open, it sends nothing. |
| `transaction()` | `-> context manager` | One transaction: `COMMIT` at the end of the `with` block, `ROLLBACK` on an exception. See "The transaction block". |
| `close()` | `-> None` | Closes the connection. An open transaction is rolled back by the server. Raises `ConnectionClosedError` when already closed. |
| `cancel()` | `-> bool` | Sends a cancel request for the running statement. Safe to call from another thread. Returns `False` when no statement runs. When the answer may be complete already (an open stream), the request goes out only when the driver must wait for the server, so that a cancel never aborts an idle transaction (#1025). |
| `autocommit` | property, bool, default `True` | `False` starts a transaction with `BEGIN` before the first statement. Setting `True` with an open transaction commits it. |
| `in_transaction` | bool, read it | `True` while a transaction is open. |
| `session_id` | property, int or `None` | Server session id (`_V_SESSION.PID`). It stays readable after the connection is lost. |
| `query_timeout` | number, seconds | Per-statement limit. It starts from the `query_timeout` session setting. 0 means no limit. A statement over the limit raises `QueryTimeoutError`. The cancel goes out only while the server still works on the statement: never after the complete answer is here (#1025). |
| `executemany_bulk_rows` | int | The value of the connect option. |
| `with` | context manager | `__exit__` calls `close()` and ignores `ConnectionClosedError`. |

The connection also carries the exception classes as attributes (`conn.Error`, `conn.DatabaseError`, `conn.InterfaceError`, `conn.OperationalError`, `conn.ProgrammingError`, `conn.IntegrityError`, `conn.InternalError`, `conn.NotSupportedError`, `conn.Warning`, `conn.ConnectionClosedError`, `conn.CommitOutcomeUnknownError`), as the DB-API extension asks.

### `Cursor`

```python
with conn.cursor() as cur:
    cur.execute("SELECT id, name FROM t WHERE id > ?", [10])
    for row in cur:
        print(row)
```

| Member | Signature or type | Purpose |
|---|---|---|
| `execute` | `(operation, args=None, stream=None) -> Cursor` | Runs one SQL text. `args` is a sequence of `?` values. `stream` is a file-like object for COPY. Blank SQL raises `ProgrammingError`. `SET DATESTYLE` raises `NotSupportedError`. A statement in a failed transaction raises `TransactionAbortedError`. A timezone-aware `datetime` argument raises `InterfaceError`. |
| `executemany` | `(operation, param_sets) -> Cursor` | Runs the statement for each parameter set. See "Behaviour changes in 0.2.9" for the one-transaction and bulk-load rules. |
| `callproc` | `(procname, parameters=None) -> tuple` | Sends `CALL procname(?, ...)` with bound values. `procname` is a name or `schema.name`, unquoted or in double quotes. Another text raises `ProgrammingError`. Returns the parameters; read the result with `fetchone()`. NPS has no OUT parameters. |
| `fetchone` | `() -> tuple or None` | Next row, or `None` at the end. |
| `fetchmany` | `(num=None) -> tuple` | Next `num` rows (default `arraysize`). A negative size raises `ProgrammingError`. |
| `fetchall` | `() -> tuple` | All remaining rows. |
| `nextset` | `() -> True or None` | Moves to the next result set of a multi-statement text. See "Multi-statement SQL and `nextset()`". |
| `cancel` | `() -> bool` | Cancels the statement of this cursor. `False` when it runs none. |
| `close` | `() -> None` | Closes the cursor. It reads the rest of an open result first. |
| `clear` | `() -> None` | Resets rows, rowcount and notices. `arraysize` stays set. |
| `setinputsizes`, `setoutputsize` | `(...)` | No-ops, as the DB-API allows. |
| `description` | property | `None`, or a tuple of 7-item tuples `(name, type_code, None, None, None, None, None)`. |
| `rowcount` | property, int | Rows produced or affected. -1 when unknown. |
| `rownumber` | property, int or `None` | The 0-based index of the next row of the result set. `None` when the cursor has no result set. |
| `statusmessage` | property, str or `None` | The command tag of the last statement that completed, for example `'INSERT 0 3'`. A query gives `'SELECT'` with no count. A whole result (no more rows than `fetch_size`) has its tag at once; a streamed result has it after the last row is read. When a later statement of a SQL text fails, the tag of the statement before it stays. `None` before the first statement and when the first statement fails. |
| `arraysize` | int, default `1` | Default size of `fetchmany()`. |
| `fetch_size` | int, default `1000` | Rows per read of an open result. 0 reads all. A value that is not an integer of 0 or more raises `ProgrammingError`. See "Large results stream (#408)". |
| `query_timeout` | number or `None` | Per-cursor limit in seconds. `None` uses the connection value. 0 means no limit. |
| `notices` | deque | Server notices of the last `execute()`. |
| `connection` | property | The connection (the DB-API extension warns on use). |

### Exceptions

All classes are in the `smartwire` namespace and derive from PEP 249: `Warning`, `Error`, `InterfaceError`, `DatabaseError`, `DataError`, `OperationalError`, `IntegrityError`, `InternalError`, `ProgrammingError`, `NotSupportedError`, plus the array errors `ArrayContentNotSupportedError`, `ArrayContentNotHomogenousError` and `ArrayDimensionsNotConsistentError`. The driver adds these:

| Class | Base | Raised when |
|---|---|---|
| `QueryTimeoutError` | `OperationalError` | The `query_timeout` limit ended a statement. |
| `TransactionAbortedError` | `InternalError` | A statement ran in a failed transaction (`sqlstate` 25P02). |
| `TransactionRolledBackError` | `OperationalError` | `commit()` ended in a rollback (`sqlstate` 40000). |
| `CommitOutcomeUnknownError` | `OperationalError` | The link broke during COMMIT (`sqlstate` 08007). |
| `ClientFileError` | `OperationalError`, `ProgrammingError` | An external-table client file failed locally. |
| `ClientReadError` | `DataError` | The client cannot read a value of a row (`sqlstate_source` "client"). The transaction stays usable. |
| `CharacterDecodeError` | `ClientReadError` | A text value of a row does not decode (`sqlstate` 22021). |
| `DateValueError` | `ClientReadError` | A BC DATE or TIMESTAMP in typed mode (`sqlstate` 22008). |
| `ConnectionClosedError` | `InterfaceError` | The connection is closed (`smartwire.core`). |
| `BadRowsError` | `DataError` | A bulk load had more bad rows than `max_errors`. `bad_rows` lists them. |
| `LoadRulesError` | `Error` | The file `bulk-load.json` is missing, of another version, or has no rule for the server version. |
| `catalog.CatalogError` | `Error` | The server gives an `identifier_case` that no active `identifier_folds` row of `catalog-queries.json` knows. A bulk load raises it before any CREATE, INSERT or BEGIN, because it folds a plain name with the catalog rule. |

A server error is raised as `ServerProgrammingError`, `ServerIntegrityError`, `ServerDataError` or `ServerOperationalError` (in `smartwire.core`). Each has `sqlstate`, `sqlstate_source` and `rule` attributes. The mapping is in `error-rules.json`.

### Types and constants

- Constructors: `Date`, `Time`, `Timestamp`, `DateFromTicks`, `TimeFromTicks`, `TimestampFromTicks`, `Binary`, and the PostgreSQL helpers `Interval`, `PGEnum`, `PGJson`, `PGJsonb`, `PGText`, `PGTsvector`, `PGVarchar`.
- Type objects: `STRING`, `NUMBER`, `DATETIME`, `BINARY`, `ROWID`. A type object compares equal to each `type_code` of its group.
- `LogOptions`: `Disabled`, `Inherit`, `Logfile`.
- `SESSION_RUNNING`, `SESSION_GONE`, `SESSION_UNKNOWN`, `SessionCheck`.

## Changes from IBM nzpy

Compared with IBM nzpy at fork point `76434bb`. Rows are verified against `git show 76434bb:nzpy/core.py`, `nzpy/__init__.py` and `nzpy/handshake.py`.

| Kind | Item | IBM nzpy | This build |
|---|---|---|---|
| CHANGED | Module name | `import nzpy` | `import smartwire` (package `smartwire`; `smartwire-python` is an alias) |
| CHANGED | `connect()` `port` | `5432` | `5480` |
| CHANGED | `connect()` `char_varchar_encoding` | `'latin'` (Latin-1) | `'latin9'` (ISO 8859-15) |
| CHANGED | `connect()` `logLevel` | `0` (DEBUG) | `-1` (no level; the application decides) |
| CHANGED | `connect()` `application_name`, `max_prepared_statements` | Sent to the server or used | Accepted, not used |
| CHANGED | `securityLevel` | Any value passed to the server | Only the integers 0 to 3; otherwise `ProgrammingError` |
| CHANGED | `timeout` | Passed to `settimeout()` unchecked | `None` or a finite number above 0; otherwise a driver error |
| CHANGED | `ssl` dict | `ca_certs` only | Also `ssl_verify` and `ciphers`; a TLS request raises `securityLevel` 0 to 2 |
| CHANGED | `Cursor.execute()` string parameters | Single quotes not doubled | Single quotes doubled |
| CHANGED | `Cursor.execute()` blank SQL | Sent to the server (empty-query answer) | Raises `ProgrammingError`, nothing is sent |
| CHANGED | `Cursor.execute()` with `autocommit=False` | After the first `commit()` each statement committed at once | `BEGIN` for each transaction; `TransactionAbortedError` after an error |
| CHANGED | `Cursor.executemany()` | One round trip and one commit for each set | One transaction under autocommit; bulk load from 20 sets |
| CHANGED | `Cursor.fetchmany()` | Negative size not checked | Negative size raises `ProgrammingError` |
| CHANGED | `Cursor.clear()` | Reset `arraysize` to 1 | `arraysize` stays set |
| CHANGED | `Cursor.close()` | Dropped the connection reference | Also reads the rest of an open result and empties cached rows |
| CHANGED | `Cursor.description` | 2 items filled | 7 items; items 3 to 7 are `None` |
| CHANGED | `Connection.commit()` | Sent COMMIT always; a failed transaction read as success | No-op with no transaction; `TransactionRolledBackError` or `CommitOutcomeUnknownError` |
| CHANGED | `Connection.rollback()` | Did not check the answer | Raises `OperationalError` unless the answer has the ROLLBACK tag |
| CHANGED | `Connection.close()` | Sent terminate at once | Cancels and drains a statement that runs on another thread first |
| CHANGED | `STRING`, `NUMBER`, `DATETIME`, `ROWID` | Single type OID integers | `DBAPITypeObject` that matches every OID of its group |
| CHANGED | `__all__` | List of objects (`import *` raised `TypeError`) | List of names, plus the new names |
| CHANGED | Table results | NUMERIC, DATE, TIME and TIMESTAMP as strings | `Decimal`, `date`, `time`, `datetime` (`text_values=True` restores strings) |
| CHANGED | VARBINARY, ST_GEOMETRY | Decoded as text | `bytes` |
| CHANGED | External tables | `REMOTESOURCE 'python'` | Announces client type ODBC and adapts `REMOTESOURCE` |
| NEW | `connect()` options | | `kerberos`, `local_data_dir`, `session`, `require_forward_secrecy`, `tcp_keepalive_idle`, `tcp_keepalive_interval`, `tcp_keepalive_count`, `text_values`, `unload_overwrite`, `unload_timestamp`, `executemany_bulk_rows` |
| NEW | `smartwire.session_state()`, `SessionCheck`, `SESSION_RUNNING`, `SESSION_GONE`, `SESSION_UNKNOWN` | | Check a lost session |
| NEW | `Connection.cancel()`, `Cursor.cancel()` | | Cancel request on a new socket |
| NEW | `Connection.session_id`, `Connection.query_timeout`, `Connection.executemany_bulk_rows` | | Session id, time limit, bulk threshold |
| NEW | `Cursor.nextset()` | | Multi-statement results |
| NEW | `Cursor.fetch_size`, `Cursor.query_timeout` | | Streaming read size and time limit |
| NEW | `QueryTimeoutError`, `TransactionAbortedError`, `TransactionRolledBackError`, `CommitOutcomeUnknownError`, `ClientFileError`, `ClientReadError`, `CharacterDecodeError`, `DateValueError` | | Typed errors |
| NEW | `ServerProgrammingError`, `ServerIntegrityError`, `ServerDataError`, `ServerOperationalError` | | Server errors with `sqlstate`, `sqlstate_source`, `rule` |
| NEW | `ssl` keys `ssl_verify`, `ciphers` | | Certificate check level and cipher list |
| REMOVED | `nzpy.core.interval2tm`, `nzpy.core.EncodeTimeSpan` | Module functions (not in `__all__`) | Gone; the driver formats intervals with `IntervalToText` |

## Licence and attribution

This is a derivative work of IBM/nzpy, used and redistributed under the
**Apache License 2.0**. The upstream `LICENSE` is retained in the
distribution and travels with the wheel at
`smartwire-0.2.15.dist-info/licenses/LICENSE`. Upstream copyright and
attribution notices are unmodified. Six files differ from IBM master
(`__init__.py`, `_version.py`, `core.py`, `handshake.py`, `numeric.py`,
`setup.py`). Four files are new: `kerberos.py`, `session.py`,
`error-rules.json` and `session-settings.json`.
Every changed hunk is commented, and `README-SMART.md` documents each
change in full.

Up to `1.17.6+smart.69`, the `+smart.N` local version segment marked this
as a modified build. PyPI refuses a local version, so from 0.2.12 the version
is the SmartWire release number, and the package description names the IBM
base (nzpy 1.17.6, commit 76434bb).

We would rather these fixes were upstream than carried here. See the
Netezza community post for the contribution offer.

---

Built and maintained by [Smart Associates](https://smart-associates.biz) -
IBM Netezza engineering since 2003. Part of our native-drivers programme.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
