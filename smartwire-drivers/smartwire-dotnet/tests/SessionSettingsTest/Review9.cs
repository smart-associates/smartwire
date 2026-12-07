using System.Diagnostics;
using SmartAssociates.SmartWire;
using static Offline;

// docs/session-settings.md section 9: one test per rule, each written so it
// fails when the guard is removed.
internal static class Review9
{
    static string Site(string name, string rowJson, string mode = "600") =>
        WriteFile(name, "{\"version\":1,\"settings\":[" + rowJson + "]}", mode);

    static string SetRow(string name, string template, string type = "int", string extra = "\"min\":1,\"max\":9", string aliases = "") =>
        $"{{\"rule_order\":300,\"name\":\"{name}\",\"aliases\":[{aliases}],\"apply\":\"set\",\"sql_template\":{System.Text.Json.JsonSerializer.Serialize(template)},"
        + $"\"type\":\"{type}\",{extra},\"is_active\":true,\"status\":\"enabled\",\"reason_excluded\":null}}";

    static string LoadErr(string path) => T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", path))));

    public static void Run(string tmp)
    {
        SiteCatalog(tmp);
        NamesTwice();
        Values();
        Folders();
        WindowsUserFile();
        Cancel();
        Notices();
        Cost(tmp);
        Second(tmp);
    }

    // 9.1
    static void SiteCatalog(string tmp)
    {
        // 9.1.1 trust checks
        var good = Site("s-good.json", SetRow("knob1", "SET KNOB1 TO {value}"));
        T.Check(LoadErr(good) == "OK", "9.1.1 trusted site catalog loads");
        if (!OperatingSystem.IsWindows())
        {
            var ww = Site("s-ww.json", SetRow("knob2", "SET KNOB2 TO {value}"), "666");
            T.Check(LoadErr(ww).Contains("refused site catalog") && LoadErr(ww).Contains("world-writable"), "9.1.1 world-writable site catalog refused: " + LoadErr(ww));
            var lnk = Path.Combine(tmp, "s-link.json");
            File.Delete(lnk); File.CreateSymbolicLink(lnk, good);
            T.Check(LoadErr(lnk).Contains("symbolic link"), "9.1.1 site catalog link refused: " + LoadErr(lnk));
            var real = SessionSettings.StatOwner;
            var other = Site("s-other.json", SetRow("knob3", "SET KNOB3 TO {value}"));
            try
            {
                SessionSettings.StatOwner = _ => (1234, Convert.ToUInt32("644", 8));
                T.Check(LoadErr(other).Contains("owner uid 1234 is not root"), "9.1.1 site catalog not owned by root refused: " + LoadErr(other));
            }
            finally { SessionSettings.StatOwner = real; }
        }
        T.Check(LoadErr(Path.Combine(tmp, "nope.json")).Contains("does not exist"), "9.1.1 missing site catalog is an error");
        T.Check(T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", "rel/site.json")))).Contains("not an absolute path"), "9.1.1 relative site catalog refused");

        // 9.1.2 client rows
        var cl = Site("s-client.json", "{\"rule_order\":300,\"name\":\"my_client\",\"aliases\":[],\"apply\":\"client\",\"type\":\"int\",\"is_active\":true}");
        T.Check(LoadErr(cl).Contains("session setting 'my_client': apply=client is not implemented by this driver"), "9.1.2 unknown client row refused: " + LoadErr(cl));
        var qt = Site("s-qt.json", "{\"rule_order\":70,\"name\":\"query_timeout\",\"aliases\":[],\"apply\":\"client\",\"type\":\"int\",\"min\":0,\"max\":60,\"is_active\":true}");
        T.Check(T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", qt)), new() { ["session.query_timeout"] = "61" })).Contains("maximum"), "9.1.2 site query_timeout client row accepted and applied");

        // 9.1.3 template rules
        int i = 0;
        foreach (var (tpl, why) in new[] {
            ("SET KNOB TO {value}; DROP TABLE t", "must not contain"),
            ("SET KNOB TO {value} -- x", "must not contain"),
            ("SET KNOB TO {value} /* x */", "must not contain"),
            ("SET KNOB TO '{value}'", "must not contain"),
            ("SET KNOB TO {value}, {value}", "exactly once"),
            ("SET KNOB TO 1", "exactly once"),
            ("SELECT {value}", "must start with"),
            ("DROP TABLE t; SET X TO {value}", "must start with") })
        {
            var p = Site($"s-tpl{i++}.json", SetRow("knob", tpl));
            T.Check(LoadErr(p).Contains("sql_template " ) && LoadErr(p).Contains(why), $"9.1.3 template '{tpl}' refused: {LoadErr(p)}");
        }
        T.Check(LoadErr(Site("s-tplok.json", SetRow("knob", "alter session set KNOB to {value}"))) == "OK", "9.1.3 ALTER SESSION SET template accepted");

        // 9.1.4 enum allowed values are plain words (site row)
        var en = Site("s-enum.json", SetRow("knob", "SET KNOB TO {value}", "enum", "\"allowed\":[\"LOW\",\"LOW;DROP\"]"));
        T.Check(LoadErr(en).Contains("'LOW;DROP' is not a plain word"), "9.1.4 enum value not a plain word refused at load: " + LoadErr(en));

        // 9.1.5 collision in the merged catalog
        var col = Site("s-col.json", SetRow("site_tz", "SET X TO {value}", aliases: "\"Time-Zone\""));
        T.Check(LoadErr(col).Contains("'time_zone' is used by both"), "9.1.5 alias collision refused: " + LoadErr(col));
    }

    // 9.2
    static void NamesTwice()
    {
        var u = WriteFile("twice.conf", "[default]\ntimezone = UTC\ntime_zone = Europe/Paris\n");
        var e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_USER_FILE", u))));
        T.Check(e == $"session setting 'time_zone' is given twice in user file '{u}' [default] (as 'timezone' and 'time_zone')", "9.2 alias twice in one section: " + e);
        u = WriteFile("twice2.conf", "[default]\ntimezone = UTC\n[nz.example:5480/SALES]\ntime_zone = Europe/Paris\n");
        var r = R(NoFiles(("SMARTWIRE_SESSION_USER_FILE", u)));
        T.Check(Sql(r, "time_zone") == "SET TIME ZONE 'Europe/Paris'", "9.2 target section replaces [default] across alias, no error");
        u = WriteFile("twosec.conf", "[nz.example:5480/SALES]\ntime_zone = UTC\n[default]\n[NZ.EXAMPLE:5480/sales]\ntime_zone = UTC\n");
        e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_USER_FILE", u))));
        T.Check(e.Contains($"'{u}' line 4: a second section [NZ.EXAMPLE:5480/sales] for the same target as [nz.example:5480/SALES] at line 1"), "9.2 two sections for the target: path and both lines: " + e);
        e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_TIME_ZONE", "UTC"), ("SMARTWIRE_SESSION_TIMEZONE", "UTC"))));
        T.Check(e.Contains("is given twice in the environment"), "9.2 environment twice: " + e);
        e = T.Err(() => R(NoFiles(), new() { ["session.timezone"] = "UTC", ["session.time_zone"] = "UTC" }));
        T.Check(e.Contains("is given twice in the connection string"), "9.2 connection string twice: " + e);
        var c = new SmartWireConnection("Host=127.0.0.1;Port=1;Database=d;Username=u;Session.priority=LOW;session.PRIORITY=HIGH");
        e = T.Err(c.Open);
        T.Check(e.Contains("is given twice in the connection string"), "9.2 same connection string key twice: " + e);
    }

    // 9.3
    static void Values()
    {
        foreach (var (inp, lit) in new[] { ("+5000", "5000"), ("5000.", "5000"), (".5e4", "5000"), ("1500.25", "1.50025e3"), ("1000000.5", "1.0000005e6"),
                                            ("1e15", "1e15"), ("2.5e20", "2.5e20"), ("1.5e20", "1.5e20"), ("999999999999999", "999999999999999") })
            T.Check(Ok("factrel_size_threshold", inp) == lit, $"9.3 number {inp} -> {lit}: {Ok("factrel_size_threshold", inp)}");
        foreach (var bad in new[] { "1e400", "NaN", "e5", ".", "+", "1.2.3", "0x10", " 5 5" })
            T.Check(Lit("factrel_size_threshold", bad).Contains("invalid value"), $"9.3 number bad {bad}: {Lit("factrel_size_threshold", bad)}");
        T.Check(Ok("inlist_threshold", "+7") == "7", "9.3 int with + sign");
        T.Check(Lit("inlist_threshold", "99999999999999999999").Contains("expected a decimal integer"), "9.3 int overflow is the value error");
        T.Check(Ok("time_zone", "europe/warsaw") == "'Europe/Warsaw'", "9.3 timezone case-insensitive, canonical spelling");
        T.Check(Ok("time_zone", "etc/utc") == "'Etc/UTC'", "9.3 Etc/UTC accepted");
        foreach (var bad in new[] { "Etc/GMT+5", "Etc/GMT-3", "UT1", "UCT+2", "gmt0x", "Europe/Warsaw+1", "1Europe" })
            T.Check(Lit("time_zone", bad).Contains("invalid value"), $"9.3 timezone offset form refused {bad}");
    }

    // 9.4
    static void Folders()
    {
        var log = new List<string>();
        SmartWireConnection.DebugLog = log.Add;
        var realWin = SessionSettings.IsWindows;
        try
        {
            SessionSettings.IsWindows = () => false;
            T.Check(SessionSettings.UserFile(k => k == "HOME" ? "" : null) is null, "9.4 empty HOME: no user file");
            T.Check(SessionSettings.UserFile(_ => null) is null, "9.4 missing HOME: no user file");
            T.Check(SessionSettings.UserFile(k => k == "HOME" ? "/home/x" : null) == "/home/x/.smartwire/session.conf", "9.4 HOME set");
            SessionSettings.IsWindows = () => true;
            T.Check(SessionSettings.UserFile(_ => null) is null, "9.4 missing APPDATA: no user file");
            T.Check(SessionSettings.MachineFile(k => k == "ProgramData" ? "" : null) is null, "9.4 empty ProgramData: no machine file");
            T.Check(SessionSettings.UserFile(k => k == "APPDATA" ? "relative" : null) is null, "9.4 relative APPDATA: no user file");
            T.Check(log.Count(l => l.Contains("there is no")) >= 4, "9.4 logged at DEBUG: " + log.Count);
        }
        finally { SessionSettings.IsWindows = realWin; SmartWireConnection.DebugLog = null; }
        T.Check(T.Err(() => SessionSettings.UserFile(k => k == "SMARTWIRE_SESSION_USER_FILE" ? "rel.conf" : null)).Contains("not an absolute path"), "9.4 relative override refused");
    }

    // 9.5
    static void WindowsUserFile()
    {
        const string ME = "S-1-5-21-1-2-3-1001", OTHER = "S-1-5-21-1-2-3-1002", ADM = "S-1-5-32-544", SYS = "S-1-5-18", USERS = "S-1-5-32-545";
        var mine = new[] { (true, ME, 0x1F01FF), (true, SYS, 0x1F01FF), (true, ADM, 0x1F01FF) };
        T.Check(SessionSettings.WindowsAclProblem(ADM, mine, false, ME) is null, "9.5 user file owned by Administrators passes (elevated editor)");
        T.Check(SessionSettings.WindowsAclProblem(SYS, mine, false, ME) is null, "9.5 user file owned by SYSTEM passes");
        T.Check((SessionSettings.WindowsAclProblem(ME, mine.Append((true, USERS, 0x2)), false, ME) ?? "").Contains(USERS), "9.5 user file writable by Users refused");
        T.Check(SessionSettings.WindowsAclProblem(ME, mine.Append((true, OTHER, 0x10000)), false, ME) is not null, "9.5 user file deletable by another user refused");
        T.Check(SessionSettings.WindowsAclProblem(ME, mine.Append((true, USERS, 0x120089)), false, ME) is null, "9.5 read-only ACE for Users passes");
    }

    // 9.6
    static void Cancel()
    {
        // 9.6.3: a slow cancel socket does not hold the statement end
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f, ";Session.query_timeout=1")))
        {
            c.Open();
            f.Script = sql => sql == "slow" ? "HANG" : null;
            c.Wire.CancelSender = (_, _, _) => { f.CancelSeen.Set(); Thread.Sleep(3000); };
            using var cmd = c.CreateCommand();
            cmd.CommandText = "slow";
            var sw = Stopwatch.StartNew();
            var e = T.Err(() => cmd.ExecuteNonQuery());
            sw.Stop();
            T.Check(e.StartsWith("query timeout expired"), "9.6.3 timeout error: " + e);
            // F2 addendum 2 replaces the old 9.6.3 rule ("a slow cancel socket
            // does not hold the statement end"): the statement returns only
            // after the cancel request has ended, so a late cancel cannot hit
            // the next statement. The cancel request has its own 5 s bound.
            T.Check(sw.ElapsedMilliseconds is > 3500 and < 7500, $"9.6.3 statement returns after the slow cancel request ends: {sw.ElapsedMilliseconds} ms");
            T.Check(Protocol_CancelTimeout() == TimeSpan.FromSeconds(5), "9.6.3 cancel connect timeout is 5 s");
        }

        // 9.6.2 and 9.6.4
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f)))
        {
            c.Open();
            f.Script = sql => sql == "slow" ? "HANG" : null;
            using var cmd1 = c.CreateCommand();
            using var cmd2 = c.CreateCommand();
            cmd1.CommandText = "slow";
            long before = c.Wire.NextRunId;
            var t = Task.Run(() => T.Err(() => cmd1.ExecuteNonQuery()));
            Thread.Sleep(300);
            T.Check(!c.Wire.CancelRunning(before - 1), "9.6.2 an old run id cancels nothing");
            cmd2.Cancel();
            Thread.Sleep(300);
            T.Check(f.Cancels.Count == 0, "9.6.4 Cancel() of another command sends nothing");
            cmd1.Cancel();
            var e = t.Result;
            T.Check(f.Cancels.Count == 1 && e.Contains("Query was cancelled."), "9.6.4 Cancel() of the running command cancels it: " + e);
        }

        // 9.6.1 cancel() with no key fails the same way, while it runs
        using (var f = new FakeSessionNps { SendKey = false })
        using (var c = new SmartWireConnection(Cs(f)))
        {
            c.Open();
            f.Script = sql => sql == "slow" ? "HANG" : null;
            using var cmd = c.CreateCommand();
            cmd.CommandText = "slow";
            var t = Task.Run(() => T.Err(() => cmd.ExecuteNonQuery()));
            Thread.Sleep(300);
            var e = T.Err(cmd.Cancel);
            f.CancelSeen.Set();
            t.Wait();
            T.Check(e.Contains("the server sent no cancel key"), "9.6.1 Cancel() without key fails: " + e);
        }
    }

    static TimeSpan Protocol_CancelTimeout() => SmartAssociates.SmartWire.Protocol.WireProtocol.CancelConnectTimeout;

    // 9.7
    static void Notices()
    {
        using var f = new FakeSessionNps();
        using var c = new SmartWireConnection(Cs(f));
        c.Open();
        f.Script = sql => sql == "noisy" ? "NN:150" : null;
        c.Wire.Query("noisy");
        T.Check(c.Wire.LastNotices.Count == 100, "9.7 at most 100 notices: " + c.Wire.LastNotices.Count);
        T.Check(c.Wire.LastNotices[0].EndsWith("n51") && c.Wire.LastNotices[^1].EndsWith("n150"), "9.7 the last 100 are kept");
    }

    // 9.8
    static void Cost(string tmp)
    {
        T.Check(ReferenceEquals(SessionCatalog.Load(_ => null), SessionCatalog.Load(_ => null)), "9.8 shipped catalog once per process");
        var p = Site("s-cost.json", SetRow("knob", "SET KNOB TO {value}"));
        Func<string, string?> env = k => k == "SMARTWIRE_SESSION_CATALOG" ? p : null;
        SessionCatalog.Load(env);
        int n = SessionCatalog.SiteLoads;
        var a = SessionCatalog.Load(env);
        T.Check(SessionCatalog.SiteLoads == n && ReferenceEquals(a, SessionCatalog.Load(env)), "9.8 unchanged site catalog is not reloaded");
        File.WriteAllText(p, "{\"version\":1,\"settings\":[" + SetRow("knob", "SET KNOB TO {value}", extra: "\"min\":1,\"max\":99") + "]}");
        SessionCatalog.Load(env);
        T.Check(SessionCatalog.SiteLoads == n + 1, "9.8 changed size reloads the site catalog");
    }

    // 9.9
    static void Second(string tmp)
    {
        // 9.9.1 trust on every connect, even when the parse is cached
        if (!OperatingSystem.IsWindows())
        {
            var p = Site("s-trust.json", SetRow("knob", "SET KNOB TO {value}"));
            T.Check(LoadErr(p) == "OK", "9.9.1 site catalog loads");
            File.SetUnixFileMode(p, (UnixFileMode)Convert.ToInt32("666", 8));
            T.Check(LoadErr(p).Contains("world-writable"), "9.9.1 chmod 666 after a cached load is refused: " + LoadErr(p));
            var u = WriteFile("trust-user.conf", "[default]\nclient_user_id = a\n");
            var env = NoFiles(("SMARTWIRE_SESSION_USER_FILE", u));
            T.Check(T.Err(() => R(env)) == "OK", "9.9.1 user file loads");
            File.SetUnixFileMode(u, (UnixFileMode)Convert.ToInt32("666", 8));
            T.Check(T.Err(() => R(env)).Contains("world-writable"), "9.9.1 user file chmod 666 refused on the next connect");
        }

        // 9.9.2 long numbers
        T.Check(Lit("inlist_threshold", new string('1', 65)).Contains("longer than 64 characters"), "9.9.2 65-char int refused before parse");
        T.Check(Lit("factrel_size_threshold", "1" + new string('0', 64)).Contains("longer than 64 characters"), "9.9.2 65-char number refused before parse");
        T.Check(Ok("inlist_threshold", new string('0', 63) + "7") == "7", "9.9.2 64-char int is parsed");

        // 9.9.5 number literal
        foreach (var (d, want) in new[] { (1e15, "1e15"), (1.5e20, "1.5e20"), (1e-7, "1e-7"), (2.5e-10, "2.5e-10"),
                                          (-1.5e20, "-1.5e20"), (0.5, "5e-1"), (123.456, "1.23456e2"), (42.0, "42"), (-7.0, "-7") })
            T.Check(SessionSettings.NumberLiteral(d) == want, $"9.9.5 literal {d} -> {want}: {SessionSettings.NumberLiteral(d)}");

        // 9.9.6 site row replaces a shipped row by normalised name
        var off = Site("s-norm.json", "{\"rule_order\":40,\"name\":\"Client-User-ID\",\"aliases\":[],\"apply\":\"set\",\"sql_template\":\"SET CLIENT_USER_ID TO {value}\",\"type\":\"string\",\"is_active\":false,\"reason_excluded\":\"site: off\"}");
        var e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", off)), new() { ["session.client_user_id"] = "a" }));
        T.Check(e.Contains("is not enabled: site: off"), "9.9.6 normalised site name replaces the shipped row: " + e);

        // 9.9.3 a failed cancel: driver error class from Cancel(), WARNING and no timeout report from the timer
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f)))
        {
            c.Open();
            f.Script = sql => sql == "slow" ? "HANG" : null;
            var closed = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
            closed.Start();
            int deadPort = ((System.Net.IPEndPoint)closed.LocalEndpoint).Port;
            closed.Stop();
            c.Wire.Port = deadPort; // real sender, refused connect
            c.Wire.Peer = new System.Net.IPEndPoint(System.Net.IPAddress.Loopback, deadPort); // the cancel dials the peer address
            using var cmd = c.CreateCommand();
            cmd.CommandText = "slow";
            var t = Task.Run(() => T.Err(() => cmd.ExecuteNonQuery()));
            Thread.Sleep(300);
            string ce;
            try { cmd.Cancel(); ce = "no error"; }
            catch (SmartWireException x) { ce = "SW: " + x.Message; }
            catch (Exception x) { ce = "RAW " + x.GetType().Name; }
            f.CancelSeen.Set();
            t.Wait();
            T.Check(ce.StartsWith("SW: cancel: cannot send the cancel request"), "9.9.3 Cancel() connect failure is a SmartWireException: " + ce);
        }
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f, ";Session.query_timeout=1")))
        {
            c.Open();
            f.Script = sql => sql == "slow" ? "HANG" : null;
            c.Wire.CancelSender = (_, _, _) => throw new AggregateException(new System.Net.Sockets.SocketException(111));
            var oldErr = Console.Error; var err = new StringWriter(); Console.SetError(err);
            string e2;
            try
            {
                using var cmd = c.CreateCommand();
                cmd.CommandText = "slow";
                var rel = Task.Run(() => { Thread.Sleep(1800); f.CancelSeen.Set(); });
                e2 = T.Err(() => cmd.ExecuteNonQuery());
                rel.Wait();
            }
            finally { Console.SetError(oldErr); }
            T.Check(err.ToString().Contains("WARNING - the query timeout expired but the cancel could not be sent"), "9.9.3 timer cancel failure logs a WARNING with the cause: " + err);
            T.Check(!e2.Contains("timeout") && e2.Contains("Query was cancelled."), "9.9.3 the later error is not reported as a timeout: " + e2);
        }

        // 9.9.4 Cancel() with nothing running and no key does nothing
        using (var f = new FakeSessionNps { SendKey = false })
        using (var c = new SmartWireConnection(Cs(f)))
        {
            c.Open();
            using var cmd = c.CreateCommand();
            T.Check(T.Err(cmd.Cancel) == "OK", "9.9.4 Cancel() with nothing running and no key returns");
        }
    }
}
