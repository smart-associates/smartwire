// Live E2E against both appliance generations: connect+auth, typed
// real-table decode (dbos), NULL handling, injection-safe @params,
// external-table unload+reload round-trip, executeNonQuery counts.
using SmartAssociates.SmartWire;

Console.OutputEncoding = System.Text.Encoding.UTF8;
// Hosts come from the environment so no lab address is committed.
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" dotnet run
string hostsEnv = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS") ?? "";
if (string.IsNullOrEmpty(hostsEnv))
{
    Console.WriteLine("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
    return 2;
}
bool fail = false;
foreach (var host in hostsEnv.Split(','))
{
    try { Run(host); Console.WriteLine($"[{host}] [OK]"); }
    catch (Exception e) { Console.WriteLine($"[{host}] [FAIL] {e.Message}"); fail = true; }
}
return fail ? 1 : 0;

static void Run(string host)
{
    using var conn = new SmartWireConnection(
        $"Host={host};Database=DEVELOPMENT;Username=admin;Password=password");
    conn.Open();

    void Exec(string sql) { using var c = conn.CreateCommand(); c.CommandText = sql; c.ExecuteNonQuery(); }
    void TryExec(string sql) { try { Exec(sql); } catch (SmartWireException) { } }

    // typed real-table decode (dbos) incl. LATIN9/UTF-8 + NULL
    TryExec("DROP TABLE dotnet_e2e_t");
    Exec("CREATE TABLE dotnet_e2e_t (i1 byteint, i8 bigint, f8 double precision, " +
         "num numeric(12,3), big numeric(30,5), b bool, d date, t time, ts timestamp, " +
         "ch char(6), vc varchar(20), nvc nvarchar(20), nul int)");
    using (var c = conn.CreateCommand())
    {
        c.CommandText = "INSERT INTO dotnet_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, " +
            "1234567890123456789.98765, true, '2026-07-22', '13:45:06', " +
            "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)";
        if (c.ExecuteNonQuery() != 1) throw new Exception("insert count != 1");
    }
    using (var c = conn.CreateCommand())
    {
        c.CommandText = "SELECT * FROM dotnet_e2e_t";
        using var r = c.ExecuteReader();
        if (!r.Read()) throw new Exception("no row");
        string[] want = { "7", "9000000000", "2.25", "1234.567", "1234567890123456789.98765",
                          "true", "2026-07-22", "13:45:06", "2026-07-22 13:45:06.5",
                          "ab    ", "café €", "数据 €" };
        for (int i = 0; i < want.Length; i++)
        {
            string got = r.GetString(i);
            if (got != want[i]) throw new Exception($"col{i + 1}: want [{want[i]}] got [{got}]");
        }
        if (!r.IsDBNull(12)) throw new Exception("col13 expected NULL");
        if (r.GetInt64(1) != 9000000000L) throw new Exception("GetInt64");
        if (r.GetDecimal(3) != 1234.567m) throw new Exception("GetDecimal");
    }

    // injection-safe @params
    using (var c = conn.CreateCommand())
    {
        c.CommandText = "SELECT @name::varchar(40) AS a, @num::int AS b";
        ((SmartWireParameterCollection)c.Parameters).AddWithValue("@name", "o'brien; DROP TABLE x--");
        ((SmartWireParameterCollection)c.Parameters).AddWithValue("@num", 2026);
        using var r = c.ExecuteReader();
        r.Read();
        if (r.GetString(0) != "o'brien; DROP TABLE x--") throw new Exception("param str");
        if (r.GetInt32(1) != 2026) throw new Exception("param int");
    }

    // GH #4 -- a NUL in a parameter must be REFUSED, not silently truncate the
    // statement on the wire. Negative test: the exception IS the pass condition.
    using (var c = conn.CreateCommand())
    {
        c.CommandText = "SELECT @name::varchar(40) AS a";
        ((SmartWireParameterCollection)c.Parameters).AddWithValue("@name", "a\0b");
        bool refused = false;
        try { using var r = c.ExecuteReader(); r.Read(); }
        catch (ArgumentException e) when (e.Message.Contains("NUL byte")) { refused = true; }
        if (!refused) throw new Exception("GH #4: a NUL parameter was ACCEPTED; it must be rejected");
    }
    // ...and the connection stays usable: the value is refused client-side, so
    // nothing reached the wire and there is nothing to drain.
    using (var c = conn.CreateCommand())
    {
        c.CommandText = "SELECT 1";
        using var r = c.ExecuteReader();
        if (!r.Read() || r.GetInt32(0) != 1)
            throw new Exception("GH #4: connection unusable after a rejected NUL");
    }

    // external tables round-trip
    string f = $"/tmp/dotnet_exttab_{host.Replace('.', '_')}.dat";
    File.Delete(f);
    Exec($"CREATE EXTERNAL TABLE '{f}' USING (REMOTESOURCE 'jdbc' DELIMITER '|' ENCODING 'internal') " +
         "AS SELECT i8, nvc FROM dotnet_e2e_t");
    TryExec("DROP TABLE dotnet_e2e_dst");
    Exec("CREATE TABLE dotnet_e2e_dst (i8 bigint, nvc nvarchar(20))");
    Exec($"INSERT INTO dotnet_e2e_dst SELECT * FROM EXTERNAL '{f}' (i8 bigint, nvc nvarchar(20)) " +
         "USING (REMOTESOURCE 'jdbc' DELIMITER '|' ENCODING 'internal')");
    using (var c = conn.CreateCommand())
    {
        c.CommandText = "SELECT i8, nvc FROM dotnet_e2e_dst";
        using var r = c.ExecuteReader();
        r.Read();
        if (r.GetInt64(0) != 9000000000L || r.GetString(1) != "数据 €")
            throw new Exception($"exttab round-trip: {r.GetInt64(0)} {r.GetString(1)}");
    }
    File.Delete(f);
    Exec("DROP TABLE dotnet_e2e_t");
    Exec("DROP TABLE dotnet_e2e_dst");
}
