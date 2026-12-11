// Live proof of #949 part 3: the connection string key char_varchar_encoding.
// A LATIN9 VARCHAR '€uro Š ž œ Ÿ' reads unchanged with latin9 (the default),
// as '¤uro ¦ ¸ ½ ¾' with latin1, and fails with SQLSTATE 22021 with utf8 (the
// bytes are not UTF-8); the connection then stays usable. An unknown value
// fails at Open. Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER,
// SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB (required). Makes only
// I949_ENC (one row) and drops it. It also makes I949_UTF8 (one row): the
// UTF-8 bytes of 'café ż €' built with chr(), so a LATIN9 database holds valid
// UTF-8; utf8 reads the exact text, latin1 shows the raw bytes.
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_DB"); return 2; }
const string Text = "€uro Š ž œ Ÿ", AsLatin1 = "¤uro ¦ ¸ ½ ¾";
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }

foreach (var host in hosts.Split(','))
{
    hostNo++;
    string cs = $"Host={host};Database={db};Username={user};Password={pass}";
    static void Exec(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
    static (List<string> Rows, string Err) Read(SmartWireConnection c, string sql)
    {
        var rows = new List<string>();
        try
        {
            using var cmd = c.CreateCommand();
            cmd.CommandText = sql;
            using var r = cmd.ExecuteReader();
            while (r.Read()) rows.Add(r.IsDBNull(0) ? "<NULL>" : r.GetString(0));
            return (rows, "OK");
        }
        catch (SmartWireException e) { return (rows, $"[{e.SqlState}] {e.Message}"); }
    }
    using (var setup = new SmartWireConnection(cs))
    {
        setup.Open();
        try { Exec(setup, "DROP TABLE I949_ENC"); } catch (SmartWireException) { }
        Exec(setup, "CREATE TABLE I949_ENC (V VARCHAR(20), C CHAR(12)) DISTRIBUTE ON RANDOM");
        Exec(setup, $"INSERT INTO I949_ENC VALUES ('{Text}', '{Text}')");
    }
    try
    {
        foreach (var (opt, want) in new[] { ("", Text), (";char_varchar_encoding=latin9", Text), (";CHAR_VARCHAR_ENCODING=Latin1", AsLatin1) })
        {
            using var c = new SmartWireConnection(cs + opt);
            c.Open();
            var (v, ev) = Read(c, "SELECT V FROM I949_ENC");
            var (ch, ec) = Read(c, "SELECT C FROM I949_ENC");
            Check(ev == "OK" && v.Count == 1 && v[0] == want, $"'{opt}' VARCHAR -> [{string.Join("|", v)}] {ev}");
            Check(ec == "OK" && ch.Count == 1 && ch[0] == want, $"'{opt}' CHAR(12) -> [{string.Join("|", ch)}] {ec}");
        }
        using (var c = new SmartWireConnection(cs + ";char_varchar_encoding=utf8"))
        {
            c.Open();
            var (v, ev) = Read(c, "SELECT V FROM I949_ENC");
            Check(ev.StartsWith("[22021]") && v.Count == 0, $"utf8 on LATIN9 bytes -> {v.Count} rows, {ev}");
            var (n, en) = Read(c, "SELECT COUNT(*) FROM I949_ENC");
            Check(en == "OK" && n.Count == 1 && n[0] == "1" && c.State == System.Data.ConnectionState.Open,
                $"utf8: the connection stays usable -> [{string.Join("|", n)}] {en} {c.State}");
            var (a, ea) = Read(c, "SELECT 'plain' FROM I949_ENC");
            Check(ea == "OK" && a.Count == 1 && a[0] == "plain", $"utf8: ASCII text reads -> [{string.Join("|", a)}] {ea}");
        }
        string bad;
        try { using var c = new SmartWireConnection(cs + ";char_varchar_encoding=latin2"); c.Open(); bad = "OPENED"; }
        catch (SmartWireException e) { bad = e.Message; }
        Check(bad.Contains("char_varchar_encoding must be"), $"unknown value refused at Open -> {bad}");

        // Valid non-ASCII UTF-8 bytes in a VARCHAR. chr(n) gives the byte n
        // in the LATIN9 database, so the row holds C3 A9, C5 BC and E2 82 AC.
        using (var c = new SmartWireConnection(cs))
        {
            c.Open();
            try { Exec(c, "DROP TABLE I949_UTF8"); } catch (SmartWireException) { }
            Exec(c, "CREATE TABLE I949_UTF8 (V VARCHAR(20)) DISTRIBUTE ON RANDOM");
            Exec(c, "INSERT INTO I949_UTF8 VALUES ('caf' || chr(195) || chr(169) || ' ' || chr(197) || chr(188) || ' ' || chr(226) || chr(130) || chr(172))");
        }
        try
        {
            const string Utf8Text = "café ż €", Utf8AsLatin1 = "cafÃ© Å¼ â¬";
            using (var c = new SmartWireConnection(cs + ";char_varchar_encoding=latin1"))
            {
                c.Open();
                var (v, ev) = Read(c, "SELECT V FROM I949_UTF8");
                Check(ev == "OK" && v.Count == 1 && v[0] == Utf8AsLatin1,
                    $"latin1 shows the stored UTF-8 bytes -> [{string.Join("|", v.Select(x => string.Join(" ", x.Select(ch => ((int)ch).ToString("X2")))))}] {ev}");
            }
            using (var c = new SmartWireConnection(cs + ";char_varchar_encoding=utf8"))
            {
                c.Open();
                var (v, ev) = Read(c, "SELECT V FROM I949_UTF8");
                Check(ev == "OK" && v.Count == 1 && v[0] == Utf8Text, $"utf8 reads valid UTF-8 bytes -> [{string.Join("|", v)}] {ev}");
            }
        }
        finally
        {
            using var c = new SmartWireConnection(cs);
            c.Open();
            Exec(c, "DROP TABLE I949_UTF8");
            Console.WriteLine($"host {hostNo}: I949_UTF8 dropped");
        }
    }
    finally
    {
        using var c = new SmartWireConnection(cs);
        c.Open();
        Exec(c, "DROP TABLE I949_ENC");
        Console.WriteLine($"host {hostNo}: I949_ENC dropped");
    }
}
Console.WriteLine(fails == 0 ? "LiveFixes949: PASS" : $"LiveFixes949: {fails} FAIL");
return fails == 0 ? 0 : 1;
