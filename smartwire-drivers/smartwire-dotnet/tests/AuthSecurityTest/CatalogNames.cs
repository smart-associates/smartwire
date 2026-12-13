using System.Data;
using SmartAssociates.SmartWire;
using static Wire155;

// Batch B1 (CATALOG-AND-LOAD.md 5.1): the name rule. Every named catalog
// function folds a plain name and a plain LIKE pattern with the identifier_folds
// of the catalog file, chosen by the identifier_case of the server (read once
// for each connection). A name in double quotes keeps its case. An unknown
// identifier_case is an error. The generic Query does not fold.
internal static class CatalogNames
{
    private static Dictionary<string, object?> P(params (string, object?)[] p) => p.ToDictionary(x => x.Item1, x => x.Item2);

    private static string Fails(Action a)
    {
        try { a(); return "OK"; }
        catch (SmartWireException e) { return "SWE " + e.Message; }
        catch (Exception e) { return e.GetType().Name + " " + e.Message; }
    }

    // A fake appliance with the given identifier_case. It answers the schema
    // check for the schema "ADMIN" and the lists as empty.
    private static Nps Server(List<string> sent, string identifierCase, string schema = "ADMIN")
    {
        var f = new Nps();
        f.Extra = st =>
        {
            lock (sent) sent.Add(st);
            if (st == "SELECT identifier_case") return Catalog1015.Table(new[] { "IDENTIFIER_CASE" }, new[] { identifierCase });
            if (st.Contains("FROM _v_schema")) return Catalog1015.Table(new[] { "DATABASE", "SCHEMA", "OWNER", "SCHEMAID" }, new[] { "DB", schema, "O", "1" });
            if (st.Contains("FROM _v_table WHERE schema = 'GONE'")) return Catalog1015.Table(new[] { "DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID" });
            if (st.Contains("FROM _v_table WHERE schema = ")) return Catalog1015.Table(new[] { "DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID" },
                new[] { "DB", "ADMIN", "T", "TABLE", "O", null, "300001" });
            if (st.Contains("_v_")) return Catalog1015.Table(new[] { "DATABASE", "SCHEMA", "X" });
            return null;
        };
        return f;
    }

    public static void Run()
    {
        var doc = CatalogQueries.Shipped;

        // ---- the fold function ------------------------------------------------
        T.Check(doc.FoldName("UPPERCASE", "admin") == "ADMIN", "#5.1 a plain name folds to upper case on an UPPERCASE system");
        T.Check(doc.FoldName("LOWERCASE", "AdMiN") == "admin", "#5.1 a plain name folds to lower case on a LOWERCASE system (a scripted server)");
        T.Check(doc.FoldName("UPPERCASE", "icx_straße") == "ICX_STRAßE", "#5.1 the fold works on each character: ß stays ß, never SS (NPS stores ICX_STRAßE)");
        T.Check(doc.FoldName("LOWERCASE", "İX") == "İx", "#5.1 a character with a 2-character lower form (İ) stays");
        T.Check(doc.FoldName("UPPERCASE", "ᾀa") == "ᾀA", "#5.1 a Greek letter with a 2-character upper form stays, like the Python fold");
        T.Check(doc.FoldName("UPPERCASE", "ı") == "I", "#5.1 the dotless i has the single-character upper form I");
        T.Check(doc.FoldName("UPPERCASE", "😀𐐨") == "😀𐐀", "#5.1 a surrogate pair folds as one character (Deseret small letter)");
        T.Check(doc.FoldName(null, "\"MixedCase\"") == "MixedCase", "#5.1 a quoted name keeps its case and needs no identifier_case");
        T.Check(doc.FoldName("UPPERCASE", "\"O'Brien\"") == "O'Brien", "#5.1 a single quote inside a quoted name is a normal character");
        T.Check(doc.FoldName("UPPERCASE", "\"a\"\"b\"") == "a\"b", "#5.1 a doubled quote inside a quoted name is one quote");
        T.Check(doc.FoldName("UPPERCASE", "\"\"") == "", "#5.1 the quoted empty name gives an empty name (the callers refuse it)");
        foreach (var bad in new[] { "\"abc", "\"a\"b\"", "\"", "\"abc\"\"" })
            T.Check(Fails(() => doc.FoldName("UPPERCASE", bad)).Contains("is not complete"), "#5.1 an incomplete quoted name is an error: " + bad);
        T.Check(Fails(() => doc.FoldName("MIXEDCASE", "abc")).Contains("no active identifier_folds row for identifier_case 'MIXEDCASE'"), "#5.1 an unknown identifier_case is an error, never a guess");
        T.Check(Fails(() => doc.FoldName(null, "abc")).Contains("no active identifier_folds row"), "#5.1 no identifier_case for a plain name is an error");

        // A row of the file decides: the data is the authority (no code change).
        var n = System.Text.Json.Nodes.JsonNode.Parse(System.Text.Encoding.UTF8.GetString(CatalogQueries.ShippedBytes()))!;
        var rows = n["identifier_folds"]!["rows"]!.AsArray();
        foreach (var r in rows) if ((string?)r!["identifier_case"] == "UPPERCASE") r["fold"] = "lower";
        T.Check(CatalogQueries.Parse(n.ToJsonString()).FoldName("UPPERCASE", "AbC") == "abc", "#5.1 a changed fold row changes the fold with no code change");
        foreach (var r in rows) if ((string?)r!["identifier_case"] == "UPPERCASE") r["is_active"] = false;
        T.Check(Fails(() => CatalogQueries.Parse(n.ToJsonString()).FoldName("UPPERCASE", "abc")).Contains("no active identifier_folds row"), "#5.1 an inactive fold row is not used");

        ThroughTheWire();
        Lowercase();
    }

    private static void ThroughTheWire()
    {
        var sent = new List<string>();
        using var f = Server(sent, "UPPERCASE");
        using var c = Open(f);
        var cat = c.Catalog;

        // export_ddl with a plain lower-case schema exports ADMIN; the schema check sends the folded name.
        var all = cat.ExportDdl("admin");
        T.Check(all.Count == 0, "#5.1 an existing schema with no object gives an empty export: " + all.Count);
        T.Check(sent.Any(s => s.Contains("FROM _v_schema WHERE schema LIKE 'ADMIN'")), "#5.1 ExportDdl('admin') asks for the schema ADMIN: " + string.Join(" | ", sent.Where(s => s.Contains("_v_schema"))));
        T.Check(sent.Count(s => s == "SELECT identifier_case") == 1, "#5.1 identifier_case is read once");

        // A second call on the same connection does not read it again (also the async form).
        sent.Clear();
        cat.ExportDdlAsync("admin").GetAwaiter().GetResult();
        cat.Tables(schemaPattern: "adm%", tablePattern: "t_%");
        T.Check(!sent.Contains("SELECT identifier_case"), "#5.1 the identifier_case is kept for the connection");
        T.Check(sent.Any(s => s.Contains("schema LIKE 'ADM%' AND tablename LIKE 'T\\_%'") || s.Contains("schema LIKE 'ADM%' AND tablename LIKE 'T_%'")), "#5.1 a plain LIKE pattern folds, its '%' and '_' stay: " + sent.LastOrDefault());

        // A quoted name keeps its case: the schema is not found (the server holds ADMIN).
        sent.Clear();
        string notFound = Fails(() => cat.ExportDdl("\"admin\""));
        T.Check(notFound.Contains("found no schema 'admin'"), "#5.1 the quoted name \"admin\" is not found on an UPPERCASE system: " + notFound);
        T.Check(sent.Any(s => s.Contains("FROM _v_schema WHERE schema LIKE 'admin'")), "#5.1 the quoted name goes to the server as it is");

        // The generic call does not fold.
        sent.Clear();
        cat.Query("tables", P(("table_pattern", "mixed_Case")));
        T.Check(sent.Any(s => s.Contains("tablename LIKE 'mixed_Case'")) && !sent.Contains("SELECT identifier_case"), "#5.1 the generic Query does not fold and reads no identifier_case: " + sent.LastOrDefault());
        // The values that are not names stay: the object type.
        sent.Clear();
        cat.Tables(tablePattern: "x", objTypePattern: "external table");
        T.Check(sent.Any(s => s.Contains("objtype LIKE 'external table'")) && sent.Any(s => s.Contains("tablename LIKE 'X'")), "#5.1 an object type is not a name: it keeps its text: " + sent.LastOrDefault());

        // Named lookup functions fold name, schema and database.
        sent.Clear();
        Fails(() => cat.Columns("admin", "t"));
        T.Check(sent.Any(s => s.Contains("schema = 'ADMIN' AND name = 'T'")), "#5.1 Columns folds the schema and the relation: " + sent.LastOrDefault());
        sent.Clear();
        Fails(() => cat.Columns("\"admin\"", "\"t\"", "mydb"));
        T.Check(sent.Any(s => s.Contains("schema = 'admin' AND name = 't'")) && sent.Any(s => s.Contains("\"MYDB\"..")), "#5.1 Columns keeps a quoted name, folds a plain database: " + sent.LastOrDefault());
        sent.Clear();
        Fails(() => cat.TableDdl("admin", "t"));
        T.Check(sent.Any(s => s.Contains("FROM _v_table WHERE schema = 'ADMIN' AND tablename = 'T'")), "#5.1 TableDdl folds: " + string.Join(" | ", sent));
        sent.Clear();
        Fails(() => cat.ProcedureDdl("admin", "p", "(integer)"));
        T.Check(sent.Any(s => s.Contains("'ADMIN'") && s.Contains("'P'") && s.Contains("'(integer)'")), "#5.1 the arguments of a procedure are not folded: " + sent.LastOrDefault());

        // A quoted call sends no identifier_case: a new connection, fully quoted names.
        var sent2 = new List<string>();
        using var f2 = Server(sent2, "UPPERCASE");
        using var c2 = Open(f2);
        Fails(() => c2.Catalog.Columns("\"ADMIN\"", "\"T\""));
        c2.Catalog.Tables(schemaPattern: "\"adm%\"");
        T.Check(!sent2.Contains("SELECT identifier_case"), "#5.1 a fully quoted call sends no identifier_case query");

        // The public fold function: the plain name folds, the quoted name does not.
        T.Check(cat.FoldName("admin") == "ADMIN" && cat.FoldName("\"admin\"") == "admin" && cat.GetIdentifierCase() == "UPPERCASE", "#5.1 FoldName and GetIdentifierCase are public");
        T.Check(cat.FoldNameAsync("icx_straße").GetAwaiter().GetResult() == "ICX_STRAßE", "#5.1 FoldNameAsync keeps ß");
        T.Check(Fails(() => cat.FoldName("\"abc")).Contains("is not complete"), "#5.1 FoldName refuses an incomplete quote");

        // A NULL name is not folded and a bad type is an error.
        sent.Clear();
        cat.Tables(); // all params null
        T.Check(!sent.Contains("SELECT identifier_case"), "#5.1 no plain name: no identifier_case query");
        var gen = Fails(() => cat.Query("tables", P(("table_pattern", 7))) );
        T.Check(gen == "OK", "#5.1 the generic call takes a number as text (unchanged): " + gen);

        // keys: a missing table is a not-found error, never an empty list; a table with no key is an empty list.
        string missing = Fails(() => cat.PrimaryKey("gone", "nothing"));
        T.Check(missing.Contains("no table") && missing.Contains("found no row"), "#5.1 PrimaryKey of a missing table is a not-found error: " + missing);
        foreach (var (name, call) in new (string, Action)[] {
            ("UniqueKeys", () => cat.UniqueKeys("gone", "nothing")), ("ForeignKeys", () => cat.ForeignKeys("gone", "nothing")),
            ("ReferencingKeys", () => cat.ReferencingKeys("gone", "nothing")), ("Keys", () => cat.Keys("gone", "nothing")) })
            T.Check(Fails(call).Contains("found no row"), $"#5.1 {name} of a missing table is a not-found error");
        sent.Clear();
        var keys = cat.Keys("admin", "t");
        T.Check(keys.PrimaryKey.Rows.Count == 0 && keys.UniqueKeys.Rows.Count == 0 && keys.ForeignKeys.Rows.Count == 0 && keys.ReferencingKeys.Rows.Count == 0,
            "#5.1 a table with no key gives four empty lists");
        T.Check(sent.IndexOf(sent.First(s => s.Contains("FROM _v_table WHERE"))) < sent.IndexOf(sent.First(s => s.Contains("contype = 'p'"))),
            "#5.1 Keys reads the table query first: " + string.Join(" | ", sent));
    }

    // A LOWERCASE server (a scripted one: no lab appliance has it) folds to lower case.
    // An unknown identifier_case is an error and nothing else is sent.
    private static void Lowercase()
    {
        var sent = new List<string>();
        using var f = Server(sent, "LOWERCASE", "admin");
        using var c = Open(f);
        c.Catalog.ExportDdl("ADMIN");
        T.Check(sent.Any(s => s.Contains("FROM _v_schema WHERE schema LIKE 'admin'")), "#5.1 a LOWERCASE server folds to lower case: " + string.Join(" | ", sent.Where(s => s.Contains("_v_schema"))));

        var sent2 = new List<string>();
        using var g = Server(sent2, "MIXEDCASE");
        using var d = Open(g);
        string unknown = Fails(() => d.Catalog.Tables(tablePattern: "abc"));
        T.Check(unknown.Contains("no active identifier_folds row for identifier_case 'MIXEDCASE'"), "#5.1 an unknown identifier_case is an error: " + unknown);
        T.Check(!sent2.Any(s => s.Contains("FROM _v_table")), "#5.1 an unknown identifier_case sends no catalog query");
        // A broken answer is not kept: the next call asks again.
        T.Check(sent2.Count(s => s == "SELECT identifier_case") == 1 && Fails(() => d.Catalog.Tables(tablePattern: "abc")).Contains("MIXEDCASE")
            && sent2.Count(s => s == "SELECT identifier_case") == 2, "#5.1 an unknown identifier_case is not kept");
    }
}
