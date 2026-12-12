using SmartAssociates.SmartWire;

// (#743 review of PR #758) A late 50 ms retry of the token callback must
// never cancel the NEXT statement of the same command. The hooks make the
// retry happen before the statement starts, then hold the retry until the
// next statement runs (at most 3 s).
internal static class Async743Race
{
    public static void Run()
    {
        using var f = new Wire155.Nps { LateCancelMs = 0 };
        using var c = Wire155.Open(f);
        using var cmd = c.CreateCommand();
        var reached = new ManualResetEventSlim();
        var go = new ManualResetEventSlim();
        int once = 0;
        SmartWireCommand.AsyncCancelHook = isRetry =>
        {
            if (!isRetry || Interlocked.Exchange(ref once, 1) == 1) return;
            reached.Set();
            go.Wait(3000);
        };
        // The statement starts only after the retry is held in the hook.
        var entered = new ManualResetEventSlim();
        SmartWireCommand.AsyncBodyHook = () => { entered.Set(); reached.Wait(5000); };
        try
        {
            cmd.CommandText = "SLOW"; // the fake answers after 1.5 s
            using var cts = new CancellationTokenSource();
            // #1016: an async call runs on the caller's thread until its
            // first await, so the blocking body hook would block this test
            // thread. Start the call on a pool thread instead.
            var first = Task.Run(() => cmd.ExecuteScalarAsync(cts.Token));
            T.Check(entered.Wait(5000), "#743 race: the async call started");
            cts.Cancel(); // no run yet: the callback schedules a retry
            T.Check(reached.Wait(5000), "#743 race: the retry reached the hook");
            try { first.Wait(10000); } catch (AggregateException) { /* a cancel of the first is allowed */ }
            SmartWireCommand.AsyncBodyHook = null;
            // The next statement on the same command, with no token.
            cmd.CommandText = "SLOW";
            var second = Task.Run(() => Wire155.Err(() => cmd.ExecuteNonQuery()));
            Thread.Sleep(300);
            go.Set(); // a held retry goes on while the second statement runs
            string e = second.Wait(10000) ? second.Result : "BAD hang";
            T.Check(e == "OK", "#743 race: a late retry does not cancel the next statement: " + e);
            T.Check(Wire155.Scalar(c, "SELECT 42") == "42", "#743 race: the connection stays usable");
        }
        finally { SmartWireCommand.AsyncCancelHook = null; SmartWireCommand.AsyncBodyHook = null; }
    }
}
