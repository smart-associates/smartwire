---
name: smartwire-dotnet
description: Smart Associates pure .NET ADO.NET driver for IBM® Netezza® (NPS) — no ODBC, no native libraries. Use when building/continuing the .NET driver or connecting C#/.NET services to Netezza. Driver #3 of the native-drivers program; implements the wire protocol in ../smartwire-drivers-program/PROTOCOL.md, announcing client type 3 (the universal client type).
---
# SmartWire .NET Driver (Smart Associates) — `SmartAssociates.SmartWire`

Driver #3 of the native-drivers program. Pure managed ADO.NET (targets .NET 8, 10 and 11)
provider with **zero package dependencies** — MD5/SHA-256 come from the BCL,
TLS from `SslStream`. `dotnet add package` (when published) or a project
reference; no ODBC layer, no native client libraries, runs on any UID in
any container.

## Design decisions (locked)
- **Announce ODBC (client type 2) — the universal client type (#107).** Type 3 gets Kerberos
  GSS without an AP-REP; ODBC gets KRB5 sendauth (code 2), which this driver implements with a
  verified AP-REP. `REMOTESOURCE 'jdbc'`/`'dotnet'` is rewritten to `'odbc'`
  (`RemoteSourceRewrite=false` turns it off). One code path for NPS 7 and NPS 11.
- **ADO.NET surface**: SmartWireConnection (DbConnection), SmartWireCommand
  (DbCommand, `@name` params via injection-safe client-side interpolation),
  SmartWireDataReader (DbDataReader, invariant-culture typed getters),
  SmartWireParameter(Collection), SmartWireException (server text verbatim).
- **Ported from the fully-debugged JDBC driver** — passed its full live E2E
  on the first run on both generations.
- **NuGet publication is GATED** — nothing outside our GitHub until the user
  explicitly says. The blog says "coming soon".

## Status — COMPLETE & live-tested (2026-07-22)
All verified on BOTH the NPS 7.2 lab appliance (NPS 7.2, MD5) and the NPS 11.2 lab appliance (NPS 11.2, SHA-256):
- connect/auth/bootstrap; both result formats (PG 'D' + dbos 'X'/'Y' full
  type matrix incl numeric ≤38 via BigInteger, LATIN9 char/varchar, UTF-8
  n-types); error-drain on 'E'.
- `@name` parameters injection-safe (hostile input inert); ExecuteNonQuery
  returns real counts; ExecuteScalar/ExecuteReader.
- External tables both directions + log files; NUL-in-path handled.
- TLS SecurityLevel 2/3 via `SslStream` with trust-all callback — .NET's
  callback bypass accepts NPS 7's weak self-signed certs (no Java-style
  algorithm-constraint workaround needed). Both gens, both levels.

## Catalog API (`connection.Catalog`)
Lists, DDL and the schema export all read rows of the shared
`catalog-queries.json`; the driver holds no catalog SQL. Wave 2 adds
`TableSizes`, `Sessions`, `RunningQueries`, `QueryHistory`, `Users`,
`Groups`, `GroupMembers`, `Functions`, `Aggregates`, `Objects`,
`PlainViews`, `ExternalTable`, `ExternalTableDdl` and
`ExportDdl(schema, database, objects)` (each with an `Async` form). The
export order is the `ddl.export` section of the file; an unknown schema, an
empty filter or a refused object throws. Example:
`cat.ExportDdl("ADMIN", objects: new[] { "table", "view" })`.

Names (CATALOG-AND-LOAD.md 5.1): a named function folds a plain name and a
plain LIKE pattern to the server case (`cat.Columns("admin", "t")` finds
ADMIN.T) and keeps a name in double quotes as it is (`"\"MixedCase\""`).
The generic `Query` and `GetSchema` do not fold. `cat.FoldName(name)` is the
one fold function (the bulk load uses it too). `Keys` throws for a missing
table. The DDL renderer refuses a `;` outside a literal, text that does not
end, a trailing `--` comment, a NUL and `END_PROC` in a procedure body;
NPS block comments nest, and every scanner counts the depth.

Small API: `conn.OnConnect`, `SmartWireConnection.GetPoolStats`,
`cmd.StatusMessage`, `CommandType.StoredProcedure`; transactions are the
ADO.NET `BeginTransaction()` / `Commit()` / `Dispose()`.

## Bulk load (`LoadRows`, `LoadCsv`)
`conn.LoadRows(table, rows, columns, schema, create, maxErrors)` and
`conn.LoadCsv(table, path, header, delimiter, quote, columns, ...)` (each with
an `Async` form) load through ONE external-table INSERT from a private
temporary file. Rules: the embedded `bulk-load.json` (byte-equal copy of
`smartwire-drivers/bulk-load.json`). Names fold with `Catalog.FoldName`; a
plain dotted name, an empty quoted name and a stray quote throw
`ArgumentException` before any statement. `maxErrors` sends MAXERRORS
`maxErrors + 1`; too many bad rows: SQLSTATE 22000 with `BadRows`; other server
errors keep their SQLSTATE. No open transaction: CREATE + INSERT in an own
transaction; in the caller's transaction: never commits. During the INSERT the
wire serves only the helper's file and takes logs only into its work
directory (`WireProtocol.LoadExpect`). Example:
`conn.LoadRows("orders", rows, new SmartWireLoadColumn[] { "id", ("amount", "NUMERIC(12,2)") })`.
Offline tests: `tests/AuthSecurityTest/LoadB2.cs` (fake NPS in `LoadB2Fake.cs`);
live: `tests/LiveB2`.

## Build / test
Prerequisite: the .NET 11 SDK named in `global.json` (11.0.101, exact), plus the
8.0 and 10.0 runtimes, so that one `dotnet` can build and run all three target
frameworks. The host default SDK 8 fails with NETSDK1045 or a global.json error.
On the lab Linux host use `export DOTNET_ROOT=/opt/dotnet PATH=/opt/dotnet:$PATH`.
Run a test on another runtime with `SW_TEST_TFM=net10.0 dotnet run --project tests/<name>`
(default net8.0). The installers ship the net8.0 build: `sh packaging/build_dotnet.sh`
(needs a POSIX sh; the msi and pkg installers are built with `--skip-build` from the
DLL that the Linux host built with this script).
```bash
dotnet build src/SmartAssociates.SmartWire
dotnet run --project tests/LiveE2E     # full live matrix, both gens
dotnet run --project tests/TlsE2E     # TLS live, both gens
```

## Layout
- `src/SmartAssociates.SmartWire/Protocol/WireProtocol.cs` — wire client
  (handshake/auth/query/exttab)
- `src/SmartAssociates.SmartWire/Protocol/DbosDesc.cs` — dbos tuple decoder
- `src/SmartAssociates.SmartWire/Protocol/Latin9.cs` — LATIN9 decode
- `src/SmartAssociates.SmartWire/SmartWire{Connection,Command,DataReader,Parameter,Exception}.cs`
  — the ADO.NET surface
- `tests/LiveE2E`, `tests/TlsE2E` — the live acceptance tests

## Acceptance bar (met)
Connect + query + params on NPS 7.2 AND 11.2; multilingual round-trip incl.
LATIN9; external tables both gens; injection-safe params; TLS; container-
safe. Lab: the NPS 7.2 lab appliance / the NPS 11.2 lab appliance, DEVELOPMENT,
the lab admin login (local config only); clean up dotnet_* test tables after E2E.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
