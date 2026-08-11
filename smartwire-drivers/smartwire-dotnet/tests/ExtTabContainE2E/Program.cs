// Live proof of external-table path containment (GH #5), both generations.
//
// Negative-paired throughout: an allowed unload must still work, and a path
// outside the allowlist must be REFUSED with nothing written. The traversal case
// matters most — a naive string-prefix check passes "..", and a sibling directory
// sharing the prefix, so those are tested explicitly.
//
//   SMARTWIRE_TEST_HOSTS="a,b" dotnet run
using SmartAssociates.SmartWire;

string hostsEnv = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS") ?? "";
if (string.IsNullOrEmpty(hostsEnv))
{
    Console.WriteLine("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
    return 2;
}
int failures = 0;

foreach (var host in hostsEnv.Split(','))
{
    string dir = Path.Combine(Path.GetTempPath(), $"sw_allowed_{Environment.ProcessId}_{host.Replace('.', '_')}");
    Directory.CreateDirectory(dir);
    string inside = Path.Combine(dir, "unload.dat");
    string outside = Path.Combine(Path.GetTempPath(), $"sw_escape_{Environment.ProcessId}.dat");
    string sibling = dir + "evil";           // shares the prefix, is NOT inside
    Directory.CreateDirectory(sibling);
    string siblingFile = Path.Combine(sibling, "unload.dat");
    string traverse = Path.Combine(dir, "..", $"sw_traverse_{Environment.ProcessId}.dat");

    using var conn = new SmartWireConnection(
        $"Host={host};Database=DEVELOPMENT;Username=admin;Password=password;LocalDataDir={dir}");
    conn.Open();

    void Exec(string sql)
    {
        using var c = conn.CreateCommand();
        c.CommandText = sql;
        c.ExecuteNonQuery();
    }
    void TryExec(string sql) { try { Exec(sql); } catch { } }

    TryExec("DROP TABLE dn_contain_t");
    Exec("CREATE TABLE dn_contain_t (i int, v varchar(10))");
    Exec("INSERT INTO dn_contain_t VALUES (1, 'a')");

    string Unload(string p) =>
        $"CREATE EXTERNAL TABLE '{p}' USING (REMOTESOURCE 'jdbc' DELIMITER '|' "
      + "ENCODING 'internal') AS SELECT i, v FROM dn_contain_t";

    // inside the allowlist: must work exactly as before
    try
    {
        Exec(Unload(inside));
        if (File.Exists(inside) && new FileInfo(inside).Length > 0)
            Console.WriteLine($"[{host}] [OK] unload inside LocalDataDir -> written normally");
        else { Console.WriteLine($"[{host}] [FAIL] unload inside LocalDataDir -> no data file"); failures++; }
    }
    catch (Exception e) { Console.WriteLine($"[{host}] [FAIL] unload inside -> {e.Message}"); failures++; }

    // each of these must be refused, with nothing written
    foreach (var (label, path) in new[]
             {
                 ("outside LocalDataDir", outside),
                 ("sibling sharing the prefix", siblingFile),
                 ("..-traversal", traverse),
             })
    {
        if (File.Exists(path)) File.Delete(path);
        try
        {
            Exec(Unload(path));
            Console.WriteLine($"[{host}] [FAIL] {label} -> the unload was ALLOWED");
            failures++;
        }
        catch (SmartWireException e) when (e.Message.Contains("outside the configured LocalDataDir"))
        {
            if (File.Exists(path))
            { Console.WriteLine($"[{host}] [FAIL] {label} -> refused but the file was created"); failures++; }
            else Console.WriteLine($"[{host}] [OK] {label} -> refused, nothing written");
        }
        catch (Exception e) { Console.WriteLine($"[{host}] [FAIL] {label} -> wrong error: {e.Message}"); failures++; }
    }

    // the connection must still be usable: a refusal is carried to 'Z', not
    // abandoned mid-message, so the NEXT statement must behave normally.
    try
    {
        using var c = conn.CreateCommand();
        c.CommandText = "SELECT 1";
        if (Convert.ToInt32(c.ExecuteScalar()) == 1)
            Console.WriteLine($"[{host}] [OK] connection still in sync after refusals");
        else { Console.WriteLine($"[{host}] [FAIL] connection desynced after refusals"); failures++; }
    }
    catch (Exception e) { Console.WriteLine($"[{host}] [FAIL] connection unusable after refusals -> {e.Message}"); failures++; }

    TryExec("DROP TABLE dn_contain_t");
    try { File.Delete(inside); Directory.Delete(dir, true); Directory.Delete(sibling, true); } catch { }
}

Console.WriteLine(failures == 0 ? "\nall checks passed" : $"\n{failures} CHECK(S) FAILED");
return failures == 0 ? 0 : 1;
