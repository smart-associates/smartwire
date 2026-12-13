using System.Data;
using System.Text;
using System.Text.Json.Nodes;
using SmartAssociates.SmartWire;
using static Wire155;

// Wave 2 (CATALOG-AND-LOAD.md sections 3 to 5): the eleven new catalog
// functions, the external-table DDL wrapper and ExportDdl. The order of an
// export is data (ddl.export in the catalog file): the tests change a row of
// the file and watch the export change, with no code change.
internal static class CatalogExport
{
    private static readonly int[] V112 = { 11, 2, 1, 10 };
    private static Dictionary<string, object?> P(params (string, object?)[] p) => p.ToDictionary(x => x.Item1, x => x.Item2);
    private static IReadOnlyDictionary<string, object?> Row(params (string, object?)[] p) => P(p);
    private static IReadOnlyList<IReadOnlyDictionary<string, object?>> Rows(params IReadOnlyDictionary<string, object?>[] r) => r;

    private static string Fails(Action a)
    {
        try { a(); return "OK"; }
        catch (SmartWireException e) { return "SWE " + e.Message; }
        catch (Exception e) { return e.GetType().Name + " " + e.Message; }
    }

    // The lists of a fake schema MY_S, by query key.
    // Every list row of the real catalog carries DATABASE and SCHEMA; the export reads them for the DDL parameters.
    private static IReadOnlyList<IReadOnlyDictionary<string, object?>> Lists(string key, IReadOnlyDictionary<string, object?> p)
        => Raw(key, p).Select(r => (IReadOnlyDictionary<string, object?>)new Dictionary<string, object?>(r) { ["database"] = "DB", ["schema"] = "MY_S" }).ToList();

    private static IReadOnlyList<IReadOnlyDictionary<string, object?>> Raw(string key, IReadOnlyDictionary<string, object?> p) => key switch
    {
        "schemas" => Rows(Row(("schema", "MY_S"))),
        "sequences" => Rows(Row(("seqname", "SQ1"))),
        "tables" => (string?)p["objtype_pattern"] == "TABLE"
            ? Rows(Row(("tablename", "T_NEW"), ("objid", 300009L)), Row(("tablename", "T_OLD"), ("objid", 300001L)))
            : Rows(Row(("tablename", "EXT1"), ("objid", 300003L))),
        "plain_views" => Rows(Row(("viewname", "V1"), ("objid", 300005L))),
        "procedures" => Rows(Row(("procedure", "P1"), ("arguments", "(INTEGER)"))),
        "synonyms" => Rows(Row(("synonym_name", "SY1"))),
        _ => throw new InvalidOperationException("unexpected list " + key),
    };

    private static async Task<(IReadOnlyList<string> Out, List<(string Key, IReadOnlyDictionary<string, object?> P)> Calls)> Export(
        CatalogQueries doc, string schema, string? database = null, IReadOnlyList<string>? kinds = null, Func<string, string, bool>? refuse = null)
    {
        var calls = new List<(string, IReadOnlyDictionary<string, object?>)>();
        var res = await SmartWireCatalog.ExportCore(doc, V112, schema, database, kinds,
            (key, p) => { calls.Add((key, p)); return new ValueTask<IReadOnlyList<IReadOnlyDictionary<string, object?>>>(Lists(key, p)); },
            (obj, kind, pars, fetch) =>
            {
                string name = string.Join("/", pars.Where(x => x.Key is not ("database" or "schema")).Select(x => (string?)x.Value));
                if (refuse?.Invoke(kind, name) == true) throw new SmartWireException("the rule refuses it (guard)");
                return new ValueTask<IReadOnlyList<string>>(new[] { $"{kind}:{name};" });
            });
        return (res, calls);
    }

    private static JsonNode Mutable() => JsonNode.Parse(Encoding.UTF8.GetString(CatalogQueries.ShippedBytes()))!;
    private static JsonArray Order(JsonNode n) => n["ddl"]!["export"]!["order"]!.AsArray();

    public static void Run()
    {
        var doc = CatalogQueries.Shipped;

        // The order comes from the file: sequence, table, external_table, view, procedure, synonym.
        var (all, calls) = Export(doc, "MY_S").GetAwaiter().GetResult();
        T.Check(all.SequenceEqual(new[] { "sequence:SQ1;", "table:T_OLD;", "table:T_NEW;", "external_table:EXT1;", "view:V1;", "procedure:P1/(INTEGER);", "synonym:SY1;" }),
            "#ExportDdl the order is the order of the file; tables sort by OBJID: " + string.Join(" ", all));
        // The schema check runs first, with the exact schema as an escaped LIKE value.
        T.Check(calls[0].Key == "schemas" && (string)calls[0].P["schema_pattern"]! == "MY\\_S" && (long)calls[0].P["min_schemaid"]! == 0,
            "#ExportDdl the schema check goes first and escapes the underscore of the name");
        T.Check(calls.All(c => c.P.ContainsKey("schema_pattern") && !c.P.ContainsKey("database")), "#ExportDdl a null database is not given");
        var (_, withDb) = Export(doc, "MY_S", "DB1").GetAwaiter().GetResult();
        T.Check(withDb.All(c => (string?)c.P["database"] == "DB1"), "#ExportDdl a database is given to every list");

        // Data decides: a changed rule_order and an inactive row change the export with no code change.
        var n = Mutable();
        var ord = Order(n);
        foreach (var r in ord) { if ((string?)r!["object"] == "view") r["rule_order"] = 5; if ((string?)r["object"] == "synonym") r["is_active"] = false; }
        var changed = Export(CatalogQueries.Parse(n.ToJsonString()), "MY_S").GetAwaiter().GetResult().Out;
        T.Check(changed.First() == "view:V1;" && !changed.Any(s => s.StartsWith("synonym")), "#ExportDdl a row of the file moves a kind and switches another off: " + string.Join(" ", changed));
        // A row that does not hold the server version is skipped (a version range from the rows).
        var n2 = Mutable();
        foreach (var r in Order(n2)) if ((string?)r!["object"] == "procedure") r["max_nps"] = "7.2";
        T.Check(!Export(CatalogQueries.Parse(n2.ToJsonString()), "MY_S").GetAwaiter().GetResult().Out.Any(s => s.StartsWith("procedure")), "#ExportDdl a max_nps below the server drops the row");

        // The filter: lower-cased, in file order, with the guards.
        var f = Export(doc, "MY_S", null, new[] { "VIEW", "Table" }).GetAwaiter().GetResult().Out;
        T.Check(f.SequenceEqual(new[] { "table:T_OLD;", "table:T_NEW;", "view:V1;" }), "#ExportDdl the kinds fold to lower case: " + string.Join(" ", f));
        T.Check(Fails(() => Export(doc, "MY_S", null, new string[0]).GetAwaiter().GetResult()).Contains("objects is empty"), "#ExportDdl an empty filter is an error");
        T.Check(Fails(() => Export(doc, "MY_S", null, new[] { "table", "index" }).GetAwaiter().GetResult()).Contains("no active row for index"), "#ExportDdl an unknown kind is an error");
        T.Check(Fails(() => Export(doc, "MY_S", null, new[] { "function" }).GetAwaiter().GetResult()).Contains("no active row for function"), "#ExportDdl a function is not exported: an error, not a skip");
        T.Check(Fails(() => Export(doc, "MY_S", null, new string[] { null! }).GetAwaiter().GetResult()).Contains("list of DDL kinds"), "#ExportDdl a null kind is an error");
        T.Check(Fails(() => Export(doc, "").GetAwaiter().GetResult()).Contains("needs a schema name"), "#ExportDdl an empty schema is an error");

        // Not found: the check needs the exact name, never an empty list.
        string wrongCase = Fails(() => Export(doc, "my_s").GetAwaiter().GetResult());
        T.Check(wrongCase.Contains("found no schema 'my_s'") && wrongCase.Contains("upper case"), "#ExportDdl a name in the wrong case is not found: " + wrongCase);
        string noDb = Fails(() => Export(doc, "OTHER", "DB1").GetAwaiter().GetResult());
        T.Check(noDb.Contains("found no schema 'OTHER' in database 'DB1'"), "#ExportDdl the error names the database: " + noDb);

        // A guard: the error names the object and no partial list comes back.
        string g = Fails(() => Export(doc, "MY_S", null, null, (k, nme) => k == "external_table").GetAwaiter().GetResult());
        T.Check(g.Contains("DDL export of external_table") && g.Contains("EXT1") && g.Contains("guard"), "#ExportDdl a refused object stops the export and names the object: " + g);
        var calls2 = new List<string>();
        Fails(() => SmartWireCatalog.ExportCore(doc, V112, "MY_S", null, null,
            (key, p) => new ValueTask<IReadOnlyList<IReadOnlyDictionary<string, object?>>>(Lists(key, p)),
            (obj, kind, pars, fetch) => { calls2.Add(kind); throw new SmartWireException("refused"); }).AsTask().GetAwaiter().GetResult());
        T.Check(calls2.Count == 1, "#ExportDdl the export stops at the first refused object");
        T.Check(SmartWireCatalog.EscapeLike("A_B%C\\D") == "A\\_B\\%C\\\\D", "#ExportDdl EscapeLike escapes underscore, percent and backslash");

        ThroughTheWire();
    }

    private static void ThroughTheWire()
    {
        using var f = new Nps();
        var sent = new List<string>();
        f.Extra = st =>
        {
            lock (sent) sent.Add(st);
            if (st == "SELECT identifier_case") return Catalog1015.Table(new[] { "IDENTIFIER_CASE" }, new[] { "UPPERCASE" });
            if (st.Contains("FROM _v_external")) return Catalog1015.Table(new[] { "SCHEMA", "TABLENAME", "DATAOBJECT" });
            if (st.Contains("FROM _v_schema")) return Catalog1015.Table(new[] { "DATABASE", "SCHEMA", "OWNER", "SCHEMAID" }, new[] { "DB", "MY_S", "O", "1" });
            if (st.Contains("FROM _v_sequence")) return Catalog1015.Table(new[] { "DATABASE", "SCHEMA", "SEQNAME", "OWNER", "OBJID" });
            if (st.Contains("_v_")) return Catalog1015.Table(new[] { "X" }, new[] { "1" });
            return null;
        };
        using var c = Open(f);
        var cat = c.Catalog;
        (string Name, Func<DataTable> Sync, Func<Task<DataTable>> Async, string Contains)[] cases =
        {
            ("TableSizes", () => cat.TableSizes("T%", "S%"), () => cat.TableSizesAsync("T%", "S%"), "FROM _v_table_storage_stat"),
            ("Sessions", () => cat.Sessions("U%", "D%"), () => cat.SessionsAsync("U%", "D%"), "FROM _v_session"),
            ("RunningQueries", () => cat.RunningQueries(), () => cat.RunningQueriesAsync(), "FROM _v_qrystat"),
            ("QueryHistory", () => cat.QueryHistory("U%", "D%"), () => cat.QueryHistoryAsync("U%", "D%"), "FROM _v_qryhist"),
            ("Users", () => cat.Users("U%"), () => cat.UsersAsync("U%"), "FROM _v_user"),
            ("Groups", () => cat.Groups("G%"), () => cat.GroupsAsync("G%"), "FROM _v_group"),
            ("GroupMembers", () => cat.GroupMembers("G%", "U%"), () => cat.GroupMembersAsync("G%", "U%"), "FROM _v_groupusers"),
            ("Functions", () => cat.Functions("F%", "S%"), () => cat.FunctionsAsync("F%", "S%"), "FROM _v_function"),
            ("Aggregates", () => cat.Aggregates("A%", "S%"), () => cat.AggregatesAsync("A%", "S%"), "FROM _v_aggregate"),
            ("Objects", () => cat.Objects("O%", "S%", "TABLE"), () => cat.ObjectsAsync("O%", "S%", "TABLE"), "FROM _v_objects"),
            ("PlainViews", () => cat.PlainViews("V%", "S%"), () => cat.PlainViewsAsync("V%", "S%"), "FROM _v_view"),
        };
        foreach (var (name, sync, async, contains) in cases)
        {
            sent.Clear();
            var t1 = sync();
            string s1 = sent.Last(s => s.Contains("_v_"));
            sent.Clear();
            var t2 = async().GetAwaiter().GetResult();
            string s2 = sent.Last(s => s.Contains("_v_"));
            T.Check(t1.Rows.Count == 1 && t2.Rows.Count == 1 && s1 == s2 && s1.Contains(contains), $"#ExportDdl {name} and {name}Async send the same query of the file: {s1}");
        }
        // Parameters reach the SQL as literals, and includeSystem opens the object id filter.
        cat.Functions("F%", "S%");
        T.Check(sent.Last(s => s.Contains("_v_function")).Contains("'F%'") && sent.Last().Contains("objid >  200000"), "#ExportDdl Functions: pattern literal and the default object id bound: " + sent.Last());
        cat.Functions(includeSystem: true);
        T.Check(sent.Last(s => s.Contains("_v_function")).Contains("objid >  0"), "#ExportDdl Functions(includeSystem) lists the built-in functions: " + sent.Last());
        cat.TableSizes(includeSystem: true);
        T.Check(sent.Last(s => s.Contains("_v_table_storage_stat")).Contains("objid >  0"), "#ExportDdl TableSizes(includeSystem) sets the bound to 0");
        // An injection attempt stays a literal.
        cat.Users("x' OR '1'='1");
        T.Check(sent.Last(s => s.Contains("_v_user")).Contains("'X'' OR ''1''=''1'"), "#ExportDdl a pattern with a quote stays one literal (a plain pattern folds to upper case, 5.1)");

        // external_table: no row is an error (empty_means not_found), never an empty table.
        string nf = Fails(() => cat.ExternalTable("S", "NOPE"));
        T.Check(nf.Contains("found no row") && sent.Last(s => s.Contains("_v_external")).Contains("'NOPE'"), "#ExportDdl ExternalTable of a missing table is an error: " + nf);
        string nfa = Fails(() => cat.ExternalTableAsync("S", "NOPE").GetAwaiter().GetResult());
        T.Check(nfa.Contains("found no row"), "#ExportDdl ExternalTableAsync of a missing table is an error too");
        string nfd = Fails(() => cat.ExternalTableDdl("S", "NOPE"));
        T.Check(nfd.Contains("no external_table (schema=S, relation=NOPE)"), "#ExportDdl ExternalTableDdl of a missing table is an error: " + nfd);

        // ExportDdl on the wire: the schema check runs first; no row is an error.
        sent.Clear();
        string none = Fails(() => cat.ExportDdl("OTHER_S"));
        T.Check(none.Contains("found no schema 'OTHER_S'") && sent.Count(s => s.Contains("_v_")) == 1 && sent.Last(s => s.Contains("_v_")).Contains("FROM _v_schema"),
            "#ExportDdl the wire export asks for the schema first and stops: " + none);
        string noneA = Fails(() => cat.ExportDdlAsync("OTHER_S").GetAwaiter().GetResult());
        T.Check(noneA.Contains("found no schema"), "#ExportDdl ExportDdlAsync gives the same error");
        T.Check(Fails(() => cat.ExportDdl("MY_S", null, new string[0])).Contains("objects is empty"), "#ExportDdl the empty filter is refused before any query");
        // A found schema with no object of the six kinds: an empty list, not an error.
        var empty = cat.ExportDdl("MY_S", null, new[] { "sequence" });
        T.Check(empty.Count == 0, "#ExportDdl an existing schema with no object gives an empty list");
        c.Close();
    }
}
