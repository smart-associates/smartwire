// Live proof of #862: an unload that the server fails removes the file that
// the driver created, the error stays, and a retry after a data fix works.
// Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and
// SMARTWIRE_TEST_DB (required). Makes only T862_NET and drops it.
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_DB"); return 2; }
int fails = 0, hostNo = 0;
foreach (var host in hosts.Split(','))
{
    hostNo++;
    string dir = Directory.CreateTempSubdirectory("dn862_").FullName;
    try
    {
        foreach (bool root in new[] { false, true })
        {
            string target = Path.Combine(dir, $"t862_{root}.txt");
            string cs = $"Host={host};Database={db};Username={user};Password={pass}" + (root ? $";LocalDataDir={dir}" : "");
            using var c = new SmartWireConnection(cs);
            c.Open();
            void Exec(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
            try { Exec("DROP TABLE T862_NET"); } catch (SmartWireException) { }
            Exec("CREATE TABLE T862_NET (s VARCHAR(10))");
            Exec("INSERT INTO T862_NET VALUES ('a|b')");   // the delimiter in a value: the server fails the unload
            string unload = $"CREATE EXTERNAL TABLE '{target}' USING (REMOTESOURCE 'dotnet' DELIMITER '|') AS SELECT * FROM T862_NET";
            string r = "OK";
            try { Exec(unload); } catch (SmartWireException e) { r = e.Message; }
            bool removed = r != "OK" && !File.Exists(target);
            Exec("DELETE FROM T862_NET");
            Exec("INSERT INTO T862_NET VALUES ('ab')");
            string r2 = "OK";
            try { Exec(unload); } catch (SmartWireException e) { r2 = e.Message; }
            bool retry = r2 == "OK" && File.Exists(target) && File.ReadAllText(target) == "ab\n";
            Exec("DROP TABLE T862_NET");
            if (!(removed && retry)) fails++;
            Console.WriteLine($"host {hostNo} LocalDataDir={root}: failed unload -> {(removed ? "file removed" : "FILE LEFT")}; error: {r}");
            Console.WriteLine($"host {hostNo} LocalDataDir={root}: retry -> {(retry ? "OK" : "FAIL: " + r2)}");
        }
    }
    finally { Directory.Delete(dir, true); }
}
Console.WriteLine(fails == 0 ? "LiveFixes862: PASS" : $"LiveFixes862: {fails} FAIL");
return fails == 0 ? 0 : 1;
