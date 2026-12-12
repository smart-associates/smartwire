using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// Section 9.10.1 of docs/session-settings.md (no cancel after the complete
// answer) and the PR #1055 review findings. Each check names the guard that
// it proves; the guard-removal results are in the PR text.
internal static class Late1055
{
    public static void Run()
    {
        foreach (bool a in new[] { false, true })
        {
            BufferedAnswerSendsNoCancel(a);
            BigBufferedAnswerKeepsEveryByte(a);
            WaitingReaderSendsAtOnce(a);
            ProbeFindsNoByteAndSends(a);
            CrossedCancelInTransaction(a);
            LateErrorFoundByNextStatement(a);
            ByteBound(a);
            ReadTimeBound(a);
        }
        HeldSendFailureClearsTheMark();
        WallClockBound();
        HeldCancelGoesOutBeforeClose();
        OneSendForOneStatement();
        GateNotInheritedFromHandler();
        TokenCancelText();
        TokenCallbackDoesNotSend();
    }

    /// <summary>A fake NPS with the late-cancel behaviour of NPS 11.2
    /// (#1025): a cancel that reaches an idle session inside a transaction
    /// aborts the transaction, and the server sends an extra 'E' (Query was
    /// cancelled.) and 'Z'. Outside a transaction it sends nothing.</summary>
    internal sealed class LateFake : IDisposable
    {
        readonly TcpListener _l = new(IPAddress.Loopback, 0);
        readonly object _wlk = new();
        NetworkStream? _ns;
        bool _inTx, _failed, _busy;
        volatile bool _cancelHit;
        readonly ManualResetEventSlim _cancelEvt = new();
        public readonly List<string> Log = new();
        /// <summary>The delay of the late 'E' after the cancel arrives.</summary>
        public int LateDelayMs;
        /// <summary>FLOOD ends by itself with the cancel error after this time.</summary>
        public int FloodMs = 15000;
        /// <summary>The statements whose answer the fake has written.</summary>
        readonly List<string> _answered = new();
        /// <summary>Wait until the fake has written the answer of
        /// <paramref name="sql"/> and it has reached the socket buffer of
        /// the client. Each test sends that statement text once.</summary>
        public void AnswerReceived(string sql)
        {
            var sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < 20000)
            {
                lock (_answered) if (_answered.Contains(sql)) break;
                Thread.Sleep(5);
            }
            Thread.Sleep(100);
        }
        public int Port => ((IPEndPoint)_l.LocalEndpoint).Port;
        public LateFake() { _l.Start(); new Thread(Session) { IsBackground = true }.Start(); }
        public void Dispose() { try { _l.Stop(); } catch (Exception) { /* closing */ } }
        public List<string> Entries() { lock (Log) return new List<string>(Log); }
        public int Cancels => Entries().Count(e => e.StartsWith("cancel", StringComparison.Ordinal));

        static byte[] Rd(Stream s, int n)
        {
            var b = new byte[n];
            for (int o = 0; o < n;) { int r = s.Read(b, o, n - o); if (r <= 0) throw new EndOfStreamException(); o += r; }
            return b;
        }

        static readonly byte[] CancelErr = Frame('E', Encoding.UTF8.GetBytes("ERROR:  Query was cancelled.\n\0"));

        void Session()
        {
            try
            {
                var s = _l.AcceptSocket();
                s.NoDelay = true;
                var ns = new NetworkStream(s, true);
                while (true)
                {
                    var hdr = Rd(ns, 4);
                    int len = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
                    var body = Rd(ns, len - 4);
                    if (((body[0] << 8) | body[1]) == 1000) break;
                    ns.WriteByte((byte)'N');
                }
                ns.Write(Cat(new[] { (byte)'R' }, BE(0)));
                ns.Write(Cat(new[] { (byte)'K' }, new byte[8], BE(1), BE(2)));
                ns.Write(Cat(new[] { (byte)'Z' }, new byte[8]));
                ns.Flush();
                _ns = ns;
                new Thread(CancelLoop) { IsBackground = true }.Start();
                while (true)
                {
                    int t = ns.ReadByte();
                    if (t < 0) { lock (Log) Log.Add("eof"); return; }
                    Rd(ns, 4);
                    var q = new List<byte>(); int c;
                    while ((c = ns.ReadByte()) > 0) q.Add((byte)c);
                    string sql = Encoding.UTF8.GetString(q.ToArray()).Trim();
                    string u = sql.ToUpperInvariant();
                    lock (_wlk) { _busy = true; _cancelHit = false; _cancelEvt.Reset(); lock (Log) Log.Add("sql:" + sql); }
                    byte[] ans;
                    if (u == "SLOW")
                    {
                        // Sends nothing until the cancel arrives.
                        _cancelEvt.Wait(15000);
                        ans = CancelErr;
                    }
                    else if (u == "FLOOD")
                    {
                        // Sends rows until the cancel arrives, with pauses that
                        // are shorter than the probe time of the bound tests.
                        ns.Write(RowDesc("V", 23));
                        var rows = Cat(Enumerable.Repeat(Row("1234567890"), 200).ToArray());
                        var sw = Stopwatch.StartNew();
                        while (!_cancelHit && sw.ElapsedMilliseconds < FloodMs) { ns.Write(rows); Thread.Sleep(1); }
                        ans = CancelErr;
                    }
                    else if (u == "BAD") ans = Cat(new[] { (byte)'D', (byte)0xFF, (byte)0xFF, (byte)0xFF, (byte)0xFF }, BE(-5)); // a length that is out of range
                    else if (u.StartsWith("ROWS ", StringComparison.Ordinal))
                    {
                        int n = int.Parse(u[5..]);
                        var parts = new List<byte[]> { RowDesc("V", 23) };
                        for (int i = 0; i < n; i++) parts.Add(Row(i.ToString()));
                        parts.Add(Tag("SELECT"));
                        ans = Cat(parts.ToArray());
                    }
                    else ans = null!;
                    lock (_wlk)
                    {
                        if (ans is null)
                        {
                            if (u == "BEGIN") { _inTx = true; ans = Tag("BEGIN"); }
                            else if (u == "COMMIT") { _inTx = false; bool f = _failed; _failed = false; ans = f ? Cat(Notice("NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries"), Tag("COMMIT")) : Tag("COMMIT"); }
                            else if (u == "ROLLBACK") { _inTx = false; _failed = false; ans = Tag("ROLLBACK"); }
                            else if (_failed) ans = Cat(Notice("NOTICE:  current transaction is aborted, queries ignored until end of transaction block"), Tag("*ABORT STATE*"));
                            else if (u.StartsWith("INSERT", StringComparison.Ordinal)) ans = Tag("INSERT 0 1");
                            else if (u.StartsWith("SELECT ", StringComparison.Ordinal)) ans = Cat(RowDesc("V", 23), Row(sql[7..].Trim()), Tag("SELECT"));
                            else ans = Tag("SET VARIABLE");
                        }
                        else if (ReferenceEquals(ans, CancelErr) && _inTx) _failed = true;
                        if (u == "BAD") ns.Write(ans); else ns.Write(Cat(ans, Z));
                        ns.Flush();
                        _busy = false;
                    }
                    lock (_answered) _answered.Add(sql);
                }
            }
            catch (Exception) { lock (Log) Log.Add("eof"); }
        }

        void CancelLoop()
        {
            try
            {
                while (true)
                {
                    var cs = _l.AcceptSocket();
                    new Thread(() =>
                    {
                        try
                        {
                            bool late;
                            using (var cns = new NetworkStream(cs, true))
                            {
                                Rd(cns, 16);
                                lock (_wlk)
                                {
                                    lock (Log) Log.Add($"cancel(idle={!_busy},inTx={_inTx})");
                                    late = !_busy && _inTx;
                                    if (late) _failed = true;
                                    _cancelHit = true;
                                    _cancelEvt.Set();
                                }
                            }
                            if (late)
                            {
                                // #1025: the late 'E' and 'Z' after the answer's 'Z'.
                                if (LateDelayMs > 0) Thread.Sleep(LateDelayMs);
                                lock (_wlk) { _ns!.Write(Cat(CancelErr, Z)); _ns.Flush(); }
                            }
                        }
                        catch (Exception) { /* the client closed */ }
                    }) { IsBackground = true }.Start();
                }
            }
            catch (Exception) { /* listener stopped */ }
        }
    }

    static SmartWireConnection Open(LateFake f)
    {
        var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=D;Username=u;Password=p");
        c.Open();
        return c;
    }

    static string Run(SmartWireCommand cmd, bool async, bool scalar = false)
    {
        try
        {
            object? r = scalar
                ? (async ? Task.Run(async () => await cmd.ExecuteScalarAsync()).GetAwaiter().GetResult() : cmd.ExecuteScalar())
                : (async ? Task.Run(async () => (object)await cmd.ExecuteNonQueryAsync()).GetAwaiter().GetResult() : cmd.ExecuteNonQuery());
            return "OK:" + (r ?? "null");
        }
        catch (SmartWireException e) { return $"[{e.SqlState}] {e.Message}"; }
        catch (Exception e) { return $"BAD {e.GetType().Name}: {e.Message}"; }
    }

    static string Sql(SmartWireConnection c, string sql, bool async, bool scalar = true)
    {
        using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        return Run(cmd, async, scalar);
    }

    static string M(bool async) => async ? "async" : "sync";

    /// <summary>Wait until the fake has seen <paramref name="n"/> cancels.</summary>
    static bool WaitCancels(LateFake f, int n, int ms)
    {
        var sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < ms) { if (f.Cancels >= n) return true; Thread.Sleep(5); }
        return f.Cancels >= n;
    }

    /// <summary>The review finding: the complete answer (with its 'Z') is
    /// in the socket buffer, and the driver has not read it yet. Cancel()
    /// then sends nothing, and the transaction commits.</summary>
    static void BufferedAnswerSendsNoCancel(bool async)
    {
        using var f = new LateFake();
        using var c = Open(f);
        var tx = c.BeginTransaction();
        using var cmd = c.CreateCommand();
        cmd.CommandText = "INSERT INTO T VALUES (1)";
        int fills = 0;
        c.Wire.BeforeFillHook = () =>
        {
            if (Interlocked.Increment(ref fills) != 1) return;
            f.AnswerReceived(cmd.CommandText);  // the answer is in the socket buffer
            cmd.Cancel();        // the reader has parsed no byte of it
        };
        string ins = Run(cmd, async);
        c.Wire.BeforeFillHook = null;
        Thread.Sleep(100);
        T.Check(ins == "OK:1", $"9.10.1 {M(async)}: the statement with a buffered answer ends normally: {ins}");
        T.Check(f.Cancels == 0, $"9.10.1 {M(async)}: no cancel goes out for an answer that is complete in the socket buffer: {string.Join(", ", f.Entries())}");
        T.Check(Sql(c, "SELECT 2", async) == "OK:2", $"9.10.1 {M(async)}: the next statement reads its own answer");
        string commit = Err(() => tx.Commit());
        T.Check(commit == "OK", $"9.10.1 {M(async)}: the transaction commits: {commit}");
    }

    /// <summary>Rule 4: a probe never loses or reorders a byte. The answer
    /// is larger than the read buffer, so several fills probe.</summary>
    static void BigBufferedAnswerKeepsEveryByte(bool async)
    {
        using var f = new LateFake();
        // A small read buffer: the whole answer fits in the socket buffer of
        // the client, and the reader still needs many reads for it.
        int oldSize = WireProtocol.ReadBufferSize;
        WireProtocol.ReadBufferSize = 1024;
        SmartWireConnection c;
        try { c = Open(f); } finally { WireProtocol.ReadBufferSize = oldSize; }
        using var _ = c;
        using var cmd = c.CreateCommand();
        cmd.CommandText = "ROWS 2000";
        int fills = 0;
        c.Wire.BeforeFillHook = () =>
        {
            if (Interlocked.Increment(ref fills) != 1) return;
            f.AnswerReceived(cmd.CommandText);
            cmd.Cancel();
        };
        var got = new List<string>();
        string err = Err(() =>
        {
            using var r = async ? Task.Run(async () => await cmd.ExecuteReaderAsync()).GetAwaiter().GetResult() : cmd.ExecuteReader();
            while (r.Read()) got.Add(r.GetString(0));
        });
        c.Wire.BeforeFillHook = null;
        bool inOrder = got.Count == 2000;
        for (int i = 0; inOrder && i < got.Count; i++) inOrder = got[i] == i.ToString();
        T.Check(err == "OK" && inOrder, $"9.10.1 rule 4 {M(async)}: every row arrives in order under a held cancel ({got.Count} rows, {err})");
        T.Check(fills >= 20, $"9.10.1 rule 4 {M(async)}: the answer needed several reads ({fills})");
        T.Check(f.Cancels == 0, $"9.10.1 rule 3 {M(async)}: the 'Z' voids the held cancel");
    }

    /// <summary>Rule 1: the reader waits on the server, so the cancel goes
    /// out (after the 5 ms probe of the read that waits).</summary>
    static void WaitingReaderSendsAtOnce(bool async)
    {
        using var f = new LateFake();
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandText = "SLOW";
        var sw = new Stopwatch();
        var t = new Thread(() => { Thread.Sleep(200); sw.Start(); cmd.Cancel(); }) { IsBackground = true };
        t.Start();
        string r = Run(cmd, async);
        sw.Stop();
        T.Check(r.StartsWith("[57014] statement cancelled", StringComparison.Ordinal), $"9.10.1 rule 1 {M(async)}: a waiting statement is cancelled: {r}");
        T.Check(f.Entries().Contains("cancel(idle=False,inTx=False)"), $"9.10.1 rule 1 {M(async)}: the cancel reached the running statement");
        T.Check(sw.ElapsedMilliseconds < 3000, $"9.10.1 rule 1 {M(async)}: the cancel went out at once ({sw.ElapsedMilliseconds} ms)");
        T.Check(Sql(c, "SELECT 5", async) == "OK:5", $"9.10.1 {M(async)}: the connection stays usable after the cancel");
    }

    /// <summary>Rule 2, first event: the hold starts while the reader is
    /// not in a read; its next read probes, finds no byte and sends.</summary>
    static void ProbeFindsNoByteAndSends(bool async)
    {
        using var f = new LateFake();
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandText = "SLOW";
        int fills = 0;
        c.Wire.BeforeFillHook = () => { if (Interlocked.Increment(ref fills) == 1) cmd.Cancel(); };
        string r = Run(cmd, async);
        c.Wire.BeforeFillHook = null;
        T.Check(r.StartsWith("[57014] statement cancelled", StringComparison.Ordinal), $"9.10.1 rule 2 {M(async)}: a probe with no byte sends the held cancel: {r}");
        T.Check(f.Cancels == 1, $"9.10.1 rule 2 {M(async)}: one cancel went out ({f.Cancels})");
    }

    /// <summary>A cancel that crosses the complete answer in a transaction
    /// (forced with the old send-at-once rule): the driver reads the late
    /// 'E' and 'Z', fails the statement with 57014, keeps the connection,
    /// reports COMMIT as rolled back (40000) and stays in step.</summary>
    static void CrossedCancelInTransaction(bool async)
    {
        using var f = new LateFake();
        using var c = Open(f);
        var tx = c.BeginTransaction();
        using var cmd = c.CreateCommand();
        cmd.CommandText = "INSERT INTO T VALUES (1)";
        c.Wire.HoldCancels = false;
        c.Wire.AfterZHook = () => { c.Wire.AfterZHook = null; cmd.Cancel(); };
        string ins = Run(cmd, async);
        c.Wire.HoldCancels = true;
        T.Check(f.Entries().Contains("cancel(idle=True,inTx=True)"), $"late 'E' {M(async)}: the test cancel crossed the answer");
        T.Check(ins.StartsWith("[57014] statement cancelled", StringComparison.Ordinal) && ins.Contains("Query was cancelled"),
            $"late 'E' {M(async)}: the statement fails with 57014 and the server text: {ins}");
        T.Check(c.State == System.Data.ConnectionState.Open, $"late 'E' {M(async)}: the connection stays open");
        string sel = Sql(c, "SELECT 2", async);
        T.Check(sel.StartsWith("[25P02]", StringComparison.Ordinal), $"late 'E' {M(async)}: the transaction is marked failed: {sel}");
        string commit = Err(() => tx.Commit());
        T.Check(commit.StartsWith("[40000]", StringComparison.Ordinal) && commit.Contains("cancel request"),
            $"late 'E' {M(async)}: COMMIT reports the rollback and its cause: {commit}");
        T.Check(Sql(c, "SELECT 6", async) == "OK:6" && Sql(c, "SELECT 7", async) == "OK:7",
            $"late 'E' {M(async)}: later statements read their own answers");
    }

    /// <summary>The late 'E' comes after the wait of the cancelled call
    /// (0.5 s in the driver, 0 here). The next statement reads it first,
    /// and never as its own answer.</summary>
    static void LateErrorFoundByNextStatement(bool async)
    {
        var oldWait = WireProtocol.LateWait;
        WireProtocol.LateWait = TimeSpan.Zero;
        try
        {
            using var f = new LateFake { LateDelayMs = 100 };
            using var c = Open(f);
            T.Check(Sql(c, "BEGIN", async, scalar: false) == "OK:-1", $"late 'E' rule 2 {M(async)}: BEGIN");
            using var cmd = c.CreateCommand();
            cmd.CommandText = "INSERT INTO T VALUES (1)";
            c.Wire.HoldCancels = false;
            c.Wire.AfterZHook = () => { c.Wire.AfterZHook = null; cmd.Cancel(); };
            string ins = Run(cmd, async);
            c.Wire.HoldCancels = true;
            T.Check(ins == "OK:1", $"late 'E' rule 2 {M(async)}: the answer came before the late 'E': {ins}");
            Thread.Sleep(300);
            string sel = Sql(c, "SELECT 2", async);
            T.Check(sel.StartsWith("[25P02]", StringComparison.Ordinal) && sel.Contains("cancel request"),
                $"late 'E' rule 2 {M(async)}: the next statement reads the late 'E' first and reports the failed transaction: {sel}");
            T.Check(!f.Entries().Contains("sql:SELECT 2"), $"late 'E' rule 2 {M(async)}: the refused statement was not sent");
            string commit = Sql(c, "COMMIT", async, scalar: false);
            T.Check(commit.StartsWith("[40000]", StringComparison.Ordinal), $"late 'E' rule 3 {M(async)}: COMMIT is reported as rolled back: {commit}");
            T.Check(Sql(c, "SELECT 8", async) == "OK:8" && Sql(c, "SELECT 9", async) == "OK:9",
                $"late 'E' rule 2 {M(async)}: later statements read their own answers");
            T.Check(c.State == System.Data.ConnectionState.Open, $"late 'E' rule 2 {M(async)}: the connection stays open");
        }
        finally { WireProtocol.LateWait = oldWait; }
    }

    /// <summary>Rule 2, second event: the server sends with no pause, so no
    /// probe fails. The byte bound sends the held cancel.</summary>
    static void ByteBound(bool async)
    {
        var (b, r, p) = (WireProtocol.HeldMaxBytes, WireProtocol.HeldMaxReading, WireProtocol.HeldProbe);
        WireProtocol.HeldMaxBytes = 256 * 1024;
        WireProtocol.HeldMaxReading = TimeSpan.FromSeconds(60);
        WireProtocol.HeldProbe = TimeSpan.FromSeconds(2); // a probe never fails here
        try { Bound(async, "byte bound (8 MiB)"); }
        finally { (WireProtocol.HeldMaxBytes, WireProtocol.HeldMaxReading, WireProtocol.HeldProbe) = (b, r, p); }
    }

    /// <summary>Rule 2, third event: the read-time bound.</summary>
    static void ReadTimeBound(bool async)
    {
        var (b, r, p) = (WireProtocol.HeldMaxBytes, WireProtocol.HeldMaxReading, WireProtocol.HeldProbe);
        WireProtocol.HeldMaxBytes = long.MaxValue;
        WireProtocol.HeldMaxReading = TimeSpan.FromMilliseconds(200);
        WireProtocol.HeldProbe = TimeSpan.FromSeconds(2);
        try { Bound(async, "read-time bound (1 s)"); }
        finally { (WireProtocol.HeldMaxBytes, WireProtocol.HeldMaxReading, WireProtocol.HeldProbe) = (b, r, p); }
    }

    static void Bound(bool async, string what)
    {
        using var f = new LateFake();
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandText = "FLOOD";
        // Cancel() comes from the reader between two reads: the reader does
        // not wait on the server then, so the driver must hold the cancel.
        int fills = 0;
        c.Wire.BeforeFillHook = () => { if (Interlocked.Increment(ref fills) == 20) cmd.Cancel(); };
        var sw = Stopwatch.StartNew();
        string r = Run(cmd, async);
        c.Wire.BeforeFillHook = null;
        T.Check(r.StartsWith("[57014] statement cancelled", StringComparison.Ordinal), $"9.10.1 rule 2 {M(async)}: the {what} sends the held cancel: {r.Split('\n')[0]}");
        T.Check(sw.ElapsedMilliseconds < 8000, $"9.10.1 rule 2 {M(async)}: the {what} ended the statement in time ({sw.ElapsedMilliseconds} ms)");
        T.Check(f.Cancels == 1, $"9.10.1 rule 5 {M(async)}: one cancel went out ({f.Cancels})");
    }

    /// <summary>9.9.3 with 9.10.1: the driver holds the cancel, and the
    /// later send fails. The driver logs a WARNING and forgets the cancel or
    /// timeout mark, so the later error of the statement stays itself.</summary>
    static void HeldSendFailureClearsTheMark()
    {
        var (b, r0, p) = (WireProtocol.HeldMaxBytes, WireProtocol.HeldMaxReading, WireProtocol.HeldProbe);
        WireProtocol.HeldMaxBytes = 64 * 1024;
        WireProtocol.HeldMaxReading = TimeSpan.FromSeconds(60);
        WireProtocol.HeldProbe = TimeSpan.FromSeconds(2);
        var oldErr = Console.Error; var err = new StringWriter(); Console.SetError(err);
        try
        {
            foreach (bool byTimeout in new[] { false, true })
            {
                using var f = new LateFake { FloodMs = 1800 };
                using var c = Open(f);
                int tries = 0;
                c.Wire.CancelSender = (_, _, _) => { Interlocked.Increment(ref tries); throw new SocketException(111); };
                using var cmd = c.CreateCommand();
                cmd.CommandText = "FLOOD";
                // The cancel must come while the reader is between two reads
                // (a reader that waits on the server gets the cancel at once,
                // and that failure is the error of Cancel()). Cancel() comes
                // from the reader. For the timeout, the reader stays outside
                // a read while the 1 s timer fires.
                int fills = 0;
                var sw = Stopwatch.StartNew();
                if (byTimeout)
                {
                    cmd.CommandTimeout = 1;
                    c.Wire.BeforeFillHook = () => { long ms = sw.ElapsedMilliseconds; if (ms is >= 800 and < 1300) Thread.Sleep((int)(1300 - ms)); };
                }
                else c.Wire.BeforeFillHook = () => { if (Interlocked.Increment(ref fills) == 20) cmd.Cancel(); };
                string r = Run(cmd, false);
                c.Wire.BeforeFillHook = null;
                string how = byTimeout ? "timeout" : "Cancel()";
                T.Check(Volatile.Read(ref tries) == 1, $"9.9.3 {how}: the held cancel was tried once ({tries})");
                T.Check(r.Contains("Query was cancelled", StringComparison.Ordinal)
                    && !r.Contains("statement cancelled", StringComparison.Ordinal)
                    && !r.Contains("timeout", StringComparison.Ordinal),
                    $"9.9.3 {how}: the later error of the statement is not a cancel or a timeout of the driver: {r.Split('\n')[0]}");
            }
        }
        finally
        {
            Console.SetError(oldErr);
            (WireProtocol.HeldMaxBytes, WireProtocol.HeldMaxReading, WireProtocol.HeldProbe) = (b, r0, p);
        }
        T.Check(err.ToString().Contains("WARNING - the held cancel request could not be sent", StringComparison.Ordinal),
            "9.9.3: the failed send of a held cancel logs a WARNING: " + err.ToString().Split('\n')[0]);
    }

    /// <summary>Rule 2, fourth event: the reader has stopped (a paused or
    /// slow consumer). A timer sends the held cancel at the wall-clock bound
    /// (30 s in the driver, 0.3 s here).</summary>
    static void WallClockBound()
    {
        var old = WireProtocol.HeldCap;
        WireProtocol.HeldCap = TimeSpan.FromMilliseconds(300);
        try
        {
            using var f = new LateFake();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SLOW";
            int fills = 0;
            bool sentWhileStopped = false;
            c.Wire.BeforeFillHook = () =>
            {
                if (Interlocked.Increment(ref fills) != 1) return;
                cmd.Cancel();
                // The reader stays here: no read, so no probe.
                sentWhileStopped = WaitCancels(f, 1, 3000);
            };
            string r = Run(cmd, false);
            c.Wire.BeforeFillHook = null;
            T.Check(sentWhileStopped, "9.10.1 rule 2: the wall-clock timer sends the held cancel while the reader has stopped");
            T.Check(r.StartsWith("[57014] statement cancelled", StringComparison.Ordinal), $"9.10.1 rule 2: the statement ends as cancelled: {r}");
        }
        finally { WireProtocol.HeldCap = old; }
    }

    /// <summary>A read that must end before its 'Z' (here: a protocol
    /// error closes the session) sends a held cancel before the close, so
    /// the server ends the statement first (#188).</summary>
    static void HeldCancelGoesOutBeforeClose()
    {
        using var f = new LateFake();
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandText = "BAD";
        int fills = 0;
        c.Wire.BeforeFillHook = () =>
        {
            if (Interlocked.Increment(ref fills) != 1) return;
            f.AnswerReceived(cmd.CommandText); // the bad bytes arrive, so the probe finds them
            cmd.Cancel();
        };
        string r = Run(cmd, false);
        c.Wire.BeforeFillHook = null;
        var sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < 3000 && !f.Entries().Contains("eof")) Thread.Sleep(10);
        var log = f.Entries();
        int ci = log.FindIndex(e => e.StartsWith("cancel", StringComparison.Ordinal)), ei = log.IndexOf("eof");
        T.Check(r.Contains("the connection is closed", StringComparison.Ordinal), $"held cancel before close: the protocol error closes the session: {r}");
        T.Check(ci >= 0 && ei > ci, $"held cancel before close: the cancel goes out before the socket closes: {string.Join(", ", log)}");
    }

    /// <summary>Rule 5: only one cancel send runs for one statement.</summary>
    static void OneSendForOneStatement()
    {
        using var f = new LateFake();
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandText = "SLOW";
        int sends = 0, most = 0, now = 0;
        var real = c.Wire.CancelSender;
        c.Wire.CancelSender = (h, p, b) =>
        {
            int n = Interlocked.Increment(ref now);
            lock (f) { sends++; most = Math.Max(most, n); }
            Thread.Sleep(300);
            try { real(h, p, b); } finally { Interlocked.Decrement(ref now); }
        };
        var t = new Thread(() =>
        {
            Thread.Sleep(150);
            var ts = Enumerable.Range(0, 4).Select(_ => new Thread(() => { try { cmd.Cancel(); } catch (Exception) { /* counted below */ } })).ToList();
            ts.ForEach(x => x.Start());
            ts.ForEach(x => x.Join());
        }) { IsBackground = true };
        t.Start();
        string r = Run(cmd, false);
        t.Join();
        T.Check(r.StartsWith("[57014]", StringComparison.Ordinal), $"9.10.1 rule 5: the statement is cancelled: {r}");
        T.Check(most == 1, $"9.10.1 rule 5: only one cancel send ran at one time ({most}, {sends} in all)");
    }

    /// <summary>PR #1055 review: an InfoMessage handler runs inside the
    /// session lock. A task that it starts must not own the lock of an
    /// async caller.</summary>
    static void GateNotInheritedFromHandler()
    {
        foreach (bool useAsync in new[] { false, true })
        {
            using var f = new Nps();
            f.Extra = st => st == "NOTE" ? Cat(Notice("NOTICE:  hello"), RowDesc("V", 23), Row("1"), Tag("SELECT")) : null;
            var c = Wire155.Open(f);
            string inner = "not run";
            c.InfoMessage += (_, _) =>
            {
                var t = Task.Run(() =>
                {
                    try { using var c2 = c.CreateCommand(); c2.CommandText = "SELECT 1"; return "ran:" + c2.ExecuteScalar(); }
                    catch (Exception e) { return "refused:" + e.Message; }
                });
                t.Wait(3000); // the owner still holds the lock here
                inner = t.IsCompleted ? t.Result : "hung";
            };
            using var cmd = c.CreateCommand();
            cmd.CommandText = "NOTE";
            string outer = useAsync
                ? Task.Run(async () => Convert.ToString(await cmd.ExecuteScalarAsync())).Result!
                : Convert.ToString(cmd.ExecuteScalar())!;
            T.Check(outer == "1", $"session lock: the statement with the notice ends ({M(useAsync)}): {outer}");
            T.Check(inner.StartsWith("refused:connection busy", StringComparison.Ordinal),
                $"session lock: a task from the InfoMessage handler of a {M(useAsync)} owner is refused: {inner}");
            c.Dispose();
        }

        // Each entry has its own owner mark: a flow that kept the mark of an
        // earlier entry does not own a later entry.
        var g = new IoGate();
        Task<bool>? child = null;
        var go = new ManualResetEventSlim();
        Task.Run(() =>
        {
            g.TryEnter(async: true);
            child = Task.Run(() => { go.Wait(); return g.HeldHere; }); // inherits the mark of entry 1
            g.Exit();
        }).Wait();
        Task.Run(() =>
        {
            g.TryEnter(async: true);   // entry 2, another owner
            go.Set();
            bool stale = child!.Result;
            g.Exit();
            T.Check(!stale, "session lock: a mark from an earlier entry does not own a later entry");
        }).Wait();
    }

    /// <summary>PR #1055 review: a token cancel must not say that Cancel()
    /// was called.</summary>
    static void TokenCancelText()
    {
        using var f = new LateFake();
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandText = "SLOW";
        using var cts = new CancellationTokenSource(200);
        string r;
        try { Task.Run(async () => await cmd.ExecuteNonQueryAsync(cts.Token)).GetAwaiter().GetResult(); r = "OK"; }
        catch (OperationCanceledException e) { r = "OCE " + e.Message; }
        catch (Exception e) { r = "BAD " + e.GetType().Name + ": " + e.Message; }
        T.Check(r.StartsWith("OCE ", StringComparison.Ordinal) && r.Contains("the cancellation token fired", StringComparison.Ordinal)
            && !r.Contains("Cancel() was called", StringComparison.Ordinal), $"token cancel: the text names the token: {r}");
        cmd.CommandText = "SLOW";
        var t = new Thread(() => { Thread.Sleep(200); cmd.Cancel(); }) { IsBackground = true };
        t.Start();
        string r2 = Run(cmd, true);
        T.Check(r2.Contains("Cancel() was called", StringComparison.Ordinal), $"token cancel: Cancel() still names Cancel(): {r2}");
    }

    /// <summary>PR #1055 review: the token callback runs on the thread that
    /// cancels the token. It must not send the cancel request there (a dial
    /// and an EOF read, up to 5 s).</summary>
    static void TokenCallbackDoesNotSend()
    {
        using var f = new LateFake();
        using var c = Open(f);
        using var cmd = c.CreateCommand();
        cmd.CommandText = "SLOW";
        var real = c.Wire.CancelSender;
        int sendThread = 0;
        c.Wire.CancelSender = (h, p, b) => { sendThread = Environment.CurrentManagedThreadId; Thread.Sleep(600); real(h, p, b); };
        using var cts = new CancellationTokenSource();
        var call = Task.Run(async () => await cmd.ExecuteNonQueryAsync(cts.Token));
        Thread.Sleep(200);
        // The hook runs where the old code sent: on the cancelling thread.
        int hookThread = 0;
        SmartWireCommand.AsyncCancelHook = _ => hookThread = Environment.CurrentManagedThreadId;
        var sw = Stopwatch.StartNew();
        int me = Environment.CurrentManagedThreadId;
        cts.Cancel();
        long ms = sw.ElapsedMilliseconds;
        try { call.GetAwaiter().GetResult(); } catch (Exception) { /* cancelled */ }
        SmartWireCommand.AsyncCancelHook = null;
        T.Check(ms < 400, $"token cancel: CancellationTokenSource.Cancel returns without the send ({ms} ms)");
        T.Check(hookThread != 0 && hookThread != me, "token cancel: the cancel work runs off the cancelling thread");
        T.Check(sendThread != 0 && sendThread != me, "token cancel: the cancel request is sent off the cancelling thread");
    }
}
