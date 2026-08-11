# SmartAssociates.SmartWire - pure .NET ADO.NET driver for IBM® Netezza®

Connect C#/.NET to IBM Netezza (NPS) with **zero dependencies**: no ODBC, no
native client libraries, no DSNs. The provider implements the NPS wire
protocol directly over a `TcpClient` (BCL crypto + `SslStream` for TLS).

Verified live against classic **NPS 7.2** (MD5 auth) and current
**NPS 11.2** (SHA-256 auth) from the same code path.

## Quick start

```csharp
using SmartAssociates.SmartWire;

using var conn = new SmartWireConnection(
    "Host=nps-host;Database=DEVELOPMENT;Username=admin;Password=secret");
conn.Open();

using var cmd = conn.CreateCommand();
cmd.CommandText = "SELECT id, name FROM customers WHERE name = @name";
((SmartWireParameterCollection)cmd.Parameters).AddWithValue("@name", "O'Brien");
using var rdr = cmd.ExecuteReader();
while (rdr.Read())
    Console.WriteLine($"{rdr.GetInt32(0)} {rdr.GetString(1)}");
```

Connection string keys: `Host`, `Port` (5480), `Database`, `Username`,
`Password`, `SecurityLevel` (0 prefer unsecured, 1 only unsecured,
2 prefer TLS, 3 require TLS).

## Feature matrix (all live-tested on NPS 7.2 and 11.2)

| Capability | Status |
|---|---|
| Connect + authenticate (MD5 / SHA-256, negotiated) | ✅ |
| Full type decoding incl. real-table scans (dbos tuples) | ✅ |
| Injection-safe `@name` parameters | ✅ |
| `ExecuteNonQuery` affected-row counts | ✅ |
| External tables (bulk load AND unload) + .nzlog/.nzbad | ✅ |
| TLS (`SecurityLevel` 2/3, incl. NPS 7 self-signed certs) | ✅ |
| Multilingual correctness (€, accented, CJK, quotes) | ✅ |

NuGet publication coming soon. Until then: project-reference
`src/SmartAssociates.SmartWire` or `dotnet pack` it yourself.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme (Python, Go,
Java/JDBC, Rust, .NET, and more).

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
