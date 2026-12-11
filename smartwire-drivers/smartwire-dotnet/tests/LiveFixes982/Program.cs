// Live proof of #982 (ADO.NET parity) on each host of SMARTWIRE_TEST_HOSTS:
// the provider factory (registration and generic use), a DbBatch, a data
// adapter Fill/Update round trip, VARBINARY bytes, exact NUMERIC(38,0) and
// NUMERIC(38,10), a prepared command, pooled open/close with a reset check,
// streaming of 2048 narrow rows, and the TLS 1.2 floor (SecurityLevel=3).
// Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and
// SMARTWIRE_TEST_DB (required). Makes only I982_T and I982_S and drops them.
using System.Data;
using System.Data.Common;
using System.Data.SqlTypes;
using System.Globalization;
using System.Numerics;
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_DB"); return 2; }
const string Big0 = "12345678901234567890123456789012345678";
const string Big10 = "1234567890123456789012345678.1234567890";
byte[] bin = { 0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF, 0x27, 0x5C };
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }
static string Err(Action a) { try { a(); return "OK"; } catch (SmartWireException e) { return $"[{e.SqlState}] {e.Message}"; } catch (Exception e) { return $"{e.GetType().Name}: {e.Message}"; } }
static void Exec(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
static object? Scalar(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }

SmartWireFactory.Register();
foreach (var host in hosts.Split(','))
{
    hostNo++;
    string cs = $"Host={host};Database={db};Username={user};Password={pass}";
    using var c = new SmartWireConnection(cs);
    c.Open();
    Console.WriteLine($"host {hostNo}: {c.ServerVersion}");
    foreach (var t in new[] { "I982_T", "I982_S" }) try { Exec(c, "DROP TABLE " + t); } catch (SmartWireException) { }
    try
    {
        // 1. The factory: registration and generic ADO.NET code.
        var fac = DbProviderFactories.GetFactory(SmartWireFactory.InvariantName);
        var b = fac.CreateConnectionStringBuilder()!;
        b["Host"] = host; b["Database"] = db; b["Username"] = user; b["Password"] = pass;
        using (DbConnection g = fac.CreateConnection()!)
        {
            g.ConnectionString = b.ConnectionString;
            g.Open();
            using DbCommand gc = g.CreateCommand();
            gc.CommandText = "SELECT @v + 1";
            var gp = fac.CreateParameter()!; gp.ParameterName = "@v"; gp.Value = 41; gc.Parameters.Add(gp);
            object? v = gc.ExecuteScalar();
            Check(Convert.ToInt32(v) == 42 && ReferenceEquals(DbProviderFactories.GetFactory(g), fac), $"factory: generic open and command -> {v}");
        }

        Exec(c, "CREATE TABLE I982_T (K INT, V VARCHAR(40), B VARBINARY(16), N0 NUMERIC(38,0), N10 NUMERIC(38,10)) DISTRIBUTE ON RANDOM");

        // 2. A batch: one round trip, each command with its own parameters and count.
        using (var batch = c.CreateBatch())
        {
            for (int k = 1; k <= 3; k++)
            {
                var bc = new SmartWireBatchCommand("INSERT INTO I982_T VALUES (@k, @v, @b, @n0, @n10)");
                bc.Parameters.AddWithValue("@k", k);
                bc.Parameters.AddWithValue("@v", $"row '{k}'");
                bc.Parameters.AddWithValue("@b", bin);
                bc.Parameters.AddWithValue("@n0", BigInteger.Parse(Big0, CultureInfo.InvariantCulture));
                bc.Parameters.AddWithValue("@n10", SqlDecimal.Parse(Big10));
                batch.BatchCommands.Add(bc);
            }
            batch.BatchCommands.Add(new SmartWireBatchCommand("SELECT COUNT(*) FROM I982_T"));
            int n = batch.ExecuteNonQuery();
            var counts = batch.BatchCommands.Select(x => x.RecordsAffected).ToList();
            Check(n == 3 && counts.SequenceEqual(new[] { 1, 1, 1, -1 }), $"batch: total {n}, each [{string.Join(",", counts)}]");
        }
        using (var batch = c.CreateBatch())
        {
            batch.BatchCommands.Add(new SmartWireBatchCommand("INSERT INTO I982_T (K) VALUES (10)"));
            batch.BatchCommands.Add(new SmartWireBatchCommand("SELECT 1/0"));
            batch.BatchCommands.Add(new SmartWireBatchCommand("INSERT INTO I982_T (K) VALUES (11)"));
            string e = Err(() => batch.ExecuteNonQuery());
            long k10 = Convert.ToInt64(Scalar(c, "SELECT COUNT(*) FROM I982_T WHERE K = 10"));
            long k11 = Convert.ToInt64(Scalar(c, "SELECT COUNT(*) FROM I982_T WHERE K = 11"));
            Check(e.Contains("Divide by 0") && k10 == 1 && k11 == 0, $"batch error: before it committed ({k10}), after it not run ({k11}): {e}");
            Exec(c, "DELETE FROM I982_T WHERE K = 10");
        }

        // 3. VARBINARY bytes and exact NUMERIC(38).
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT B, N0, N10 FROM I982_T WHERE K = 1";
            using var r = cmd.ExecuteReader();
            Check(r.Read(), "read row 1");
            var got = (byte[])r.GetValue(0);
            var buf = new byte[32];
            long len = r.GetBytes(0, 0, buf, 0, buf.Length);
            Check(got.SequenceEqual(bin) && len == bin.Length && buf.Take((int)len).SequenceEqual(bin), $"varbinary: [{Convert.ToHexString(got)}] GetBytes {len}");
            Check(r.GetSqlDecimal(1).ToString() == Big0 && r.GetFieldValue<BigInteger>(1).ToString(CultureInfo.InvariantCulture) == Big0,
                $"NUMERIC(38,0) exact: {r.GetSqlDecimal(1)}");
            Check(r.GetSqlDecimal(2).ToString() == Big10 && r.GetFieldValue<SqlDecimal>(2).ToString() == Big10 && r.GetString(2) == Big10,
                $"NUMERIC(38,10) exact: {r.GetSqlDecimal(2)}");
            string d0 = Err(() => r.GetDecimal(1)), d10 = Err(() => r.GetDecimal(2));
            Check(d0.StartsWith("[22003]") && d10.StartsWith("[22003]"), $"GetDecimal never rounds: {d10}");
        }

        // 4. A prepared command, run with new values.
        using (var p = c.CreateCommand())
        {
            p.CommandText = "INSERT INTO I982_T (K, V) VALUES (@k, @v)";
            p.Parameters.AddWithValue("@k", 0);
            p.Parameters.AddWithValue("@v", "");
            p.Prepare();
            int sum = 0;
            for (int k = 20; k < 23; k++) { p.Parameters[0].Value = k; p.Parameters[1].Value = $"prepared {k}"; sum += p.ExecuteNonQuery(); }
            Check(sum == 3 && Convert.ToInt64(Scalar(c, "SELECT COUNT(*) FROM I982_T WHERE V LIKE 'prepared %'")) == 3, $"prepared insert x3 -> {sum}");
            var bad = c.CreateCommand(); bad.CommandText = "SELECT 'open";
            Check(Err(bad.Prepare).Contains("unterminated"), "Prepare refuses an unterminated literal");
            Exec(c, "DELETE FROM I982_T WHERE K >= 20");
        }

        // 5. The data adapter: Fill, change, Update, read back.
        {
            var da = new SmartWireDataAdapter("SELECT K, V FROM I982_T ORDER BY K", c);
            da.UpdateCommand = new SmartWireCommand("UPDATE I982_T SET V = @v WHERE K = @k", c);
            da.UpdateCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@v", SourceColumn = "V" });
            da.UpdateCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@k", SourceColumn = "K", SourceVersion = DataRowVersion.Original });
            da.InsertCommand = new SmartWireCommand("INSERT INTO I982_T (K, V) VALUES (@k, @v)", c);
            da.InsertCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@k", SourceColumn = "K" });
            da.InsertCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@v", SourceColumn = "V" });
            da.DeleteCommand = new SmartWireCommand("DELETE FROM I982_T WHERE K = @k", c);
            da.DeleteCommand.Parameters.Add(new SmartWireParameter { ParameterName = "@k", SourceColumn = "K", SourceVersion = DataRowVersion.Original });
            var dt = new DataTable();
            int filled = da.Fill(dt);
            dt.Rows[0]["V"] = "O'Brien é";
            dt.Rows[2].Delete();
            dt.Rows.Add(4, "added");
            int changed = da.Update(dt);
            var after = new DataTable();
            new SmartWireDataAdapter("SELECT K, V FROM I982_T ORDER BY K", c).Fill(after);
            string seen = string.Join("|", after.Rows.Cast<DataRow>().Select(r => $"{r["K"]}={r["V"]}"));
            Check(filled == 3 && changed == 3 && seen == "1=O'Brien é|2=row '2'|4=added", $"adapter: filled {filled}, changed {changed}, now [{seen}]");
            dt.Rows[0]["V"] = "x";
            Exec(c, "DELETE FROM I982_T WHERE K = 1");
            string conc = "OK";
            try { da.Update(dt); } catch (DBConcurrencyException e) { conc = "DBConcurrencyException " + e.Message; }
            Check(conc.StartsWith("DBConcurrencyException"), $"adapter: an UPDATE of 0 rows is a concurrency error: {conc}");
        }

        // 6. The pool: reuse, transaction reset, session change, open reader.
        {
            string pcs = cs + ";Pooling=true;MaxPoolSize=2";
            int pid1, pid2, pid3, pid4, pid5;
            using (var p1 = new SmartWireConnection(pcs)) { p1.Open(); pid1 = p1.Wire.BackendPid; Scalar(p1, "SELECT 1"); }
            using (var p2 = new SmartWireConnection(pcs))
            {
                p2.Open(); pid2 = p2.Wire.BackendPid;
                var tx2 = p2.BeginTransaction();
                Exec(p2, "INSERT INTO I982_T (K) VALUES (50)");
                p2.Close();
                Check(p2.LastPoolOutcome == "returned", $"pool: the session with an open transaction is rolled back and returned: {p2.LastPoolOutcome}");
                string tc = Err(tx2.Commit);
                Check(tc.Contains("the connection closed") && tc.Contains("nothing was committed"), $"pool: Commit after the return says that the server rolled back: {tc}");
            }
            using (var p3 = new SmartWireConnection(pcs))
            {
                p3.Open(); pid3 = p3.Wire.BackendPid;
                long k50 = Convert.ToInt64(Scalar(p3, "SELECT COUNT(*) FROM I982_T WHERE K = 50"));
                Check(pid1 == pid2 && pid2 == pid3 && k50 == 0 && !p3.InTransaction, $"pool: one session reused (pids {pid1},{pid2},{pid3}); the open transaction was rolled back ({k50} rows)");
                Exec(p3, "CREATE TEMP TABLE I982_TMP (A INT)");
                p3.Close();
                Check(p3.LastPoolOutcome == "closed: a statement changed the session", $"pool: a temp table closes the session: {p3.LastPoolOutcome}");
            }
            using (var p4 = new SmartWireConnection(pcs))
            {
                p4.Open(); pid4 = p4.Wire.BackendPid;
                string tmp = Err(() => Scalar(p4, "SELECT COUNT(*) FROM I982_TMP"));
                Check(pid4 != pid3 && tmp != "OK", $"pool: the next lease is a new session (pid {pid4}), the temp table is gone: {tmp.Split('\n')[0]}");
                var rc = p4.CreateCommand(); rc.CommandText = "SELECT K FROM I982_T";
                var open = rc.ExecuteReader();
                open.Read();
                p4.Close();
                Check(p4.LastPoolOutcome == "closed: a data reader is open", $"pool: an open reader closes the session: {p4.LastPoolOutcome}");
                open.Dispose();
            }
            using (var p5 = new SmartWireConnection(pcs)) { p5.Open(); pid5 = p5.Wire.BackendPid; Check(pid5 != pid4 && Convert.ToInt32(Scalar(p5, "SELECT 7")) == 7, $"pool: a new session after the reader close (pid {pid5})"); }
            SmartWireConnection.ClearAllPools();
        }

        // 7. Streaming: 2048 narrow rows, read row by row; an early close drains.
        Exec(c, "CREATE TABLE I982_S (I INT) DISTRIBUTE ON RANDOM");
        Exec(c, "INSERT INTO I982_S VALUES (1)");
        for (int d = 0; d < 11; d++) Exec(c, $"INSERT INTO I982_S SELECT I + {1 << d} FROM I982_S");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT I FROM I982_S";
            using var r = cmd.ExecuteReader();
            Check(r.Read(), "stream: the first row");
            bool producerBusy = !r.ProducerDone;
            long n = 1, sum = r.GetInt32(0);
            while (r.Read()) { n++; sum += r.GetInt32(0); }
            Check(n == 2048 && sum == 2048L * 2049 / 2, $"stream: {n} rows, sum {sum}; producer still reading at the first row: {producerBusy}");
        }
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT I FROM I982_S";
            var r = cmd.ExecuteReader();
            for (int i = 0; i < 10; i++) r.Read();
            r.Close();
            Check(Convert.ToInt32(Scalar(c, "SELECT 5")) == 5, "stream: an early close drains, and the connection works");
        }

        // 8. TLS: SecurityLevel=3 (TLS only) still connects with the floor.
        using (var t = new SmartWireConnection(cs + ";SecurityLevel=3"))
        {
            string e = Err(t.Open);
            Check(e == "OK" && t.Wire.TlsProtocol is "TLSv1.2" or "TLSv1.3", $"TLS: SecurityLevel=3 -> {e}, {t.Wire.TlsProtocol}");
        }
    }
    finally
    {
        foreach (var t in new[] { "I982_T", "I982_S" })
        {
            try { Exec(c, "DROP TABLE " + t); Console.WriteLine($"host {hostNo}: dropped {t}"); }
            catch (SmartWireException e) { Console.WriteLine($"host {hostNo}: drop {t}: {e.Message.Split('\n')[0]}"); }
        }
    }
}
Console.WriteLine(fails == 0 ? "LiveFixes982: all checks passed" : $"LiveFixes982: {fails} failures");
return fails == 0 ? 0 : 1;
