// Live proof of batch B2 (CATALOG-AND-LOAD.md 7.4) on each host of
// SMARTWIRE_TEST_HOSTS: LoadRows and LoadCsv through the public API. 3 rows
// of every kind into a new table and into an existing table with VARCHAR and
// NVARCHAR columns; a CSV file with a header; one bad row fails the load with
// maxErrors 0 (and the connection stays usable) and is counted with
// maxErrors 1; the rollback case; NULL, the empty string, a backslash, the
// delimiter, CR, LF and the text of the NULL marker load back exactly; a
// plain lower-case name with ß loads into the upper-case table; a plain
// dotted name is refused before any statement. Uses SMARTWIRE_TEST_HOSTS,
// SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes
// only ICX_DOTNET_B2_* tables in the schema of the test user, drops them, and
// checks at the end that none is left. Every load is a few rows (NPS 7.2).
using System.Data;
using System.Text;
using SmartAssociates.SmartWire;

string hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS") ?? "";
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (hosts.Length == 0 || db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB"); return 2; }
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }
void Info(string what) => Console.WriteLine($"host {hostNo}: info {what}");
static Exception? Catch(Action a) { try { a(); return null; } catch (Exception e) { return e; } }
static string Show(Exception? e) => e is null ? "OK" : $"{e.GetType().Name}: {(e is SmartWireException { SqlState: { } s } ? $"[{s}] " : "")}{e.Message.Split('\n')[0]}";
static void Run(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
static object? One(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }
static List<object?[]> Read(SmartWireConnection c, string sql)
{
    using var cmd = c.CreateCommand();
    cmd.CommandText = sql;
    using var r = cmd.ExecuteReader();
    var o = new List<object?[]>();
    while (r.Read())
    {
        var row = new object?[r.FieldCount];
        r.GetValues(row!);
        for (int i = 0; i < row.Length; i++) if (row[i] is DBNull) row[i] = null;
        o.Add(row);
    }
    return o;
}
static string V(object? v) => v switch { null => "<null>", byte[] b => "0x" + Convert.ToHexString(b), _ => Convert.ToString(v, System.Globalization.CultureInfo.InvariantCulture)! };

string[] tables = { "ICX_DOTNET_B2_LDD", "ICX_DOTNET_B2_NEW", "ICX_DOTNET_B2_EX", "ICX_DOTNET_B2_CSV", "ICX_DOTNET_B2_BAD", "ICX_DOTNET_B2_TX", "ICX_DOTNET_B2_ESC", "ICX_DOTNET_B2_STRAßE", "ICX_DOTNET_B2_OWN", "ICX_DOTNET_B2_TRIM" };
// A private temporary root: the load work directories go here, not into the
// shared temporary directory that the tests of other drivers check.
string tmp = Path.GetFullPath(Directory.CreateTempSubdirectory("dnb2-live-").FullName);
foreach (var v in OperatingSystem.IsWindows() ? new[] { "TMP", "TEMP" } : new[] { "TMPDIR" }) Environment.SetEnvironmentVariable(v, tmp);
// The driver writes the load INSERT (names and the file path, no row value)
// to the debug sink: the check of the SQL path reads it from there.
var debug = new List<string>();
SmartWireConnection.DebugLog = l => { lock (debug) debug.Add(l); };
string? LastInsertPath()
{
    lock (debug)
        for (int i = debug.Count - 1; i >= 0; i--)
        {
            var m = System.Text.RegularExpressions.Regex.Match(debug[i], "FROM EXTERNAL '((?:[^']|'')*)'");
            if (m.Success) return m.Groups[1].Value.Replace("''", "'");
        }
    return null;
}
void CheckPath(string what)
{
    string? p = LastInsertPath();
    string root = tmp.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
    Check(p is not null && !p.StartsWith(@"\\?\", StringComparison.Ordinal) && Path.IsPathRooted(p) && p.StartsWith(root, StringComparison.Ordinal)
          && p == Path.Combine(Path.GetDirectoryName(p)!, "rows.txt"),
        $"{what}: the SQL file path is a platform path in the private temporary root, with no \\\\?\\ prefix: {p}");
}
try
{
    foreach (var host in hosts.Split(','))
    {
        hostNo++;
        using var c = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass}");
        c.Open();
        Info($"server {c.ServerVersion}");
        foreach (var t in tables) Catch(() => Run(c, $"DROP TABLE \"{t}\""));
        try
        {
            // 1. Every kind into a new table.
            var rows = new List<object?[]>
            {
                new object?[] { 1L, 1.25m, 0.5, true, new DateTime(2024, 1, 2, 3, 4, 5, 123), new DateOnly(2024, 1, 2), new TimeOnly(3, 4, 5), "a€中", new byte[] { 1, 2, 0x7c } },
                new object?[] { -12345678901L, -22.5m, 1e-7, false, new DateTime(1999, 12, 31, 23, 59, 59), new DateOnly(1999, 12, 31), new TimeOnly(23, 59, 59, 500), "b", new byte[] { 0x5c, 0x0a } },
                new object?[] { null, null, null, null, null, null, null, null, null },
            };
            var r = c.LoadRows("icx_dotnet_b2_new", rows, new SmartWireLoadColumn[] { "i", "d", "f", "b", "ts", "dt", "tm", "t", "by" });
            Check(r.Inserted == 3 && r.Created && r.Rejected == 0, $"new table, every kind: {r}");
            CheckPath("new table");
            // The same with LocalDataDir: the work directory goes inside it.
            using (var cl = new SmartWireConnection($"Host={host};Database={db};Username={user};Password={pass};LocalDataDir={tmp}"))
            {
                cl.Open();
                // One bad row: the server log must land in the work directory
                // inside LocalDataDir (Windows and macOS too) and name the row.
                var rl = cl.LoadRows("icx_dotnet_b2_ldd", new List<object?[]> { new object?[] { 1 }, new object?[] { "x" } },
                    new SmartWireLoadColumn[] { ("a", "INTEGER") }, maxErrors: 1);
                Check(rl.Inserted == 1 && rl.Rejected == 1 && rl.BadRows.Count == 1 && rl.BadRows[0].Row == 2,
                    $"LocalDataDir load: the server log names the bad row: {rl}; {string.Join("; ", rl.BadRows)}");
                CheckPath("LocalDataDir load");
            }
            var back = Read(c, "SELECT I, D, F, B, TS, DT, TM, T, BY FROM ICX_DOTNET_B2_NEW ORDER BY COALESCE(I, 9223372036854775807)");
            string got = string.Join(" / ", back.Select(x => string.Join(",", x.Select(V))));
            Info($"new table rows: {got}");
            Check(back.Count == 3 && V(back[0][0]) == "-12345678901" && V(back[0][1]) == "-22.50" && Convert.ToDouble(back[0][2]) == 1e-7 && V(back[1][7]) == "a€中"
                && V(back[1][8]) == "0x01027C" && V(back[0][8]) == "0x5C0A" && back[2].All(v => v is null), "new table: the values read back");
            var types = c.Catalog.Columns(c.Catalog.FoldName((string)One(c, "SELECT CURRENT_SCHEMA")!), "ICX_DOTNET_B2_NEW");
            Info("new table types: " + string.Join(", ", types.Rows.Cast<DataRow>().Select(x => $"{x["attname"]} {x["format_type"]}")));

            // 2. An existing table with VARCHAR and NVARCHAR columns.
            Run(c, "CREATE TABLE ICX_DOTNET_B2_EX (ID INTEGER, V VARCHAR(20), N NVARCHAR(20)) DISTRIBUTE ON RANDOM");
            r = c.LoadRows("icx_dotnet_b2_ex", new List<object?[]> { new object?[] { 1, "€Š", "€中" }, new object?[] { 2, "plain", "é" }, new object?[] { 3, null, null } });
            back = Read(c, "SELECT ID, V, N FROM ICX_DOTNET_B2_EX ORDER BY ID");
            Check(r.Inserted == 3 && !r.Created && V(back[0][1]) == "€Š" && V(back[0][2]) == "€中" && V(back[1][2]) == "é" && back[2][1] is null,
                $"existing VARCHAR (LATIN9) and NVARCHAR (UTF-8) table: {r}; {string.Join(" / ", back.Select(x => string.Join(",", x.Select(V))))}");
            var lat = Catch(() => c.LoadRows("icx_dotnet_b2_ex", new List<object?[]> { new object?[] { 4, "中", "x" } }));
            Check(lat is SmartWireException && lat.Message.Contains("LATIN9") && Convert.ToInt32(One(c, "SELECT COUNT(*) FROM ICX_DOTNET_B2_EX")) == 3,
                $"a character that LATIN9 cannot hold is refused on the client: {Show(lat)}");

            // 3. A CSV file with a header.
            string csv = Path.Combine(tmp, "b2.csv");
            File.WriteAllText(csv, "id,name,amount,day\r\n1,\"a,b\",1.50,2024-01-02\r\n2,\"say \"\"hi\"\"\",,2024-02-03\r\n3,\"\",-7.25,\r\n", new UTF8Encoding(true));
            r = c.LoadCsv("icx_dotnet_b2_csv", csv);
            back = Read(c, "SELECT ID, NAME, AMOUNT, DAY FROM ICX_DOTNET_B2_CSV ORDER BY ID");
            Check(r.Inserted == 3 && r.Created && V(back[0][1]) == "a,b" && V(back[1][1]) == "say \"hi\"" && back[1][2] is null && V(back[2][1]) == "" && back[2][3] is null && V(back[2][2]) == "-7.25",
                $"CSV with a header: {r}; {string.Join(" / ", back.Select(x => string.Join(",", x.Select(V))))}");

            // 4. One bad row: max_errors 0 fails, and the connection stays usable; max_errors 1 counts it.
            Run(c, "CREATE TABLE ICX_DOTNET_B2_BAD (A INTEGER, D DATE) DISTRIBUTE ON RANDOM");
            var badRows = new List<object?[]> { new object?[] { 1, "2024-01-01" }, new object?[] { 2, "2024-13-45" }, new object?[] { 3, "2024-03-03" } };
            var e0 = Catch(() => c.LoadRows("icx_dotnet_b2_bad", badRows)) as SmartWireException;
            Check(e0 is { SqlState: "22000" } && e0.BadRows.Count == 1 && e0.BadRows[0].Row == 2 && e0.BadRows[0].Column == "D", $"one bad row fails the load with max_errors 0: {Show(e0)}");
            Check(e0 is not null && !e0.Message.Contains("2024-13-45") && e0.BadRows[0].Reason.Contains("2024-13-45"),
                "exception privacy: the message has no field value; BadRows keeps the server reason");
            Check(c.State == ConnectionState.Open && Convert.ToInt32(One(c, "SELECT 1")) == 1, "the connection works after the failed load (parser abort read to 'Z')");
            Check(Convert.ToInt32(One(c, "SELECT COUNT(*) FROM ICX_DOTNET_B2_BAD")) == 0, "nothing is loaded after the failed load");
            r = c.LoadRows("icx_dotnet_b2_bad", badRows, maxErrors: 1);
            Check(r.Inserted == 2 && r.Rejected == 1 && r.BadRows.Count == 1 && r.BadRows[0].Row == 2, $"max_errors 1 counts the bad row: {r}; {string.Join("; ", r.BadRows)}");

            // 5. The rollback case: in the caller's transaction, Rollback removes the new table.
            using (var tx = c.BeginTransaction())
            {
                r = c.LoadRows("icx_dotnet_b2_tx", new List<object?[]> { new object?[] { 1 } }, new SmartWireLoadColumn[] { ("a", "INTEGER") });
                Check(r.Inserted == 1 && c.InTransaction, $"load in the caller's transaction: {r}");
                tx.Rollback();
            }
            Check(Catch(() => c.Catalog.Columns((string)One(c, "SELECT CURRENT_SCHEMA")!, "ICX_DOTNET_B2_TX")) is not null, "Rollback removes the table that the load created");
            // A failed load with its own transaction leaves no table.
            var own = Catch(() => c.LoadRows("icx_dotnet_b2_own", new List<object?[]> { new object?[] { "x" } }, new SmartWireLoadColumn[] { ("a", "INTEGER") }));
            Check(own is SmartWireException { SqlState: "22000" } && Catch(() => c.Catalog.Columns((string)One(c, "SELECT CURRENT_SCHEMA")!, "ICX_DOTNET_B2_OWN")) is not null,
                $"a failed load does not leave its new table: {Show(own)}");

            // 6. The escape rules: every special value loads back exactly.
            Run(c, "CREATE TABLE ICX_DOTNET_B2_ESC (K INTEGER, V VARCHAR(20), N NVARCHAR(20)) DISTRIBUTE ON RANDOM");
            string?[] special = { null, "", "\\", "|", "\r", "\n", "\r\n", "\\N", "\\\\N", "NULL", "a\tb", " a " };
            r = c.LoadRows("icx_dotnet_b2_esc", special.Select((v, i) => new object?[] { i, v, v }).ToList());
            back = Read(c, "SELECT K, V, N FROM ICX_DOTNET_B2_ESC ORDER BY K");
            bool same = back.Count == special.Length && back.All(x => Equals(x[1], special[Convert.ToInt32(x[0])]) && Equals(x[2], special[Convert.ToInt32(x[0])]));
            Check(r.Inserted == special.Length && same, $"NULL, '', \\, |, CR, LF, CRLF, \\N, \\\\N, NULL, TAB load back exactly: {string.Join(",", back.Select(x => V(x[1]).Replace("\r", "<CR>").Replace("\n", "<LF>")))}");

            // 7. A plain lower-case name with ß loads into the upper-case table.
            r = c.LoadRows("icx_dotnet_b2_straße", new List<object?[]> { new object?[] { 1 } }, new SmartWireLoadColumn[] { ("a", "INTEGER") });
            Check(r.Table.EndsWith(".\"ICX_DOTNET_B2_STRAßE\"") && Convert.ToInt32(One(c, "SELECT COUNT(*) FROM ICX_DOTNET_B2_STRAßE")) == 1, $"ß: {r.Table}");

            // 8. A plain dotted name is refused before any statement.
            // NAME TRIM: blanks around a plain name are not part of it.
            var rt = c.LoadRows(" icx_dotnet_b2_trim ", new List<object?[]> { new object?[] { 1 } }, new SmartWireLoadColumn[] { (" a ", "INTEGER") });
            Check(rt.Table == "\"ADMIN\".\"ICX_DOTNET_B2_TRIM\"" || rt.Table.EndsWith(".\"ICX_DOTNET_B2_TRIM\"", StringComparison.Ordinal),
                $"name trim: \" icx_dotnet_b2_trim \" loads ICX_DOTNET_B2_TRIM: {rt}");
            Check(Convert.ToInt32(One(c, "SELECT A FROM ICX_DOTNET_B2_TRIM")) == 1, "name trim: the column \" a \" is A");
            // QUOTED SET NAME: SET "datestyle" is refused before the send, and dates stay ISO.
            var ds = Catch(() => Run(c, "SET \"datestyle\" TO 'SQL'"));
            Check(ds is SmartWireException && ds.Message.StartsWith("SET DATESTYLE is refused", StringComparison.Ordinal)
                  && Convert.ToDateTime(One(c, "SELECT DATE '2024-01-02'")) == new DateTime(2024, 1, 2),
                $"SET \"datestyle\" is refused and dates still read: {Show(ds)}");
            var dot = Catch(() => c.LoadRows("icx.dotnet_b2", new List<object?[]> { new object?[] { 1 } }, new SmartWireLoadColumn[] { ("a", "INTEGER") }));
            Check(dot is ArgumentException, $"a plain dotted name is refused: {Show(dot)}");
            Check(Convert.ToInt32(One(c, "SELECT 1")) == 1, "the connection works at the end");
        }
        finally
        {
            foreach (var t in tables) Catch(() => Run(c, $"DROP TABLE \"{t}\""));
            long left = Convert.ToInt64(One(c, "SELECT COUNT(*) FROM _v_table WHERE tablename LIKE 'ICX_DOTNET_B2%'"));
            Check(left == 0, $"no ICX_DOTNET_B2 table is left ({left})");
        }
    }
}
finally
{
    var left = Directory.EnumerateFileSystemEntries(tmp).Select(Path.GetFileName).Where(n => n != "b2.csv").ToList();
    Check(left.Count == 0, $"no load work directory is left in the private temporary root: {string.Join(", ", left)}");
    Directory.Delete(tmp, true);
}
Console.WriteLine($"LiveB2: {fails} failures");
return fails == 0 ? 0 : 1;
