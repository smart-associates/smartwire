using System.Data.Common;
using System.Diagnostics;
using System.Net.Sockets;
using System.Text;
using SmartAssociates.SmartWire;
using static Wire155;

// (#816) SmartWireDataReader held the whole result: ExecuteReader read every
// row into a list before it returned, so 1M rows needed memory for 1M rows,
// and the first row came only after the last one. The reader now reads rows
// from the socket as Read() advances, through a bounded buffer.
internal static class Stream816
{
    /// <summary>The fake's answers for this test. Returns false for any
    /// other SQL. MANY n: n one-column rows, written in batches, ending on a
    /// cancel. MANYFAIL n: n rows, then 'Divide by 0'. GATED: one row, then
    /// the rest only after the test opens the gate.</summary>
    internal static bool Answer(Nps f, NetworkStream ns, string sql)
    {
        if (sql == "STALL")
        {
            // ten rows, then no more until a cancel (at most 20 s)
            f.SetBusy(true);
            ns.Write(RowDesc("S", 23));
            for (int i = 1; i <= 10; i++) ns.Write(Row(i.ToString()));
            ns.Flush();
            bool stallHit = false;
            for (int k = 0; k < 400 && !stallHit; k++) { stallHit = f.TakeCancelHit(); if (!stallHit) Thread.Sleep(50); }
            f.SetBusy(false);
            ns.Write(stallHit ? Frame('E', Encoding.UTF8.GetBytes(f.CancelText + "\n\0")) : Tag("SELECT"));
            ns.Write(Z);
            ns.Flush();
            return true;
        }
        if (sql.StartsWith("TRICKLE "))
        {
            // #816 drain option: one row, then n rows with a gap of g ms each.
            var a = sql.Split(' ');
            int tn = int.Parse(a[1]), g = int.Parse(a[2]);
            f.SetBusy(true);
            ns.Write(Cat(RowDesc("T", 23), Row("1")));
            ns.Flush();
            for (int i = 2; i <= tn + 1; i++) { Thread.Sleep(g); ns.Write(Row(i.ToString())); ns.Flush(); }
            f.SetBusy(false);
            ns.Write(Cat(Tag("SELECT"), Z));
            ns.Flush();
            return true;
        }
        if (sql == "SILENT")
        {
            // #816 drain option: two rows, then nothing for 8 s.
            f.SetBusy(true);
            ns.Write(Cat(RowDesc("S", 23), Row("1"), Row("2")));
            ns.Flush();
            Thread.Sleep(8000);
            f.SetBusy(false);
            try { ns.Write(Cat(Tag("SELECT"), Z)); ns.Flush(); } catch (IOException) { /* the client closed */ }
            return true;
        }
        if (sql == "GATED")
        {
            ns.Write(Cat(RowDesc("G", 23), Row("1")));
            ns.Flush();
            f.Gate.Wait(5000);
            ns.Write(Cat(Row("2"), Row("3"), Tag("SELECT"), Z));
            ns.Flush();
            return true;
        }
        bool fail = sql.StartsWith("MANYFAIL ");
        if (!fail && !sql.StartsWith("MANY ")) return false;
        int n = int.Parse(sql[(fail ? 9 : 5)..]);
        f.SetBusy(true);
        f.RowsWritten = 0;
        ns.Write(RowDesc("N", 23));
        var buf = new MemoryStream();
        bool hit = false;
        for (int i = 1; i <= n; i++)
        {
            buf.Write(Row(i.ToString()));
            if (i % 1000 == 0 || i == n)
            {
                ns.Write(buf.GetBuffer(), 0, (int)buf.Length);
                buf.SetLength(0);
                f.RowsWritten = i;
                if (f.TakeCancelHit()) { hit = true; break; }
            }
        }
        f.SetBusy(false);
        if (hit) ns.Write(Frame('E', Encoding.UTF8.GetBytes(f.CancelText + "\n\0")));
        else if (fail) ns.Write(Frame('E', Encoding.UTF8.GetBytes("ERROR:  Divide by 0\n\0")));
        else ns.Write(Tag("SELECT"));
        ns.Write(Z);
        ns.Flush();
        return true;
    }

    private static string Err(Action a)
    {
        try { a(); return "no error"; }
        catch (Exception e) { return e.GetType().Name + ": " + e.Message + " [" + (e as DbException)?.SqlState + "]"; }
    }

    private static void Exec(SmartWireConnection c, string sql)
    {
        using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        cmd.ExecuteScalar();
    }

    public static void Run()
    {
        // 1. The first row arrives before the server sends the last one.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "GATED";
            var sw = Stopwatch.StartNew();
            var t = Task.Run(() =>
            {
                using var r = cmd.ExecuteReader();
                bool first = r.Read() && r.GetInt32(0) == 1;
                long ms = sw.ElapsedMilliseconds;
                f.Gate.Set();
                int sum = 1;
                while (r.Read()) sum += r.GetInt32(0);
                return (first, ms, sum);
            });
            bool done = t.Wait(15000);
            f.Gate.Set();
            T.Check(done && t.Result.first && t.Result.ms < 2500,
                $"#816 the first row is read while the server still holds the rest ({(done ? t.Result.ms : -1)} ms, gate 5000 ms)");
            T.Check(done && t.Result.sum == 6, "#816 the rest of the rows follows");
        }
        // 2. 1M rows with flat memory.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 1000000";
            long before = GC.GetTotalMemory(true);
            long peak = 0, n = 0, sum = 0;
            using (var r = cmd.ExecuteReader())
            {
                while (r.Read())
                {
                    n++; sum += r.GetInt32(0);
                    if (n % 100000 == 0) peak = Math.Max(peak, GC.GetTotalMemory(true) - before);
                }
            }
            Console.WriteLine($"#816 1M rows: managed heap growth at most {peak / 1024} KiB");
            T.Check(n == 1000000 && sum == 500000500000L, $"#816 every row of 1M arrives once ({n})");
            T.Check(peak < 16L * 1024 * 1024, $"#816 memory stays flat for 1M rows (growth {peak / 1024} KiB, limit 16 MiB)");
        }
        // 3. Dispose after 10 rows drains the rest: no cancel, no socket close,
        //    and the next statement reads its own answer.
        {
            using var f = new Nps { LateCancelMs = 0 };
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 200000";
            int got = 0;
            using (var r = cmd.ExecuteReader())
                while (got < 10 && r.Read()) got++;
            T.Check(got == 10, "#816 ten rows read before the early dispose");
            T.Check(Scalar(c, "SELECT 42") == "42", "#816 after an early dispose the next statement reads its own answer");
            var ev = f.EventList();
            T.Check(!ev.Contains("eof") && !ev.Contains("cancel"), $"#816 the early dispose drained: no cancel, no close ({string.Join(",", ev)})");
            T.Check(f.RowsWritten == 200000, $"#816 the server sent every row ({f.RowsWritten})");
        }
        // 4. A second command while a reader is open: a clear busy error,
        //    nothing sent; after Dispose the connection works.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 200000";
            int sent;
            string e;
            using (var r = cmd.ExecuteReader())
            {
                r.Read();
                sent = f.Count;
                e = Err(() => Exec(c, "SELECT 42"));
                T.Check(r.Read() && r.GetInt32(0) == 2, "#816 the open reader goes on after the refusal");
            }
            T.Check(e.Contains("data reader is open"), $"#816 a second command while a reader is open is refused clearly: {e}");
            T.Check(f.Count == sent, "#816 the refused command sent nothing");
            T.Check(Scalar(c, "SELECT 43") == "43", "#816 after the reader is disposed the connection works");
        }
        // 4b. A small answer that is already all in the buffer keeps the
        //     connection busy too, until the reader reaches its end.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT 5";
            using var r = cmd.ExecuteReader();
            Thread.Sleep(300);
            string e = Err(() => Exec(c, "SELECT 42"));
            T.Check(e.Contains("data reader is open"), $"#816 a buffered small answer still keeps the connection busy: {e}");
            T.Check(r.Read() && !r.Read(), "#816 the small reader reads its row");
            T.Check(Err(() => Exec(c, "SELECT 42")) == "no error", "#816 a reader at its end frees the connection without Dispose");
        }
        // 5. NextResult, RecordsAffected, HasRows, Notices keep their meaning.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "INSERT INTO T VALUES (1); SELECT 5; NOROW; SELECT 6";
            using var r = cmd.ExecuteReader();
            T.Check(r.HasRows && r.Read() && r.GetInt32(0) == 5 && !r.Read(), "#816 the first result set");
            T.Check(r.NextResult() && !r.HasRows && !r.Read(), "#816 an empty result set has HasRows false");
            T.Check(r.NextResult() && r.HasRows && r.Read() && r.GetInt32(0) == 6, "#816 the third result set");
            T.Check(!r.NextResult(), "#816 no more result sets");
            T.Check(r.RecordsAffected == 1, $"#816 RecordsAffected keeps the INSERT count ({r.RecordsAffected})");
            cmd.CommandText = "EXPLAIN SELECT 1";
            using var r2 = (SmartWireDataReader)cmd.ExecuteReader();
            T.Check(r2.FieldCount == 0 && r2.Notices.Count == 2, $"#816 a notice-only text gives FieldCount 0 and its notices ({r2.Notices.Count})");
        }
        // 6. A server error after some rows: Read throws it with its
        //    SQLSTATE; a transaction is marked failed; the session stays.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var tx = c.BeginTransaction();
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANYFAIL 5000";
            int got = 0;
            string e = Err(() => { using var r = cmd.ExecuteReader(); while (r.Read()) got++; });
            T.Check(got == 5000 && e.Contains("Divide by 0") && e.Contains("[22012]"), $"#816 a late server error reaches Read ({got} rows): {e}");
            string e2 = Err(() => Exec(c, "SELECT 1"));
            T.Check(e2.Contains("[25P02]"), $"#816 the transaction is failed after the late error: {e2}");
        }
        // 7. ReadAsync with a token: the token cancels the running statement;
        //    the connection stays usable and the socket stays open.
        {
            using var f = new Nps { LateCancelMs = 0 };
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 3000000";
            using var cts = new CancellationTokenSource();
            string e = "no error";
            int got = 0;
            var sw = Stopwatch.StartNew();
            try
            {
                using var r = cmd.ExecuteReaderAsync().Result;
                while (r.ReadAsync(cts.Token).Result)
                    if (++got == 1000) cts.Cancel();
            }
            catch (AggregateException a) { e = a.InnerException!.GetType().Name; }
            catch (Exception x) { e = x.GetType().Name + ": " + x.Message; }
            T.Check(e is "TaskCanceledException" or "OperationCanceledException", $"#816 ReadAsync with a cancelled token ends with a cancel ({e}, {got} rows)");
            T.Check(sw.ElapsedMilliseconds < 15000, $"#816 the token cancel ends the stream soon ({sw.ElapsedMilliseconds} ms)");
            T.Check(f.EventList().Contains("cancel") && !f.EventList().Contains("eof"), $"#816 the token sent a server cancel and kept the socket ({string.Join(",", f.EventList())})");
            T.Check(f.RowsWritten < 3000000, "#816 the server stopped early");
            T.Check(Scalar(c, "SELECT 42") == "42", "#816 the connection stays usable after a token cancel");
        }
        // 8. PR #821 review: the timeout counts only the time spent waiting
        //    for the server. A fast server and a slow caller (2 s of pauses,
        //    CommandTimeout 1 s) read every row, with no cancel.
        {
            using var f = new Nps { LateCancelMs = 0 };
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 8192";
            cmd.CommandTimeout = 1;
            int got = 0;
            string e = Err(() =>
            {
                using var r = cmd.ExecuteReader();
                while (r.Read()) if (++got % 1000 == 0) Thread.Sleep(250);
            });
            T.Check(e == "no error" && got == 8192, $"#816 a slow caller is not timed out ({got} rows): {e}");
            T.Check(!f.EventList().Contains("cancel"), "#816 no cancel was sent for a slow caller");
        }
        // 8b. A server that really stalls still times out: the next Read gives
        //     "query timeout expired" (57014), and the socket stays open.
        {
            using var f = new Nps { LateCancelMs = 0 };
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "STALL";
            cmd.CommandTimeout = 1;
            int got = 0;
            var sw = Stopwatch.StartNew();
            string e = Err(() => { using var r = cmd.ExecuteReader(); while (r.Read()) got++; });
            T.Check(got == 10 && e.Contains("query timeout expired") && e.Contains("[57014]"), $"#816 a stalled server times out ({got} rows, {sw.ElapsedMilliseconds} ms): {e}");
            T.Check(sw.ElapsedMilliseconds < 8000, "#816 the stall timeout comes soon");
            T.Check(!f.EventList().Contains("eof"), "#816 the timeout did not close the socket");
            T.Check(Scalar(c, "SELECT 42") == "42", "#816 the connection stays usable after the timeout");
        }
        // 9. Connection.Close with an open reader is an early end: it drains
        //    and sends NO cancel (owner decision 2026-12-09), then closes.
        {
            using var f = new Nps { LateCancelMs = 0 };
            var c = Open(f);
            var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 200000";
            var r = cmd.ExecuteReader();
            r.Read();
            var sw = Stopwatch.StartNew();
            c.Close();
            Thread.Sleep(300);
            var ev = f.EventList();
            T.Check(sw.ElapsedMilliseconds < 15000, $"#816 Close with an open reader ends ({sw.ElapsedMilliseconds} ms)");
            T.Check(!ev.Contains("cancel") && ev.Contains("eof"), $"#816 Close with an open reader drains with no cancel, then closes ({string.Join(",", ev)})");
            T.Check(f.RowsWritten == 200000, $"#816 Close read the whole answer before the socket close ({f.RowsWritten})");
            T.Check(Err(() => { while (r.Read()) { } }) != "no error", "#816 the reader of a closed connection does not end as a success");
            T.Check(((SmartWireDataReader)r).ProducerDone, "#816 Connection.Close frees the producer thread of a never-disposed reader");
            r.Dispose();
        }
        // 11. DrainTimeout: a slow server (gaps 400 ms < 1 s limit, total
        //     2.4 s > limit) ends normally after an early dispose.
        {
            using var f = new Nps { LateCancelMs = 0 };
            using var c = Open(f, ";DrainTimeout=1");
            using var cmd = c.CreateCommand();
            cmd.CommandText = "TRICKLE 6 400";
            var sw = Stopwatch.StartNew();
            string e = Err(() => { using var r = cmd.ExecuteReader(); r.Read(); r.Close(); });
            T.Check(e == "no error" && sw.ElapsedMilliseconds > 2000, $"#816 a slow but live drain does not fail ({sw.ElapsedMilliseconds} ms): {e}");
            T.Check(!f.EventList().Contains("cancel"), "#816 the slow drain sent no cancel");
            T.Check(Scalar(c, "SELECT 42") == "42", "#816 the connection stays usable after a slow drain");
        }
        // 12. DrainTimeout: a silent server after an early Close: the driver
        //     closes the connection with a clear error and sends NO cancel.
        {
            using var f = new Nps { LateCancelMs = 0 };
            using var c = Open(f, ";DrainTimeout=1");
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SILENT";
            var sw = Stopwatch.StartNew();
            string e = Err(() => { using var r = cmd.ExecuteReader(); r.Read(); r.Close(); });
            T.Check(sw.ElapsedMilliseconds < 6000, $"#816 the DrainTimeout ends the drain of a silent server ({sw.ElapsedMilliseconds} ms)");
            T.Check(e.Contains("DrainTimeout") && e.Contains("may still run the statement") && e.Contains("rolls back an open transaction"),
                $"#816 the drain error says what the server may still do: {e}");
            T.Check(!f.EventList().Contains("cancel"), $"#816 an early end never sends a cancel ({string.Join(",", f.EventList())})");
            T.Check(Scalar(c, "SELECT 1").StartsWith("ERR"), "#816 the connection is closed after the drain limit");
        }
        // 12b. PR #839 review: Connection.Close with an open reader on a
        //      silent server throws the DrainTimeout error after the close,
        //      and sends NO cancel.
        {
            using var f = new Nps { LateCancelMs = 0 };
            var c = Open(f, ";DrainTimeout=1");
            var cmd = c.CreateCommand();
            cmd.CommandText = "SILENT";
            var r = cmd.ExecuteReader();
            r.Read();
            var sw = Stopwatch.StartNew();
            string e = Err(() => c.Close());
            T.Check(sw.ElapsedMilliseconds < 6000, $"#816 Connection.Close ends by the DrainTimeout ({sw.ElapsedMilliseconds} ms)");
            T.Check(e.Contains("DrainTimeout") && e.Contains("may still run the statement") && e.Contains("rolls back an open transaction"),
                $"#816 Connection.Close throws the drain error: {e}");
            T.Check(c.State == System.Data.ConnectionState.Closed, "#816 the connection is closed after the throw");
            T.Check(!f.EventList().Contains("cancel"), $"#816 Connection.Close of a silent stream sends no cancel ({string.Join(",", f.EventList())})");
            T.Check(Err(() => c.Close()) == "no error", "#816 a second Close does not throw again");
            r.Dispose();
        }
        // 13. The DrainTimeout key: default 60 s, a set value, bad values refused.
        {
            using var f = new Nps();
            using var c = Open(f);
            T.Check(c.DrainTimeoutSeconds == 60, $"#816 DrainTimeout defaults to 60 s ({c.DrainTimeoutSeconds})");
            using var f2 = new Nps();
            using var c2 = Open(f2, ";DrainTimeout=5");
            T.Check(c2.DrainTimeoutSeconds == 5, "#816 DrainTimeout=5 is read");
            foreach (var bad in new[] { "0", "-1", "abc", "1.5" })
            {
                using var f3 = new Nps();
                string e = Err(() => Open(f3, ";DrainTimeout=" + bad).Dispose());
                T.Check(e.Contains("DrainTimeout must be a whole number"), $"#816 DrainTimeout={bad} is refused: {e}");
            }
        }
        // 10. PR #821 review: a reader whose whole answer is in its buffer
        //     refuses use after Connection.Close; it never ends as a success.
        {
            using var f = new Nps();
            var c = Open(f);
            var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT 5";
            var r = cmd.ExecuteReader();
            Thread.Sleep(200);
            c.Close();
            string e = Err(() => r.Read());
            T.Check(e.Contains("connection of this data reader is closed"), $"#816 a buffered reader refuses use after Connection.Close: {e}");
            r.Dispose();
        }
    }
}
