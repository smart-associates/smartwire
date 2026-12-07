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
| `BeginTransaction` / `Commit` / `Rollback`, and BEGIN/COMMIT/ROLLBACK SQL | ✅ |
| Notices (EXPLAIN plans, SHOW answers): `Notices`, `InfoMessage` | ✅ |
| Multi-statement text: `NextResult`, `RecordsAffected` | ✅ |

## Transactions, notices and multi-statement text (#155)

- Outside a transaction, each statement commits on its own.
  `conn.BeginTransaction()` opens a real transaction. `Commit()` and
  `Rollback()` end it, and the connection can then begin the next one.
  `Dispose()` without `Commit()` rolls back. NPS runs every transaction as
  SERIALIZABLE, so `IsolationLevel` is always `Serializable`.
- NPS sends no transaction status. The driver follows the command tags.
  After a failed statement in a transaction, every statement except
  ROLLBACK throws `SmartWireException` with `SqlState` 25P02 and is not
  sent. A COMMIT (API or SQL text) of such a transaction sends ROLLBACK and
  throws with `SqlState` 40000.
- `cmd.Notices`, `conn.Notices` and the reader's `Notices` hold the NOTICE
  texts of the last statement (at most 100). `conn.InfoMessage` fires for
  each statement that has notices. `ExecuteReader` of EXPLAIN or SHOW gives
  a reader with `FieldCount` 0.
- `SELECT 1; SELECT 2` gives two result sets: call `NextResult()`.
  `ExecuteNonQuery` and `RecordsAffected` add up the INSERT, UPDATE and
  DELETE counts of all statements. An error in any statement throws.
- An empty or blank `CommandText` throws, and nothing goes to the server.
- `cmd.Transaction` is not checked, as in Npgsql. NPS has one session per
  connection, so every command on a connection runs in that connection's
  open transaction, set or not.
- An `InfoMessage` handler runs after the driver has read the whole reply
  and updated the transaction state. An exception from the handler goes to
  stderr as a WARNING; it never replaces the server error.
- One connection runs one statement at a time. A second call from another
  thread fails at once with "connection busy". If a reply cannot be read to
  its end (a lost socket, a malformed message), the driver closes the
  connection, and the server rolls back an open transaction.
- `ServerVersion` is read once at `Open`, so it also works in a failed
  transaction. `Open` therefore runs `SELECT version()`.
- Notices: at most 100 and at most 1 MiB of text per statement; the oldest
  go first. A notice that comes after an error is kept.

### Release notes: behaviour changes in #155

- `ExecuteScalar` of a multi-statement text returns the value from the
  FIRST result set. Before, it returned the value from the last one.
- An error in statement k of a multi-statement text throws. The result sets
  of statements 1 to k-1 are not returned. This is deliberate: a failed
  text must never read as a partial success.
- `ExecuteReader` of a statement with no result set (INSERT, EXPLAIN, SHOW)
  returns a reader with `FieldCount` 0. Before, it threw "statement
  returned no result set".

## Client type and REMOTESOURCE (#107)

Since 0.2.7 the driver announces client type 2 (ODBC), as every other
SmartWire driver does. With client type 3 (JDBC/.NET), NPS 7.2 and 11.2 run
Kerberos as GSS (code 7) and end it without an AP-REP, so the server never
proves its identity and `Kerberos=true` cannot pass. With ODBC, NPS runs
the KRB5 sendauth exchange (code 2), and the driver verifies the server's
AP-REP. `Kerberos=true` passes on both generations, from Linux (GSSAPI) and
from Windows (SSPI). Before 0.2.7 the .NET driver refused code 2.

An ODBC session refuses `REMOTESOURCE 'jdbc'`. The driver therefore rewrites
the external-table option value `jdbc` or `dotnet` to `odbc` before it sends
the SQL. It changes only that option value; text in string literals, quoted
identifiers and comments stays as written. Set `RemoteSourceRewrite=false`
to send the SQL unchanged. The appliance shows the session as ODBC.

NuGet publication coming soon. Until then: project-reference
`src/SmartAssociates.SmartWire` or `dotnet pack` it yourself.

---
Built by [Smart Associates](https://smart-associates.biz) - two decades of
IBM Netezza engineering. Part of our native-drivers programme (Python, Go,
Java/JDBC, Rust, .NET, and more).

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
