// Live proof of #789: NCHAR(10) with an emoji or U+FEFF reads as 10 characters.
// Needs SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
// SMARTWIRE_TEST_DB (default SWTEST). Makes only T789_NC and drops it.
using System.Text;
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "SWTEST";
int fails = 0;
foreach (var host in hosts.Split(','))
{
    using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass};TcpKeepalive=no");
    c.Open();
    void Exec(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
    try { Exec("DROP TABLE T789_NC"); } catch (SmartWireException) { }
    Exec("CREATE TABLE T789_NC (ID INT, NC NCHAR(10))");
    try
    {
        Exec("INSERT INTO T789_NC VALUES (1, unichr(128512)||'x')");
        Exec("INSERT INTO T789_NC VALUES (2, unichr(65279)||'bom')");
        Exec("INSERT INTO T789_NC VALUES (3, 'ab')");
        using var cmd = c.CreateCommand(); cmd.CommandText = "SELECT ID, NC FROM T789_NC ORDER BY ID";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            string s = r.GetString(1);
            int n = s.EnumerateRunes().Count();
            bool ok = n == 10;
            if (!ok) fails++;
            Console.WriteLine($"{(ok ? "ok  " : "FAIL")} id={r.GetInt32(0)} characters={n}");
        }
    }
    finally { Exec("DROP TABLE T789_NC"); }
}
return fails == 0 ? 0 : 1;
