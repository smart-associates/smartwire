using System.Data;
using SmartAssociates.SmartWire;
using static Wire155;

// Batch B1 (CATALOG-AND-LOAD.md section 6): the small API items that have a
// meaning in ADO.NET. DbTransaction already gives transaction(): commit on
// Commit, rollback on Dispose, no nesting. The new items are OnConnect,
// GetPoolStats, StatusMessage and CommandType.StoredProcedure.
internal static class Api6B1
{
    public static void Run()
    {
        OnConnect();
        PoolStats();
        StatusMessage();
        StoredProcedure();
    }

    // ---- OnConnect ----------------------------------------------------------------

    private static void OnConnect()
    {
        using var f = new Nps();
        int calls = 0;
        string seen = "";
        using var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=TESTDB;Username=u;Password=p")
        {
            OnConnect = conn =>
            {
                calls++;
                // The connection is open in the hook: a statement works, and the login is done.
                seen = conn.State + "/" + Scalar(conn, "SELECT 42");
            },
        };
        c.Open();
        T.Check(calls == 1 && seen == "Open/42", $"#6 OnConnect runs once, after the login, with an open connection: {calls} {seen}");
        T.Check(Scalar(c, "SELECT 1") == "1", "#6 the connection is usable after OnConnect");

        // A hook that throws: the connection is closed and the exception reaches the caller unchanged.
        using var g = new Nps();
        var boom = new ApplicationException("setup failed");
        var c2 = new SmartWireConnection($"Host=127.0.0.1;Port={g.Port};Database=TESTDB;Username=u;Password=p") { OnConnect = _ => throw boom };
        string err = Err(() => c2.Open());
        T.Check(err.Contains("BAD ApplicationException: setup failed"), $"#6 a failing OnConnect reaches the caller as it is: {err}");
        T.Check(c2.State == ConnectionState.Closed, "#6 a failing OnConnect closes the connection");
        Thread.Sleep(300);
        T.Check(g.EventList().Contains("eof"), "#6 a failing OnConnect closes the NPS session: " + string.Join(",", g.EventList()));

        // A hook that leaves a transaction open: the connection closes, Open throws.
        using var h = new Nps();
        var c3 = new SmartWireConnection($"Host=127.0.0.1;Port={h.Port};Database=TESTDB;Username=u;Password=p") { OnConnect = conn => conn.BeginTransaction() };
        string open = Err(() => c3.Open());
        T.Check(open.StartsWith("IOE OnConnect left a transaction open"), $"#6 an OnConnect that leaves a transaction open is refused: {open}");
        T.Check(c3.State == ConnectionState.Closed, "#6 the connection of a refused OnConnect is closed");
        // The hook may commit its own transaction.
        using var k = new Nps();
        using var c4 = new SmartWireConnection($"Host=127.0.0.1;Port={k.Port};Database=TESTDB;Username=u;Password=p") { OnConnect = conn => { using var tx = conn.BeginTransaction(); tx.Commit(); } };
        c4.Open();
        T.Check(c4.State == ConnectionState.Open && !c4.InTransaction, "#6 an OnConnect that commits its transaction is fine");

        // With a pool: a failed hook never puts the half set-up session into the pool; a session that
        // the pool lends again does not run the hook again.
        using var p = new Nps();
        int poolCalls = 0;
        string cs = $"Host=127.0.0.1;Port={p.Port};Database=TESTDB;Username=u;Password=p;Pooling=true;MaxPoolSize=2";
        var failing = new SmartWireConnection(cs) { OnConnect = _ => throw new ApplicationException("pool setup failed") };
        Err(() => failing.Open());
        Thread.Sleep(300);
        var after = SmartWireConnection.GetPoolStats(failing);
        T.Check(after.Idle == 0 && after.InUse == 0 && p.EventList().Contains("eof"), $"#6 a failed OnConnect session does not go into the pool: idle {after.Idle}, in use {after.InUse}");
    }

    // ---- GetPoolStats -------------------------------------------------------------

    private static void PoolStats()
    {
        using var f = new Nps();
        string cs = $"Host=127.0.0.1;Port={f.Port};Database=TESTDB;Username=u;Password=p;Pooling=true;MaxPoolSize=1;PoolTimeout=0";
        int hook = 0;
        var a = new SmartWireConnection(cs) { OnConnect = _ => hook++ };
        T.Check(SmartWireConnection.GetPoolStats(a) == new SmartWirePoolStats(0, 0, 0, 0, 0, 0), "#6 the pool of a string with no Open yet gives all zero");
        a.Open();
        var s1 = SmartWireConnection.GetPoolStats(a);
        T.Check(s1.Size == 1 && s1.InUse == 1 && s1.Idle == 0 && s1.MaxSize == 1 && s1.Waits == 0 && s1.Timeouts == 0, $"#6 one session in use: {s1}");
        // The slot is taken, PoolTimeout is 0: the second Open waits (counts) and times out (counts).
        var b = new SmartWireConnection(cs);
        string err = Err(() => b.Open());
        var s2 = SmartWireConnection.GetPoolStats(a);
        T.Check(err.Contains("connection pool exhausted") && s2.Waits == 1 && s2.Timeouts == 1, $"#6 a wait and a timeout are counted: {s2} / {err}");
        a.Close();
        var s3 = SmartWireConnection.GetPoolStats(a);
        T.Check(s3.Size == 1 && s3.Idle == 1 && s3.InUse == 0, $"#6 a closed connection is idle in the pool: {s3}");
        // The next Open takes the idle session: no wait, and the hook does not run again.
        using var d = new SmartWireConnection(cs) { OnConnect = _ => hook++ };
        d.Open();
        var s4 = SmartWireConnection.GetPoolStats(d);
        T.Check(s4.InUse == 1 && s4.Idle == 0 && s4.Waits == 1 && hook == 1, $"#6 a lent-again session: no new wait, no second OnConnect: {s4}, hook {hook}");
        T.Check(Err(() => SmartWireConnection.GetPoolStats(null!)).StartsWith("BAD ArgumentNullException"), "#6 GetPoolStats(null) is an ArgumentNullException");

        // A real wait: the second Open waits PoolTimeout seconds and gets the slot when the first closes.
        using var g = new Nps();
        string cs2 = $"Host=127.0.0.1;Port={g.Port};Database=TESTDB;Username=u;Password=p;Pooling=true;MaxPoolSize=1;PoolTimeout=5";
        var first = new SmartWireConnection(cs2);
        first.Open();
        var second = new SmartWireConnection(cs2);
        var wait = Task.Run(() => second.Open());
        Thread.Sleep(400);
        first.Close();
        T.Check(wait.Wait(5000) && second.State == ConnectionState.Open, "#6 the waiting Open gets the slot when the first connection closes");
        var s5 = SmartWireConnection.GetPoolStats(second);
        T.Check(s5.Waits == 1 && s5.Timeouts == 0 && s5.InUse == 1, $"#6 a wait that ends well is a wait, not a timeout: {s5}");
        second.Close();
        SmartWireConnection.ClearAllPools();
    }

    // ---- StatusMessage ------------------------------------------------------------

    private static void StatusMessage()
    {
        using var f = new Nps();
        f.Extra = st => st == "BOOM" ? Frame('E', System.Text.Encoding.UTF8.GetBytes("ERROR:  boom\n\0")) : null;
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        T.Check(cmd.StatusMessage is null, "#6 StatusMessage is null before the first run");
        cmd.CommandText = "INSERT INTO T VALUES (1)";
        int n = cmd.ExecuteNonQuery();
        T.Check(cmd.StatusMessage == "INSERT 0 1" && n == 1, $"#6 StatusMessage is the tag of the INSERT: {cmd.StatusMessage}, records affected {n}");
        cmd.CommandText = "SELECT 1";
        cmd.ExecuteScalar();
        T.Check(cmd.StatusMessage == "SELECT", $"#6 the tag of a SELECT has no count: {cmd.StatusMessage}");
        // The reader: the tag is there when the last row is read.
        cmd.CommandText = "INSERT INTO T VALUES (2); SELECT 1";
        using (var r = cmd.ExecuteReader())
        {
            while (r.Read()) { }
            r.NextResult();
            T.Check(r.StatusMessage == "SELECT" && cmd.StatusMessage == "SELECT", $"#6 the reader gives the tag of the last statement: {r.StatusMessage}");
        }
        // A later statement fails: the value keeps the tag of the last statement that completed.
        cmd.CommandText = "INSERT INTO T VALUES (3); BOOM";
        string err = Err(() => cmd.ExecuteNonQuery());
        T.Check(err.Contains("boom") && cmd.StatusMessage == "INSERT 0 1", $"#6 after a failed later statement, StatusMessage keeps the last completed tag: {cmd.StatusMessage} / {err}");
        // The first statement fails: null.
        cmd.CommandText = "BOOM";
        Err(() => cmd.ExecuteNonQuery());
        T.Check(cmd.StatusMessage is null, $"#6 when the first statement fails, StatusMessage is null: {cmd.StatusMessage}");
    }

    // ---- CommandType.StoredProcedure ------------------------------------------------

    private static void StoredProcedure()
    {
        using var f = new Nps();
        var sent = new List<string>();
        f.Extra = st => { lock (sent) sent.Add(st); return null; };
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandType = CommandType.StoredProcedure;
        cmd.CommandText = "ADMIN.MY_PROC";
        cmd.Parameters.AddWithValue("@a", 7);
        cmd.Parameters.AddWithValue("b", "x'y");
        cmd.ExecuteNonQuery();
        T.Check(sent.Last() == "CALL ADMIN.MY_PROC( 7, 'x''y')", $"#6 StoredProcedure runs CALL name(values) with bound values: {sent.Last()}");
        cmd.Parameters.Clear();
        cmd.CommandText = "\"My Proc\"";
        cmd.ExecuteNonQuery();
        T.Check(sent.Last() == "CALL \"My Proc\"()", $"#6 a quoted name and no parameters: {sent.Last()}");
        int before = sent.Count;
        foreach (var bad in new[] { "p(); DROP TABLE t", "a.b.c", "p q", "", "\"a\0b\"" })
        {
            cmd.CommandText = bad;
            T.Check(Err(() => cmd.ExecuteNonQuery()).Contains("is not a procedure name") || bad == "", $"#6 a name that is not a procedure name is refused before the send: {bad}");
        }
        T.Check(sent.Count == before, "#6 a refused procedure name sends nothing");
        cmd.CommandText = "P";
        cmd.Parameters.Add(new SmartWireParameter("o", 1) { Direction = ParameterDirection.Output });
        T.Check(Err(() => cmd.ExecuteNonQuery()).Contains("BAD NotSupportedException") && sent.Count == before, "#6 an OUT parameter is refused: NPS has none");
        cmd.Parameters.Clear();
        cmd.Parameters.Add(new SmartWireParameter("", 1));
        T.Check(Err(() => cmd.ExecuteNonQuery()).Contains("has no usable name") && sent.Count == before, "#6 a parameter with no name is refused");
        cmd.Parameters.Clear();
        cmd.CommandType = CommandType.TableDirect;
        cmd.CommandText = "T";
        T.Check(Err(() => cmd.ExecuteNonQuery()).Contains("BAD NotSupportedException") && sent.Count == before, "#6 TableDirect is refused, not run as text");
        // Text stays Text.
        cmd.CommandType = CommandType.Text;
        cmd.CommandText = "SELECT 5";
        T.Check(Scalar(c, "SELECT 5") == "5" && cmd.ExecuteScalar()!.ToString() == "5", "#6 a Text command is unchanged");
        // A hostile value stays a literal.
        cmd.CommandType = CommandType.StoredProcedure;
        cmd.CommandText = "P";
        cmd.Parameters.AddWithValue("@v", "'); DROP TABLE t; --");
        // The fake splits a text at each semicolon, so the check reads the rendered text.
        T.Check(cmd.Render() == "CALL P('''); DROP TABLE t; --')", $"#6 a hostile parameter value stays one literal: {cmd.Render()}");
    }
}
