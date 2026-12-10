// Live proof of #816 (streaming reader) and #817 (SQLSTATE).
// Needs SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
// SMARTWIRE_TEST_DB (default SWTEST). SMARTWIRE_TEST_HEAVY_HOSTS names the
// hosts that may run the 1M-row and cancel checks (never NPS 7.2: #188).
// Makes only T816N_SMALL and T816N_BIG and drops them.
using System.Diagnostics;
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
var heavy = (Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HEAVY_HOSTS") ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries);
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "SWTEST";
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"{(ok ? "ok  " : "FAIL")} {what}"); }
foreach (var host in hosts.Split(','))
{
    hostNo++;
    bool big = heavy.Contains(host);
    Console.WriteLine($"-- host {hostNo} (heavy checks: {big})");
    using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass};TcpKeepalive=no");
    c.Open();
    void Exec(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
    object? Scalar(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }
    // #817
    try { Scalar("select * from t816n_no_such_tab"); Check(false, "#817 missing table throws"); }
    catch (SmartWireException e) { Check(e.SqlState == "42P01" && e.Message.StartsWith("ERROR:"), $"#817 missing table: SqlState {e.SqlState}, text unchanged: {e.Message}"); }
    try { Scalar("select 1/0"); Check(false, "#817 divide by zero throws"); }
    catch (SmartWireException e) { Check(e.SqlState == "22012", $"#817 divide by 0: SqlState {e.SqlState}"); }
    // #816 small: early dispose after 10 rows, then the next statement.
    try { Exec("DROP TABLE T816N_SMALL"); } catch (SmartWireException) { }
    Exec("CREATE TABLE T816N_SMALL (ID INT)");
    try
    {
        Exec("INSERT INTO T816N_SMALL VALUES (1)");
        for (int i = 0; i < 6; i++) Exec($"INSERT INTO T816N_SMALL SELECT ID + {1 << i} FROM T816N_SMALL");
        Check(Convert.ToInt64(Scalar("SELECT COUNT(*) FROM T816N_SMALL")) == 64, "#816 small table has 64 rows");
        int got = 0;
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT ID FROM T816N_SMALL ORDER BY ID";
            using var r = cmd.ExecuteReader();
            while (got < 10 && r.Read()) got++;
            try { Scalar("SELECT 1"); Check(false, "#816 busy while reader open"); }
            catch (SmartWireException e) { Check(e.Message.Contains("data reader is open"), "#816 busy error while the reader is open"); }
        }
        Check(got == 10, "#816 read 10 rows, then disposed");
        Check(Convert.ToInt32(Scalar("SELECT 42")) == 42, "#816 the next statement after the early dispose reads its own answer");
        // the same inside a transaction: the transaction survives
        using (var tx = c.BeginTransaction())
        {
            using (var cmd = c.CreateCommand())
            {
                cmd.CommandText = "SELECT ID FROM T816N_SMALL ORDER BY ID";
                using var r = cmd.ExecuteReader();
                r.Read(); r.Read();
            }
            Exec("INSERT INTO T816N_SMALL VALUES (1000)");
            tx.Commit();
        }
        Check(Convert.ToInt64(Scalar("SELECT COUNT(*) FROM T816N_SMALL")) == 65, "#816 early dispose in a transaction keeps the transaction");
    }
    finally { Exec("DROP TABLE T816N_SMALL"); }
    // #816 DrainTimeout (owner decision 2026-12-09): an early Close drains
    // with no cancel and no error; Connection.Close with an open reader too.
    // Small table T816D_NET only (safe on NPS 7.2).
    try { Exec("DROP TABLE T816D_NET"); } catch (SmartWireException) { }
    Exec("CREATE TABLE T816D_NET (ID INT)");
    try
    {
        Exec("INSERT INTO T816D_NET VALUES (1)");
        for (int i = 0; i < 6; i++) Exec($"INSERT INTO T816D_NET SELECT ID + {1 << i} FROM T816D_NET");
        using (var d = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass};DrainTimeout=5"))
        {
            d.Open();
            Check(d.DrainTimeoutSeconds == 5, "#816 DrainTimeout=5 is read");
            using var cmd = d.CreateCommand();
            cmd.CommandText = "SELECT ID FROM T816D_NET ORDER BY ID";
            string err = "no error";
            try { using var r = cmd.ExecuteReader(); r.Read(); r.Read(); r.Read(); r.Close(); }
            catch (Exception e) { err = e.Message; }
            Check(err == "no error", $"#816 an early Close after 3 of 64 rows drains with no error: {err}");
            cmd.CommandText = "SELECT 42";
            Check(Convert.ToInt32(cmd.ExecuteScalar()) == 42, "#816 the next statement after the drain");
            cmd.CommandText = "SELECT ID FROM T816D_NET ORDER BY ID";
            var open = cmd.ExecuteReader();
            open.Read();
            var sw = Stopwatch.StartNew();
            d.Close();
            Check(sw.ElapsedMilliseconds < 10000, $"#816 Connection.Close with an open reader drains and ends ({sw.ElapsedMilliseconds} ms)");
            open.Dispose();
        }
        Check(Convert.ToInt64(Scalar("SELECT COUNT(*) FROM T816D_NET")) == 64, "#816 the server is still fine after the drains");
    }
    finally { Exec("DROP TABLE T816D_NET"); }
    if (!big) continue;
    // #816 heavy: 1M rows with flat memory, and a token cancel mid-stream.
    try { Exec("DROP TABLE T816N_BIG"); } catch (SmartWireException) { }
    Exec("CREATE TABLE T816N_BIG (ID INT) DISTRIBUTE ON RANDOM");
    try
    {
        Exec("INSERT INTO T816N_BIG VALUES (1)");
        for (int i = 0; i < 20; i++) Exec($"INSERT INTO T816N_BIG SELECT ID + {1 << i} FROM T816N_BIG");
        long total = Convert.ToInt64(Scalar("SELECT COUNT(*) FROM T816N_BIG"));
        Check(total == 1 << 20, $"#816 big table has {total} rows");
        long before = GC.GetTotalMemory(true), peak = 0, n = 0, sum = 0;
        var sw = Stopwatch.StartNew();
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT ID FROM T816N_BIG";
            using var r = cmd.ExecuteReader();
            while (r.Read()) { n++; sum += r.GetInt32(0); if (n % 100000 == 0) peak = Math.Max(peak, GC.GetTotalMemory(true) - before); }
        }
        Console.WriteLine($"#816 {n} rows in {sw.ElapsedMilliseconds} ms; managed heap growth at most {peak / 1024} KiB; process peak working set {Process.GetCurrentProcess().PeakWorkingSet64 / (1024 * 1024)} MiB");
        Check(n == total && sum == total * (total + 1) / 2, "#816 every row arrives once");
        Check(peak < 16L * 1024 * 1024, "#816 memory stays flat");
        // PR #821 review: a slow caller is never timed out.
        {
            int slow = 0;
            string err = "none";
            sw.Restart();
            try
            {
                using var cmd = c.CreateCommand();
                cmd.CommandText = "SELECT ID FROM T816N_BIG WHERE ID <= 8192";
                cmd.CommandTimeout = 2;
                using var r = cmd.ExecuteReader();
                while (r.Read()) if (++slow % 1000 == 0) Thread.Sleep(400);
            }
            catch (SmartWireException e) { err = $"{e.SqlState} {e.Message}"; }
            Console.WriteLine($"#816 slow caller: {slow} rows in {sw.ElapsedMilliseconds} ms, error {err}");
            Check(slow == 8192 && err == "none", "#816 a slow caller with CommandTimeout 2 reads every row");
        }
        // token cancel during ReadAsync
        int got = 0;
        string how = "no cancel";
        sw.Restart();
        using (var cts = new CancellationTokenSource())
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT A.ID FROM T816N_BIG A CROSS JOIN (SELECT 1 AS K UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4) B";
            try
            {
                using var r = await cmd.ExecuteReaderAsync();
                while (await r.ReadAsync(cts.Token)) if (++got == 1000) cts.Cancel();
            }
            catch (OperationCanceledException e) { how = e.GetType().Name; }
        }
        Console.WriteLine($"#816 cancel: {how} after {got} rows, {sw.ElapsedMilliseconds} ms");
        Check(how.Contains("Cancel"), "#816 ReadAsync token cancel ends the stream with a cancel");
        Check(c.State == System.Data.ConnectionState.Open && Convert.ToInt32(Scalar("SELECT 43")) == 43, "#816 the connection stays usable after the token cancel");
    }
    finally { Exec("DROP TABLE T816N_BIG"); }
}
return fails == 0 ? 0 : 1;
