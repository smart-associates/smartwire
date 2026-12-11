# SmartWire Go, SQLAlchemy and pyida: what is greatly improved over IBM's drivers

IBM publishes three more Netezza libraries as open source: `nzgo` for Go, `nzalchemy` for SQLAlchemy and `nzpyida` for in-database analytics. We forked all three and tested them on NPS 7.2 and NPS 11.2. Here is what changed in each, in the order of what hurts most when it goes wrong.

## SmartWire Go, compared with nzgo

**It builds.** Pristine `nzgo` master does not pass `go build`: `go.mod` lists no requirements, and a sub-package calls functions that are not exported. `go vet` failed, which blocked `go test` for the whole package. SmartWire Go builds and tests cleanly.

**Parameters cannot break out of the statement.** `nzgo` placed strings into SQL with no escaping, so `O'Brien` broke the query and a crafted value ran as SQL. A value that contained `?` could also capture the next placeholder. SmartWire Go substitutes in one quote-aware pass, doubles quotes and hex-encodes byte values. A wrong number of arguments is an error.

**Wrong data is gone.** CHAR and VARCHAR values come back as LATIN9 text and no longer as invalid UTF-8, so `€`, `Š` and `ž` survive. Scale-0 NUMERIC values lose a stray trailing NUL byte, a fraction of 0.000123 s is no longer reported as 0.123 s, and `NCHAR(5)` holding "ab" is no longer padded with 18 spaces. If your database holds LATIN1 or UTF-8 bytes in CHAR and VARCHAR columns, the connection key `char_varchar_encoding` says so. An unknown name fails before the connection opens, and under `utf8` a value that is not valid UTF-8 is an error.

**Real TLS, real cancel.** In `nzgo`, `sslmode=require` had no effect on the TLS request, and with no `securityLevel` the session ran in cleartext although you wrote `require`. Now `require` asks for TLS and refuses a "no" answer. The driver rejects unknown keys and contradictory settings before it opens a socket. Cancel also works: `nzgo` threw away the key that the server sends at login, so its cancel request never stopped a query. Both were tested live on both appliances, and the cancel keeps NPS 7.2 online.

**Transactions tell the truth.** After a server-side failure, `commit` raises an error. `sql.TxOptions{ReadOnly: true}` now gives a read-only transaction. Before, it gave a writable one with no error. Server errors carry an SQLSTATE, so `errors.As` tells a missing table from a unique violation without parsing English text.

**It runs where you deploy.** The driver no longer panics on every connection when the process user has no passwd entry, which is the normal case in OpenShift and scratch images. The default port is 5480. Logging is off by default and never writes the password.

## SmartWire SQLAlchemy, compared with nzalchemy

**SQLAlchemy 2.0 works.** `nzalchemy` used calls that SQLAlchemy 2.0 removed, and `has_table` crashed. SmartWire SQLAlchemy runs on 2.0.51 and 1.4.54.

**Transactions are real**, because the driver underneath is fixed. `nzalchemy` also sent `BEGIN` on every pool checkout and dropped the autocommit setting.

**Kerberos works.** The option passes through to the SmartWire Python driver.

**Typed results are correct.** Every typed fetch of a date, time or float numeric column raised `AttributeError`. After that was fixed, fractions were still read as digits and not microseconds. We fixed both.

**pandas and ORM models work.** `to_sql` and models with `index=True` failed, because NPS has no indexes and the dialect sent `CREATE INDEX`. The dialect now skips it and logs a warning. `String` columns with no length render with a length, and 54 extra reserved words are quoted, so a column called `rows` or `first` no longer breaks `CREATE TABLE`. It also no longer writes `nzalchemy.log` into your working directory when you import it. `from smartwire_sqlalchemy import *` works, where the star import of `nzalchemy` raised an error, and `?char_varchar_encoding=` in the URL reaches the driver.

## SmartWire pyida, compared with nzpyida

**SQL injection is closed.** In our live tests on NPS 7.2, a filter value of `nobody') OR ('1'='1` returned every row of a table, and a crafted `id` passed to `train_test_split` dropped one. Every value and every identifier now goes through one quoting function each, and a test fails the build if raw quotes return. On the JDBC path, credentials go to the driver as properties and no longer into the URL.

**Your transaction stays yours.** In `nzpyida`, `add_column()` and `train_test_split()` committed your open transaction, and after `reconnect()` autocommit silently came back. On a manual-commit connection, `add_column` now raises a clear error before it sends anything, because NPS refuses that statement inside a transaction.

**Statistics are right.** `mad()` measured from the absolute mean: for a negative mean we got 7.75 where the answer is 2.125. Uploads no longer turn `C:\temp` into `C:'temp`, `describe()` works on small tables, and `min()` and `max()` work on text columns. `with IdaDataBase(...) as idadb:` now closes the connection at the end of the block. In `nzpyida` every `with` block raised `TypeError`.

**Current libraries and least-privilege users.** pandas 3 uploads work, where text and date columns used to become `DOUBLE`. A user with no right on the system table that `nzpyida` probed can now connect.

## What we tested

All three test folders are public: [`smartwire-go`](../../smartwire-drivers/smartwire-go), [`smartwire-sqlalchemy/test`](../../smartwire-drivers/smartwire-sqlalchemy/test) and [`smartwire-pyida/test`](../../smartwire-drivers/smartwire-pyida/test). Offline tests run in CI on each change and need no appliance. Live tests run on NPS 7.2 and NPS 11.2.

### Go

The driver package has 252 test functions, and `go test ./...` runs them. The live ones skip with a printed reason when no appliance is set, so a green run never hides a test that did not run. CI also runs `go vet`, checks `gofmt`, and builds for Linux, macOS and Windows.

**Security.** One quote-aware pass over the statement decides what is a placeholder and what is a comment, a string or a quoted identifier (`param_lexer_test.go`). The TLS tests cover the TLS 1.2 minimum, the `sslmode` and `securityLevel` checks that run before a socket opens, a "no TLS" answer and the forward-secrecy warning (`tls_floor_179_test.go`, `sslmode_226_test.go`, `tls_n_reply_test.go`, `forward_secrecy_134_test.go`). The live TLS run on both generations includes the cases that must fail: no certificate, and the wrong certificate ([`go-tls-verify.log`](../../packaging/proof/transcripts/go-tls-verify.log)). The log never holds the password, the salt or the digest (`no_secret_log_test.go`). Truncated messages, huge field counts and huge field sizes from the server end in an error (`malformed_message_test.go`). With `localdatadir` set, a load or unload through a symbolic link or a hard link is refused (`extab_nofollow_test.go`). The live run on both generations refuses a path outside the directory, a sibling directory with the same prefix and a `..` path ([`go-exttab-containment.log`](../../packaging/proof/transcripts/go-exttab-containment.log)).

**Stability and the NPS 7.2 restart.** A close during a query sends the cancel and reads the answer to its end, and a cancel that gets lost is sent again (`cancel_lost_188_test.go`). The live cancel and transaction tests run on both appliances (`cancel_live_182_test.go`, `tx_live_152_test.go`).

**Memory.** `rows.Next()` reads from the socket as you go. In our sweep on NPS 11.2, a read of 1,000,000 rows peaked at 32 MB of resident memory (issue #816).

**Data types and encodings.** The differential test sends one set of edge values through the Go, Python and JDBC drivers and compares each value with the SQL literal that created it: the integer types, NUMERIC up to 38 digits, REAL, DOUBLE PRECISION, BOOLEAN, CHAR, VARCHAR, NCHAR, NVARCHAR, DATE, TIME, TIME WITH TIME ZONE, TIMESTAMP, INTERVAL and VARBINARY. `charenc_946_test.go` checks each spelling of `char_varchar_encoding`, that NCHAR and NVARCHAR are left alone, and that invalid UTF-8 is an error.

**Load and unload.** An unload does not replace an existing file, and a failed unload removes the file it created (`unload_exclusive_656_test.go`, `unload_cleanup_862_test.go`). A bad load file is an error that leaves the session usable (`extab_292_test.go`).

### SQLAlchemy

CI runs 20 offline test files, and 14 live scripts run against the appliances. They cover transactions through the pool (`transactions_157_test.py`), reflection of columns, table names and NPS table options (`reflection_339_test.py`, `reflection_432_live.py`, `table_options_500_test.py`), the DDL that each SQLAlchemy type renders (`types_ddl_433_test.py`, `types_433_live.py`), DECIMAL binds and INTERVAL reads, Alembic migrations (`alembic_497_test.py`, `alembic_497_live.py`), reserved words, and the skipped `CREATE INDEX`. In the same NPS 11.2 sweep, a streamed read of 1,000,000 rows with `stream_results=True` peaked at 47 MB.

### pyida

CI runs the offline tests twice, on pandas 3 and on pandas 2, because the two versions type text and dates differently. The injection tests send hostile values and identifiers through `train_test_split`, the analytics parameter maps and `tapply` (`parameter_injection_60_test.py`, `parameter_injection_70_test.py`, `tapply_quoting_94_test.py`), and `identifier_lint_test.py` fails the build if a raw quote comes back into the source. The INZA analytics ran live on NPS 7.2 only, because our NPS 11.2 system has no INZA installed.

The overview for all drivers is in [What we tested](../what-we-tested.md).

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
