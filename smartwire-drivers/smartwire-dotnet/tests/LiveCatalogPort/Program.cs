// Live proof of the wave-2 catalog functions on each host of SMARTWIRE_TEST_HOSTS:
// every new function once, the DDL of one external table, and ExportDdl of a
// test schema. Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER,
// SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes only ICX_DOTNET_*
// objects in the schema of the test user (that user cannot create a schema)
// and drops them. Every query is tiny. The export covers the whole schema of
// the user: if another test left an object that a DDL rule refuses, the
// export throws and names that object (the test then prints the error).
using System.Data;
using SmartAssociates.SmartWire;

string hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS") ?? "";
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (hosts.Length == 0 || db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB"); return 2; }
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }
static string Err(Action a) { try { a(); return "OK"; } catch (Exception e) { return e.GetType().Name + ": " + e.Message.Split('\n')[0]; } }
static void Run(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }

foreach (var host in hosts.Split(','))
{
    hostNo++;
    using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass}");
    c.Open();
    var cat = c.Catalog;
    string S;
    using (var q = c.CreateCommand()) { q.CommandText = "SELECT CURRENT_SCHEMA"; S = (string)q.ExecuteScalar()!; }
    string[] drop = { "DROP VIEW ICX_DOTNET_V", "DROP TABLE ICX_DOTNET_X", "DROP TABLE ICX_DOTNET_T", "DROP SEQUENCE ICX_DOTNET_Q" };
    string createExt = "CREATE EXTERNAL TABLE ICX_DOTNET_X (A INTEGER, B VARCHAR(10)) USING (DATAOBJECT('/tmp/icx_dotnet_x.dat') DELIMITER '|' SKIPROWS 1)";
    foreach (var d in drop) Err(() => Run(c, d));
    try
    {
        Run(c, "CREATE TABLE ICX_DOTNET_T (ID INTEGER NOT NULL, NAME VARCHAR(20)) DISTRIBUTE ON (ID)");
        Run(c, "CREATE SEQUENCE ICX_DOTNET_Q");
        Run(c, "CREATE VIEW ICX_DOTNET_V AS SELECT ID FROM ICX_DOTNET_T");
        Run(c, createExt);

        Check(cat.TableSizes("ICX_DOTNET%", S).Columns.Contains("allocated_bytes"), "TableSizes");
        Check(cat.TableSizesAsync("ICX_DOTNET%").GetAwaiter().GetResult().Columns.Contains("skew"), "TableSizesAsync");
        Console.WriteLine($"host {hostNo}: info Sessions rows={cat.Sessions().Rows.Count} (no ADMIN: own sessions only)");
        Check(cat.Sessions().Columns.Contains("client_os_username"), "Sessions columns");
        Console.WriteLine($"host {hostNo}: info RunningQueries rows={cat.RunningQueries().Rows.Count}");
        var qh = cat.QueryHistory();
        Console.WriteLine($"host {hostNo}: info QueryHistory rows={qh.Rows.Count}");
        Check(qh.Columns.Contains("qh_tsubmit"), "QueryHistory columns");
        Check(cat.Users(user.ToUpperInvariant()).Columns.Contains("username"), "Users");
        Check(cat.Groups().Columns.Contains("groupname"), "Groups");
        Check(cat.GroupMembers().Columns.Contains("username"), "GroupMembers");
        Check(cat.Functions("NO_SUCH%").Rows.Count == 0 && cat.Functions("NO_SUCH%").Columns.Contains("functionsignature"), "Functions (empty, with columns)");
        Check(cat.Functions("UPPER%", includeSystem: true).Rows.Count > 0, "Functions(includeSystem) lists a built-in");
        Check(cat.Aggregates("NO_SUCH%").Columns.Contains("aggregatesignature"), "Aggregates");
        var objs = cat.Objects("ICX_DOTNET%", S);
        Console.WriteLine($"host {hostNo}: info Objects types=" + string.Join(",", objs.Rows.Cast<DataRow>().Select(r => r["objtype"])));
        Check(objs.Rows.Count >= 4, "Objects finds the test objects");
        var pv = cat.PlainViews("ICX_DOTNET%", S);
        Check(pv.Rows.Count == 1 && (string)pv.Rows[0]["viewname"] == "ICX_DOTNET_V", "PlainViews");
        var et = cat.ExternalTable(S, "ICX_DOTNET_X");
        Check(et.Rows.Count == 1 && (string)et.Rows[0]["dataobject"] == "/tmp/icx_dotnet_x.dat", "ExternalTable");
        Check(Err(() => cat.ExternalTable(S, "NO_SUCH")).Contains("found no row"), "ExternalTable of a missing table throws");

        string ddl = cat.ExternalTableDdl(S, "ICX_DOTNET_X");
        Console.WriteLine(ddl);
        Check(ddl.StartsWith($"CREATE EXTERNAL TABLE \"{S}\".\"ICX_DOTNET_X\"") && ddl.Contains("SKIPROWS 1") && ddl.Contains("DATAOBJECT"), "ExternalTableDdl");
        // Round trip: drop the table, run the DDL, compare the _v_external row.
        Run(c, "DROP TABLE ICX_DOTNET_X");
        Run(c, ddl.TrimEnd().TrimEnd(';'));
        var et2 = cat.ExternalTable(S, "ICX_DOTNET_X");
        bool same = et.Columns.Count == et2.Columns.Count && et.Columns.Cast<DataColumn>().All(col => Equals(et.Rows[0][col.ColumnName], et2.Rows[0][col.ColumnName]));
        Check(same, "the external table re-created from its DDL has the same options");
        Check(cat.ExternalTableDdl(S, "ICX_DOTNET_X") == ddl, "the DDL of the re-created table is the same text");

        try
        {
            var export = cat.ExportDdl(S);
            Console.WriteLine($"host {hostNo}: info export of the schema has {export.Count} statements");
            string[] kinds = { "CREATE SEQUENCE", "CREATE TABLE", "CREATE EXTERNAL TABLE", "CREATE OR REPLACE VIEW" };
            int last = -1; bool order = true;
            foreach (var k in kinds) { int i = Array.FindIndex(export.ToArray(), s => s.StartsWith(k + " \"" + S + "\".\"ICX_DOTNET_")); if (i < 0 || i < last) order = false; last = i; }
            Check(order, "ExportDdl holds our sequence, table, external table and view, in that order");
            var filtered = cat.ExportDdlAsync(S, null, new[] { "Sequence" }).GetAwaiter().GetResult();
            Check(filtered.Any(x => x.Contains("ICX_DOTNET_Q")) && filtered.All(x => !x.StartsWith("CREATE TABLE")), "ExportDdl with a filter (sequence only)");
        }
        catch (SmartWireException e)
        {
            // Another test may have left an object that a rule refuses: the error must name it.
            Check(e.Message.StartsWith("DDL export of "), "ExportDdl refused an object of the schema and named it: " + e.Message.Split('\n')[0]);
        }
        Check(Err(() => cat.ExportDdl(S.ToLowerInvariant())).Contains("found no schema"), "ExportDdl of a wrong-case schema throws");
        Check(Err(() => cat.ExportDdl(S, null, new string[0])).Contains("objects is empty"), "ExportDdl with an empty filter throws");
    }
    finally
    {
        foreach (var d in drop) Err(() => Run(c, d));
    }
}
Console.WriteLine(fails == 0 ? "ALL OK" : $"{fails} FAILED");
return fails == 0 ? 0 : 1;
