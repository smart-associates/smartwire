// Live proof of #656: an unload refuses to replace an existing client file,
// the session survives, and UnloadOverwrite=true replaces the file. Uses
// SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and
// SMARTWIRE_TEST_DB (required). Makes only T656G_DN and drops it.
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
        // UnloadTimestamp: a taken name gives NAME.YYYYMMDD-HHMMSS (local time).
        {
            using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass};UnloadTimestamp=true");
            c.Open();
            void Exec(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
            try { Exec("DROP TABLE T656G_DNT"); } catch (SmartWireException) { }
            Exec("CREATE TABLE T656G_DNT (i INT)");
            Exec("INSERT INTO T656G_DNT VALUES (5)");
            string t = Path.Combine(dir, "t656t.txt");
            File.WriteAllText(t, "KEEP-ME\n");
            Exec($"CREATE EXTERNAL TABLE '{t}' USING (REMOTESOURCE 'dotnet' DELIMITER '|') AS SELECT * FROM T656G_DNT");
            var made = Directory.GetFiles(dir, "t656t.txt.*").Where(f => Path.GetFileName(f).Length == "t656t.txt.".Length + 15).ToList();
            bool ok = made.Count == 1 && File.ReadAllText(made[0]) == "5\n" && File.ReadAllText(t) == "KEEP-ME\n"
                && c.Notices.Any(n => n.Contains(made[0]));
            if (!ok) fails++;
            Console.WriteLine($"{(ok ? "ok  " : "FAIL")} host{hostNo} timestamp: rows in {string.Join(",", made.Select(Path.GetFileName))}");
            Exec("DROP TABLE T656G_DNT");
        }
        // Log rule: two loads with the same log name; the second log goes to
        // name.2 and a WARNING notice names it.
        {
            using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass};LocalDataDir={dir}");
            c.Open();
            void Exec(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
            string data = Path.Combine(dir, "in.txt");
            File.WriteAllText(data, "1\n2\n");
            try { Exec("DROP TABLE T656G_DNL"); } catch (SmartWireException) { }
            Exec("CREATE TABLE T656G_DNL (i INT)");
            string load = $"INSERT INTO T656G_DNL SELECT * FROM EXTERNAL '{data}' (i INT) USING (REMOTESOURCE 'dotnet' DELIMITER '|' LOGDIR '{dir}')";
            Exec(load);
            Exec(load);
            var notes = c.Notices.ToList();
            bool two = Directory.GetFiles(dir).Any(f => f.EndsWith(".nzlog.2"));
            bool named = notes.Any(n => n.Contains(".nzlog.2"));
            if (!(two && named)) fails++;
            Console.WriteLine($"{(two && named ? "ok  " : "FAIL")} host{hostNo} log rule: second log in .nzlog.2, notice names it{(two && named ? "" : "  [file=" + two + " notices=" + string.Join("|", notes) + "]")}");
            Exec("DROP TABLE T656G_DNL");
        }
    }
    catch (Exception e) { fails++; Console.WriteLine($"FAIL host{hostNo}: {e.GetType().Name}: {e.Message}"); }
    finally { Directory.Delete(dir, true); }
}
return fails == 0 ? 0 : 1;
