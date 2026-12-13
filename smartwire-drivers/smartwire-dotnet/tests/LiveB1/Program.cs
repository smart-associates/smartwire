// Live proof of batch B1 on each host of SMARTWIRE_TEST_HOSTS: names (a plain
// lower-case name finds the upper-case object, ß stays ß, a quoted name keeps
// its case), the render hardening, DbTransaction commit and rollback, OnConnect,
// pool stats, StatusMessage, CommandType.StoredProcedure and the nested block
// comment. Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD
// and SMARTWIRE_TEST_DB. Makes only ICX_DOTNET_B1_* objects in the schema of the
// test user and drops them; at the end it checks that none is left. Every
// query is tiny.
using System.Data;
using SmartAssociates.SmartWire;

string hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS") ?? "";
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (hosts.Length == 0 || db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB"); return 2; }
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }
void Info(string what) => Console.WriteLine($"host {hostNo}: info {what}");
static string Err(Action a) { try { a(); return "OK"; } catch (Exception e) { return e.GetType().Name + ": " + e.Message.Split('\n')[0]; } }
static void Run(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
static object? One(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }

foreach (var host in hosts.Split(','))
{
    hostNo++;
    string cs = $"Host={host};Database={db};Username={user};Password={pass}";
    using var c = new SmartWireConnection(cs);
    c.Open();
    var cat = c.Catalog;
    string S = (string)One(c, "SELECT CURRENT_SCHEMA")!;
    string[] drop = { "DROP VIEW ICX_DOTNET_B1_VC", "DROP PROCEDURE ICX_DOTNET_B1_P(INTEGER)", "DROP TABLE ICX_DOTNET_B1_T", "DROP TABLE ICX_DOTNET_B1_STRAßE",
        "DROP TABLE \"ICX_dotnet_B1_Mixed\"", "DROP TABLE ICX_DOTNET_B1_TX" };
    foreach (var d in drop) Err(() => Run(c, d));
    try
    {
        Run(c, "CREATE TABLE ICX_DOTNET_B1_T (ID INTEGER NOT NULL, NAME VARCHAR(20) DEFAULT 'a;b') DISTRIBUTE ON (ID)");
        Run(c, "CREATE TABLE icx_dotnet_b1_straße (A INTEGER) DISTRIBUTE ON (A)");
        Run(c, "CREATE TABLE \"ICX_dotnet_B1_Mixed\" (A INTEGER) DISTRIBUTE ON (A)");
        Run(c, "CREATE TABLE ICX_DOTNET_B1_TX (A INTEGER) DISTRIBUTE ON RANDOM");
        Run(c, "CREATE OR REPLACE PROCEDURE ICX_DOTNET_B1_P(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\nDECLARE n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC");

        // ---- names --------------------------------------------------------------
        Check(cat.GetIdentifierCase() == "UPPERCASE", $"identifier_case is {cat.GetIdentifierCase()}");
        string lowS = S.ToLowerInvariant();
        Check(cat.Columns(lowS, "icx_dotnet_b1_t").Rows.Count == 2, "Columns(lower-case schema, lower-case table) finds the upper-case table");
        var tb = cat.Tables(schemaPattern: lowS, tablePattern: "icx_dotnet_b1_stra%");
        string stored = tb.Rows.Count == 1 ? (string)tb.Rows[0]["tablename"] : "?";
        Check(tb.Rows.Count == 1 && stored == "ICX_DOTNET_B1_STRAßE", $"the plain pattern with ß finds the table that NPS stored as ICX_DOTNET_B1_STRAßE (stored: {stored})");
        Check(cat.FoldName("icx_dotnet_b1_straße") == stored, "FoldName keeps ß, and equals the name that NPS stored");
        Check(cat.Columns(S, "icx_dotnet_b1_straße").Rows.Count == 1, "Columns with a plain lower-case name with ß finds the upper-case table");
        Check(cat.Columns(S, "\"ICX_dotnet_B1_Mixed\"").Rows.Count == 1, "a quoted mixed-case name finds the mixed-case table");
        string notFound = Err(() => cat.Columns(S, "icx_dotnet_b1_mixed"));
        Check(notFound.Contains("no such object"), $"the plain name of a mixed-case table is not found: {notFound}");
        string wrongCase = Err(() => cat.Columns(S, "\"icx_dotnet_b1_t\""));
        Check(wrongCase.Contains("no such object"), $"a quoted lower-case name of an upper-case table is not found: {wrongCase}");
        Check(cat.Query("columns", new Dictionary<string, object?> { ["schema"] = S, ["relation"] = "ICX_DOTNET_B1_T" }).Rows.Count == 2, "the generic Query takes the stored name");
        Check(Err(() => cat.Query("columns", new Dictionary<string, object?> { ["schema"] = S, ["relation"] = "icx_dotnet_b1_t" })).Contains("no such object"), "the generic Query does not fold");
        Check(cat.TableDdl(lowS, "icx_dotnet_b1_t").Contains("CREATE TABLE \"" + S + "\".\"ICX_DOTNET_B1_T\""), "TableDdl folds a plain name");
        Check(Err(() => cat.PrimaryKey(S, "icx_no_such_table_b1")).Contains("no table"), "PrimaryKey of a missing table is a not-found error");
        Check(cat.Keys(lowS, "icx_dotnet_b1_t").PrimaryKey.Rows.Count == 0, "Keys of a table with no key: empty lists");

        var export = cat.ExportDdl(lowS, objects: new[] { "table" });
        Check(export.Any(s => s.Contains("\"ICX_DOTNET_B1_T\"") && s.Contains("DEFAULT 'a;b'")), $"ExportDdl('{lowS}') exports the schema: {export.Count} statements, the ';' in a default stays data");
        string quotedSchema = Err(() => cat.ExportDdl("\"" + lowS + "\""));
        Check(quotedSchema.Contains("found no schema"), $"ExportDdl with the quoted lower-case schema finds no schema: {quotedSchema}");
        Check(Err(() => cat.ExportDdl("icx_no_such_schema_b1")).Contains("found no schema"), "ExportDdl of a missing schema throws");

        // ---- render hardening (#944) ---------------------------------------------
        Run(c, "CREATE VIEW ICX_DOTNET_B1_VC AS SELECT 1 AS A -- trailing comment\n");
        string viewDdl = Err(() => cat.ViewDdl(S, "icx_dotnet_b1_vc"));
        Info($"ViewDdl of a view with a trailing comment: {viewDdl}");
        string stored2 = (string)One(c, $"SELECT definition FROM _v_view WHERE viewname = 'ICX_DOTNET_B1_VC' AND schema = '{S}'")!;
        Info("the stored view definition has the comment: " + stored2.Contains("--"));
        Check(!stored2.Contains("--") || viewDdl.Contains("comment"), "a stored trailing '--' comment is refused, or NPS did not store it");

        // A real catalog text that the renderer must refuse. NPS stores no hostile text in a view, a default
        // or a procedure (it parses them), so the proof uses a rule of the catalog file that renders a RAW
        // field: the DESCRIPTION of the table, which a user wrote, comes back from the real catalog and
        // goes through the real renderer. With the shipped rule it is a literal (data); with this rule it is raw text.
        var node = System.Text.Json.Nodes.JsonNode.Parse(System.Text.Encoding.UTF8.GetString(CatalogQueries.ShippedBytes()))!;
        node["ddl"]!["objects"]!.AsArray().First(o => (string?)o!["object"] == "table")!["clauses"]!["close"]!["template"] = "\n)\n{description}";
        var rawCat = new SmartWireCatalog(c, CatalogQueries.Parse(node.ToJsonString()));
        Run(c, "COMMENT ON TABLE ICX_DOTNET_B1_T IS 'x; DROP TABLE ICX_DOTNET_B1_TX'");
        string refused = Err(() => rawCat.TableDdl(S, "icx_dotnet_b1_t"));
        Check(refused.Contains("holds a ';' outside a literal"), $"a real description with a ';' is refused as raw text: {refused}");
        Check(cat.TableDdl(S, "icx_dotnet_b1_t").Contains("IS 'x; DROP TABLE ICX_DOTNET_B1_TX';"), "the same description is data in the shipped rule (a literal)");
        Run(c, "COMMENT ON TABLE ICX_DOTNET_B1_T IS 'x -- y'");
        Check(Err(() => rawCat.TableDdl(S, "icx_dotnet_b1_t")).Contains("ends inside a '--' comment"), "a real description that ends in a '--' comment is refused as raw text");
        Run(c, "COMMENT ON TABLE ICX_DOTNET_B1_T IS 'plain note'");
        Check(rawCat.TableDdl(S, "icx_dotnet_b1_t").Contains("\n)\nplain noteDISTRIBUTE ON"), "a real plain description renders as raw text");
        Check(Err(() => { Run(c, "COMMENT ON TABLE ICX_DOTNET_B1_T IS 'it''s'"); rawCat.TableDdl(S, "icx_dotnet_b1_t"); }).Contains("not complete SQL text"), "a real description with a quote is an unterminated literal as raw text: refused");
        Run(c, "COMMENT ON TABLE ICX_DOTNET_B1_T IS NULL");

        // ---- transactions: DbTransaction already gives commit and rollback ------
        using (var tx = c.BeginTransaction()) { Run(c, "INSERT INTO ICX_DOTNET_B1_TX VALUES (1)"); tx.Commit(); }
        Check(Convert.ToInt32(One(c, "SELECT COUNT(*) FROM ICX_DOTNET_B1_TX")) == 1, "a committed transaction keeps its row");
        using (var tx = c.BeginTransaction())
        {
            Run(c, "INSERT INTO ICX_DOTNET_B1_TX VALUES (2)");
            Check(Err(() => c.BeginTransaction()).Contains("already in progress"), "a nested BeginTransaction is refused");
        }
        Check(Convert.ToInt32(One(c, "SELECT COUNT(*) FROM ICX_DOTNET_B1_TX")) == 1 && !c.InTransaction, "a transaction that is disposed without Commit rolls back");
        using (var tx = c.BeginTransaction())
        {
            Err(() => Run(c, "INSERT INTO ICX_DOTNET_B1_TX VALUES ('x')"));
            Check(Err(() => tx.Commit()).Contains("rolled back"), "the commit of a failed transaction throws");
        }
        Check(Convert.ToInt32(One(c, "SELECT COUNT(*) FROM ICX_DOTNET_B1_TX")) == 1, "the failed transaction left no row");

        // ---- StatusMessage and records affected ----------------------------------
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "INSERT INTO ICX_DOTNET_B1_TX VALUES (5)";
            int n = cmd.ExecuteNonQuery();
            Check(cmd.StatusMessage == "INSERT 0 1" && n == 1, $"StatusMessage of an INSERT: {cmd.StatusMessage}");
            cmd.CommandText = "UPDATE ICX_DOTNET_B1_TX SET A = 6 WHERE A = 5";
            n = cmd.ExecuteNonQuery();
            Check(cmd.StatusMessage == "UPDATE 1" && n == 1, $"StatusMessage of an UPDATE: {cmd.StatusMessage}");
            cmd.CommandText = "DELETE FROM ICX_DOTNET_B1_TX WHERE A = 6";
            cmd.ExecuteNonQuery();
            Check(cmd.StatusMessage == "DELETE 1", $"StatusMessage of a DELETE: {cmd.StatusMessage}");
            cmd.CommandText = "SELECT 1";
            using var r = cmd.ExecuteReader();
            while (r.Read()) { }
            Check(r.StatusMessage == "SELECT", $"StatusMessage of a SELECT reader: {r.StatusMessage}");
        }

        // ---- CommandType.StoredProcedure ------------------------------------------
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandType = CommandType.StoredProcedure;
            cmd.CommandText = "ICX_DOTNET_B1_P";
            cmd.Parameters.AddWithValue("@n", 41);
            Check(Convert.ToInt32(cmd.ExecuteScalar()) == 42, "CommandType.StoredProcedure calls the procedure with a bound value");
            cmd.CommandText = "ICX_DOTNET_B1_P(); DROP TABLE ICX_DOTNET_B1_TX";
            Check(Err(() => cmd.ExecuteScalar()).Contains("is not a procedure name"), "a hostile procedure name is refused before the send");
        }
        Check(Convert.ToInt32(One(c, "SELECT COUNT(*) FROM ICX_DOTNET_B1_TX")) == 1, "the table is still there");

        // ---- nested block comments (live: NPS nests them) ----------------------------
        Check(Convert.ToInt32(One(c, "SELECT 1 /* a /* b */ c */")) == 1, "NPS accepts a nested block comment");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT @x /* /* @x */ @x */";
            cmd.Parameters.AddWithValue("@x", 7);
            Check(Convert.ToInt32(cmd.ExecuteScalar()) == 7, "the @name scanner counts the depth: the @x in the nested comment stays text");
        }

        // ---- OnConnect and pool stats ------------------------------------------------
        int hook = 0;
        using (var h = new SmartWireConnection(cs) { OnConnect = x => { hook++; One(x, "SELECT 1"); } })
        {
            h.Open();
            Check(hook == 1 && h.State == ConnectionState.Open, "OnConnect runs once after the login");
        }
        var bad = new SmartWireConnection(cs) { OnConnect = _ => throw new InvalidOperationException("setup refused") };
        Check(Err(() => bad.Open()).Contains("setup refused") && bad.State == ConnectionState.Closed, "a failing OnConnect closes the connection and throws");
        var left = new SmartWireConnection(cs) { OnConnect = x => x.BeginTransaction() };
        Check(Err(() => left.Open()).Contains("left a transaction open") && left.State == ConnectionState.Closed, "OnConnect that leaves a transaction open is refused");
        string pcs = cs + ";Pooling=true;MaxPoolSize=2";
        var p1 = new SmartWireConnection(pcs) { OnConnect = _ => hook++ };
        p1.Open();
        var st1 = SmartWireConnection.GetPoolStats(p1);
        Check(st1.Size == 1 && st1.InUse == 1 && st1.Idle == 0 && st1.MaxSize == 2, $"pool stats with one open connection: {st1}");
        p1.Close();
        var st2 = SmartWireConnection.GetPoolStats(p1);
        Check(st2.Size == 1 && st2.Idle == 1 && st2.InUse == 0, $"pool stats after Close: {st2}");
        int before = hook;
        using (var p2 = new SmartWireConnection(pcs) { OnConnect = _ => hook++ }) { p2.Open(); Check(hook == before, "a session that the pool lends again does not run OnConnect again"); }
        SmartWireConnection.ClearAllPools();
    }
    finally
    {
        foreach (var d in drop) Err(() => Run(c, d));
    }
    // Nothing left of the test objects.
    int left2 = cat.Objects("ICX_DOTNET_B1%").Rows.Count;
    Check(left2 == 0, $"no ICX_DOTNET_B1_* object is left (found {left2})");
}
Console.WriteLine(fails == 0 ? "ALL OK" : $"{fails} FAILED");
return fails == 0 ? 0 : 1;
