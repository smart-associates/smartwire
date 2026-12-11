using System.Data;
using System.Diagnostics;
using System.Data.Common;
using System.Net;
using System.Net.Sockets;
using System.Text;
using SmartAssociates.SmartWire;

// (#155) The query channel through the public ADO.NET API, against a
// loopback fake appliance that answers as NPS 7.2 and 11.2 do (measured
// live 2026-12-07):
//   A. Empty or blank SQL: NPS answers 'I' + marker + int32 length 1 + NUL,
//      then 'Z'. Comment-only SQL gets only 'Z'.
//   B. After an error inside a transaction NPS answers every statement with
//      a NOTICE and the tag "*ABORT STATE*", and COMMIT with the tag
//      "COMMIT" (but it rolls back). 'Z' carries no transaction status.
//   C. EXPLAIN and SHOW answer with NOTICE messages only.
//   D. "SELECT 1; SELECT 2" gives T D C T D C Z.
internal static class Wire155
{
    // #889: a path inside a fresh temporary directory that is never created, so
    // no other process on a shared host can have a file there.
    internal static readonly string MissingLoadPath =
        Path.Combine(Path.GetTempPath(), "sw355-" + Guid.NewGuid().ToString("N"), "missing.dat");

    /// <summary>A small NPS emulator: handshake, then one reply per simple
    /// query, with transaction state like the appliance.</summary>
    internal sealed class Nps : IDisposable
    {
        private readonly TcpListener _l;
        public readonly List<string> Sql = new();
        public readonly List<int> Table = new();      // committed rows
        private readonly List<int> _pending = new();  // rows of the open transaction
        private bool _inTx, _failed;
        public int Port => ((IPEndPoint)_l.LocalEndpoint).Port;
        public bool VersionError, UnloadThenError;
        /// <summary>#949: a test answer for one statement (the frames before
        /// 'Z'), or null for the default answer.</summary>
        public Func<string, byte[]?>? Extra;
        /// <summary>#134: the handshake opcodes the fake received, in order
        /// (1 begin, 2 database, 11 TLS negotiation, 3 USER, ...).</summary>
        public readonly List<int> HsOps = new();
        public bool Accepted;
        /// <summary>The client closed the socket during the handshake.</summary>
        public volatile bool SawEof;
        /// <summary>F2 addendum 2: when 0 or more, the fake accepts cancel
        /// sockets and applies each cancel this many ms after it arrives, to
        /// the statement that runs THEN (none: the cancel is dropped), and
        /// closes the cancel socket only after that.</summary>
        public int LateCancelMs = -1;
        /// <summary>#440: the error text of a cancelled statement. NPS 7.2
        /// says "Query was cancelled."; NPS 11.2 says "Transaction rolled
        /// back by client" (measured live).</summary>
        public string CancelText = "ERROR:  Query was cancelled.";
        /// <summary>F2 addendum 2: SLOWISH holds its answer until a cancel
        /// arrives (at most 10 s; an ignored cancel counts too), then ends on
        /// its own. A cancel that is not ignored is then
        /// applied LateCancelMs after the statement ended. So the cancel is
        /// always sent while the statement runs and always lands late,
        /// whatever the timer delay on a loaded host.</summary>
        public bool EndOnCancel;
        private readonly ManualResetEventSlim _cancelArrived = new(), _slowishEnded = new();
        public int BeginDelayMs, CommitDelayMs;
        /// <summary>#248: "rollback-tag" answers COMMIT (COMMIT WORK, END)
        /// with the tag ROLLBACK and discards the rows (a server-side
        /// abort); "drop" reads COMMIT and closes the socket with no answer;
        /// "commit-then-drop" commits the rows first, then closes;
        /// "ignored-notice" (#282) answers COMMIT with the NOTICE "COMMIT
        /// ignored" and the tag COMMIT, and discards the rows.</summary>
        public string? CommitMode;
        internal static bool IsCommitText(string sql) =>
            sql.Trim().ToUpperInvariant() is "COMMIT" or "COMMIT WORK" or "END";
        private readonly object _lk = new();
        private bool _busy, _cancelHit;
        public int CancelsApplied, CancelsDropped, CancelsIgnored;
        /// <summary>F2 addendum 4: ignore this many cancels (a lost cancel).</summary>
        public int IgnoreCancels;
        /// <summary>"cancel" when a cancel arrives, "eof" when the client
        /// closes the session socket, in order.</summary>
        public readonly List<string> Events = new();
        public List<string> EventList() { lock (Events) return new List<string>(Events); }
        public bool ServerInTx { get { lock (_lk) return _inTx; } }

        private void CancelLoop()
        {
            try
            {
                while (true)
                {
                    var cs = _l.AcceptSocket();
                    Spawn(() =>
                    {
                        using var cns = new NetworkStream(cs, true);
                        var p = Read(cns, 16);
                        if (((p[4] << 24) | (p[5] << 16) | (p[6] << 8) | p[7]) != 80877102) return;
                        lock (Events) Events.Add("cancel");
                        _cancelArrived.Set();
                        lock (_lk) if (CancelsIgnored < IgnoreCancels) { CancelsIgnored++; return; }
                        if (EndOnCancel) _slowishEnded.Wait(10000);
                        Thread.Sleep(LateCancelMs);
                        lock (_lk) { if (_busy) { _cancelHit = true; CancelsApplied++; } else CancelsDropped++; }
                    });
                }
            }
            catch (Exception) { /* listener stopped */ }
        }

        public Nps()
        {
            _l = new TcpListener(IPAddress.Loopback, 0);
            _l.Start();
            Spawn(Session);
        }

        /// <summary>CI run 47915128789: the fake ran on thread-pool tasks
        /// that block (accept, read, sleep). On a small runner they used up
        /// the pool, and the driver's timer callback ran late. Each fake
        /// task gets its own thread, so the fake never waits for the pool
        /// and never delays the driver's pool work.</summary>
        private static void Spawn(Action a) => new Thread(() => a()) { IsBackground = true }.Start();

        public List<string> Seen() { lock (Sql) return new List<string>(Sql); }
        public List<string> SeenAfter(int n) { lock (Sql) return Sql.Skip(n).ToList(); }
        public int Count { get { lock (Sql) return Sql.Count; } }

        private void Session()
        {
            try
            {
                using var s = _l.AcceptSocket();
                lock (HsOps) Accepted = true;
                using var ns = new NetworkStream(s, true);
                while (true)
                {
                    var hdr = Read(ns, 4);
                    int len = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
                    var body = Read(ns, len - 4);
                    lock (HsOps) HsOps.Add((body[0] << 8) | body[1]);
                    if (((body[0] << 8) | body[1]) == 1000) break;
                    ns.WriteByte((byte)'N');
                }
                ns.Write(Cat(new[] { (byte)'R' }, BE(0)));
                ns.Write(Cat(new[] { (byte)'K' }, new byte[8], BE(1), BE(2)));
                ns.Write(Cat(new[] { (byte)'Z' }, new byte[8]));
                ns.Flush();
                if (LateCancelMs >= 0) Spawn(CancelLoop);
                while (true)
                {
                    int t = ns.ReadByte();
                    if (t < 0) { lock (Events) Events.Add("eof"); return; }
                    Read(ns, 4);
                    var q = new List<byte>();
                    int c;
                    while ((c = ns.ReadByte()) > 0) q.Add((byte)c);
                    if (c < 0) return;
                    string sql = Encoding.UTF8.GetString(q.ToArray());
                    lock (Sql) Sql.Add(sql);
                    if (sql == "DROPCONN")
                    {
                        // a reply cut off in the middle, then the socket closes
                        ns.Write(new byte[] { (byte)'T', 0xFF, 0xFF });
                        ns.Flush();
                        return;
                    }
                    if (CommitMode is "drop" or "commit-then-drop" && sql.Split(';').Any(IsCommitText))
                    {
                        lock (_lk)
                        {
                            if (CommitMode == "commit-then-drop") Table.AddRange(_pending);
                            _pending.Clear(); _inTx = false; _failed = false;
                        }
                        return; // the socket closes, the COMMIT gets no answer
                    }
                    // #816: answers that the fake writes row by row, so a
                    // test can see when the client reads them.
                    if (Stream816.Answer(this, ns, sql)) continue;
                    lock (_lk) _busy = true;
                    if (sql == "SLOW") Thread.Sleep(1500);
                    if (sql == "SLOWISH" && EndOnCancel) _cancelArrived.Wait(10000);
                    else if (sql == "SLOWISH") Thread.Sleep(1200);
                    if (sql == "LONG")
                        for (int k = 0; k < 400; k++) { lock (_lk) if (_cancelHit) break; Thread.Sleep(50); }
                    if (sql == "BEGIN") Thread.Sleep(BeginDelayMs);
                    if (sql == "COMMIT") Thread.Sleep(CommitDelayMs);
                    if (sql == "NEVERZ") { Thread.Sleep(20000); return; } // no answer, even after a cancel
                    bool hit;
                    lock (_lk) { _busy = false; hit = _cancelHit; _cancelHit = false; }
                    if (sql == "SLOWISH") _slowishEnded.Set();
                    if (hit)
                    {
                        // The worst case: a cancelled BEGIN is applied, and a
                        // cancelled COMMIT leaves the transaction open.
                        lock (_lk)
                        {
                            if (sql == "BEGIN") _inTx = true;
                            if (sql == "COMMIT") _failed = true;
                        }
                        ns.Write(Cat(Frame('E', Encoding.UTF8.GetBytes(CancelText + "\n\0")), Z));
                        ns.Flush();
                        continue;
                    }
                    // #355: "LOADFAIL" asks the client to load a file that does
                    // not exist. The client answers EXTAB_SOCK_ERROR (12 bytes).
                    if (sql == "LOADFAIL")
                    {
                        ns.Write(LoadRequest(MissingLoadPath));
                        ns.Flush();
                        // #292: the client answers with the 4-byte version and the
                        // 12-byte EXTAB_ERROR frame. NPS then rolls the transaction
                        // back, answers 'x', 'E' and 'Z', and keeps the session.
                        Read(ns, 4 + 12);
                        lock (_lk) { _pending.Clear(); _inTx = false; _failed = false; }
                        ns.Write(new byte[] { (byte)'x', 0, 0, 0, 0, 0, 0, 0, 0 });
                        ns.Write(Frame('E', Encoding.UTF8.GetBytes("ERROR:  Transaction rolled back by client\n\0")));
                        ns.Write(Z);
                        ns.Flush();
                        continue;
                    }
                    ns.Write(Answer(sql));
                    ns.Flush();
                    // The client acks an unload ('u') with 4 bytes.
                    if (sql.StartsWith("UNLOAD ")) Read(ns, 4);
                }
            }
            catch (EndOfStreamException) { SawEof = true; }
            catch (Exception) { /* client closed */ }
        }

        private byte[] Answer(string sql)
        {
            var o = new List<byte[]>();
            if (sql.Trim().Length == 0)
            {
                o.Add(EmptyQuery);
                o.Add(Z);
                return Cat(o.ToArray());
            }
            foreach (var raw in sql.Split(';'))
            {
                string st = raw.Trim();
                if (st.Length == 0 || st.StartsWith("--")) continue;
                string u = st.ToUpperInvariant();
                if (Extra?.Invoke(st) is { } extra) { o.Add(extra); continue; }
                if (u == "EMPTYQ") { o.Add(EmptyQuery); continue; }
                if (u == "SELECT VERSION()" && VersionError) { o.Add(Frame('E', Encoding.UTF8.GetBytes("ERROR:  version refused\n\0"))); break; }
                if (u.StartsWith("UNLOAD ")) { o.Add(UnloadFrames(st[7..], "x")); if (UnloadThenError) { o.Add(Frame('E', Encoding.UTF8.GetBytes("ERROR:  unload failed on the server\n\0"))); break; } o.Add(Tag("UNLOAD")); continue; }
                if (u == "SLOWISH") { o.Add(RowDesc("S", 23)); o.Add(Row("7")); o.Add(Tag("SELECT")); continue; }
                // #438: a SQL NULL row and a result set with no row.
                if (u == "NULLROW") { o.Add(RowDesc("N", 23)); o.Add(Frame('D', new byte[] { 0x00 })); o.Add(Tag("SELECT")); continue; }
                if (u == "NOROW") { o.Add(RowDesc("N", 23)); o.Add(Tag("SELECT")); continue; }
                if (u == "SLOW") { o.Add(RowDesc("S", 23)); o.Add(Row("1")); o.Add(Tag("SELECT")); continue; }
                if (u == "BADROW") { o.Add(Row("1")); o.Add(Tag("SELECT")); continue; } // 'D' before 'T'
                if (u == "BADUTF8") { o.Add(RowDesc("B", 25)); o.Add(Frame('D', Cat(new byte[] { 0x80 }, BE(6), new byte[] { 0xC3, 0x28 }))); o.Add(Tag("SELECT")); continue; }
                if (u == "BIGNOTICE")
                {
                    for (int i = 0; i < 40; i++) o.Add(Notice($"NOTICE:  {i} " + new string('x', 64 * 1024)));
                    o.Add(Tag("SET VARIABLE"));
                    continue;
                }
                if (u == "SELECT VERSION()") { o.Add(RowDesc("VERSION", 25)); o.Add(Row("Release 11.2.0.0 [Build 1]")); o.Add(Tag("SELECT")); continue; }
                if (u == "ABORTED")
                {
                    o.Add(Notice("NOTICE:  current transaction is aborted, queries ignored until end of transaction block"));
                    o.Add(Tag("*ABORT STATE*"));
                    continue;
                }
                if (_failed && u != "ROLLBACK" && !IsCommitText(u))
                {
                    o.Add(Notice("NOTICE:  current transaction is aborted, queries ignored until end of transaction block"));
                    o.Add(Tag("*ABORT STATE*"));
                    continue;
                }
                if (u == "BEGIN")
                {
                    if (_inTx) o.Add(Notice("NOTICE:  BEGIN: already a transaction in progress"));
                    _inTx = true;
                    o.Add(Tag("BEGIN"));
                }
                else if (IsCommitText(u) && CommitMode == "ignored-notice")
                {
                    // #282: measured on NPS 7.2 and 11.2: the COMMIT of an
                    // aborted transaction gets this NOTICE and the tag COMMIT,
                    // and the server rolls back.
                    _pending.Clear(); _inTx = false; _failed = false;
                    o.Add(Notice("NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries"));
                    o.Add(Tag("COMMIT"));
                }
                else if (IsCommitText(u) && CommitMode == "rollback-tag")
                {
                    _pending.Clear(); _inTx = false; _failed = false;
                    o.Add(Tag("ROLLBACK"));
                }
                else if (IsCommitText(u))
                {
                    // NPS answers COMMIT of a failed transaction with the tag
                    // COMMIT and rolls it back.
                    if (!_failed) Table.AddRange(_pending);
                    _pending.Clear(); _inTx = false; _failed = false;
                    o.Add(Tag("COMMIT"));
                }
                else if (u == "ROLLBACK")
                {
                    _pending.Clear(); _inTx = false; _failed = false;
                    o.Add(Tag("ROLLBACK"));
                }
                else if (u == "SELECT 1/0")
                {
                    if (_inTx) _failed = true;
                    o.Add(Frame('E', Encoding.UTF8.GetBytes("ERROR:  Divide by 0\n\0")));
                    o.Add(Notice("NOTICE:  after the error"));
                    break; // NPS skips the rest of the text
                }
                else if (u.StartsWith("INSERT INTO T VALUES ("))
                {
                    int v = int.Parse(u["INSERT INTO T VALUES (".Length..].TrimEnd(')'));
                    (_inTx ? _pending : Table).Add(v);
                    o.Add(Tag("INSERT 0 1"));
                }
                else if (u == "SELECT COUNT(*) FROM T")
                {
                    o.Add(RowDesc("COUNT", 20));
                    o.Add(Row((Table.Count + _pending.Count).ToString()));
                    o.Add(Tag("SELECT"));
                }
                else if (u.StartsWith("SHOW DATESTYLE"))
                {
                    o.Add(Notice("NOTICE:  Current DateStyle is ISO with US (NonEuropean) conventions"));
                    o.Add(Tag("SHOW VARIABLE"));
                }
                else if (u.StartsWith("EXPLAIN"))
                {
                    o.Add(Notice("NOTICE:  QUERY SQL:\nSELECT 1\n\nQUERY VERBOSE PLAN:\nNode 1."));
                    o.Add(Notice("NOTICE:  QUERY PLANTEXT:\nSub-query Scan table \"_V_DUAL\""));
                    o.Add(Tag("EXPLAIN"));
                }
                else if (u.StartsWith("SELECT "))
                {
                    // SELECT <int> [AS name]
                    var parts = st.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                    o.Add(new byte[] { (byte)'P', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 6, (byte)'b', (byte)'l', (byte)'a', (byte)'n', (byte)'k', 0 });
                    o.Add(RowDesc(parts.Length >= 4 ? parts[3].ToUpperInvariant() : "?COLUMN?", 23));
                    o.Add(Row(parts[1]));
                    o.Add(Tag("SELECT"));
                }
                else o.Add(Tag("SET VARIABLE"));
            }
            o.Add(Z);
            return Cat(o.ToArray());
        }

        public void Dispose() => _l.Stop();

        /// <summary>#816: mark the statement as running (a cancel hits it).</summary>
        internal void SetBusy(bool on) { lock (_lk) _busy = on; }
        /// <summary>#816: true once a cancel hit the running statement; clears it.</summary>
        internal bool TakeCancelHit() { lock (_lk) { bool h = _cancelHit; _cancelHit = false; return h; } }
        /// <summary>#816: opened by a test; GATED waits on it.</summary>
        public readonly ManualResetEventSlim Gate = new();
        /// <summary>#816: the rows that the fake wrote for the last MANY.</summary>
        public volatile int RowsWritten;
    }

    // ---- frames ----------------------------------------------------------
    /// <summary>#355: a server 'l' load request for one file, without 'Z'.</summary>
    internal static byte[] LoadRequest(string path) => Cat(
        new[] { (byte)'l', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[4],
        Encoding.UTF8.GetBytes(path), new byte[] { 0 }, new byte[4], new byte[4], BE(4096));
    internal static byte[] BE(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };
    internal static byte[] Cat(params byte[][] p) => p.SelectMany(x => x).ToArray();
    internal static byte[] Frame(char type, byte[] body) => Cat(new[] { (byte)type, (byte)0xFF, (byte)0xFF, (byte)0xFF, (byte)0xFF }, BE(body.Length), body);
    internal static readonly byte[] Z = Frame('Z', Array.Empty<byte>());
    // Measured on NPS 7.2 and 11.2: 'I' + marker + length 1 + NUL.
    internal static readonly byte[] EmptyQuery = Frame('I', new byte[] { 0 });
    /// <summary>The unload messages of an external table to a client path.</summary>
    internal static byte[] UnloadFrames(string path, string data) => Cat(
        new[] { (byte)'u', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[26],
        BE(Encoding.UTF8.GetByteCount(path)), Encoding.UTF8.GetBytes(path),
        new[] { (byte)'U', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[4],
        BE(1), BE(data.Length), Encoding.UTF8.GetBytes(data), BE(3));
    internal static byte[] Tag(string t) => Frame('C', Encoding.UTF8.GetBytes(t + "\0"));
    internal static byte[] Notice(string t) => Frame('N', Encoding.UTF8.GetBytes(t + "\n\0"));
    internal static byte[] RowDesc(string name, int oid) =>
        Frame('T', Cat(new byte[] { 0, 1 }, Encoding.UTF8.GetBytes(name + "\0"), BE(oid), new byte[] { 0, 4 }, BE(-1), new byte[] { 0 }));
    internal static byte[] Row(string v)
    {
        var b = Encoding.UTF8.GetBytes(v);
        return Frame('D', Cat(new byte[] { 0x80 }, BE(b.Length + 4), b));
    }

    private static byte[] Read(Stream s, int n)
    {
        var b = new byte[n];
        for (int o = 0; o < n;)
        {
            int r = s.Read(b, o, n - o);
            if (r <= 0) throw new EndOfStreamException();
            o += r;
        }
        return b;
    }

    // ---- helpers ---------------------------------------------------------
    internal static SmartWireConnection Open(Nps f, string extra = "")
    {
        var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=SWTEST;Username=u;Password=p{extra}");
        c.Open();
        return c;
    }

    internal static string Err(Action a)
    {
        try { a(); return "OK"; }
        catch (SmartWireException e) { return (e.SqlState is null ? "" : $"[{e.SqlState}] ") + e.Message; }
        catch (InvalidOperationException e) { return "IOE " + e.Message; }
        catch (Exception e) { return $"BAD {e.GetType().Name}: {e.Message}"; }
    }

    internal static string Scalar(SmartWireConnection c, string sql)
    {
        using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        try { return Convert.ToString(cmd.ExecuteScalar()) ?? "null"; }
        catch (Exception e) { return $"ERR {e.GetType().Name}: {e.Message}"; }
    }

    internal static string NonQuery(SmartWireConnection c, string sql)
    {
        using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        int n = 0;
        string e = Err(() => n = cmd.ExecuteNonQuery());
        return e == "OK" ? n.ToString() : e;
    }

    internal static string Time(Func<string> f)
    {
        var t = Task.Run(f);
        return t.Wait(10000) ? t.Result : "BAD hang";
    }

    public static void Run()
    {
        EmptySql();
        Transactions();
        SqlTextTransactions();
        Notices();
        MultiStatement();
        Review169();
        Rereview169();
        Cancel188();
        LateCancel188();
    }

    // ---- F2 addendum 2: a late cancel never hits the next statement --------
    static void LateCancel188()
    {
        // 1. The timeout fires while the statement runs; the statement then
        // ends on its own, and the server applies the cancel 1.5 s later.
        // The driver waits for the cancel socket to close, so the next
        // statement gets its own answer. The fake ends the statement when
        // the cancel arrives (EndOnCancel), so a late timer on a loaded host
        // cannot skip the case (CI run 47915128789: the timer ran after the
        // statement had ended, and no cancel was sent).
        {
            using var f = new Nps { LateCancelMs = 1500, EndOnCancel = true };
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SLOWISH";
            cmd.CommandTimeout = 1;
            int droppedAtReturn = -1, appliedAtReturn = -1;
            bool sent = false;
            var sw = Stopwatch.StartNew();
            string first = Time(() =>
            {
                string r = "?";
                string e = Err(() => r = Convert.ToString(cmd.ExecuteScalar())!);
                // Read at the return of the call, before anything else runs.
                droppedAtReturn = Volatile.Read(ref f.CancelsDropped); appliedAtReturn = Volatile.Read(ref f.CancelsApplied);
                sent = c.Wire.LastCancelled;
                return e == "OK" ? r : e;
            });
            sw.Stop();
            T.Check(sent && f.EventList().Count(x => x == "cancel") == 1, $"late cancel: the timeout sent one cancel while the statement ran: sent {sent}, [{string.Join(",", f.EventList())}]");
            T.Check(first == "7", $"late cancel: the statement that ended on its own keeps its answer: {first}");
            // The fake counts the cancel and only then closes the cancel
            // socket. A call that returns before that close sees 0 here.
            T.Check(droppedAtReturn == 1 && appliedAtReturn == 0, $"late cancel: the call returns only after the cancel socket closed: dropped {droppedAtReturn}, applied {appliedAtReturn} at the return ({sw.Elapsed.TotalSeconds:0.0} s)");
            T.Check(sw.Elapsed > TimeSpan.FromSeconds(2.4), $"late cancel: the call took the timeout plus the late cancel ({sw.Elapsed.TotalSeconds:0.0} s)");
            string next = Time(() => Scalar(c, "SLOW"));
            T.Check(next == "1", $"late cancel: the next statement returns its own answer, not 'Query was cancelled.': {next}");
            T.Check(f.CancelsDropped == 1 && f.CancelsApplied == 0, $"late cancel: the cancel reached an idle server: dropped {f.CancelsDropped}, applied {f.CancelsApplied}");
            T.Check(c.State == ConnectionState.Open, $"late cancel: the connection stays open: {c.State}");
        }
        // 1b. F2 addendum 3: Cancel() from a second thread just as the
        // statement ends by itself. The next statement gets its own answer.
        for (int i = 0; i < 3; i++)
        {
            using var f = new Nps { LateCancelMs = 1500 };
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SLOWISH";
            var other = Task.Run(() => { Thread.Sleep(1150 + 20 * i); cmd.Cancel(); });
            string first = Time(() => { string r = "?"; string e = Err(() => r = Convert.ToString(cmd.ExecuteScalar())!); return e == "OK" ? r : e; });
            other.Wait(10000);
            string next = Time(() => Scalar(c, "SLOW"));
            T.Check(first == "7", $"two threads #{i}: the statement that ended on its own keeps its answer: {first}");
            T.Check(next == "1", $"two threads #{i}: the next statement returns its own answer, not 'Query was cancelled.': {next}");
            T.Check(f.CancelsApplied == 0 && f.CancelsDropped <= 1, $"two threads #{i}: no cancel hit a statement: applied {f.CancelsApplied}, dropped {f.CancelsDropped}");
            // Cancel() when idle sends nothing.
            int before = f.CancelsDropped;
            cmd.Cancel();
            Thread.Sleep(1700);
            T.Check(f.CancelsDropped == before && f.CancelsApplied == 0, $"two threads #{i}: Cancel() when idle sends nothing");
        }
        // 1c. F2 addendum 4: the server ignores the first cancel. At half the
        // drain deadline the driver sends it once more; the server obeys,
        // and the connection stays open.
        {
            var oldBound = SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound;
            SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = TimeSpan.FromSeconds(4);
            try
            {
                using var f = new Nps { LateCancelMs = 0, IgnoreCancels = 1 };
                using var c = Open(f);
                using var cmd = c.CreateCommand();
                cmd.CommandText = "LONG";
                cmd.CommandTimeout = 1;
                var sw = Stopwatch.StartNew();
                string e = Time(() => Err(() => cmd.ExecuteNonQuery()));
                sw.Stop();
                T.Check(e.Contains("query timeout expired") && e.Contains("Query was cancelled"), $"lost cancel: the second cancel ends the statement: {e}");
                T.Check(f.CancelsIgnored == 1 && f.CancelsApplied == 1, $"lost cancel: two cancels, the second applied: ignored {f.CancelsIgnored}, applied {f.CancelsApplied}");
                T.Check(sw.Elapsed > TimeSpan.FromSeconds(2.5) && sw.Elapsed < TimeSpan.FromSeconds(4.5), $"lost cancel: the resend comes at half the drain deadline ({sw.Elapsed.TotalSeconds:0.0} s)");
                T.Check(c.State == ConnectionState.Open && Scalar(c, "SELECT 42") == "42", $"lost cancel: the connection stays open and usable: {c.State}");
                T.Check(!f.EventList().Contains("eof"), "lost cancel: the driver did not close the socket");
            }
            finally { SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = oldBound; }
        }
        // 1d. F2 addendum 4: the cancel dials the connected peer address,
        // not a new DNS lookup of the host name.
        {
            var oldBound = SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound;
            SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = TimeSpan.FromSeconds(1);
            try
            {
                using var f = new Nps();
                var c = new SmartWireConnection($"Host=localhost;Port={f.Port};Database=SWTEST;Username=u;Password=p");
                c.Open();
                var hosts = new List<string>();
                c.Wire.CancelSender = (h, _, _) => { lock (hosts) hosts.Add(h); };
                using var cmd = c.CreateCommand();
                cmd.CommandText = "LONG";
                cmd.CommandTimeout = 1;
                Time(() => Err(() => cmd.ExecuteNonQuery()));
                T.Check(hosts.Count >= 1 && hosts.All(h => h == "127.0.0.1"), $"peer address: the cancel dials 127.0.0.1, not 'localhost': [{string.Join(",", hosts)}]");
                c.Dispose();
            }
            finally { SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = oldBound; }
        }
        // 1e. F2 addendum 4: Close() while a statement runs on another thread
        // cancels and drains first; the socket closes only after 'Z'.
        {
            using var f = new Nps { LateCancelMs = 0 };
            var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "LONG";
            var run = Task.Run(() => Err(() => cmd.ExecuteNonQuery()));
            Thread.Sleep(500);
            var sw = Stopwatch.StartNew();
            string ce = Err(c.Close);
            sw.Stop();
            string re = run.Wait(10000) ? run.Result : "BAD hang";
            Thread.Sleep(200);
            var ev = f.EventList();
            T.Check(ce == "OK" && sw.Elapsed < TimeSpan.FromSeconds(5), $"close during a statement: Close returns after the drain ({sw.Elapsed.TotalSeconds:0.0} s): {ce}");
            T.Check(re.Contains("Query was cancelled"), $"close during a statement: the statement ends with the cancel error: {re}");
            T.Check(ev.IndexOf("cancel") >= 0 && ev.IndexOf("eof") > ev.IndexOf("cancel"), $"close during a statement: cancel first, then the close: [{string.Join(",", ev)}]");
            T.Check(c.State == ConnectionState.Closed, $"close during a statement: the connection is closed: {c.State}");
        }
        // 1f. PR #194 review: the drain deadline fires between the 'Z' read
        // and the in-step mark. The call must report the closed connection,
        // not return success on a socket that the watchdog closed.
        {
            var oldBound = SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound;
            SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = TimeSpan.FromSeconds(1);
            try
            {
                // The server ignores every cancel; the statement ends by itself
                // when the first cancel arrives (EndOnCancel, so a late timer
                // cannot skip the case), and the hook holds the in-step mark
                // past the 1 s drain deadline.
                using var f = new Nps { LateCancelMs = 0, IgnoreCancels = 5, EndOnCancel = true };
                using var c = Open(f);
                using var cmd = c.CreateCommand();
                cmd.CommandText = "SLOWISH";
                cmd.CommandTimeout = 1;
                // The hook holds until the watchdog reports its close (it
                // writes the warning after it closed the socket), at most 10 s.
                using var closed = new ManualResetEventSlim();
                var oldDebug = SmartAssociates.SmartWire.SessionSettings.Debug;
                SmartAssociates.SmartWire.SessionSettings.Debug = m => { if (m.Contains("closing the connection", StringComparison.Ordinal)) closed.Set(); };
                c.Wire.AfterZHook = () => closed.Wait(10000);
                string e;
                try { e = Time(() => { string r = "?"; string x = Err(() => r = Convert.ToString(cmd.ExecuteScalar())!); return x == "OK" ? r : x; }); }
                finally { SmartAssociates.SmartWire.SessionSettings.Debug = oldDebug; }
                c.Wire.AfterZHook = null;
                T.Check(closed.IsSet, "drain race: the watchdog closed the socket while the hook held the in-step mark");
                T.Check(e.Contains("closed"), $"drain race: a close by the watchdog after 'Z' is reported: {e}");
                T.Check(c.State == ConnectionState.Closed, $"drain race: the connection is closed: {c.State}");
            }
            finally { SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = oldBound; }
        }
        // 1g. PR #194 review: Close() during a COMMIT on another thread. The
        // cancel lands during COMMIT; the driver must not start a ROLLBACK
        // (the server rolls back when the session closes).
        {
            using var f = new Nps { LateCancelMs = 0, CommitDelayMs = 3000 };
            var c = Open(f);
            NonQuery(c, "BEGIN");
            NonQuery(c, "INSERT INTO T VALUES (6)");
            using var cmd = c.CreateCommand();
            cmd.CommandText = "COMMIT";
            var run = Task.Run(() => Err(() => cmd.ExecuteNonQuery()));
            Thread.Sleep(500);
            string ce = Err(c.Close);
            string re = run.Wait(15000) ? run.Result : "BAD hang";
            Thread.Sleep(200);
            var seen = f.Seen();
            T.Check(ce == "OK" && re.Contains("Query was cancelled"), $"close during COMMIT: the COMMIT ends with the cancel error: {re}; close: {ce}");
            T.Check(!seen.Contains("ROLLBACK"), $"close during COMMIT: no ROLLBACK after the cancel: {string.Join("|", seen)}");
            var ev = f.EventList();
            T.Check(ev.IndexOf("eof") > ev.IndexOf("cancel") && ev.IndexOf("cancel") >= 0, $"close during COMMIT: cancel first, then the close: [{string.Join(",", ev)}]");
            T.Check(!f.Table.Contains(6), "close during COMMIT: nothing was committed");
        }
        // 2. A cancel during BEGIN (the server applied the BEGIN) and during
        // COMMIT (the transaction stays open): the driver rolls back.
        foreach (var kw in new[] { "BEGIN", "COMMIT" })
        {
            using var f = new Nps { LateCancelMs = 0, BeginDelayMs = kw == "BEGIN" ? 2500 : 0, CommitDelayMs = kw == "COMMIT" ? 2500 : 0 };
            using var c = Open(f);
            if (kw == "COMMIT") { NonQuery(c, "BEGIN"); NonQuery(c, "INSERT INTO T VALUES (3)"); }
            using var cmd = c.CreateCommand();
            cmd.CommandText = kw;
            cmd.CommandTimeout = 1;
            string e = Time(() => Err(() => cmd.ExecuteNonQuery()));
            T.Check(e.Contains("query timeout expired") && e.Contains("Query was cancelled"), $"cancel during {kw}: the timeout error comes back: {e}");
            T.Check(f.Seen().Last() == "ROLLBACK", $"cancel during {kw}: the driver sent ROLLBACK: {string.Join("|", f.Seen())}");
            T.Check(!f.ServerInTx && !c.InTransaction, $"cancel during {kw}: no transaction stays open: server {f.ServerInTx}, driver {c.InTransaction}");
            T.Check(NonQuery(c, "INSERT INTO T VALUES (4)") == "1" && f.Table.Contains(4) && !f.Table.Contains(3),
                $"cancel during {kw}: the next INSERT autocommits, the cancelled work is gone: {string.Join(",", f.Table)}");
        }
    }

    // ---- #188: drain after the cancel, for a bounded time ------------------
    static void Cancel188()
    {
        using var f = new Nps();
        using var c = Open(f);
        var cancels = new List<byte[]>();
        c.Wire.CancelSender = (_, _, packet) => { lock (cancels) cancels.Add(packet); };
        var oldBound = SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound;
        SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = TimeSpan.FromSeconds(1);
        try
        {
            var tx = c.BeginTransaction();
            using var cmd = c.CreateCommand();
            cmd.CommandText = "NEVERZ";
            cmd.CommandTimeout = 1;
            var sw = Stopwatch.StartNew();
            string e = Time(() => Err(() => cmd.ExecuteNonQuery()));
            sw.Stop();
            T.Check(sw.Elapsed < TimeSpan.FromSeconds(8), $"#188 a server that never ends the cancelled statement: the drain is bounded ({sw.Elapsed.TotalSeconds:0.0} s): {e}");
            T.Check(e.Contains("timeout") && e.Contains("closed"), $"#188 the error says timeout and closed: {e}");
            // F2 addendum 4: the second request goes at half the deadline.
            T.Check(cancels.Count == 2 && cancels.All(x => x.Length == 16), $"#188 two CancelRequests were sent before the close: {cancels.Count}");
            T.Check(c.State == ConnectionState.Closed && !c.InTransaction, $"#188 the connection is closed, no transaction: {c.State} {c.InTransaction}");
            T.Check(Err(tx.Commit).StartsWith("[40000]"), "#188 Commit after the close gives 40000");
        }
        finally { SmartAssociates.SmartWire.Protocol.WireProtocol.CancelDrainBound = oldBound; }
        // The control (a server that answers the cancel keeps the connection)
        // is in SessionSettingsTest ("SELECT 1 after timeout").
    }

    // ---- PR #169 re-review ------------------------------------------------
    static void Rereview169()
    {
        // 1. Commit, Rollback and Dispose while another thread runs a query:
        // "connection busy", nothing sent, no state change.
        {
            using var f = new Nps();
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (1)");
            foreach (var op in new[] { "Commit", "Rollback", "Dispose" })
            {
                var slow = Task.Run(() => Scalar(c, "SLOW"));
                Thread.Sleep(400);
                int n0 = f.Count;
                string e = Err(op switch { "Commit" => tx.Commit, "Rollback" => tx.Rollback, _ => tx.Dispose });
                T.Check(op == "Dispose" ? e == "OK" : e.Contains("busy") && !e.StartsWith("[40000]"), $"busy {op}: {e}");
                T.Check(slow.Wait(10000) && slow.Result == "1", $"busy {op}: the running query gets its answer");
                T.Check(f.Count == n0 + 0 || f.SeenAfter(n0).All(x => x == "SLOW"), $"busy {op}: nothing sent: {string.Join("|", f.SeenAfter(n0))}");
                T.Check(c.InTransaction, $"busy {op}: the transaction stays open");
            }
            T.Check(Err(tx.Commit) == "OK" && f.Table.Contains(1), "busy: the transaction stays usable and commits");
        }
        // 2. A refusal during an unload, then a server 'E': the refusal goes
        // into this error and is not left for the next statement.
        {
            string root = Path.Combine(Path.GetTempPath(), $"sw155_{Environment.ProcessId}");
            Directory.CreateDirectory(root);
            try
            {
                using var f = new Nps { UnloadThenError = true };
                using var c = Open(f, $";LocalDataDir={root}");
                string e = NonQuery(c, "UNLOAD /etc/sw155_outside.dat");
                T.Check(e.Contains("unload failed on the server") && e.Contains("LocalDataDir"), $"_extRefused: the error has both texts: {e}");
                string s42 = Scalar(c, "SELECT 42");
                T.Check(s42 == "42", $"_extRefused: the next statement is not failed by the old refusal: {s42}");
                // 3. A refusal at 'Z' (stream in step) does not fail the transaction.
                f.UnloadThenError = false;
                var tx = c.BeginTransaction();
                string r = NonQuery(c, "UNLOAD /etc/sw155_outside.dat");
                T.Check(r.Contains("LocalDataDir"), $"refusal at 'Z' is an error: {r}");
                string i5 = NonQuery(c, "INSERT INTO T VALUES (5)");
                T.Check(i5 == "1", $"refusal at 'Z' does not fail the transaction: {i5}");
                T.Check(Err(tx.Commit) == "OK" && f.Table.Contains(5), "refusal at 'Z': the transaction commits");
            }
            finally { Directory.Delete(root, true); }
        }
        // 4. A server error in the version query at Open: Open fails and
        // the connection is closed.
        {
            using var f = new Nps { VersionError = true };
            var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=SWTEST;Username=u;Password=p");
            string e = Err(c.Open);
            T.Check(e.Contains("version refused"), $"Open with a version error fails: {e}");
            T.Check(c.State == ConnectionState.Closed, $"Open with a version error leaves the connection closed: {c.State}");
        }
        // 5. A non-driver exception in Commit and in Dispose.
        {
            using var f = new Nps();
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (9)");
            c.TxSendHook = sql => { if (sql == "COMMIT") throw new InvalidOperationException("wire boom"); };
            string e = Err(tx.Commit);
            T.Check(e.StartsWith("[40000]") && e.Contains("wire boom"), $"non-driver exception in Commit gives 40000: {e}");
            T.Check(!c.InTransaction, "non-driver exception in Commit: the transaction is ended (ROLLBACK sent)");
            c.TxSendHook = null;
            T.Check(!f.Table.Contains(9) && f.Seen().Last() == "ROLLBACK", "non-driver exception in Commit: ROLLBACK reached the server");
            var tx2 = c.BeginTransaction();
            c.TxSendHook = sql => throw new IOException("socket boom");
            string d = Err(tx2.Dispose);
            T.Check(d == "OK", $"non-driver exception in Dispose does not escape: {d}");
            c.TxSendHook = null;
        }
    }

    // ---- PR #169 review: rules F and G -----------------------------------
    static void Review169()
    {
        // G: an InfoMessage handler that always throws changes nothing.
        {
            using var f = new Nps();
            using var c = Open(f);
            int calls = 0;
            c.InfoMessage += (_, _) => { calls++; throw new InvalidOperationException("handler boom"); };
            var tx = c.BeginTransaction();
            T.Check(NonQuery(c, "INSERT INTO T VALUES (7)") == "1", "G: insert 7");
            string e = NonQuery(c, "EXPLAIN SELECT 1; SELECT 1/0");
            T.Check(e.Contains("Divide by 0"), $"G: the server error stays the thrown error: {e}");
            T.Check(calls > 0, "G: the handler ran");
            string i8 = NonQuery(c, "INSERT INTO T VALUES (8)");
            T.Check(i8.StartsWith("[25P02]"), $"G: next statement gives 25P02: {i8}");
            string cm = Err(tx.Commit);
            T.Check(cm.StartsWith("[40000]"), $"G: Commit gives 40000: {cm}");
            T.Check(!f.Table.Contains(7), "G: nothing committed");
            T.Check(NonQuery(c, "BEGIN; EXPLAIN SELECT 1").StartsWith("IOE") == false && c.InTransaction, "G: 'BEGIN; EXPLAIN' leaves the transaction open");
            NonQuery(c, "SELECT 1/0");
            string sc = NonQuery(c, "COMMIT");
            T.Check(sc.StartsWith("[40000]"), $"G: COMMIT SQL after the error gives 40000: {sc}");
            T.Check(Scalar(c, "SELECT 5") == "5", "G: the connection works");
        }
        // The flag "was it sent" is reset before a refusal before the send.
        {
            using var f = new Nps();
            var c = Open(f);
            var tx = c.BeginTransaction();
            c.Close();
            string e = NonQuery(c, "INSERT INTO T VALUES (1)");
            T.Check(e.Contains("closed"), $"LastSent: a statement after Close fails: {e}");
            T.Check(!c.InTransaction, "LastSent: the BEGIN tags of the old query are not replayed");
            T.Check(Err(tx.Commit).StartsWith("[40000]"), "LastSent: Commit after Close gives 40000");
        }
        // F: a connection lost in the middle of a reply is closed, and the
        // transaction flags are cleared.
        {
            using var f = new Nps();
            var c = Open(f);
            var tx = c.BeginTransaction();
            string e = Time(() => NonQuery(c, "DROPCONN"));
            T.Check(e.Contains("closed") && !e.StartsWith("BAD"), $"F: a cut reply is a SmartWireException that says closed: {e}");
            T.Check(c.State == ConnectionState.Closed && !c.InTransaction, $"F: the connection is closed and not in a transaction: {c.State} {c.InTransaction}");
            string cm = Err(tx.Commit);
            T.Check(cm.StartsWith("[40000]"), $"F: Commit after the lost connection gives 40000: {cm}");
            string d = Err(tx.Dispose);
            T.Check(d == "OK", $"F: Dispose does not throw: {d}");
            string b = Err(() => c.BeginTransaction());
            T.Check(!b.Contains("already in progress"), $"F: no stale 'already in progress': {b}");
        }
        // F: a parser or decode error in the middle of a reply.
        foreach (var bad in new[] { "BADROW", "BADUTF8" })
        {
            using var f = new Nps();
            using var c = Open(f);
            string e = Time(() => NonQuery(c, bad));
            // BADROW is a parser error. Invalid UTF-8 decodes with U+FFFD, as
            // before; either way the stream must stay in step.
            T.Check(bad == "BADUTF8" ? !e.StartsWith("BAD") : e != "0" && !e.StartsWith("BAD"), $"F: {bad}: {e}");
            string next = Time(() => Scalar(c, "SELECT 42"));
            T.Check(next == "42" || next.Contains("closed"), $"F: after {bad} the next query gives its own answer or 'closed': {next}");
        }
        // F: a second call while one runs fails fast; nothing interleaves.
        {
            using var f = new Nps();
            using var c = Open(f);
            var t1 = Task.Run(() => Scalar(c, "SLOW"));
            Thread.Sleep(300);
            string second = Time(() => Scalar(c, "SELECT 9"));
            T.Check(second.Contains("busy"), $"F: a concurrent call fails with busy: {second}");
            T.Check(t1.Wait(10000) && t1.Result == "1", $"F: the running call gets its own answer: {(t1.IsCompleted ? t1.Result : "hang")}");
            T.Check(Scalar(c, "SELECT 10") == "10", "F: the next call gets its own answer");
        }
        // ServerVersion in a failed transaction.
        {
            using var f = new Nps();
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "SELECT 1/0");
            string v = "";
            string e = Err(() => v = c.ServerVersion);
            T.Check(e == "OK" && v.Contains("11.2"), $"ServerVersion in a failed transaction: {e} {v}");
            tx.Rollback();
        }
        // Notices: a byte cap, and the notices after an 'E' are kept.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "BIGNOTICE";
            cmd.ExecuteNonQuery();
            long bytes = cmd.Notices.Sum(n => (long)n.Length);
            T.Check(bytes <= 1024 * 1024 && cmd.Notices.Count > 0 && cmd.Notices[^1].Contains("39 "), $"notices: at most 1 MiB, newest kept: {bytes} bytes, {cmd.Notices.Count}");
            cmd.CommandText = "SELECT 1/0";
            Err(() => cmd.ExecuteNonQuery());
            T.Check(cmd.Notices.Any(n => n.Contains("after the error")), $"notices: a notice after 'E' is kept: {string.Join("|", cmd.Notices)}");
        }
    }

    // ---- A ---------------------------------------------------------------
    static void EmptySql()
    {
        foreach (var blank in new[] { "", "   ", "\n\t " })
        {
            using var f = new Nps();
            using var c = Open(f);
            int before = f.Count;
            string e1 = NonQuery(c, blank);
            T.Check(e1.Contains("empty"), $"#155 A: ExecuteNonQuery of blank SQL [{blank}] must fail: {e1}");
            using (var cmd = c.CreateCommand())
            {
                cmd.CommandText = blank;
                string e2 = Err(() => cmd.ExecuteReader().Dispose());
                T.Check(e2.Contains("empty"), $"#155 A: ExecuteReader of blank SQL must fail: {e2}");
            }
            T.Check(f.Count == before, $"#155 A: blank SQL is not sent: {string.Join("|", f.SeenAfter(before))}");
            T.Check(Time(() => Scalar(c, "SELECT 42")) == "42", "#155 A: after blank SQL, SELECT 42 gives 42");
            T.Check(Time(() => Scalar(c, "SELECT 43")) == "43", "#155 A: then SELECT 43 gives 43");
        }
        {
            // The wire answer to an empty statement ('I' with a length) must
            // be read up to 'Z', for any SQL that gets it.
            using var f = new Nps();
            using var c = Open(f);
            T.Check(Time(() => NonQuery(c, "EMPTYQ")) == "-1", "#155 A: 'I' answer reads as no result");
            T.Check(Time(() => Scalar(c, "SELECT 42")) == "42", "#155 A: after 'I', SELECT 42 gives 42");
            T.Check(Time(() => Scalar(c, "SELECT 43")) == "43", "#155 A: after 'I', SELECT 43 gives 43");
            T.Check(Time(() => NonQuery(c, "-- only a comment")) == "-1", "#155 A: comment-only SQL runs");
            T.Check(Time(() => Scalar(c, "SELECT 44")) == "44", "#155 A: after comment-only SQL, SELECT 44 gives 44");
        }
    }

    // ---- B: the DbTransaction API ----------------------------------------
    static void Transactions()
    {
        using var f = new Nps();
        using var c = Open(f);
        // Three transactions on one connection: each one is real.
        for (int i = 1; i <= 3; i++)
        {
            int n0 = f.Count;
            DbTransaction? tx = null;
            string b = Err(() => tx = c.BeginTransaction());
            T.Check(b == "OK", $"#155 B: BeginTransaction #{i} works: {b}");
            if (tx is null) return;
            T.Check(tx.IsolationLevel == IsolationLevel.Serializable, $"#155 B: isolation is Serializable: {tx.IsolationLevel}");
            T.Check(NonQuery(c, $"INSERT INTO T VALUES ({i})") == "1", $"#155 B: insert in tx #{i}");
            T.Check(f.Table.Count == i - 1, $"#155 B: tx #{i} row not visible before commit");
            string cm = Err(tx.Commit);
            T.Check(cm == "OK", $"#155 B: Commit #{i}: {cm}");
            T.Check(f.Table.Count == i, $"#155 B: tx #{i} row committed: {f.Table.Count}");
            var sent = f.SeenAfter(n0);
            T.Check(sent.SequenceEqual(new[] { "BEGIN", $"INSERT INTO T VALUES ({i})", "COMMIT" }),
                $"#155 B: tx #{i} sends BEGIN, INSERT, COMMIT: {string.Join("|", sent)}");
            T.Check(Err(tx.Commit).StartsWith("IOE"), "#155 B: a second Commit of one transaction is refused");
            tx.Dispose();
        }
        // An isolation level is accepted and reported as Serializable.
        using (var tx = c.BeginTransaction(IsolationLevel.ReadCommitted))
        {
            T.Check(tx.IsolationLevel == IsolationLevel.Serializable, "#155 B: ReadCommitted runs as Serializable");
            T.Check(Err(() => c.BeginTransaction()).StartsWith("IOE"), "#155 B: a nested BeginTransaction is refused");
            T.Check(NonQuery(c, "INSERT INTO T VALUES (10)") == "1", "#155 B: insert before rollback");
            int n0 = f.Count;
            T.Check(Err(tx.Rollback) == "OK", "#155 B: Rollback works");
            T.Check(f.SeenAfter(n0).SequenceEqual(new[] { "ROLLBACK" }), "#155 B: Rollback sends ROLLBACK");
            T.Check(!f.Table.Contains(10), "#155 B: rolled-back row is gone");
        }
        // Dispose without Commit rolls back.
        {
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (11)");
            int n0 = f.Count;
            tx.Dispose();
            T.Check(f.SeenAfter(n0).SequenceEqual(new[] { "ROLLBACK" }), "#155 B: Dispose without Commit sends ROLLBACK");
            T.Check(!f.Table.Contains(11), "#155 B: disposed transaction row is gone");
        }
        // An error inside the transaction: later statements fail and are not
        // sent; Commit rolls back and fails.
        {
            var tx = c.BeginTransaction();
            T.Check(NonQuery(c, "INSERT INTO T VALUES (20)") == "1", "#155 B: insert 20");
            string e = NonQuery(c, "SELECT 1/0");
            T.Check(e.Contains("Divide by 0"), $"#155 B: the server error reaches the caller: {e}");
            int n0 = f.Count;
            string after = NonQuery(c, "INSERT INTO T VALUES (21)");
            T.Check(after.StartsWith("[25P02]") && after.Contains("roll back"), $"#155 B: statement after the error fails with 25P02: {after}");
            T.Check(f.Count == n0, "#155 B: the statement after the error is not sent");
            string sc = Scalar(c, "SELECT 5");
            T.Check(sc.StartsWith("ERR") && sc.Contains("aborted"), $"#155 B: ExecuteScalar after the error fails: {sc}");
            string cm = Err(tx.Commit);
            T.Check(cm.StartsWith("[40000]"), $"#155 B: Commit of a failed transaction fails with 40000: {cm}");
            T.Check(f.SeenAfter(n0).SequenceEqual(new[] { "ROLLBACK" }), $"#155 B: Commit of a failed transaction sends ROLLBACK only: {string.Join("|", f.SeenAfter(n0))}");
            T.Check(!f.Table.Contains(20) && !f.Table.Contains(21), "#155 B: nothing of the failed transaction is committed");
            T.Check(Scalar(c, "SELECT 6") == "6", "#155 B: the connection works after the failed transaction");
            using var tx2 = c.BeginTransaction();
            T.Check(NonQuery(c, "INSERT INTO T VALUES (22)") == "1", "#155 B: insert after a failed transaction");
            T.Check(Err(tx2.Commit) == "OK" && f.Table.Contains(22), "#155 B: the next transaction commits");
        }
        // Rollback of a failed transaction works and clears the state.
        {
            var tx = c.BeginTransaction();
            NonQuery(c, "SELECT 1/0");
            T.Check(Err(tx.Rollback) == "OK", "#155 B: Rollback of a failed transaction works");
            T.Check(Scalar(c, "SELECT 7") == "7", "#155 B: the connection works after the rollback");
        }
        // A tag *ABORT STATE* reads as an error, never as success.
        {
            string e = NonQuery(c, "ABORTED");
            T.Check(e.StartsWith("[25P02]"), $"#155 B: *ABORT STATE* is an error: {e}");
            T.Check(NonQuery(c, "ROLLBACK") == "-1", "#155 B: ROLLBACK SQL clears the aborted state");
        }
        // The transaction ended by SQL text.
        {
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (30)");
            T.Check(NonQuery(c, "COMMIT") == "-1", "#155 B: COMMIT SQL inside an API transaction");
            T.Check(f.Table.Contains(30), "#155 B: COMMIT SQL commits");
            string r = Err(tx.Rollback);
            T.Check(r != "OK" && r.Contains("COMMIT"), $"#155 B: Rollback after COMMIT SQL must not read as success: {r}");
            tx.Dispose();
            var tx2 = c.BeginTransaction();
            T.Check(NonQuery(c, "ROLLBACK") == "-1", "#155 B: ROLLBACK SQL inside an API transaction");
            string cm = Err(tx2.Commit);
            T.Check(cm.StartsWith("[40000]"), $"#155 B: Commit after ROLLBACK SQL fails with 40000: {cm}");
            tx2.Dispose();
        }
        // Close with an open transaction: the server rolls it back.
        {
            using var f2 = new Nps();
            var c2 = Open(f2);
            var tx = c2.BeginTransaction();
            c2.Close();
            string cm = Err(tx.Commit);
            T.Check(cm != "OK", $"#155 B: Commit after Close must fail: {cm}");
        }
    }

    // ---- B: explicit BEGIN / COMMIT / ROLLBACK SQL ------------------------
    static void SqlTextTransactions()
    {
        using var f = new Nps();
        using var c = Open(f);
        T.Check(NonQuery(c, "BEGIN") == "-1", "#155 B: BEGIN SQL");
        T.Check(NonQuery(c, "INSERT INTO T VALUES (1)") == "1", "#155 B: insert 1");
        T.Check(NonQuery(c, "COMMIT") == "-1", "#155 B: COMMIT SQL");
        T.Check(f.Table.SequenceEqual(new[] { 1 }), "#155 B: COMMIT SQL commits");
        T.Check(NonQuery(c, "BEGIN") == "-1" && NonQuery(c, "INSERT INTO T VALUES (2)") == "1"
                && NonQuery(c, "ROLLBACK") == "-1", "#155 B: BEGIN, INSERT, ROLLBACK SQL");
        T.Check(f.Table.SequenceEqual(new[] { 1 }), "#155 B: ROLLBACK SQL rolls back");
        T.Check(Err(() => c.BeginTransaction().Commit()) == "OK", "#155 B: BeginTransaction after SQL text transactions");
        // the issue's sequence
        NonQuery(c, "BEGIN");
        NonQuery(c, "INSERT INTO T VALUES (3)");
        string e = NonQuery(c, "SELECT 1/0");
        T.Check(e.Contains("Divide by 0"), "#155 B: the error reaches the caller");
        int n0 = f.Count;
        string i4 = NonQuery(c, "INSERT INTO T VALUES (4)");
        T.Check(i4.StartsWith("[25P02]"), $"#155 B: INSERT after the error fails with 25P02: {i4}");
        T.Check(f.Count == n0, "#155 B: INSERT after the error is not sent");
        string cm = NonQuery(c, "COMMIT");
        T.Check(cm.StartsWith("[40000]"), $"#155 B: COMMIT SQL of a failed transaction fails with 40000: {cm}");
        T.Check(f.SeenAfter(n0).SequenceEqual(new[] { "ROLLBACK" }), $"#155 B: COMMIT SQL of a failed transaction sends ROLLBACK: {string.Join("|", f.SeenAfter(n0))}");
        T.Check(f.Table.SequenceEqual(new[] { 1 }), "#155 B: neither 3 nor 4 is committed");
        T.Check(NonQuery(c, "INSERT INTO T VALUES (6)") == "1" && f.Table.SequenceEqual(new[] { 1, 6 }), "#155 B: the next autocommit insert commits");
        // A multi-statement text that opens the transaction and fails in it.
        string be = NonQuery(c, "BEGIN; SELECT 1/0");
        T.Check(be.Contains("Divide by 0"), "#155 B: BEGIN; error");
        T.Check(NonQuery(c, "INSERT INTO T VALUES (7)").StartsWith("[25P02]"), "#155 B: after 'BEGIN; error' the transaction is failed");
        T.Check(NonQuery(c, "ROLLBACK") == "-1", "#155 B: ROLLBACK SQL is allowed in a failed transaction");
        T.Check(Scalar(c, "SELECT 8") == "8", "#155 B: the connection works after ROLLBACK");
        // A nested BEGIN keeps the transaction; its notice is readable.
        using (var cmd = c.CreateCommand())
        {
            NonQuery(c, "BEGIN");
            cmd.CommandText = "BEGIN";
            cmd.ExecuteNonQuery();
            T.Check(cmd.Notices.Any(n => n.Contains("already a transaction in progress")), "#155 B: nested BEGIN notice is readable");
            NonQuery(c, "ROLLBACK");
        }
    }

    // ---- C ---------------------------------------------------------------
    static void Notices()
    {
        using var f = new Nps();
        using var c = Open(f);
        var seen = new List<string>();
        ((SmartWireConnection)c).InfoMessage += (_, a) => seen.AddRange(a.Notices);
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SHOW DATESTYLE";
            string e = Err(() =>
            {
                using var r = cmd.ExecuteReader();
                T.Check(r.FieldCount == 0 && !r.Read(), "#155 C: SHOW gives a reader with no result set");
                T.Check(r is SmartWireDataReader sr && sr.Notices.Any(n => n.Contains("DateStyle is ISO")), "#155 C: the reader has the SHOW notice");
            });
            T.Check(e == "OK", $"#155 C: ExecuteReader of SHOW must not throw: {e}");
            T.Check(cmd.Notices.Count == 1 && cmd.Notices[0].Contains("DateStyle is ISO"), $"#155 C: Command.Notices has the SHOW answer: {string.Join("|", cmd.Notices)}");
            T.Check(seen.Any(n => n.Contains("DateStyle is ISO")), "#155 C: InfoMessage gives the SHOW answer");
        }
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "EXPLAIN VERBOSE SELECT 1";
            T.Check(Err(() => cmd.ExecuteNonQuery()) == "OK", "#155 C: EXPLAIN through ExecuteNonQuery");
            T.Check(cmd.Notices.Count == 2 && cmd.Notices[1].Contains("PLANTEXT"), $"#155 C: EXPLAIN plan text is readable: {cmd.Notices.Count}");
            T.Check(c.Notices.Count == 2, "#155 C: Connection.Notices has the last statement's notices");
            cmd.CommandText = "SELECT 1";
            cmd.ExecuteNonQuery();
            T.Check(cmd.Notices.Count == 0 && c.Notices.Count == 0, "#155 C: notices are per statement");
        }
    }

    // ---- D ---------------------------------------------------------------
    static void MultiStatement()
    {
        using var f = new Nps();
        using var c = Open(f);
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT 1 AS x; SELECT 2 AS y";
            using var r = cmd.ExecuteReader();
            T.Check(r.FieldCount == 1 && r.GetName(0) == "X" && r.Read() && r.GetInt32(0) == 1 && !r.Read(), "#155 D: first result set is x=1");
            T.Check(r.NextResult(), "#155 D: NextResult moves to the second result set");
            T.Check(r.GetName(0) == "Y" && r.Read() && r.GetInt32(0) == 2 && !r.Read(), "#155 D: second result set is y=2");
            T.Check(!r.NextResult(), "#155 D: no third result set");
            T.Check(r.RecordsAffected == -1, $"#155 D: RecordsAffected of SELECTs is -1: {r.RecordsAffected}");
        }
        T.Check(Scalar(c, "SELECT 1; SELECT 2") == "1", "#155 D: ExecuteScalar gives the first result set's value");
        T.Check(NonQuery(c, "INSERT INTO T VALUES (1); SELECT COUNT(*) FROM T") == "1", "#155 D: ExecuteNonQuery keeps the INSERT count");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "INSERT INTO T VALUES (2); INSERT INTO T VALUES (3); SELECT COUNT(*) FROM T";
            using var r = cmd.ExecuteReader();
            T.Check(r.RecordsAffected == 2, $"#155 D: RecordsAffected sums the INSERT counts: {r.RecordsAffected}");
            T.Check(r.Read() && r.GetInt64(0) == 3, "#155 D: the COUNT result set follows the INSERTs");
        }
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "INSERT INTO T VALUES (4)";
            using var r = cmd.ExecuteReader();
            T.Check(r.FieldCount == 0 && r.RecordsAffected == 1, "#155 D: ExecuteReader of an INSERT gives RecordsAffected 1");
        }
        string e = NonQuery(c, "SELECT 1; SELECT 1/0; SELECT 3");
        T.Check(e.Contains("Divide by 0"), $"#155 D: an error in statement 2 is raised: {e}");
        T.Check(Scalar(c, "SELECT 42") == "42", "#155 D: the connection stays in step after a multi-statement error");
    }
}
