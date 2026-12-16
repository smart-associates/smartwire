// #102 session settings: offline tests for every item of
// docs/session-settings.md section 8, plus live tests that run only when
// SMARTWIRE_LIVE_HOSTS is set (comma-separated appliance host names; user
// from SMARTWIRE_LIVE_USER, database from SMARTWIRE_LIVE_DATABASE, default
// SYSTEM; the ambient Kerberos ticket or SMARTWIRE_LIVE_PASSWORD).
// Plain console program, no test framework (see tests/AuthSecurityTest).
using System.Diagnostics;
using System.Text;
using System.Text.RegularExpressions;
using SmartAssociates.SmartWire;
// The CI loop reads this line to prove which runtime ran the test (SW_TEST_TFM).
Console.WriteLine("runtime: " + System.Runtime.InteropServices.RuntimeInformation.FrameworkDescription);

// The file tests write their own "machine" files, which only root owns when
// the suite runs as root. When it runs as a normal user (CI), a file that
// this user owns reads as root-owned, so the machine-file rule (owner root)
// is exercised the same way. Tests that fake the owner replace StatOwner
// themselves; the real owner read is checked with T.RealStat.
T.RealStat = SessionSettings.StatOwner;
if (OperatingSystem.IsLinux() || OperatingSystem.IsMacOS())
{
    uint me = SessionSettings.CurrentUid();
    if (me != 0)
    {
        var realStat = T.RealStat;
        SessionSettings.StatOwner = fs => { var r = realStat(fs); return (r.Uid == me ? 0u : r.Uid, r.Mode); };
    }
}

Offline.Run();
Console.WriteLine($"SessionSettingsTest offline: {T.Checks} checks, {T.Failures} failures");
int offlineFailures = T.Failures;

string live = Environment.GetEnvironmentVariable("SMARTWIRE_LIVE_HOSTS") ?? "";
if (live.Length == 0)
    Console.WriteLine("SessionSettingsTest live: NOT RUN (SMARTWIRE_LIVE_HOSTS is not set)");
else
{
    foreach (var h in live.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        Live.Run(h);
    Console.WriteLine($"SessionSettingsTest live: {T.Checks} checks in total, {T.Failures - offlineFailures} live failures");
}
return T.Failures == 0 ? 0 : 1;

internal static class T
{
    public static int Failures, Checks;
    public static Func<FileStream, (uint Uid, uint Mode)> RealStat = null!;
    public static void Check(bool cond, string msg)
    {
        Checks++;
        if (!cond) { Failures++; Console.Error.WriteLine($"FAILED: {msg}"); }
    }
    public static string Err(Action a)
    {
        try { a(); return "OK"; }
        catch (SmartWireException e) { return e.Message; }
        catch (Exception e) { return $"BAD {e.GetType().Name}: {e.Message}"; }
    }
}

internal static class Offline
{
    static readonly string Tmp = Path.Combine(Path.GetTempPath(), "sw102-" + Environment.ProcessId);

    internal static Func<string, string?> Env(Dictionary<string, string> d)
    {
        SessionSettings.EnvNames = () => d.Keys;
        return k => d.TryGetValue(k, out var v) ? v : null;
    }

    internal static string WriteFile(string name, string text, string mode = "600")
    {
        Directory.CreateDirectory(Tmp);
        var p = Path.Combine(Tmp, name);
        File.WriteAllText(p, text);
        if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(p, (UnixFileMode)Convert.ToInt32(mode, 8));
        return p;
    }

    internal static ResolvedSession R(Dictionary<string, string> env, Dictionary<string, string>? conn = null,
                             string host = "nz.example", int port = 5480, string db = "SALES")
        => SessionSettings.Resolve(host, port, db, conn ?? new(), Env(env));

    internal static Dictionary<string, string> NoFiles(params (string, string)[] extra)
    {
        var d = new Dictionary<string, string> { ["SMARTWIRE_SESSION_MACHINE_FILE"] = "", ["SMARTWIRE_SESSION_USER_FILE"] = "" };
        foreach (var (k, v) in extra) d[k] = v;
        return d;
    }

    internal static string? Sql(ResolvedSession r, string name) =>
        r.SetRows.FirstOrDefault(v => v.Row.Name == name)?.Sql;

    internal static SessionRow Row(string name) =>
        SessionCatalog.Load(_ => null).Lookup(name, "test");

    // Security review of #102: the Windows owner/ACL decision (pure function).
    static void WindowsAcl()
    {
        const string SYS = "S-1-5-18", ADM = "S-1-5-32-544", USERS = "S-1-5-32-545",
                     AUTH = "S-1-5-11", ME = "S-1-5-21-1-2-3-1001", OTHER = "S-1-5-21-1-2-3-1002";
        const int RX = 0x1200a9, FULL = 0x1f01ff, ADDFILE = 0x2, ADDSUB = 0x4;
        var locked = new[] { (true, SYS, FULL), (true, ADM, FULL), (true, USERS, RX) };
        T.Check(SessionSettings.WindowsAclProblem(SYS, locked, true, ME) is null, "win: locked machine file passes");
        T.Check(SessionSettings.WindowsAclProblem(ME, locked, true, ME) is not null, "win: machine file owned by a user is refused");
        // the measured C:\ProgramData inheritance: Users (CI)(WD,AD,WEA,WA)
        var progdata = new[] { (true, SYS, FULL), (true, ADM, FULL), (true, USERS, RX), (true, USERS, ADDFILE | ADDSUB | 0x10 | 0x100) };
        T.Check((SessionSettings.WindowsAclProblem(SYS, progdata, true, ME) ?? "").Contains(USERS), "win: Users write (ProgramData default) is refused");
        T.Check(SessionSettings.WindowsAclProblem(SYS, new[] { (true, AUTH, 0x10000) }, true, ME) is not null, "win: Authenticated Users DELETE is refused");
        T.Check(SessionSettings.WindowsAclProblem(SYS, new[] { (true, OTHER, 0x40000) }, true, ME) is not null, "win: WRITE_DAC is refused");
        T.Check(SessionSettings.WindowsAclProblem(SYS, new[] { (true, OTHER, 0x10000000) }, true, ME) is not null, "win: GENERIC_ALL is refused");
        T.Check(SessionSettings.WindowsAclProblem(SYS, new[] { (false, USERS, FULL) }, true, ME) is null, "win: a Deny ACE grants nothing");
        T.Check(SessionSettings.WindowsAclProblem(null, locked, true, ME) is not null, "win: unreadable owner is refused");
        T.Check(SessionSettings.WindowsAclProblem(ME, locked, false, ME) is null, "win: user file owned by me passes");
        T.Check(SessionSettings.WindowsAclProblem(OTHER, locked, false, ME) is not null, "win: user file owned by another user is refused");
        T.Check(SessionSettings.WindowsAclProblem(ME, locked, false, null) is not null, "win: user file with unknown current user is refused");
    }

    public static void Run()
    {
        WindowsAcl();
        CatalogCopy();
        Names();
        Precedence();
        Types();
        UnknownAndInactive();
        Quoting();
        SiteCatalog();
        Files();
        FakeServer();
        Review9.Run(Tmp);
        try { Directory.Delete(Tmp, true); } catch { }
    }

    static string FindSource()
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            var p = Path.Combine(d.FullName, "smartwire-drivers", "session-settings.json");
            if (File.Exists(p)) return p;
            p = Path.Combine(d.FullName, "session-settings.json");
            if (File.Exists(p) && d.Name == "smartwire-drivers") return p;
        }
        throw new FileNotFoundException("smartwire-drivers/session-settings.json not found above " + AppContext.BaseDirectory);
    }

    // section 8: a catalog copy equal to the source
    static void CatalogCopy()
    {
        var src = File.ReadAllBytes(FindSource());
        T.Check(SessionCatalog.ShippedBytes().AsSpan().SequenceEqual(src), "embedded catalog is byte-equal to smartwire-drivers/session-settings.json");
        var copy = Path.Combine(Path.GetDirectoryName(FindSource())!, "smartwire-dotnet", "src", "SmartAssociates.SmartWire", "session-settings.json");
        T.Check(File.ReadAllBytes(copy).AsSpan().SequenceEqual(src), "src copy is byte-equal to the source catalog");
        int rows = SessionCatalog.Load(_ => null).Rows.Count();
        T.Check(rows == 28, $"catalog has 28 rows, got {rows}");
    }

    static void Names()
    {
        T.Check(SessionCatalog.Normalise("  Time-Zone ") == "time_zone", "normalise trim, lower, '-'");
        T.Check(SessionCatalog.Normalise("Client.Application Name") == "client_application_name", "normalise '.' and space");
        var cat = SessionCatalog.Load(_ => null);
        T.Check(cat.Lookup("TimeZone", "t").Name == "time_zone", "alias matches after normalisation");
        T.Check(cat.Lookup("Application-Name", "t").Name == "client_application_name", "alias with '-' matches");
        T.Check(cat.Lookup("STATEMENT.TIMEOUT", "t").Name == "query_timeout", "alias with '.' matches");
    }

    // section 8: machine < user < environment < connection; section wins over [default]
    static void Precedence()
    {
        var m = WriteFile("machine.conf", "[default]\ntime_zone = Europe/Warsaw\nclient_user_id = m\ninlist_threshold = 10\n[nz.example:5480/sales]\ninlist_threshold = 11\n");
        var u = WriteFile("user.conf", "# user\n[default]\ntime_zone = Europe/Paris\nclient_user_id = u\n");
        var env = new Dictionary<string, string> { ["SMARTWIRE_SESSION_MACHINE_FILE"] = m, ["SMARTWIRE_SESSION_USER_FILE"] = u };
        var r = R(env);
        T.Check(Sql(r, "time_zone") == "SET TIME ZONE 'Europe/Paris'", "user file beats machine file: " + Sql(r, "time_zone"));
        T.Check(Sql(r, "inlist_threshold") == "SET INLIST_THRESHOLD TO 11", "target section beats [default]: " + Sql(r, "inlist_threshold"));
        T.Check(Sql(R(env, db: "OTHER"), "inlist_threshold") == "SET INLIST_THRESHOLD TO 10", "another target gets [default]");
        T.Check(Sql(R(env, port: 5481), "inlist_threshold") == "SET INLIST_THRESHOLD TO 10", "another port gets [default]");
        T.Check(Sql(R(env, host: "NZ.EXAMPLE", db: "Sales"), "inlist_threshold") == "SET INLIST_THRESHOLD TO 11", "section match is case-insensitive");
        env["SMARTWIRE_SESSION_TIME_ZONE"] = "America/New_York";
        env["SMARTWIRE_SESSION_client-user-id"] = "e";
        r = R(env);
        T.Check(Sql(r, "time_zone") == "SET TIME ZONE 'America/New_York'", "environment beats user file");
        T.Check(Sql(r, "client_user_id") == "SET CLIENT_USER_ID TO 'e'", "environment name is normalised");
        r = R(env, new() { ["session.timezone"] = "Asia/Tokyo" });
        T.Check(Sql(r, "time_zone") == "SET TIME ZONE 'Asia/Tokyo'", "connection string (alias) beats environment");
        T.Check(r.SetRows.Select(v => v.Row.RuleOrder).SequenceEqual(r.SetRows.Select(v => v.Row.RuleOrder).OrderBy(x => x)), "rows are in rule_order");
        T.Check(r.SetRows.First(v => v.Row.Name == "time_zone").Source.Contains("connection string"), "source is recorded");
        T.Check(R(NoFiles()).SetRows.Count == 0, "no setting gives no statement");
        r = R(NoFiles(("SMARTWIRE_SESSION_QUERY_TIMEOUT", "5")), new() { ["session.statement_timeout"] = "7" });
        T.Check(r.QueryTimeout == 7 && r.SetRows.Count == 0, "query_timeout is client side, connection beats environment");
    }

    internal static string Lit(string name, string v) => T.Err(() => Result = SessionSettings.Literal(Row(name), v, "test"));
    static string Result = "";
    internal static string Ok(string name, string v) => Lit(name, v) == "OK" ? Result : "ERR " + Lit(name, v);

    // section 8: every type, good values, bad values and limits
    static void Types()
    {
        foreach (var t in new[] { "true", "ON", "1", "Yes" }) T.Check(Ok("serializable", t) == "TRUE", $"bool {t}");
        foreach (var t in new[] { "false", "Off", "0", "NO" }) T.Check(Ok("serializable", t) == "FALSE", $"bool {t}");
        foreach (var t in new[] { "2", "t", "", "truee" }) T.Check(Lit("serializable", t).Contains("invalid value"), $"bool bad {t}");

        T.Check(Ok("inlist_threshold", "2") == "2", "int at min");
        T.Check(Ok("inlist_threshold", "2147483647") == "2147483647", "int at max");
        foreach (var t in new[] { "1", "2147483648", "-5", "1.5", "abc", "", "0x10", "1e3", "9999999999999999999999" })
            T.Check(Lit("inlist_threshold", t).Contains("invalid value"), $"int bad {t}: {Lit("inlist_threshold", t)}");
        T.Check(Ok("query_timeout", "0") == "0" && Ok("query_timeout", "2147483") == "2147483", "query_timeout limits");
        T.Check(Lit("query_timeout", "2147484").Contains("maximum"), "query_timeout above max");

        T.Check(Ok("factrel_size_threshold", "1000") == "1000", "number at min");
        T.Check(Ok("factrel_size_threshold", "1.5e8") == "150000000", "number exponent");
        foreach (var t in new[] { "999.9", "NaN", "Infinity", "1e400", "abc", "1,000" })
            T.Check(Lit("factrel_size_threshold", t).Contains("invalid value"), $"number bad {t}");

        T.Check(Ok("priority", "low") == "LOW", "enum case-insensitive, upper case out");
        T.Check(Ok("priority", "Critical") == "CRITICAL", "enum CRITICAL");
        foreach (var t in new[] { "medium", "LOW;", "" }) T.Check(Lit("priority", t).Contains("invalid value"), $"enum bad {t}");

        T.Check(Ok("client_user_id", new string('a', 512)) == "'" + new string('a', 512) + "'", "string at max_length");
        T.Check(Lit("client_user_id", new string('a', 513)).Contains("longer than 512"), "string above max_length");
        foreach (var t in new[] { "café", "a\tb", "a\nb", "a\0b" }) T.Check(Lit("client_user_id", t).Contains("printable ASCII"), $"string bad {t.Replace("\0", "\\0")}");
        T.Check(Ok("client_user_id", "") == "''", "empty string");

        T.Check(Ok("time_zone", "Europe/Warsaw") == "'Europe/Warsaw'", "timezone IANA");
        T.Check(Ok("time_zone", "utc") == "'UTC'", "timezone UTC");
        T.Check(Ok("time_zone", "America/Argentina/Buenos_Aires") == "'America/Argentina/Buenos_Aires'", "timezone 3 parts");
        foreach (var t in new[] { "+05:30", "-03:00", "UTC+5", "GMT+1", "5", "Mars/Olympus", "Pacific Standard Time", "Europe/Warsaw'", "posix/Europe/Warsaw", "../etc/passwd", "" })
            T.Check(Lit("time_zone", t).Contains("invalid value"), $"timezone bad {t}: {Lit("time_zone", t)}");
    }

    // section 8: an unknown name and an inactive row each give the error with its reason
    static void UnknownAndInactive()
    {
        var e = T.Err(() => R(NoFiles(), new() { ["session.no_such"] = "1" }));
        T.Check(e == "unknown session setting 'no_such' (from connection string key session.no_such)", "unknown: " + e);
        e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_DATESTYLE", "ISO"))));
        T.Check(e.StartsWith("session setting 'DATESTYLE' is not enabled: The drivers parse date") && e.EndsWith("(from environment variable SMARTWIRE_SESSION_DATESTYLE)"), "inactive: " + e);
        e = T.Err(() => R(NoFiles(), new() { ["session.enable_hashagg"] = "true" }));
        T.Check(e.Contains("is not enabled: Not recognized by NPS"), "rejected row: " + e);
    }

    // section 8: quoting
    static void Quoting()
    {
        const string evil = "x'; DROP TABLE t; --";
        var r = R(NoFiles(), new() { ["session.client_application_name"] = evil });
        var sql = Sql(r, "client_application_name")!;
        T.Check(sql == "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'", "one literal: " + sql);
        string outside = Regex.Replace(sql, "'(?:[^']|'')*'", "<lit>");
        T.Check(outside == "SET CLIENT_APPLICATION_NAME TO <lit>" && !outside.Contains("DROP"), "DROP is never outside the literal: " + outside);
        T.Check(T.Err(() => R(NoFiles(), new() { ["session.priority"] = "LOW; DROP TABLE t" })).Contains("invalid value"), "enum refuses injection");
        T.Check(T.Err(() => R(NoFiles(), new() { ["session.inlist_threshold"] = "5; DROP TABLE t" })).Contains("invalid value"), "int refuses injection");
    }

    // section 8: site catalog switches a row off and adds a row, with no code change
    static void SiteCatalog()
    {
        var shipped = File.ReadAllText(FindSource());
        var off = WriteFile("site-off.json", """
            {"version":1,"settings":[{"rule_order":40,"name":"client_user_id","aliases":[],"apply":"set",
             "sql_template":"SET CLIENT_USER_ID TO {value}","show":"CLIENT_USER_ID","type":"string","max_length":512,
             "is_active":false,"status":"disabled","reason_excluded":"site policy: no user ids"}]}
            """);
        var e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", off)), new() { ["session.client_user_id"] = "a" }));
        T.Check(e.Contains("'client_user_id' is not enabled: site policy: no user ids"), "site row switches a row off: " + e);
        T.Check(T.Err(() => R(NoFiles(), new() { ["session.client_user_id"] = "a" })) == "OK", "without the site file the row is on");

        var add = WriteFile("site-add.json", """
            {"version":1,"settings":[{"rule_order":300,"name":"site_knob","aliases":["knob"],"apply":"set",
             "sql_template":"SET SITE_KNOB TO {value}","show":"SITE_KNOB","type":"int","min":1,"max":9,
             "is_active":true,"status":"enabled","reason_excluded":null}]}
            """);
        var r = R(NoFiles(("SMARTWIRE_SESSION_CATALOG", add)), new() { ["session.knob"] = "3", ["session.time_zone"] = "UTC" });
        T.Check(Sql(r, "site_knob") == "SET SITE_KNOB TO 3", "site row adds a setting");
        T.Check(r.SetRows.Last().Row.Name == "site_knob", "site row runs in its rule_order");
        T.Check(T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", add)), new() { ["session.knob"] = "10" })).Contains("maximum"), "site row limits apply");

        e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", Path.Combine(Tmp, "missing.json")))));
        T.Check(e.Contains("cannot read the site catalog"), "missing site catalog is an error: " + e);
        e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", WriteFile("bad.json", "{\"settings\":[{]}")))));
        T.Check(e.Contains("malformed site catalog"), "malformed site catalog is an error: " + e);
        e = T.Err(() => R(NoFiles(("SMARTWIRE_SESSION_CATALOG", WriteFile("bad2.json", "{\"settings\":[{\"rule_order\":1,\"name\":\"x\",\"apply\":\"maybe\",\"type\":\"int\",\"is_active\":true}]}")))));
        T.Check(e.Contains("apply 'maybe'"), "bad apply is an error: " + e);
    }

    static void Files()
    {
        var env = NoFiles();
        env["SMARTWIRE_SESSION_USER_FILE"] = Path.Combine(Tmp, "nope.conf");
        T.Check(T.Err(() => R(env)) == "OK", "missing file is not an error");
        foreach (var (text, want) in new[]
        {
            ("[default]\ntime_zone Europe/Warsaw\n", "line 2: expected 'name = value'"),
            ("time_zone = UTC\n", "line 1: a setting must be inside"),
            ("[default\n", "line 1: section header"),
            ("[nzhost]\n", "line 1: section [nzhost] is not"),
            ("; c\n[default]\nbogus = 1\n", "unknown session setting 'bogus' (from user file"),
            ("[default]\ninlist_threshold = 1\n", "line 2 [default])"),
        })
        {
            env["SMARTWIRE_SESSION_USER_FILE"] = WriteFile("u.conf", text);
            var e = T.Err(() => R(env));
            T.Check(e.Contains(want) && e.Contains(Path.Combine(Tmp, "u.conf")), $"file error '{want}': {e}");
        }
        File.WriteAllBytes(Path.Combine(Tmp, "u.conf"), new byte[] { (byte)'[', 0xFF, (byte)']' });
        T.Check(T.Err(() => R(env)).Contains("cannot read user file"), "undecodable file is an error");

        if (OperatingSystem.IsWindows()) return;
        env["SMARTWIRE_SESSION_USER_FILE"] = WriteFile("u.conf", "[default]\nclient_user_id = a\n", "666");
        T.Check(T.Err(() => R(env)).Contains("is group-writable or world-writable"), "world-writable user file refused");
        env["SMARTWIRE_SESSION_USER_FILE"] = WriteFile("u.conf", "[default]\nclient_user_id = a\n", "620");
        T.Check(T.Err(() => R(env)).Contains("group-writable"), "group-writable user file refused");
        env["SMARTWIRE_SESSION_USER_FILE"] = "";
        env["SMARTWIRE_SESSION_MACHINE_FILE"] = WriteFile("m.conf", "[default]\nclient_user_id = a\n", "666");
        T.Check(T.Err(() => R(env)).Contains("refused machine file"), "world-writable machine file refused");

        var path = WriteFile("m.conf", "[default]\nclient_user_id = a\n", "644");
        uint uid;
        using (var fs = File.OpenRead(path)) uid = T.RealStat(fs).Uid;
        T.Check(uid == SessionSettings.CurrentUid(), "statx reads the owner of a file we created");

        // security review: links are refused for the file and its directory
        var good = WriteFile("good.conf", "[default]\nclient_user_id = a\n", "600");
        var lnk = Path.Combine(Tmp, "link.conf");
        File.Delete(lnk); File.CreateSymbolicLink(lnk, good);
        var dangling = Path.Combine(Tmp, "dangling.conf");
        File.Delete(dangling); File.CreateSymbolicLink(dangling, Path.Combine(Tmp, "nothing-here.conf"));
        var realDir = Path.Combine(Tmp, "realdir"); Directory.CreateDirectory(realDir);
        File.Copy(good, Path.Combine(realDir, "s.conf"), true);
        var lnkDir = Path.Combine(Tmp, "linkdir");
        if (Directory.Exists(lnkDir)) Directory.Delete(lnkDir); Directory.CreateSymbolicLink(lnkDir, realDir);
        foreach (var (p, what, machineFile) in new[] {
            (lnk, "the file is a symbolic link", false), (lnk, "the file is a symbolic link", true),
            (dangling, "the file is a symbolic link", false),
            (Path.Combine(lnkDir, "s.conf"), "its directory '" + lnkDir + "' is a symbolic link", false) })
        {
            var e2 = new Dictionary<string, string>(NoFiles()) { [machineFile ? "SMARTWIRE_SESSION_MACHINE_FILE" : "SMARTWIRE_SESSION_USER_FILE"] = p };
            var msg = T.Err(() => R(e2));
            T.Check(msg.Contains(what), $"link refused ({p}): {msg}");
        }
        var e3 = new Dictionary<string, string>(NoFiles()) { ["SMARTWIRE_SESSION_USER_FILE"] = Path.Combine(realDir, "s.conf") };
        T.Check(Sql(R(e3), "client_user_id") == "SET CLIENT_USER_ID TO 'a'", "a plain file in a plain directory is read from the one handle");
        var real = SessionSettings.StatOwner;
        try
        {
            SessionSettings.StatOwner = _ => (1234, Convert.ToUInt32("644", 8));
            var e = T.Err(() => R(env));
            T.Check(e.Contains("owner uid 1234 is not root"), "machine file not owned by root refused: " + e);
            env["SMARTWIRE_SESSION_MACHINE_FILE"] = "";
            env["SMARTWIRE_SESSION_USER_FILE"] = path;
            e = T.Err(() => R(env));
            T.Check(e.Contains("owner uid 1234 is not the current user"), "user file of another user refused: " + e);
            SessionSettings.StatOwner = _ => (0, Convert.ToUInt32("644", 8));
            SessionSettings.CurrentUid = () => 1000;
            T.Check(T.Err(() => R(env)) == "OK", "9.5 user file owned by root is accepted for a non-root user");
            SessionSettings.StatOwner = _ => (1000, Convert.ToUInt32("644", 8));
            T.Check(T.Err(() => R(env)) == "OK", "user file owned by the current user is accepted");
            SessionSettings.StatOwner = _ => (1001, Convert.ToUInt32("644", 8));
            T.Check(T.Err(() => R(env)).Contains("owner uid 1001 is not the current user (1000) or root (0)"), "9.5 user file of uid 1001 refused for uid 1000");
        }
        finally
        {
            SessionSettings.StatOwner = real;
            SessionSettings.CurrentUid = () => uid;
        }
    }

    internal static string Cs(FakeSessionNps f, string extra = "") =>
        $"Host=127.0.0.1;Port={f.Port};Database=SALES;Username=u;Password=p{extra}";

    static void FakeServer()
    {
        // The connection reads the real process environment.
        SessionSettings.EnvNames = () => Environment.GetEnvironmentVariables().Keys.Cast<string>();
        Environment.SetEnvironmentVariable("SMARTWIRE_SESSION_MACHINE_FILE", "");
        Environment.SetEnvironmentVariable("SMARTWIRE_SESSION_USER_FILE", "");

        // no setting: no extra round trip
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f)))
        {
            c.Open();
            // #155: Open also reads version() once (ServerVersion cache).
            // #1024: SET CLIENT_VERSION is the first statement of the session.
            T.Check(f.SqlSeen().SequenceEqual(new[] { "SET CLIENT_VERSION = 'Release 12.0.5.0'", "set nz_encoding to 'utf8'", "set DateStyle to 'ISO'", "SELECT version()" }),
                "no setting: only the three bootstrap statements and version(): " + string.Join(" | ", f.SqlSeen()));
        }

        // applied in rule_order after login, with a debug line each
        var log = new List<string>();
        SmartWireConnection.DebugLog = log.Add;
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f, ";Session.priority=low;Session.Time-Zone=Europe/Warsaw;Session.serializable=on")))
        {
            Environment.SetEnvironmentVariable("SMARTWIRE_SESSION_CLIENT_USER_ID", "envuser");
            c.Open();
            Environment.SetEnvironmentVariable("SMARTWIRE_SESSION_CLIENT_USER_ID", null);
            var got = f.SqlSeen().Skip(3).Where(x => x != "SELECT version()").ToList();
            var want = new[] { "SET TIME ZONE 'Europe/Warsaw'", "SET CLIENT_USER_ID TO 'envuser'", "ALTER SESSION SET PRIORITY TO LOW", "SET SERIALIZABLE TO TRUE" };
            T.Check(got.SequenceEqual(want), "applied in rule_order: " + string.Join(" | ", got));
            T.Check(log.Count == 4 && log[1].Contains("environment variable SMARTWIRE_SESSION_CLIENT_USER_ID"), "debug log has source: " + string.Join(" | ", log));
        }
        SmartWireConnection.DebugLog = null;

        // a config error opens no socket
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f, ";Session.priority=medium")))
        {
            var e = T.Err(c.Open);
            // Review of PR #279: a connection string value is never shown.
            T.Check(e.Contains("invalid value") && !e.Contains("medium") && f.SqlSeen().Count == 0, "bad value fails before connect: " + e);
        }

        // section 8: a failed SET fails the connection and closes the socket
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f, ";Session.priority=HIGH;Session.serializable=1")))
        {
            f.Script = sql => sql.Contains("PRIORITY") ? "E:ERROR:  request exceeds maximum priority limit" : null;
            var e = T.Err(c.Open);
            T.Check(e.StartsWith("session setting 'priority' failed: ERROR:  request exceeds maximum priority limit (from connection string key session.priority)"), "failed SET: " + e);
            T.Check(c.State == System.Data.ConnectionState.Closed, "connection state is Closed");
            T.Check(f.SessionClosed.Wait(3000), "the server sees the socket closed");
            T.Check(!f.SqlSeen().Any(s => s.Contains("SERIALIZABLE")), "nothing runs after the failed SET");
        }

        // section 7: timeout cancel
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f, ";Session.query_timeout=1")))
        {
            c.Open();
            f.Script = sql => sql == "slow" ? "HANG" : null;
            using var cmd = c.CreateCommand();
            T.Check(cmd.CommandTimeout == 1, "CommandTimeout default is the session query_timeout");
            T.Check(new SmartWireCommand().CommandTimeout == 0, "CommandTimeout default with no connection is 0");
            cmd.CommandText = "slow";
            var sw = Stopwatch.StartNew();
            var e = T.Err(() => cmd.ExecuteNonQuery());
            sw.Stop();
            T.Check(e.StartsWith("query timeout expired: the statement ran longer than 1 s (session query_timeout from connection string key session.query_timeout)") && e.Contains("Query was cancelled."), "timeout error: " + e);
            T.Check(sw.ElapsedMilliseconds >= 900 && sw.ElapsedMilliseconds < 5000, $"timeout after about 1 s: {sw.ElapsedMilliseconds} ms");
            var pkt = f.Cancels.Single();
            T.Check(pkt.SequenceEqual(FakeSessionNps.Cat(FakeSessionNps.I32(16), FakeSessionNps.I32(80877102), FakeSessionNps.I32(FakeSessionNps.Pid), FakeSessionNps.I32(FakeSessionNps.Key))), "CancelRequest is len 16, code 80877102, pid, key");
            cmd.CommandText = "select 1";
            T.Check(T.Err(() => cmd.ExecuteNonQuery()) == "OK", "connection usable after the timeout");

            // the timer must not cancel a later statement
            f.CancelSeen.Reset();
            cmd.CommandTimeout = 1;
            cmd.CommandText = "fast";
            cmd.ExecuteNonQuery();
            Thread.Sleep(1500);
            T.Check(f.Cancels.Count == 1, "no cancel after the statement completed");

            // Cancel() with nothing running sends nothing
            cmd.Cancel();
            Thread.Sleep(200);
            T.Check(f.Cancels.Count == 1, "Cancel() with no running statement sends nothing");
            // #188, measured on NPS 7.2: a cancelled CALL ends with "Current
            // transaction block is aborted"; that is the timeout too.
            f.CancelSeen.Reset();
            f.Script = sql => sql == "slowcall" ? "HANGABORT" : null;
            cmd.CommandText = "slowcall";
            var ea = T.Err(() => cmd.ExecuteNonQuery());
            T.Check(ea.StartsWith("query timeout expired: the statement ran longer than 1 s") && ea.Contains("Current transaction block is aborted"), "#188 the aborted-block answer to a cancel is a timeout: " + ea);
            f.Script = sql => sql == "slow" ? "HANG" : null;

            // explicit CommandTimeout = 0 replaces the session value; Cancel() from another thread
            cmd.CommandTimeout = 0;
            cmd.CommandText = "slow";
            var bg = Task.Run(() => { Thread.Sleep(300); cmd.Cancel(); });
            e = T.Err(() => cmd.ExecuteNonQuery());
            bg.Wait();
            T.Check(e.Contains("Query was cancelled.") && !e.Contains("timeout"), "Cancel() cancels; not reported as a timeout: " + e);
            T.Check(f.Cancels.Count == 2, "Cancel() sent one CancelRequest");
            T.Check(T.Err(() => { cmd.CommandText = "select 1"; cmd.ExecuteNonQuery(); }) == "OK", "connection usable after Cancel()");
            T.Check(T.Err(() => cmd.CommandTimeout = -1).Contains("BAD ArgumentOutOfRange"), "negative CommandTimeout refused");
        }

        // security review: on a TLS session the plaintext cancel warns once per connection
        foreach (bool tls in new[] { true, false })
        {
            using var f = new FakeSessionNps();
            using var c = new SmartWireConnection(Cs(f, ";Session.query_timeout=1"));
            c.Open();
            c.Wire.TlsForTest = tls;
            f.Script = sql => sql == "slow" ? "HANG" : null;
            var dbg = new List<string>();
            var oldErr = Console.Error;
            var err = new StringWriter();
            Console.SetError(err);
            SmartWireConnection.DebugLog = dbg.Add;
            try
            {
                using var cmd = c.CreateCommand();
                for (int i = 0; i < 2; i++)
                {
                    f.CancelSeen.Reset();
                    cmd.CommandText = "slow";
                    T.Err(() => cmd.ExecuteNonQuery());
                }
            }
            finally { Console.SetError(oldErr); SmartWireConnection.DebugLog = null; }
            int nErr = Regex.Matches(err.ToString(), "cancel request goes in plaintext").Count;
            int nDbg = dbg.Count(l => l.Contains("cancel request goes in plaintext"));
            T.Check(f.Cancels.Count == 2, $"two cancels sent (tls={tls})");
            T.Check(tls ? nErr == 1 && nDbg == 1 : nErr == 0 && nDbg == 0,
                    $"plaintext-cancel warning count (tls={tls}): stderr {nErr}, debug {nDbg}");
            if (tls) T.Check(err.ToString().Contains("smartwire: WARNING - ") && err.ToString().Contains("No query data is exposed"), "warning text: " + err);
        }

        // explicit CommandTimeout overrides a session value of 0
        using (var f = new FakeSessionNps())
        using (var c = new SmartWireConnection(Cs(f)))
        {
            c.Open();
            f.Script = sql => sql == "slow" ? "HANG" : null;
            using var cmd = c.CreateCommand();
            cmd.CommandText = "slow";
            cmd.CommandTimeout = 1;
            var e = T.Err(() => cmd.ExecuteNonQuery());
            T.Check(e.StartsWith("query timeout expired: the statement ran longer than 1 s (CommandTimeout)"), "explicit CommandTimeout: " + e);
        }

        // no BackendKeyData: a timeout is refused, never silently unenforced
        using (var f = new FakeSessionNps { SendKey = false })
        using (var c = new SmartWireConnection(Cs(f, ";Session.query_timeout=5")))
        {
            c.Open();
            using var cmd = c.CreateCommand();
            cmd.CommandText = "select 1";
            T.Check(T.Err(() => cmd.ExecuteNonQuery()).Contains("query_timeout is set but the server sent no cancel key, so the driver cannot enforce it"), "9.6.1 timeout without BackendKeyData refused");
        }
    }
}

internal static class Live
{
    public static void Run(string host)
    {
        string user = Environment.GetEnvironmentVariable("SMARTWIRE_LIVE_USER") ?? Environment.UserName;
        string db = Environment.GetEnvironmentVariable("SMARTWIRE_LIVE_DATABASE") ?? "SYSTEM";
        string pw = Environment.GetEnvironmentVariable("SMARTWIRE_LIVE_PASSWORD") is { Length: > 0 } p ? $";Password={p}" : "";
        string baseCs = $"Host={host};Port=5480;Database={db};Username={user}{pw}";
        Console.WriteLine($"[{host}] live");
        try
        {
            using (var c0 = new SmartWireConnection(baseCs))
            {
                c0.Open();
                Console.WriteLine($"[{host}] version: {c0.ServerVersion}");
            }
            var cat = SessionCatalog.Load(Environment.GetEnvironmentVariable);
            var rows = cat.Rows.Where(r => r.IsActive && r.Apply == "set").OrderBy(r => r.RuleOrder).ToList();
            foreach (bool flip in new[] { true, false })
            {
                var sb = new StringBuilder(baseCs);
                var want = new Dictionary<SessionRow, string>();
                foreach (var r in rows)
                {
                    string v = r.Type switch
                    {
                        "bool" => flip ? "true" : "false",
                        "int" => ((long)(r.Min ?? 0) + (flip ? 5 : 6)).ToString(),
                        "number" => ((r.Min ?? 1) * (flip ? 2 : 3)).ToString(System.Globalization.CultureInfo.InvariantCulture),
                        "enum" => r.Allowed![0],
                        "string" => flip ? "sw102 live" : "sw102 o'q",
                        "timezone" => flip ? "Europe/Warsaw" : "America/New_York",
                        _ => throw new InvalidOperationException(r.Type),
                    };
                    sb.Append($";Session.{r.Name}={v}");
                    want[r] = v;
                }
                using var c = new SmartWireConnection(sb.ToString());
                c.Open();
                foreach (var r in rows)
                {
                    if (r.Show is null) { Console.WriteLine($"[{host}]   {r.Name}={want[r]} applied (no SHOW in catalog)"); continue; }
                    c.Wire.Query($"SHOW {r.Show}");
                    string notice = c.Wire.LastNotices.LastOrDefault() ?? "";
                    var m = Regex.Match(notice, @" is (.*)$");
                    string got = m.Success ? m.Groups[1].Value.Trim().Trim('\'', '"') : "";
                    bool ok = Same(r.Type, want[r], got);
                    T.Check(ok, $"[{host}] SHOW {r.Show}: want {want[r]}, notice '{notice}'");
                    Console.WriteLine($"[{host}]   {r.Name}={want[r]}: {(ok ? "OK" : "FAIL")} '{notice}'");
                }
            }

            // priority above the user limit fails Open with the server error
            using (var c = new SmartWireConnection(baseCs + ";Session.priority=HIGH"))
            {
                var e = T.Err(c.Open);
                T.Check(e.StartsWith("session setting 'priority' failed:") && e.Contains("priority") && c.State == System.Data.ConnectionState.Closed,
                        $"[{host}] priority HIGH fails Open: {e}");
                Console.WriteLine($"[{host}]   priority=HIGH: {e}");
            }

            // #188: a timeout cancels a long statement, and the connection
            // stays usable. Rule F2: NPS 7.2 restarts when a client closes a
            // socket mid-query, so the long statement is a light NZPLSQL
            // counter loop (about 5 s, no table data), never a cross join.
            string spin = $"SWN_188_SPIN_{Environment.ProcessId}";
            using (var admin = new SmartWireConnection(baseCs))
            {
                admin.Open();
                using var ddl = admin.CreateCommand();
                ddl.CommandText = $"CREATE OR REPLACE PROCEDURE {spin}() RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC "
                    + "DECLARE i INTEGER; BEGIN i := 0; WHILE i < 200000 LOOP i := i + 1; END LOOP; RETURN i; END; END_PROC";
                ddl.ExecuteNonQuery();
                try
                {
                    foreach (var (extra, name) in new[] { (";Session.query_timeout=1", "session query_timeout=1"), ("", "CommandTimeout=1") })
                    {
                        using var c = new SmartWireConnection(baseCs + extra);
                        c.Open();
                        using var cmd = c.CreateCommand();
                        if (extra.Length == 0) cmd.CommandTimeout = 1;
                        cmd.CommandText = $"CALL {spin}()";
                        var sw = Stopwatch.StartNew();
                        var e = T.Err(() => cmd.ExecuteScalar());
                        sw.Stop();
                        bool cancelled = e.Contains("Query was cancelled.") || e.Contains("Current transaction block is aborted");
                        T.Check(e.StartsWith("query timeout expired") && cancelled && sw.Elapsed.TotalSeconds is > 0.8 and < 10,
                                $"[{host}] {name}: the cancel error comes back: {sw.ElapsedMilliseconds} ms: {e}");
                        T.Check(c.State == System.Data.ConnectionState.Open, $"[{host}] {name}: the connection stays open: {c.State}");
                        Console.WriteLine($"[{host}]   {name}: timeout after {sw.ElapsedMilliseconds} ms: {e}");
                        cmd.CommandTimeout = 30;
                        cmd.CommandText = "SELECT 42";
                        string got = "";
                        var one = T.Err(() => got = Convert.ToString(cmd.ExecuteScalar())!);
                        T.Check(one == "OK" && got == "42", $"[{host}] {name}: SELECT 42 after the timeout: {one} {got}");
                        Console.WriteLine($"[{host}]   {name}: SELECT 42 after the timeout = {got}");
                    }
                }
                finally
                {
                    ddl.CommandText = $"DROP PROCEDURE {spin}()";
                    ddl.ExecuteNonQuery();
                }
            }
        }
        catch (Exception e)
        {
            T.Check(false, $"[{host}] live run failed: {e.Message}");
        }
    }

    static bool Same(string type, string want, string got)
    {
        switch (type)
        {
            case "bool":
                bool w = want == "true";
                string g = got.ToLowerInvariant();
                return w ? g is "on" or "true" or "1" or "t" : g is "off" or "false" or "0" or "f";
            case "int":
            case "number":
                return double.TryParse(got, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var d)
                       && Math.Abs(d - double.Parse(want, System.Globalization.CultureInfo.InvariantCulture)) < 1e-9 * Math.Max(1, Math.Abs(d));
            default:
                return string.Equals(got, want, StringComparison.OrdinalIgnoreCase);
        }
    }
}
