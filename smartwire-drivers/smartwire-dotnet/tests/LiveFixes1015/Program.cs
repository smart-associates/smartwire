// Live proof on each host of SMARTWIRE_TEST_HOSTS:
// 1. #1015: the catalog API (SmartWireConnection.Catalog and GetSchema) and
//    the DDL reconstruction. The test makes I1015_* objects (tables with
//    keys, DISTRIBUTE ON, ORGANIZE ON, DEFAULT, quoted names, views, a
//    synonym, a sequence, a procedure), reads them through the API,
//    reconstructs their DDL, drops them, runs the DDL and compares the
//    catalog rows before and after.
// 2. #1063 (NPS 11.2 only; NPS 7.2 has no JSON types): a JSON, JSONB or
//    JSONPATH value reads right when the server sends it in LATIN9 and when
//    it sends it in UTF-8, on the table path and on the text-row path;
//    json_encoding=utf8 gives SQLSTATE 22021 for the LATIN9 value, and the
//    transaction stays usable.
// 3. Section 9.10.1 (NPS 11.2 only; no cancel test runs on NPS 7.2): a
//    Cancel() when the complete answer is already received sends nothing,
//    and the transaction commits. A cancel request that crosses the answer
//    in a transaction (forced with the internal send-at-once switch) gives
//    57014, the failed transaction (25P02), COMMIT as 40000, and a
//    connection that stays open and in step.
// Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and
// SMARTWIRE_TEST_DB (required). Makes only I1015_* and I1063_* objects and
// drops them. SMARTWIRE_1015_DUMP=<file> writes the reconstructed DDL there;
// SMARTWIRE_1015_KEEP=1 leaves the re-created I1015_* objects (for a
// comparison with another reader); SMARTWIRE_1015_DROP=1 only drops them.
using System.Data;
using System.Globalization;
using System.Text;
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_DB"); return 2; }
string? dump = Environment.GetEnvironmentVariable("SMARTWIRE_1015_DUMP");
bool keep = Environment.GetEnvironmentVariable("SMARTWIRE_1015_KEEP") == "1";
bool dropOnly = Environment.GetEnvironmentVariable("SMARTWIRE_1015_DROP") == "1";
int fails = 0, hostNo = 0;
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }
void Info(string what) => Console.WriteLine($"host {hostNo}: info {what}");
static string Err(Action a) { try { a(); return "OK"; } catch (SmartWireException e) { return $"[{e.SqlState}] {e.Message.Split('\n')[0]}"; } catch (Exception e) { return $"{e.GetType().Name}: {e.Message.Split('\n')[0]}"; } }
static int NonQuery(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteNonQuery(); }
static object? Scalar(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }
static List<string> Col(DataTable t, string name) => t.Rows.Cast<DataRow>().Select(r => r.IsNull(name) ? "<NULL>" : Convert.ToString(r[name], CultureInfo.InvariantCulture)!).ToList();
static Dictionary<string, object?> P(params (string, object?)[] p) => p.ToDictionary(x => x.Item1, x => x.Item2);

string[] setup =
{
    "CREATE TABLE I1015_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL,"
    + " CONSTRAINT I1015_PARENT_PK PRIMARY KEY (ID), CONSTRAINT I1015_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I1015_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL DEFAULT 'x',"
    + " AMT NUMERIC(12,3) DEFAULT 0, CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER,"
    + " NOTE NATIONAL CHARACTER VARYING(30), CONSTRAINT I1015_T_PK PRIMARY KEY (ID, CUST),"
    + " CONSTRAINT I1015_T_UQ UNIQUE (AMT, CREATED), CONSTRAINT I1015_T_FK FOREIGN KEY (PID)"
    + " REFERENCES I1015_PARENT (ID) ON DELETE CASCADE) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
    "CREATE TABLE I1015_R (X INTEGER) DISTRIBUTE ON RANDOM",
    "CREATE TABLE \"I1015_Mixed\" (\"select\" INTEGER NOT NULL, \"Col Q-x\" VARCHAR(20) NOT NULL, \"lower_c\" INTEGER,"
    + " CONSTRAINT \"i1015_mixed_fk\" FOREIGN KEY (\"select\", \"Col Q-x\") REFERENCES I1015_T (ID, CUST))"
    + " DISTRIBUTE ON (\"Col Q-x\") ORGANIZE ON (\"lower_c\")",
    "CREATE TABLE \"I1015 Q-T\" (\"A b\" INTEGER) DISTRIBUTE ON RANDOM",
    "CREATE VIEW \"I1015_vMixed\" AS SELECT \"select\", \"Col Q-x\" FROM \"I1015_Mixed\"",
    "CREATE SYNONYM I1015_S FOR I1015_T",
    "COMMENT ON TABLE I1015_T IS 'issue 1015 table'",
    "COMMENT ON COLUMN I1015_T.CUST IS 'customer''s name'",
    "CREATE VIEW I1015_V AS SELECT ID, CUST FROM I1015_T WHERE AMT > 0",
    "COMMENT ON VIEW I1015_V IS 'issue 1015 view'",
    "CREATE SEQUENCE I1015_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE",
    "CREATE OR REPLACE PROCEDURE I1015_P(INTEGER, VARCHAR(20)) RETURNS INTEGER EXECUTE AS CALLER"
    + " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC",
    "COMMENT ON PROCEDURE I1015_P(INTEGER, VARCHAR(20)) IS 'issue 1015 procedure'",
};
// Dependants first.
string[] drops =
{
    "DROP SYNONYM I1015_S", "DROP VIEW I1015_V", "DROP VIEW \"I1015_vMixed\"",
    "DROP PROCEDURE I1015_P(INTEGER, VARCHAR(20))", "DROP SEQUENCE I1015_SEQ", "DROP TABLE \"I1015_Mixed\"",
    "DROP TABLE \"I1015 Q-T\"", "DROP TABLE I1015_T", "DROP TABLE I1015_PARENT", "DROP TABLE I1015_R",
    "DROP TABLE I1063_J", "DROP TABLE I1063_B", "DROP TABLE I1063_P", "DROP TABLE I1015_LC",
};
string[] tables = { "I1015_PARENT", "I1015_T", "I1015_R", "I1015_Mixed", "I1015 Q-T" };
const string ProcArgs = "(INTEGER, CHARACTER VARYING(20))";
// A re-create changes the object ids. PROCEDURESIGNATURE keeps the name as
// the CREATE wrote it, and the reconstructed DDL quotes it.
var volatileCols = new HashSet<string> { "objid", "createdate", "schemaid", "proceduresignature" };

foreach (var host in hosts.Split(','))
{
    hostNo++;
    string cs = $"Host={host};Database={db};Username={user};Password={pass}";
    using var c = new SmartWireConnection(cs);
    c.Open();
    string ver = c.ServerVersion;
    bool nps11 = !ver.Contains("Release 7.");
    Console.WriteLine($"host {hostNo}: {ver}");
    void DropAll()
    {
        foreach (var d in drops)
            try { NonQuery(c, d); Console.WriteLine($"host {hostNo}: {d}: dropped"); } catch (SmartWireException) { /* not there */ }
    }
    if (dropOnly) { DropAll(); continue; }
    DropAll();
    bool kept = false;
    try
    {
        // ---- 1. #1015 ---------------------------------------------------------
        foreach (var s in setup) NonQuery(c, s);
        string schema = Convert.ToString(Scalar(c, "SELECT current_schema"))!;
        var cat = c.Catalog;
        Check(Col(cat.Databases(db), "database").SequenceEqual(new[] { db }), "#1015 Databases finds the test database");
        Check(Col(cat.Schemas(schemaPattern: schema), "schema").SequenceEqual(new[] { schema }), $"#1015 Schemas finds the schema {schema}");
        var tl = cat.Tables(schemaPattern: schema, tablePattern: "I1015%");
        Check(Col(tl, "tablename").OrderBy(x => x, StringComparer.Ordinal).SequenceEqual(tables.OrderBy(x => x, StringComparer.Ordinal)), $"#1015 Tables: {string.Join(", ", Col(tl, "tablename"))}");
        Check(Col(cat.Tables(db, schema, "I1015%"), "tablename").Count == tables.Length, "#1015 Tables with a database name gives the same rows");
        Check(Col(cat.Views(schemaPattern: schema, viewPattern: "I1015%"), "viewname").SequenceEqual(new[] { "I1015_V", "I1015_vMixed" }), "#1015 Views");
        var cols = cat.Columns(schema, "I1015_T");
        Check(Col(cols, "attname").SequenceEqual(new[] { "ID", "CUST", "AMT", "CREATED", "PID", "NOTE" })
            && Col(cols, "format_type")[2] == "NUMERIC(12,3)" && Col(cols, "description")[1] == "customer's name"
            && cols.Rows.Cast<DataRow>().Select(r => (bool)r["attnotnull"]).SequenceEqual(new[] { true, true, false, false, false, false }),
            $"#1015 Columns: {string.Join(", ", Col(cols, "attname"))} / {string.Join(", ", Col(cols, "format_type"))}");
        Check(Col(cat.Columns(schema, "I1015_Mixed"), "attname").SequenceEqual(new[] { "select", "Col Q-x", "lower_c" }), "#1015 Columns of a table with quoted names");
        Check(Col(cat.PrimaryKey(schema, "I1015_T"), "attname").SequenceEqual(new[] { "ID", "CUST" }), "#1015 PrimaryKey");
        Check(Col(cat.UniqueKeys(schema, "I1015_T"), "attname").SequenceEqual(new[] { "AMT", "CREATED" }), "#1015 UniqueKeys");
        var fk = cat.ForeignKeys(schema, "I1015_T");
        Check(fk.Rows.Count == 1 && (string)fk.Rows[0]["pkrelation"] == "I1015_PARENT" && (string)fk.Rows[0]["del_type"] == "CASCADE", "#1015 ForeignKeys");
        Check(Col(cat.ReferencingKeys(schema, "I1015_PARENT"), "constraintname").SequenceEqual(new[] { "I1015_T_FK" }), "#1015 ReferencingKeys");
        Check(cat.PrimaryKey(schema, "I1015_R").Rows.Count == 0, "#1015 a table with no key gives an empty table");
        var procs = cat.Procedures(schemaPattern: schema, procedurePattern: "I1015%");
        Check(procs.Rows.Count == 1 && (string)procs.Rows[0]["arguments"] == ProcArgs && !(bool)procs.Rows[0]["executedasowner"], $"#1015 Procedures: {string.Join(", ", Col(procs, "proceduresignature"))}");
        Check(Col(cat.Synonyms(schemaPattern: schema, synonymPattern: "I1015%"), "refobjname").SequenceEqual(new[] { "I1015_T" }), "#1015 Synonyms");
        Check(Col(cat.Sequences(schemaPattern: schema, sequencePattern: "I1015%"), "seqname").SequenceEqual(new[] { "I1015_SEQ" }), "#1015 Sequences");
        // A pattern with an escaped '_' matches only that name.
        Check(Col(cat.Tables(schemaPattern: schema, tablePattern: "I1015\\_R"), "tablename").SequenceEqual(new[] { "I1015_R" }), "#1015 a backslash escapes '_' in a pattern");
        // Errors, never empty results.
        string e1 = Err(() => cat.Columns(schema, "I1015_NO_SUCH"));
        Check(e1.Contains("no such object"), $"#1015 Columns of a missing table throws: {e1}");
        string e2 = Err(() => cat.TableDdl(schema, "I1015_NO_SUCH"));
        Check(e2.Contains("no table") && e2.Contains("no such object"), $"#1015 TableDdl of a missing table throws: {e2}");
        string e3 = Err(() => cat.Tables(database: "I1015_NO_SUCH_DB"));
        Check(e3 != "OK", $"#1015 Tables of a missing database throws: {e3}");
        string e4 = Err(() => cat.Schemas(database: "x\"; DROP TABLE I1015_R; --"));
        Check(e4 != "OK" && cat.Tables(schemaPattern: schema, tablePattern: "I1015\\_R").Rows.Count == 1, $"#1015 a hostile database name stays one quoted identifier: {e4}");
        Check(cat.Tables(schemaPattern: schema, tablePattern: "x' OR '1'='1").Rows.Count == 0, "#1015 a hostile pattern is one literal");
        // GetSchema.
        var mdc = Col(c.GetSchema(), "CollectionName");
        Check(mdc.Contains("Tables") && mdc.Contains("ForeignKeys"), $"#1015 GetSchema(): {mdc.Count} collections");
        Check(Col(c.GetSchema("Tables", new[] { null, schema, "I1015%", "TABLE" }), "tablename").Count == tables.Length, "#1015 GetSchema(Tables, restrictions)");
        Check(Col(c.GetSchema("Columns", new[] { null, schema, "I1015_PARENT" }), "attname").SequenceEqual(new[] { "ID", "CODE" }), "#1015 GetSchema(Columns)");
        Check(Col(c.GetSchema("PrimaryKeys", new[] { db, schema, "I1015_PARENT" }), "constraintname").SequenceEqual(new[] { "I1015_PARENT_PK" }), "#1015 GetSchema(PrimaryKeys)");
        Check(Col(c.GetSchema("Databases", new string?[] { db }), "database").SequenceEqual(new[] { db }), "#1015 GetSchema(Databases)");
        Check(Col(c.GetSchema("DataSourceInformation"), "DataSourceProductVersion")[0] == ver, "#1015 GetSchema(DataSourceInformation)");

        // The DDL round trip.
        Dictionary<string, string> Snapshot()
        {
            var o = new Dictionary<string, string>();
            void Add(string key, string name, Dictionary<string, object?> p)
            {
                var t = cat.Query(key, p);
                var sb = new StringBuilder();
                foreach (DataRow r in t.Rows)
                    sb.Append(string.Join("|", t.Columns.Cast<DataColumn>().Where(x => !volatileCols.Contains(x.ColumnName))
                        .Select(x => x.ColumnName + "=" + (r.IsNull(x) ? "<NULL>" : Convert.ToString(r[x], CultureInfo.InvariantCulture))))).Append('\n');
                o[key + " " + name] = sb.ToString();
            }
            foreach (var n in tables)
                foreach (var k in new[] { "table", "columns", "distribution_columns", "organize_columns", "primary_key", "unique_keys", "foreign_keys", "referencing_keys" })
                    Add(k, n, P(("database", db), ("schema", schema), ("relation", n)));
            foreach (var v in new[] { "I1015_V", "I1015_vMixed" })
            {
                Add("columns", v, P(("database", db), ("schema", schema), ("relation", v)));
                Add("view", v, P(("database", db), ("schema", schema), ("view", v)));
            }
            Add("synonym", "I1015_S", P(("database", db), ("schema", schema), ("synonym", "I1015_S")));
            Add("procedure_definition", "I1015_P", P(("database", db), ("schema", schema), ("procedure", "I1015_P"), ("arguments", ProcArgs)));
            Add("sequence_attributes", "I1015_SEQ", P(("database", db), ("schema", schema), ("sequence", "I1015_SEQ")));
            return o;
        }
        List<(string Name, IReadOnlyList<string> Ddl)> Render()
        {
            var l = new List<(string, IReadOnlyList<string>)>();
            foreach (var n in tables) l.Add(("table " + n, cat.Ddl("table", P(("schema", schema), ("relation", n)))));
            foreach (var v in new[] { "I1015_vMixed", "I1015_V" }) l.Add(("view " + v, cat.Ddl("view", P(("schema", schema), ("view", v)))));
            l.Add(("synonym I1015_S", cat.Ddl("synonym", P(("schema", schema), ("synonym", "I1015_S")))));
            l.Add(("sequence I1015_SEQ", cat.Ddl("sequence", P(("database", db), ("schema", schema), ("sequence", "I1015_SEQ")))));
            l.Add(("procedure I1015_P", cat.Ddl("procedure", P(("schema", schema), ("procedure", "I1015_P"), ("arguments", ProcArgs)))));
            return l;
        }
        void Dump(string title, List<(string Name, IReadOnlyList<string> Ddl)> ddl)
        {
            if (dump is null) return;
            var sb = new StringBuilder();
            foreach (var (name, st) in ddl) { sb.Append($"### host {hostNo} {title} {name}\n"); foreach (var s in st) sb.Append(s).Append('\n'); }
            File.AppendAllText(dump, sb.ToString());
        }
        var before = Snapshot();
        var ddl = Render();
        Dump("before", ddl);
        string tddl = cat.TableDdl(schema, "I1015_T");
        Check(tddl.Contains("CREATE TABLE") && tddl.Contains("DISTRIBUTE ON (\"CUST\", \"ID\")") && tddl.Contains("ORGANIZE ON (\"CREATED\", \"AMT\")")
            && tddl.Contains("\"CUST\" CHARACTER VARYING(20) DEFAULT") && tddl.Contains("NOT NULL") && tddl.Contains("CONSTRAINT \"I1015_T_FK\" FOREIGN KEY (\"PID\")")
            && tddl.Contains("COMMENT ON COLUMN") && tddl.Contains("'customer''s name'"), "#1015 TableDdl has columns, DEFAULT, NOT NULL, keys, DISTRIBUTE ON, ORGANIZE ON and comments");
        Check(cat.ViewDdl(schema, "I1015_V").StartsWith("CREATE OR REPLACE VIEW") && cat.SynonymDdl(schema, "I1015_S").StartsWith("CREATE SYNONYM")
            && cat.SequenceDdl(schema, "I1015_SEQ").Contains("START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE")
            && cat.ProcedureDdl(schema, "I1015_P", ProcArgs).Contains("RETURN n + 1;"), "#1015 ViewDdl, SynonymDdl, SequenceDdl and ProcedureDdl");
        string ext = Err(() => { NonQuery(c, "CREATE TABLE I1015_LC (X INTEGER)"); cat.Ddl("table", P(("schema", schema), ("relation", "I1015_LC"))); });
        Check(ext == "OK", $"#1015 a plain table renders: {ext}");
        NonQuery(c, "DROP TABLE I1015_LC");
        foreach (var d in drops.Take(10)) NonQuery(c, d);
        Check(Convert.ToInt32(Scalar(c, "SELECT COUNT(*) FROM _v_object_data WHERE objname LIKE 'I1015%'")) == 0, "#1015 the objects are dropped before the DDL runs");
        // Tables in dependency order: PARENT, T, then the others.
        string run = Err(() => { foreach (var (_, st) in ddl) foreach (var s in st) NonQuery(c, s); });
        Check(run == "OK", $"#1015 the reconstructed DDL runs: {run}");
        var after = Snapshot();
        var diff = before.Keys.Where(k => !after.TryGetValue(k, out var a) || a != before[k]).ToList();
        Check(diff.Count == 0 && before.Count == after.Count, $"#1015 the catalog rows are the same after the round trip ({before.Count} sets){(diff.Count > 0 ? ": differs: " + string.Join("; ", diff) : "")}");
        foreach (var k in diff.Take(3)) Info($"before {k}: {before[k].Trim()}\n      after  {k}: {(after.TryGetValue(k, out var a2) ? a2.Trim() : "<none>")}");
        Dump("after", Render());
        kept = keep;

        // ---- 2. #1063 ---------------------------------------------------------
        if (nps11)
        {
            const string l9 = "{\"a\":\"é€\"}", u8 = "{\"a\":\"é€ż\"}";
            foreach (var (table, type, small, big) in new[] { ("I1063_J", "JSON", l9, u8), ("I1063_B", "JSONB", l9, u8), ("I1063_P", "JSONPATH", "$.\"é€\"", "$.\"é€ż\"") })
            {
                NonQuery(c, $"CREATE TABLE {table} (ID INTEGER, V {type})");
                NonQuery(c, $"INSERT INTO {table} VALUES (1, '{small}')");
                NonQuery(c, $"INSERT INTO {table} VALUES (2, '{big}')");
                // JSONB writes a blank after ':'.
                string Norm(object? o) => Convert.ToString(o)!.Replace("\": \"", "\":\"");
                string a = Err(() => { var v = Norm(Scalar(c, $"SELECT V FROM {table} WHERE ID = 1")); if (v != small) throw new InvalidOperationException("got " + v); });
                string b = Err(() => { var v = Norm(Scalar(c, $"SELECT V FROM {table} WHERE ID = 2")); if (v != big) throw new InvalidOperationException("got " + v); });
                Check(a == "OK", $"#1063 {type} table path: a value that fits in LATIN9 reads right: {a}");
                Check(b == "OK", $"#1063 {type} table path: a value with a character outside LATIN9 reads right: {b}");
                string ta = Err(() => { var v = Norm(Scalar(c, $"SELECT '{small}'::{type}")); if (v != small) throw new InvalidOperationException("got " + v); });
                string tb = Err(() => { var v = Norm(Scalar(c, $"SELECT '{big}'::{type}")); if (v != big) throw new InvalidOperationException("got " + v); });
                Check(ta == "OK" && tb == "OK", $"#1063 {type} text-row path: both values read right: {ta} / {tb}");
            }
            using (var cu = new SmartWireConnection(cs + ";json_encoding=utf8"))
            {
                cu.Open();
                using var tx = cu.BeginTransaction();
                string forced = Err(() => Scalar(cu, "SELECT V FROM I1063_J WHERE ID = 1"));
                Check(forced.StartsWith("[22021]"), $"#1063 json_encoding=utf8: the LATIN9 value is SQLSTATE 22021: {forced}");
                string okv = Err(() => { if (Convert.ToString(Scalar(cu, "SELECT V FROM I1063_J WHERE ID = 2")) != u8) throw new InvalidOperationException("wrong value"); });
                Check(okv == "OK", $"#1063 json_encoding=utf8: the UTF-8 value reads, and the transaction is usable after the decode error: {okv}");
                Check(Err(() => tx.Commit()) == "OK", "#1063 json_encoding=utf8: the transaction commits after the decode error");
            }
            using (var cl = new SmartWireConnection(cs + ";json_encoding=latin9"))
            {
                cl.Open();
                Check(Convert.ToString(Scalar(cl, "SELECT V FROM I1063_J WHERE ID = 1")) == l9, "#1063 json_encoding=latin9 reads the LATIN9 value");
            }
        }
        else
        {
            string no = Err(() => Scalar(c, "SELECT '{}'::json"));
            Check(no != "OK", $"#1063 NPS 7.2 has no JSON type: {no}");
        }

        // ---- 3. 9.10.1 --------------------------------------------------------
        if (nps11)
        {
            NonQuery(c, "CREATE TABLE I1015_LC (X INTEGER)");
            using (var a = new SmartWireConnection(cs))
            {
                a.Open();
                var tx = a.BeginTransaction();
                using var cmd = a.CreateCommand();
                cmd.CommandText = "INSERT INTO I1015_LC VALUES (1)";
                int fills = 0;
                // The reader waits before its first read, so the complete
                // answer is in the socket buffer when Cancel() runs.
                a.Wire.BeforeFillHook = () => { if (Interlocked.Increment(ref fills) == 1) { Thread.Sleep(1500); cmd.Cancel(); } };
                string ins = Err(() => cmd.ExecuteNonQuery());
                a.Wire.BeforeFillHook = null;
                Check(ins == "OK" && !a.Wire.LastCancelled, $"9.10.1 a Cancel() after the answer is received sends no cancel request: {ins}");
                Thread.Sleep(700);
                Check(Convert.ToInt32(Scalar(a, "SELECT COUNT(*) FROM I1015_LC")) == 1, "9.10.1 the transaction is still usable");
                Check(Err(() => tx.Commit()) == "OK", "9.10.1 the transaction commits");
            }
            Check(Convert.ToInt32(Scalar(c, "SELECT COUNT(*) FROM I1015_LC")) == 1, "9.10.1 the row is committed");
            using (var b = new SmartWireConnection(cs))
            {
                b.Open();
                var tx = b.BeginTransaction();
                using var cmd = b.CreateCommand();
                cmd.CommandText = "INSERT INTO I1015_LC VALUES (2)";
                // Force the old rule: the cancel request goes out after the
                // 'Z' is read, so it reaches the idle session in the transaction.
                b.Wire.HoldCancels = false;
                b.Wire.AfterZHook = () => { b.Wire.AfterZHook = null; cmd.Cancel(); };
                string ins = Err(() => cmd.ExecuteNonQuery());
                b.Wire.HoldCancels = true;
                Info($"9.10.1 forced late cancel: the INSERT gives: {ins}");
                Check(ins.StartsWith("[57014]"), "9.10.1 a cancel request that crosses the answer in a transaction gives 57014");
                Check(b.State == ConnectionState.Open, "9.10.1 the connection stays open");
                string sel = Err(() => Scalar(b, "SELECT 2"));
                Check(sel.StartsWith("[25P02]"), $"9.10.1 the transaction is marked failed: {sel}");
                string commit = Err(() => tx.Commit());
                Check(commit.StartsWith("[40000]") && commit.Contains("cancel request"), $"9.10.1 COMMIT is reported as rolled back: {commit}");
                Check(Convert.ToInt32(Scalar(b, "SELECT 6")) == 6 && Convert.ToInt32(Scalar(b, "SELECT 7")) == 7, "9.10.1 later statements read their own answers");
            }
            Check(Convert.ToInt32(Scalar(c, "SELECT COUNT(*) FROM I1015_LC")) == 1, "9.10.1 the row of the aborted transaction is not there");
            using (var d = new SmartWireConnection(cs))
            {
                d.Open();
                // Outside a transaction NPS sends nothing after a late cancel.
                using var cmd = d.CreateCommand();
                cmd.CommandText = "SELECT 11";
                d.Wire.HoldCancels = false;
                d.Wire.AfterZHook = () => { d.Wire.AfterZHook = null; cmd.Cancel(); };
                string r1 = Err(() => { if (Convert.ToInt32(cmd.ExecuteScalar()) != 11) throw new InvalidOperationException("wrong value"); });
                d.Wire.HoldCancels = true;
                Check(r1 == "OK" && Convert.ToInt32(Scalar(d, "SELECT 12")) == 12 && Convert.ToInt32(Scalar(d, "SELECT 13")) == 13,
                    $"9.10.1 a late cancel outside a transaction: the statement and the next ones give their own answers: {r1}");
            }
        }
        else Info("NPS 7.2: no cancel test (brief rule)");
    }
    finally
    {
        if (kept) Info("the I1015_* objects stay (SMARTWIRE_1015_KEEP=1)");
        else
        {
            DropAll();
            int left = Convert.ToInt32(Scalar(c, "SELECT COUNT(*) FROM _v_object_data WHERE objname LIKE 'I1015%' OR objname LIKE 'I1063%'"));
            Check(left == 0, $"every test object is dropped ({left} left)");
        }
    }
}
Console.WriteLine(fails == 0 ? "LiveFixes1015: all checks passed" : $"LiveFixes1015: {fails} checks FAILED");
return fails == 0 ? 0 : 1;
