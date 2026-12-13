using System.Text;
using System.Text.Json.Nodes;
using SmartAssociates.SmartWire;

// Batch B1 (#944): the DDL renderer refuses unsafe catalog text. A column
// default, a view definition and a procedure body are text of the owner of the
// object. A raw fragment must stay ONE piece of ONE statement: no ';' outside a
// literal, a quoted name or a comment, no literal or comment that does not end,
// no trailing "--" comment, and no END_PROC inside a procedure body. NPS block
// comments NEST, so every scanner counts the depth of /* */. A NULL value in a
// {f:literal} or {f:ident} placeholder is an error.
internal static class Render944
{
    private static readonly int[] V112 = { 11, 2, 1, 10 };
    private static string Lit(object? v) => SmartWireCommand.Literal(v);
    private static Dictionary<string, object?> P(params (string, object?)[] p) => p.ToDictionary(x => x.Item1, x => x.Item2);
    private static IReadOnlyDictionary<string, object?> Row(params (string, object?)[] p) => P(p);
    private static IReadOnlyList<IReadOnlyDictionary<string, object?>> Rows(params IReadOnlyDictionary<string, object?>[] r) => r;
    private static Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>> Src(params (string, IReadOnlyList<IReadOnlyDictionary<string, object?>>)[] s)
        => s.ToDictionary(x => x.Item1, x => x.Item2);

    private static string Fails(Func<object?> a)
    {
        try { a(); return "OK"; }
        catch (SmartWireException e) { return "SWE " + e.Message; }
        catch (Exception e) { return e.GetType().Name + " " + e.Message; }
    }

    // ---- the three raw fields ---------------------------------------------------

    private static IReadOnlyList<string> Table(CatalogQueries doc, string? coldefault, string? description = null, string format = "INTEGER") =>
        doc.RenderDdl(doc.DdlObject("table", V112), P(("schema", "S"), ("relation", "T")), Src(
            ("table", Rows(Row(("schema", "S"), ("tablename", "T"), ("objtype", "TABLE"), ("description", description)))),
            ("columns", Rows(Row(("attname", "C"), ("format_type", format), ("attnotnull", false), ("coldefault", coldefault), ("description", null)))),
            ("primary_key", Rows()), ("unique_keys", Rows()), ("foreign_keys", Rows()), ("distribution_columns", Rows()), ("organize_columns", Rows())), Lit);

    private static IReadOnlyList<string> View(CatalogQueries doc, string definition) =>
        doc.RenderDdl(doc.DdlObject("view", V112), P(("schema", "S"), ("view", "V")), Src(
            ("view", Rows(Row(("schema", "S"), ("viewname", "V"), ("description", "d"), ("definition", definition), ("objtype", "VIEW"))))), Lit);

    private static IReadOnlyList<string> Proc(CatalogQueries doc, string body, string returns = "INTEGER") =>
        doc.RenderDdl(doc.DdlObject("procedure", V112), P(("schema", "S"), ("procedure", "P"), ("arguments", "(INTEGER)")), Src(
            ("procedure", Rows(Row(("schema", "S"), ("procedure", "P"), ("arguments", "(INTEGER)"), ("returns", returns), ("varargs", false),
                ("executedasowner", false), ("description", null), ("proceduresource", body))))), Lit);

    private static JsonNode Mutable() => JsonNode.Parse(Encoding.UTF8.GetString(CatalogQueries.ShippedBytes()))!;
    private static JsonNode Rule(JsonNode doc, string kind) => doc["ddl"]!["objects"]!.AsArray().First(o => (string?)o!["object"] == kind)!;

    public static void Run()
    {
        var doc = CatalogQueries.Shipped;

        // Data stays data: ', \ and ; inside a literal, a quoted name or a comment that ends.
        string quoted = "'it''s \\ ; x'::\"NVARCHAR\"";
        T.Check(Table(doc, quoted)[0].Contains(" DEFAULT " + quoted), "#944 a literal with a quote, a backslash and a semicolon stays data");
        T.Check(Table(doc, "\"a;b\"(1)")[0].Contains("DEFAULT \"a;b\"(1)"), "#944 a ';' in a quoted name stays data");
        T.Check(Table(doc, "1 /* ; */ + 2")[0].Contains("DEFAULT 1 /* ; */ + 2"), "#944 a ';' in a block comment stays data");
        T.Check(Table(doc, "1 -- ;\n + 2")[0].Contains("DEFAULT 1 -- ;\n + 2"), "#944 a ';' in a line comment that ends stays data");
        string text = "SELECT ID FROM ADMIN.T WHERE (CUST <> 'a''b\\ ;c');";
        var v = View(doc, text);
        T.Check(v.Count == 2 && v[0].EndsWith("AS\n" + text), "#944 a view definition ends with one ';' and gets no second terminator");
        T.Check(View(doc, text[..^1])[0].EndsWith("c');"), "#944 a view definition without ';' gets the terminator");
        string body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n";
        T.Check(Proc(doc, body)[0].Contains("BEGIN_PROC" + body + "END_PROC;"), "#944 a procedure body keeps its ';' characters");

        // A ';' outside a literal would start a second statement.
        foreach (var bad in new[] { "0; DROP TABLE X", "0;" })
            T.Check(Fails(() => Table(doc, bad)).Contains("';'"), "#944 a ';' outside a literal is refused in a default: " + bad);
        foreach (var bad in new[] { "SELECT 1; DROP TABLE X;", "SELECT 1;;" })
            T.Check(Fails(() => View(doc, bad)).Contains("';'"), "#944 a ';' outside a literal is refused in a view: " + bad);
        // A literal, a quoted name or a comment that does not end would take the rest of the DDL.
        T.Check(Fails(() => Table(doc, "'abc")).Contains("not complete"), "#944 an unterminated literal is refused");
        T.Check(Fails(() => Table(doc, "\"abc")).Contains("not complete"), "#944 an unterminated quoted name is refused");
        T.Check(Fails(() => Table(doc, "0 /* x")).Contains("not complete"), "#944 an unterminated block comment is refused");
        T.Check(Fails(() => Table(doc, "0 -- x")).Contains("comment"), "#944 a trailing '--' comment is refused in a default");
        T.Check(Fails(() => View(doc, "SELECT 1 -- x")).Contains("comment"), "#944 a trailing '--' comment is refused in a view");
        T.Check(Fails(() => View(doc, "SELECT 'a")).Contains("not complete"), "#944 an unterminated literal is refused in a view");
        T.Check(Fails(() => Table(doc, "0\0")).Contains("NUL"), "#944 a NUL in a default is refused");
        // The other raw fields have the same rule (a type text, RETURNS).
        T.Check(Fails(() => Table(doc, null, null, "INTEGER); DROP TABLE X; --")) != "OK", "#944 a type text with a ';' is refused");
        T.Check(Fails(() => Proc(doc, body, "INTEGER; DROP TABLE X")).Contains("';'"), "#944 RETURNS with a ';' is refused");
        T.Check(Fails(() => Proc(doc, body, "INTEGER;")).Contains("';'"), "#944 only a fragment that ends its statement may end with ';': RETURNS is not one");

        // The closing word ends a procedure body early, in any case and place.
        foreach (var bad in new[] { "\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n" })
            T.Check(Fails(() => Proc(doc, bad)).Contains("END_PROC"), "#944 END_PROC inside a procedure body is refused: " + bad.Replace("\n", "\\n"));
        T.Check(Fails(() => Proc(doc, "\nBEGIN\0END;")).Contains("NUL"), "#944 a NUL in a procedure body is refused");

        // NPS block comments NEST: the depth is counted in the fragment scanner.
        // "/* /* */ ; */" is ONE comment, so the ';' is data. A scanner that stops
        // at the first "*/" would find a ';' in code and refuse it.
        T.Check(Table(doc, "1 /* /* */ ; */ + 2")[0].Contains("DEFAULT 1 /* /* */ ; */ + 2"), "#944 a ';' inside a nested block comment stays data (depth counted)");
        // "/* /* */ x" is not closed (depth 1 is left open): a scanner that stops at the
        // first "*/" would read x as code and accept the text.
        T.Check(Fails(() => Table(doc, "1 /* /* */ x")).Contains("not complete"), "#944 a nested block comment that does not close is refused");
        // After the outer comment closed, a ';' is code again.
        T.Check(Fails(() => Table(doc, "1 /* /* */ */ ;")).Contains("';'"), "#944 a ';' after a nested comment is code and refused");

        // A rule that adds text after a definition with a final ';' would make a second statement.
        var n = Mutable();
        var view = Rule(n, "view");
        view["clauses"]!["tail"] = JsonNode.Parse("{\"template\": \" WITH NO DATA\"}");
        view["clause_order"]!.AsArray().Insert(1, "tail");
        var changed = CatalogQueries.Parse(n.ToJsonString());
        T.Check(Fails(() => View(changed, "SELECT 1;")).Contains("after the end of a statement"), "#944 a clause after a ';'-final definition is refused");
        T.Check(View(changed, "SELECT 1")[0].Contains("SELECT 1 WITH NO DATA"), "#944 the same clause is fine after a definition with no ';'");
        // A raw field in the middle of a statement, at the end of a template that does not end the statement, takes no ';'.
        var n2 = Mutable();
        Rule(n2, "table")["clauses"]!["close"]!["template"] = "\n)\n{description}";
        var closeDoc = CatalogQueries.Parse(n2.ToJsonString());
        T.Check(Fails(() => Table(closeDoc, null, "x;")).Contains("';'"), "#944 a raw field of a clause that does not end its statement takes no ';'");
        T.Check(Table(closeDoc, null, "x")[0].Contains("\n)\nxDISTRIBUTE ON RANDOM;"), "#944 the same clause with plain text renders");

        // A NULL in a {f:literal} or {f:ident} placeholder is an error, never empty text.
        var n3 = Mutable();
        Rule(n3, "table")["clauses"]!["close"]!["template"] = "\n)\n{description:literal}";
        string nullLit = Fails(() => Table(CatalogQueries.Parse(n3.ToJsonString()), null, null));
        T.Check(nullLit.Contains("DDL field 'description' is NULL and cannot be a literal"), "#944 a NULL literal is an error: " + nullLit);
        T.Check(Table(CatalogQueries.Parse(n3.ToJsonString()), null, "")[0].Contains("\n)\n''DISTRIBUTE ON RANDOM;"), "#944 an empty text is a literal of its own (not NULL)");
        var n4 = Mutable();
        Rule(n4, "table")["clauses"]!["close"]!["template"] = "\n)\n{description:ident}";
        string nullId = Fails(() => Table(CatalogQueries.Parse(n4.ToJsonString()), null, null));
        T.Check(nullId.Contains("DDL field 'description' is NULL and cannot be an identifier"), "#944 a NULL identifier is an error: " + nullId);
        T.Check(Fails(() => doc.RenderDdl(doc.DdlObject("synonym", V112), P(("schema", "S"), ("synonym", "Y")), Src(
            ("synonym", Rows(Row(("schema", "S"), ("synonym_name", "Y"), ("refdatabase", "DB"), ("refschema", "S"), ("refobjname", null), ("description", null))))), Lit))
            .Contains("is NULL and cannot be an identifier"), "#944 a NULL name in a synonym rule is an error");
        T.Check(Fails(() => SmartWireCommand.Literal(null) is "NULL" ? CatalogQueries.QuoteIdent("") : null).Contains("must not be empty"), "#944 an empty identifier is an error");

        // Wire: ExportDdl and Ddl send the checked text only.
        ThroughTheWire();
    }

    private static void ThroughTheWire()
    {
        using var f = new Wire155.Nps();
        f.Extra = st =>
        {
            if (st == "SELECT identifier_case") return Catalog1015.Table(new[] { "IDENTIFIER_CASE" }, new[] { "UPPERCASE" });
            if (st.Contains("FROM _v_view WHERE schema = "))
                return Catalog1015.Table(new[] { "DATABASE", "SCHEMA", "VIEWNAME", "OWNER", "DESCRIPTION", "DEFINITION", "OBJTYPE" },
                    new[] { "DB", "ADMIN", "V", "O", null, "SELECT 1; DROP TABLE X;", "VIEW" });
            return null;
        };
        using var c = Wire155.Open(f);
        string refused = Fails(() => c.Catalog.ViewDdl("admin", "v"));
        T.Check(refused.Contains("holds a ';' outside a literal"), "#944 ViewDdl refuses a hostile definition through the wire: " + refused);
    }
}
