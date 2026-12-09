using System.Data.Common;
using System.Diagnostics;
using SmartAssociates.SmartWire;

// (#743) The Async methods ran inline: the caller got the Task only after
// the statement ended, concurrent awaits ran one after another, and a token
// cancel faulted the Task with SmartWireException instead of cancelling it.
internal static class Async743
{
    public static void Run()
    {
        // The call returns the Task before the statement ends.
        {
            using var f = new Wire155.Nps();
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SLOW"; // the fake answers after 1.5 s
            var sw = Stopwatch.StartNew();
            Task<object?> t = cmd.ExecuteScalarAsync();
            long ms = sw.ElapsedMilliseconds;
            T.Check(ms < 500, $"#743 ExecuteScalarAsync returns the Task at once ({ms} ms)");
            T.Check(t.Wait(10000) && t.Status == TaskStatus.RanToCompletion, "#743 the async statement completes");
        }
        // Four connections run their statements at the same time.
        {
            var fakes = Enumerable.Range(0, 4).Select(_ => new Wire155.Nps()).ToList();
            var conns = fakes.Select(f => Wire155.Open(f)).ToList();
            var sw = Stopwatch.StartNew();
            var tasks = conns.Select(c => { var cmd = c.CreateCommand(); cmd.CommandText = "SLOW"; return cmd.ExecuteNonQueryAsync(); }).ToArray();
            bool ok = Task.WaitAll(tasks, 20000);
            long ms = sw.ElapsedMilliseconds;
            T.Check(ok && ms < 4000, $"#743 four 1.5 s statements run concurrently ({ms} ms, serial is 6000)");
            foreach (var c in conns) c.Dispose();
            foreach (var f in fakes) f.Dispose();
        }
        // A token cancel cancels the Task, and the connection stays usable.
        foreach (var text in new[] { "ERROR:  Query was cancelled.", "ERROR:  Transaction rolled back by client" })
        {
            using var f = new Wire155.Nps { LateCancelMs = 0, CancelText = text };
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "LONG"; // ends only on a cancel, else after 20 s
            using var cts = new CancellationTokenSource(300);
            var sw = Stopwatch.StartNew();
            var t = cmd.ExecuteNonQueryAsync(cts.Token);
            string got;
            try { t.Wait(15000); got = "no exception, status " + t.Status; }
            catch (AggregateException a) { got = a.InnerException!.GetType().Name; }
            long ms = sw.ElapsedMilliseconds;
            T.Check(t.IsCanceled, $"#743 a token cancel gives a Canceled Task ({text}): {got}, status {t.Status}");
            T.Check(ms < 5000, $"#743 the token ends the statement soon ({ms} ms)");
            T.Check(Wire155.Scalar(c, "SELECT 42") == "42", "#743 the connection stays usable after a token cancel");
        }
        // The same through await: the caller catches OperationCanceledException.
        {
            using var f = new Wire155.Nps { LateCancelMs = 0 };
            using var c = Wire155.Open(f);
            using DbCommand cmd = c.CreateCommand();
            cmd.CommandText = "LONG";
            using var cts = new CancellationTokenSource(300);
            string got = Task.Run(async () =>
            {
                try { await using var r = await cmd.ExecuteReaderAsync(cts.Token); return "no exception"; }
                catch (OperationCanceledException) { return "OCE"; }
                catch (Exception e) { return e.GetType().Name + ": " + e.Message; }
            }).Result;
            T.Check(got == "OCE", "#743 await ExecuteReaderAsync catches OperationCanceledException: " + got);
        }
        // A token cancelled before the call sends nothing.
        {
            using var f = new Wire155.Nps();
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT 1";
            int before = f.Count;
            var t = cmd.ExecuteScalarAsync(new CancellationToken(true));
            T.Check(t.IsCanceled && f.Count == before, "#743 a cancelled token sends nothing");
        }
        // A statement with an unused token still returns its value.
        {
            using var f = new Wire155.Nps();
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT 42";
            using var cts = new CancellationTokenSource();
            var t = cmd.ExecuteScalarAsync(cts.Token);
            T.Check(t.Wait(10000) && Convert.ToString(t.Result) == "42", "#743 an async scalar returns the value");
        }
    }
}
