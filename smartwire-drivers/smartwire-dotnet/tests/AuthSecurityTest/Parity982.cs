using System.Data;
using System.Data.Common;
using System.Data.SqlTypes;
using System.Globalization;
using System.Numerics;
using SmartAssociates.SmartWire;
using static Wire155;

// #982: ADO.NET parity of the .NET driver: the provider factory, DbBatch,
// the data adapter, a real Prepare, exact NUMERIC(38) reads, and the
// connection pool. Each guard has a check that fails when the guard is
// removed. TLS 1.2 floor: TlsFloor982.cs.
internal static class Parity982
{
    public static void Run()
    {
        Factory();
        Batch();
        Adapter();
        Prepare();
        Numeric();
        Pool();
        PoolRisk();
        PoolKeyIdentity();
    }

    private static string Cs(Nps f, string extra = "") =>
        $"Host=127.0.0.1;Port={f.Port};Database=FAKEDB;Username=u;Password=p{extra}";

    // ---- the provider factory ---------------------------------------------

    private static void Factory()
    {
        var fac = SmartWireFactory.Instance;
        using (var c0 = new SmartWireConnection())
            T.Check(ReferenceEquals(DbProviderFactories.GetFactory(c0), fac), "#982 GetFactory(connection) gives SmartWireFactory.Instance");
        SmartWireFactory.Register();
        T.Check(DbProviderFactories.GetProviderInvariantNames().Contains(SmartWireFactory.InvariantName), "#982 the invariant name is registered");
        var gen = DbProviderFactories.GetFactory("SmartAssociates.SmartWire");
        T.Check(ReferenceEquals(gen, fac), "#982 GetFactory(invariant name) gives the instance");
        T.Check(gen.CanCreateBatch && gen.CanCreateDataAdapter && !gen.CanCreateCommandBuilder, "#982 the factory says what it can make");
        T.Check(gen.CreateCommand() is SmartWireCommand && gen.CreateParameter() is SmartWireParameter
                && gen.CreateDataAdapter() is SmartWireDataAdapter && gen.CreateBatch() is SmartWireBatch
                && gen.CreateBatchCommand() is SmartWireBatchCommand && gen.CreateCommandBuilder() is null,
            "#982 the factory makes the driver's types");

        // Generic code: the builder quotes a password with ';' and '"', and
        // the driver's parser reads it back unchanged.
        using var f = new Nps();
        var b = gen.CreateConnectionStringBuilder()!;
        b["Host"] = "127.0.0.1"; b["Port"] = f.Port; b["Database"] = "FAKEDB"; b["Username"] = "u";
        const string pw = "a;b\"c'd";
        b["Password"] = pw;
        string got = SmartWireConnection.Parse(b.ConnectionString).GetValueOrDefault("password") ?? "<none>";
        T.Check(got == pw, $"#982 the generic builder's quoting is read back: [{got}]");
        using DbConnection c = gen.CreateConnection()!;
        c.ConnectionString = b.ConnectionString;
        c.Open();
        using DbCommand cmd = c.CreateCommand();
        cmd.CommandText = "SELECT @v";
        var p = cmd.CreateParameter();
        p.ParameterName = "@v"; p.Value = 42;
        cmd.Parameters.Add(p);
        T.Check(Convert.ToInt32(cmd.ExecuteScalar()) == 42, "#982 generic DbConnection/DbCommand/DbParameter code runs");
    }

    // ---- DbBatch ------------------------------------------------------------

    private static void Batch()
    {
        using var f = new Nps();
        f.Extra = st => st == "BAD" ? Frame('E', System.Text.Encoding.UTF8.GetBytes("ERROR:  bad statement\n\0")) : null;
        using var c = Open(f);
        T.Check(c.CanCreateBatch, "#982 CanCreateBatch");
        using (var b = c.CreateBatch())
        {
            var b1 = new SmartWireBatchCommand("INSERT INTO T VALUES (@v); INSERT INTO T VALUES (2)");
            b1.Parameters.AddWithValue("@v", 1);
            var b2 = new SmartWireBatchCommand("INSERT INTO T VALUES (@v)");
            b2.Parameters.AddWithValue("@v", 3);
            var b3 = new SmartWireBatchCommand("SELECT 42 -- a trailing comment");
            var b4 = new SmartWireBatchCommand("INSERT INTO T VALUES (4);");
            foreach (var x in new[] { b1, b4, b2, b3 }) b.BatchCommands.Add(x);
            int before = f.Count;
            int n = b.ExecuteNonQuery();
            T.Check(n == 4, $"#982 batch ExecuteNonQuery gives the total count: {n}");
            T.Check(f.Count == before + 1, $"#982 the batch is one round trip: {f.Count - before} texts");
            T.Check(b1.RecordsAffected == 2 && b2.RecordsAffected == 1 && b3.RecordsAffected == -1 && b4.RecordsAffected == 1,
                $"#982 each batch command has its own count: {b1.RecordsAffected},{b2.RecordsAffected},{b3.RecordsAffected},{b4.RecordsAffected}");
            T.Check(f.Table.SequenceEqual(new[] { 1, 2, 4, 3 }), $"#982 each command bound its own parameters: [{string.Join(",", f.Table)}]");
            string sent = f.Seen()[^1];
            T.Check(sent.Contains("-- a trailing comment\n;") && sent.Contains("VALUES (4);\nINSERT"),
                $"#982 a trailing comment does not take the next command, and no empty statement is added: [{sent.Replace("\n", "\\n")}]");
            T.Check(Convert.ToInt32(b.ExecuteScalar()) == 42, "#982 batch ExecuteScalar gives the first value");
        }
        // Guards: refused before anything is sent.
        foreach (var (text, want) in new[]
        {
            ("SELECT 'open", "unterminated string literal"),
            ("SELECT 1 /* open", "unterminated block comment"),
            ("   ", "CommandText is empty"),
            ("-- only a comment", "no SQL statement"),
        })
        {
            using var b = c.CreateBatch();
            b.BatchCommands.Add(new SmartWireBatchCommand(text));
            b.BatchCommands.Add(new SmartWireBatchCommand("INSERT INTO T VALUES (9)"));
            int before = f.Count;
            string e = Err(() => b.ExecuteNonQuery());
            T.Check(e.Contains(want) && f.Count == before && !f.Table.Contains(9), $"#982 batch refuses '{text}' before the send: {e}");
        }
        using (var b = new SmartWireBatch()) T.Check(Err(() => b.ExecuteNonQuery()).StartsWith("IOE"), "#982 a batch with no connection is refused");
        using (var b = c.CreateBatch()) T.Check(Err(() => b.ExecuteNonQuery()).Contains("no commands"), "#982 an empty batch is refused");
        // An error stops the batch; the counts stay unknown (-1), never 0.
        using (var b = c.CreateBatch())
        {
            var a = new SmartWireBatchCommand("INSERT INTO T VALUES (5)");
            var bad = new SmartWireBatchCommand("BAD");
            var after = new SmartWireBatchCommand("INSERT INTO T VALUES (6)");
            b.BatchCommands.Add(a); b.BatchCommands.Add(bad); b.BatchCommands.Add(after);
            string e = Err(() => b.ExecuteNonQuery());
            T.Check(e.Contains("bad statement"), $"#982 a failed batch throws the server error: {e}");
            T.Check(a.RecordsAffected == -1 && after.RecordsAffected == -1, "#982 after an error each count is -1 (unknown)");
        }
        // Review N4: no statement with a count gives -1, as in the other
        // providers; never 0, which says "no row changed".
        using (var b = c.CreateBatch())
        {
            b.BatchCommands.Add(new SmartWireBatchCommand("SELECT 7"));
            b.BatchCommands.Add(new SmartWireBatchCommand("SELECT 8"));
            int n = b.ExecuteNonQuery();
            T.Check(n == -1, $"#982 N4 a batch with no count gives -1: {n}");
            n = b.ExecuteNonQueryAsync().GetAwaiter().GetResult();
            T.Check(n == -1, $"#982 N4 an async batch with no count gives -1: {n}");
        }
        // The reader of a batch gives each result set.
        using (var b = c.CreateBatch())
        {
            b.BatchCommands.Add(new SmartWireBatchCommand("SELECT 7"));
            b.BatchCommands.Add(new SmartWireBatchCommand("SELECT 8"));
            using var r = b.ExecuteReader();
            var vals = new List<int>();
            do { while (r.Read()) vals.Add(r.GetInt32(0)); } while (r.NextResult());
            T.Check(vals.SequenceEqual(new[] { 7, 8 }), $"#982 batch ExecuteReader gives every set: [{string.Join(",", vals)}]");
        }
        // Async, in a transaction.
        using (var tx = c.BeginTransaction())
        using (var b = c.CreateBatch())
        {
            b.Transaction = tx;
            b.BatchCommands.Add(new SmartWireBatchCommand("INSERT INTO T VALUES (10)"));
            int n = b.ExecuteNonQueryAsync().GetAwaiter().GetResult();
            T.Check(n == 1 && f.ServerInTx, $"#982 async batch in the transaction: {n}");
            tx.Rollback();
            T.Check(!f.Table.Contains(10), "#982 the rollback removes the batch row");
        }
    }

    // ---- the data adapter ---------------------------------------------------

    private static void Adapter()
    {
        using var f = new Nps();
        int updates = 1;
        f.Extra = st =>
        {
            if (st == "SELECT K, V FROM I982") return Cat(
                Frame('T', Cat(new byte[] { 0, 2 }, System.Text.Encoding.UTF8.GetBytes("K\0"), BE(23), new byte[] { 0, 4 }, BE(-1), new byte[] { 0 },
                    System.Text.Encoding.UTF8.GetBytes("V\0"), BE(1043), new byte[] { 0, 4 }, BE(-1), new byte[] { 0 })),
                DRow("1", "one"), DRow("2", "two"), Tag("SELECT"));
            if (st.StartsWith("UPDATE I982")) return Tag($"UPDATE {updates}");
            if (st.StartsWith("INSERT INTO I982")) return Tag("INSERT 0 1");
            if (st.StartsWith("DELETE FROM I982")) return Tag("DELETE 1");
            return null;
        };
        using var c = Open(f);
        var da = new SmartWireDataAdapter("SELECT K, V FROM I982", c);
        var dt = new DataTable();
        int filled = da.Fill(dt);
        T.Check(filled == 2 && dt.Rows.Count == 2 && (int)dt.Rows[1]["K"] == 2 && (string)dt.Rows[1]["V"] == "two",
            $"#982 Fill reads the rows with their types: {filled}");
        da.UpdateCommand = new SmartWireCommand("UPDATE I982 SET V = @v WHERE K = @k", c);
        da.UpdateCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@v", SourceColumn = "V" });
        da.UpdateCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@k", SourceColumn = "K", SourceVersion = DataRowVersion.Original });
        da.InsertCommand = new SmartWireCommand("INSERT INTO I982 VALUES (@k, @v)", c);
        da.InsertCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@k", SourceColumn = "K" });
        da.InsertCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@v", SourceColumn = "V" });
        da.DeleteCommand = new SmartWireCommand("DELETE FROM I982 WHERE K = @k", c);
        da.DeleteCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@k", SourceColumn = "K", SourceVersion = DataRowVersion.Original });
        dt.Rows[0]["V"] = "O'ne";
        dt.Rows.Add(3, "three");
        dt.Rows[1].Delete();
        int before = f.Count;
        int changed = da.Update(dt);
        var sent = f.SeenAfter(before);
        T.Check(changed == 3, $"#982 Update applies 3 changes: {changed}");
        T.Check(sent.Contains("UPDATE I982 SET V = 'O''ne' WHERE K =  1") && sent.Contains("INSERT INTO I982 VALUES ( 3, 'three')")
                && sent.Contains("DELETE FROM I982 WHERE K =  2"), $"#982 Update binds the row values: [{string.Join(" | ", sent)}]");
        // A command that changes no row is a concurrency error, never a success.
        updates = 0;
        dt.Rows[0]["V"] = "again";
        string e;
        try { da.Update(dt); e = "OK"; } catch (DBConcurrencyException x) { e = "DBConcurrencyException " + x.Message; }
        T.Check(e.StartsWith("DBConcurrencyException"), $"#982 an UPDATE of 0 rows is a concurrency error: {e}");
    }

    private static byte[] DRow(string a, string b)
    {
        var x = System.Text.Encoding.UTF8.GetBytes(a);
        var y = System.Text.Encoding.UTF8.GetBytes(b);
        return Frame('D', Cat(new byte[] { 0xC0 }, BE(x.Length + 4), x, BE(y.Length + 4), y));
    }

    // ---- Prepare ------------------------------------------------------------

    private static void Prepare()
    {
        using var f = new Nps();
        using var c = Open(f);
        using (var closed = new SmartWireConnection(Cs(f)))
        {
            var cmd = new SmartWireCommand("SELECT 1", closed);
            T.Check(Err(cmd.Prepare).StartsWith("IOE"), "#982 Prepare refuses a closed connection");
        }
        foreach (var (text, want) in new[]
        {
            ("SELECT 'open", "unterminated string literal"),
            ("SELECT \"open", "unterminated quoted identifier"),
            ("SELECT 1 /* open", "unterminated block comment"),
            ("  ", "CommandText is empty"),
            ("SET DATESTYLE TO 'SQL'", "SET DATESTYLE is refused"),
        })
        {
            var cmd = new SmartWireCommand(text, c);
            int before = f.Count;
            string e = Err(cmd.Prepare);
            T.Check(e.Contains(want) && f.Count == before, $"#982 Prepare refuses '{text}' (no parameters, nothing sent): {e}");
        }
        var bad = new SmartWireCommand("SELECT @x", c);
        bad.Parameters.AddWithValue("@x", new object());
        T.Check(Err(bad.Prepare).Contains("has no SQL literal"), "#982 Prepare refuses a parameter value with no SQL literal");

        // The kept scan: the same text as an unprepared command, and no new scan.
        var templates = new[]
        {
            "SELECT @a, '@a', \"@a\", @b -- @a\n, @missing, @ /* @a */ , 100-@a",
            "INSERT INTO T VALUES (@a)",
        };
        foreach (var t in templates)
        {
            var prep = new SmartWireCommand(t, c);
            var plain = new SmartWireCommand(t, c);
            foreach (var cmd in new[] { prep, plain }) { cmd.Parameters.AddWithValue("@a", -1); cmd.Parameters.AddWithValue("@b", "x'y"); }
            prep.Prepare();
            int scans = SmartWireCommand.ScanCount;
            for (int i = 0; i < 3; i++)
            {
                prep.Parameters[0].Value = i - 1;
                plain.Parameters[0].Value = i - 1;
                string a = prep.Render(), b = plain.Render();
                T.Check(a == b, $"#982 a prepared command renders as before: [{a}] vs [{b}]");
            }
            int extra = SmartWireCommand.ScanCount - scans;
            T.Check(extra == 3, $"#982 the prepared command scans no more (only the plain one did): {extra}");
        }
        var change = new SmartWireCommand("SELECT @a", c);
        change.Parameters.AddWithValue("@a", 5);
        change.Prepare();
        change.CommandText = "SELECT @a + 1";
        T.Check(change.Render() == "SELECT  5 + 1", $"#982 a new CommandText is scanned again: [{change.Render()}]");
        T.Check(Convert.ToInt32(new SmartWireCommand("SELECT 9", c).ExecuteScalar()) == 9, "#982 the connection works after the refusals");
    }

    // ---- NUMERIC(38) --------------------------------------------------------

    private const string Big0 = "12345678901234567890123456789012345678";
    private const string Big10 = "1234567890123456789012345678.1234567890";
    private const string NegBig10 = "-9999999999999999999999999999.9999999999";

    private static void Numeric()
    {
        using var f = new Nps();
        f.Extra = st => st switch
        {
            "NUMS" => Cat(RowDesc("N", 1700), Row(Big0), Row(Big10), Row(NegBig10), Row("-0.5000"), Tag("SELECT")),
            "NUMNULL" => Cat(RowDesc("N", 1700), Frame('D', new byte[] { 0x00 }), Tag("SELECT")),
            "NUMBAD" => Cat(RowDesc("N", 1700), Row("abc"), Row("1" + Big0), Tag("SELECT")),
            _ => null,
        };
        using var c = Open(f);
        var old = CultureInfo.CurrentCulture;
        CultureInfo.CurrentCulture = new CultureInfo("de-DE");
        try
        {
            using var cmd = c.CreateCommand();
            cmd.CommandText = "NUMS";
            using var r = cmd.ExecuteReader();
            var want = new[] { Big0, Big10, NegBig10, "-0.5000" };
            int i = 0;
            while (r.Read())
            {
                string w = want[i++];
                string sd = Err(() => { var v = r.GetSqlDecimal(0); if (v.ToString() != w) throw new Exception("got " + v); });
                T.Check(sd == "OK", $"#982 GetSqlDecimal is exact for {w}: {sd}");
                // In Err(): a regression must give a FAILED line, not end the run.
                string fv = Err(() => { var v = r.GetFieldValue<SqlDecimal>(0); if (v.ToString() != w) throw new Exception("got " + v); });
                T.Check(fv == "OK", $"#982 GetFieldValue<SqlDecimal> is exact for {w}: {fv}");
                T.Check(r.GetFieldValue<string>(0) == w, $"#982 GetFieldValue<string> gives the text of {w}");
                string dec = Err(() => r.GetDecimal(0));
                if (w.Replace("-", "").Replace(".", "").TrimStart('0').Length > 28)
                {
                    T.Check(dec.StartsWith("[22003]") && dec.Contains("never rounded") && dec.Contains("GetSqlDecimal"),
                        $"#982 GetDecimal of {w} is an overflow error with SQLSTATE 22003: {dec}");
                    string gv = Err(() => r.GetValue(0));
                    T.Check(gv.StartsWith("[22003]"), $"#982 GetValue of {w} is an overflow error: {gv}");
                }
                else T.Check(dec == "OK" && r.GetDecimal(0) == -0.5m, $"#982 GetDecimal of {w} works: {dec}");
                string bi = Err(() => r.GetFieldValue<BigInteger>(0));
                if (w == Big0)
                    T.Check(bi == "OK" && r.GetFieldValue<BigInteger>(0).ToString(CultureInfo.InvariantCulture) == Big0, $"#982 GetFieldValue<BigInteger> of NUMERIC(38,0): {bi}");
                else
                    T.Check(bi.Contains("has a fraction"), $"#982 BigInteger refuses a fraction of {w}: {bi}");
            }
            T.Check(i == 4, $"#982 four NUMERIC rows: {i}");
            r.Close();
            // Review N2: a NULL gives SqlDecimal.Null, as in SqlClient.
            cmd.CommandText = "NUMNULL";
            using (var rn = cmd.ExecuteReader())
            {
                rn.Read();
                string n1 = Err(() => { if (!rn.GetSqlDecimal(0).IsNull) throw new Exception("not Null"); });
                string n2 = Err(() => { if (!rn.GetFieldValue<SqlDecimal>(0).IsNull) throw new Exception("not Null"); });
                T.Check(n1 == "OK" && n2 == "OK", $"#982 N2 a NULL NUMERIC gives SqlDecimal.Null: {n1}, {n2}");
                T.Check(Err(() => rn.GetFieldValue<SqlDecimal?>(0)) == "OK" && rn.GetFieldValue<SqlDecimal?>(0) is null,
                    "#982 N2 a NULL NUMERIC gives null for SqlDecimal?");
            }
            // Review N1: text that is not a number is 22P02; a number with
            // too many digits is 22003.
            cmd.CommandText = "NUMBAD";
            using (var rb = cmd.ExecuteReader())
            {
                rb.Read();
                string bad = Err(() => rb.GetSqlDecimal(0));
                T.Check(bad.StartsWith("[22P02]"), $"#982 N1 GetSqlDecimal of 'abc' is 22P02: {bad}");
                string badB = Err(() => rb.GetBigInteger(0));
                T.Check(badB.StartsWith("[22P02]"), $"#982 N1 GetBigInteger of 'abc' is 22P02: {badB}");
                rb.Read();
                string big = Err(() => rb.GetSqlDecimal(0));
                T.Check(big.StartsWith("[22003]"), $"#982 N1 GetSqlDecimal of 39 digits is 22003: {big}");
            }
            // Binding: SqlDecimal and BigInteger have exact literals in any culture.
            string lit = SmartWireCommand.Literal(SqlDecimal.Parse(Big10));
            T.Check(lit == " " + Big10, $"#982 a SqlDecimal binds exactly under de-DE: [{lit}]");
            T.Check(SmartWireCommand.Literal(SqlDecimal.Null) == "NULL", "#982 SqlDecimal.Null binds as NULL");
            T.Check(SmartWireCommand.Literal(BigInteger.Parse(Big0, CultureInfo.InvariantCulture)) == " " + Big0, "#982 a BigInteger binds exactly");
        }
        finally { CultureInfo.CurrentCulture = old; }
    }

    // ---- the connection pool ------------------------------------------------

    private static bool OpenWithin(SmartWireConnection c, int ms)
    {
        var t = Task.Run(c.Open);
        if (!t.Wait(ms)) return false;
        return true;
    }

    private static void Pool()
    {
        // Pooling is off by default: Close closes the session, as before.
        using (var f = new Nps())
        {
            var c = Open(f);
            c.Close();
            T.Check(c.LastPoolOutcome is null, "#982 no pool without Pooling=true");
            Thread.Sleep(200);
            T.Check(f.EventList().Contains("eof"), "#982 without a pool Close closes the session");
        }
        // Bad pool keys fail before any I/O.
        foreach (var bad in new[] { ";Pooling=maybe", ";MaxPoolSize=0", ";ConnectionIdleLifetime=0", ";PoolTimeout=-1" })
        {
            using var f = new Nps();
            string e = Err(() => new SmartWireConnection(Cs(f, bad)).Open());
            T.Check(e.Contains("connection string:") && !f.Accepted, $"#982 '{bad}' is refused before any I/O: {e}");
        }

        // The fake server takes ONE session: a second Open works only when
        // it reuses the pooled session.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true");
            var c1 = new SmartWireConnection(cs);
            c1.Open();
            var oldCmd = c1.CreateCommand();
            oldCmd.CommandText = "SELECT 1";
            c1.Close();
            T.Check(c1.LastPoolOutcome == "returned", $"#982 a clean session goes back to the pool: {c1.LastPoolOutcome}");
            T.Check(c1.Database == "FAKEDB" && c1.DataSource == "127.0.0.1",
                $"#982 N3 Database and DataSource keep their values after a pooled Close: [{c1.Database}] [{c1.DataSource}]");
            var c2 = new SmartWireConnection(cs);
            T.Check(OpenWithin(c2, 5000) && c2.State == ConnectionState.Open, "#982 the next Open takes the pooled session");
            T.Check(Scalar(c2, "SELECT 5") == "5", "#982 the pooled session works");
            T.Check(c2.ServerVersion.StartsWith("Release"), "#982 ServerVersion comes with the pooled session");
            // An old command of the returned connection never reaches the
            // session that another connection uses now.
            int before = f.Count;
            string old = Err(() => oldCmd.ExecuteScalar());
            T.Check(old.Contains("closed") && f.Count == before, $"#982 a command of the returned connection is refused: {old}");

            // Reset: an open transaction is rolled back before the return.
            var tx = c2.BeginTransaction();
            NonQuery(c2, "INSERT INTO T VALUES (7)");
            c2.Close();
            T.Check(c2.LastPoolOutcome == "returned" && f.Seen()[^1] == "ROLLBACK" && !f.ServerInTx && !f.Table.Contains(7),
                $"#982 an open transaction is rolled back on return: {c2.LastPoolOutcome}, last [{f.Seen()[^1]}], in tx {f.ServerInTx}");
            string tc = Err(tx.Commit);
            T.Check(tc != "OK", $"#982 the old transaction object cannot commit after the return: {tc}");
            // A failed transaction is rolled back too.
            var c3 = new SmartWireConnection(cs);
            T.Check(OpenWithin(c3, 5000), "#982 the session is reused again");
            c3.BeginTransaction();
            Err(() => NonQuery(c3, "SELECT 1/0"));
            c3.Close();
            T.Check(c3.LastPoolOutcome == "returned" && f.Seen()[^1] == "ROLLBACK" && !f.ServerInTx,
                $"#982 a failed transaction is rolled back on return: {c3.LastPoolOutcome}");
            var c4 = new SmartWireConnection(cs);
            T.Check(OpenWithin(c4, 5000) && Scalar(c4, "SELECT 6") == "6" && !c4.InTransaction, "#982 the next lease starts with no transaction");
            // A data reader that is open at Close: the session is drained
            // and closed, never pooled.
            var rcmd = c4.CreateCommand();
            rcmd.CommandText = "SELECT 3";
            var rdr = rcmd.ExecuteReader();
            c4.Close();
            T.Check(c4.LastPoolOutcome == "closed: a data reader is open", $"#982 an open reader closes the session: {c4.LastPoolOutcome}");
            Thread.Sleep(200);
            T.Check(f.EventList().Contains("eof"), "#982 the session with the open reader is closed");
            rdr.Dispose();
        }
        // A statement that changes the session: the session is closed.
        // Review S2: the check is an allowlist that fails closed, so CALL,
        // EXEC, EXECUTE and an unknown keyword are changes too.
        foreach (var sql in DirtyTexts)
        {
            using var f = new Nps();
            var c = new SmartWireConnection(Cs(f, ";Pooling=true"));
            c.Open();
            Err(() => NonQuery(c, sql));
            c.Close();
            T.Check(c.LastPoolOutcome == "closed: a statement changed the session", $"#982 '{Show(sql)}' is not pooled: {c.LastPoolOutcome}");
            Thread.Sleep(200);
            T.Check(f.EventList().Contains("eof"), $"#982 '{Show(sql)}': the changed session is closed");
        }
        foreach (var sql in DirtyTexts)
            T.Check(SmartWireConnection.ChangesSession(sql), $"#982 S2 '{Show(sql)}' is a session change");
        foreach (var sql in CleanTexts)
            T.Check(!SmartWireConnection.ChangesSession(sql), $"#982 S2 '{Show(sql)}' is no session change");
        // A clean statement keeps the session in the pool (end to end).
        foreach (var sql in new[] { "INSERT INTO T VALUES (1)", "CREATE TABLE I1036_T (A INT)", "ALTER TABLE I1036_T ADD COLUMN B INT", "SELECT MYPROC()" })
        {
            using var f = new Nps();
            var c = new SmartWireConnection(Cs(f, ";Pooling=true"));
            c.Open();
            Err(() => NonQuery(c, sql));
            c.Close();
            T.Check(c.LastPoolOutcome == "returned", $"#982 S2 '{sql}' keeps the session in the pool: {c.LastPoolOutcome}");
        }
        // Review S2: the application marks the session as changed (for
        // example after SELECT proc(), which the driver cannot see).
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true");
            var c = new SmartWireConnection(cs);
            T.Check(Err(c.MarkSessionDirty).StartsWith("IOE"), "#982 S2 MarkSessionDirty refuses a closed connection");
            c.Open();
            Scalar(c, "SELECT MYPROC()");
            c.MarkSessionDirty();
            c.Close();
            T.Check(c.LastPoolOutcome == "closed: a statement changed the session", $"#982 S2 MarkSessionDirty closes the session at Close: {c.LastPoolOutcome}");
            Thread.Sleep(200);
            T.Check(f.EventList().Contains("eof"), "#982 S2 the marked session is closed");
        }
        // #1024: SET CLIENT_VERSION is the first statement of the session,
        // and a pooled session keeps it (a SET by the application makes the
        // session dirty, so a lent session never has another version).
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true");
            var c1 = new SmartWireConnection(cs);
            c1.Open();
            T.Check(f.Seen().FirstOrDefault() == "SET CLIENT_VERSION = 'Release 12.0.5.0'", $"#1024 the first statement sets the client version: [{f.Seen().FirstOrDefault()}]");
            c1.Close();
            var c2 = new SmartWireConnection(cs);
            T.Check(OpenWithin(c2, 5000) && Scalar(c2, "SELECT 3") == "3", "#1024 the pooled session is lent again");
            T.Check(f.Seen().Count(x => x.StartsWith("SET CLIENT_VERSION")) == 1, "#1024 the lent session keeps its client version (no second SET)");
            T.Check(SmartWireConnection.ChangesSession("SET CLIENT_VERSION = 'Release 7.2.1.0'"), "#1024 a SET CLIENT_VERSION of the application is a session change");
            c2.Close();
        }
        // MaxPoolSize and PoolTimeout.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true;MaxPoolSize=1;PoolTimeout=1");
            var c1 = new SmartWireConnection(cs);
            c1.Open();
            var sw = System.Diagnostics.Stopwatch.StartNew();
            // A bounded wait: with no pool limit, the second Open dials the
            // fake, which takes one session only, and hangs. The check must
            // then fail in seconds, not hang the run.
            string e = "the second Open did not end within 5 s";
            var second = Task.Run(() => Err(() => new SmartWireConnection(cs).Open()));
            if (second.Wait(5000)) e = second.Result;
            T.Check(e.Contains("connection pool exhausted") && sw.ElapsedMilliseconds >= 900, $"#982 MaxPoolSize=1 refuses a second session after PoolTimeout: {e}");
            c1.Close();
            var c2 = new SmartWireConnection(cs);
            T.Check(OpenWithin(c2, 5000) && Scalar(c2, "SELECT 8") == "8", "#982 the returned session is lent again");
            c2.Dispose();
            T.Check(c2.LastPoolOutcome == "returned", "#982 Dispose returns the session too");
            // ClearPool closes the idle session.
            SmartWireConnection.ClearPool(c2);
            Thread.Sleep(200);
            T.Check(f.EventList().Contains("eof"), "#982 ClearPool closes the idle session");
        }
        // ConnectionIdleLifetime: an old idle session is closed.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true;ConnectionIdleLifetime=1");
            var c = new SmartWireConnection(cs);
            c.Open();
            c.Close();
            Thread.Sleep(1300);
            var pool = SessionPool.FindByPrefix(cs + "\u0001").Single();
            pool.Prune();
            T.Check(pool.IdleCount == 0, $"#982 an idle session older than ConnectionIdleLifetime leaves the pool: {pool.IdleCount}");
            Thread.Sleep(200);
            T.Check(f.EventList().Contains("eof"), "#982 the old idle session is closed");
        }
    }

    private static string Show(string sql) => sql.Replace("\n", "\\n").Replace("\u00A0", "<NBSP>");

    /// <summary>Review S1/S2: texts that can change the session.</summary>
    private static readonly string[] DirtyTexts =
    {
        "SET TIME ZONE 'UTC'", "SELECT 1; set catalog OTHER", "CREATE TEMP TABLE X (A INT)",
        "CREATE TEMPORARY TABLE X (A INT)", "CREATE GLOBAL TEMPORARY TABLE X (A INT)", "CREATE LOCAL TEMP TABLE X (A INT)",
        "ALTER SESSION SET PRIORITY TO LOW", "RESET TIME ZONE",
        "CALL MYPROC()", "EXEC MYPROC()", "EXECUTE MYPROC()", "EXECUTE PROCEDURE MYPROC()", "exec myproc()",
        "VACUUM", "LOCK TABLE T", "SET/**/SCHEMA OTHER", "/* c */ -- x\n  SET SCHEMA S",
        "\u00A0SET SCHEMA S", "/* /* nested */ SELECT 1; */ CALL P()", "SELECT 1; /* c */ CALL P()",
        "INSERT INTO T VALUES (1); SET X = 1", "SELECT 1;\nCREATE\tTEMP TABLE X (A INT)", "CREATE", "ALTER",
        "(SELECT 1)",
        // Measured live: SELECT ... INTO TEMP makes a temp table.
        "SELECT 1 AS A INTO TEMP TABLE X", "select a into temporary x from t", "SELECT 1 INTO /* c */ TEMP X",
        "WITH A AS (SELECT 1 AS X) SELECT X INTO TEMP T2 FROM A", "SELECT 1 INTO GLOBAL TEMP X", "SELECT 1 INTO LOCAL TEMP X",
    };

    /// <summary>Review S2: texts that cannot change the session.</summary>
    private static readonly string[] CleanTexts =
    {
        "SELECT 1", "select 1;", "WITH A AS (SELECT 1) SELECT * FROM A", "INSERT INTO T VALUES (1)", "UPDATE T SET A = 1",
        "DELETE FROM T", "TRUNCATE TABLE T", "BEGIN", "START TRANSACTION", "COMMIT", "END", "ROLLBACK", "ABORT",
        "SHOW TIME ZONE", "EXPLAIN SELECT 1", "DROP TABLE T", "GRANT SELECT ON T TO U", "REVOKE SELECT ON T FROM U",
        "COMMENT ON TABLE T IS 'SET x'", "GROOM TABLE T", "GENERATE STATISTICS ON T", "CREATE TABLE T (A INT)",
        "CREATE OR REPLACE VIEW V AS SELECT 1", "CREATE EXTERNAL TABLE E SAMEAS T USING (DATAOBJECT ('/tmp/x'))",
        "ALTER TABLE T ADD COLUMN B INT", "-- SET x\nSELECT 1", "/* SET */ SELECT 1", "SELECT 'SET x'; INSERT INTO T VALUES (1)",
        "SELECT 1; ; ", "SELECT MYPROC()", "",
        "SELECT 'INTO TEMP' FROM T", "SELECT \"INTO\" FROM T", "SELECT 1 -- into temp x\n FROM T", "SELECT 1 /* INTO TEMP */ FROM T",
        "SELECT 1 AS A INTO I1036_T FROM T", "SELECT INTO_TEMP FROM T",
        "CREATE OR REPLACE PROCEDURE P() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC BEGIN EXECUTE IMMEDIATE 'SET X = 1'; CALL Q(); END; END_PROC",
    };

    // ---- the pool: risk review (transactions, cancel, races, slots) --------

    /// <summary>Review N5: the pool key holds the OS identity, so two
    /// ticket caches (or two Windows users) never share a session.</summary>
    private static void PoolKeyIdentity()
    {
        string? old = Environment.GetEnvironmentVariable("KRB5CCNAME");
        try
        {
            var p = SmartWireConnection.Parse("Host=h;Database=D;Username=u;Kerberos=true");
            var rs = SessionSettings.Resolve("h", 5480, "D", p);
            Environment.SetEnvironmentVariable("KRB5CCNAME", "FILE:/tmp/krb5cc_i1036_a");
            string ka = SmartWireConnection.PoolKey("CS", rs);
            Environment.SetEnvironmentVariable("KRB5CCNAME", "FILE:/tmp/krb5cc_i1036_b");
            string kb = SmartWireConnection.PoolKey("CS", rs);
            T.Check(ka != kb, "#982 N5 another ticket cache gives another pool");
            T.Check(ka.StartsWith("CS\u0001") && ka.Contains(Environment.UserName) && ka.Contains("krb5cc_i1036_a"),
                "#982 N5 the pool key holds the OS user and the ticket cache, after the connection string");
        }
        finally { Environment.SetEnvironmentVariable("KRB5CCNAME", old); }
    }

    private static SessionPool PoolOf(string cs) => SessionPool.FindByPrefix(cs + "\u0001").Single();

    private static void PoolRisk()
    {
        // A cancel request that is still in progress when the statement ends
        // can reach the next statement on the session. Such a session must
        // not go to another connection.
        using (var f = new Nps())
        {
            var c = new SmartWireConnection(Cs(f, ";Pooling=true"));
            c.Open();
            using var gate = new ManualResetEventSlim();
            using var inSender = new ManualResetEventSlim();
            c.Wire.CancelSender = (_, _, _) => { inSender.Set(); gate.Wait(10000); };
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SLOW"; // the fake answers after 1.5 s
            var run = Task.Run(() => Err(() => cmd.ExecuteScalar()));
            Thread.Sleep(300);
            var cancel = Task.Run(cmd.Cancel);
            T.Check(inSender.Wait(5000), "#982 the cancel request is in progress");
            T.Check(run.Wait(10000), $"#982 the cancelled statement ends: {(run.IsCompleted ? run.Result : "running")}");
            c.Close();
            T.Check(c.LastPoolOutcome == "closed: a cancel request is in progress",
                $"#982 a session with a cancel in progress is not pooled: {c.LastPoolOutcome}");
            gate.Set();
            cancel.Wait(10000);
        }

        // Review S1: the ROLLBACK of an open transaction at Close hits its
        // deadline, and the deadline sends a cancel. The ROLLBACK ends
        // before that cancel request does. The cancel can then stop the
        // statement of the next borrower, so the session must be closed.
        using (var f = new Nps())
        {
            var c = new SmartWireConnection(Cs(f, ";Pooling=true"));
            c.Open();
            c.BeginTransaction();
            using var gate = new ManualResetEventSlim();
            using var inSender = new ManualResetEventSlim();
            c.Wire.CancelSender = (_, _, _) => { inSender.Set(); gate.Wait(15000); };
            f.Extra = st => { if (st == "ROLLBACK") Thread.Sleep(1000); return null; };
            var old = SmartWireConnection.CancelRollbackDeadline;
            SmartWireConnection.CancelRollbackDeadline = TimeSpan.FromMilliseconds(200);
            try { c.Close(); }
            finally { SmartWireConnection.CancelRollbackDeadline = old; gate.Set(); }
            T.Check(inSender.IsSet && f.Seen()[^1] == "ROLLBACK", $"#982 S1 the deadline of the return-time ROLLBACK sent a cancel: {inSender.IsSet}");
            T.Check(c.LastPoolOutcome == "closed: a cancel request is in progress",
                $"#982 S1 a cancel of the return-time ROLLBACK keeps the session out of the pool: {c.LastPoolOutcome}");
        }

        // Review S1: a data reader that read to its end lets go of the
        // session; Close then gives the session to the pool. A late Close
        // of that reader must not arm the DrainTimeout watchdog of the
        // session, which now runs the statement of another connection.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true;DrainTimeout=1");
            var c1 = new SmartWireConnection(cs);
            c1.Open();
            var rcmd = c1.CreateCommand();
            rcmd.CommandText = "SELECT 3";
            var rdr = rcmd.ExecuteReader();
            while (rdr.Read()) { }
            c1.Close();
            T.Check(c1.LastPoolOutcome == "returned", $"#982 S1 a reader at its end lets the session go back: {c1.LastPoolOutcome}");
            var c2 = new SmartWireConnection(cs);
            T.Check(OpenWithin(c2, 5000), "#982 S1 the next Open takes the session");
            // SLOW sends nothing for 1.5 s: longer than DrainTimeout=1.
            var slow = Task.Run(() => Scalar(c2, "SLOW"));
            Thread.Sleep(300);
            rdr.Dispose();
            T.Check(slow.Wait(10000) && slow.Result == "1",
                $"#982 S1 the late Close of an old reader does not stop the statement of the next borrower: {(slow.IsCompleted ? slow.Result : "running")}");
            c2.Close();
        }

        // Close returns the session. A statement that another thread starts
        // at that moment must never run on the session that is now in the
        // pool: the connection lets go of the session before the pool has it.
        using (var f = new Nps())
        {
            var c = new SmartWireConnection(Cs(f, ";Pooling=true"));
            c.Open();
            string during = "the hook did not run";
            int before = -1, after = -1;
            c.BeforePoolReturnHook = () =>
            {
                before = f.Count;
                during = Task.Run(() => { using var k = c.CreateCommand(); k.CommandText = "SELECT 9"; return Err(() => k.ExecuteScalar()); }).Result;
                after = f.Count;
            };
            c.Close();
            T.Check(c.LastPoolOutcome == "returned" && during != "OK" && after == before,
                $"#982 a statement during the return never reaches the pooled session: {during}, sent {after - before}");
        }

        // A statement reads the session, then Close returns it before the
        // statement takes the session lock. The statement must be refused
        // and must release the lock that it took, so the next connection
        // can use the session.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true");
            var c = new SmartWireConnection(cs);
            c.Open();
            var w = c.Wire;
            c.BeforeLockHook = () => { c.BeforeLockHook = null; c.Close(); };
            int before = f.Count;
            string e = Err(() => { using var k = c.CreateCommand(); k.CommandText = "SELECT 4"; k.ExecuteScalar(); });
            T.Check(e.Contains("went back to the connection pool") && f.Count == before,
                $"#982 a statement on a returned session is refused: {e}, sent {f.Count - before}");
            bool free = Task.Run(() => { bool g = Monitor.TryEnter(w.IoLock); if (g) Monitor.Exit(w.IoLock); return g; }).Result;
            T.Check(free, "#982 the refused statement released the session lock");
            var c2 = new SmartWireConnection(cs);
            T.Check(OpenWithin(c2, 5000), "#982 the next Open takes the session");
            string s = Task.Run(() => Scalar(c2, "SELECT 5")).Result;
            T.Check(s == "5", $"#982 the next connection can use the session: {s}");
            // The same for Commit of a transaction object.
            var tx = c2.BeginTransaction();
            var w2 = c2.Wire;
            c2.BeforeLockHook = () => { c2.BeforeLockHook = null; c2.Close(); };
            string tc = Err(tx.Commit);
            T.Check(tc.Contains("the connection closed") && tc.Contains("nothing was committed"),
                $"#982 Commit after the return says that the server rolled back: {tc}");
            free = Task.Run(() => { bool g = Monitor.TryEnter(w2.IoLock); if (g) Monitor.Exit(w2.IoLock); return g; }).Result;
            T.Check(free, "#982 the refused Commit released the session lock");
        }

        // The server ends the session (the connection shows Closed), and the
        // application calls Open again with no Close. The slot of the dead
        // session must come free: with MaxPoolSize=1 the Open must not fail
        // with "pool exhausted".
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true;MaxPoolSize=1;PoolTimeout=0");
            var c = new SmartWireConnection(cs);
            c.Open();
            var pool = PoolOf(cs);
            Err(() => NonQuery(c, "DROPCONN"));
            T.Check(c.State == ConnectionState.Closed, $"#982 the dropped session shows Closed: {c.State}");
            // The fake takes one session only, so the new dial waits until
            // the fake stops; the Open must fail then with a connect error.
            var reopen = Task.Run(() => Err(c.Open));
            bool quick = reopen.Wait(1500);
            string first = quick ? reopen.Result : "dialing";
            T.Check(!first.Contains("pool exhausted"), $"#982 Open after a dropped session frees the old slot: {first}");
            f.Dispose();
            reopen.Wait(15000);
            Thread.Sleep(200);
            T.Check(pool.FreeSlots == 1, $"#982 no slot leaks after the failed re-Open: {pool.FreeSlots} free");
        }

        // Open takes a pooled session only under the lock of the old,
        // unconnected session. A statement that holds that lock (a late
        // statement of the closed connection) never sees the session change.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true");
            var c1 = new SmartWireConnection(cs);
            c1.Open();
            c1.Close();
            var c = new SmartWireConnection(cs);
            var unconnected = c.Wire;
            Monitor.Enter(unconnected.IoLock);
            Task<string> open;
            try
            {
                open = Task.Run(() => Err(c.Open));
                bool waited = !open.Wait(500);
                T.Check(waited && ReferenceEquals(c.Wire, unconnected),
                    $"#982 Open waits for the lock of the old session: {(open.IsCompleted ? open.Result : "waits")}");
            }
            finally { Monitor.Exit(unconnected.IoLock); }
            T.Check(open.Wait(5000) && open.Result == "OK" && c.State == ConnectionState.Open,
                "#982 Open takes the pooled session after the lock is free");
            T.Check(Scalar(c, "SELECT 2") == "2", "#982 the session works after the wait");
        }

        // An idle session with an open reader (a reader that claimed the
        // session in the moment of its return) is never lent.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true");
            var c = new SmartWireConnection(cs);
            c.Open();
            var w = c.Wire;
            c.Close();
            w.ClaimReader(new RowStream(w));
            var pool = PoolOf(cs);
            var lease = pool.Rent(TimeSpan.Zero);
            T.Check(lease.Reused is null, "#982 an idle session with an open reader is not lent");
            pool.Release(lease);
            Thread.Sleep(200);
            T.Check(f.EventList().Contains("eof"), "#982 the idle session with an open reader is closed");
        }

        // Many threads share one session (MaxPoolSize=1): every Open waits
        // for the slot, gets the one session, and gives it back.
        using (var f = new Nps())
        {
            string cs = Cs(f, ";Pooling=true;MaxPoolSize=1;PoolTimeout=30");
            int ok = 0; var errors = new System.Collections.Concurrent.ConcurrentQueue<string>();
            var threads = Enumerable.Range(0, 8).Select(i => new Thread(() =>
            {
                for (int k = 0; k < 25; k++)
                {
                    using var c = new SmartWireConnection(cs);
                    string e = Err(c.Open);
                    if (e != "OK") { errors.Enqueue(e); continue; }
                    string s = Scalar(c, $"SELECT {i * 100 + k}");
                    if (s == (i * 100 + k).ToString()) Interlocked.Increment(ref ok); else errors.Enqueue(s);
                }
            })).ToList();
            threads.ForEach(t => t.Start());
            bool ended = threads.All(t => t.Join(60000));
            T.Check(ended && ok == 200 && errors.IsEmpty,
                $"#982 200 parallel Open/Close on one pooled session: {ok} ok, first error {(errors.TryPeek(out var x) ? x : "none")}");
            T.Check(PoolOf(cs).FreeSlots == 1 && PoolOf(cs).IdleCount == 1, $"#982 the slot and the session are back: {PoolOf(cs).FreeSlots} free, {PoolOf(cs).IdleCount} idle");
        }
    }
}
