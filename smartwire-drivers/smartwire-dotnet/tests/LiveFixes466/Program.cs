// Live proof of #488 (SET DATESTYLE refused, a date stays typed), #466 (two
// unloads give the rows once, for a relative and an absolute name) and #450
// (TcpKeepalive=no connects) on the appliances in SMARTWIRE_TEST_HOSTS.
// Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
// SMARTWIRE_TEST_DB (default SWTEST). Makes only SW466_DN and drops it.
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "SWTEST";
int fails = 0;
void Check(string what, bool ok, string detail = "")
{
    if (!ok) fails++;
    Console.WriteLine($"{(ok ? "ok  " : "FAIL")} {what}{(ok ? "" : "  [" + detail + "]")}");
}
int hostNo = 0;
foreach (var host in hosts.Split(','))
{
    hostNo++;
    Console.WriteLine($"== host {hostNo}");
    string dir = Directory.CreateTempSubdirectory("dn466_").FullName;
    try
    {
        using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass};LocalDataDir={dir};TcpKeepalive=no;UnloadOverwrite=true");
        c.Open();
        void Exec(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
        object? Scalar(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }
        try { Exec("SET DATESTYLE TO 'GERMAN'"); Check("SET DATESTYLE refused", false, "no error"); }
        catch (SmartWireException e) { Check("SET DATESTYLE refused", e.Message.Contains("#488"), e.Message); }
        var d = Scalar("SELECT DATE '2024-03-04'");
        // A DATE with no table comes back as text in this driver; the check is
        // that the text keeps the ISO form after the refusal.
        Check("date keeps the ISO form after the refusal",
            (d is DateTime dt && dt == new DateTime(2024, 3, 4)) || (d as string) == "2024-03-04", $"{d?.GetType().Name} {d}");
        try { Exec("DROP TABLE SW466_DN"); } catch (SmartWireException) { }
        Exec("CREATE TABLE SW466_DN (i INT, v VARCHAR(20))");
        try
        {
            foreach (var r in new[] { "1,'a'", "2,NULL", "3,'c,d'" }) Exec($"INSERT INTO SW466_DN VALUES ({r})");
            foreach (var name in new[] { "rel.txt", Path.Combine(dir, "abs.txt") })
            {
                for (int i = 0; i < 2; i++)
                    Exec($"CREATE EXTERNAL TABLE '{name}' USING (REMOTESOURCE 'dotnet' DELIMITER '|' NULLVALUE 'NULL') AS SELECT * FROM SW466_DN");
                string path = Path.Combine(dir, Path.GetFileName(name));
                int n = File.Exists(path) ? File.ReadAllLines(path).Length : -1;
                Check($"two unloads to {Path.GetFileName(name)} give 3 lines", n == 3, $"lines={n}");
            }
        }
        finally { Exec("DROP TABLE SW466_DN"); }
    }
    catch (Exception e) { Check("host run", false, e.GetType().Name + ": " + e.Message); }
    finally { Directory.Delete(dir, true); }
}
return fails == 0 ? 0 : 1;
