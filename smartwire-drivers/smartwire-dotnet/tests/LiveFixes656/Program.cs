// Live proof of #656: an unload refuses to replace an existing client file,
// the session survives, and UnloadOverwrite=true replaces the file. Uses
// SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and
// SMARTWIRE_TEST_DB (default SWTEST). Makes only T656G_DN and drops it.
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "SWTEST";
int fails = 0, hostNo = 0;
foreach (var host in hosts.Split(','))
{
    hostNo++;
    string dir = Directory.CreateTempSubdirectory("dn656_").FullName;
    string target = Path.Combine(dir, "t656.txt");
    try
    {
        foreach (var (root, overwrite) in new[] { (false, false), (true, false), (false, true) })
        {
            string cs = $"Host={host};Database={db};Username={user};Password={pass};UnloadOverwrite={overwrite}"
                      + (root ? $";LocalDataDir={dir}" : "");
            using var c = new SmartWireConnection(cs);
            c.Open();
            void Exec(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
            try { Exec("DROP TABLE T656G_DN"); } catch (SmartWireException) { }
            Exec("CREATE TABLE T656G_DN (i INT)");
            Exec("INSERT INTO T656G_DN VALUES (7)");
            File.WriteAllText(target, "KEEP-ME\n");
            string r = "OK";
            try { Exec($"CREATE EXTERNAL TABLE '{target}' USING (REMOTESOURCE 'dotnet' DELIMITER '|') AS SELECT * FROM T656G_DN"); }
            catch (SmartWireException e) { r = e.Message; }
            string body = File.ReadAllText(target);
            bool ok = overwrite ? r == "OK" && body == "7\n" : r.Contains("UnloadOverwrite") && body == "KEEP-ME\n";
            bool alive;
            try { using var q = c.CreateCommand(); q.CommandText = "SELECT 1"; alive = Convert.ToInt32(q.ExecuteScalar()) == 1; }
            catch (Exception) { alive = false; }
            if (!(ok && alive)) fails++;
            Console.WriteLine($"{(ok && alive ? "ok  " : "FAIL")} host{hostNo} root={root} overwrite={overwrite} alive={alive}{(ok ? "" : "  [" + r + "]")}");
            Exec("DROP TABLE T656G_DN");
        }
    }
    catch (Exception e) { fails++; Console.WriteLine($"FAIL host{hostNo}: {e.GetType().Name}: {e.Message}"); }
    finally { Directory.Delete(dir, true); }
}
return fails == 0 ? 0 : 1;
