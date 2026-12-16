// #180: the TLS checks run again in a child process with no system cipher list.
if (args.Length > 0 && args[0] == "--tls-child") return Tls180.Child();
// The CI loop reads this line to prove which runtime ran the test (SW_TEST_TFM).
Console.WriteLine("runtime: " + System.Runtime.InteropServices.RuntimeInformation.FrameworkDescription);
// Run one group only (for a quick local check): --only Stream816
if (args.Length > 1 && args[0] == "--only")
{
    typeof(T).Assembly.GetType(args[1])!.GetMethod("Run")!.Invoke(null, null);
    Console.WriteLine($"AuthSecurityTest {args[1]}: {T.Checks} checks, {T.Failures} failures");
    return T.Failures == 0 ? 0 : 1;
}

Literal46.Run();
Culture439.Run();
// #982: ADO.NET parity and the TLS 1.2 floor
TlsFloor982.Run();
Parity982.Run();
Reader438.Run();
Cancel440.Run();
Async743.Run();
Async743Race.Run();
Types528.Run();
Log518.Run();
Lexer80.Run();
Tls39.Run();
Tls752.Run();
Kerberos42.Run();
Kerberos754.Run();
Sendauth107.Run();
RemoteSource107.Run();
Password119.Run();
Malformed52.Run();
Contain51.Run();
Swap122.Run();
Wire155.Run();
Tls180.Run();
Tls180.NoTls();
ConnKeys227.Run();
Commit248.Run();
Extab292.Run();
Hs273.Run();
KeepAlive257.Run();
Load355.Run();
Split290.Run();
Fix466.Run();
Fix656.Run();
Fix862.Run();
Fix859.Run();
Fix859Block.Run();
Win859.Run();
User786.Run();
Decimal675.Run();
Float677.Run();
SqlState817.Run();
Stream816.Run();
Reader880.Run();
Enc949.Run();
Utf995.Run();
// #1043: -1 with no count; the name-mismatch error names the real cause
Fix1043.Run();
// #1016: real async methods
Async1016.Run();
// 9.10.1 (no cancel after the complete answer) and the PR #1055 review
Late1055.Run();
// #1063: JSON, JSONB and JSONPATH decode as UTF-8, else LATIN9
Json1063.Run();
// #1015: the catalog API, GetSchema and the DDL reconstruction
Catalog1015.Run();
// Wave 2: the new catalog queries and the DDL export (CATALOG-AND-LOAD.md 3 to 5)
CatalogExport.Run();

// Batch B1: the name rule, the render checks, the small API
CatalogNames.Run();
Render944.Run();
Api6B1.Run();

// Batch B2: a "--" comment ends at the first CR or LF in every scanner
LineEndB2.Run();
// Batch B2: read on to 'Z' after a parser abort ('x')
ParserAbortB2.Run();
// Batch B2: the bulk load (LoadRows, LoadCsv)
LoadB2.Run();
LoadFollowup.Run();
// Batch B2: the transaction guard rule and the held cancel gap
CancelTxB2.Run();

Console.WriteLine($"AuthSecurityTest: {T.Checks} checks, {T.Failures} failures");
return T.Failures == 0 ? 0 : 1;
