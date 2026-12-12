# smartwire-go — Smart Associates build of IBM/nzgo (`12.0.12+smart.15`)

Fork of [IBM/nzgo](https://github.com/IBM/nzgo), based on master commit 8c25d58 (= tag v12.0.12, 15 Apr 2026)
(the Netezza driver for Go's `database/sql`) with the fixes IBM never
shipped. Same engineering pass we gave our nzpy and nzalchemy forks,
verified live on NPS 7.2.1.11 and NPS 11.2.1.10.

## What's fixed

**Parameterised queries on NPS 7.x (`?` placeholders).** `prepareTo`
sent `<query> ANALYZE` to fetch the row description first; NPS < 11
rejects that from a golang client (`ANALYZE is supported only with ODBC,
JDBC, OLE-DB Prepared Statements` — the same compiled client-type gating
our nzpy fork hit), so **every parameterised query failed on NPS 7**. We
probe the appliance major version once per connection (cached, from
`_v_system_info`) and skip the describe on NPS < 11; execution supplies
the row description via `simpleQuery` anyway. Works on both generations.

**SQL-injection-grade parameter escaping.** Interpolation was
`fmt.Sprintf("'%s'", arg)` with **no escaping** — a value like `O'Brien`
produced broken SQL and was a textbook injection vector, and `nil`, `bool`
and `time.Time` all errored with "unknown type of parameter". Now single
quotes are doubled (backslashes stay literal — verified against NPS 7.2
and 11.2), and nil/bool/time render correctly.

**Quoted-identifier corruption.** `prepareTo` did
`query = strings.ToLower(query)` on the **whole** statement, so
`"MyTable"` became `"mytable"` → "relation does not exist" for any
parameterised query touching a double-quoted identifier. We now lowercase
only a throwaway copy used for the `select` prefix check; the executed SQL
keeps its case.

**Wrong row description on the fixed path.** `query()` discarded the rows
execution produced and re-wrapped with `st.rowsHeader` (empty once the
describe is skipped) → "expected 0 destination arguments in Scan". It now
returns the rows `execQuery` actually produced.

**LATIN9 character corruption (CHAR / VARCHAR).** Netezza stores
CHAR/VARCHAR as LATIN9 (ISO 8859-15) and sends those bytes on the wire
even with `nz_encoding=utf8`; the dbos-tuple decoder did `string(bytes)`,
so `€ Š ž œ Ÿ` and accented Latin came back as invalid UTF-8. We decode
CHAR/VARCHAR via a dependency-free LATIN9 table; NCHAR/NVARCHAR/TEXT/JSON
are UTF-8 and untouched. Full multilingual round-trip (Cyrillic, Arabic,
Hebrew, Chinese simplified + traditional, Japanese, Korean, Danish æøå,
emoji via NVARCHAR; €/Š/ž/œ/Ÿ + accented Latin via VARCHAR) verified
byte-exact on both generations.

**Container nil-pointer panic (arbitrary UID).** Two connect-time sites
did `username, _ := user.Current()` then dereferenced `username.Username`
— `user.Current()` returns `nil, err` in a passwd-less container
(OpenShift/scratch, no cgo), so **every connection panicked**. Both now
use the guarded `userCurrent()` (`$USER` fallback, then `"unknown"`).

## External tables on NPS 7.x — now supported (smart.2)

> **Since `smart.6` the driver announces client type ODBC (2)** (#11), and
> `REMOTESOURCE` becomes `odbc` on every generation, with no version probe.
> The per-generation rule below applies only with `NZGO_CLIENT_TYPE=golang`.

`REMOTESOURCE 'golang'` is unknown to NPS 7's compiled option parser, but
NPS 7 serves the standard external-table data channel — which this driver
already speaks — under the `'odbc'` literal. `adaptRemoteSource` rewrites
the literal per NPS generation ('odbc' on NPS < 11, 'golang' on 11+),
gated on the appliance version probed at connect. Write `REMOTESOURCE
'golang'` as the docs show; the driver adapts. Full unload + reload
round-trip verified on NPS 7.2.1.11 and NPS 11.2.1.10 with charset intact.

## Performance

The interpolation and version-probe changes add no measurable overhead
(the probe is one cached query per connection; escaping is a single
string pass). 200 parameterised queries run in ~4s over the lab WAN on
both generations — network-bound, unchanged from stock.

## Usage

The wire-level client version string ("Release 12.0.5.0") is deliberately
unchanged (the server parses it and requires the `Release X.Y` form). The
fork build is identified by `smartwire.SmartVersion`.

```go
import ( "database/sql"; _ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12" )
db, _ := sql.Open("smartwire", "host=HOST port=5480 user=U password=P dbname=DB sslmode=disable")
```

Consume it with `go get` (from the first release tag), a Go module `replace` directive pointing at this tree, or
vendor it. The module path is `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12` — the
path of this folder in the GitHub repository, never upstream's (which also sidesteps upstream's
phantom v13/v14 tags without go.mod that break `go get`, IBM #57).

## Verified E2E (July 2026)

NPS 7.2.1.11 (the NPS 7.2 lab appliance) and NPS 11.2.1.10 (the NPS 11.2 lab appliance): connect, plain + `?`
parameterised queries, injection-safe escaping (`O'Brien`), nil/bool,
quoted identifiers, NVARCHAR + VARCHAR multilingual round-trip, and
external-table unload + reload round-trip — all on BOTH generations.

## smart.3 (July 2026) — rebased onto IBM master v12.0.12

The fork previously sat on `abhishekjog/nzgo` (a personal fork of IBM
master @ Oct 2024 whose only extra commit renamed the go.mod module path
into his namespace). Rebased our three commits onto IBM/nzgo master
8c25d58 (= v12.0.12), which at the time restored upstream's own
`module github.com/IBM/nzgo/v12` path (since renamed — see smart.4)
and picks up IBM's VECTOR type support, the `sslmode=disable` removal,
hard-fail on TLS-context init errors, and dead-code deletion. `go.sum` +
a `require` section were added — upstream declares none, so pristine IBM
master does not even `go build` (conn.go imports golang-jwt/jwt/v5 that
go.mod never mentions) until `go mod tidy`; the hstore subpackage is
also broken upstream (references the main package's elog without
importing anything). Both are pre-existing IBM defects; the go.mod one was
fixed in smart.3, the hstore one in smart.4 below.

Upstream bug audit (24 Jul 2026): every IBM release tag — v11.0.0,
v11.1.0, v12.0.1, v12.0.3, v12.0.5–v12.0.12 — and current master still
carry ALL the defects this fork fixes: the unconditional `ANALYZE`
describe (parameterised queries fail on NPS 7), unescaped `Sprintf('%s')`
parameter interpolation (SQL injection; O'Brien breaks), whole-statement
`strings.ToLower` (quoted-identifier corruption), the unguarded
`user.Current()` dereference (panic on every connection in arbitrary-UID
containers), no LATIN9 CHAR/VARCHAR decode (mojibake for €/Š/ž/œ/Ÿ and
accented Latin), and no REMOTESOURCE adaptation (external tables fail on
NPS 7 for golang clients).

## smart.4 (September 2026) — the module builds and the suite is honest

Four defects that made `go build ./...`, `go vet ./...` and `go test ./...`
all unusable. Every one is upstream's, present in IBM master and every
release tag; none changes wire behaviour.

- **`hstore/hstore.go` did not compile at all**, so `go build ./...` failed
  for the whole module. It called `elog`, `chopPath` and `funName`, which are
  *unexported* members of the parent `nzgo` package and unreachable from a
  subpackage. The three call sites raised ordinary caller-facing errors, not
  driver-lifecycle events, so they now return errors directly (`hQuote` names
  the offending type; `Value` passes its `hQuote` error through unwrapped).
- **`logger.go` — `Fatalln` returned a useless error.** `fmt.Errorf("", args...)`
  rendered every such error as `%!(EXTRA …)`, discarding the caller's reason
  entirely. Now `fmt.Errorf("%s", fmt.Sprint(args...))` — `Sprint`, not
  `Sprintln`, because an error string must not carry a trailing newline. This
  was also a `go vet` failure, which by itself blocked `go test` for the
  entire package.
- **Nine unreachable statements** in `conn.go` and `encode.go` — stray `break`
  after `return` inside a `case`, and dead trailing returns after switches
  where every branch returns. C-transliteration residue. All `go vet`
  failures, so `go vet ./...` and `go test ./...` could not pass. Removed;
  `go vet ./...` is now clean.
- **`testInterfaces_test.go` reported green while testing nothing.** Its
  connection string was a hardcoded const of *empty* keys
  (`"user= port= password= …"`), meant to be edited in place before running.
  Offline that gave the worst of both worlds: the four tests that check their
  errors failed (`TestRows_Next` with a nil-pointer panic that aborted the
  binary and destroyed every later result), while ~20 others — which discard
  errors, or report them with `fmt.Println` instead of `t.Fatal` — reported
  PASS having connected to nothing. The connection now comes from
  `SMARTWIRE_TEST_HOSTS` (the programme-wide convention; nothing hardcoded,
  no lab identifier or credential committed), all 24 tests `t.Skip` with a
  reason when it is unset, and the six `panic(err)` sites are `t.Fatal(err)`
  so one unreachable appliance no longer hides the rest. The composed string
  sets `logLevel=OFF`: nzgo writes its log into the process CWD, and the old
  malformed `"additionalLogFile= "` token made `go test` drop files literally
  named `additionalLogFile=nzgolang_nz<pid>.log` into the source tree.
  See TESTS.md.

Also in smart.4 — the naming change: everything identity-bearing is now
Smart Associates', because neither upstream licence grants any right to
upstream's names. Module path `github.com/IBM/nzgo/v12` →
`github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12`; registered database/sql driver name
`"nzgo"` → `"smartwire"`; Go package identifier `package nzgo` → `package
smartwire`; source directory `nzgo-src/` → `driver-src/`; the log file the
driver writes is now `smartwire_go_<pid>.log` (was `nzgolang_nz<pid>.log`). BREAKING for
existing consumers — two lines change, see the migration note in
`../README.md`. The wire-level client version value is untouched (the server
parses it).

Also in smart.4: `gofmt -w` over the seven upstream files it had never been
run on (array.go, doc.go, notify.go, ssl.go, ssl_permissions.go,
ssl_windows.go, user_posix.go), so `gofmt -l` is now empty for the whole
module. Comment reflow to the Go 1.19 doc-comment rules plus the modern
`//go:build` constraint line alongside each legacy `// +build`; no behaviour
change, and cross-compilation for linux/darwin/windows was re-checked to
confirm the build tags still constrain as before.

Verified: `go build ./...` clean, `go vet ./...` clean, `go test ./...` clean
(24 documented skips), and — negative control — with `SMARTWIRE_TEST_HOSTS`
pointing at a refused port the suite runs and fails with the real dial error
instead of skipping.

## smart.5 (September 2026) — decode correctness + security hardening

From the full technical + security review of 2026-09. Every fix is covered by
the new offline suite (offline_regression_test.go) or verified by probe:

- **NUMERIC(p,0) values decoded with a trailing NUL byte** ("123\x00"): the
  scale-0 branch of get_str_from_var copied the terminator — the same
  off-by-one fixed earlier in the fractional branch, missed here.
- **Timestamp fractions were corrupted** for any value below 0.1s:
  nanoseconds were printed with %02d, so 12:00:00.000123 rendered as
  .123000 (1000x off). Now microseconds, %06d, trailing zeros trimmed —
  matching the C reference and the other ports.
- **nzInterpolate rewritten as a single quote-aware pass**: the old
  strings.Replace loop re-scanned substituted text, so a bound value
  containing '?' swallowed the next placeholder and planted the next value
  inside the first one's quotes (corrupt SQL / second-order injection), and
  '?' inside SQL string literals was substituted. Arity is now checked.
- **[]byte parameters hex-encoded** (were printed raw inside X'...': a 0x27
  byte closed the literal — injection-shaped; any binary was invalid SQL).
- **VARFIXEDCHAR is LATIN9-decoded** (was raw bytes → invalid UTF-8 for any
  non-ASCII); **NCHAR pads in characters, not bytes** (NCHAR(5) holding "ab"
  came back with 18 trailing spaces instead of 3).
- **security_level=3 fails closed** when the server (or an on-path attacker)
  answers 'N' to the cleartext TLS negotiation.
- **Logging is opt-in** (default OFF, was INFO — which wrote every SQL
  statement to a file in the process CWD), the per-connection log fd leak is
  closed, and the password is never logged at any level (DEBUG used to write
  it in cleartext).

## smart.6 (November 2026) — the driver announces ODBC (#11)

- **The driver announces client type ODBC (2), not GOLANG (12).** NPS 7.x
  does not know type 12. It lists a Go session as `unknown`, and
  `DROP SESSION` and `nzsession abort` refuse it with `invalid client type`,
  so nobody can end a hung Go session. A session now shows as `sql-odbc`:
  change any monitoring that filters sessions by the type `sql-golang` or
  `unknown`. `NZGO_CLIENT_TYPE=golang` (or `12`) restores the old
  announcement. The driver reads it once, at package load; an unknown value
  prints a warning to stderr and the driver announces ODBC. The variable
  `AnnouncedClientType` holds the value; an open connection keeps the type
  that it announced.
- **`REMOTESOURCE` becomes `odbc` on every generation** for an ODBC session,
  with no version probe. Both generations refuse `golang` and `jdbc` from an
  ODBC session. The rewrite now also covers a value with no quotes
  (`REMOTESOURCE GOLANG`), and only a statement with the keyword `EXTERNAL`
  is rewritten.
- **The `<select> ANALYZE` describe runs on every generation** for an ODBC
  session. A GOLANG session still skips it on NPS < 11.
- **The describe drops a trailing `;`.** `SELECT ?;` failed with a syntax
  error at `ANALYZE` (on NPS 11 already before this release).
- **An external table statement with a parameter sends no describe.** The
  describe got an unexpected `N` and broke the connection; on NPS 7 the
  statement hung. Its rows come from execution, as for any statement.
- Offline tests: `client_type_test.go`. The live test
  `test/live_e2e_manual.go` now checks the session type, an abort from a
  second session, a parameterised SELECT and an external table round trip,
  and reads the login from `SMARTWIRE_TEST_USER` and
  `SMARTWIRE_TEST_PASSWORD`.

Verified live on one NPS 7.2 appliance and one NPS 11.2 system, in both
modes. Default: session type `sql-odbc` on both; `DROP SESSION` ends the
session and the victim fails at once; external table unload with
`'golang'` and load with `golang`; parameterised SELECT.
`NZGO_CLIENT_TYPE=golang`: NPS 7.2 lists the session as `unknown` and
refuses `DROP SESSION` with `invalid client type`; NPS 11.2 aborts it.

## smart.7 (November 2026) — a load from a missing client file (#29)

- **A load from a client file that does not open fails at once.** The
  driver returned without an answer, and the server waited for data: the
  statement hung, and a context deadline did not end it. The driver now
  sends `EXTAB_SOCK_ERROR` with the message and the object (int16 lengths),
  returns the file error, and marks the connection bad, because the server
  ends that session; `database/sql` then opens a new one.

Verified live on NPS 7.2 and 11.2, both client types: the error in about
0.1 s, and the next query on the same `*sql.DB` works.

## smart.8 (November 2026) — security fixes from audit run 1 (#39, #41, #45)

- #39: with `sslmode=verify-ca`, `sslmode=verify-full` or `sslrootcert` set, a cleartext 'N' reply to the TLS request is fatal.
- #41: a server message length below 4 or above 256 MiB returns an error and marks the connection bad. Before, it caused a runtime panic or a large up-front allocation.
- #45: DEBUG logging no longer writes the password message, the salt or the MD5/SHA256 digests.

## Unreleased (0.2.9) — security settings (#226)

- **sslmode=require gives TLS.** The driver sent securityLevel 0 (prefer unsecured, the default), so NPS answered 'N' and the session was cleartext. Now `sslmode=require`, `verify-ca` and `verify-full` (and `sslrootcert`) ask for level 2 when `securityLevel` is absent or 0, and a 'N' answer is an error before any login data. **Behaviour change:** a server with no TLS 1.2 now refuses a DSN with `sslmode=require`; before, it connected in cleartext. With no `sslmode`, or `sslmode=disable`, nothing changes.
- **Wrong settings fail before the dial.** An unknown key (key names are case sensitive: `securitylevel` and `sslmod` are refused, with a hint), an `sslmode` other than disable, require, verify-ca or verify-full, a `securityLevel` other than 0 to 3, and a contradiction (`sslmode=require` with `securityLevel=1`; `sslmode=disable` with level 2 or 3, `require_forward_secrecy=true` or `sslrootcert`) give an error that names the key and the allowed values. Before, they connected in cleartext.
- **PGSSLMODE.** The driver reads `PGSSLMODE` from the environment, and the same check applies. The libpq values `prefer` and `allow` are refused (before, the driver ignored them). To fix it, unset `PGSSLMODE` for the Go process, set it to `require` or `disable`, or put `sslmode=` in the DSN, which wins over the environment.
- **sslrootcert must exist.** An `sslrootcert` that names a missing file is an error before the dial, for every sslmode except `disable`. Before, with no sslmode or `sslmode=require`, the driver removed the key and used TLS with no verification (as IBM nzgo does).
- **Unquoted password with a space.** When the word after `password=value` is not a valid key, the error names both causes (a misspelled key, or a password with a space that must be quoted) and does not show the word, because it can be a part of the password. It gives no "did you mean" hint there, because a hint computed from the word would tell how close a password fragment is to a key name (#284). In the URL form a password cannot hold a bare space, so there the cause is a misspelled key.
- **securityLevel** with spaces (`securityLevel=' 3'`) is trimmed once; every check reads the same value.
- A refused 'N' answer, and a failed startup, now close the socket at once.
- **additionalLogPath** (the key that doc.go documents) is now an alias of `additionalLogFile`; before, it did nothing.
- **COMMIT ignored (#282).** NPS 7.2 and 11.2 answer the COMMIT of a transaction that the server aborted with the tag COMMIT and the notice "transaction is aborted, COMMIT ignored; now accepting queries", and roll back. `Tx.Commit` and `COMMIT`, `COMMIT WORK` or `END` as SQL text now return a `*smartwire.Error` with `Code` `40000` ("rolled back, not committed") that keeps the notice text. The match is case-insensitive, and each COMMIT of a multi-statement text is checked with the notices of its own statement. Before, the driver returned success when it had not seen the failure.
- **COMMIT answered with ROLLBACK (#250).** When the server answers a COMMIT with the tag ROLLBACK, `Tx.Commit` and `COMMIT`, `COMMIT WORK` or `END` as SQL text return a `*smartwire.Error` with `Code` `40000` ("rolled back, not committed"); the connection stays usable. Before, the SQL text returned success and `Tx.Commit` returned a generic error and closed the connection. `END` in a failed transaction now sends ROLLBACK and returns `40000`, as `COMMIT` does. A connection lost during COMMIT still returns the I/O error and never claims a rollback: the outcome is not known.
- **Column length, precision and scale on NPS 7.2 (#312).** The typmod header is 16 on NPS 11.2 and 12 on NPS 7.2; the driver used 16 always, so `ColumnTypeLength` and `ColumnTypePrecisionScale` were wrong on 7.2. The driver now measures the header for each session (`SELECT CAST('' AS VARCHAR(1))`, typmod minus 1). When the probe fails, the values are not reported.
- **TCP keepalive on by default (#257).** NPS sends no signal when a connection dies, so a dead peer showed only at the next statement. The driver now sets keepalive with idle 60 s, interval 15 s, count 4 (a dead peer is found in about 2 minutes). Keys: `tcp_keepalive` (false turns it off), `tcp_keepalive_idle`, `tcp_keepalive_interval`, `tcp_keepalive_count`. Linux and macOS set all three timings; Windows sets them on Windows 10 1709 and later; another platform keeps the operating system timing (logged). A lost connection reports a closed connection; a COMMIT in flight reports an unknown outcome.
- **Failed local-file load keeps the session (#292).** The driver sends the fixed 12-byte EXTAB_ERROR frame, reads the answer to 'Z', keeps the connection, and the error holds the local reason and the server text. A read error in the middle of the file now fails the load; before, it ended the load like the end of the file.
- **NCHAR keeps its width (#376).** The server strips the trailing blanks of NCHAR on the wire, and the DBOS size of NCHAR(n) is n characters. The driver now pads to n characters, as for CHAR. Before, it padded to n/4: an empty NCHAR(4) gave `' '` and `'ab'` gave `'ab'`.
- **Dates, TIMETZ and Go types (#374).** **Behaviour change:** DATE and TIMESTAMP text has a 4-digit year and ` BC` after a BC value (`0001-01-01`, `0044-03-15 BC`); before, `01-01-01` and `-43-03-15`. TIMETZ text is always `HH:MM:SS[.ffffff]+HH:MM`; before, a zone of +00:00 gave no offset, zero seconds were dropped (`00:00-08`) and whole-hour zones had no minutes. **Behaviour change (release notes):** BOOLEAN now returns a Go `bool` (before, `uint8` 1 or 0), and INTEGER, SMALLINT and BYTEINT return `int64` (before, `int32`, `int16`, `int8`), the database/sql convention. A `Scan` into a sized integer or `*bool` still works; a type switch on the old types must change.
- **Silent wrong values (#374).** **Behaviour change:** `DOUBLE PRECISION` now returns a `float64` with all 17 digits; before, it returned a string with 15 digits (`1.79769313486232e+308`). A `Scan` into `*string` still works and gives the full value. `TIME` now keeps its microseconds (`23:59:59.999999`; before, `23:59:59`). **Behaviour change:** `VARBINARY` now returns `[]byte`; before, it returned a `string`. A CHAR or VARCHAR value in a text row (for example `SELECT CAST(? AS VARCHAR(50))` with `'€'`) now decodes as UTF-8, the session encoding; before, the driver decoded it as LATIN9 and gave `â\x82¬` for `€`. Table columns in DBOS rows still decode as LATIN9.
- **Read-only transactions (#429).** **Behaviour change:** `BeginTx` with `ReadOnly: true` now sends `SET TRANSACTION READ ONLY` after `BEGIN`, and the server refuses each write with "transaction is read only". Before, the driver built the mode and dropped it, so the transaction could write and commit. If the server refuses the `SET`, `BeginTx` rolls back and returns an error. NPS has no isolation clause and runs every transaction as SERIALIZABLE: the driver accepts the four ANSI levels and the default, and each gives SERIALIZABLE.
- **No password in DSN errors (#527, #509).** A malformed `postgres://` URL (a bad port, a bad `%` escape) gives an error that names the fault class only; before, the error held the whole URL with the password. A URL with another scheme (`netezza://...`) gives "a URL must start with postgres:// or postgresql://" and does not show the text. An `sslmode` or `securityLevel` value that is not a plain word is not shown. **Behaviour change:** an empty value followed by a space (`sslmode= password=x`, for example from an empty variable) is now empty, and the next `key=value` word is the next key. Before, as in libpq, the value was `password=x`: the password was not sent and the error showed it. `host = h` (spaces around `=`) still works.
- **No crash on a malformed DSN (#525).** A DSN with a syntax fault (`host=x port`, an unterminated quote, a trailing backslash) as the first use of the driver crashed the process with a nil pointer panic. It now returns the error. The package loggers start as discard loggers.
- **Dropped idle session in a pool (#526).** The driver now implements `driver.SessionResetter`. Before database/sql reuses a pooled connection, the driver peeks at the socket (no read). A closed socket, or data on an idle session (NPS sends a FATAL "terminated by an administrator" message and closes), gives `driver.ErrBadConn`, and database/sql opens a new connection before any byte of the statement goes out. Before, the first statement failed with "malformed server message". A connection that closes during a statement now says "the server closed the connection" and keeps `io.EOF` (`errors.Is`); the statement is not retried. Linux, macOS and the BSDs only; on Windows the check is a no-op.
- **RowsAffected of a multi-statement Exec (#530).** **Behaviour change:** `RowsAffected` is now the total of the INSERT, UPDATE and DELETE statements of the text (3 one-row inserts give 3; `UPDATE` of 4 rows then `DELETE` of 2 rows gives 6). When the text has none of them, it is the count of the last statement, as before (a single SELECT keeps its count, DDL gives 0). Before, it was always the count of the last statement (as in IBM nzgo and lib/pq), so `delete ...; select 1` gave 0. Note: the Python driver `cursor.rowcount` still reports the last statement.
- **Clear login and DSN errors (#531).** Auth code 1 or 2 (Kerberos) now gives "the server asks for Kerberos login ..., which the smartwire Go driver does not support"; NPS sends the same request for a user that does not exist, and the text says so. Before: "Unknown authentication response: 2". `port` (1 to 65535), `connect_timeout` (0 or more) and `extra_float_digits` (-15 to 3) are checked before the dial, and the error names the key. Before, a negative `connect_timeout` gave "i/o timeout" at once. An empty `sslmode=` or `securityLevel=` means the default. `timezone` and other runtime parameters go to the server as is: NPS uses UTC for a zone that it does not know, with no error.
- **One Go type per column type (#428).** **Behaviour change:** a table column (the DBOS row path) now gives the same Go type as an expression (the text row path), and `ColumnTypeScanType` names that type. DATE, TIMESTAMP, TIME and TIMETZ give `time.Time`, so `Scan` into `time.Time` and `sql.NullTime` works; before, a table column gave a `string` and that `Scan` failed. NVARCHAR gives `string` (before, `[]byte` from a table). FLOAT4 gives `float64` (before, `float32` from a table). NUMERIC gives `string` (before, `[]byte` from an expression). BYTEINT gives `int64` (before, `[]byte` from an expression). `ScanType` now says `int64` for INT2 and INT4, `float64` for FLOAT4 and FLOAT8, and `string` for CHAR, NCHAR, NVARCHAR and NUMERIC. A `Scan` into `*string` still works for every type; a type switch on the old types must change.
- **BC dates (#428).** A BC DATE or TIMESTAMP is a `time.Time` with the astronomical year: 1 BC is year 0 and 44 BC is year -43, so `t.Year()` is `1 - year` for a BC year. This keeps the exact day, and Go arithmetic on it is correct. #374 gave the text `0044-03-15 BC` for a table column; that text is gone. To show a BC date as NPS does, write `1 - t.Year()` and " BC" when `t.Year() <= 0`, or cast the column to VARCHAR in the SQL. DATE, TIMESTAMP and TIME are in a fixed UTC zone; TIMETZ is in a fixed zone with the stored offset, on 0000-01-01.
- **BC TIMESTAMP text (#428).** NPS drops ":00" seconds in the text of a BC TIMESTAMP (`0044-03-15 12:30 BC`). The text row parser required the seconds and failed; it now accepts the value.
- **Nullable (#428).** `ColumnType.Nullable()` still returns `ok=false`. The server sends no per-column nullability: the row description has none, and the DBOS descriptor has one flag for the whole table.

## Unreleased — CHAR and VARCHAR encoding (#946)

- **CHAR and VARCHAR encoding (#946).** The new connection key `char_varchar_encoding` selects the decode of `CHAR`, `VARCHAR` and `VARFIXEDCHAR` table columns (DBOS rows): `latin9` (the default, ISO 8859-15), `latin1` (ISO 8859-1) or `utf8`. The spellings are the same as in the Python driver, and case is ignored. An unknown value fails in `NewConnector` and in `Connector.Connect`, before any network I/O. Under `utf8`, bytes that are not valid UTF-8 give an error from `rows.Next` that names the column; the driver reads the whole row, so the connection stays usable. A discarded row (`rows.Close`) gives no error. `NCHAR`, `NVARCHAR` and `JSON` stay UTF-8. A text row carries the session encoding (UTF-8), and the key does not apply to it.

## Unreleased — Kerberos, session settings, batch (#979) and strict UTF-8 (#999)

- **Catalog and DDL (#1012).** The new package `catalog` lists databases, schemas, tables, views, columns, procedures, synonyms, sequences and keys, and returns the `CREATE` text of a table, a view, a procedure, a synonym and a sequence. It reads every query and DDL rule from its copy of the shared file `catalog-queries.json`. A failed read is an error, never an empty list.
- **JSON decode (#1063).** **Behaviour change:** a `JSON`, `JSONB` or `JSONPATH` value decodes as UTF-8, and as LATIN9 when its bytes are not valid UTF-8. NPS sends such a value in LATIN9 when all its characters exist in LATIN9. Before, the strict UTF-8 decode of #999 refused such a value with SQLSTATE 22021. The new connection key `json_encoding` (`auto`, `utf8`, `latin9`) forces one decode.
- **Go 1.25 floor.** **Behaviour change:** `go.mod` says `go 1.25.0`, and the module needs `golang.org/x/crypto` v0.55.0, `golang.org/x/net` v0.58.0 and `golang.org/x/sys` v0.47.0. Before, it said `go 1.21`, and the fixed versions of those modules could not be used. An application on Go 1.21 to 1.24 stays on v12.1.0.
- **Error text with a percent sign.** The internal logger call `Fatalf` got the error text as its format string in 98 places, so a server message with `%` came out damaged (for example `%!d(MISSING)`). The calls now pass the text as a value.
- **Late cancel bounds (#979).** A cancel that the driver holds while the caller reads buffered rows goes out at the latest 30 s after the timeout. After the cancel, `Next` reads the rest of the answer and returns SQLSTATE 57014. A cancel that reaches an idle transaction makes NPS abort it: the driver reads that late error before the next statement, which fails with 57014; `COMMIT` fails with 40000. The connection stays open.
- **Strict UTF-8 (#999).** `NCHAR`, `NVARCHAR`, `JSON`, `JSONB` and `JSONPATH` values of a table row, and every text value of an expression row, must be valid UTF-8. Before, the driver converted the bytes with no check, and invalid bytes reached the caller in silence. Now `rows.Next` returns a `*smartwire.Error` with SQLSTATE `22021` that names the column and the first bad byte; `errors.Is(err, ...)` still sees the cause. The `char_varchar_encoding=utf8` error of #946 has SQLSTATE `22021` now too. The driver reads the server answer to its end before it returns the error, so the connection stays usable. A server error in the rest of the answer wins. The decode error does not fail an open transaction: the next statement and `COMMIT` work. Rows that the caller never fetched (discarded by `rows.Close`) are not decoded and give no error.
- **Batch API (#979).** `smartwire.ExecBatch(ctx, conn, query, sets)` runs one `INSERT`, `UPDATE` or `DELETE` statement for many parameter sets. Before, database/sql gave one `Exec` per set: one round trip and, in autocommit mode, one commit per set. The driver joins up to 1000 sets (256 KB of text) into one simple query, and opens one transaction for the batch when the caller has none (all or nothing). The SQL text of each set comes from the same literal code as a prepared statement, so a value can never end its literal. A `;` outside literals and comments, another statement kind, or a bad value in any set is refused before anything is sent.
- **Streaming check (#979).** `Rows.Next` reads one server message for each row and keeps no rows. A test streams a 40 MB answer and checks that the heap stays below 16 MB and that the first row comes before the driver reads ahead. No change was needed.
- **Session settings (#979).** The driver applies the shared session settings catalog (`session-settings.json`, embedded, with a test that compares it with the shared file). It reads the machine file, the user file, `SMARTWIRE_SESSION_*` and the new `session.<name>=value` connection keys, checks each value, and runs one `SET` for each setting after the login. A bad name, value or file fails before the dial; a failed `SET` fails the connection. `query_timeout` cancels a statement that runs longer. Prepared statements now take the context: before, database/sql checked the context only before the call, so a cancel or deadline did not stop a prepared statement.
- **Kerberos login (#979).** **Behaviour change:** the connection key `kerberos=true` now logs in with the caller's Kerberos ticket. Before, auth code 2 always failed with "the smartwire Go driver does not support" Kerberos. The driver uses the pure-Go library `github.com/jcmturner/gokrb5/v8` v8.4.4 (Apache-2.0; its dependencies are Apache-2.0, BSD-3-Clause and MPL-2.0), so there is no cgo. It follows the C, Python and JDBC drivers: auth code 2 is the KRB5 sendauth exchange (two strings, one ack byte, the bare AP-REQ with mutual-required, the status word, the bare AP-REP); auth code 7 is the GSS exchange. The driver verifies the AP-REP (it must decrypt with the session key and echo the authenticator time) and refuses the connection when it does not. With `kerberos=true` a password request or a bare AUTH_OK is refused before any password goes out. Every Kerberos step that can fail runs before the first byte goes to the server. New keys: `kerberos`, `krb5ccache`, `krb5keytab`, `krb5principal`. `golang.org/x/crypto` is now a dependency (v0.33.0, the last release that builds with Go 1.21).

## smart.15 (December 2026, release 0.2.9) — unload files, SQLSTATE and connection fixes

- **Unload to an existing file (#656).** **Behaviour change:** an unload refuses to replace an existing client file, and the statement fails with an error that names the file. Set `unloadoverwrite=true` to replace the file, or `unloadtimestamp=true` to write to a free name `NAME.YYYYMMDD-HHMMSS`. An unload never follows a final symlink, and a FIFO with no reader is refused at once. A load log, bad or stats file goes to a fresh name and a notice names it.
- **A failed unload removes its file (#862).** The driver removes the file that the failed statement created, so a retry is not refused by the #656 rule. A file that an earlier statement of the same SQL text unloaded well stays.
- **SQLSTATE of a server error with no code (#817).** The driver maps the error text through `error-rules.json`, so `Code` gives a real SQLSTATE.
- **Close after a reset (#741).** A read error that shows a dead socket makes `Close` skip the cancel and the drain, so `Close` returns at once.
- **Logger settings (#742).** A mutex guards the process-wide logger. A DSN with no `logLevel` leaves the logger unchanged, and a later DSN with a different `logLevel` gets an error.
- **DSN fixes (#750).** The default port is 5480. An empty `sslrootcert` no longer turns certificate verification off. The error for a URL with an unknown scheme no longer shows the password.

## smart.14 (December 2026, release 0.2.8) — transactions, result sets and notices (#152)

- **Transactions.** NPS sends ReadyForQuery with no transaction status byte, so the driver keeps the state from the command tags (BEGIN, COMMIT, ROLLBACK, `*ABORT STATE*`) and from server errors. After an error in a transaction, every statement except ROLLBACK returns a `*smartwire.Error` with `Code` `25P02`, and the driver sends nothing. `Tx.Commit` (or `COMMIT` as SQL text) of such a transaction sends ROLLBACK and returns `Code` `40000`. `errors.Is(err, smartwire.ErrInFailedTransaction)` is true for both. Before, the statements and the commit returned nil and the data was lost.
- **Empty and comment-only SQL.** `Query("-- c")` returns rows with no columns. Before, it panicked with a nil pointer.
- **Exec of a statement that returns rows** (`Exec("SELECT 1")`) reads and discards the rows; `RowsAffected` is 0. Before, it failed with "Unknown response for simple exec: 'P'" and closed the connection.
- **A failed multi-statement Exec names the statements that ran (#716).** Go has no batch API; a text of several statements is the batch. When statement k fails, `Exec` returns a `*smartwire.BatchError` (use `errors.As`). Its text says which statement failed, how many statements ran and how many rows they changed, and whether they are committed (autocommit: committed; inside a transaction: not committed, the transaction is aborted). `SetsRun` and `RowsRun` hold the counts; `Unwrap` gives the server error. A failure of statement 1 stays the plain server error.
- **Multi-statement queries.** `Query("SELECT 1; SELECT 2")` returns each result set: use `rows.NextResultSet()`. An error in a later statement is returned after the rows of the earlier ones.
- **Notices.** The notices of the last statement (EXPLAIN plans, SHOW answers, GROOM progress, at most 100) are available through `sql.Conn.Raw(func(dc any) error { n = dc.(smartwire.NoticeReader).Notices(); return nil })`, and `Connector.SetNoticeHandler` gets each notice. **Behaviour change:** `Query` no longer returns a notice as a one-row result set in a column named `NOTICE`; it returns no columns, and the text is in the notices.

## smart.13 (November 2026) — #122, #123

- **#122:** with `localdatadir`, a write below a subdirectory opens through `os.Root` on macOS and the BSDs (Go 1.24 or later), so a swapped parent directory cannot create a file outside the root. On Windows, with an older Go, and on Linux without `/proc`, such a write is refused; a file directly in `localdatadir` always works.
- **#123:** a server-sent external-table file name or log directory of 65536 bytes or more is a malformed message; before, the name was buffered without limit.

## smart.12 (November 2026) — #93, #98

- **#93:** a NaN or infinite float parameter is refused before anything is sent; it used to render as a bare SQL word.
- **#98:** external-table opens walk from the root directory with `O_NOFOLLOW` on Linux and check the real path of every opened file, so a swapped parent directory cannot move a write outside `localdatadir`.

## smart.11 (November 2026) — #80, #86

- **#80:** the client-side `?` interpolation and the prepare-time placeholder count now use one lexer. It skips `--` and `/* */` comments, double-quoted identifiers and `''` escapes, so an apostrophe in a comment or an identifier can no longer turn a bound value into SQL. Unterminated SQL fails the render.
- **#86:** `Connector.open` copies the options map for each connection, so one attempt with a missing `sslrootcert` can no longer turn off CA verification for later connections.

## smart.10 (November 2026) — #56

- A DBOS field size outside 0..65536 is a protocol error, and the CHAR/NCHAR padding is one `strings.Repeat` call (it was a quadratic loop).

## smart.9 (November 2026) — #49, #51, #52

- #49: the authentication loop ends on EOF and on every read error; before, a server that closed the connection during authentication made `Open` loop forever.
- #51: with `localdatadir`, external-table files are opened without following a link; a regular file must have one link; a refused load sends the EXTAB error frame with a fixed text.
- #52: malformed server messages give errors, not runtime panics, large allocations or hangs (readBuf bounds, DBOS descriptor and tuple checks, fixed-size field widths, load block size 1..256 MB, CopyIn goroutine recovery). On darwin and the BSDs a server-requested log file now goes to the requested directory.
