using System.Data.Common;
using System.Diagnostics;
using SmartAssociates.SmartWire;
using static Wire155;

// (#1016) Real async methods. Before, each async call ran the sync path on a
// dedicated thread (#743), so every waiting call held a thread, and
// BeginTransactionAsync, CommitAsync, RollbackAsync, NextResultAsync,
// CloseAsync and DisposeAsync ran the sync path inline.
internal static class Async1016
{
    public static void Run()
    {
        NoThreadWhileWaiting();
        Transactions();
        ReaderAsync();
        LateCancel();
        OpenAsyncNoThread();
        CloseAsyncDrains();
        PoolAsync();
    }

    /// <summary>OpenAsync waits for the login with no thread, and its token
    /// ends the wait (no statement runs then, so the socket can close).
    /// The fake accepts TCP and never answers.</summary>
    static void OpenAsyncNoThread()
    {
        const int n = 24;
        var l = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
        l.Start(n * 2);
        int port = ((System.Net.IPEndPoint)l.LocalEndpoint).Port;
        using var cts = new CancellationTokenSource();
        Task[] tasks = Array.Empty<Task>();
        Thread.Sleep(200);
        int before = Threads();
        // A sync Open behind OpenAsync would block here: start on a thread
        // and give it 3 s.
        var starter = new Thread(() => tasks = Enumerable.Range(0, n).Select(_ =>
            new SmartWireConnection($"Host=127.0.0.1;Port={port};Database=D;Username=u;Password=p").OpenAsync(cts.Token)).ToArray())
            { IsBackground = true };
        starter.Start();
        bool started = starter.Join(3000);
        Thread.Sleep(700);
        int during = Threads();
        T.Check(started, "#1016 OpenAsync returns its Task at once while the server does not answer");
        T.Check(during - before < n / 2, $"#1016 OpenAsync: no thread waits for the login ({before} threads before, {during} while {n} opens wait)");
        cts.Cancel();
        bool ended = started && Task.WaitAll(tasks.Select(t => t.ContinueWith(_ => { })).ToArray(), 10000);
        T.Check(ended && tasks.All(t => t.IsCanceled), $"#1016 the OpenAsync token ends the login wait as Canceled: {string.Join(",", tasks.Select(t => t.Status).Distinct())}");
        l.Stop();
    }

    /// <summary>CloseAsync during a running statement of another call: the
    /// cancel goes out first, the statement drains, then the socket closes (#188).</summary>
    static void CloseAsyncDrains()
    {
        // The fake applies the cancel 1 s after it arrives.
        using var f = new Nps { LateCancelMs = 1000 };
        var c = Open(f);
        var cmd = c.CreateCommand();
        cmd.CommandText = "LONG"; // ends only on a cancel
        var run = cmd.ExecuteNonQueryAsync();
        Thread.Sleep(300);
        var sw = Stopwatch.StartNew();
        var close = c.CloseAsync();
        long callMs = sw.ElapsedMilliseconds;
        T.Check(callMs < 500, $"#1016 CloseAsync returns its Task before the drain ends ({callMs} ms; the drain takes 1 s)");
        bool closed = close.Wait(15000);
        bool runEnded = run.ContinueWith(_ => { }).Wait(5000);
        Thread.Sleep(300);
        var ev = f.EventList();
        int iCancel = ev.IndexOf("cancel"), iEof = ev.IndexOf("eof");
        T.Check(closed && close.Status == TaskStatus.RanToCompletion && c.State == System.Data.ConnectionState.Closed, $"#1016 CloseAsync during a statement completes ({sw.ElapsedMilliseconds} ms): {close.Status}");
        T.Check(runEnded && run.IsFaulted, $"#1016 the running statement ends with an error: {run.Status}");
        T.Check(iCancel >= 0 && iEof > iCancel, $"#1016 CloseAsync sends the cancel before the socket closes: {string.Join(",", ev)}");
    }

    /// <summary>The pool under async: CloseAsync gives the session back,
    /// OpenAsync lends it again, and an exhausted pool fails after PoolTimeout.</summary>
    static void PoolAsync()
    {
        using var f = new Nps();
        string cs = $"Host=127.0.0.1;Port={f.Port};Database=D;Username=u;Password=p;Pooling=true;MaxPoolSize=1;PoolTimeout=1";
        string got = Task.Run(async () =>
        {
            var log = new List<string>();
            var a = new SmartWireConnection(cs);
            await a.OpenAsync();
            var wa = a.Wire;
            await a.CloseAsync();
            log.Add(a.LastPoolOutcome ?? "null");
            var b = new SmartWireConnection(cs);
            await b.OpenAsync();
            log.Add(ReferenceEquals(b.Wire, wa) ? "same" : "other");
            var x = new SmartWireConnection(cs);
            var sw = Stopwatch.StartNew();
            try { await x.OpenAsync(); log.Add("opened"); }
            catch (SmartWireException e) { log.Add(e.Message.StartsWith("connection pool exhausted") && sw.ElapsedMilliseconds >= 900 ? "exhausted" : e.Message); }
            await b.DisposeAsync();
            log.Add(b.LastPoolOutcome ?? "null");
            return string.Join(",", log);
        }).Result;
        SmartWireConnection.ClearAllPools();
        T.Check(got == "returned,same,exhausted,returned", $"#1016 pool with OpenAsync, CloseAsync, DisposeAsync: {got}");
    }

    static int Threads() { using var p = Process.GetCurrentProcess(); return p.Threads.Count; }

    /// <summary>N statements wait for the server at the same time. With
    /// real async I/O no thread waits; the #743 design held one thread per
    /// call (two per reader).</summary>
    static void NoThreadWhileWaiting()
    {
        const int n = 24;
        foreach (string kind in new[] { "nonquery", "reader" })
        {
            var fakes = Enumerable.Range(0, n).Select(_ => new Nps()).ToList();
            var conns = fakes.Select(f => Open(f)).ToList();
            Thread.Sleep(300);
            int before = Threads();
            var sw = Stopwatch.StartNew();
            var tasks = conns.Select(c =>
            {
                var cmd = c.CreateCommand();
                cmd.CommandText = "SLOW"; // the fake answers after 1.5 s
                return kind == "nonquery"
                    ? (Task)cmd.ExecuteNonQueryAsync()
                    : cmd.ExecuteReaderAsync().ContinueWith(t => { using var r = t.Result; while (r.Read()) { } }, TaskScheduler.Default);
            }).ToArray();
            long startMs = sw.ElapsedMilliseconds;
            Thread.Sleep(700);
            int during = Threads();
            bool ok = Task.WaitAll(tasks, 20000);
            T.Check(startMs < 1000, $"#1016 {kind}: {n} async calls return their Tasks at once ({startMs} ms)");
            T.Check(during - before < n / 2, $"#1016 {kind}: no thread waits for the server ({before} threads before, {during} while {n} calls wait)");
            T.Check(ok && tasks.All(t => t.Status == TaskStatus.RanToCompletion), $"#1016 {kind}: every async call completes");
            foreach (var c in conns) c.Dispose();
            foreach (var f in fakes) f.Dispose();
        }
    }

    static void Transactions()
    {
        using var f = new Nps { CommitDelayMs = 1500 };
        using var c = Open(f);
        var tx = c.BeginTransactionAsync().AsTask().GetAwaiter().GetResult();
        T.Check(c.InTransaction, "#1016 BeginTransactionAsync opens a transaction");
        NonQuery(c, "INSERT INTO T VALUES (5)");
        var sw = Stopwatch.StartNew();
        var commit = tx.CommitAsync();
        long ms = sw.ElapsedMilliseconds;
        T.Check(ms < 700, $"#1016 CommitAsync returns the Task before the COMMIT answer ({ms} ms; the fake waits 1500 ms)");
        T.Check(commit.Wait(10000) && commit.Status == TaskStatus.RanToCompletion, $"#1016 CommitAsync completes: {commit.Status}");
        T.Check(!c.InTransaction && f.Table.Contains(5), "#1016 CommitAsync committed the row");
        // RollbackAsync and DisposeAsync roll back.
        var tx2 = (SmartWireTransaction)((DbConnection)c).BeginTransactionAsync().AsTask().GetAwaiter().GetResult();
        NonQuery(c, "INSERT INTO T VALUES (6)");
        tx2.RollbackAsync().GetAwaiter().GetResult();
        T.Check(!c.InTransaction && !f.Table.Contains(6), "#1016 RollbackAsync rolled the row back");
        var tx3 = c.BeginTransactionAsync().AsTask().GetAwaiter().GetResult();
        NonQuery(c, "INSERT INTO T VALUES (7)");
        tx3.DisposeAsync().AsTask().GetAwaiter().GetResult();
        T.Check(!c.InTransaction && !f.Table.Contains(7), "#1016 DisposeAsync of an open transaction rolls back");
    }

    static void ReaderAsync()
    {
        using var f = new Nps();
        using var c = Open(f);
        string got = Task.Run(async () =>
        {
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT 1; SELECT 2";
            var log = new List<string>();
            await using (var r = await cmd.ExecuteReaderAsync())
            {
                while (await r.ReadAsync()) log.Add(r.GetValue(0).ToString()!);
                log.Add("next=" + await r.NextResultAsync());
                while (await r.ReadAsync()) log.Add(r.GetValue(0).ToString()!);
                log.Add("next=" + await r.NextResultAsync());
            }
            // An early end: CloseAsync reads the rest, and the connection works.
            var r2 = await cmd.ExecuteReaderAsync();
            await r2.CloseAsync();
            log.Add("closed=" + r2.IsClosed);
            using var cmd2 = c.CreateCommand();
            cmd2.CommandText = "SELECT 42";
            log.Add("after=" + await cmd2.ExecuteScalarAsync());
            return string.Join(",", log);
        }).Result;
        T.Check(got == "1,next=True,2,next=False,closed=True,after=42", $"#1016 ReadAsync, NextResultAsync, CloseAsync: {got}");
    }

    /// <summary>#1016 late-cancel rule (as #1025): a token that fires after
    /// the complete answer ('Z') sends no cancel request, and the call
    /// gives its result.</summary>
    static void LateCancel()
    {
        using var f = new Nps { LateCancelMs = 0 };
        using var c = Open(f);
        using var cts = new CancellationTokenSource();
        c.Wire.AfterInStepHook = () => cts.Cancel();
        using var cmd = c.CreateCommand();
        cmd.CommandText = "SELECT 9";
        string got;
        try { got = Convert.ToString(cmd.ExecuteScalarAsync(cts.Token).GetAwaiter().GetResult())!; }
        catch (Exception e) { got = e.GetType().Name + ": " + e.Message; }
        c.Wire.AfterInStepHook = null;
        Thread.Sleep(300); // a retry of the token callback runs after 50 ms
        T.Check(got == "9", $"#1016 a token after the complete answer keeps the result: {got}");
        T.Check(!f.EventList().Contains("cancel"), $"#1016 a token after the complete answer sends no cancel: {string.Join(",", f.EventList())}");
        // The same for Cancel() on the sync path.
        c.Wire.AfterInStepHook = () => cmd.Cancel();
        cmd.CommandText = "SELECT 8";
        string sync = Err(() => got = Convert.ToString(cmd.ExecuteScalar())!);
        T.Check(sync == "OK" && got == "8", $"#1016 Cancel() after the complete answer keeps the result: {sync} {got}");
        c.Wire.AfterInStepHook = null;
        Thread.Sleep(300);
        T.Check(!f.EventList().Contains("cancel"), $"#1016 Cancel() after the complete answer sends no cancel: {string.Join(",", f.EventList())}");
    }
}
