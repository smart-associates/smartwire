# nzgo — Smart Associates internal build (`12.0.12+smart.3`)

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

The wire-level `nzgo_client_version` ("Release 12.0.5.0") is deliberately
unchanged (the server parses it and requires the `Release X.Y` form). The
fork build is identified by `nzgo.SmartVersion`.

```go
import ( "database/sql"; _ "github.com/abhishekjog/nzgo" )
db, _ := sql.Open("nzgo", "host=HOST port=5480 user=U password=P dbname=DB sslmode=disable")
```

Consume the fork via a Go module `replace` directive pointing at this
tree, or vendor it, or publish under a Smart Associates module path (note:
upstream's phantom v13/v14 tags without go.mod break `go get` — IBM #57 —
so a clean SA module path is the robust option; also fix the
`github.com/IBM/nzgo/v12/oid` import if you re-module).

## Verified E2E (July 2026)

NPS 7.2.1.11 (devnz) and NPS 11.2.1.10 (devcp4d): connect, plain + `?`
parameterised queries, injection-safe escaping (`O'Brien`), nil/bool,
quoted identifiers, NVARCHAR + VARCHAR multilingual round-trip, and
external-table unload + reload round-trip — all on BOTH generations.

## smart.3 (July 2026) — rebased onto IBM master v12.0.12

The fork previously sat on `abhishekjog/nzgo` (a personal fork of IBM
master @ Oct 2024 whose only extra commit renamed the go.mod module path
into his namespace). Rebased our three commits onto IBM/nzgo master
8c25d58 (= v12.0.12), which restores `module github.com/IBM/nzgo/v12`
and picks up IBM's VECTOR type support, the `sslmode=disable` removal,
hard-fail on TLS-context init errors, and dead-code deletion. `go.sum` +
a `require` section were added — upstream declares none, so pristine IBM
master does not even `go build` (conn.go imports golang-jwt/jwt/v5 that
go.mod never mentions) until `go mod tidy`; the hstore subpackage is
also broken upstream (references the main package's elog without
importing anything) — both pre-existing IBM defects, untouched here.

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
