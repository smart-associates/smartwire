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
                // #438: a VARBINARY is read as text here; #528 makes it byte[].
                object? bv = Scalar("SELECT b FROM SW439_D WHERE k=@k", ("@k", k));
                byte[] bytes = bv as byte[] ?? (bv as string ?? "").Select(ch => (byte)ch).ToArray();
                Check($"#439 {cul} byte[] stored as bytes", bytes.SequenceEqual(new byte[] { 1, 2, 3 }), string.Join(",", bytes));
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

    if (cases.Contains("438"))
    {
        ErrOf(() => Exec("DROP TABLE SW438_T"));
        Exec("CREATE TABLE SW438_T (i int, ts timestamp, bt byteint, s varchar(20), n numeric(12,3), b boolean, d date, t time, l bigint, f double precision)");
        try
        {
            Exec("INSERT INTO SW438_T VALUES (1,'2026-07-22 13:45:06.5',-5,'',3.125,true,'2026-07-22','13:45:06',-8,2.5)");
            using (var cmd = c.CreateCommand())
            {
                cmd.CommandText = "SELECT i,ts,bt,s,n,b,d,t,l,f FROM SW438_T";
                using var r = (SmartWireDataReader)cmd.ExecuteReader();
                Check("#438 a row", r.Read());
                for (int i = 0; i < r.FieldCount; i++)
                {
                    var v = r.GetValue(i);
                    Check($"#438 {r.GetName(i)} ({r.GetDataTypeName(i)}) GetValue type matches GetFieldType", v.GetType() == r.GetFieldType(i), $"{v.GetType().Name} vs {r.GetFieldType(i).Name}");
                }
                Check("#438 GetFieldValue<int>", r.GetFieldValue<int>(0) == 1);
                Check("#438 TIMESTAMP value", r.GetFieldValue<DateTime>(1) == new DateTime(2026, 7, 22, 13, 45, 6, 500), r.GetValue(1).ToString()!);
                Check("#438 BYTEINT value", r.GetFieldValue<short>(2) == -5);
                Check("#438 GetChar of '' is InvalidCastException", ErrOf(() => r.GetChar(3)).StartsWith("InvalidCastException"));
                Check("#438 GetDateTime of TIME is InvalidCastException", ErrOf(() => r.GetDateTime(7)).StartsWith("InvalidCastException"));
                Check("#438 TIME is TimeSpan", r.GetTimeSpan(7) == new TimeSpan(13, 45, 6));
                var sch = r.GetSchemaTable();
                Check("#438 GetSchemaTable", sch is not null && sch.Rows.Count == 10);
                r.Close();
                Check("#438 IsClosed after Close", r.IsClosed);
                Check("#438 Read after Close throws", ErrOf(() => r.Read()).StartsWith("InvalidOperationException"));
            }
            using (var cmd = c.CreateCommand())
            {
                cmd.CommandText = "SELECT i,ts,s FROM SW438_T";
                var table = new System.Data.DataTable();
                using (var r = cmd.ExecuteReader()) table.Load(r);
                Check("#438 DataTable.Load", table.Rows.Count == 1 && table.Columns[1].DataType == typeof(DateTime));
            }
            Check("#438 ExecuteScalar of NULL is DBNull", Scalar("SELECT NULL::int") is DBNull);
            Check("#438 ExecuteScalar of an int is Int32", Scalar("SELECT i FROM SW438_T") is int);
            Check("#438 ExecuteScalar with no row is null", Scalar("SELECT i FROM SW438_T WHERE i < 0") is null);
        }
        finally { Exec("DROP TABLE SW438_T"); }
    }

    if (cases.Contains("440"))
    {
        // A transaction of another connection is refused (both appliances).
        using (var c3 = new SmartWireConnection(cs))
        {
            c3.Open();
            var tx = c3.BeginTransaction();
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT 1";
            cmd.Transaction = tx;
            string e = ErrOf(() => cmd.ExecuteScalar());
            Check("#440 a foreign transaction is refused", e.StartsWith("InvalidOperationException"), e);
            tx.Rollback();
        }
    }
    if (cases.Contains("528"))
    {
        ErrOf(() => Exec("DROP TABLE SW528_T"));
        Exec("CREATE TABLE SW528_T (id int, vb varbinary(4), bcd date, nc nchar(4), iv interval)");
        try
        {
            Exec("INSERT INTO SW528_T VALUES (1, x'ff01', '0044-03-15 BC', 'ab', '-1 day 02:00:00')");
            Exec("INSERT INTO SW528_T VALUES (2, x'00ff00', NULL, NULL, '-3 hours')");
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT vb, bcd, nc, iv, bcd::varchar(20), iv::varchar(30) FROM SW528_T ORDER BY id";
            using var r = cmd.ExecuteReader();
            Check("#528 row 1", r.Read());
            Check("#528 VARBINARY is byte[] FF01", r.GetValue(0) is byte[] b1 && b1.SequenceEqual(new byte[] { 0xFF, 0x01 }));
            Check("#528 BC date text equals the server text", r.GetString(1) == r.GetString(4), r.GetString(1) + " vs " + r.GetString(4));
            Check("#528 GetValue of a BC date is a clear error", ErrOf(() => r.GetValue(1)).Contains("BC date"));
            Check("#528 NCHAR(4) is padded", r.GetString(2) == "ab  ", "[" + r.GetString(2) + "]");
            Check("#528 negative INTERVAL keeps its sign", r.GetString(3) == "-22:00:00", r.GetString(3) + " server " + r.GetString(5));
            Check("#528 row 2", r.Read());
            Check("#528 VARBINARY with NUL bytes", r.GetValue(0) is byte[] b2 && b2.SequenceEqual(new byte[] { 0, 0xFF, 0 }));
            Check("#528 '-3 hours' keeps its sign", r.GetString(3) == "-03:00:00", r.GetString(3));
            Check("#528 'D' row VARBINARY is byte[]", Scalar("SELECT x'ff01'::varbinary(4)") is byte[] b3 && b3.SequenceEqual(new byte[] { 0xFF, 0x01 }));
        }
        finally { Exec("DROP TABLE SW528_T"); }
    }
    if (cases.Contains("518"))
    {
        string dir = Path.Combine(Path.GetTempPath(), $"sw518_{Environment.ProcessId}_{hostNo}");
        Directory.CreateDirectory(dir);
        File.WriteAllText(Path.Combine(dir, "u1.csv"), "1|a|2024-01-01\n2|b|2024-01-02\n3|c|2024-01-03\n");
        ErrOf(() => Exec("DROP TABLE SW518_L"));
        Exec("CREATE TABLE SW518_L (id int, s varchar(40), d date)");
        try
        {
            using var lc = new SmartWireConnection(cs + $";LocalDataDir={dir}");
            lc.Open();
            using var cmd = lc.CreateCommand();
            cmd.CommandText = $"INSERT INTO SW518_L SELECT * FROM EXTERNAL '{dir}/u1.csv' (id int, s varchar(40), d date) USING (REMOTESOURCE 'dotnet' DELIMITER '|')";
            string e = ErrOf(() => cmd.ExecuteNonQuery());
            Check("#518 the load with LocalDataDir succeeds", e == "", e);
            Check("#518 3 rows, once", Convert.ToInt64(Scalar("SELECT count(*) FROM SW518_L")) == 3);
            Check("#518 the load log is inside LocalDataDir", Directory.GetFiles(dir, "*.nzlog").Length == 1, string.Join(",", Directory.GetFiles(dir)));
        }
        finally { Exec("DROP TABLE SW518_L"); Directory.Delete(dir, true); }
    }
    if (cases.Contains("440cancel"))
    {
        // NPS 11.2 only: a cancel on 7.2 can restart it (#188).
        ErrOf(() => Exec("DROP TABLE SW440_C"));
        Exec("CREATE TABLE SW440_C (a int)");
        try
        {
            Exec("INSERT INTO SW440_C VALUES (1)"); Exec("INSERT INTO SW440_C VALUES (2)");
            string from = "FROM " + string.Join(" CROSS JOIN ", Enumerable.Range(1, 32).Select(i => "SW440_C AS x" + i));
            using (var cmd = c.CreateCommand())
            {
                cmd.CommandText = "SELECT count(*) " + from;
                cmd.CommandTimeout = 3;
                string e = ErrOf(() => cmd.ExecuteScalar());
                Check("#440 the timeout says the query timeout expired", e.Contains("query timeout expired"), e);
            }
            Check("#440 the session works after the timeout", Convert.ToInt64(Scalar("SELECT count(*) FROM SW440_C")) == 2);
            using (var cmd = c.CreateCommand())
            {
                cmd.CommandText = "SELECT count(*) " + from;
                var run = Task.Run(() => ErrOf(() => cmd.ExecuteScalar()));
                Thread.Sleep(2000);
                cmd.Cancel();
                string e = run.Wait(60000) ? run.Result : "hang";
                Check("#440 Cancel() says the statement was cancelled", e.Contains("statement cancelled"), e);
            }
            Check("#440 the session works after Cancel()", Convert.ToInt64(Scalar("SELECT count(*) FROM SW440_C")) == 2);
        }
        finally { Exec("DROP TABLE SW440_C"); }
    }
}
Console.WriteLine(fails == 0 ? "ALL PASSED" : $"{fails} FAILED");
return fails == 0 ? 0 : 1;
