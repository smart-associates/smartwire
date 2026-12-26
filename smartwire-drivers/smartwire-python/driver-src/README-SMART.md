# smartwire — Smart Associates build of IBM/nzpy (`0.2.16`)

Fork of [IBM/nzpy](https://github.com/IBM/nzpy), based on IBM master commit 76434bb (10 Jul 2026 — v1.17.6 plus IBM housekeeping; zero commits behind at fork time),
with one functional patch: **external tables work on NPS 7.x**.

> As of `smart.9` the driver announces client type ODBC (2) and sends `odbc` for the `REMOTESOURCE` values `python`, `odbc` and `jdbc` in an external table statement, with no version probe (unless `REMOTESOURCE_AUTOADAPT = False`: then write `odbc` yourself). The table and "The patch" below describe the driver with `NZPY_CLIENT_TYPE=python`, which was the only mode before `smart.9`. See the `smart.9` section at the end of this file.

## The problem this fixes

"nzpy doesn't support external tables on NPS 7" — verified July 2026 and
root-caused. It is not nzpy's transfer code (that is fine); it is the
`REMOTESOURCE` literal:

| Server | `REMOTESOURCE 'python'` | `REMOTESOURCE 'odbc'/'jdbc'` from nzpy |
|---|---|---|
| NPS 7.2.1.11 (the NPS 7.2 lab appliance, Striper) | ✗ rejected — literal unknown ("invalid value") | ✓ works — cross-check doesn't know client type 13 (python), so no restriction matches |
| NPS 11.2.1.10 (the NPS 11.2 lab appliance) | ✓ works | ✗ rejected — "not defined to load/unload using a python client" |

No single literal works on both generations. The accepted-literal list is
compiled into the appliance backend (`et::ETOptions::setRemoteSource` in
`/nz/kit/sbin/postgres`) — it is **not** configurable via any system table
or view (`_T_EXTTABALLOW` is a directory allow-list, `_T_CLIENT_COMPATIBILITY`
is CLI tool versioning; both were checked and are unrelated).

## The patch

`nzpy/core.py`: `Cursor.execute` rewrites `REMOTESOURCE 'python'|'odbc'|'jdbc'`
to the literal the connected server accepts from a python client:

- NPS major version **>= 11** → `'python'`
- NPS major version **< 11** → `'odbc'`

The server's major version is probed once per connection
(`SELECT system_software_version FROM _v_system_info`) and cached — the
probe only runs when an external-table statement containing REMOTESOURCE is
actually executed; ordinary traffic pays nothing. If the probe fails, the
SQL is left untouched (stock behaviour, real error surfaces).

Write `REMOTESOURCE 'python'` in application code and it works everywhere.

Opt out globally with:

```python
import smartwire.core
smartwire.core.REMOTESOURCE_AUTOADAPT = False
```

## Install

```bash
pip install smartwire                                    # from PyPI, from 0.2.12
pip install /path/to/smartwire-0.2.16-py3-none-any.whl  # the wheel file
```

## Verified E2E (July 2026)

Round-trip unload (`CREATE EXTERNAL TABLE '<local file>' USING (REMOTESOURCE
'python' ...) AS SELECT`) + load (`INSERT ... SELECT * FROM EXTERNAL`)
against:

- the NPS 7.2 lab appliance — NPS 7.2.1.11-P2 ✓
- Striper — NPS 7.2.1.11-P4 ✓ (unload)
- the NPS 11.2 lab appliance — NPS 11.2.1.10 ✓ (both `'python'` untouched and legacy `'odbc'`
  SQL auto-corrected)

## 0.2.16 (December 2026) - abandoned connections (#1181)

- The garbage collector no longer causes a deadlock when it finds an
  abandoned connection.
- The collector frees an abandoned connection and ends its session on the
  server. Close each connection with `close()` in your code.
- A connect that fails after the login closes its session.

## 0.2.15 (December 2026) - the unified SmartWire release

- The version is 0.2.15, the version of every SmartWire driver in this release.
  The code is the same as in the 0.2.14 wheel of this repository. Version
  0.2.14 was never on PyPI, so 0.2.15 is the first PyPI release with the
  changes of the 0.2.14 section below.

## 0.2.14 (December 2026) — bulk load (`load_rows`, `load_csv`), the catalog extension and DDL export, and the API items of the catalog-and-load contract

- Contract section 7 (`smartwire-drivers/smartwire-drivers-program/CATALOG-AND-LOAD.md`): new module `smartwire.load` with `load_rows(conn, table, rows, ...)` and `load_csv(conn, table, path, ...)`, also as `smartwire.load_rows` and `smartwire.load_csv` (see README.md, "Bulk load"). Names follow the SQL identifier rules: a plain table, schema or column name folds to the identifier case of the server (upper case on default NPS), so `load_rows(conn, "orders", ...)` loads `ORDERS`; a name in double quotes keeps its case, and `""` inside it is one double quote. Each call loads through ONE external-table INSERT from a private temporary file (mode 0600 in a 0700 directory, inside `local_data_dir` when it is set). During the load statement the driver serves only that file and refuses every other file that the server names. `inserted` comes from the INSERT command tag. `max_errors=0` (the default) fails the whole load on one bad row; more bad rows than `max_errors` raise `BadRowsError` with the bad rows that the server logged. The load runs in the caller's transaction and never commits it; under autocommit the helper owns one transaction. A table that the helper created does not stay after a failed load. Every rule is data in the package file `bulk-load.json`, a byte-equal copy of `smartwire-drivers/bulk-load.json`: the SQL text, the USING options, the type rules, the CSV text rules and the escape rule. JSON, JSONB and JSONPATH values go as UTF-8 (proven live on NPS 11.2). During a load the server may also write log files only into the private work directory, and an unload request is refused; the `executemany` bulk path (#842) uses the same file guard. The escape rule, proven live on NPS 7.2 and NPS 11.2: delimiter `|`, escape `\`, NULL is the bare `\N`, and `\`, `|`, CR and LF get a `\` before them, so NULL, the empty string, the text `\N`, a backslash, the delimiter, CR and LF round-trip. A value that the column cannot hold (a character outside LATIN9 for VARCHAR, NUL, infinity for REAL) raises before the load and names its row and column.
- The load reads a name with the catalog function `fold_name` and with no parser of its own. It refuses, with `ProgrammingError` and before any statement, an empty quoted name, a plain name with a double quote inside, a quoted name that is not complete, and two names that are one column (the CSV header `a,a` into an existing table reached the server before). The login keeps the `identifier_case` that it already reads, so a load sends no second query. With autocommit off, the message of a load that the server did not read says that the INSERT ran in your open transaction and names `rollback()`.
- A `--` comment ends at CR or LF, as on the server (proven live on NPS 7.2 and NPS 11.2). Before, the placeholder scanner, the check of a catalog DDL fragment and the first-keyword scan waited for LF only, so text after a bare CR was code to the server and comment to the driver: a `;` after `--x` CR passed the fragment check.
- Catalog extension (CATALOG-AND-LOAD.md, shared PR #1111): `smartwire.catalog` adds the lists `table_sizes()`, `sessions()`, `running_queries()`, `query_history()`, `users()`, `groups()`, `group_members()`, `functions()`, `aggregates()`, `objects()` and `external_table()`, the DDL of an external table with `ddl(conn, "external_table", name, schema)` and `ddl_statements(...)`, and `export_ddl(conn, schema, database=None, objects=None)`, which gives the DDL of one schema in the order to run it. Every query is a row of `catalog-queries.json` (see README.md, "Catalog API and DDL reconstruction").
- Contract section 6: `Connection.transaction()` (a `with` block: COMMIT at the end, ROLLBACK on an exception; it refuses nesting, an open transaction, and `commit()`, `rollback()`, an `autocommit` change or COMMIT or ROLLBACK text inside the block), `Cursor.callproc(procname, parameters)` (`CALL name(?, ...)` with bound values and a checked name), `Cursor.rownumber`, `Cursor.statusmessage` (the last command tag), `connect(..., on_connect=callable)` (runs after the login; a failure closes the connection; a transaction left open is refused) and `Pool.stats()` (one dict read under the pool lock, with the new counters `waits` and `timeouts`). On a pooled connection, `transaction()` gives the lease. The SQL scanner nests block comments as NPS does (live on NPS 7.2 and 11.2): `SELECT 1 /* a /* b */ c */` is one statement with no word `c`, and a nested comment no longer counts as text that cannot be split.
- Behaviour change: every named function of `smartwire.catalog` (a list, `columns`, `keys`, `external_table`, `ddl`, `ddl_statements`, `export_ddl`) now reads a name as an SQL statement reads it. A plain name or LIKE pattern folds to the `identifier_case` of the server (`UPPERCASE` on NPS 7.2 and NPS 11.2), so `columns(conn, "orders", "admin")` finds ORDERS in ADMIN. A name in double quotes keeps its case (`'"MixedCase"'`; a doubled `""` is one quote). Before, 0.2.13 took every name as NPS stores it, so `"admin"` found nothing. Code that passed a mixed-case stored name without quotes must now put it in double quotes. The generic `catalog.query()` does not fold.
- The fold works on each character on its own and keeps a character that has no single-character form. NPS stores `icx_straße` as `ICX_STRAßE`, and Python's `str.upper()` on the whole text would give `ICX_STRASSE`.
- A new query `identifier_case` reads the setting of the server once for each connection. An unknown value is an error, never a guess. The rule is the section `identifier_folds` of `catalog-queries.json`.
- `export_ddl(conn, "admin")` exports ADMIN. A quoted name that does not exist (`'"admin"'` on an UPPERCASE system) still raises `ObjectNotFoundError`.
- `ddl(conn, "view", name)` refuses a materialized, system or management view with a `CatalogError`. `_v_view` lists these kinds, and the old rule rendered a wrong `CREATE VIEW` with no error.
- A NULL in a literal or identifier placeholder of a DDL rule raises a `CatalogError` that names the field. Before, a NULL became the text `None` or an empty literal.
- New catalog functions: `table_sizes()`, `sessions()`, `running_queries()`, `query_history()`, `users()`, `groups()`, `group_members()`, `functions()`, `aggregates()`, `objects()`, `plain_views()`, `external_table()`, the DDL kind `external_table` and `export_ddl()`. See README.md, "Catalog API and DDL reconstruction".

## 0.2.13 (December 2026) — catalog API and DDL reconstruction (#944), JSON decode rule (#1063), no cancel request after the complete answer (#1025), a connection pool (#977)

- #944: new module `smartwire.catalog`: `databases()`, `schemas()`, `tables()`, `views()`, `columns()`, `keys()`, `procedures()`, `synonyms()`, `sequences()`, `ddl()` and `ddl_statements()` on an open connection (see README.md, "Catalog API and DDL reconstruction"). Every query and every DDL rule comes from the package file `catalog-queries.json`, a copy of the file that all SmartWire drivers share. Values are bound parameters; identifiers are checked and quoted. A failed read raises, and an object that is not there raises `ObjectNotFoundError`; no call returns an empty list for a failure. Proven on NPS 7.2 and NPS 11.2: the DDL of tables, views, a procedure, a sequence and a synonym ran again and gave the same catalog rows.
- #1063: a JSON, JSONB or JSONPATH value is decoded as UTF-8 and, when its bytes are not valid UTF-8, as LATIN9. NPS 11.2 sends these types in either encoding with no marker. Before, the table path decoded them with `char_varchar_encoding` (LATIN9), so a value with a character outside LATIN9 came back as wrong text with no error, and the text-row path raised `CharacterDecodeError` (22021) for a value in LATIN9 bytes. The new option `connect(json_encoding=...)` (`'auto'`, `'utf8'`, `'latin9'`) forces one decode. Known limit of the server: LATIN9 bytes that are also valid UTF-8 read as the UTF-8 text.
- #944: `char_varchar_encoding` accepts `latin-9` and any letter case, as the other SmartWire drivers do. Before, `latin-9` was refused.
- #1025: a `query_timeout`, `cancel()` or Ctrl-C that came when the complete answer (ReadyForQuery included) was already on the socket sent a cancel request. The cancel then reached the session while it was idle in the transaction. NPS aborted the transaction and sent an error frame after ReadyForQuery: the caller saw success, and the next statement or `rollback()` closed the connection (`ConnectionClosedError`). Measured on NPS 11.2. Now every socket read of the connection reports to the cancel logic. A cancel goes out at once only while the driver waits for the server. Otherwise it waits until the driver has read the bytes that are already here: it goes out when a read finds no byte within 5 ms, after 8 MiB read without ReadyForQuery, or after 1 s spent in socket reads without ReadyForQuery (the bounds of the Go driver). A timer sends it at the latest 30 s after the timeout or the `cancel()` call, also when the application stops fetching or fetches slowly. ReadyForQuery cancels a waiting cancel. A cancel that still crosses the end of the statement: the driver reads the late error, marks the open transaction failed, and raises `QueryTimeoutError` (or `OperationalError` with SQLSTATE 57014 for `cancel()`); `commit()` reads a late error first and raises `TransactionRolledBackError`. The connection stays usable. A Ctrl-C after the server sent the complete answer no longer fails the transaction. `cancel()` on a statement whose answer may be complete returns `True` and sends the request from a helper thread, only when the driver must wait for the server.
- #977: a thread-safe connection pool, `smartwire.create_pool()` (see README.md, "Connection pool"). A lease is one checkout: after the return, it and its cursors refuse every call. The return rolls back an open or failed transaction and resets `autocommit` and `query_timeout`. A session that ran SQL that can change it (fail-closed allowlist of first keywords, as the .NET pool) is closed, never reused; `Connection.mark_session_dirty()` marks a change that the driver cannot see. Streaming was already in place (#408); a new test proves that 40 MB of rows stream in less than 16 MB of heap.

## 0.2.12 (December 2026) — the distribution is `smartwire`, on PyPI (#941)

- The distribution name is now `smartwire`, the same as the import name: `pip install smartwire`. `smartwire-python` is an alias package that depends on `smartwire` of the same version. The import name does not change.
- The version is now the SmartWire release number, the same for `smartwire`, `smartwire-python`, `smartwire-sqlalchemy` and `smartwire-pyida`. PyPI refuses a local version such as `1.17.6+smart.69`. The IBM base (nzpy 1.17.6, commit 76434bb) is named in the package description. The code is the code of `1.17.6+smart.69`.
- The wheel file is `smartwire-0.2.12-py3-none-any.whl` (before: `smartwire_python-1.17.6+smart.69-py3-none-any.whl`). Uninstall an installed `smartwire-python` 1.17.6+smart.N before you install `smartwire`: both hold the `smartwire` module, and pip does not upgrade from 1.17.6 to 0.2.12. In the wrong order pip removes the `smartwire` module and reports success; `pip install --force-reinstall --no-deps smartwire` repairs it. The section "Upgrade from a repository wheel" of the README and of each PyPI page gives the steps, and `test/alias_upgrade_941_test.py` runs them in CI.
- `Requires-Python` is now `>=3.9`. Before, it said `>=3.5`, but the driver uses f-strings and scramp 1.4.5 needs Python 3.8.
- The PyPI page is `PYPI.md` in this folder.

## smart.69 (December 2026) — a row decode error keeps the transaction usable (#972)

- #972: a CHAR or VARCHAR value that `char_varchar_encoding` cannot decode raised `DataError`, and the driver then sent a cancel and drained the answer. The answer was often complete already, so the cancel came while the session was idle inside the transaction. NPS then aborted the transaction and sent an error frame after ReadyForQuery, and the next `rollback()` closed the connection (`ConnectionClosedError`; SQLAlchemy showed `InterfaceError`). Now the driver keeps the first row read error, reads the answer to its end with no cancel and no rows, and raises it. A decode error is `CharacterDecodeError` (a `DataError`, `sqlstate` 22021, `sqlstate_source` "client"), also for NCHAR, NVARCHAR and text-row bytes that are not valid UTF-8 (before, a raw `UnicodeDecodeError`). It does not fail the transaction: the next statement, `commit()` and `rollback()` work. When the server also sent an error, the server error is raised and the transaction is failed. The failed statement gives no result set; the sets before it stay readable. Unfetched rows that a `close()` or a new `execute()` discards raise nothing. A BC date that Python cannot hold follows the same path: it raises `DateValueError` (`sqlstate` 22008). Both classes derive from the new `ClientReadError`; any other row error keeps the cancel and drain. The statements of a SQL text after the failed one still run on the server; the error text says how many, and whether they are committed or in the open transaction.
- #1024 (owner decision): the driver announces `CLIENT_VERSION` 'Release 12.0.5.0' (before, 'Release 11.3.1.3').

## smart.68 (December 2026) — the module imports on Python 3.14 (#882)

- #882: the `_encode_sql()` docstring held a literal lone surrogate. Python 3.14 refuses such a string constant at import (`UnicodeEncodeError`). The docstring now escapes the backslash. A new test scans every driver-src string constant for lone surrogates.

## smart.67 (December 2026) — a failed unload removes the file that it created (#862); TLS options at securityLevel 0 and 1 (#868)

- #862: a failed unload (a server error, a client write error, a cancel or a timeout) left a 0-byte or partial file, and the #656 no-overwrite rule then refused every retry. Now the driver removes the file when this statement created it by an exclusive create and the name still points at that file (same device and inode, no link follow). The original error stays the error; a failed removal is logged at WARNING and added to the error text. `unload_overwrite=True`, a FIFO, and the log, bad and stats files keep their behaviour. A successful unload keeps the file.
- #868: `ssl` (True or a dict) or a certificate check (`ssl_verify`, `ca_certs`) at the default `securityLevel=0` now asks for TLS, as level 2 does. Before, a certificate check never connected (the server answered 'N' and the error blamed an on-path attacker), and `ssl=True` gave cleartext in silence. At `securityLevel=1` these options now fail before any network I/O: "... needs TLS, but securityLevel=1 allows only cleartext".
- #868 review: **Behaviour change.** When `ssl` is set (True or a dict, also `{}`), a server answer 'N' (no TLS) is now refused at every level, because it can come from an on-path attacker. Before, the session continued in cleartext with no log. Remove the `ssl` option to allow a cleartext session.

## smart.66 (December 2026) — a clear text for an unknown user name (#786)

- #786: NPS answers a user name that does not exist with authentication code 2, the same code as a Kerberos user. The driver said only "server requires Kerberos ... pass kerberos=True". Now the `InterfaceError` says that NPS sends this code also for an unknown user name, and tells the caller to check the user name or connect with `kerberos=True`. A wrong password of an existing user is unchanged ("Password authentication failed for user ...").

## smart.65 (December 2026) — executemany of a large INSERT batch is a bulk load (#842)

- #842: executemany() sent one statement per set and waited for each answer: 1000 rows took 12 s on NPS 11.2. Now, under autocommit, a plain `INSERT INTO t VALUES (?, ...)` batch of at least `executemany_bulk_rows` sets (default 20) loads through an external table from a temporary client file, in the #835 batch transaction: 1000 rows in 0.7 s, 10000 rows in 0.6 s (NPS 11.2); 100 rows in 0.6 s instead of 4.8 s (NPS 7.2). A bad row rolls back all sets, and the `DataError` names each failed set from the load log. A value the text form cannot carry exactly keeps the per-set path. `connect(executemany_bulk_rows=0)` turns the bulk path off.

## smart.63 (December 2026) — an unload does not replace a file that exists (#656)

- #656: **Behaviour change.** An unload truncated the client file that the server named, also a file that existed. Without `local_data_dir` the server can name any file of the client user. Now the driver creates the file with `O_CREAT|O_EXCL`: a file or a link that exists stays as it was, and `execute()` raises `ClientFileError` after the server answer. The error names the path and the option. `connect(unload_overwrite=True)` replaces the file, but never follows a link. `connect(unload_timestamp=True)` writes to `NAME.YYYYMMDD-HHMMSS` (local time), then `.2`, `.3`, ..., with a WARNING and a cursor notice; overwrite wins. A FIFO is always written. A load log, bad-row or statistics file opens exclusively and never follows a link. When the name exists, the driver writes the new file to a fresh name (`T.nzlog.2`, `T.nzlog.3`, ...), and the WARNING and the cursor notice name it. The old file is never appended to or replaced.

## smart.62 (December 2026) — the default port is 5480 (#750)

- #750: `connect()` had `port=5432`, the PostgreSQL port. A call or a SQLAlchemy URL without a port gave `InterfaceError: ('communication error', ConnectionRefusedError(111, ...))` on every NPS appliance. Now the default is 5480, the NPS port. Code that passes `port` is not affected. Upstream: nzpy 1.17 has `port=5432`.

## smart.61 (December 2026) — malformed server frames raise an error (#739)

- #739: the result reader accepted malformed server frames. A value length past the row body or below 4, a row with too few or too many values, an unknown message type and a second `'Z'` gave cut, shifted or missing rows, or the answer of another query, as a success, or a raw `struct.error`. Now each case raises `ConnectionClosedError` (a `smartwire.Error` subclass) and closes the connection, because the read position is unknown. An external-table parser abort `'x'` with no `'E'` now raises `OperationalError` after `'Z'`; the connection stays usable. Before, `execute()` returned with no error. Upstream: nzpy 1.17 has the same reader and the same defects.
## smart.60 (December 2026) — BC TIMESTAMP at midnight; one error class for client file errors (#676)

- #676: in typed mode, NPS sends a TIMESTAMP at midnight with no FROM clause as a date text with no time part (`0001-01-01 BC`). The driver returned that text as a str. Now a BC value raises `DataError`, as every other BC value does, and an AD value of that form is the `datetime` at midnight.
- #676: **Behaviour change.** Every OS error of a client-side file of a load or unload (open, read, write or close of the data file or of a load log file) raises the new `smartwire.ClientFileError`. It is an `OperationalError`, with `sqlstate` 58P01 for a missing file or directory and 58030 for other OS errors, `sqlstate_source` "client" and `os_error`. It is also a `ProgrammingError`, so code that caught the old load error still catches it. A `local_data_dir` refusal is not an OS error and stays `ProgrammingError`. Upstream: nzpy 1.17 raises the raw OSError in the middle of the exchange.

## smart.59 (December 2026) — executemany() reports the sets that ran before a failure (#671)

- #671: `executemany()` runs one statement per parameter set. When set k fails, sets 1 to k-1 already ran, and under autocommit they are committed. Before, `rowcount` was -1 and the error said nothing of them, and the #612 refusal text said "nothing was sent". Now `rowcount` is the row total of the sets that ran. The error text ends with `[executemany: parameter set k failed; sets 1 to k-1 ran (N rows); they are committed (autocommit)]` (or "not committed" in a transaction, with what to call). The error has the attributes `executemany_failed_set` (1-based) and `executemany_rowcount`. The #612 refusal now says "this statement was not sent". Upstream: nzpy 1.17 also loops over `execute()` and leaves rowcount -1 after a failure.

## smart.58 (December 2026) — every float parameter binds as DOUBLE PRECISION (#662)

- #662: **Behaviour change.** A `float`, `numpy.float64` or `numpy.float32` parameter now renders as `CAST('<repr>' AS DOUBLE PRECISION)`, as JDBC does after #268 and #358. Before, it rendered bare. NPS reads a bare number as a NUMERIC constant first, so a float with 17 digits and a large or small exponent (`1.2345678901234567e+38`, `sys.float_info.max`, `sys.float_info.min`) failed with `make_const: numeric value out of range`. Now each finite float is stored and reads back bit for bit. A `numpy.float32` goes as its exact double value, which a REAL column stores unchanged. The type of the parameter is now always DOUBLE PRECISION: `SELECT ? / 3` with `1.0` gives a double, not NUMERIC. Upstream: nzpy 1.17 renders the float with `str()` bare and has the same defect.

## smart.57 (December 2026) — an error of a later statement keeps the rows of set 1 (#661)

- #661: with streaming (#408), the error of statement k of a multi-statement text (`SELECT id FROM t; SELECT 1/0`) raised while the caller read set 1. `fetchall()` lost the rows it had read, and a second `fetchall()` returned a partial result as success. Now the complete sets before the failed statement are delivered completely. The error raises at `nextset()` after the last complete set, or at the first fetch after the last complete set has ended (`fetchall()` returns every row; the next fetch raises). With `fetch_size = 0` the error still raises at `execute()`. Upstream: nzpy 1.17 reads the whole answer at `execute()` and does not stream, so it does not have this defect.

## smart.56 (December 2026) — check whether a lost session still runs (#258)

- #258: new, optional. `Connection.session_id` is the server session id (the backend pid of the login, `_V_SESSION.PID`). `smartwire.session_state(session_id, **connect_options)` opens a NEW connection with the options that you pass (the driver keeps no password, so you pass them again), reads the one `_V_SESSION` row of that id (no scan of the view), closes the connection and returns `SessionCheck(state, status, command, reason)`. `state` is `running` (a row exists; `status` `active` means a statement still runs), `gone` (no row, and the new connection reads its own row) or `unknown` (connect or read failed, or the user cannot read its own row; the reason says why, a WARNING is logged, no exception). It stops nothing and cannot prove that a COMMIT landed: `CommitOutcomeUnknownError` stays "outcome unknown". Upstream: nzpy 1.17 has no such helper.

## smart.55 (December 2026) — rowcount of a multi-statement text (#635)

- #635: **Behaviour change.** After `cursor.execute()` of a text with several statements, `cursor.rowcount` is the total of the INSERT, UPDATE and DELETE statements (`insert 3 rows; update 2 rows; select 1` gives 5). Before, it was the count of the first statement (3). A text with none of them keeps -1, the count of a SELECT or DDL statement. `nextset()` still gives the own count of each later statement. This is the same rule as the Go driver (#530).

## smart.54 (December 2026) — the NPS 11.2 cancel text is a timeout or a cancel (#572)

- #572: NPS 11.2 answers a cancel with "Transaction rolled back by client", not "Query was cancelled." (7.2). A `query_timeout` on 11.2 now raises `QueryTimeoutError`, and a statement that `cancel()` stopped raises `OperationalError` with SQLSTATE 57014 and the text "the statement was cancelled by cancel()". The 11.2 text also ends a failed external-table load, so the driver maps it only when it sent a cancel for this run. Before, both raised `ServerProgrammingError: Transaction rolled back by client`. Upstream: nzpy 1.17 has no query timeout; its cancel gives the raw server error.

## smart.53 (December 2026) — __all__ names and PEP 249 type objects (#614)

- #614: `__all__` lists names, so `from smartwire import *` works; it now also names `STRING`, `NUMBER`, `DATETIME`, `BINARY`, `ROWID`, `LogOptions`, the transaction errors, `apilevel`, `threadsafety` and `paramstyle`. The PEP 249 type objects compare equal to every description type code of their group, as NPS 7.2 and 11.2 report them: `NUMBER` for BYTEINT, SMALLINT, INTEGER, BIGINT, NUMERIC, REAL and DOUBLE; `STRING` for CHAR, VARCHAR, NCHAR and NVARCHAR; `DATETIME` for DATE, TIME, TIMETZ, TIMESTAMP (1184) and INTERVAL; `BINARY` for VARBINARY. `smartwire.BINARY` is now a type object, not the class `bytes`; `Binary()` still gives bytes. Upstream: nzpy 1.17 `__init__.py` has the same `__all__` of objects and single-code type objects.

## smart.52 (December 2026) — char_varchar_encoding and fetch_size checked when set (#615)

- #615: `connect()` refuses a `char_varchar_encoding` that is not the name of a Python text encoding (an unknown name, None, an empty string, bytes) with `InterfaceError`, before any network I/O. CHAR or VARCHAR bytes that the encoding cannot decode raise `DataError` with the column number and name; the connection stays usable. `Cursor.fetch_size` accepts only an integer of 0 or more and raises `ProgrammingError` at the assignment. Before, a bad encoding raised `LookupError` or `TypeError`, bad bytes a raw `UnicodeDecodeError`, and `fetch_size = '1000'` a `TypeError`, each after the server ran the statement; `-1` and `True` worked as 1. Upstream: nzpy 1.17 stores `char_varchar_encoding` with no check (same raw errors); `fetch_size` is a smartwire option (#408).

## smart.51 (December 2026) — numpy and pandas time values bind as typed literals (#613)

- #613: a `numpy.timedelta64` renders as an INTERVAL literal and a `numpy.datetime64` as a quoted date or timestamp; `NaT` of both binds as NULL. A value with a part below one microsecond, and a `timedelta64` in months or years, raise `InterfaceError`. A `pandas.Timedelta` with nanoseconds raises `InterfaceError`. Before, `timedelta64` in `ns` bound as a bare integer (silent wrong data), the other units raised a raw `TypeError`, and `datetime64` was refused. Upstream: nzpy 1.17 rendered `str(arg)` ("5 nanoseconds"), which the server refuses; no silent integer.

## smart.49 (December 2026) — a lone surrogate is refused before any I/O (#612)

- #612: a SQL text or a parameter with a character that UTF-8 cannot encode (a lone surrogate such as `'\udcff'` from `os.fsdecode()`) raises `InterfaceError` before the driver reads or sends anything, also before the describe of `Prepare`. Before, a raw `UnicodeEncodeError` came after the driver had read 4 bytes of the previous answer, so the next `execute()` waited for ever and `query_timeout` did not fire. Upstream: nzpy 1.17 `core.py:1814` reads 4 bytes before the encode at line 1828.

## smart.48 (December 2026) — SET DATESTYLE refused, relative unload name, tcp_keepalive values (#488, #466, #450)

- #488: `cursor.execute()` refuses `SET DATESTYLE` (also `SET SESSION DATESTYLE` and inside a statement list) with `NotSupportedError` before it sends anything. The driver reads ISO date text only; after another style a DATE or TIMESTAMP without a table came back as `str`. Upstream: nzpy 76434bb `core.py:1322-1327`.
- #466: with `local_data_dir`, a relative external-table file name resolves against `local_data_dir`, not the process working directory. An unload replaces an existing file (all drivers now do the same).
- #450: `tcp_keepalive` accepts a bool or `true/false/1/0/yes/no/on/off` (any case). Before, `'no'` turned keepalive on. Any other value raises `ProgrammingError` before a socket opens.

## smart.47 (December 2026) — timedelta, Interval and the PG wrapper types bind as parameters (#492)

- #492: a `datetime.timedelta` or a `smartwire.Interval` parameter renders as a typed literal (`interval '0 days -23:59:55'`, `interval '-3 mons 2 days 00:00:01'`). `PGJson` and `PGJsonb` render as the quoted JSON text, `PGEnum` and `PGTsvector` as the quoted text, with the same quote and NUL guard as `str`. `PGJson(value)` is the typed form of `json.dumps(value)` for a dict (#480). NPS 7.2 has no JSON type: cast where the server has one. Before, `execute()` refused all of them. Upstream: nzpy 76434bb `nzpy/core.py:1793` rendered them with `str(arg)` unquoted (invalid SQL).

## smart.46 (December 2026) — per-connection log file and level (#563)

- #563: the log level, the propagate choice (`LogOptions.Inherit`) and the `LogOptions.Logfile` handler belong to each connection. `close()`, and a failed connect, close the log file. Before, every connect added a `RotatingFileHandler` to the logger that all connections to one database share, and nothing removed it: one file descriptor per connection, and each record written once per earlier connection. The last connection's level also changed all the others. `connection.log` keeps `debug()`, `info()`, `warning()`, `setLevel()`, `addHandler()` and `removeHandler()`.

## smart.45 (December 2026) — the default sets no DEBUG level (#567)

- #567: `connect()` has `logLevel=-1` as the default (`None` also works) and sets no level, so the driver logger follows the application's logging configuration. Before, the default `logLevel=0` set DEBUG, and every SQL text reached the application's handlers also when the application logged at WARNING. An explicit `logLevel` (0 = DEBUG, 1 = INFO, 2 = WARNING, or a `logging` level) still sets the level. The `smartwire` logger has a `NullHandler`.

## smart.44 (December 2026) — no notice or error text in the DEBUG log (#495)

- #495: the DEBUG log writes the length (and the SQLSTATE for an error) of each server notice and error, not the text. RAISE NOTICE, RAISE EXCEPTION and conversion errors carry row and bound values, as #343 and #392. The full text stays in `cursor.notices` and in the exception. A notice in `cursor.notices` has no trailing newline. Upstream: nzpy 76434bb `core.py:1879`, `1966`, `1975`.

## smart.43 (December 2026) — no password on the connection object (#511)

- #511: `Connection.password` is gone. The password goes to the handshake as an argument only. Before, the attribute held it for the life of the object, also after `close()`, and nothing read it after the login.

## smart.42 (December 2026) — a dict parameter is refused (#480)

- #480: a `dict` parameter raises `NotSupportedError` and nothing is sent. Before, the driver stored the Python repr (`{'a': 1}`), which is not JSON. Pass `json.dumps(value)` for JSON text. Upstream: nzpy 76434bb `core.py:1781`. The negative INTERVAL month sign of #480 is fixed under #489.

## smart.41 (December 2026) — overflow, precision, log and NaN errors are DataError (#491)

- #491: four new rows in `error-rules.json` (rule_order 56, 57, 78, 79): `overflow in N bit arithmetic` (8, 16, 32, 64) and `Precision range error` give `DataError` 22003, `can't take log of a negative number` gives 2201E, `Float8 result is a NaN` gives 22000. Before, they were `ProgrammingError` with no SQLSTATE. The texts are live-proven on NPS 7.2 and 11.2. Upstream: nzpy 76434bb raises ProgrammingError for every server error; the rule table is our design (#337).

## smart.40 (December 2026) — BYTEINT and VARBINARY typed with no FROM (#490)

- #490: a query with no FROM gives BYTEINT (OID 2500) as `int` and VARBINARY (OID 2568) and a hex literal (OID 2569, for example `SELECT ?` with `bytes`) as `bytes`, in both `text_values` modes, as the table path does. Before, they were `str` (`'5'`, `"X'00FF27'"`). A server text that is not `X'..'` raises `InterfaceError`. Note: on this path NPS sends `'-inf'::float8` as `Infinity`; the driver cannot correct the server text. Upstream: nzpy 76434bb `nzpy/core.py:1336-1337`.

## smart.39 (December 2026) — a negative INTERVAL from a table keeps its sign (#489)

- #489: an INTERVAL column from a table now gives the same text as the server (`iv::varchar`). Before, the month and time parts were split with a floor division, so `-3 mons` read as `9 mons` and `-00:00:01` read as `-1 day +23:59:59`. The time part is now always `HH:MM:SS` with the fraction only when it is not zero (`01:00:00`, not `01:00`), as the server writes it. Upstream: nzpy 76434bb `nzpy/core.py:2933-2934`.

## smart.39 (December 2026) — cancel is an OperationalError; query_timeout is checked (#448)

- #448: a statement that `cancel()` stops raises `ServerOperationalError` (an `OperationalError`, SQLSTATE 57014, rule 120 of `error-rules.json`; it is also a `ProgrammingError` for one release, as the other #337 classes). `connection.query_timeout` and `cursor.query_timeout` must be a finite number of seconds in the range of the `query_timeout` catalog row (0 to 2147483; 0 means no limit). Another value raises `ProgrammingError` at `execute()`, and nothing is sent. The timeout message names its source: `cursor.query_timeout`, `connection.query_timeout` or the session setting.

## smart.38 (December 2026) — every connect and execute failure is a smartwire.Error (#446)

- #446: a read timeout, a reset or a Kerberos failure in the login phase raises `OperationalError` (the original exception is `__cause__`). A socket timeout or a lost link during `execute()` or a fetch raises `OperationalError`. A `ca_certs` file that cannot be read raises `InterfaceError` and never falls back to cleartext. `port` that is not an integer from 1 to 65535, or an infinite `timeout`, raises `ProgrammingError` before a socket opens. `database=None` sends an empty name, and the server reason ("No database name specified.") is in the error, as for an empty user name. Upstream: nzpy 76434bb `handshake.py:294`, `core.py:1520`, `core.py:1171`, `handshake.py:516`.

## smart.37 (December 2026) — results stream from the socket (#408)

- #408: `execute()` returns after the first batch of rows. `fetchone()`, `fetchmany()`, `fetchall()` and iteration read the next batch from the socket when they need it. The memory stays bounded by the batch, not by the result. `cursor.fetch_size` (default `smartwire.core.FETCH_SIZE`, 1000 rows) sets the batch; 0 reads the whole result in `execute()`, as before. An error that the server sends after rows raises at the fetch that meets it. A new statement, `commit()` or `rollback()` reads the rest of an open result first: the rows of the same cursor are discarded, the rows of another cursor stay in memory. `close()` of the connection cancels an open result and drains it to ReadyForQuery (#188). A `query_timeout` also counts the time while the application reads. `cursor.rowcount` is -1 after a SELECT in every mode, also with `fetch_size = 0` and after the last row: NPS sends no row count for a SELECT (as before #408). INSERT, UPDATE and DELETE give their count. `commit()`, `rollback()` and `close()` may run on another thread (for example a SQLAlchemy pool reset) when the owner thread does not read at that time. Upstream: nzpy 76434bb `core.py` lines 2264 and 2567 buffer every row before `execute()` returns.

## smart.36 (December 2026) — NCHAR padded in every mode (#376)

- #376 (Python part): NCHAR(n) from a table is padded to n code points also with `text_values=True`. Before, only the typed mode padded. NVARCHAR is not padded.

## smart.35 (December 2026) — no result values in the DEBUG log (#392)

- #392: the DEBUG log no longer writes result values. The `field=N ... value=` lines give the type and the length (`str(len=5)`). `Actual message is` gives the record size in bytes. Same rule as #343 for bound values.

## smart.34 (December 2026) — TIMETZ keeps its offset (#375)

- #375: a TIMETZ from a table has the form of the server text: `HH:MM:SS`, the fraction with no trailing zeros, and the offset always (`+00`, `+05:30`). Before, a zero offset and zero seconds were left out, so `23:59:59+00` came back as `23:59:59`.

## smart.33 (December 2026) — NPS data errors are DataError (#409)

- #409: `error-rules.json` has new rows: 'Bad numeric input format' and 'Bad float8 input format' (22P02), 'Numeric overflow' (22003), 'Invalid Date.' (22007), sqrt of a negative number (2201F) and log of zero (2201E). All raise `DataError`. Before, they raised `ProgrammingError` with no SQLSTATE.

## smart.32 (December 2026) — PEP 249 cursor behaviour (#407)

- #407: `cursor.arraysize` survives `execute()`. `fetchmany(-1)` raises `ProgrammingError`. A closed cursor raises `InterfaceError` on fetch and `nextset()`, and drops its rows. `connection.cursor()` on a closed connection raises `ConnectionClosedError`.

## smart.31 (December 2026) — timezone-aware parameters and pandas.NaT (#406)

- #406 (**breaking**): a timezone-aware `datetime` parameter raises `InterfaceError` that names the parameter. NPS TIMESTAMP has no time zone, and the server dropped the offset in silence, so the stored instant was wrong. Convert the value first, for example `value.astimezone(datetime.timezone.utc).replace(tzinfo=None)`.
- `pandas.NaT` binds as NULL, as `None` does. Before, the server refused the text `'NaT'`.
- A timezone-aware `time` keeps its offset: a TIME WITH TIME ZONE column accepts it. A TIME column refuses it with a server error.

## smart.30 (December 2026) — typed table results (#342)

- #342 (**breaking**): a query on a table now gives typed values, as a query with no table did: `Decimal` for NUMERIC, `datetime.date`, `datetime.time` and `datetime.datetime` for DATE, TIME and TIMESTAMP. A TIMESTAMP from a query with no table is a `datetime` too. Before, a table gave `str`, and `max()` or `sorted()` compared text. Connect with `text_values=True` to get the old `str` form.
- A BC DATE or TIMESTAMP raises `DataError` when typed: Python cannot hold a BC date. With `text_values=True` it comes back as text with the ` BC` marker.
- NCHAR(n) from a table is padded to n characters, as on the text path and as CHAR. NVARCHAR is not padded.
- `cursor.description` items have the 7 PEP 249 fields. display_size, internal_size, precision, scale and null_ok are `None`: NPS sends no reliable value for them here.
- INTERVAL and TIME WITH TIME ZONE stay `str` on both paths.

## smart.29 (December 2026) — PEP 249 error classes with sqlstate (#337)

- #337: a server error raises the PEP 249 class that fits it: `IntegrityError` (NOT NULL), `DataError` (division by zero, value too long, out of range, bad number or date text), `OperationalError` (failed login), else `ProgrammingError`. NPS sends no SQLSTATE, so the rows of `smartwire/error-rules.json` map the server text to a SQLSTATE. The exception has `sqlstate`, `sqlstate_source` (`"rule"` or `None`) and `rule` (the `rule_order` that fired). With no match, they are `None`.
- **Compatibility for one release:** the new classes also inherit from `ProgrammingError`, so an old `except ProgrammingError` still catches them. This release only: the next release removes that base. SQLAlchemy now maps these errors to `sqlalchemy.exc.IntegrityError`, `DataError` or `OperationalError`, not `ProgrammingError`.
- The error text has no trailing `\n\x00`.
- A dict of parameters for `?` placeholders raises `ProgrammingError`, not `KeyError: 0`.

## smart.28 (December 2026) — local file errors of an unload or a load log file (#345)

- A write error during an unload (for example ENOSPC) no longer raises a raw `OSError` and closes the socket mid-statement. The driver cancels the statement, reads the rest of the stream to ReadyForQuery, and then raises `OperationalError` with the file name and the OS error. The connection stays usable.
- A close error of the unload file (a full disk flushes at close) is no longer swallowed. Before, the unload read as success.
- An open, write or close error of a load log file raises after ReadyForQuery. The text says that the server finished the load (and committed it under autocommit), so that a caller does not load the rows twice.

## smart.27 (December 2026) — no bound values in the DEBUG log (#343)

- #343: the DEBUG log shows the SQL text and the type and length of each bound parameter. It never shows the bound values.

## smart.26 (December 2026) — REMOTESOURCE rewrite keeps literals (#344)

- #344: the REMOTESOURCE rewrite changes only the option in SQL code. Text in string literals, quoted identifiers and comments stays unchanged. Before, a stored value such as 'set remotesource python' became 'set remotesource odbc'.

## smart.25 (December 2026) — BC dates and years 1-99 (#340)

- #340: a DATE or TIMESTAMP from a table has a 4-digit year (`0001-01-01`, not `01-01-01`), and a BC value keeps the server's ` BC` marker (`0044-03-15 BC`, not `-43-03-15`). A BC DATE from a query with no table raises `DataError`: Python `datetime.date` cannot hold a BC date. Read it as text with `to_char(col, 'YYYY-MM-DD BC')`.

## smart.24 (December 2026) — VARBINARY returns bytes (#341)

- #341: VARBINARY and ST_GEOMETRY values are `bytes`, with all 256 byte values intact. Before, they were `str`, decoded as LATIN9. Code that expects `str` must change.

## smart.2 additions (July 2026)

1. **Parameterized queries (qmark) now work on NPS 7.** nzpy interpolates
   parameters client-side and the interpolated SQL is what executes; the
   only server round-trip was a preliminary `<query> ANALYZE`
   prepare/describe that NPS < 11 refuses from a python client (same
   compiled client-type gating as REMOTESOURCE). The describe is now
   skipped when the probed server major version is < 11; NPS 11+ and
   unknown-version connections keep stock behaviour.
2. **Parameter escaping fixed (all NPS versions).** Upstream interpolation
   does no escaping at all — `O'Brien` produced broken SQL and an
   injection vector. String-ish parameters now double single quotes.
   Backslashes are left alone: verified by round-trip on NPS 7.2.1.11 and
   11.2.1.10 that Netezza treats them literally in string literals.

E2E (July 2026): parameterized SELECT/INSERT + nasty-string round-trips
(`O'Brien`, `back\slash`, unicode) PASS on the NPS 7.2 lab appliance 7.2 and the NPS 11.2 lab appliance 11.2;
full external-table matrix re-verified on all three lab systems.

## smart.3 additions (July 2026) — from the upstream issue tracker review

1. **#67 getuser guard**: `getpass.getuser()` raises `KeyError` when the
   process UID has no passwd entry (OpenShift/k8s arbitrary-UID
   containers), killing the handshake over telemetry-only metadata. Both
   call sites now fall back to `$USER`/`$LOGNAME`/`'unknown'`. Verified by
   forcing `getuser()` to raise: connect + query still work.
2. **#61 abstime (OID 702)**: the DBOS 4-byte timestamp branch was `pass`
   — the formatter reused the previous field's value (silently wrong) or
   raised UnboundLocalError. Now decoded as Unix-epoch seconds. (Netezza
   refuses user tables of type abstime, so this path could not be
   triggered live; text-protocol catalog reads of abstime columns —
   OBJMODIFIED etc. — verified correct.)
3. Minor: per-8MB-block unload log line demoted INFO→debug (#52/#47
   class); `cursor.description` decodes column names with the session's
   client encoding (#32 residual); WITH-clause queries (plain and
   parameterized) E2E-verified on NPS 7.2 + 11.2 (#60).

## smart.4 additions (July 2026) — charset correctness

Default `char_varchar_encoding` changed `latin` → `latin9`: Netezza stores
CHAR/VARCHAR as LATIN9 (ISO 8859-15) and upstream's latin-1 default
silently corrupted €/Š/ž/œ/Ÿ on every read. Full multilingual matrix
(14/14 scripts incl. CJK, bidi, emoji via NVARCHAR) verified on NPS 7.2
and 11.2 across literal/parameterized/external-table paths. Pass
`char_varchar_encoding='latin'` to restore the old behaviour.

## smart.6 (July 2026) — Kerberos authentication

Added `kerberos=True` to `nzpy.connect()`: authenticate from the caller's
Kerberos ticket cache (`kinit`) instead of a password. Idiomatic port of
the exact wire exchange already live-proven in Smart Associates' C
reference driver (`smartwire-drivers/smartwire-c/src/smartwire.c`) — see
that file's "---- Kerberos ----" section for the byte-level narrative.

- New module `nzpy/kerberos.py`. GSSAPI is called via `ctypes` against
  the system `libgssapi_krb5.so.2` (Heimdal `libgssapi.so.3` fallback) —
  **no** hard dependency on the `gssapi` PyPI package (which needs
  krb5-devel + a compiler at install time). Importing nzpy on a host
  with no Kerberos runtime is unaffected; only a `kerberos=True` connect
  attempt on such a host fails, with an actionable message.
- nzpy announces `NPSCLIENT_TYPE_PYTHON` (13); the live auth-code matrix
  in PROTOCOL.md puts that on the **legacy `AUTH_REQ_KRB5` (code 2)**
  path — the `krb5_sendauth()` exchange, not PostgreSQL-style GSS. Code
  7 (`AUTH_REQ_GSS`) is also implemented for a differently configured
  appliance, but is not the path a stock nzpy client actually takes.
- The one easy-to-miss wire detail, corrected against real captures: the
  server answers the two `krb5_sendauth` strings with a single `0x00`
  ack byte *before* it will read the AP-REQ. Miss it and every later
  read is one byte out of phase (a nonsense AP-REP length, then a hang).
- Two length conventions coexist in this exchange: the `sendauth` fields
  are length-EXCLUSIVE; every other message on the socket (including the
  code-7 GSS token framing) is length-INCLUSIVE of its own 4 bytes.
- `kerberos=True` is an explicit opt-in, matching every other Smart
  Associates driver: a caller who didn't ask for Kerberos gets a clear
  error if the server offers it anyway (never a silent GSSAPI attempt
  behind a supplied password), and a caller who did ask gets a clear
  error if the server does not offer it.
- **Live-verified** against NPS 7.2 (Kerberos-mapped test user): connect
  with `kerberos=True` and no password, then `select current_user`
  returns the ticket's principal. Password-auth regression re-verified
  on both NPS 7.2 and NPS 11.2 lab appliances. **Not verified** against
  NPS 11.2 Kerberos — the lab's 11.2 test user is not Kerberos-mapped
  there, so no Kerberos claim is made for that appliance (environment
  limitation, neither a pass nor a fail).

## smart.5 (July 2026) — version relabel only, no code change

The version stub said `1.17.2+…` while the fork base was already IBM
master commit 76434bb (v1.17.6 + housekeeping). Relabelled to
`1.17.6+smart.5` so the base segment tells the truth; also added
per-file modification notices (Apache-2.0 §4(b)) and corrected the
wheel's licence metadata (`license="IBM"`/BSD classifier → Apache-2.0,
matching the shipped LICENSE). Because the base was cut AFTER upstream's
v1.17.6 security release (PR #111, eval() removal), this build was never
affected by that CVE — the mislabel alone suggested otherwise.

## smart.7 (September 2026) — distribution renamed; NUL-byte injection guard

Two changes, one release:

- **Renamed off upstream's identity.** The wheel had shipped as `nzpy` with
  `Author: IBM`, an IBM engineer's personal email, and IBM's repository as
  Home-page — attributing this MODIFIED build to IBM (the misattribution
  Apache-2.0 §4 exists to prevent) under a name §6 does not license. Now:
  distribution `smartwire-python`, import `smartwire`, authored by and
  pointing at Smart Associates. BREAKING: `import nzpy` → `import smartwire`;
  the API is otherwise identical.
- **Literal NUL-byte rejection (issue #4).** On NPS < 11 parameters are
  rendered client-side into the statement text, and the simple-query wire
  frame is NUL-terminated — so a parameter value containing `\x00` would
  truncate the query on the wire, silently dropping any trailing predicate.
  Such values now raise `InterfaceError` instead of being interpolated.
  (The previous published wheel predated this guard; every other driver in
  the programme already carried its equivalent.)

## smart.8 (September 2026) — parameter binding rewritten; security hardening

From the full technical + security review of 2026-09; every item verified by
offline probe before and after:

- **Parameter binding is now a single quote-aware pass.** The old sequential
  `query.replace('?', literal, 1)` rescanned from the start each time, so a
  bound value containing `?` swallowed the next placeholder (the next value
  landed INSIDE the first one's quotes — corrupt SQL and a second-order
  injection vector), and a `?` inside a string literal of the SQL was treated
  as a placeholder. Arity mismatches now raise instead of warn.
- **bytes parameters are hex-encoded.** They were interpolated RAW into
  `x'...'`: a 0x27 byte closed the literal (direct SQL injection) and a 0x00
  byte truncated the statement on the wire, bypassing the NUL guard.
- **No silent TLS downgrade.** `securityLevel=3` now fails closed when the
  server (or an on-path attacker) answers 'N'; a broken TLS configuration
  (e.g. an unreadable ca_certs pin file) raises instead of silently retrying
  in cleartext when verification was configured.
- **TIMETZ west of UTC** rendered malformed text ("12:00+-5:30"); now
  "12:00-05:30", sign explicit, minutes always present.
- **round_var** grew a module-global list by 4 entries on every NUMERIC value
  decoded, forever; now initialised once.

## smart.9 (October 2026) — closed connection raises; ODBC client type

- **A closed connection raises `ConnectionClosedError` at once.** A buffered
  socket file returns fewer bytes than requested only at end of file. The
  response loops did not check: they read `b""`, matched no message type and
  read again with no pause, so one closed connection held one CPU core at
  100% until the process stopped. A partial frame raised `struct.error`.
  Each read now goes through `core._ExactFile`, in the handshake and after
  it, on the plain socket and on the TLS socket. A connect to a server that
  closes at once now raises `ConnectionClosedError`, not `ProgrammingError`.
  This defect is in upstream.
- **The driver announces client type ODBC (2), not PYTHON (13).** NPS 7.x
  does not know type 13. It lists the session as `unknown`, and
  `nzsession abort` and `DROP SESSION` refuse it with `invalid client type`,
  so nobody can end a hung session. Type 2 is the universal client type of
  the driver programme (see PROTOCOL.md). A session now shows as `sql-odbc`:
  change any monitoring that filters sessions by the type `python` or
  `unknown`. `NZPY_CLIENT_TYPE=python` (or `13`) restores the old
  announcement. The driver reads it one time, at import. A value that it
  does not know gives a `RuntimeWarning` and the driver announces ODBC; when
  warnings are errors, that warning stops the import.
- **`REMOTESOURCE` becomes `odbc` on every generation** while the driver
  announces ODBC, with no version probe. Both generations refuse `python`
  and `jdbc` from an ODBC session. The rewrite now also covers a value with
  no quotes (`REMOTESOURCE PYTHON`). Only a statement with the keyword
  `EXTERNAL` is rewritten, so the same words in an ordinary string value, a
  comment or an alias stay as they are. An open connection keeps the rule of
  the type that it announced. With `REMOTESOURCE_AUTOADAPT = False`, write
  `odbc` in the SQL yourself.
- **A login that the server refuses after authentication reports the
  reason:** `ProgrammingError("Error in handshake: <reason>")`.
- **First automated tests of this driver:** `test/closed_connection_test.py`,
  `test/handshake_server_test.py` and `test/client_type_test.py` (28 offline
  tests, run in CI) and `test/live_e2e.py`.

Verified live from the installed wheel on one NPS 7.2 appliance and one
NPS 11.2 system (transcript: `packaging/proof/transcripts/python-smart9-live.log`):
session type `sql-odbc`; `DROP SESSION` ends the session and the client
raises `ConnectionClosedError` at once; parameterised SELECT; external table
unload with a quoted `python` and an unquoted `JDBC` value for `REMOTESOURCE`,
and load. With
`NZPY_CLIENT_TYPE=python`, NPS 7.2 refuses `DROP SESSION` with
`invalid client type`.

Not verified in this release: Kerberos login and TLS with the new client
type, and a socket timeout during a read.

## smart.10 (October 2026) — NPS 11.2 login refusal

- **A refused login on NPS 11.2.1.14 reports the server's reason.** That
  release sends the refusal as `E` and a NUL-terminated text, with no length
  word. `smart.9` read the text as a length and raised "server closed the
  connection", so a wrong password looked like a dead server.

## smart.11 (November 2026) — TLS, timeout, version probe, prepare (#12)

- **`securityLevel=3` connects.** After the TLS upgrade the server sends its
  last answer `N` inside TLS. The guard against a downgrade refused that `N`
  too, so "only secured" could never connect to a server with TLS. The guard
  now refuses `N` only before TLS exists. Without `ssl={'ca_certs': ...}`
  the driver does not verify the server certificate: level 3 then means
  encrypted, not authenticated. Give `ca_certs` to stop an active man in
  the middle.
- **`close()` closes the TLS socket.** The connection kept the plain socket
  and socket file after a TLS upgrade, so the TLS ones stayed open.
- **`timeout=0` or less raises `ProgrammingError`.** A timeout of 0 makes the
  socket non-blocking, and the buffered socket file cannot read from it.
- **A failed NPS version probe is not cached.** It was cached as 0 for the
  life of the connection. The next statement now probes again.
- **The `<select> ANALYZE` describe runs on every NPS generation for an ODBC
  session**, with no version probe. A PYTHON session still skips it on
  NPS < 11, which refuses it.

Verified live from the installed wheel on one NPS 7.2 appliance and one
NPS 11.2 system (transcript: `packaging/proof/transcripts/python-smart11-live.log`):
the `live_e2e.py` steps, and the new step `tls` (securityLevel 3, TLSv1.2, the
socket closed after `close()`). `ANALYZE`: both generations accept it from
an ODBC session; NPS 7.2 refuses it from a PYTHON session.

Kerberos login, verified live after the release (2026-11-03, NPS 7.2, the
new step `kerberos` of `live_e2e.py`): ODBC and PYTHON client types, in
cleartext and with TLS (securityLevel 3), on NPS 7.2 and NPS 11.2.

## smart.12 (November 2026) — a load from a missing client file (#29)

- **A load from a client file that does not open fails at once.** The
  server waits for an answer after `EXTAB_SOCK_ERROR`: the message and the
  object, each with an int16 length, the same frame as the server's own
  `ERROR`. The driver sent the code alone and raised, so the server waited:
  the statement hung until the socket timeout, and the connection was then
  dead. The driver now sends the full frame and reads the server's answer.
  The server ends the session after a client-side load error, so the driver
  raises `ProgrammingError("external table load failed: <file error>; the
  server ended the session (...)")` and closes the socket; the next call
  raises `ConnectionClosedError` at once.

Verified live on NPS 7.2 and 11.2, both client types (new `live_e2e.py`
step `load_missing_file`: the error in 2 to 3 s, then `ConnectionClosedError`).

## smart.13 (November 2026) — security fixes from audit run 1 (#37, #38, #39, #42)

- #37: `connect(local_data_dir=...)` confines the files a server can name in external-table load, unload and log frames. A path outside the directory is refused, and a symlink at the final component is refused. Unset keeps the old behaviour.
- #38: a parameter of an unknown type now raises `InterfaceError`. Before, its `str()` went into the SQL without quotes. Only `int`, `float`, `Decimal` and `bool` render bare.
- #39: with `ssl={'ca_certs': ...}` set, a cleartext 'N' reply to the TLS request is fatal at every `securityLevel`.
- #42: with `kerberos=True`, the server must prove its identity. A failed AP-REP check, a context without the mutual flag, or AUTH_OK without a Kerberos exchange fails the connection.

## smart.23 (December 2026) — failed local-file load keeps the session (#292); TCP keepalive (#257)

- **A failed local-file load keeps the session.** NPS reads exactly 8
  bytes after the int32 `EXTAB_SOCK_ERROR` status. The driver sent the
  status, the error text and the file name, so the server read byte 13 as
  a new command ("FATAL 1:  Socket command type g unknown") and ended the
  session. The driver now sends the fixed 12-byte frame
  `000000020002455200024f52` for a file that does not open, a read error in
  the middle of the file and a `local_data_dir` refusal. It reads the rest
  of the answer ('x', the log file 'e', 'E' "Transaction rolled back by
  client", 'Z') and keeps the connection. The `ProgrammingError` has the
  local reason, the client path and the server text. The server gets no
  path and no error text (#51).
- If the server sends no 'Z' after the frame, the driver sends a cancel at
  half of the drain deadline (10 s) and another at the full deadline, then
  closes the connection and raises `OperationalError`. When no cancel can
  be sent (no cancel key, or both sends fail), the driver logs a WARNING
  and the close at the full deadline is the last resort (the #188 risk).
  The 10 s deadline can also fire when the server needs longer to roll
  back a large failed load: the result is then an `OperationalError` and
  a closed connection.
- A load reason of an earlier call never fails a later statement.
- **TCP keepalive tuning (#257).** `tcp_keepalive=True` (the default) now
  also sets idle 60 s, interval 15 s and 4 probes (new connect options
  `tcp_keepalive_idle`, `tcp_keepalive_interval`, `tcp_keepalive_count`).
  Before, only SO_KEEPALIVE was set, and Linux waited 7200 s before the
  first probe. Linux and Windows 10 1709+: TCP_KEEPIDLE/TCP_KEEPINTVL/
  TCP_KEEPCNT; macOS: TCP_KEEPALIVE for the idle time; older Windows:
  SIO_KEEPALIVE_VALS, with no probe count (a WARNING says so). A bad value
  raises `ProgrammingError` before any socket is opened. Verified live on
  NPS 11.2 and 7.2 (`test/tcp_keepalive_257_live.py`, also over TLS).

Verified live on NPS 11.2 (missing file, `local_data_dir` refusal, a read
error after one 8 MiB block, a failed load in a transaction) and on NPS 7.2
(missing file): `test/extab_error_292_live.py`.

## smart.22 (December 2026) — release 0.2.9

- **#242, lost connection during COMMIT:** `commit()` raised `TransactionRolledBackError` ("the transaction is rolled back", `sqlstate` 40000) for every failure, also when the connection was lost during the COMMIT round trip. Then nobody knows the outcome: the server may have committed before the link went down. A caller that trusted the error ran the transaction again and loaded the data twice. Now a lost connection, a reset, a broken pipe or a timeout inside the COMMIT answer raises `CommitOutcomeUnknownError` (an `OperationalError`, `sqlstate` 08007). Read the data again before you run the transaction again. The driver sends no ROLLBACK on the dead socket. `TransactionRolledBackError` stays where the outcome is known: an error answer from the server, a failed transaction, or the tag ROLLBACK. When the COMMIT tag arrived before the link was lost, the server committed and `commit()` returns. Test: `test/commit_outcome_242_test.py`.
- **#243, COMMIT as SQL text answered with ROLLBACK:** `cursor.execute("COMMIT")` returned in silence when the server answered with the tag ROLLBACK (for example after a server-side abort that the driver did not see). The application believed that the data was committed. Now `COMMIT`, `COMMIT WORK` and `END` as SQL text get the check of `commit()`: the tag ROLLBACK raises `TransactionRolledBackError` (`sqlstate` 40000, "rolled back, not committed"). The rule for multi-statement text: the server answers each COMMIT or ROLLBACK statement with one tag. When the text holds a COMMIT statement and the answer has more ROLLBACK tags than the text has ROLLBACK (or ABORT) statements, a COMMIT was answered with ROLLBACK, and the error is raised after the whole text ran. Statements after that COMMIT ran in auto-commit. Keywords in literals, quoted names and comments do not count. When the driver cannot split the text (a nested comment, which NPS accepts), it counts every ROLLBACK or ABORT word, so the check can miss a case but never reports a false rollback. When a single `COMMIT` statement got its COMMIT tag and a timeout or a lost link came after it, the server committed: `execute()` logs a WARNING and returns, as `commit()` does. Multi-statement text still raises. When an interrupt hits a COMMIT and the driver itself sends ROLLBACK after the drain, the error says that the driver rolled the transaction back. NPS 7.2 and 11.2 refuse `END` as a syntax error; the driver counts it for the rule that all smartwire drivers share. NPS answers the COMMIT of a failed transaction with the tag COMMIT (measured), so the driver's own failed-transaction tracking (#154) stays the main guard; this check covers a server that answers ROLLBACK. A lost connection before every COMMIT of the text was answered raises `CommitOutcomeUnknownError` (#242). Test: `test/commit_text_rollback_243_test.py`.
- **#282, COMMIT ignored:** NPS 7.2 and 11.2 answer the COMMIT of a transaction that the server has aborted with the tag COMMIT and the notice "transaction is aborted, COMMIT ignored; now accepting queries", and roll back. The driver checked only the tag, so a server-side abort that the driver did not see read as a commit. Now `commit()`, `COMMIT` and `COMMIT WORK` as SQL text (also in multi-statement text, and `autocommit = True` with an open transaction) raise `TransactionRolledBackError` (`sqlstate` 40000, "rolled back, not committed") with the notice text. The match is case-insensitive, and the notice counts only for the COMMIT statement that it belongs to. Tests: `test/commit_ignored_282_test.py` (offline) and `test/batch_242_live.py` (live, the failure hidden from the driver, NPS 7.2 and 11.2).
- **#231, securityLevel validation:** `securityLevel=-1` went to the server as it was, and NPS 7.2 and 11.2 both ran the session in CLEARTEXT with no error. `True` meant level 1 (cleartext only), `4` gave "Error in handshake" with no reason, and `'2'` gave `struct.error`. Now `connect()` accepts only the integers 0, 1, 2 and 3 (an integer type such as `numpy.int64` too; `numpy.bool_` is refused) and raises `ProgrammingError` that names the option and the valid values before any network I/O. A bool, a string and a float are refused. A URL query gives a string: pass `securityLevel` as an integer (for SQLAlchemy, in `connect_args`). Test: `test/security_level_231_test.py`.
- **#230, external-table log files with `local_data_dir`:** a correct load from a file inside `local_data_dir` raised "external-table path refused" after the server had committed the rows. The server sends its log file (`.nzlog`, and `.nzbad` or `.nzstats`) after the load, in its default log directory (`/tmp`), outside `local_data_dir`. A caller who saw the error loaded the rows twice. Now a log, bad-row or statistics file outside `local_data_dir` goes to the same file name inside `local_data_dir`. When the containment checks refuse it there too (a symlink, a hard link) or the open fails, the driver skips the file. Both cases log a WARNING and add a `cursor.notices` entry, never an error: the log file does not change the outcome of the load. Nothing is written outside `local_data_dir`. A refusal of the load file itself still raises. To choose the log directory, add `logdir '<dir inside local_data_dir>'` to the USING clause. A refused load file now gives the server text AND the refusal reason (before: only "Transaction rolled back by client"). A load file that cannot be opened names the client path. Test: `test/exttab_log_230_test.py`.
- **#244, log text after a lost connection:** when the server closed the socket, the WARNING said "the stream position is unknown". It now says "the connection was closed or lost" and names the error. An `EOFError` no longer tries a drain on the dead socket. A local file error (for example `ENOSPC` of an unload write) is logged as a local file error, not as a lost connection. Test: `test/closed_log_text_244_test.py`.

## smart.21 (December 2026) — release 0.2.8 (#220)

The wheel is rebuilt from the source with these fixes. The smart.20 wheel did not contain them.

- Real transactions (#146): with `autocommit=False`, statements after the first commit stay in the transaction, and `rollback()` undoes them. NPS sends no transaction-status byte in ReadyForQuery, so the driver tracks the state itself.
- A statement after an error in a transaction, and `commit()` of an aborted transaction, raise (#154). Multi-statement SQL gives one result set per statement through `nextset()`.
- Empty or blank SQL raises `ProgrammingError("the SQL text is empty")` and sends nothing (#187). Before, it returned a made-up empty row. Comment-only SQL still goes to the server.
- A query timeout or cancel sends the NPS cancel request and drains to 'Z' before any close (#188). A close during a query restarts NPS 7.2.
- A failed unload file open sends the status, keeps the stream in step and raises with the file name (#195).
- A warning once per connection when the session has no forward secrecy, and the `require_forward_secrecy` option (#134).
- TLS 1.2 is the minimum; a protocol-version refusal names the fix `enable_tls_v12 = true` (#179). The cipher list reaches NPS 7.2 on stock Python 3.10 and later (#202).

### smart.21 details — transactions, result sets, empty SQL, cancel (#146, #154, #187, #188)

These fixes shipped in smart.21 (release 0.2.8).

- **#146:** with `autocommit=False`, only the first transaction was real. NPS sends ReadyForQuery with an empty body, and the driver read "in transaction" from it after every statement. So it never sent `BEGIN` again, every later statement committed at once, and `rollback()` undid nothing. The driver now follows the command tags `BEGIN`, `COMMIT` and `ROLLBACK` (also from SQL text), and sends `BEGIN` before the first statement of each transaction. `commit()` and `rollback()` send nothing when no transaction is open.
- **#154:** after an error inside a transaction, NPS ignores later statements (tag `*ABORT STATE*`), and `COMMIT` answers `COMMIT` but rolls back. The driver reported success. Now later statements raise `TransactionAbortedError` (an `InternalError`) until `rollback()`, and `commit()` sends `ROLLBACK` and raises `TransactionRolledBackError` (an `OperationalError`). `COMMIT` or `COMMIT WORK` as SQL text in a failed transaction does the same. `ROLLBACK` as SQL text (str or bytes) ends a failed transaction. The exceptions carry `sqlstate` 25P02 and 40000, as in JDBC.
- The NPS version probe (sessions that announce PYTHON) runs once before the first `BEGIN` and never inside a transaction, so a failed probe cannot abort the user's transaction. A client-side refusal of an external-table file (#37) does not mark the transaction failed: the server statement succeeded.
- Setting `autocommit = True` with an open transaction commits it. If the transaction failed, the driver rolls it back, raises `TransactionRolledBackError`, and `autocommit` stays False (as JDBC). `close()` never commits. A `COMMIT` in the middle of SQL text gives a warning, because the statements after it commit at once.
- The connection never stays out of step. An exception between the send and ReadyForQuery (an interrupt, a decode error in a row) drains the answer to ReadyForQuery for at most 10 s when the stream is at a message boundary. Otherwise (an I/O error or a timeout inside a message), or when the drain fails, the driver closes the connection and clears the transaction state; later calls raise `ConnectionClosedError`. Before, the next query read the rest of the old answer.
- **#188:** NPS 7.2 restarts the whole system when a client closes its socket while a query runs. On a KeyboardInterrupt or a socket timeout at a message boundary, the driver now sends the CancelRequest on a new plaintext socket, waits until the server closes that socket (5 s at most, so a late cancel cannot hit the next statement), drains the answer to ReadyForQuery, and closes only if that fails. `connection.cancel()` from another thread and the `query_timeout` timer also wait for the cancel socket to close, and the end of each statement waits (5 s at most) until no cancel send is in flight, so a cancel that comes late cannot hit the next statement. A second KeyboardInterrupt during the cancel wait or the drain is logged; the driver finishes the drain within its deadline, then raises it. The ROLLBACK after an interrupted BEGIN or COMMIT has one absolute deadline. The cancel dial and the EOF wait share one 5 s deadline. The cancel dials the connected peer address of the session socket, never a new DNS lookup of the host name. When ReadyForQuery has not come at half the drain deadline, the driver sends the cancel once more (a first cancel can be lost), and closes only at the full deadline. `close()` while a statement runs on another thread cancels it and waits for its end (at most the drain deadline) before it closes the socket. When the interrupt hit the driver's own BEGIN or COMMIT and a transaction is still open, the driver rolls it back. Both server answers, "Query was cancelled." and "Current transaction block is aborted. Must issue ROLLBACK to continue.", are accepted. A TLS session logs one WARNING at the first plaintext cancel.
- `commit()` and `rollback()` check the command tag of their own answer and raise when it is not `COMMIT` or `ROLLBACK`.
- A second thread that uses a busy connection gets `InterfaceError("connection busy ...")` before anything is sent (`threadsafety` stays 1).
- Notices are capped at 100 and at 1 MiB of text per statement; the oldest are dropped.
- Tests: `test/transactions_146_test.py` (offline) and `test/transactions_146_live.py` (live, NPS 7.2 and 11.2).
- **#154, multi-statement SQL:** `SELECT 1 AS x; SELECT 'a','b'` gave one result set: the description of the last statement over the rows of both statements, and `rowcount` was the sum over all statements. Now each statement gives its own result set, in order, with its own description, rows and `rowcount`. `execute()` makes the first set current and `Cursor.nextset()` (DB-API) goes to the next one. Behaviour change: code that read a later `SELECT` directly after `execute()` must call `nextset()`. After an error in statement k, `execute()` raises and the sets of statements 1 to k-1 stay readable (NPS stops at the error, and the earlier statements stay done). `cursor.notices` holds the notices of all statements. Tests: `test/nextset_154_test.py` (offline) and `test/nextset_154_live.py` (live).
- **#187, empty SQL:** empty or blank SQL (`''`, `'   '`, `None`) raises `ProgrammingError` on the client and sends nothing. Before, NPS answered with EmptyQueryResponse, and the driver gave a fake empty row `[]` and a false empty notice. Comment-only SQL still goes to the server; it gives no row, no notice and description None.
- **#154, parameters:** a SELECT with `?` parameters gets a describe round-trip (`<query> ANALYZE`). It ran on the caller's cursor, so `SELECT ? AS a; SELECT 2 AS b` with `(1,)` gave the description of the describe and a phantom `[None]` row. The describe now runs on a private cursor, and a statement list gets no describe: NPS applies `ANALYZE` to the last statement only and runs the statements before it (live, NPS 7.2 and 11.2). Before, `SELECT ?; INSERT ...` failed with `found "ANALYZE"`.

## smart.20 (November 2026) — external-table name cap (#123)

- A server-sent external-table file name or log directory of 65536 bytes or more is a malformed message: the connection closes and `InterfaceError` is raised. Before, the name was buffered without limit.

## smart.19 (November 2026) — session settings (#102)

- Session settings from a machine file, a user file, `SMARTWIRE_SESSION_*` environment variables and `connect(session={...})`, checked against a shipped catalog (`smartwire/session-settings.json`). See `docs/session-settings.md`.
- `query_timeout` and `Connection.cancel()` / `Cursor.cancel()`: the driver sends an NPS CancelRequest on a new socket. A timeout raises `QueryTimeoutError`, and the connection stays usable.
- The driver keeps the backend pid and key from the handshake, and no longer logs the key.

## smart.18 (November 2026) — security audit run 5 (#98, #99)

- **#98:** with `local_data_dir` set, external-table files are opened by a walk from the root directory (`O_NOFOLLOW` per component), and the real path of every opened file is checked for writes and loads. The plain-open fallback is gone.
- **#99:** on macOS the Kerberos GSSAPI library is loaded only from absolute paths, never by a bare name that the loader could resolve from the current directory.

## smart.17 (November 2026) — security audit run 4 (#80, #83)

- **#80:** the `?` placeholder scanner skips `--` and `/* */` comments, double-quoted identifiers and `''` escapes. An apostrophe in a comment or identifier can no longer turn a bound value into SQL. Unterminated SQL fails the render.
- **#83:** the external-table load refuses a server block size outside 1 to 16 MiB and answers with the error frame, as the async driver does since #71.

## smart.16 (November 2026) — security audit run 3 (#72, #73, #74)

- **#74: `ssl={'ssl_verify': 'full', 'ca_certs': ...}` checks the host name.**
  Before, the driver set `check_hostname=False` on every path, so a
  certificate for any other name from a trusted CA was accepted. The modes
  are `none`, `ca` (chain only; `ca_certs` alone still means this) and
  `full` (chain and the dialled host name or IP), as in the other drivers.
  `ssl_verify` `ca`/`full` also makes a cleartext `N` reply fatal.
- **#73: server lengths are capped.** A message body below 0 or above
  1 GiB closes the connection with `ConnectionClosedError`; bodies above
  1 MiB are read in pieces, so memory grows only with the bytes that arrive.
- **#72: the DBOS varying-field walk is bounded.** A varying index outside
  `0..numFields`, a length word below 2 or a step past the record end, a
  field size outside 0..65536 or a field count the body cannot hold raise
  `InterfaceError` and close the connection.

## smart.15 (November 2026) — #64

- The authentication code no longer logs the salt or the MD5/SHA-256 password digest at DEBUG.

## smart.14 (November 2026) — containment hardening (#51)

- A load refused by `local_data_dir` answers with the EXTAB error frame (never DONE, which reads as an empty file) carrying the fixed text "external table path refused by client policy" and the server's own file name. The detailed reason stays in the local error. (smart.23, #292: the frame is now the fixed 12 bytes, with no text and no file name.)
