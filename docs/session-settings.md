# Session settings (#102)

This document is the contract for the session settings feature in the JDBC, .NET and Python drivers. Other drivers follow it later, one issue each.

## 1. What the feature does

A user sets NPS session settings (time zone, client name, priority, optimizer switches, query timeout and more) once, at machine level, user level, environment level or connection level. The driver applies them to every new connection, after login and before the connection goes back to the caller.

## 2. The catalog

`smartwire-drivers/session-settings.json` is the only list of settings. Each driver ships an exact copy:

| Driver | Copy |
|---|---|
| JDBC | `smartwire-drivers/smartwire-jdbc/src/main/resources/biz/smartassociates/smartwire/jdbc/session-settings.json` |
| .NET | `smartwire-drivers/smartwire-dotnet/src/SmartAssociates.SmartWire/session-settings.json` (EmbeddedResource) |
| Python | `smartwire-drivers/smartwire-python/driver-src/smartwire/session-settings.json` (package data) |
| Python async | `smartwire-drivers/smartwire-python-async/smartwire_async/session-settings.json` (package data) |
| Node.js | `smartwire-drivers/smartwire-node/session-settings.json` |
| Rust | `smartwire-drivers/smartwire-rust/src/session-settings.json` |

A test in each driver fails when its copy differs from the source file.

Row fields: `rule_order`, `name`, `aliases`, `apply` (`set` or `client`), `sql_template`, `show`, `type`, `allowed`, `min`, `max`, `max_length`, `nps_versions`, `is_active`, `status`, `source`, `first_seen`, `last_confirmed`, `reason_excluded`, `notes`.

Site rows: when the environment variable `SMARTWIRE_SESSION_CATALOG` names a file, the driver loads it after the shipped catalog. A site row replaces the shipped row with the same `name`, or adds a new row. A site can switch a row on or off, or add a new `SET` setting, with no driver release. The file has the same format as the shipped catalog. A missing or malformed file named by that variable is an error at connect time, never ignored.

## 3. Names

The driver normalises a name with one function, on both sides of every lookup: trim, convert to lower case, and replace `-`, `.` and spaces with `_`. A row matches by `name` or by one of its `aliases`.

- A name that matches no row: error `unknown session setting '<name>' (from <source>)`.
- A row with `is_active=false`: error `session setting '<name>' is not enabled: <reason_excluded> (from <source>)`.

## 4. Sources and precedence

The precedence is from lowest to highest. A higher source replaces the value of a lower source, setting by setting.

1. The machine file. On Linux and macOS: `/etc/smartwire/session.conf`. On Windows: `%ProgramData%\SmartWire\session.conf`.
2. The user file. On Linux and macOS: `~/.smartwire/session.conf`. On Windows: `%APPDATA%\SmartWire\session.conf`.
3. Environment variables: `SMARTWIRE_SESSION_<NAME>`, for example `SMARTWIRE_SESSION_TIME_ZONE=Europe/Warsaw`. The driver normalises the part after the prefix with the name function.
4. The connection:
   - JDBC: URL or `Properties` keys `session.<name>`
   - .NET: connection string keys `Session.<name>`
   - Python: `connect(session={"<name>": value})`

The environment variables `SMARTWIRE_SESSION_MACHINE_FILE` and `SMARTWIRE_SESSION_USER_FILE` replace the two file paths. Tests use them. An empty value switches that file off.

### 4.1 File format

The file format is INI. `#` and `;` start a comment line. Keys are setting names, and values are plain text with no quotes.

```ini
[default]
time_zone = Europe/Warsaw
client_application_name = Finance ETL

[nzhost.example.com:5480/SALES]
priority = LOW
query_timeout = 600
```

`[default]` applies to every connection. A section `[host:port/database]` applies when host, port and database are equal to the connection target, case-insensitive, and it wins over `[default]` in the same file.

A missing file is not an error. A file that exists but cannot be read or parsed is an error at connect time, with the path and the line number.

The driver checks each file before it uses it. A refused file is an error that gives the path and the reason, and the driver never skips it:

- **POSIX:** a machine file must be owned by root. A user file must be owned by the current user. Neither may be group-writable or world-writable.
- **Windows:** a machine file and its folder must be owned by SYSTEM, Administrators or TrustedInstaller. No other account may have a write-type right on either: write, append, delete, delete child, WRITE_DAC, WRITE_OWNER, GENERIC_WRITE or GENERIC_ALL. This matters because `C:\ProgramData` lets any user create files (measured: `BUILTIN\Users:(CI)(WD,AD)`). A user file must be owned by the current user.
- **All systems:** the driver refuses the file, and its folder, if either is a symbolic link, a junction or another reparse point. It checks and reads the same open file, so nobody can swap the file between the check and the read.

## 5. Values

| type | Accepted input | SQL literal |
|---|---|---|
| `bool` | `true`/`false`/`on`/`off`/`1`/`0`/`yes`/`no` (case-insensitive) | `TRUE` / `FALSE` |
| `int` | a decimal integer within `min`..`max` | the integer |
| `number` | a finite decimal number within `min`..`max` | the number, invariant culture |
| `enum` | one of `allowed` (case-insensitive) | the allowed spelling, upper case, bare |
| `string` | printable ASCII (0x20..0x7E), length ≤ `max_length` | single-quoted, `'` doubled |
| `timezone` | an IANA zone name that the client's time zone database knows | single-quoted |

The driver never puts raw input into SQL. It builds the literal from the checked value only, then replaces `{value}` in `sql_template`.

The `timezone` check is needed because NPS accepts any string and falls back to UTC in silence for an unknown name or for an offset such as `+05:30` (measured on 7.2 and 11.2). The driver refuses an offset and an unknown name. It accepts `UTC`.

## 6. Applying the settings

After authentication and the first `ReadyForQuery`, the driver runs the active `set` rows in `rule_order`, one statement each.

- If a statement fails, the driver closes the connection and raises an error with the setting name, the server error text and the source. A failed statement is never skipped.
- The driver does no extra round trip when no setting is given.
- At DEBUG level, the driver logs each applied setting with its source and value.

## 7. query_timeout (apply = client)

NPS has no server timeout option. The driver cancels the statement itself.

1. The driver keeps the backend process id and the secret key from the `K` (BackendKeyData) message of the handshake: int32 pid, then int32 key.
2. When a statement runs longer than the timeout, the driver opens a new TCP connection to the same host and port. It sends 16 bytes in big-endian order: int32 16, int32 80877102, int32 pid, int32 key. Then it closes that socket. The server sends no reply.
3. The running statement then fails with the server error `Query was cancelled.`. The driver raises its timeout error, which says that the query timeout expired. The connection stays usable (measured).
4. A timeout of 0 means no limit, and that is the default.

Each driver maps this to its own API:
- JDBC: `Statement.setQueryTimeout`, `getQueryTimeout` and `cancel()`.
- .NET: `DbCommand.CommandTimeout` and `Cancel()`.
- Python: the connection setting, plus `Connection.cancel()`.

The session setting `query_timeout` gives the default. A per-statement value replaces it.

A cancel must never reach another session. Send it only with the pid and key of this connection, and only while a statement of this connection runs.

On a TLS session the cancel still goes in plaintext. NPS sets up TLS only inside its own handshake, and a cancel socket does not run that handshake (measured on 7.2 and 11.2: a TLS-first cancel socket hangs, and a plaintext cancel works with the connection still usable). An observer on the network then learns the cancel key of this session and can cancel its statements. The observer cannot read data. The driver logs a WARNING once per connection, on the first cancel of a TLS session.

## 8. Tests that each driver must have

- Precedence: machine < user < environment < connection, and a target section wins over `[default]`.
- Every type: good values, bad values and limits.
- An unknown name and an inactive row: each gives the error with its reason.
- Quoting: a value such as `x'; DROP TABLE t; --` gives one literal, and the SQL statement never contains `DROP` unquoted.
- A site catalog row that switches a row off, and one that adds a new row: the behaviour changes with no code change.
- A failed `SET` fails the connection and closes the socket.
- A catalog copy equal to the source.
- Live, on NPS 7.2 and 11.2: set each active row, `SHOW` it back, and check a timeout cancel. The live tests run only when the lab environment variables are set. They are never skipped silently in a release run.

## 9. Rules added after the review (2026-11-10)

These rules decide questions that the first version left open. All three drivers must follow them in the same way.

### 9.1 The site catalog
1. The file that `SMARTWIRE_SESSION_CATALOG` names gets the same trust checks as the machine file. On POSIX it must be owned by root and must not be group-writable or world-writable. On Windows it must be owned by SYSTEM, Administrators or TrustedInstaller, with no write right for any other account, on the file and its folder. On all systems a link or reparse point is refused. A refused site catalog is an error at connect time.
2. A site row may only use `apply = set`. An `apply = client` row is accepted only when its `name` is a client setting that the driver implements; today that is only `query_timeout`. Any other client row is an error: `session setting '<name>': apply=client is not implemented by this driver`.
3. A `sql_template` must contain `{value}` exactly once. It must start with `SET ` or `ALTER SESSION SET `, case-insensitive. It must not contain `;`, a quote, `--` or `/*`. A row that breaks this rule is an error when the catalog loads.
4. Each `allowed` value of an `enum` row must match `^[A-Za-z0-9_]+$`. This applies to shipped and site rows. A row that breaks it is an error when the catalog loads.
5. Two rows whose names or aliases collide after normalisation, in the merged catalog, are an error when the catalog loads. A site row replaces a shipped row only by the same `name`.

### 9.2 Names given twice
A setting given twice in one source is an error, whether by name or by alias: `session setting '<name>' is given twice in <source> (as '<a>' and '<b>')`. In a file, each section is its own source. The target section replaces `[default]` setting by setting, after normalisation, so `timezone` in `[default]` and `time_zone` in the target section is not an error, and the target section wins.

### 9.3 Values
- **number:** the input must match `^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$`, and it must parse to a finite IEEE double. The driver refuses an infinite or NaN result and any parse failure with the normal value error, never with a runtime exception. The literal is the integer digits when the value is integral and its magnitude is below 1e15. Otherwise it is the shortest round-trip form with a lower-case `e`.
- **int:** the input must match `^[+-]?[0-9]+$`, and it must fit in a 64-bit integer before the range check. An overflow is the normal value error.
- **timezone:** the match against the client's zone list is case-insensitive, and the driver sends the canonical spelling. The driver refuses any name that matches `(?i)(^[+\-0-9])|((^|/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+]`, because NPS falls back to UTC in silence for offsets. `UTC` and `Etc/UTC` are accepted.

### 9.4 Defaults when a folder variable is missing
If `HOME` (POSIX) or `APPDATA` (Windows) is missing or empty, there is no user file. If `ProgramData` is missing or empty on Windows, there is no machine file. The driver logs this at DEBUG level. The driver never uses a relative path.

### 9.5 File trust, completed
- A user file may also be owned by SYSTEM, Administrators or TrustedInstaller. A file that an administrator saves from an elevated editor is owned by Administrators (measured on Windows).
- On Windows, the user file must give no write right to any account other than the current user, SYSTEM, Administrators and TrustedInstaller.
- On POSIX, the driver compares the owner by numeric uid, never by user name. A user file may be owned by the current uid or by root (uid 0).
- In one file, two different section headers that both match the connection target are an error, with the path and both line numbers.
- The reparse-point check runs on the path before the open, and again on the open handle where the API allows it.
- Folders above the parent folder are not checked, except by the JDBC driver on POSIX (next item). Java cannot read Windows SIDs or GENERIC_* bits that were not expanded. Its Windows check compares the English account names and fails closed on a localised system.
- **JDBC on POSIX (#110):** Java cannot read the owner or the identity of an open channel, so the check and the read both use a path. To make that safe, the JDBC driver refuses a path with a `.` or `..` component, and checks each folder of the configured path without following links. Then it resolves the folder once to its canonical path and does every later step on that path, whose folders it checks too. Each folder, up to `/`, must be owned by root or by the uid that the file needs, and must not be group-writable or world-writable unless it has the sticky bit. A symbolic link on the configured path must be owned by root or by that uid. Then no other user can exchange the file, or redirect the path, between the check and the read.
- **JDBC on Windows (#111):** Java gives an empty ACL list for a NULL DACL and for an empty DACL. The driver refuses both (fail closed). It also refuses an ALLOW entry, for an account other than the trusted ones, that holds no specific right: such an entry holds only GENERIC_* bits, which can include GENERIC_WRITE or GENERIC_ALL.

### 9.6 query_timeout and cancel
1. If the server sent no `K` (BackendKeyData) and the effective timeout is above 0, the statement fails before it is sent: `query_timeout is set but the server sent no cancel key, so the driver cannot enforce it`. `cancel()` fails the same way. A timeout is never left unenforced in silence.
2. Every run of a statement gets a new run id. The timer of a run can cancel only that run. When a timer fires after its run has ended, it does nothing, even if the same statement or command already runs again.
3. The driver takes the run id, pid and key under the cancel lock. It then opens the cancel socket and sends **outside** the lock, so a slow or unreachable host never blocks the end of the statement or the next execute. The cancel socket has a connect timeout of 5 s.
4. `cancel()` cancels the current run of the statement, command or cursor that it is called on. If nothing of that object runs, it does nothing and returns.
5. A cancel that is sent while statement N ends can still reach statement N+1. This is a limit of the NPS (and Postgres) cancel protocol, and the client cannot close it. The run-id check makes the window as small as possible.

### 9.7 Notices
A driver keeps at most the last 100 NOTICE messages of one statement. It drops older ones.

### 9.8 Cost per connection
The driver loads and checks the shipped catalog and the time zone list once per process. It reloads the site catalog only when its path, size or modification time changes.

### 9.9 Rules added after the second review
1. **Trust on every connect.** The driver runs the trust checks of the site catalog, the machine file and the user file on every connect. A cache may save only the parsing, never the trust check.
2. **Long numbers.** An `int` or `number` input longer than 64 characters is the normal value error before any parse. A parse error is always the normal value error, never a runtime exception.
3. **A cancel that fails.** If the timer cannot send the cancel, the driver logs a WARNING with the cause, and the statement runs on. The driver clears its "timeout fired" flag, so a later error of that statement is never reported as a timeout. A cancel connect error from `cancel()` is the driver's normal error class, and the driver closes the socket. Exception: a cancel that 9.10.1 holds is sent later by the driver, not by the `cancel()` call. `cancel()` then returns, and a later send failure is the WARNING of this rule.
4. **cancel() with nothing to cancel.** When nothing of the object runs, `cancel()` returns and does nothing, whether or not the server sent a `K`. The no-key error of 9.6.1 applies only while a statement runs.
5. **Number literal.** An integral value with a magnitude below 1e15 is its integer digits. Every other value is written in scientific form from its shortest round-trip digits: the first digit, then `.` and the other digits if there are any, then `e`, then the exponent with a `-` sign if negative, no `+` and no leading zeros. Examples: `1e15`, `1.5e20`, `1e-7`, `2.5e-10`.
6. **Site row names.** A site row replaces a shipped row when their names are equal after normalisation (section 3).
7. **Cancel after close.** A cancel that a timer or `cancel()` sends just after `close()` can reach a backend pid that the server has given to a new session. This is the same protocol limit as 9.6.5, and the client cannot close it.

### 9.10 Cancel and drain (#188, owner decision 2026-12-07)
NPS 7.2 aborts the backend and restarts the whole system for about 5 minutes when a client closes its socket while a query runs. On a cancel or a timeout, a driver therefore does these steps in this order:
1. Send the CancelRequest (int32 16, int32 80877102, pid, key), at the moment that 9.10.1 gives, in plaintext on a new socket. Read that socket to EOF: the server closes it after it has applied the cancel. One deadline of 5 s covers the connect, the write and the read.
2. Read the running query to its 'Z'. One deadline of about 10 s from the start of the cancel covers the cancel and this drain. A server that keeps sending data does not extend it.
3. If the 'Z' has not arrived at half the drain deadline, send the CancelRequest once more: a cancel can be lost. Only a request that was really sent (EOF read) starts the deadline; after a failed send the statement runs on.
4. Close the session only when the deadline has passed and the query still waits for its 'Z'. A deadline that fires after the 'Z' does nothing. Clear the transaction flags (rule F).

The cancel socket dials the connected peer address of the session, never a new DNS lookup of the host name. `close()` and `abort()` while a statement runs on another thread do steps 1 to 4 before they close the session.

The server answers the cancelled query with `Query was cancelled.` or, inside an NZPLSQL statement, `Current transaction block is aborted. Must issue ROLLBACK to continue.`. Both are a cancel.

The end of every call waits (at most 5 s) until every cancel send of the session has finished its EOF read, so a late cancel cannot reach the next statement. This closes the window of 9.6.5 for one session. A cancel that hits BEGIN, COMMIT or ROLLBACK leaves the transaction state unknown, so the driver sends ROLLBACK after the drain and reports that no transaction is open. After a COMMIT, the error says that the outcome of the COMMIT is not known. A decode or protocol error still closes at once, because the stream position is unknown.

### 9.10.1 No cancel after the complete answer (#1025)
A CancelRequest that reaches NPS after the 'Z' of the statement, while the session is idle in a transaction, aborts that transaction. Measured on NPS 11.2 (#1025): the server then sends an extra 'E' (`Query was cancelled.`) and 'Z' after the answer's 'Z'. Outside a transaction the server sends nothing. So a timeout or `cancel()` must not send a cancel for an answer that is already complete in the client's buffers.

When a timeout fires or `cancel()` is called, the driver does this:
1. It sends the cancel at once when one of these is true: the reader waits on the server (blocked in a socket read with no buffered byte); an external-table load sends its file; a cancel for this statement already went out; the transport cannot take a read deadline.
2. Otherwise it holds the cancel while the reader takes bytes that are already received. It sends the held cancel at the first of these events:
   - a probe read finds no byte within 5 ms;
   - the reader has read 8 MiB after the timeout moment with no 'Z';
   - the reader has spent 1 s reading after the timeout moment with no 'Z';
   - 30 s of wall-clock time have passed since the timeout moment. A timer fires this bound, so it also applies when the caller has stopped reading.
3. When the reader reads the 'Z', the held cancel is void, and the driver sends nothing.
4. A probe never loses or reorders a byte, and it restores the read deadline that was in force.
5. Only one cancel send runs for one statement.

A held cancel can still cross a complete answer, for example at the 30 s bound. Then:
1. If the session is in a transaction, the driver waits at most 0.5 s for the late 'E' and its 'Z' and reads them. It marks the transaction failed and raises the timeout error, or SQLSTATE 57014 for `cancel()`. The connection stays open.
2. A late 'E' that the next statement or `commit()` finds first is read and handled in the same way, before that statement. The driver never reads it as the answer of the next statement and never closes the connection for it.
3. A COMMIT that the server answers after a late cancel aborted the transaction is reported as rolled back (40000), never as committed.

A drain that must end before its 'Z' sends any held cancel before it closes the socket (9.10 step 4).

### 9.11 Decoding JSON, JSONB and JSONPATH (#1063, owner decision 2026-12-11)
NPS 11.2 has no fixed wire encoding for these types. Measured on NPS 11.2.1.10 in a LATIN9 database (#1063): when every character of a value exists in LATIN9, the server stores and sends the value in LATIN9 (`é` is `e9`, `€` is `a4`). When one character does not exist in LATIN9, the server keeps the UTF-8 bytes of the whole value (`é ż` is `c3a9 20 c5bc`). The rule is the same for the table path and the text-row path, and for a literal, a bound parameter and a cast. The wire has no encoding marker.

A driver decodes a JSON, JSONB or JSONPATH value like this:
1. Decode the bytes as UTF-8.
2. If the bytes are not valid UTF-8, decode them as LATIN9.
3. Never raise 22021 for these types.

A connection option `json_encoding` (`auto` by default, or `utf8` or `latin9`) forces one decode. With `utf8`, invalid bytes raise 22021 under the decode-error rule.

Limit of the server: a LATIN9 value whose bytes are also valid UTF-8 (for example `Ã©`, bytes `c3a9`) reads as the UTF-8 character (`é`). The bytes cannot show this case. Each driver documents it.

NCHAR and NVARCHAR stay strict UTF-8. CHAR, VARCHAR and the unknown type 18 decode through `char_varchar_encoding`. NPS 7.2 has no JSON types.
