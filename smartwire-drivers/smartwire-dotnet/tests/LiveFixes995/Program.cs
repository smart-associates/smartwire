// Live proof of #995: the strict UTF-8 check of NCHAR, NVARCHAR and
// text-format rows leaves valid data unchanged. Both appliances refuse to
// store invalid UTF-8 in NVARCHAR, so the invalid-data path is proven offline
// (tests/AuthSecurityTest/Utf995.cs). Reads '€uro Š ž œ Ÿ' and 'café ż €'
// from a table scan (dbos rows) and from a SELECT with no FROM (text rows),
// also inside a transaction that then commits. Uses SMARTWIRE_TEST_HOSTS,
// SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB
// (required). Makes only I995_NTEXT and drops it.
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_DB"); return 2; }
string[] texts = { "€uro Š ž œ Ÿ", "café ż €" };
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }

static void Exec(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
static (List<string> Rows, string Err) Read(SmartWireConnection c, string sql)
{
    var rows = new List<string>();
    try
    {
        using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        using var r = cmd.ExecuteReader();
        while (r.Read())
            for (int i = 0; i < r.FieldCount; i++) rows.Add(r.IsDBNull(i) ? "<NULL>" : r.GetString(i));
        return (rows, "OK");
    }
    catch (SmartWireException e) { return (rows, $"[{e.SqlState}] {e.Message}"); }
}

foreach (var host in hosts.Split(','))
{
    hostNo++;
    using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass}");
    c.Open();
    Console.WriteLine($"host {hostNo}: {c.ServerVersion}");
    try { Exec(c, "DROP TABLE I995_NTEXT"); } catch (SmartWireException) { }
    try
    {
        Exec(c, "CREATE TABLE I995_NTEXT (K INT, N NVARCHAR(40), C NCHAR(14)) DISTRIBUTE ON RANDOM");
        for (int k = 0; k < texts.Length; k++)
            Exec(c, $"INSERT INTO I995_NTEXT VALUES ({k}, '{texts[k]}', '{texts[k]}')");
        // A table scan: dbos rows ('Y').
        var (scan, es) = Read(c, "SELECT N, C FROM I995_NTEXT ORDER BY K");
        var want = texts.SelectMany(t => new[] { t, t.PadRight(14) }).ToList();
        Check(es == "OK" && scan.SequenceEqual(want), $"table scan NVARCHAR and NCHAR(14) -> [{string.Join("|", scan)}] {es}");
        // A SELECT with no FROM: text rows ('D').
        foreach (var t in texts)
        {
            var (row, er) = Read(c, $"SELECT '{t}'::NVARCHAR(40), '{t}'");
            Check(er == "OK" && row.Count == 2 && row[0] == t && row[1] == t, $"text row '{t}' -> [{string.Join("|", row)}] {er}");
        }
        // Inside a transaction, then a commit.
        using (var tx = c.BeginTransaction())
        {
            var (inTx, et) = Read(c, "SELECT N FROM I995_NTEXT ORDER BY K");
            Check(et == "OK" && inTx.SequenceEqual(texts), $"in a transaction -> [{string.Join("|", inTx)}] {et}");
            Exec(c, "INSERT INTO I995_NTEXT VALUES (9, 'ż', 'ż')");
            tx.Commit();
        }
        var (after, ea) = Read(c, "SELECT N FROM I995_NTEXT WHERE K = 9");
        Check(ea == "OK" && after.Count == 1 && after[0] == "ż", $"the transaction committed -> [{string.Join("|", after)}] {ea}");
    }
    finally
    {
        try { Exec(c, "DROP TABLE I995_NTEXT"); Console.WriteLine($"host {hostNo}: dropped I995_NTEXT"); }
        catch (SmartWireException e) { fails++; Console.WriteLine($"host {hostNo}: FAIL drop: {e.Message}"); }
    }
}
Console.WriteLine(fails == 0 ? "LiveFixes995: all checks passed" : $"LiveFixes995: {fails} failures");
return fails == 0 ? 0 : 1;
