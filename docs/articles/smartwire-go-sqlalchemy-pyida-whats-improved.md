# SmartWire Go, SQLAlchemy and pyida: what is greatly improved over IBM's drivers

IBM publishes three more Netezza libraries as open source: `nzgo` for Go, `nzalchemy` for SQLAlchemy and `nzpyida` for in-database analytics. We forked all three and tested them on NPS 7.2 and NPS 11.2. Here is what changed in each, in the order of what hurts most when it goes wrong.

## SmartWire Go, compared with nzgo

**It builds.** Pristine `nzgo` master does not pass `go build`: `go.mod` lists no requirements, and a sub-package calls functions that are not exported. `go vet` failed, which blocked `go test` for the whole package. SmartWire Go builds and tests cleanly.

**Parameters cannot break out of the statement.** `nzgo` placed strings into SQL with no escaping, so `O'Brien` broke the query and a crafted value ran as SQL. A value that contained `?` could also capture the next placeholder. SmartWire Go substitutes in one quote-aware pass, doubles quotes and hex-encodes byte values. A wrong number of arguments is an error.

**Wrong data is gone.** CHAR and VARCHAR values come back as LATIN9 text and no longer as invalid UTF-8, so `€`, `Š` and `ž` survive. Scale-0 NUMERIC values lose a stray trailing NUL byte, a fraction of 0.000123 s is no longer reported as 0.123 s, and `NCHAR(5)` holding "ab" is no longer padded with 18 spaces.

**Real TLS, real cancel.** In `nzgo`, `sslmode=require` had no effect on the TLS request, and with no `securityLevel` the session ran in cleartext although you wrote `require`. Now `require` asks for TLS and refuses a "no" answer. The driver rejects unknown keys and contradictory settings before it opens a socket. Cancel also works: `nzgo` threw away the key that the server sends at login, so its cancel request never stopped a query. Both were tested live on both appliances, and the cancel keeps NPS 7.2 online.

**Transactions tell the truth.** After a server-side failure, `commit` raises an error. `sql.TxOptions{ReadOnly: true}` now gives a read-only transaction. Before, it gave a writable one with no error. Server errors carry an SQLSTATE, so `errors.As` tells a missing table from a unique violation without parsing English text.

**It runs where you deploy.** The driver no longer panics on every connection when the process user has no passwd entry, which is the normal case in OpenShift and scratch images. The default port is 5480. Logging is off by default and never writes the password.

## SmartWire SQLAlchemy, compared with nzalchemy

**SQLAlchemy 2.0 works.** `nzalchemy` used calls that SQLAlchemy 2.0 removed, and `has_table` crashed. SmartWire SQLAlchemy runs on 2.0.51 and 1.4.54.

**Transactions are real**, because the driver underneath is fixed. `nzalchemy` also sent `BEGIN` on every pool checkout and dropped the autocommit setting.

**Kerberos works.** The option passes through to the SmartWire Python driver.

**Typed results are correct.** Every typed fetch of a date, time or float numeric column raised `AttributeError`. After that was fixed, fractions were still read as digits and not microseconds. We fixed both.

**pandas and ORM models work.** `to_sql` and models with `index=True` failed, because NPS has no indexes and the dialect sent `CREATE INDEX`. The dialect now skips it and logs a warning. `String` columns with no length render with a length, and 54 extra reserved words are quoted, so a column called `rows` or `first` no longer breaks `CREATE TABLE`. It also no longer writes `nzalchemy.log` into your working directory when you import it.

## SmartWire pyida, compared with nzpyida

**SQL injection is closed.** In our live tests on NPS 7.2, a filter value of `nobody') OR ('1'='1` returned every row of a table, and a crafted `id` passed to `train_test_split` dropped one. Every value and every identifier now goes through one quoting function each, and a test fails the build if raw quotes return. On the JDBC path, credentials go to the driver as properties and no longer into the URL.

**Your transaction stays yours.** In `nzpyida`, `add_column()` and `train_test_split()` committed your open transaction, and after `reconnect()` autocommit silently came back. On a manual-commit connection, `add_column` now raises a clear error before it sends anything, because NPS refuses that statement inside a transaction.

**Statistics are right.** `mad()` measured from the absolute mean: for a negative mean we got 7.75 where the answer is 2.125. Uploads no longer turn `C:\temp` into `C:'temp`, `describe()` works on small tables, and `min()` and `max()` work on text columns.

**Current libraries and least-privilege users.** pandas 3 uploads work, where text and date columns used to become `DOUBLE`. A user with no right on the system table that `nzpyida` probed can now connect.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
