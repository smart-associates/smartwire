---
name: smartwire-go
description: Use the Smart Associates internal nzgo build (12.0.12+smart.x) whenever Go's database/sql talks to IBM® Netezza®. Stock IBM nzgo has an injection-grade parameter bug, crashes parameterised queries on NPS 7.x, corrupts LATIN9 CHAR/VARCHAR characters, mangles quoted identifiers, panics on connect in passwd-less containers, and can't do external tables on NPS 7.x. Covers what's fixed (incl. external tables on both NPS generations) and how to consume the fork.
---
# nzgo — Smart Associates internal build

## When this applies
Any Go program using `database/sql` against IBM Netezza via the `nzgo`
driver. **Always use the internal build, never stock IBM
nzgo** — stock has an injection-grade parameter bug and does not work with
parameterised queries on NPS 7.x.

## Canonical version: `12.0.12+smart.15`
(`nzgo.SmartVersion`; the wire-level `nzgo_client_version` stays "Release
12.0.5.0" — the server parses it.) Verified live on NPS 7.2.1.11 and
NPS 11.2.1.10.

## Where to get it
- **This skill vendors the full fork source**: `driver-src/` (drop-in Go
  module) — `driver-src/` IS the distributed source. Upstream of it is the
  out-of-tree fork repo `nzgo-smart`, branch `smart/nps7-charset-params`;
  `driver-src/README-SMART.md` has the full change log.
- NOT in SMF (SMF is Python — uses nzpy directly). This is for Go projects.

## What's fixed (verified live NPS 7.2 + 11.2)

- **Parameterised queries on NPS 7.x**: `prepareTo` sent `<query> ANALYZE`
  to fetch the row description, which NPS < 11 refuses from a golang client
  (`ANALYZE is supported only with ODBC, JDBC, OLE-DB Prepared Statements`).
  Every `?`-parameterised query failed. Now the appliance major version is
  probed once per connection (cached) and the describe is skipped on
  NPS < 11; execution supplies the row description.
- **SQL-injection-grade escaping**: interpolation was
  `fmt.Sprintf("'%s'", arg)` with no escaping (`O'Brien` broke SQL / was an
  injection vector) and errored on nil/bool/time. Now single quotes are
  doubled and nil/bool/time.Time render correctly.
- **Quoted-identifier corruption**: `prepareTo` lowercased the WHOLE query
  (`"MyTable"` → `"mytable"` → relation does not exist). Now only a
  throwaway copy is lowercased for the prefix check.
- **Row-description bug on the fixed path**: `query()` returned an empty
  `st.rowsHeader` ("expected 0 destination arguments in Scan"); now returns
  the rows execution produced.
- **LATIN9 CHAR/VARCHAR corruption**: dbos-tuple decoder did
  `string(bytes)`, so `€ Š ž œ Ÿ` + accented Latin came back as invalid
  UTF-8. Now decoded via a dependency-free LATIN9 table; NCHAR/NVARCHAR/
  TEXT/JSON stay UTF-8. Full multilingual round-trip verified.
- **Container nil-deref panic**: two connect-time `user.Current()` sites
  dereferenced a nil on passwd-less arbitrary-UID containers (OpenShift/
  scratch). Guarded with `userCurrent()` ($USER → "unknown" fallback).

## External tables (smart.2): work on BOTH generations
> **Since `smart.6` the driver announces client type ODBC (2)** (#11), and
> `REMOTESOURCE` becomes `odbc` on every generation, with no version probe.
> The per-generation rule below applies only with `NZGO_CLIENT_TYPE=golang`.

`adaptRemoteSource` rewrites the `REMOTESOURCE` literal per NPS generation
('odbc' on NPS < 11, 'golang' on 11+, gated on the version probed at
connect). Write `REMOTESOURCE 'golang'` as the docs show and the driver
adapts. Full unload + reload round-trip verified on NPS 7.2.1.11 and
11.2.1.10, charset intact. (NPS 7's compiled parser rejects the 'golang'
literal but serves the standard external-table data channel — which the
driver already speaks — under 'odbc'.) The version probe is eager, at
connect, so it never re-enters the connection mid-query.

## Usage
```go
import ( "database/sql"; _ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12" )
db, _ := sql.Open("smartwire", "host=HOST port=5480 user=U password=P dbname=DB sslmode=require")
```
Consume the fork via a Go module `replace` directive to `driver-src/`, vendor
it, or use the GitHub module path with `go get`. NOTE: upstream's
phantom v13/v14 tags without go.mod break `go get` (IBM #57) and v12 files
import `github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid` — a clean SA module path avoids both.

## Performance
No measurable overhead added: the version probe is one cached query per
connection; escaping is a single string pass. 200 parameterised queries
run ~4s over the lab WAN on both generations (network-bound, unchanged).

## Maintenance
- Fixes go into the fork ONLY — never PR upstream (same policy as nzpy).
- Re-run the E2E matrix after any change: connect + `?` params +
  injection-escape + NVARCHAR/VARCHAR multilingual round-trip on an NPS 7.2
  box AND an NPS 11 box (lab: the NPS 7.2 lab appliance, the NPS 11.2 lab appliance;
  the lab admin login (local config only)).

## Kerberos (#979)
The driver logs in with Kerberos when the DSN has `kerberos=true`. It uses
the pure-Go library `github.com/jcmturner/gokrb5/v8` (Apache-2.0), so the
build stays cgo-free. Code: `driver-src/kerberos.go`. It reads only a FILE
ticket cache (`krb5ccache`, `KRB5CCNAME`) or a keytab. It verifies the
AP-REP of auth code 2 and refuses auth code 7, which ends with no AP-REP on
NPS 7.2 and 11.2. See README.md, section "Kerberos".

## Catalog and DDL (#1012)
Package `driver-src/catalog`. It embeds `catalog/catalog-queries.json`, a
byte copy of `smartwire-drivers/catalog-queries.json` (the gate
`packaging/tests/test_catalog_queries_943.py` fails when they differ). The
package has no catalog SQL: change a row of the shared file, copy it, and
run `python3 catalog/testdata/gen_reference_1012.py`. See README.md,
section "Catalog and DDL".

Extension (catalog-ext): `TableSizes`, `Sessions`, `RunningQueries`,
`QueryHistory`, `Users`, `Groups`, `GroupMembers`, `Functions`,
`Aggregates`, `Objects`, `ExternalTable`, `ExternalTableDDL` and
`ExportDDL(ctx, database, schema, objects)` (`catalog/export.go`). The
export order is the section `ddl.export` of the file: the code has no list
of kinds. It covers six kinds only (sequence, table, external_table, view,
procedure, synonym), not functions, aggregates, libraries or materialized
views. An empty `objects` slice, an unknown schema and a refused object are
errors. Test: `catalog/export_1111_test.go`.

Names (B1): a named function folds a plain name and a plain LIKE pattern
with the `identifier_folds` rows of the file, chosen by the server's
`identifier_case` (`catalog/fold.go`, read once per `Catalog`); a
double-quoted name keeps its case; `Query` and the export of listed names
do not fold (`ddl` is the no-fold core of `DDL`). Use `catalog.QuoteIdent`
for a name that comes from the server. Render hardening: block comments
nest, so `CheckFragment` and the scanners in `conn.go` and `response.go`
count the depth. Tests: `catalog/fold_test.go`, `catalog/render_944_test.go`,
`nested_comment_1113_test.go`. Small API: `section6.go`
(`Transaction`, `LastCommandTag`) and `Connector.SetOnConnect`.

## Bulk load (B2)
Files `load.go`, `load_rules.go` and `load_csv.go`. `LoadRows`,
`LoadMaps` and `LoadCSV` take a `*sql.Conn`. The driver embeds
`driver-src/bulk-load.json`, a byte copy of
`smartwire-drivers/bulk-load.json`: change a row of the shared file, then
copy it. The code has no type list other than `loadValueKind`. The load
writes one file in a new 0700 directory (inside `localdatadir` when it is
set) and runs one `INSERT ... SELECT * FROM EXTERNAL` at driver level
inside `Conn.Raw`. While it runs, `conn.loadFile` and `conn.loadDir` make
`xferTable` serve only that file, `getFileFromBE` write logs only into
that directory, and `unloadInit` refuse an unload. Names fold with the
catalog fold (`resolveLoadName`). The release and `identifier_case` are
read once per connection (`catalog.OpenKnown`). Offline tests:
`load_b2_test.go`, `load_csv_names_b2_test.go` with the fake server in
`load_fake_b2_test.go`. Live test: `load_live_b2_test.go` (section 7.4).
More guards: a plain dotted name is refused before any statement; the
bad-rows error comes only when the logged bad rows are more than
MaxErrors; two relations of one name are refused; the work path has no
`\\?\` prefix (`plainPath`). The driver's own time values load back
(time.UTC or a fixed zone, `fixedZoneOffset`; TIME and TIMETZ on
0000-01-01, the offset written into a TIMETZ column; DATE at midnight).
`Transaction` marks the connection (`conn.txBlock`), and
`refuseTxControl` refuses COMMIT, END, ROLLBACK and ABORT in the SQL text
(`txControlIn`) at the caller entry points only (Exec, Query, Prepare,
stmt Exec and Query). The driver's own COMMIT and ROLLBACK are never
checked. On a `*sql.DB`, `Transaction` retries BeginTx once on
`driver.ErrBadConn`. To run on Windows:
`GOOS=windows go test -c`, upload, set the `SMARTWIRE_TEST_*` variables.
A DSN value escapes `\` with `\`: quote a Windows `localdatadir`.

## JSON decode (#1063)
`driver-src/jsonenc.go`: JSON, JSONB and JSONPATH decode as UTF-8, else
LATIN9; the key `json_encoding` forces one decode.

## Session settings (#979)
The driver embeds `driver-src/session-settings.json`, a byte copy of
`smartwire-drivers/session-settings.json`; `TestSessionCatalogCopyIsTheSharedFile979`
fails when they differ, so copy the shared file after each catalog change.
Code: `driver-src/session.go` and `session_trust_*.go`. See README.md,
section "Session settings".

## External-facing write-up
Commercial blog post: `blog.html` (SA web theme) + `blog.md` (GitHub twin) —
the driver's defects, the fixes (incl. external tables on NPS 7), and the
nzgo-vs-ODBC decision.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
