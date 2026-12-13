using System.Data;
using System.Text;
using System.Text.Json.Nodes;
using SmartAssociates.SmartWire;
using static Wire155;

// #1015: the catalog API (SmartWireConnection.Catalog, GetSchema) and the
// DDL reconstruction. Every query and DDL rule is a row of the embedded
// catalog-queries.json. A failed read is an error, never an empty table.
internal static class Catalog1015
{
    private static readonly int[] V72 = { 7, 2, 1, 11 }, V112 = { 11, 2, 1, 10 };
    private static string Lit(object? v) => SmartWireCommand.Literal(v);
    private static Dictionary<string, object?> P(params (string, object?)[] p) => p.ToDictionary(x => x.Item1, x => x.Item2);
    private static IReadOnlyDictionary<string, object?> Row(params (string, object?)[] p) => P(p);
    private static IReadOnlyList<IReadOnlyDictionary<string, object?>> Rows(params IReadOnlyDictionary<string, object?>[] r) => r;

    private static string Fails(Action a)
    {
        try { a(); return "OK"; }
        catch (SmartWireException e) { return "SWE " + e.Message; }
        catch (Exception e) { return e.GetType().Name + " " + e.Message; }
    }

    private static string? FindUp(string rel)
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            var p = Path.Combine(d.FullName, rel);
            if (File.Exists(p)) return p;
        }
        return null;
    }

    public static void Run()
    {
        var doc = CatalogQueries.Shipped;
        // 1. The embedded file is the shared file.
        var master = FindUp("smartwire-drivers/catalog-queries.json");
        T.Check(master is not null && File.ReadAllBytes(master).AsSpan().SequenceEqual(CatalogQueries.ShippedBytes()),
            "#1015 the embedded catalog-queries.json is byte-equal to smartwire-drivers/catalog-queries.json");

        // 2. Versions and the choice of a row.
        T.Check(CatalogQueries.ParseVersion("Release 7.2.1.11-P2 [Build 7]").SequenceEqual(V72), "#1015 the version of NPS 7.2");
        T.Check(CatalogQueries.ParseVersion("Release 11.2.1.10 [Build 300]").SequenceEqual(V112), "#1015 the version of NPS 11.2");
        T.Check(Fails(() => CatalogQueries.ParseVersion("no number")).StartsWith("SWE no NPS version"), "#1015 a text with no version is an error");
        T.Check(Fails(() => doc.Query("no_such_key", V112)).StartsWith("SWE no active row for query 'no_such_key'"), "#1015 an unknown key is an error");
        T.Check(Fails(() => doc.Query("tables", new[] { 6, 0 })).Contains("no active row"), "#1015 a server below min_nps has no row");
        // Behaviour changes by a row, with no code change: a new row with a
        // lower rule_order wins for its version range only; an inactive row
        // is skipped; a new key is usable.
        var node = JsonNode.Parse(Encoding.UTF8.GetString(CatalogQueries.ShippedBytes()))!;
        var queries = node["queries"]!.AsArray();
        var tablesRow = queries.First(q => (string?)q!["key"] == "tables")!;
        var added = JsonNode.Parse(tablesRow.ToJsonString())!;
        added["rule_order"] = 5; added["min_nps"] = "11.2"; added["max_nps"] = "11.2";
        added["sql"] = "SELECT 'new row' AS marker FROM {FROM} WHERE tablename LIKE :table_pattern";
        queries.Add(added);
        var off = JsonNode.Parse(tablesRow.ToJsonString())!;
        off["rule_order"] = 1; off["is_active"] = false; off["sql"] = "SELECT 'inactive'";
        queries.Add(off);
        var fresh = JsonNode.Parse(tablesRow.ToJsonString())!;
        fresh["key"] = "site_key"; fresh["sql"] = "SELECT 'site' FROM {FROM} WHERE tablename = :table_pattern";
        queries.Add(fresh);
        var doc2 = CatalogQueries.Parse(node.ToJsonString());
        string on112 = CatalogQueries.Build(doc2.Query("tables", V112), null, Lit).Sql;
        string on72 = CatalogQueries.Build(doc2.Query("tables", V72), null, Lit).Sql;
        T.Check(on112 == "SELECT 'new row' AS marker FROM _v_table WHERE tablename LIKE '%'", $"#1015 an inserted row wins on its versions: {on112}");
        T.Check(on72.StartsWith("SELECT database, schema, tablename") && !on72.Contains("inactive"), $"#1015 other versions keep the old row; an inactive row is skipped: {on72}");
        T.Check(CatalogQueries.Build(doc2.Query("site_key", V72), P(("table_pattern", "T")), Lit).Sql.EndsWith("tablename = 'T'"), "#1015 a new key is usable with no code change");
        T.Check(Fails(() => CatalogQueries.Parse("{\"queries\":3}")).Contains("must be lists") && Fails(() => CatalogQueries.Parse("{")).Contains("not valid JSON"),
            "#1015 a broken file is an error");

        // 3. The SQL of a query: values are literals, names are quoted identifiers.
        string t1 = CatalogQueries.Build(doc.Query("table", V112), P(("schema", "O'Brien"), ("relation", "T; DROP TABLE X --")), Lit).Sql;
        T.Check(t1.Contains("schema = 'O''Brien' AND tablename = 'T; DROP TABLE X --' AND objid >  200000") && t1.Contains("FROM _v_table WHERE"),
            $"#1015 a value is a quoted literal: {t1}");
        string t2 = CatalogQueries.Build(doc.Query("tables", V112), P(("database", "My\"Db"), ("schema_pattern", null)), Lit).Sql;
        T.Check(t2.Contains("FROM \"My\"\"Db\".._v_table WHERE schema LIKE '%' AND tablename LIKE '%'"), $"#1015 the database is a quoted identifier; null takes the default: {t2}");
        string t3 = CatalogQueries.Build(doc.Query("organize_columns", V112), P(("database", "{IDENT:schema}"), ("schema", "S"), ("relation", "R")), Lit).Sql;
        T.Check(t3.Contains("FROM \"{IDENT:schema}\".._v_table_organize_column o JOIN \"{IDENT:schema}\".._v_table t"), $"#1015 a placeholder inside a name is not filled again: {t3}");
        string t4 = CatalogQueries.Build(doc.Query("sequence_attributes", V112), P(("database", "D"), ("schema", "S"), ("sequence", "Seq 1")), Lit).Sql;
        T.Check(t4.EndsWith("FROM \"D\".\"S\".\"Seq 1\""), $"#1015 {{IDENT:name}} is a quoted identifier: {t4}");
        string t5 = CatalogQueries.Build(doc.Query("primary_key", V112), P(("schema", "S"), ("relation", "a:b")), Lit).Sql;
        T.Check(t5.Contains("contype = 'p' AND schema = 'S' AND relation = 'a:b'"), $"#1015 a literal of the file and a ':' in a value stay unchanged: {t5}");
        T.Check(Fails(() => CatalogQueries.Build(doc.Query("table", V112), P(("schema", "S")), Lit)).Contains("needs the parameter 'relation'"), "#1015 a missing required parameter is an error, never NULL");
        T.Check(Fails(() => CatalogQueries.Build(doc.Query("table", V112), P(("schema", "S"), ("relation", null)), Lit)).Contains("needs the parameter 'relation'"), "#1015 a null required parameter is an error");
        T.Check(Fails(() => CatalogQueries.Build(doc.Query("tables", V112), P(("nope", "x")), Lit)).Contains("has no parameter nope"), "#1015 an unknown parameter is an error");
        T.Check(Fails(() => CatalogQueries.Build(doc.Query("tables", V112), P(("database", "")), Lit)).Contains("the identifier 'database' is empty"), "#1015 an empty database name is an error");
        T.Check(Fails(() => CatalogQueries.Build(doc.Query("tables", V112), P(("min_objid", "1 OR 1=1")), Lit)).Contains("must be a whole number"), "#1015 an int parameter must be a number");
        T.Check(Fails(() => CatalogQueries.Build(doc.Query("table", V112), P(("schema", "a\0b"), ("relation", "T")), Lit)) != "OK", "#1015 a NUL in a value is refused");
        T.Check(Fails(() => CatalogQueries.Build(doc.Query("tables", V112), P(("database", "a\0b")), Lit)).Contains("NUL"), "#1015 a NUL in an identifier is refused");

        Ddl(doc);
        ThroughTheWire();
    }

    private static void Ddl(CatalogQueries doc)
    {
        var pars = P(("database", null), ("schema", "ADMIN"), ("relation", "T"));
        var table = Row(("database", "DB"), ("schema", "ADMIN"), ("tablename", "T"), ("objtype", "TABLE"), ("owner", "O"), ("description", "it's a table"), ("objid", 300000));
        IReadOnlyDictionary<string, object?> Col(string n, string type, bool notNull, string? def, string? desc = null) =>
            Row(("attname", n), ("format_type", type), ("attnotnull", notNull), ("coldefault", def), ("description", desc));
        IReadOnlyDictionary<string, object?> Key(string c, string col, params (string, object?)[] more) =>
            P(more.Concat(new (string, object?)[] { ("constraintname", c), ("attname", col) }).ToArray());
        var src = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>>
        {
            ["table"] = Rows(table),
            ["columns"] = Rows(Col("ID", "INTEGER", true, null), Col("Cust Name", "CHARACTER VARYING(20)", true, "'x'::\"NVARCHAR\"", "customer's name"),
                Col("AMT", "NUMERIC(12,3)", false, "0"), Col("PID", "INTEGER", false, "")),
            ["primary_key"] = Rows(Key("T_PK", "ID"), Key("T_PK", "Cust Name")),
            ["unique_keys"] = Rows(Key("U1", "AMT"), Key("U2", "PID"), Key("U1", "ID")),
            ["foreign_keys"] = Rows(Key("T_FK", "PID", ("pkschema", "ADMIN"), ("pkrelation", "PARENT"), ("pkattname", "ID"), ("updt_type", "NO ACTION"), ("del_type", "CASCADE"))),
            ["distribution_columns"] = Rows(Row(("attname", "Cust Name")), Row(("attname", "ID"))),
            ["organize_columns"] = Rows(Row(("attname", "AMT"))),
        };
        var obj = doc.DdlObject("table", V112);
        var st = doc.RenderDdl(obj, pars, src, Lit);
        string want =
            "CREATE TABLE \"ADMIN\".\"T\"\n(\n"
          + "    \"ID\" INTEGER NOT NULL,\n"
          + "    \"Cust Name\" CHARACTER VARYING(20) DEFAULT 'x'::\"NVARCHAR\" NOT NULL,\n"
          + "    \"AMT\" NUMERIC(12,3) DEFAULT 0,\n"
          + "    \"PID\" INTEGER,\n"
          + "    CONSTRAINT \"T_PK\" PRIMARY KEY (\"ID\", \"Cust Name\"),\n"
          + "    CONSTRAINT \"U1\" UNIQUE (\"AMT\", \"ID\"),\n"
          + "    CONSTRAINT \"U2\" UNIQUE (\"PID\"),\n"
          + "    CONSTRAINT \"T_FK\" FOREIGN KEY (\"PID\") REFERENCES \"ADMIN\".\"PARENT\" (\"ID\") ON UPDATE NO ACTION ON DELETE CASCADE\n"
          + ")\nDISTRIBUTE ON (\"Cust Name\", \"ID\")\nORGANIZE ON (\"AMT\");";
        T.Check(st.Count == 3 && st[0] == want, $"#1015 the table DDL: columns, DEFAULT, NOT NULL, keys, DISTRIBUTE ON, ORGANIZE ON:\n{(st.Count > 0 ? st[0] : "")}");
        T.Check(st.Count == 3 && st[1] == "COMMENT ON TABLE \"ADMIN\".\"T\" IS 'it''s a table';"
            && st[2] == "COMMENT ON COLUMN \"ADMIN\".\"T\".\"Cust Name\" IS 'customer''s name';", $"#1015 the comments are literals with doubled quotes: {string.Join(" | ", st.Skip(1))}");
        // No distribution row: RANDOM. No organize row: no clause.
        var src2 = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>>(src)
        {
            ["distribution_columns"] = Rows(), ["organize_columns"] = Rows(), ["primary_key"] = Rows(), ["unique_keys"] = Rows(), ["foreign_keys"] = Rows(),
            ["table"] = Rows(Row(("schema", "ADMIN"), ("tablename", "T"), ("objtype", "TABLE"), ("description", null))),
            ["columns"] = Rows(Col("X", "INTEGER", false, null)),
        };
        var st2 = doc.RenderDdl(obj, pars, src2, Lit);
        T.Check(st2.Count == 1 && st2[0] == "CREATE TABLE \"ADMIN\".\"T\"\n(\n    \"X\" INTEGER\n)\nDISTRIBUTE ON RANDOM;", $"#1015 a table with no keys and RANDOM distribution: {string.Join(" | ", st2)}");
        // The guards: an external table is refused; 0 or 2 object rows are errors.
        var ext = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>>(src2) { ["table"] = Rows(Row(("schema", "ADMIN"), ("tablename", "T"), ("objtype", "EXTERNAL TABLE"), ("description", null))) };
        T.Check(Fails(() => doc.RenderDdl(obj, pars, ext, Lit)).Contains("objtype is 'EXTERNAL TABLE': only a permanent table"), "#1015 the DDL rule refuses an external table");
        var two = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>>(src2) { ["table"] = Rows(table, table) };
        T.Check(Fails(() => doc.RenderDdl(obj, pars, two, Lit)).Contains("2 object rows, not 1"), "#1015 two object rows are an error");
        var zero = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>>(src2) { ["table"] = Rows() };
        T.Check(Fails(() => doc.RenderDdl(obj, pars, zero, Lit)).Contains("0 object rows, not 1"), "#1015 no object row is an error, never empty DDL");

        // View: the definition ends with ';', so no second terminator.
        var view = doc.RenderDdl(doc.DdlObject("view", V72), P(("schema", "S"), ("view", "V")),
            new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>> { ["view"] = Rows(Row(("schema", "S"), ("viewname", "V"), ("description", "d"), ("definition", "SELECT 1; "), ("objtype", "VIEW"))) }, Lit);
        T.Check(view.Count == 2 && view[0] == "CREATE OR REPLACE VIEW \"S\".\"V\" AS\nSELECT 1; " && view[1] == "COMMENT ON VIEW \"S\".\"V\" IS 'd';", $"#1015 the view DDL: {string.Join(" | ", view)}");
        // _v_view also lists a materialized, system and management view for an ADMIN user: no CREATE VIEW for them.
        foreach (var kind in new[] { "MATERIALIZED VIEW", "SYSTEM VIEW", "MANAGEMENT VIEW" })
        {
            var notPlain = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>> { ["view"] = Rows(Row(("schema", "S"), ("viewname", "V"), ("description", "d"), ("definition", "SELECT 1;"), ("objtype", kind))) };
            T.Check(Fails(() => doc.RenderDdl(doc.DdlObject("view", V72), P(("schema", "S"), ("view", "V")), notPlain, Lit)).Contains("not rendered as CREATE VIEW"), $"#1015 the view rule refuses a {kind}");
        }
        // Procedure: EXECUTE AS and VARARGS come from BOOLEAN fields.
        IReadOnlyList<string> Proc(bool varargs, object owner) => doc.RenderDdl(doc.DdlObject("procedure", V72), P(("schema", "S"), ("procedure", "P"), ("arguments", "(INTEGER)")),
            new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>> { ["procedure"] = Rows(Row(("schema", "S"), ("procedure", "P"), ("arguments", varargs ? "()" : "(INTEGER)"),
                ("returns", "INTEGER"), ("varargs", varargs), ("executedasowner", owner), ("description", null), ("proceduresource", "\nBEGIN RETURN 1; END;\n"))) }, Lit);
        var p1 = Proc(false, false);
        T.Check(p1.Count == 1 && p1[0] == "CREATE OR REPLACE PROCEDURE \"S\".\"P\"(INTEGER)\nRETURNS INTEGER\nEXECUTE AS CALLER\nLANGUAGE NZPLSQL AS\nBEGIN_PROC\nBEGIN RETURN 1; END;\nEND_PROC;", $"#1015 the procedure DDL: {p1[0]}");
        var p2 = Proc(true, "t");
        T.Check(p2[0].Contains("\"P\"(VARARGS)\n") && p2[0].Contains("EXECUTE AS OWNER"), $"#1015 VARARGS and EXECUTE AS OWNER: {p2[0]}");
        // Sequence: numbers are written with the invariant culture.
        var old = System.Globalization.CultureInfo.CurrentCulture;
        System.Globalization.CultureInfo.CurrentCulture = new System.Globalization.CultureInfo("de-DE");
        try
        {
            var seq = doc.RenderDdl(doc.DdlObject("sequence", V72), P(("database", "D"), ("schema", "S"), ("sequence", "Q")),
                new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>> { ["sequence"] = Rows(Row(("data_type", "BIGINT"), ("start_with", 5L), ("increment_by", 3L),
                    ("min_value", 1L), ("max_value", 1234567.0m), ("is_cycled", true))) }, Lit);
            T.Check(seq.Count == 1 && seq[0] == "CREATE SEQUENCE \"S\".\"Q\" AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1234567.0 CYCLE;", $"#1015 the sequence DDL: {seq[0]}");
            T.Check(Fails(() => doc.RenderDdl(doc.DdlObject("sequence", V72), P(("database", "D"), ("schema", "S"), ("sequence", "Q")),
                new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>> { ["sequence"] = Rows(Row(("data_type", null), ("start_with", 5L), ("increment_by", 3L),
                    ("min_value", 1L), ("max_value", 9L), ("is_cycled", false))) }, Lit)).Contains("DATATYPE OID"), "#1015 a sequence with an unknown type is refused");
        }
        finally { System.Globalization.CultureInfo.CurrentCulture = old; }
        T.Check(CatalogQueries.IsTrue(true) && CatalogQueries.IsTrue("t") && CatalogQueries.IsTrue(1) && !CatalogQueries.IsTrue("F") && !CatalogQueries.IsTrue(0) && !CatalogQueries.IsTrue(null) && !CatalogQueries.IsTrue(" no "),
            "#1015 the BOOLEAN test of the file");
        T.Check(CatalogQueries.IsSet("0") && CatalogQueries.IsSet(0) && !CatalogQueries.IsSet("") && !CatalogQueries.IsSet(null), "#1015 the presence test: DEFAULT 0 is set");
    }

    internal static byte[] Table(string[] names, params string?[][] rows)
    {
        var desc = Cat(new[] { new byte[] { (byte)(names.Length >> 8), (byte)names.Length } }
            .Concat(names.Select(n => Cat(Encoding.UTF8.GetBytes(n + "\0"), BE(1043), new byte[] { 0, 4 }, BE(-1), new byte[] { 0 }))).ToArray());
        var parts = new List<byte[]> { Frame('T', desc) };
        foreach (var r in rows)
        {
            var bm = new byte[(names.Length + 7) / 8];
            var body = new List<byte>();
            for (int i = 0; i < r.Length; i++)
            {
                if (r[i] is null) continue;
                bm[i / 8] |= (byte)(0x80 >> (i % 8));
                var b = Encoding.UTF8.GetBytes(r[i]!);
                body.AddRange(BE(b.Length + 4)); body.AddRange(b);
            }
            parts.Add(Frame('D', Cat(bm, body.ToArray())));
        }
        parts.Add(Tag("SELECT"));
        return Cat(parts.ToArray());
    }

    private static void ThroughTheWire()
    {
        using var f = new Nps();
        var sent = new List<string>();
        f.Extra = st =>
        {
            lock (sent) sent.Add(st);
            if (st == "SELECT identifier_case") return Table(new[] { "IDENTIFIER_CASE" }, new[] { "UPPERCASE" });
            if (st.Contains("FROM _v_table WHERE schema LIKE")) return Table(new[] { "DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID" },
                new[] { "DB", "ADMIN", "T1", "TABLE", "O", null, "300001" }, new[] { "DB", "ADMIN", "T2", "TABLE", "O", "two", "300002" });
            if (st.Contains("FROM _v_view WHERE schema LIKE")) return Frame('E', Encoding.UTF8.GetBytes("ERROR:  Permission denied on \"_V_VIEW\".\n\0"));
            if (st.Contains("FROM _v_relation_column")) return Table(new[] { "DATABASE", "SCHEMA", "RELATION" });
            if (st.Contains("FROM _v_sequence")) return Table(new[] { "DATABASE", "SCHEMA", "SEQNAME", "OWNER", "OBJID" });
            if (st.Contains("FROM _v_table WHERE schema = 'ADMIN' AND tablename = 'GONE'")) return Table(new[] { "DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID" });
            return null;
        };
        using var c = Open(f);
        var cat = c.Catalog;
        var tables = cat.Tables(schemaPattern: "ADM%", tablePattern: "T_");
        T.Check(tables.Rows.Count == 2 && (string)tables.Rows[1]["tablename"] == "T2" && tables.Rows[0].IsNull("description") && tables.Columns[0].ColumnName == "database",
            $"#1015 Tables gives the rows of the catalog: {tables.Rows.Count}");
        T.Check(sent.Any(s => s.Contains("schema LIKE 'ADM%' AND tablename LIKE 'T_' AND objtype LIKE '%' AND objid >  200000")), $"#1015 Tables sends the query of the file: {sent.LastOrDefault()}");
        // A failed read is an error, never an empty table.
        string denied = Fails(() => cat.Views());
        T.Check(denied.Contains("Permission denied"), $"#1015 a failed catalog read throws: {denied}");
        T.Check(Scalar(c, "SELECT 42") == "42", "#1015 the connection stays usable after the failed read");
        // A list with no row is an empty table with its columns; a lookup with no row is an error.
        var seqs = cat.Sequences();
        T.Check(seqs.Rows.Count == 0 && seqs.Columns.Count == 5, "#1015 a list with no row is an empty table");
        string missing = Fails(() => cat.Columns("ADMIN", "NO_SUCH"));
        T.Check(missing.Contains("found no row: no such object"), $"#1015 the columns of a missing relation are an error: {missing}");
        string noDdl = Fails(() => cat.TableDdl("ADMIN", "GONE"));
        T.Check(noDdl.Contains("no table (schema=ADMIN, relation=GONE)") && noDdl.Contains("no such object"), $"#1015 the DDL of a missing table is an error: {noDdl}");
        T.Check(Fails(() => cat.Ddl("index", P())).Contains("no active row for DDL object 'index'"), "#1015 an unknown DDL kind is an error");
        T.Check(Fails(() => cat.Ddl("table", P(("schema", "S"), ("relation", "R"), ("bogus", 1)))).Contains("has no parameter bogus"), "#1015 an unknown DDL parameter is an error");
        T.Check(cat.QueryKeys.Contains("tables") && cat.DdlKinds.SequenceEqual(new[] { "table", "view", "procedure", "synonym", "sequence", "external_table" }), "#1015 the keys and DDL kinds come from the file");
        // The async form.
        var ta = Task.Run(async () => await cat.QueryAsync("tables", P(("table_pattern", "T%")))).GetAwaiter().GetResult();
        T.Check(ta.Rows.Count == 2, "#1015 QueryAsync gives the same rows");

        // GetSchema.
        var mdc = c.GetSchema();
        var names = mdc.Rows.Cast<DataRow>().Select(r => (string)r["CollectionName"]).ToList();
        T.Check(new[] { "MetaDataCollections", "Restrictions", "DataSourceInformation", "Databases", "Schemas", "Tables", "Views", "Columns", "Procedures", "Synonyms", "Sequences", "PrimaryKeys", "UniqueKeys", "ForeignKeys", "ReferencingKeys" }
            .All(names.Contains), $"#1015 GetSchema lists the standard collections: {string.Join(",", names)}");
        var tablesRow = mdc.Rows.Cast<DataRow>().First(r => (string)r["CollectionName"] == "Tables");
        T.Check((int)tablesRow["NumberOfRestrictions"] == 4, $"#1015 Tables has 4 restrictions: {tablesRow["NumberOfRestrictions"]}");
        var res = c.GetSchema("Restrictions").Rows.Cast<DataRow>().Where(r => (string)r["CollectionName"] == "Tables").Select(r => (string)r["RestrictionName"]).ToList();
        T.Check(res.SequenceEqual(new[] { "database", "schema_pattern", "table_pattern", "objtype_pattern" }), $"#1015 the restrictions are the parameters of the file: {string.Join(",", res)}");
        var gs = c.GetSchema("tables", new[] { null, "ADM%", null, "TABLE" });
        T.Check(gs.Rows.Count == 2 && gs.TableName == "Tables" && sent.Last().Contains("schema LIKE 'ADM%' AND tablename LIKE '%' AND objtype LIKE 'TABLE'"), $"#1015 GetSchema(Tables) with restrictions: {sent.Last()}");
        T.Check(Fails(() => c.GetSchema("Views")).Contains("Permission denied"), "#1015 GetSchema throws on a failed read");
        T.Check(Fails(() => c.GetSchema("NoSuch")).StartsWith("ArgumentException GetSchema: no collection 'NoSuch'"), "#1015 an unknown collection is an ArgumentException");
        T.Check(Fails(() => c.GetSchema("Tables", new[] { "a", "b", "c", "d", "e" })).Contains("has 4 restrictions"), "#1015 too many restrictions are refused");
        T.Check(Fails(() => c.GetSchema("Columns")).Contains("needs the parameter 'schema'"), "#1015 Columns needs its schema and relation");
        var dsi = c.GetSchema("DataSourceInformation");
        T.Check(dsi.Rows.Count == 1 && (string)dsi.Rows[0]["DataSourceProductVersionNormalized"] == "11.2.0.0", "#1015 DataSourceInformation has the server version");
        c.Close();
        T.Check(Fails(() => c.GetSchema()).StartsWith("InvalidOperationException"), "#1015 GetSchema needs an open connection");
    }
}
