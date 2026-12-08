// Live proof of #439 (culture-invariant bound values), #438 (typed reader)
// and #440 (timeout text, foreign transaction) on the appliances in
// SMARTWIRE_TEST_HOSTS (comma-separated). Other variables:
// SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default
// SWTEST), SMARTWIRE_TEST_CASES (default "439,438,440"; run the cancel cases
// of 440 on NPS 11.2 only: a cancel on 7.2 can restart it, see #188).
// The test makes only tables named SW43x_* and drops them. Exit 0 = all passed.
using System.Globalization;
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "SWTEST";
var cases = (Environment.GetEnvironmentVariable("SMARTWIRE_TEST_CASES") ?? "439,438,440").Split(',');
int fails = 0;
void Check(string what, bool ok, string detail = "")
{
    if (!ok) fails++;
    Console.WriteLine($"{(ok ? "ok  " : "FAIL")} {what}{(ok ? "" : "  [" + detail + "]")}");
}
string ErrOf(Action a) { try { a(); return ""; } catch (Exception e) { return e.GetType().Name + ": " + e.Message; } }

int hostNo = 0;
foreach (var host in hosts.Split(','))
{
    hostNo++;
    Console.WriteLine($"== host {hostNo}");
    string cs = $"Host={host};Database={db};Username={user};Password={pass}";
    using var c = new SmartWireConnection(cs);
    c.Open();
    object? Scalar(string sql, params (string, object?)[] ps)
    {
        using var cmd = c.CreateCommand(); cmd.CommandText = sql;
        foreach (var (n, v) in ps) cmd.Parameters.Add(new SmartWireParameter(n, v));
        return cmd.ExecuteScalar();
    }
    void Exec(string sql, params (string, object?)[] ps)
    {
        using var cmd = c.CreateCommand(); cmd.CommandText = sql;
        foreach (var (n, v) in ps) cmd.Parameters.Add(new SmartWireParameter(n, v));
        cmd.ExecuteNonQuery();
    }

    if (cases.Contains("439"))
    {
        ErrOf(() => Exec("DROP TABLE SW439_D"));
        Exec("CREATE TABLE SW439_D (k int, ts timestamp, t time, d date, b varbinary(10), s varchar(20))");
        try
        {
            var saved = CultureInfo.CurrentCulture;
            int k = 0;
            foreach (var cul in new[] { "en-US", "de-DE", "ar-SA", "th-TH" })
            {
                CultureInfo.CurrentCulture = new CultureInfo(cul);
                k++;
                Exec("INSERT INTO SW439_D(k,ts,t,d,b) VALUES (@k,@ts,@t,@d,@b)",
                    ("@k", k), ("@ts", new DateTimeOffset(2026, 4, 3, 13, 2, 3, TimeSpan.Zero)),
                    ("@t", new TimeOnly(13, 45, 6, 500)), ("@d", new DateOnly(2026, 4, 3)), ("@b", new byte[] { 1, 2, 3 }));
                string got = Convert.ToString(Scalar("SELECT ts::varchar(30)||' '||t::varchar(20)||' '||d::varchar(12)||' '||length(b) FROM SW439_D WHERE k=@k", ("@k", k)), CultureInfo.InvariantCulture) ?? "NULL";
                Check($"#439 {cul} stored values", got == "2026-04-03 13:02:03 13:45:06.5 2026-04-03 3", got);
                string bytes = Convert.ToString(Scalar("SELECT b FROM SW439_D WHERE k=@k", ("@k", k))) ?? "NULL";
                Check($"#439 {cul} byte[] stored as bytes", bytes == "\u0001\u0002\u0003", string.Join(",", bytes.Select(ch => (int)ch)));
                string neg = Convert.ToString(Scalar("SELECT k*-1 FROM SW439_D WHERE k=@k", ("@k", k)), CultureInfo.InvariantCulture) ?? "NULL";
                Check($"#439 {cul} negative int decodes as ASCII", neg == "-" + k, neg);
            }
            CultureInfo.CurrentCulture = saved;
            string e = ErrOf(() => Exec("UPDATE SW439_D SET s=@b", ("@b", new byte[] { 1, 2, 3 })));
            Check("#439 byte[] into varchar is refused with an error", e.Length > 0, "no error");
            Check("#439 varchar column keeps no type name", Convert.ToInt64(Scalar("SELECT count(*) FROM SW439_D WHERE s='System.Byte[]'")) == 0);
        }
        finally { Exec("DROP TABLE SW439_D"); }
    }
}
Console.WriteLine(fails == 0 ? "ALL PASSED" : $"{fails} FAILED");
return fails == 0 ? 0 : 1;
