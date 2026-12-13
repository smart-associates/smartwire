using System.Data;
using System.Diagnostics;
using SmartAssociates.SmartWire;

// Batch B2: two rules for a cancel during a transaction or a load.
//
// TRANSACTION GUARD RULE (review of go #1113 round 2): a guard on COMMIT or
// ROLLBACK text applies only to the statements of the caller. The driver's
// own COMMIT and ROLLBACK (Commit(), Rollback(), Dispose, the rollback of
// the load after a cancel or a timeout) must never be refused. Test: a
// cancel or a timeout inside the transaction, then ROLLBACK is sent and the
// connection stays usable.
//
// HELD CANCEL GAP (found by the B2 cancel cleanup test): a cancel that the
// driver holds (9.10.1) while the reader is between the held-cancel check
// of a fill and its read was never probed, so it stayed held until the
// 30 s cap. The statement then waited on the server for 30 s.
internal static class CancelTxB2
{
    const string Stall = "SELECT 'icx_stall'";

    static Exception? Catch(Action a)
    {
        try { a(); return null; } catch (Exception e) { return e; }
    }

    static string Show(Exception? e) => e is null ? "OK" : $"{e.GetType().Name}: {(e is SmartWireException s && s.SqlState is { } st ? $"[{st}] " : "")}{e.Message}";

    static int Count(LoadNps f, string sql)
    {
        lock (f.Sql) return f.Sql.Count(s => s.Trim().Equals(sql, StringComparison.OrdinalIgnoreCase));
    }

    static bool Usable(SmartWireConnection c)
    {
        try { return c.State == ConnectionState.Open && Wire155.Scalar(c, "SELECT version()").Contains("Release"); }
        catch (Exception) { return false; }
    }

    public static void Run()
    {
        using var tmp = new PrivateTemp("CancelTxB2");
        HeldCancelGap();
        RollbackAfterCancel(dispose: false);
        RollbackAfterCancel(dispose: true);
        RollbackAfterTimeout();
        CommitAfterCancel();
        OwnLoadTxCancel();
        CallerLoadTxCancel();
    }

    // Cancel() runs in the gap between the held-cancel check of the fill and
    // the read (the same gap is open to the timeout timer and the token).
    // The probe must still send the held cancel within a short time.
    static void HeldCancelGap()
    {
        foreach (bool async in new[] { false, true })
        {
            string mode = async ? "async" : "sync";
            using var f = new LoadNps { StallSql = Stall };
            using var c = f.Open();
            using var cmd = c.CreateCommand();
            cmd.CommandText = Stall;
            bool armed = false, fired = false;
            c.Wire.ReadGapHook = () =>
            {
                if (!armed || fired) return;
                fired = true;
                cmd.Cancel();
            };
            var sw = Stopwatch.StartNew();
            armed = true;
            var e = Catch(() => { if (async) cmd.ExecuteNonQueryAsync().GetAwaiter().GetResult(); else cmd.ExecuteNonQuery(); });
            sw.Stop();
            c.Wire.ReadGapHook = null;
            T.Check(fired, $"B2 held cancel gap ({mode}): Cancel() ran in the gap of the fill");
            T.Check(f.Cancels >= 1 && sw.Elapsed < TimeSpan.FromSeconds(3),
                $"B2 held cancel gap ({mode}): the held cancel goes out at once, not after the 30 s cap ({sw.Elapsed.TotalMilliseconds:0} ms, {f.Cancels} cancels)");
            T.Check(e is SmartWireException { SqlState: "57014" }, $"B2 held cancel gap ({mode}): the statement ends as cancelled: {Show(e)}");
            T.Check(Usable(c), $"B2 held cancel gap ({mode}): the connection stays usable");
        }
    }

    static void RollbackAfterCancel(bool dispose)
    {
        string how = dispose ? "Dispose" : "Rollback()";
        using var f = new LoadNps { StallSql = Stall };
        using var c = f.Open();
        var tx = c.BeginTransaction();
        using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(200));
        using var cmd = c.CreateCommand();
        cmd.Transaction = (SmartWireTransaction)tx;
        cmd.CommandText = Stall;
        var e = Catch(() => cmd.ExecuteNonQueryAsync(cts.Token).GetAwaiter().GetResult());
        T.Check(e is OperationCanceledException && f.Cancels >= 1, $"B2 tx guard: the token cancels the statement in the transaction: {Show(e)}");
        int before = Count(f, "ROLLBACK");
        var r = Catch(() => { if (dispose) tx.Dispose(); else tx.Rollback(); });
        T.Check(r is null, $"B2 tx guard: {how} after a cancel is not refused: {Show(r)}");
        T.Check(Count(f, "ROLLBACK") == before + 1, $"B2 tx guard: {how} after a cancel sends ROLLBACK");
        T.Check(!c.InTransaction && Usable(c), $"B2 tx guard: after {how} the connection stays usable");
        tx.Dispose();
    }

    static void RollbackAfterTimeout()
    {
        using var f = new LoadNps { StallSql = Stall };
        using var c = f.Open();
        using var tx = c.BeginTransaction();
        using var cmd = c.CreateCommand();
        cmd.Transaction = (SmartWireTransaction)tx;
        cmd.CommandText = Stall;
        cmd.CommandTimeout = 1;
        var e = Catch(() => cmd.ExecuteNonQuery());
        T.Check(e is SmartWireException && f.Cancels >= 1, $"B2 tx guard: the command timeout cancels the statement in the transaction: {Show(e)}");
        int before = Count(f, "ROLLBACK");
        var r = Catch(() => tx.Rollback());
        T.Check(r is null && Count(f, "ROLLBACK") == before + 1, $"B2 tx guard: Rollback() after a timeout sends ROLLBACK: {Show(r)}");
        T.Check(!c.InTransaction && Usable(c), "B2 tx guard: after a timeout and Rollback() the connection stays usable");
    }

    // Commit() of a transaction that a cancel aborted cannot commit. The
    // driver says so, and its own ROLLBACK ends the transaction.
    static void CommitAfterCancel()
    {
        using var f = new LoadNps { StallSql = Stall };
        using var c = f.Open();
        using var tx = c.BeginTransaction();
        using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(200));
        using var cmd = c.CreateCommand();
        cmd.Transaction = (SmartWireTransaction)tx;
        cmd.CommandText = Stall;
        Catch(() => cmd.ExecuteNonQueryAsync(cts.Token).GetAwaiter().GetResult());
        int before = Count(f, "ROLLBACK");
        var r = Catch(() => tx.Commit());
        T.Check(r is SmartWireException { SqlState: "40000" }, $"B2 tx guard: Commit() after a cancel reports the rollback: {Show(r)}");
        T.Check(Count(f, "ROLLBACK") == before + 1 && f.Committed == 0, "B2 tx guard: Commit() after a cancel sends ROLLBACK, never COMMIT");
        T.Check(!c.InTransaction && Usable(c), "B2 tx guard: after Commit() of the aborted transaction the connection stays usable");
    }

    // The load's own transaction: a cancel of the INSERT rolls it back.
    static void OwnLoadTxCancel()
    {
        using var f = new LoadNps { WaitCancel = true };
        using var c = f.Open();
        using var cts = new CancellationTokenSource();
        f.BeforeLog = () => cts.CancelAfter(50);
        var e = Catch(() => c.LoadRowsAsync("icx_txguard", new List<object?[]> { new object?[] { 1 } },
            new SmartWireLoadColumn[] { ("a", "INTEGER") }, cancellationToken: cts.Token).GetAwaiter().GetResult());
        List<string> sql;
        lock (f.Sql) sql = f.Sql.ToList();
        int ins = sql.FindIndex(s => s.StartsWith("INSERT", StringComparison.Ordinal));
        T.Check(e is OperationCanceledException or SmartWireException, $"B2 tx guard: the cancelled load fails: {Show(e)}");
        T.Check(ins >= 0 && sql.Skip(ins + 1).Any(s => s == "ROLLBACK") && !sql.Skip(ins + 1).Any(s => s == "COMMIT"),
            $"B2 tx guard: the load sends its own ROLLBACK after the cancel: {string.Join(" | ", sql.Skip(Math.Max(ins, 0)).Select(s => s.Length > 30 ? s[..30] : s))}");
        T.Check(!c.InTransaction && Usable(c), "B2 tx guard: after the cancelled load the connection stays usable");
        T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_TXGUARD")), "B2 tx guard: the cancelled load leaves no table");
    }

    // A load in the caller's transaction never ends it; the caller's
    // Rollback() after the cancel is not refused.
    static void CallerLoadTxCancel()
    {
        using var f = new LoadNps { WaitCancel = true };
        using var c = f.Open();
        using var tx = c.BeginTransaction();
        using var cts = new CancellationTokenSource();
        f.BeforeLog = () => cts.CancelAfter(50);
        var e = Catch(() => c.LoadRowsAsync("icx_txguard2", new List<object?[]> { new object?[] { 1 } },
            new SmartWireLoadColumn[] { ("a", "INTEGER") }, cancellationToken: cts.Token).GetAwaiter().GetResult());
        T.Check(e is not null && c.InTransaction, $"B2 tx guard: the cancelled load leaves the caller's transaction open: {Show(e)}");
        int before = Count(f, "ROLLBACK");
        var r = Catch(() => tx.Rollback());
        T.Check(r is null && Count(f, "ROLLBACK") == before + 1, $"B2 tx guard: the caller's Rollback() after the cancelled load sends ROLLBACK: {Show(r)}");
        T.Check(!c.InTransaction && Usable(c) && !f.Tables.ContainsKey(("ADMIN", "ICX_TXGUARD2")),
            "B2 tx guard: after the caller's Rollback() no table is left and the connection stays usable");
    }
}
