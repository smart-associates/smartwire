using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// Batch B2: the bulk load LoadRows / LoadCsv (CATALOG-AND-LOAD.md section 7)
// through the public API, against the scripted NPS of LoadB2Fake.cs. The
// cases follow the Python reference tests bulk_load_test.py and
// load_review_1110_test.py, plus the review rules of PR #1118 (the dotted
// name, the error code, the Windows paths) and the cancel cleanup rule.
// Every guard has a test that makes it fire and checks that the dangerous
// action did not happen (no file served, no statement sent).
internal static class LoadB2
{
    static List<object?[]> Rows(params object?[][] r) => r.ToList();

    static Exception? Catch(Action a)
    {
        try { a(); return null; } catch (Exception e) { return e; }
    }

    static string Show(Exception? e) => e is null ? "OK" : $"{e.GetType().Name}: {(e is SmartWireException s && s.SqlState is { } st ? $"[{st}] " : "")}{e.Message}";

    static LoadNps.Table T2(params (string, string)[] cols) => new() { Cols = cols.ToList() };

    /// <summary>The work directory of the last load, seen while the file existed.</summary>
    static string? s_workDir;
    static bool s_dirPrivate, s_filePrivate;

    static void Watch(LoadNps f) => f.OnFile = file =>
    {
        s_workDir = Path.GetDirectoryName(file);
        if (!OperatingSystem.IsWindows())
        {
            s_dirPrivate = File.GetUnixFileMode(s_workDir!) == (UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            s_filePrivate = File.GetUnixFileMode(file) == (UnixFileMode.UserRead | UnixFileMode.UserWrite);
        }
        else s_dirPrivate = s_filePrivate = true;
    };

    public static void Run()
    {
        using var tmp = new PrivateTemp("LoadB2");
        ShippedCopy();
        NewTableEveryKind();
        T.Check(s_workDir is not null && Path.GetDirectoryName(s_workDir) == tmp.Root.TrimEnd(Path.DirectorySeparatorChar),
            $"B2: the load work directory is in the private temporary root: {s_workDir}");
        ExistingLatin9AndUtf8();
        Latin9Refusal();
        MaxErrors();
        ServerIgnoresMaxErrors();
        CallerTransaction();
        FileGuard();
        Names();
        Refusals();
        Duplicates();
        EmptyLoad();
        Escapes();
        Values();
        Csv();
        TypeRuleIsData();
        WindowsPaths();
        CancelCleanup();
        LogWriteFailure();
        PortableLog();
        Review1122();
        Async();
    }

    // bulk-load.json in the driver is a byte-equal copy of the master file.
    static void ShippedCopy()
    {
        string master = Path.GetFullPath(Path.Combine("..", "bulk-load.json"));
        if (!File.Exists(master)) master = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..", "..", "..", "..", "..", "bulk-load.json"));
        T.Check(File.Exists(master) && File.ReadAllBytes(master).SequenceEqual(LoadRules.ShippedBytes()),
            $"B2: the embedded bulk-load.json equals {master}");
    }

    static void NewTableEveryKind()
    {
        using var f = new LoadNps();
        Watch(f);
        using var c = f.Open();
        var rows = Rows(
            new object?[] { 1L, 1.25m, 0.5, true, new DateTime(2024, 1, 2, 3, 4, 5, 123), new DateOnly(2024, 1, 2), new TimeOnly(3, 4, 5), "a", new byte[] { 1, 2 } },
            new object?[] { -12345678901L, 22.5m, 1e-7, false, new DateTime(2024, 12, 31), new DateOnly(1999, 12, 31), new TimeOnly(23, 59, 59), "\u20ac\u0160", new byte[] { 0x7c } },
            new object?[] { null, null, null, null, null, null, null, null, null });
        var cols = new SmartWireLoadColumn[] { "i", "d", "f", "b", "ts", "dt", "tm", "t", "by" };
        var r = c.LoadRows("icx_b2_new", rows, cols);
        T.Check(r.Inserted == 3 && r.Sent == 3 && r.Rejected == 0 && r.Created && r.Table == "\"ADMIN\".\"ICX_B2_NEW\"", $"B2 new: result {r}");
        T.Check(f.LastCreate == "CREATE TABLE \"ADMIN\".\"ICX_B2_NEW\" (\"I\" BIGINT, \"D\" NUMERIC(4,2), \"F\" DOUBLE PRECISION, \"B\" BOOLEAN, \"TS\" TIMESTAMP, \"DT\" DATE, \"TM\" TIME, \"T\" NVARCHAR(2), \"BY\" VARBINARY(2)) DISTRIBUTE ON RANDOM",
            $"B2 new: CREATE TABLE from the type rules: {f.LastCreate}");
        string file = Encoding.UTF8.GetString(f.LastFile);
        T.Check(file.StartsWith("1|1.25|0.5|1|2024-01-02 03:04:05.123000|2024-01-02|03:04:05|a|\u0001\u0002\n-12345678901|22.5|1E-07|0|2024-12-31 00:00:00|1999-12-31|23:59:59|\u20ac\u0160|\\|\n")
            && file.EndsWith("\\N|\\N|\\N|\\N|\\N|\\N|\\N|\\N|\\N\n"), $"B2 new: the file text: {file}");
        T.Check(f.LastInsert!.Contains("MAXERRORS 1 ") && f.LastInsert.Contains("REMOTESOURCE 'odbc'") && f.LastInsert.Contains("BOOLSTYLE '1_0'"),
            $"B2 new: MAXERRORS is max_errors + 1 and the options come from the file: {f.LastInsert}");
        T.Check(s_dirPrivate && s_filePrivate, "B2 new: the work directory is 0700 and the file 0600");
        T.Check(s_workDir is not null && !Directory.Exists(s_workDir), "B2 new: the work directory is deleted after the load");
        var seen = f.SeenAfter(0);
        int begin = seen.IndexOf("BEGIN"), commit = seen.LastIndexOf("COMMIT");
        T.Check(begin >= 0 && commit > begin && seen.FindIndex(s => s.StartsWith("CREATE TABLE")) > begin, "B2 new: CREATE and INSERT run in the load's own transaction");
        T.Check(f.Tables[("ADMIN", "ICX_B2_NEW")].Rows.Count == 3, "B2 new: the fake holds 3 rows");
    }

    static void ExistingLatin9AndUtf8()
    {
        using var f = new LoadNps();
        f.Tables[("ADMIN", "ICX_B2_EX")] = T2(("ID", "INTEGER"), ("V", "CHARACTER VARYING(20)"), ("N", "NATIONAL CHARACTER VARYING(20)"));
        using var c = f.Open();
        var r = c.LoadRows("ICX_B2_EX", Rows(new object?[] { 1, "\u20ac", "\u20ac\u4e2d" }));
        T.Check(r.Inserted == 1 && !r.Created, $"B2 existing: {r}");
        T.Check(f.LastFile.SequenceEqual(new byte[] { (byte)'1', (byte)'|', 0xA4, (byte)'|', 0xE2, 0x82, 0xAC, 0xE4, 0xB8, 0xAD, (byte)'\n' }),
            $"B2 existing: VARCHAR is LATIN9 and NVARCHAR UTF-8: {Convert.ToHexString(f.LastFile)}");
        T.Check(f.LastCreate is null, "B2 existing: no CREATE TABLE");
    }

    static void Latin9Refusal()
    {
        using var f = new LoadNps();
        f.Tables[("ADMIN", "ICX_B2_EX")] = T2(("ID", "INTEGER"), ("V", "CHARACTER VARYING(20)"));
        using var c = f.Open();
        int n = f.Count;
        var e = Catch(() => c.LoadRows("ICX_B2_EX", Rows(new object?[] { 1, "ok" }, new object?[] { 2, "\u4e2d" })));
        T.Check(e is SmartWireException && e.Message.Contains("row 2") && e.Message.Contains("column V") && e.Message.Contains("LATIN9"),
            $"B2 latin9: the error names the row and the column: {Show(e)}");
        T.Check(e is not null && e.Message.Contains("U+4E2D") && !e.Message.Contains("\u4e2d"), $"B2 exception privacy: the LATIN9 error gives the code point, not the text: {Show(e)}");
        T.Check(!f.SeenAfter(n).Any(s => s.StartsWith("INSERT") || s == "BEGIN"), "B2 latin9: no INSERT and no BEGIN was sent");
    }

    static void MaxErrors()
    {
        // max_errors 0: one bad row fails the load, and the new table does not stay.
        using (var f = new LoadNps())
        {
            Watch(f);
            using var c = f.Open();
            var e = Catch(() => c.LoadRows("ICX_B2_ME", Rows(new object?[] { "1" }, new object?[] { "x" }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
            var se = e as SmartWireException;
            T.Check(se is { SqlState: "22000" } && se.BadRows.Count == 1 && se.BadRows[0].Row == 2 && se.BadRows[0].Column == "A" && se.RowsSent == 2,
                $"B2 max_errors 0: the bad-rows error names row 2, column A: {Show(e)}");
            T.Check(e!.Message.Contains("the load is rolled back"), $"B2 max_errors 0: the text says the load is rolled back: {e.Message}");
            T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_B2_ME")), "B2 max_errors 0: the created table does not stay");
            T.Check(c.State == System.Data.ConnectionState.Open && Wire155.Scalar(c, "SELECT version()").Contains("Release"), "B2 max_errors 0: the connection stays usable");
            T.Check(s_workDir is not null && !Directory.Exists(s_workDir), "B2 max_errors 0: the work directory is deleted after a failed load");
        }
        // max_errors 1: the bad row is counted and named.
        using (var f = new LoadNps())
        {
            using var c = f.Open();
            var r = c.LoadRows("ICX_B2_ME", Rows(new object?[] { "1" }, new object?[] { "x" }, new object?[] { "3" }), new SmartWireLoadColumn[] { ("A", "INTEGER") }, maxErrors: 1);
            T.Check(r.Sent == 3 && r.Inserted == 2 && r.Rejected == 1 && r.BadRows.Count == 1 && r.BadRows[0].Row == 2,
                $"B2 max_errors 1: the bad row is counted: {r}");
            T.Check(f.LastInsert!.Contains("MAXERRORS 2 "), "B2 max_errors 1: MAXERRORS 2 is sent");
        }
        // Review of PR #1118: a server error that is not the bad-rows limit
        // keeps its own SQLSTATE (one logged bad row, max_errors 5, a cancel).
        using (var f = new LoadNps())
        {
            f.ErrorAfterLoad = "ERROR:  Query was cancelled.";
            using var c = f.Open();
            var e = Catch(() => c.LoadRows("ICX_B2_ME", Rows(new object?[] { "1" }, new object?[] { "x" }), new SmartWireLoadColumn[] { ("A", "INTEGER") }, maxErrors: 5)) as SmartWireException;
            T.Check(e is { SqlState: "57014" } && e.BadRows.Count == 1, $"B2 error code: the cancel keeps 57014, with the bad row attached: {Show(e)}");
        }
    }

    static void ServerIgnoresMaxErrors()
    {
        using (var f = new LoadNps())
        {
            f.InsertedOverride = 1;
            using var c = f.Open();
            var e = Catch(() => c.LoadRows("ICX_B2_IG", Rows(new object?[] { 1 }, new object?[] { 2 }), new SmartWireLoadColumn[] { ("A", "INTEGER") })) as SmartWireException;
            T.Check(e is { SqlState: "22000" } && e.Message.Contains("inserted 1 of 2"), $"B2 ignored MAXERRORS: a dropped row is an error: {Show(e)}");
            T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_B2_IG")), "B2 ignored MAXERRORS: the load is rolled back");
        }
        using (var f = new LoadNps())
        {
            f.InsertedOverride = 5;
            using var c = f.Open();
            var e = Catch(() => c.LoadRows("ICX_B2_IG", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
            T.Check(e is SmartWireException && e.Message.Contains("inserted 5 rows, but 1 were sent"), $"B2 inserted > sent is an error: {Show(e)}");
        }
    }

    static void CallerTransaction()
    {
        // The caller's transaction: the load never commits.
        using (var f = new LoadNps())
        {
            using var c = f.Open();
            var tx = c.BeginTransaction();
            int n = f.Count;
            var r = c.LoadRows("ICX_B2_TX", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") });
            T.Check(r.Inserted == 1 && !f.SeenAfter(n).Any(s => s is "COMMIT" or "BEGIN"), "B2 caller tx: no BEGIN and no COMMIT from the load");
            tx.Rollback();
            T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_B2_TX")), "B2 caller tx: Rollback removes the table and the rows");
        }
        // A client-side failure after the INSERT: the created table is dropped.
        using (var f = new LoadNps())
        {
            f.InsertedOverride = 0;
            using var c = f.Open();
            var tx = c.BeginTransaction();
            var e = Catch(() => c.LoadRows("ICX_B2_TX", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
            T.Check(e is SmartWireException && e.Message.Contains("call Rollback()"), $"B2 caller tx: the error names Rollback(): {Show(e)}");
            T.Check(f.SeenAfter(0).Any(s => s == "DROP TABLE \"ADMIN\".\"ICX_B2_TX\"") && !f.Tables.ContainsKey(("ADMIN", "ICX_B2_TX")),
                "B2 caller tx: the created table is dropped in the healthy transaction");
            tx.Rollback();
        }
        // A server failure in the caller's transaction: no DROP (aborted), the caller rolls back.
        using (var f = new LoadNps())
        {
            using var c = f.Open();
            var tx = c.BeginTransaction();
            var e = Catch(() => c.LoadRows("ICX_B2_TX", Rows(new object?[] { "x" }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
            T.Check(e is SmartWireException { SqlState: "22000" } && !f.SeenAfter(0).Any(s => s.StartsWith("DROP")), $"B2 caller tx: an aborted transaction gets no DROP: {Show(e)}");
            tx.Rollback();
            T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_B2_TX")), "B2 caller tx: Rollback removes the table");
        }
    }

    static void FileGuard()
    {
        string secretDir = Directory.CreateTempSubdirectory("dnb2s-").FullName;
        string secret = Path.Combine(secretDir, "secret.txt");
        File.WriteAllText(secret, "TOP-SECRET-CONTENT");
        try
        {
            // Another file: refused with the 12-byte frame, never its content.
            using (var f = new LoadNps())
            {
                f.AskPath = secret;
                Watch(f);
                using var c = f.Open();
                var e = Catch(() => c.LoadRows("ICX_B2_FG", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
                T.Check(e is SmartWireException && e.Message.Contains("the load helper sent the file"), $"B2 guard: another file is refused: {Show(e)}");
                T.Check(f.LastFrame.SequenceEqual(Protocol_ErrorFrame()) && f.LastFile.Length == 0, "B2 guard: the server got the error frame, no file byte");
                T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_B2_FG")), "B2 guard: the load is rolled back");
                T.Check(Wire155.Scalar(c, "SELECT version()").Contains("Release"), "B2 guard: the connection stays usable");
                T.Check(s_workDir is not null && !Directory.Exists(s_workDir), "B2 guard: the work directory is deleted");
            }
            // An unload during the load: nothing is written.
            using (var f = new LoadNps())
            {
                string target = Path.Combine(secretDir, "unload.txt");
                f.AskUnload = target;
                using var c = f.Open();
                var e = Catch(() => c.LoadRows("ICX_B2_FG", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
                T.Check(e is SmartWireException && e.Message.Contains("unload refused"), $"B2 guard: an unload is refused: {Show(e)}");
                T.Check(!File.Exists(target), "B2 guard: the unload file is not written");
                T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_B2_FG")), "B2 guard: the load with an unload is rolled back");
            }
            // A log file outside the work directory: refused, the load fails.
            using (var f = new LoadNps())
            {
                f.LogDirOverride = secretDir;
                using var c = f.Open();
                var err = new StringWriter();
                var old = Console.Error;
                Console.SetError(err);
                Exception? e;
                try { e = Catch(() => c.LoadRows("ICX_B2_FG", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") })); }
                finally { Console.SetError(old); }
                // Review of PR #1122 (N1): the WARNING must not say that the result does not change.
                T.Check(err.ToString().Contains("refused the server load log") && err.ToString().Contains("The load fails.")
                        && !err.ToString().Contains("does not change"), $"B2 guard: the WARNING of a refused log says that the load fails: {err}");
                T.Check(e is SmartWireException && e.Message.Contains("outside the work directory"), $"B2 guard: a log outside the work directory is refused: {Show(e)}");
                T.Check(!File.Exists(Path.Combine(secretDir, "ICX_B2_FG.nzlog")), "B2 guard: no log file outside the work directory");
                T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_B2_FG")), "B2 guard: the load with a refused log is rolled back");
            }
            // The server did not read the file: no count from it.
            using (var f = new LoadNps())
            {
                f.SkipLoadRequest = true;
                f.InsertedOverride = 1;
                using var c = f.Open();
                var e = Catch(() => c.LoadRows("ICX_B2_FG", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
                T.Check(e is SmartWireException && e.Message.Contains("did not read the client file") && e.Message.Contains("rolled back"), $"B2 guard: a load the server did not read: {Show(e)}");
                var tx = c.BeginTransaction();
                f.Tables[("ADMIN", "ICX_B2_FG2")] = T2(("A", "INTEGER"));
                e = Catch(() => c.LoadRows("ICX_B2_FG2", Rows(new object?[] { 1 })));
                T.Check(e is SmartWireException && e.Message.Contains("call Rollback()"), $"B2 guard: without autocommit the text names Rollback(): {Show(e)}");
                tx.Rollback();
            }
            // After a load the guard is off: a plain external-table read works.
            T.Check(File.ReadAllText(secret) == "TOP-SECRET-CONTENT", "B2 guard: the secret file is unchanged");
        }
        finally { Directory.Delete(secretDir, true); }
    }

    static byte[] Protocol_ErrorFrame() => new byte[] { 0, 0, 0, 2, 0, 2, (byte)'E', (byte)'R', 0, 2, (byte)'O', (byte)'R' };

    static void Names()
    {
        // A plain name folds; a quoted name keeps its case; ß has no
        // single-character upper form and stays.
        using (var f = new LoadNps())
        {
            using var c = f.Open();
            c.LoadRows("icx_b2_straße", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("a", "INTEGER") });
            T.Check(f.Tables.ContainsKey(("ADMIN", "ICX_B2_STRAßE")) && f.Tables[("ADMIN", "ICX_B2_STRAßE")].Cols[0].Name == "A",
                "B2 names: icx_b2_straße loads ICX_B2_STRAßE, column a is A");
            c.LoadRows("\"Mixed\"", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("\"lower\"", "INTEGER") }, schema: "\"S1\"");
            T.Check(f.Tables.ContainsKey(("S1", "Mixed")) && f.Tables[("S1", "Mixed")].Cols[0].Name == "lower", "B2 names: quoted names keep their case");
            c.LoadRows("\"a.b\"", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") });
            T.Check(f.Tables.ContainsKey(("ADMIN", "a.b")), "B2 names: a quoted name with '.' is allowed");
        }
        using (var f = new LoadNps { IdentifierCase = "LOWERCASE" })
        {
            using var c = f.Open();
            c.LoadRows("ICX_Low", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") });
            T.Check(f.Tables.ContainsKey(("ADMIN", "icx_low")), "B2 names: a LOWERCASE server folds to lower case");
        }
        using (var f = new LoadNps { IdentifierCase = "MIXED" })
        {
            using var c = f.Open();
            int n = f.Count;
            var e = Catch(() => c.LoadRows("icx", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }));
            T.Check(e is SmartWireException && e.Message.Contains("identifier_case"), $"B2 names: an unknown identifier_case is the catalog error: {Show(e)}");
            T.Check(!f.SeenAfter(n).Any(s => s.StartsWith("CREATE") || s.StartsWith("INSERT") || s == "BEGIN"), "B2 names: no CREATE, INSERT or BEGIN after an unknown case");
        }
        // A view is not a target.
        using (var f = new LoadNps())
        {
            f.Tables[("ADMIN", "V1")] = new LoadNps.Table { RelType = "VIEW", Cols = new() { ("A", "INTEGER") } };
            using var c = f.Open();
            var e = Catch(() => c.LoadRows("v1", Rows(new object?[] { 1 })));
            T.Check(e is ArgumentException && e.Message.Contains("is a VIEW"), $"B2 names: a view is refused: {Show(e)}");
            e = Catch(() => c.LoadRows("nope", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }, create: SmartWireLoadCreate.Never));
            T.Check(e is SmartWireException { SqlState: "42P01" }, $"B2 names: create Never with no table: {Show(e)}");
        }
    }

    static void Refusals()
    {
        using var f = new LoadNps();
        using var c = f.Open();
        int n = f.Count;
        var cases = new (string Table, string? Schema, string Col, string What)[]
        {
            ("\"\"", null, "A", "an empty quoted table name"),
            ("a\"b", null, "A", "a plain table name with a quote"),
            ("\"abc", null, "A", "an incomplete quoted name"),
            ("\"a\"b\"", null, "A", "a quoted name with a lone quote"),
            ("sales.orders", null, "A", "a plain dotted table name"),
            ("t", "s.x", "A", "a plain dotted schema name"),
            ("t", null, "a.b", "a plain dotted column name"),
            ("t", null, "x\"y", "a column name with a quote"),
        };
        foreach (var (t, s, col, what) in cases)
        {
            var e = Catch(() => c.LoadRows(t, Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { (col, "INTEGER") }, schema: s));
            T.Check(e is ArgumentException, $"B2 refusal: {what} ({t}) is refused: {Show(e)}");
        }
        T.Check(f.Count == n, $"B2 refusal: no statement was sent ({string.Join(" | ", f.SeenAfter(n))})");
        var a = Catch(() => c.LoadRows("t", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER") }, maxErrors: -1));
        T.Check(a is ArgumentOutOfRangeException, $"B2 refusal: maxErrors -1: {Show(a)}");
        a = Catch(() => c.LoadRows("t", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("A", "INTEGER; DROP TABLE x") }));
        T.Check(a is ArgumentException && f.Count == n, $"B2 refusal: a column type that is not a type: {Show(a)}");
    }

    static void Duplicates()
    {
        string dir = Directory.CreateTempSubdirectory("dnb2d-").FullName;
        try
        {
            using var f = new LoadNps();
            using var c = f.Open();
            int n = f.Count;
            var e1 = Catch(() => c.LoadRows("t", Rows(new object?[] { 1, 2 }), new SmartWireLoadColumn[] { "a", "A" }));
            var maps = new List<IReadOnlyDictionary<string, object?>> { new Dictionary<string, object?> { ["a"] = 1, ["A"] = 2 } };
            var e2 = Catch(() => c.LoadRows("t", maps));
            string csv = Path.Combine(dir, "dup.csv");
            File.WriteAllText(csv, "a,a\n1,2\n");
            var e3 = Catch(() => c.LoadCsv("t", csv));
            T.Check(e1 is ArgumentException && e1.Message.Contains("the same name") && e2 is ArgumentException && e3 is ArgumentException,
                $"B2 duplicates: refused: {Show(e1)} / {Show(e2)} / {Show(e3)}");
            T.Check(!f.SeenAfter(n).Any(s => s.StartsWith("CREATE") || s.StartsWith("INSERT") || s == "BEGIN" || s.Contains("_v_relation_column")),
                "B2 duplicates: refused before the catalog read, CREATE and INSERT");
        }
        finally { Directory.Delete(dir, true); }
    }

    static void EmptyLoad()
    {
        using var f = new LoadNps();
        using var c = f.Open();
        int n = f.Count;
        var e = Catch(() => c.LoadRows("icx_e", new List<object?[]>(), new SmartWireLoadColumn[] { "a", ("b", "INTEGER") }));
        T.Check(e is ArgumentException && e.Message.Contains("column A has no value"), $"B2 empty: an untyped column of an empty load: {Show(e)}");
        T.Check(!f.SeenAfter(n).Any(s => s.StartsWith("CREATE")), "B2 empty: no CREATE TABLE");
        var r = c.LoadRows("icx_e", new List<object?[]>(), new SmartWireLoadColumn[] { ("a", "INTEGER") });
        T.Check(r.Sent == 0 && r.Inserted == 0 && r.Created && !f.SeenAfter(n).Any(s => s.StartsWith("INSERT")), $"B2 empty: typed columns create the table and send no INSERT: {r}");
    }

    static void Escapes()
    {
        using var f = new LoadNps();
        f.Tables[("ADMIN", "ICX_ESC")] = T2(("V", "CHARACTER VARYING(20)"), ("N", "NATIONAL CHARACTER VARYING(20)"));
        using var c = f.Open();
        var vals = new[] { null, "", "\\", "|", "\r", "\n", "\\N", "NULL", "a\tb" };
        var r = c.LoadRows("ICX_ESC", vals.Select(v => new object?[] { v, v }).ToList());
        string file = Encoding.Latin1.GetString(f.LastFile);
        T.Check(file == "\\N|\\N\n|\n\\\\|\\\\\n\\||\\|\n\\\r|\\\r\n\\\n|\\\n\n\\\\N|\\\\N\nNULL|NULL\na\tb|a\tb\n", $"B2 escapes: the file: {file.Replace("\r", "<CR>").Replace("\n", "<LF>")}");
        var back = f.Tables[("ADMIN", "ICX_ESC")].Rows.Select(x => x[0]).ToList();
        T.Check(r.Inserted == vals.Length && back.SequenceEqual(vals), $"B2 escapes: every value loads back: {string.Join(",", back.Select(b => b ?? "<null>"))}");
    }

    static void Values()
    {
        using var f = new LoadNps();
        f.Tables[("ADMIN", "ICX_VAL")] = T2(("R", "REAL"), ("N", "NUMERIC(20,10)"), ("T", "NATIONAL CHARACTER VARYING(9)"));
        using var c = f.Open();
        int n = f.Count;
        foreach (var (row, why) in new (object?[], string)[]
        {
            (new object?[] { double.PositiveInfinity, null, null }, "cannot load into REAL"),
            (new object?[] { null, null, "a\0b" }, "U+0000"),
            (new object?[] { null, null, new DateTimeOffset(2024, 1, 1, 0, 0, 0, TimeSpan.FromHours(2)) }, "offset"),
            (new object?[] { null, null, new DateTime(2024, 1, 1).AddTicks(1) }, "microsecond"),
            (new object?[] { null, null, new object() }, "cannot load"),
            (new object?[] { null, double.NaN, null }, "NaN or infinity"),
        })
        {
            var e = Catch(() => c.LoadRows("ICX_VAL", Rows(row)));
            T.Check(e is SmartWireException && e.Message.Contains("row 1") && e.Message.Contains(why), $"B2 values: {why}: {Show(e)}");
            T.Check(e is not null && !e.Message.Contains("Infinity") && !e.Message.Contains("a\0b"), $"B2 exception privacy: the value is not in the message: {Show(e)}");
        }
        T.Check(!f.SeenAfter(n).Any(s => s.StartsWith("INSERT")), "B2 values: a refused value sends no INSERT");
        c.LoadRows("ICX_VAL", Rows(new object?[] { 1e-7, 1e-7, "x" }));
        T.Check(Encoding.ASCII.GetString(f.LastFile) == "1E-07|0.0000001|x\n", $"B2 values: shortest for REAL, positional for NUMERIC: {Encoding.ASCII.GetString(f.LastFile)}");
        var k = Catch(() => c.LoadRows("icx_kind", Rows(new object?[] { 1 }, new object?[] { "a" }), new SmartWireLoadColumn[] { "a" }));
        T.Check(k is ArgumentException && k.Message.Contains("holds integer and text"), $"B2 values: a kind conflict in LoadRows names the column: {Show(k)}");
        c.LoadRows("icx_merge", Rows(new object?[] { 1 }, new object?[] { 2.5m }, new object?[] { 123456789012L }), new SmartWireLoadColumn[] { "a" });
        T.Check(f.LastCreate!.Contains("\"A\" NUMERIC(13,1)"), $"B2 values: integer + decimal merge to NUMERIC: {f.LastCreate}");
    }

    static void Csv()
    {
        string dir = Directory.CreateTempSubdirectory("dnb2c-").FullName;
        try
        {
            using var f = new LoadNps();
            using var c = f.Open();
            string p = Path.Combine(dir, "a.csv");
            // BOM, CRLF, an empty line, a quoted field with the delimiter, a
            // doubled quote and a line end, a quoted and an unquoted empty
            // field, and a column that is an integer until its last row.
            File.WriteAllBytes(p, Encoding.UTF8.GetBytes("\uFEFFid,name,code\r\n1,\"a,b\",7\r\n\r\n2,\"say \"\"hi\"\"\nthere\",8\n3,,\"\"\n4,\"\",x9\n"));
            var r = c.LoadCsv("icx_csv", p);
            T.Check(r.Sent == 4 && r.Inserted == 4, $"B2 csv: {r}");
            T.Check(f.LastCreate == "CREATE TABLE \"ADMIN\".\"ICX_CSV\" (\"ID\" BIGINT, \"NAME\" NVARCHAR(14), \"CODE\" NVARCHAR(2)) DISTRIBUTE ON RANDOM",
                $"B2 csv: every row decides the type (x9 makes CODE text): {f.LastCreate}");
            var rows = f.Tables[("ADMIN", "ICX_CSV")].Rows;
            T.Check(rows[1][1] == "say \"hi\"\nthere" && rows[2][1] is null && rows[2][2] == "" && rows[3][1] == "",
                $"B2 csv: quotes, line ends, NULL and the empty string: {string.Join(" / ", rows.Select(x => string.Join(",", x.Select(v => v ?? "<null>"))))}");
            // A bad row names its CSV line.
            f.Tables[("ADMIN", "ICX_CSV2")] = T2(("ID", "INTEGER"), ("D", "DATE"));
            string q = Path.Combine(dir, "b.csv");
            File.WriteAllText(q, "id,d\n1,2024-01-01\n\n2,2024-13-45\n");
            var e = Catch(() => c.LoadCsv("icx_csv2", q)) as SmartWireException;
            T.Check(e is { SqlState: "22000" } && e.BadRows.Count == 1 && e.BadRows[0].Line == 4 && e.BadRows[0].Column == "D",
                $"B2 csv: the bad row names line 4: {Show(e)}");
            // Errors that name the line; no statement for them.
            int n = f.Count;
            File.WriteAllText(q, "id,d\n1\n");
            var e2 = Catch(() => c.LoadCsv("icx_csv2", q));
            File.WriteAllText(q, "id,d\n1,\"x\"y\n");
            var e3 = Catch(() => c.LoadCsv("icx_csv2", q));
            File.WriteAllBytes(q, new byte[] { (byte)'i', (byte)'d', (byte)'\n', 0xFF, (byte)'\n' });
            var e4 = Catch(() => c.LoadCsv("t9", q, columns: new SmartWireLoadColumn[] { "a" }));
            T.Check(e2 is ArgumentException && e2.Message.Contains("line 2"), $"B2 csv: a short record names its line: {Show(e2)}");
            T.Check(e3 is ArgumentException && e3.Message.Contains("follows a closing quote"), $"B2 csv: text after a closing quote: {Show(e3)}");
            T.Check(e4 is SmartWireException && e4.Message.Contains("not utf-8"), $"B2 csv: a byte that is not UTF-8: {Show(e4)}");
            T.Check(!f.SeenAfter(n).Any(s => s.StartsWith("INSERT")), "B2 csv: no INSERT for a refused file");
            var e5 = Catch(() => c.LoadCsv("t", q, delimiter: '"'));
            T.Check(e5 is ArgumentException, $"B2 csv: the quote and the delimiter must differ: {Show(e5)}");
        }
        finally { Directory.Delete(dir, true); }
    }

    // A row of bulk-load.json, not code, decides the type of a new column.
    static void TypeRuleIsData()
    {
        var node = JsonNode.Parse(Encoding.UTF8.GetString(LoadRules.ShippedBytes()))!;
        var rules = node["type_rules"]!.AsArray();
        rules.Add(JsonNode.Parse("""{"rule_order": 5, "is_active": true, "status": "enabled", "min_nps": "7.2", "max_nps": null, "kind": "integer", "template": "INTEGER", "limits": [{"stat": "min_value", "min": -2147483648}, {"stat": "max_value", "max": 2147483647}], "source": "test", "first_seen": null, "last_confirmed": null, "reason_excluded": null, "notes": null}"""));
        LoadRules.TestOverride = LoadRules.Parse(node.ToJsonString());
        try
        {
            using var f = new LoadNps();
            using var c = f.Open();
            c.LoadRows("icx_rule", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { "a" });
            T.Check(f.LastCreate!.Contains("\"A\" INTEGER"), $"B2 data: an inserted type rule changes CREATE TABLE: {f.LastCreate}");
            c.LoadRows("icx_rule2", Rows(new object?[] { 3000000000L }), new SmartWireLoadColumn[] { "a" });
            T.Check(f.LastCreate!.Contains("\"A\" BIGINT"), $"B2 data: a value outside the limits takes the next rule: {f.LastCreate}");
        }
        finally { LoadRules.TestOverride = null; }
    }

    static void WindowsPaths()
    {
        T.Check(BulkLoad.NoVerbatimPrefix(@"\\?\C:\Users\a\AppData\Local\Temp\smartwire-load-x") == @"C:\Users\a\AppData\Local\Temp\smartwire-load-x",
            "B2 windows: the \\\\?\\ prefix is removed");
        T.Check(BulkLoad.NoVerbatimPrefix(@"\\?\UNC\srv\share\d") == @"\\srv\share\d", "B2 windows: the \\\\?\\UNC\\ prefix gives \\\\server");
        T.Check(BulkLoad.NoVerbatimPrefix("/tmp/x") == "/tmp/x", "B2 windows: a Unix path is unchanged");
        // WINDOWS CONTAINMENT (review of #1126): a \\?\ prefix goes before the
        // resolve and again after it, so a '..' in a prefixed path cannot
        // pass the inside-root check. Also a root given with the prefix.
        {
            string croot = Path.GetFullPath(Directory.CreateTempSubdirectory("dnb2w-").FullName);
            try
            {
                char sep = Path.DirectorySeparatorChar;
                var w = new WireProtocol { LocalDataDir = @"\\?\" + croot };
                var esc = w.CheckExtPathForTest(@"\\?\" + croot + sep + ".." + sep + "outside" + sep + "x.nzlog", out var why);
                T.Check(esc is null && why is not null && why.Contains("outside the configured LocalDataDir"),
                    $"B2 windows containment: a '..' in a \\\\?\\ path is refused: {esc} / {why}");
                var okp = w.CheckExtPathForTest(@"\\?\" + croot + sep + "sub" + sep + ".." + sep + "a.nzlog", out var why2);
                T.Check(okp == Path.Combine(croot, "a.nzlog"), $"B2 windows containment: a prefixed path inside the root is checked in its normal form: {okp} / {why2}");
                T.Check(WireProtocol.NormalFullPath(@"\\?\" + croot + sep + "a" + sep + ".." + sep + "b") == Path.Combine(croot, "b"),
                    "B2 windows containment: the normal form has no prefix and no '..'");
            }
            finally { Directory.Delete(croot, true); }
        }
        // The work directory inside LocalDataDir, joined with the platform separator.
        string root = Directory.CreateTempSubdirectory("dnb2r-").FullName;
        try
        {
            using var f = new LoadNps();
            Watch(f);
            using var c = f.Open($";LocalDataDir={root}");
            var r = c.LoadRows("icx_ldd", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("a", "INTEGER") });
            string file = System.Text.RegularExpressions.Regex.Match(f.LastInsert!, "FROM EXTERNAL '((?:[^']|'')*)'").Groups[1].Value;
            T.Check(r.Inserted == 1 && s_workDir is not null && Path.GetDirectoryName(s_workDir) == Path.GetFullPath(root).TrimEnd(Path.DirectorySeparatorChar),
                $"B2 windows: the work directory is inside LocalDataDir: {s_workDir}");
            T.Check(!file.StartsWith(@"\\?\") && file == Path.Combine(s_workDir!, "rows.txt"), $"B2 windows: the SQL path is a platform path with no \\\\?\\ prefix: {file}");
            T.Check(s_dirPrivate && s_filePrivate, "B2 LocalDataDir: the work directory is 0700 and the file 0600");
            T.Check(!Directory.EnumerateFileSystemEntries(root).Any(), "B2 windows: nothing is left in LocalDataDir");
        }
        finally { Directory.Delete(root, true); }
    }

    // CANCEL CLEANUP RULE: a cancel during the INSERT. The server then sends
    // a log frame and the error. The work directory stays until the drain to
    // 'Z' ends (the log lands in it, with no WARNING), the connection stays
    // open, and no work directory is left.
    static void CancelCleanup()
    {
        using var f = new LoadNps { WaitCancel = true };
        Watch(f);
        using var c = f.Open();
        using var cts = new CancellationTokenSource();
        f.BeforeLog = () => cts.Cancel();
        var err = new StringWriter();
        var old = Console.Error;
        Console.SetError(err);
        Exception? e;
        try { e = Catch(() => c.LoadRowsAsync("icx_cancel", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("a", "INTEGER") }, cancellationToken: cts.Token).GetAwaiter().GetResult()); }
        finally { Console.SetError(old); }
        T.Check(f.Cancels >= 1 && e is SmartWireException or OperationCanceledException, $"B2 cancel: the load fails after the cancel: {Show(e)}");
        T.Check(!err.ToString().Contains("skipped the server load log"), $"B2 cancel: the log lands in the work directory during the drain: {err}");
        T.Check(c.State == System.Data.ConnectionState.Open && Wire155.Scalar(c, "SELECT version()").Contains("Release"), "B2 cancel: the connection stays open and usable");
        T.Check(s_workDir is not null && !Directory.Exists(s_workDir), "B2 cancel: no work directory is left");
        T.Check(!f.Tables.ContainsKey(("ADMIN", "ICX_CANCEL")), "B2 cancel: the load is rolled back");
    }

    // #513: a log that cannot be written is a WARNING, never an error, and
    // never stops the read before 'Z'.
    static void LogWriteFailure()
    {
        using var f = new LoadNps();
        Watch(f);
        f.Tables[("ADMIN", "ICX_LOG")] = T2(("A", "INTEGER"));
        f.BeforeLog = () => Directory.Delete(s_workDir!, true);
        using var c = f.Open();
        var err = new StringWriter();
        var old = Console.Error;
        Console.SetError(err);
        SmartWireLoadResult? r = null;
        Exception? e;
        try { e = Catch(() => r = c.LoadRows("ICX_LOG", Rows(new object?[] { 1 }, new object?[] { "x" }), maxErrors: 1)); }
        finally { Console.SetError(old); }
        T.Check(e is null && r is { Inserted: 1, Rejected: 1 }, $"B2 log failure: the load ends with its count: {Show(e)} {r}");
        T.Check(err.ToString().Contains("skipped the server load log"), $"B2 log failure: a WARNING names the log: {err}");
        T.Check(Wire155.Scalar(c, "SELECT version()").Contains("Release"), "B2 log failure: the connection stays usable");
    }

    // Windows and macOS (the portable open, forced here on Linux): with
    // LocalDataDir set, the server log of the load lands in the work
    // directory, a subdirectory of LocalDataDir, so the bad rows are named.
    // Found by the live run on Windows: the #122 rule skipped every such log.
    // The guard: a work directory that became a link gets no log.
    static void PortableLog()
    {
        WireProtocol.ForcePortableOpen = true;
        string root = Directory.CreateTempSubdirectory("dnb2p-").FullName;
        // The link target is inside LocalDataDir: the real-path check of the
        // root passes, so only the check of the work directory can stop it.
        string outside = Directory.CreateDirectory(Path.Combine(root, "other")).FullName;
        string? moved = null;
        try
        {
            for (int swap = 0; swap < 3; swap++)
            {
                using var f = new LoadNps();
                Watch(f);
                f.Tables[("ADMIN", "ICX_PLOG")] = T2(("A", "INTEGER"));
                if (swap == 1)
                    f.BeforeLog = () =>
                    {
                        moved = s_workDir + ".moved";
                        Directory.Move(s_workDir!, moved);
                        Directory.CreateSymbolicLink(s_workDir!, outside);
                    };
                using var c = f.Open($";LocalDataDir={root}");
                if (swap == 2)
                    // The race: the work directory becomes a link after the
                    // path checks and before the open.
                    WireProtocol.ExtTestBeforeOpen = p =>
                    {
                        if (!p.EndsWith(".nzlog", StringComparison.Ordinal)) return;
                        moved = s_workDir + ".moved";
                        Directory.Move(s_workDir!, moved);
                        Directory.CreateSymbolicLink(s_workDir!, outside);
                    };
                var err = new StringWriter();
                var old = Console.Error;
                Console.SetError(err);
                SmartWireLoadResult? r = null;
                Exception? e;
                try { e = Catch(() => r = c.LoadRows("ICX_PLOG", Rows(new object?[] { 1 }, new object?[] { "x" }), maxErrors: 1)); }
                finally { Console.SetError(old); }
                if (swap == 0)
                {
                    T.Check(e is null && r is { Inserted: 1, Rejected: 1 } && r.BadRows.Count == 1 && r.BadRows[0].Row == 2,
                        $"B2 portable open: the log in the work directory names the bad row: {Show(e)} {r}");
                    T.Check(!err.ToString().Contains("skipped the server load log"), $"B2 portable open: the log is not skipped: {err}");
                    // LOCAL_DATA_DIR LOGS OFF LINUX (review of jdbc #1117): with
                    // max_errors 0 the bad-rows error names the row.
                    var z = Catch(() => c.LoadRows("ICX_PLOG", Rows(new object?[] { 3 }, new object?[] { "y" })));
                    T.Check(z is SmartWireException { SqlState: "22000" } zs && zs.BadRows.Count == 1 && zs.BadRows[0].Row == 2 && zs.Message.Contains("row 2 (column A"),
                        $"B2 portable open: max_errors 0 gives the bad-rows error naming row 2: {Show(z)}");
                }
                else if (swap == 2)
                {
                    T.Check(err.ToString().Contains("the work directory of the load became a link"),
                        $"B2 portable open: a work directory that became a link during the open is refused: {Show(e)} {err}");
                    T.Check(Directory.EnumerateFiles(outside).All(x => new FileInfo(x).Length == 0),
                        "B2 portable open: no log byte is written through the link");
                    WireProtocol.ExtTestBeforeOpen = null;
                }
                else
                {
                    T.Check(err.ToString().Contains("skipped the server load log"),
                        $"B2 portable open: a work directory that became a link gets no log: {Show(e)} {err}");
                    T.Check(!Directory.EnumerateFileSystemEntries(outside).Any(), "B2 portable open: nothing is written through the link into another directory of LocalDataDir");
                }
                T.Check(Wire155.Scalar(c, "SELECT version()").Contains("Release"), $"B2 portable open ({swap}): the connection stays usable");
            }
        }
        finally
        {
            WireProtocol.ForcePortableOpen = false;
            WireProtocol.ExtTestBeforeOpen = null;
            if (moved is not null && Directory.Exists(moved)) Directory.Delete(moved, true);
            Directory.Delete(root, true);
        }
    }

    // Review of PR #1122: S1 (a token cancel keeps the bad rows), N3 (an
    // unreadable log never hides the server error), and LOG PRIVACY (no row
    // value in a WARNING).
    static void Review1122()
    {
        // S1: the token fires after the server has checked the rows and
        // logged row 2 as bad. The Task is Canceled, and its exception
        // carries the bad row and RowsSent.
        using (var f = new LoadNps { WaitCancel = true })
        {
            f.Tables[("ADMIN", "ICX_B2_TOK")] = T2(("A", "INTEGER"));
            using var c = f.Open();
            using var cts = new CancellationTokenSource();
            f.BeforeLog = () => cts.Cancel();
            var t = c.LoadRowsAsync("ICX_B2_TOK", Rows(new object?[] { 1 }, new object?[] { "x" }), maxErrors: 5, cancellationToken: cts.Token);
            Exception? e = Catch(() => t.GetAwaiter().GetResult());
            T.Check(t.IsCanceled && e is OperationCanceledException, $"B2 token cancel: the Task is Canceled: {t.Status} {Show(e)}");
            T.Check(e is SmartWireLoadCanceledException { RowsSent: 2 } le && le.BadRows.Count == 1 && le.BadRows[0].Row == 2 && le.BadRows[0].Column == "A",
                $"B2 token cancel: the exception carries the logged bad row and RowsSent: {Show(e)}");
            T.Check(Wire155.Scalar(c, "SELECT version()").Contains("Release"), "B2 token cancel: the connection stays usable");
        }
        // A server error with no logged bad row still carries RowsSent.
        using (var f = new LoadNps { ErrorAfterLoad = "ERROR:  disk full" })
        {
            f.Tables[("ADMIN", "ICX_B2_RS")] = T2(("A", "INTEGER"));
            using var c = f.Open();
            var e = Catch(() => c.LoadRows("ICX_B2_RS", Rows(new object?[] { 1 }, new object?[] { 2 }), maxErrors: 5));
            T.Check(e is SmartWireException { RowsSent: 2 } se && se.BadRows.Count == 0 && se.Message.Contains("disk full"),
                $"B2 server error: RowsSent is attached: {Show(e)}");
        }
        // N3: the log cannot be read. The server error stays the error, and
        // a WARNING names the log.
        try
        {
            BulkLoad.BeforeReadLogHook = File.Delete;
            using (var f = new LoadNps { ErrorAfterLoad = "ERROR:  disk full" })
            {
                f.Tables[("ADMIN", "ICX_B2_RL")] = T2(("A", "INTEGER"));
                using var c = f.Open();
                var err = new StringWriter();
                var old = Console.Error;
                Console.SetError(err);
                Exception? e;
                try { e = Catch(() => c.LoadRows("ICX_B2_RL", Rows(new object?[] { 1 }, new object?[] { "x" }), maxErrors: 5)); }
                finally { Console.SetError(old); }
                T.Check(e is SmartWireException && e.Message.Contains("disk full"), $"B2 unreadable log: the server error stays the error: {Show(e)}");
                T.Check(err.ToString().Contains("cannot read the server load log"), $"B2 unreadable log: a WARNING names the log: {err}");
            }
            using (var f = new LoadNps())
            {
                f.Tables[("ADMIN", "ICX_B2_RL")] = T2(("A", "INTEGER"));
                using var c = f.Open();
                var err = new StringWriter();
                var old = Console.Error;
                Console.SetError(err);
                SmartWireLoadResult? r = null;
                Exception? e;
                try { e = Catch(() => r = c.LoadRows("ICX_B2_RL", Rows(new object?[] { 1 }, new object?[] { "x" }), maxErrors: 5)); }
                finally { Console.SetError(old); }
                T.Check(e is null && r is { Inserted: 1, Rejected: 1 }, $"B2 unreadable log: the load result stays: {Show(e)} {r}");
            }
        }
        finally { BulkLoad.BeforeReadLogHook = null; }
        // SPARSE CSV LINE MAP: one entry per change of the record-to-line
        // step, not one per record.
        var map = new CsvLineMap();
        for (long l = 2; l <= 100001; l++) map.Add(l);
        T.Check(map.Entries == 1 && map.LineOf(1) == 2 && map.LineOf(50000) == 50001 && map.LineOf(100000) == 100001 && map.LineOf(100001) is null && map.LineOf(0) is null,
            $"B2 line map: 100000 plain records keep 1 entry ({map.Entries})");
        var sparse = new CsvLineMap();
        long[] lines = { 2, 3, 5, 6, 9, 10, 11 };
        foreach (var l in lines) sparse.Add(l);
        T.Check(sparse.Entries == 3 && lines.Select((l, i) => sparse.LineOf(i + 1) == l).All(x => x),
            $"B2 line map: a skipped line and a line break each add one entry ({sparse.Entries})");
        // RULE KEYS: a key or a value of bulk-load.json that the reader does
        // not implement is an error, never a silent hard-coded behaviour.
        foreach (var (edit, word) in new (Action<JsonNode>, string)[]
        {
            (n => n["csv_rules"]!["trim_fields"] = true, "trim_fields"),
            (n => n["csv_rules"]!["unquoted_empty"] = "empty_string", "unquoted_empty"),
            (n => n["csv_rules"]!["quoted_empty"] = "null", "quoted_empty"),
            (n => n["csv_rules"]!["record_ends"] = new JsonArray("\n"), "record_ends"),
            (n => n["csv_rules"]!["encoding"] = "latin1", "csv_rules.encoding"),
            (n => n["csv_rules"]!["conflict_kind"] = "blob", "conflict_kind"),
            (n => n["escape_rules"]!["quote"] = "\"", "quote"),
            (n => n["column_encodings"]![0]!["encoding"] = "ebcdic", "ebcdic"),
            (n => n["float_text_rules"]![0]!["form"] = "scientific", "scientific"),
            (n => n["text_rules"]![0]!["kind"] = "bytes", "bytes"),
        })
        {
            var node = JsonNode.Parse(Encoding.UTF8.GetString(LoadRules.ShippedBytes()))!;
            edit(node);
            var e = Catch(() => LoadRules.Parse(node.ToJsonString()));
            T.Check(e is SmartWireException && e.Message.Contains(word) && e.Message.Contains("does not implement"), $"B2 rule keys: {word} is refused: {Show(e)}");
        }
        T.Check(Catch(() => LoadRules.Parse(Encoding.UTF8.GetString(LoadRules.ShippedBytes()))) is null, "B2 rule keys: the shipped file passes");
        // NAME TRIM: blanks around a plain name are not part of it, in the
        // one fold function, so the catalog and the load agree; a quoted
        // name keeps the blanks inside its quotes.
        var doc = CatalogQueries.Shipped;
        T.Check(doc.FoldName("UPPERCASE", " id\t") == "ID" && doc.FoldName("UPPERCASE", "  \" a b \"  ") == " a b ",
            "B2 name trim: the fold drops blanks around a name, a quoted name keeps its inner blanks");
        using (var f = new LoadNps())
        {
            using var c = f.Open();
            string dir = Directory.CreateTempSubdirectory("dnb2t-").FullName;
            try
            {
                string p = Path.Combine(dir, "t.csv");
                // A CSV quote is not an SQL quote: the field """ Q """ holds the SQL name " Q ".
                File.WriteAllText(p, "id, name ,\"\"\" Q \"\"\"\n1,a,b\n");
                var r = c.LoadCsv(" icx_trim ", p);
                T.Check(r.Inserted == 1 && f.LastCreate == "CREATE TABLE \"ADMIN\".\"ICX_TRIM\" (\"ID\" BIGINT, \"NAME\" NVARCHAR(1), \" Q \" NVARCHAR(1)) DISTRIBUTE ON RANDOM",
                    $"B2 name trim: the CSV header gives ID, NAME and \" Q \": {f.LastCreate}");
                var e = Catch(() => c.LoadRows(" sales.orders ", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("a", "INTEGER") }));
                T.Check(e is ArgumentException && e.Message.Contains("a plain name must not hold a '.'"), $"B2 name trim: a dotted name with blanks is still refused: {Show(e)}");
                var b = Catch(() => c.LoadRows("   ", Rows(new object?[] { 1 }), new SmartWireLoadColumn[] { ("a", "INTEGER") }));
                T.Check(b is ArgumentException && b.Message.Contains("only blanks"), $"B2 name trim: a name of blanks is refused: {Show(b)}");
            }
            finally { Directory.Delete(dir, true); }
        }
        // EXCEPTION PRIVACY: the bad-rows error names row, column, type and
        // the error class; the field value is only in BadRows.
        using (var f = new LoadNps())
        {
            f.Tables[("ADMIN", "ICX_B2_PRIV")] = T2(("A", "INTEGER"));
            using var c = f.Open();
            var e = Catch(() => c.LoadRows("ICX_B2_PRIV", Rows(new object?[] { 1 }, new object?[] { "secret4711" })));
            T.Check(e is SmartWireException { SqlState: "22000" } se && se.Message.Contains("row 2 (column A, INTEGER): bad integer")
                    && !se.Message.Contains("secret4711") && se.BadRows[0].Reason.Contains("secret4711"),
                $"B2 exception privacy: the 22000 message has no field value: {Show(e)}");
        }
        T.Check(BulkLoad.ErrorClass("month greater than 12, \"2024-13-45\"[0x0a<LF>]") == "month greater than 12"
                && BulkLoad.ErrorClass("contents of field, \"\"[x]") == "contents of field" && BulkLoad.ErrorClass("value too long") == "value too long",
            "B2 exception privacy: the error class stops before the quoted field");
        // LOG PRIVACY: the WARNING names row, column and type, never the
        // value; DebugLog and BadRows keep the full server reason.
        using (var f = new LoadNps())
        {
            f.Tables[("ADMIN", "ICX_B2_PRIV")] = T2(("A", "INTEGER"));
            using var c = f.Open();
            var err = new StringWriter();
            var old = Console.Error;
            var debug = new List<string>();
            var oldDebug = SmartWireConnection.DebugLog;
            SmartWireConnection.DebugLog = l => { lock (debug) debug.Add(l); };
            Console.SetError(err);
            SmartWireLoadResult? r = null;
            try { r = c.LoadRows("ICX_B2_PRIV", Rows(new object?[] { 1 }, new object?[] { "secret4711" }), maxErrors: 5); }
            finally { Console.SetError(old); SmartWireConnection.DebugLog = oldDebug; }
            T.Check(err.ToString().Contains("rows rejected") && err.ToString().Contains("row 2") && !err.ToString().Contains("secret4711"),
                $"B2 log privacy: the WARNING has no row value: {err}");
            T.Check(r is { Rejected: 1 } && r.BadRows[0].Reason.Contains("secret4711") && debug.Any(l => l.Contains("bad rows") && l.Contains("secret4711")),
                "B2 log privacy: BadRows and DebugLog keep the full reason");
        }
    }

    static void Async()
    {
        using var f = new LoadNps();
        using var c = f.Open();
        var maps = new List<IReadOnlyDictionary<string, object?>>
        {
            new Dictionary<string, object?> { ["id"] = 1, ["name"] = "a" },
            new Dictionary<string, object?> { ["id"] = 2, ["name"] = null },
        };
        var r = c.LoadRowsAsync("icx_async", maps).GetAwaiter().GetResult();
        T.Check(r.Inserted == 2 && f.LastCreate == "CREATE TABLE \"ADMIN\".\"ICX_ASYNC\" (\"ID\" BIGINT, \"NAME\" NVARCHAR(1)) DISTRIBUTE ON RANDOM",
            $"B2 async: mapping rows: {r} {f.LastCreate}");
        maps.Add(new Dictionary<string, object?> { ["id"] = 3, ["other"] = 1 });
        var e = Catch(() => c.LoadRows("icx_async", maps));
        T.Check(e is ArgumentException && e.Message.Contains("row 3"), $"B2 async: a row with other keys is refused: {Show(e)}");
    }
}
