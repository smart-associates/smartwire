using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Text.Json.Nodes;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// Contract 7.5 rules 11 (a to c), 14, 16, 18 and 19 for the .NET bulk load,
// as the follow-up of the Python reference (PR #1132) and JDBC (#1135).
// Rules 8 and 15 and the Windows rules 13 and 17 were checked: see the PR.
internal static class LoadFollowup
{
    private const string MaxErrorsText = "ERROR:  External Table : count of bad input rows reached maxerrors limit";

    static Exception? Catch(Action a)
    {
        try { a(); return null; } catch (Exception e) { return e; }
    }

    static string Show(Exception? e) => e is null ? "OK" : $"{e.GetType().Name}: {(e is SmartWireException s && s.SqlState is { } st ? $"[{st}] " : "")}{e.Message}";

    public static void Run()
    {
        RuleKeys();
        CallerTransaction();
        Drain();
    }

    // Rule 11 a, b and c: a bad copy of bulk-load.json is refused.
    static void RuleKeys()
    {
        string Bad(Action<JsonNode> edit)
        {
            var node = JsonNode.Parse(Encoding.UTF8.GetString(LoadRules.ShippedBytes()))!;
            edit(node);
            var e = Catch(() => LoadRules.Parse(node.ToJsonString()));
            return Show(e);
        }
        JsonObject ActiveRow(JsonNode n, string section) =>
            n[section]!.AsArray().Select(x => x!.AsObject()).First(o => o["is_active"]!.GetValue<bool>());
        string a = Bad(n => ActiveRow(n, "type_rules")["limits"]!.AsArray()[0]!["stat"] = "min_valu");
        T.Check(a.Contains("min_valu") && a.Contains("does not implement"), $"rule 11a: an unknown limit stat is refused: {a}");
        string a2 = Bad(n => ActiveRow(n, "type_rules")["limits"]!.AsArray()[0]!.AsObject()["mx"] = 1);
        T.Check(a2.Contains("'mx'"), $"rule 11a: an unknown limit key is refused: {a2}");
        string b = Bad(n => ActiveRow(n, "type_rules")["template"] = "NUMERIC({precison},0)");
        T.Check(b.Contains("precison"), $"rule 11b: an unknown type template placeholder is refused: {b}");
        string c = Bad(n => ActiveRow(n, "using_options")["value"] = "{log_dir}");
        T.Check(c.Contains("log_dir"), $"rule 11c: an unknown using_options placeholder is refused: {c}");
        // Active rows only: the same bad row switched off is accepted.
        string off = Bad(n => { var r = ActiveRow(n, "using_options"); r["value"] = "{log_dir}"; r["is_active"] = false; });
        T.Check(off == "OK", $"rule 11: an inactive bad row is not checked: {off}");
        T.Check(Bad(_ => { }) == "OK", "rule 11: the shipped file is accepted");
    }

    // Rule 18: a load that the driver fails after the INSERT ran, in the
    // caller's transaction, makes Commit throw; Rollback works.
    static void CallerTransaction()
    {
        foreach (var (inserted, commitFirst) in new[] { (1, true), (5, true), (1, false), (5, false) })   // MAXERRORS ignored; count above the rows sent
        {
            using var f = new LoadNps();
            f.InsertedOverride = inserted;
            using var c = f.Open();
            var tx = c.BeginTransaction();
            var rows = new List<object?[]> { new object?[] { 1 }, new object?[] { 2 } };
            var e = Catch(() => c.LoadRows("ICX_FU_TX", rows, new SmartWireLoadColumn[] { ("A", "INTEGER") }));
            T.Check(e is SmartWireException, $"rule 18 (inserted {inserted}): the load fails: {Show(e)}");
            if (commitFirst)
            {
                // The failed Commit rolls the server transaction back and ends it.
                var ce = Catch(() => tx.Commit());
                T.Check(ce is SmartWireException { SqlState: "40000" or "25P02" }, $"rule 18 (inserted {inserted}): Commit throws: {Show(ce)}");
            }
            else
            {
                var re = Catch(() => tx.Rollback());
                T.Check(re is null, $"rule 18 (inserted {inserted}): Rollback works: {Show(re)}");
            }
            T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_FU_TX")), "rule 18: nothing stays after the Rollback");
        }
    }

    private static byte[] Rd(Stream ns, int n)
    {
        var b = new byte[n];
        for (int o = 0; o < n;) { int r = ns.Read(b, o, n - o); if (r <= 0) throw new IOException("eof"); o += r; }
        return b;
    }

    private static string ReadQuery(Stream ns)
    {
        Rd(ns, 5);
        var q = new List<byte>();
        for (byte c; (c = Rd(ns, 1)[0]) != 0;) q.Add(c);
        return Encoding.UTF8.GetString(q.ToArray());
    }

    private static byte[] ErrE() => Frame('E', Encoding.UTF8.GetBytes(MaxErrorsText + "\n\0"));

    private static byte[] LateRequest(string path) => Cat(new byte[] { (byte)'l', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 },
        Encoding.UTF8.GetBytes(path + "\0"), new byte[] { 0, 0, 0, 1 });

    /// <summary>One answer: a fake server sends <paramref name="answer"/>
    /// (with a late file request after the cancel flag when
    /// <paramref name="late"/>), then serves one more query.</summary>
    private static void One(string tag, Func<string, byte[]> answer, bool lateRequest, bool cancelFlag, string expect)
    {
        string dir = Directory.CreateTempSubdirectory("dnfu-").FullName;
        // The file exists: a driver that served it would send data, not the error frame.
        File.WriteAllText(Path.Combine(dir, "late.dat"), "1\n2\n");
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        var stray = new List<byte>();
        byte[] errFrame = Array.Empty<byte>();
        string second = "";
        var started = new ManualResetEventSlim();
        var go = new ManualResetEventSlim();
        var task = Task.Run(() =>
        {
            try
            {
                using var client = l.AcceptSocket();
                using var ns = new NetworkStream(client);
                ReadQuery(ns);
                if (cancelFlag) { started.Set(); go.Wait(5000); }
                if (lateRequest)
                {
                    // A late file request: the driver answers with the 12-byte error frame.
                    ns.Write(cancelFlag ? Array.Empty<byte>() : ErrE());
                    ns.Write(LateRequest(Path.Combine(dir, "late.dat")));
                    ns.Flush();
                    Rd(ns, 4);
                    ns.Write(new byte[] { 0, 0, 0, 1, 0, 1, 0, 0 });
                    ns.Flush();
                    errFrame = Rd(ns, 12);
                    ns.Write(Cat(cancelFlag ? ErrE() : Array.Empty<byte>(), Z));
                }
                else ns.Write(Cat(answer(dir), Z));
                ns.Flush();
                second = ReadQuery(ns);
                ns.Write(Cat(Tag("SELECT"), Z));
                ns.Flush();
                ns.ReadTimeout = 700;
                try { int b; while ((b = ns.ReadByte()) >= 0) stray.Add((byte)b); } catch (IOException) { }
            }
            catch (Exception) { /* the client closed */ }
        });
        var tcp = new TcpClient();
        tcp.Connect("127.0.0.1", ((IPEndPoint)l.LocalEndpoint).Port);
        var wp = new WireProtocol();
        var flags = BindingFlags.NonPublic | BindingFlags.Instance;
        typeof(WireProtocol).GetField("_tcp", flags)!.SetValue(wp, tcp);
        typeof(WireProtocol).GetField("_s", flags)!.SetValue(wp, tcp.GetStream());
        string msg = "OK";
        var q = Task.Run(() =>
        {
            try { wp.Query("INSERT INTO T SELECT * FROM EXTERNAL 'f' USING (MAXERRORS 1)"); }
            catch (SmartWireException e) { msg = e.Message; }
        });
        if (cancelFlag)
        {
            started.Wait(5000);
            // The state of a statement after a cancel request (the cancel itself
            // needs a second connection; the flag is what the reader checks).
            typeof(WireProtocol).GetField("_cancelSent", flags)!.SetValue(wp, true);
            go.Set();
        }
        T.Check(q.Wait(8000), $"{tag}: the statement ends");
        T.Check(msg.Contains(expect), $"{tag}: the error is the server text: {msg}");
        T.Check(wp.IsOpen, $"{tag}: the connection stays open");
        string next;
        try { wp.Query("SELECT 1"); next = "OK"; } catch (Exception e) { next = e.Message; }
        T.Check(next == "OK" && second == "SELECT 1", $"{tag}: the next statement runs in step: {next} ({second})");
        if (lateRequest)
            T.Check(errFrame.SequenceEqual(WireProtocol.ExtErrorFrame), $"{tag}: the late file request got the error frame: {Convert.ToHexString(errFrame)}");
        task.Wait(5000);
        T.Check(stray.Count == 0, $"{tag}: no stray byte: {Convert.ToHexString(stray.ToArray())}");
        wp.Dispose();
        l.Stop();
        Directory.Delete(dir, true);
    }

    // Rules 14, 16 and 19: the drain after 'E' reads 'e', 'x' and a late 'l'
    // with their real layouts, through to 'Z'.
    static void Drain()
    {
        One("rule 16 E,e,Z", dir => Cat(ErrE(), ParserAbortB2.LogFrames(dir, "fu_e", 1, "log text\n")), false, false, "maxerrors");
        One("rule 16 E,x(field 7),Z", _ => Cat(ErrE(), Cat(new byte[] { (byte)'x', 0, 0, 0, 0 }, BE(7))), false, false, "maxerrors");
        One("rule 14 E,x,e,Z", dir => Cat(ErrE(), Cat(new byte[] { (byte)'x', 0, 0, 0, 0 }, BE(7)), ParserAbortB2.LogFrames(dir, "fu_xe", 1, "log\n")), false, false, "maxerrors");
        One("rule 19 E,l,Z", _ => Array.Empty<byte>(), true, false, "maxerrors");
        // After a cancel the reader loop gets a late 'l': error frame, not the file.
        One("rule 19 cancelled,l,E,Z", _ => Array.Empty<byte>(), true, true, "maxerrors");
    }
}
