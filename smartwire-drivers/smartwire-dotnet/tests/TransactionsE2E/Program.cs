// Live proof for #155 on real appliances:
//   A. empty or blank SQL is refused and the connection stays in step;
//   B. BeginTransaction / Commit / Rollback are real and repeatable, and a
//      statement after a failed one in a transaction never reads as success;
//   C. EXPLAIN and SHOW give their notices to the caller;
//   D. a multi-statement text gives every result set and every count.
//
//   SMARTWIRE_TEST_HOSTS     comma-separated appliances
//   SMARTWIRE_TEST_USER      NPS user
//   SMARTWIRE_TEST_PASSWORD  password
//   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE
//                            (default SWTEST)
//
// The test creates the tables SWN_155_TX and SWN_155_U8 and drops them at
// the end. A second connection checks what is really committed. Exit: 0 all
// passed, 1 a check failed, 2 a variable is missing.
using System.Data;
using SmartAssociates.SmartWire;

Console.OutputEncoding = System.Text.Encoding.UTF8;
string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
string? user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER");
string? pwd = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD");
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "SWTEST";
if (string.IsNullOrEmpty(hosts) || string.IsNullOrEmpty(user) || pwd is null)
{
    Console.WriteLine("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
    return 2;
}
int totalFailed = 0;
foreach (var h in hosts.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
{
    var t = new Live(h, $"Host={h};Database={db};Username={user};Password={pwd}");
    try { t.Run(); }
    catch (Exception e) { t.Fail("unexpected error: " + e); }
    finally { t.Cleanup(); }
    Console.WriteLine($"[{h}] TransactionsE2E: {t.Passed} passed, {t.Failed} failed");
    totalFailed += t.Failed;
}
return totalFailed > 0 ? 1 : 0;

sealed class Live
{
    private readonly string _host, _cs;
    public int Passed, Failed;
    public Live(string host, string cs) { _host = host; _cs = cs; }

    public void Check(bool ok, string what)
    {
        if (ok) Passed++; else Fail(what);
    }
    public void Fail(string what) { Failed++; Console.WriteLine($"[{_host}] FAILED: {what}"); }

    SmartWireConnection Open() { var c = new SmartWireConnection(_cs); c.Open(); return c; }

    static string Err(Action a)
    {
        try { a(); return "OK"; }
        catch (SmartWireException e) { return (e.SqlState is null ? "" : $"[{e.SqlState}] ") + e.Message; }
        catch (InvalidOperationException e) { return "IOE " + e.Message; }
        catch (Exception e) { return $"BAD {e.GetType().Name}: {e.Message}"; }
    }
    static string NonQuery(SmartWireConnection c, string sql)
    {
        using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        int n = 0;
        string e = Err(() => n = cmd.ExecuteNonQuery());
        return e == "OK" ? n.ToString() : e;
    }
    static string Scalar(SmartWireConnection c, string sql)
    {
        using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        object? v = null;
        string e = Err(() => v = cmd.ExecuteScalar());
        return e == "OK" ? Convert.ToString(v) ?? "null" : "ERR " + e;
    }
    /// <summary>The committed rows, seen from a new connection.</summary>
    string Committed()
    {
        using var o = Open();
        using var cmd = o.CreateCommand();
        cmd.CommandText = "SELECT a FROM SWN_155_TX ORDER BY a";
        using var r = cmd.ExecuteReader();
        var l = new List<string>();
        while (r.Read()) l.Add(r.GetString(0));
        return string.Join(",", l);
    }

    public void Run()
    {
        using (var c = Open())
        {
            NonQuery(c, "DROP TABLE SWN_155_TX IF EXISTS");
            Check(NonQuery(c, "CREATE TABLE SWN_155_TX (a INTEGER) DISTRIBUTE ON (a)") == "0", "create SWN_155_TX");
        }
        Console.WriteLine($"[{_host}] section EmptySql");
        EmptySql();
        Console.WriteLine($"[{_host}] section ApiTransactions");
        ApiTransactions();
        Console.WriteLine($"[{_host}] section SqlTextTransactions");
        SqlTextTransactions();
        Console.WriteLine($"[{_host}] section Notices");
        Notices();
        Console.WriteLine($"[{_host}] section MultiStatement");
        MultiStatement();
        Console.WriteLine($"[{_host}] section Review169");
        Review169();
    }

    // ---- PR #169 review: rules F and G -------------------------------------
    void Review169()
    {
        using var c = Open();
        NonQuery(c, "DELETE FROM SWN_155_TX");
        // G: an InfoMessage handler that always throws changes nothing.
        c.InfoMessage += (_, _) => throw new InvalidOperationException("handler boom");
        var tx = c.BeginTransaction();
        NonQuery(c, "INSERT INTO SWN_155_TX VALUES (7)");
        string e = NonQuery(c, "EXPLAIN SELECT 1; SELECT 1/0");
        Check(!e.Contains("handler boom") && e != "0", $"G: the server error stays the thrown error: {e}");
        string i8 = NonQuery(c, "INSERT INTO SWN_155_TX VALUES (8)");
        Check(i8.StartsWith("[25P02]"), $"G: next statement gives 25P02: {i8}");
        // ServerVersion works in a failed transaction (read at Open).
        string v = "";
        string ve = Err(() => v = c.ServerVersion);
        Check(ve == "OK" && v.Contains("Release"), $"ServerVersion in a failed transaction: {ve} {v}");
        Check(Err(tx.Commit).StartsWith("[40000]"), "G: Commit gives 40000");
        Check(Committed() == "", $"G: nothing committed: {Committed()}");
        Check(NonQuery(c, "BEGIN; EXPLAIN SELECT 1") == "0" && c.InTransaction, "G: 'BEGIN; EXPLAIN' keeps the transaction open");
        NonQuery(c, "SELECT 1/0");
        Check(NonQuery(c, "COMMIT").StartsWith("[40000]"), "G: COMMIT SQL after the error gives 40000");
        // F: a second call while one runs fails fast; nothing interleaves.
        using var c2 = Open();
        // Threads race on one connection. Each call must give its own answer
        // or fail at once with "busy"; never the answer of another call.
        int busy = 0, wrong = 0;
        Parallel.For(0, 40, i =>
        {
            string r = Scalar(c2, $"SELECT {100 + i}");
            if (r.Contains("busy")) Interlocked.Increment(ref busy);
            else if (r != (100 + i).ToString()) { Interlocked.Increment(ref wrong); Console.WriteLine($"[{_host}] wrong answer for {100 + i}: {r}"); }
        });
        Check(wrong == 0, $"F: concurrent calls never get another call's answer ({busy} busy, {wrong} wrong)");
        Console.WriteLine($"[{_host}] concurrent calls: {busy} of 40 refused as busy, {wrong} wrong");
        Check(Scalar(c2, "SELECT 10") == "10", "F: the next call gets its own answer");
    }

    public void Cleanup()
    {
        try
        {
            using var c = Open();
            NonQuery(c, "DROP TABLE SWN_155_TX IF EXISTS");
            NonQuery(c, "DROP TABLE SWN_155_U8 IF EXISTS");
            string left = Scalar(c, "SELECT COUNT(*) FROM _v_object_data WHERE objname LIKE 'SWN_155%'");
            Check(left == "0", $"cleanup: no SWN_155 object remains ({left})");
        }
        catch (Exception e) { Fail("cleanup: " + e.Message); }
    }

    // ---- A ---------------------------------------------------------------
    void EmptySql()
    {
        using var c = Open();
        foreach (var blank in new[] { "", "   " })
        {
            string e = NonQuery(c, blank);
            Check(e.Contains("empty"), $"A: blank SQL [{blank}] is refused: {e}");
            Check(Scalar(c, "SELECT 42") == "42", "A: SELECT 42 after blank SQL gives 42");
            Check(Scalar(c, "SELECT 43") == "43", "A: SELECT 43 after blank SQL gives 43");
        }
        Check(NonQuery(c, "-- c") == "0", "A: comment-only SQL runs");
        Check(Scalar(c, "SELECT 44") == "44", "A: SELECT 44 after comment-only SQL");
        // the corpus steps 86-91 on one connection
        NonQuery(c, "");
        NonQuery(c, "-- only a comment");
        NonQuery(c, "DROP TABLE SWN_155_U8 IF EXISTS");
        Check(NonQuery(c, "CREATE TABLE SWN_155_U8 (n NVARCHAR(20))") == "0", "A: corpus 88 CREATE");
        Check(NonQuery(c, "INSERT INTO SWN_155_U8 VALUES ('Zażółć ćma €')") == "1", "A: corpus 89 INSERT gives 1");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT n, LENGTH(n) FROM SWN_155_U8";
            string got = "";
            string e = Err(() => { using var r = cmd.ExecuteReader(); if (r.Read()) got = r.GetString(0) + "|" + r.GetString(1); });
            Check(e == "OK" && got == "Zażółć ćma €|12", $"A: corpus 90 SELECT gives the row: {e} {got}");
        }
        Check(NonQuery(c, "DROP TABLE SWN_155_U8") == "0", "A: corpus 91 DROP");
    }

    // ---- B: the DbTransaction API ----------------------------------------
    void ApiTransactions()
    {
        using var c = Open();
        for (int i = 1; i <= 3; i++)
        {
            SmartWireTransaction? tx = null;
            string b = Err(() => tx = (SmartWireTransaction)c.BeginTransaction());
            Check(b == "OK", $"B: BeginTransaction #{i}: {b}");
            if (tx is null) return;
            Check(tx.IsolationLevel == IsolationLevel.Serializable, "B: isolation is Serializable");
            Check(NonQuery(c, $"INSERT INTO SWN_155_TX VALUES ({i})") == "1", $"B: insert {i}");
            Check(!Committed().Split(',').Contains(i.ToString()), $"B: row {i} not visible before Commit");
            Check(Err(tx.Commit) == "OK", $"B: Commit #{i}");
            Check(Committed().Split(',').Contains(i.ToString()), $"B: row {i} committed: {Committed()}");
            tx.Dispose();
        }
        using (var tx = c.BeginTransaction(IsolationLevel.ReadCommitted))
        {
            Check(tx.IsolationLevel == IsolationLevel.Serializable, "B: ReadCommitted reports Serializable");
            NonQuery(c, "INSERT INTO SWN_155_TX VALUES (10)");
            Check(Err(tx.Rollback) == "OK", "B: Rollback");
            Check(Committed() == "1,2,3", $"B: rollback removes row 10: {Committed()}");
        }
        using (var tx = c.BeginTransaction())
        {
            NonQuery(c, "INSERT INTO SWN_155_TX VALUES (11)");
        }
        Check(Committed() == "1,2,3", $"B: Dispose without Commit rolls back: {Committed()}");
        // the failed transaction
        {
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO SWN_155_TX VALUES (20)");
            string e = NonQuery(c, "SELECT 1/0");
            Check(e.Contains("Divide by 0") || e.Contains("ivide"), $"B: the server error reaches the caller: {e}");
            string i21 = NonQuery(c, "INSERT INTO SWN_155_TX VALUES (21)");
            Check(i21.StartsWith("[25P02]"), $"B: INSERT after the error fails with 25P02: {i21}");
            string s5 = Scalar(c, "SELECT 5");
            Check(s5.Contains("[25P02]"), $"B: SELECT after the error fails with 25P02: {s5}");
            string cm = Err(tx.Commit);
            Check(cm.StartsWith("[40000]"), $"B: Commit of the failed transaction fails with 40000: {cm}");
            Check(Committed() == "1,2,3", $"B: nothing of the failed transaction is committed: {Committed()}");
            Check(Scalar(c, "SELECT 6") == "6", "B: the connection works after it");
            using var tx2 = c.BeginTransaction();
            NonQuery(c, "INSERT INTO SWN_155_TX VALUES (22)");
            Check(Err(tx2.Commit) == "OK" && Committed() == "1,2,3,22", $"B: the next transaction commits: {Committed()}");
        }
        // GROOM is refused inside a transaction: the transaction fails.
        {
            var tx = c.BeginTransaction();
            string g = NonQuery(c, "GROOM TABLE SWN_155_TX");
            Check(g != "0" && !g.StartsWith("["), $"B: GROOM in a transaction gives the server error: {g}");
            Check(Err(tx.Rollback) == "OK", "B: Rollback after the GROOM error");
            Check(Scalar(c, "SELECT 7") == "7", "B: the connection works after the rollback");
        }
        // Close with an open transaction: the server rolls it back.
        {
            var c2 = Open();
            var tx = c2.BeginTransaction();
            NonQuery(c2, "INSERT INTO SWN_155_TX VALUES (30)");
            c2.Close();
            Check(Err(tx.Commit).StartsWith("[40000]"), "B: Commit after Close fails with 40000");
            Check(Committed() == "1,2,3,22", $"B: Close rolls back: {Committed()}");
        }
    }

    // ---- B: explicit SQL --------------------------------------------------
    void SqlTextTransactions()
    {
        using var c = Open();
        NonQuery(c, "DELETE FROM SWN_155_TX");
        Check(NonQuery(c, "BEGIN") == "0" && NonQuery(c, "INSERT INTO SWN_155_TX VALUES (1)") == "1"
              && NonQuery(c, "COMMIT") == "0", "B: BEGIN, INSERT, COMMIT SQL");
        Check(NonQuery(c, "BEGIN WORK") == "0" && NonQuery(c, "INSERT INTO SWN_155_TX VALUES (2)") == "1"
              && NonQuery(c, "ROLLBACK WORK") == "0", "B: BEGIN WORK, INSERT, ROLLBACK WORK SQL");
        Check(Committed() == "1", $"B: SQL text commit and rollback: {Committed()}");
        NonQuery(c, "BEGIN");
        NonQuery(c, "INSERT INTO SWN_155_TX VALUES (3)");
        string e = NonQuery(c, "SELECT 1/0");
        Check(!e.StartsWith("[") && e != "0", $"B: the error reaches the caller: {e}");
        string i4 = NonQuery(c, "INSERT INTO SWN_155_TX VALUES (4)");
        Check(i4.StartsWith("[25P02]"), $"B: INSERT after the error fails with 25P02: {i4}");
        string cm = NonQuery(c, "COMMIT");
        Check(cm.StartsWith("[40000]"), $"B: COMMIT SQL of the failed transaction fails with 40000: {cm}");
        Check(Committed() == "1", $"B: neither 3 nor 4 is committed: {Committed()}");
        Check(NonQuery(c, "INSERT INTO SWN_155_TX VALUES (6)") == "1" && Committed() == "1,6", $"B: autocommit after it: {Committed()}");
        // a nested BEGIN: the server sends a notice, the transaction stays
        NonQuery(c, "BEGIN");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "BEGIN";
            cmd.ExecuteNonQuery();
            Check(cmd.Notices.Any(n => n.Contains("already a transaction in progress")), $"B: nested BEGIN notice: {string.Join("|", cmd.Notices)}");
        }
        NonQuery(c, "INSERT INTO SWN_155_TX VALUES (7)");
        Check(NonQuery(c, "ROLLBACK") == "0" && Committed() == "1,6", $"B: one ROLLBACK ends the nested BEGIN: {Committed()}");
        Check(Err(() => c.BeginTransaction().Commit()) == "OK", "B: BeginTransaction after SQL text transactions");
        // the server's own answer when the driver did not see the error:
        // "BEGIN; SELECT 1/0" in one text
        NonQuery(c, "BEGIN; SELECT 1/0");
        Check(NonQuery(c, "INSERT INTO SWN_155_TX VALUES (8)").StartsWith("[25P02]"), "B: after 'BEGIN; error' the transaction is failed");
        Check(NonQuery(c, "ROLLBACK") == "0" && Scalar(c, "SELECT 9") == "9", "B: ROLLBACK SQL ends the failed transaction");
    }

    // ---- C ---------------------------------------------------------------
    void Notices()
    {
        using var c = Open();
        var events = new List<string>();
        c.InfoMessage += (_, a) => events.Add(a.Message);
        foreach (var sql in new[] { "EXPLAIN SELECT 1", "EXPLAIN VERBOSE SELECT a FROM SWN_155_TX", "SHOW DATESTYLE", "SHOW TRANSACTION ISOLATION LEVEL" })
        {
            using var cmd = c.CreateCommand();
            cmd.CommandText = sql;
            int fc = -1;
            IReadOnlyList<string> rn = Array.Empty<string>();
            string e = Err(() => { using var r = (SmartWireDataReader)cmd.ExecuteReader(); fc = r.FieldCount; rn = r.Notices; });
            Check(e == "OK" && fc == 0, $"C: ExecuteReader of {sql}: {e}, FieldCount {fc}");
            Check(rn.Count > 0 && cmd.Notices.Count > 0, $"C: {sql} notices on the reader and the command: {rn.Count}");
            events.Clear();
            Check(NonQuery(c, sql) == "0", $"C: ExecuteNonQuery of {sql}");
            Check(c.Notices.Count > 0 && events.Count == 1, $"C: {sql} through ExecuteNonQuery: Connection.Notices and InfoMessage");
            Console.WriteLine($"[{_host}] {sql} -> {string.Join(" / ", c.Notices).Replace("\n", " ")[..Math.Min(120, string.Join(" / ", c.Notices).Length)]}");
        }
        string iso = string.Join(" ", c.Notices);
        Check(iso.Contains("SERIALIZABLE", StringComparison.OrdinalIgnoreCase), $"C: SHOW TRANSACTION ISOLATION LEVEL says SERIALIZABLE: {iso}");
    }

    // ---- D ---------------------------------------------------------------
    void MultiStatement()
    {
        using var c = Open();
        NonQuery(c, "DELETE FROM SWN_155_TX");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT 1 AS x; SELECT 2 AS y";
            using var r = cmd.ExecuteReader();
            Check(r.GetName(0) == "X" && r.Read() && r.GetInt32(0) == 1 && !r.Read(), "D: first set x=1");
            Check(r.NextResult() && r.GetName(0) == "Y" && r.Read() && r.GetInt32(0) == 2, "D: NextResult gives y=2");
            Check(!r.NextResult() && r.RecordsAffected == -1, "D: two sets only, RecordsAffected -1");
        }
        Check(NonQuery(c, "INSERT INTO SWN_155_TX VALUES (1); SELECT COUNT(*) FROM SWN_155_TX") == "1", "D: ExecuteNonQuery keeps the INSERT count");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "INSERT INTO SWN_155_TX VALUES (2); INSERT INTO SWN_155_TX VALUES (3); SELECT COUNT(*) FROM SWN_155_TX";
            using var r = cmd.ExecuteReader();
            Check(r.RecordsAffected == 2, $"D: RecordsAffected sums the INSERTs: {r.RecordsAffected}");
            Check(r.Read() && r.GetInt64(0) == 3, "D: the COUNT set follows");
        }
        // real-table scans (dbos tuples) in one text
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT a FROM SWN_155_TX ORDER BY a; SELECT a * 10 AS b FROM SWN_155_TX ORDER BY a";
            using var r = cmd.ExecuteReader();
            var s1 = new List<int>(); var s2 = new List<int>();
            while (r.Read()) s1.Add(r.GetInt32(0));
            bool more = r.NextResult();
            while (more && r.Read()) s2.Add(r.GetInt32(0));
            Check(string.Join(",", s1) == "1,2,3" && string.Join(",", s2) == "10,20,30", $"D: two table scans: {string.Join(",", s1)} / {string.Join(",", s2)}");
        }
        Check(Scalar(c, "SELECT 1; SELECT 2") == "1", "D: ExecuteScalar gives the first set");
        string e = NonQuery(c, "SELECT 1; SELECT 1/0; SELECT 3");
        Check(!e.StartsWith("[") && e != "0", $"D: an error in statement 2 is raised: {e}");
        Check(Scalar(c, "SELECT 42") == "42", "D: the connection stays in step");
    }
}
