package biz.smartassociates.smartwire.jdbc;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Offline checks for batch B1 of CATALOG-AND-LOAD.md:
 * <ul>
 * <li>#944: raw catalog text (a column default, a view definition, a
 *     procedure body) stays inside its statement, or the DDL is refused. The
 *     cases are those of smartwire-python/test/catalog_944_test.py.</li>
 * <li>A NULL in a {f:literal} or {f:ident} placeholder is an error, never
 *     the name "null" or an empty literal.</li>
 * <li>Section 5.1: a plain name folds to the identifier case of the server,
 *     a name in double quotes keeps its case, and catalogQuery does not fold.</li>
 * </ul>
 * The live proof is CatalogB1E2E.
 */
public class CatalogB1Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }
    static final int[] V112 = {11, 2, 1, 10};
    static final String S = "ADMIN", ARGS = "(INTEGER)";

    interface Call { void run() throws Exception; }
    static void refused(String what, String state, String part, Call c) throws Exception {
        try { c.run(); check(false, what + ": an error was expected"); }
        catch (SQLException e) {
            check(state == null || state.equals(e.getSQLState()), what + ": SQLSTATE " + state + ", got " + e.getSQLState() + " " + e.getMessage());
            check(String.valueOf(e.getMessage()).contains(part), what + ": the message has '" + part + "': " + e.getMessage());
        }
    }

    public static void main(String[] a) throws Exception {
        nullPlaceholders();
        untrustedCatalogText();
        foldUnits();
        foldThroughTheConnection();
        System.out.println("[OK] CatalogB1Test: " + checks + " checks passed");
    }

    // ---- recorded rows ---------------------------------------------------------------------

    /** A row with every column of the query key (null), then the given values. */
    @SuppressWarnings("unchecked")
    static Map<String, String> rowFor(String key, String... kv) throws SQLException {
        Map<String, String> m = new LinkedHashMap<>();
        for (Object c : (List<Object>) CatalogQueries.query(CatalogQueries.shipped(), key, V112).get("columns")) m.put(c.toString(), null);
        for (int i = 0; i < kv.length; i += 2) {
            if (!m.containsKey(kv[i])) throw new AssertionError("FAIL the query " + key + " has no column " + kv[i]);
            m.put(kv[i], kv[i + 1]);
        }
        return m;
    }

    /** The recorded catalog: one table, one view, one procedure and one synonym of the schema ADMIN. */
    static Map<String, List<Map<String, String>>> catalog() throws SQLException {
        Map<String, List<Map<String, String>>> d = new LinkedHashMap<>();
        d.put("table", new ArrayList<>(List.of(rowFor("table", "database", "DB", "schema", S, "tablename", "I944_T", "objtype", "TABLE",
            "owner", "ADMIN", "objid", "300001"))));
        d.put("columns", new ArrayList<>(List.of(
            rowFor("columns", "schema", S, "relation", "I944_T", "attnum", "1", "attname", "ID", "format_type", "INTEGER", "attnotnull", "t"),
            rowFor("columns", "schema", S, "relation", "I944_T", "attnum", "2", "attname", "CUST", "format_type", "NATIONAL CHARACTER VARYING(20)",
                "attnotnull", "t", "coldefault", "'x'::\"NVARCHAR\""))));
        for (String k : new String[]{"primary_key", "unique_keys", "foreign_keys", "distribution_columns", "organize_columns"}) d.put(k, new ArrayList<>());
        d.put("view", new ArrayList<>(List.of(rowFor("view", "database", "DB", "schema", S, "viewname", "I944_V", "owner", "ADMIN",
            "definition", "SELECT ID FROM ADMIN.I944_T;", "objtype", "VIEW"))));
        d.put("procedure_definition", new ArrayList<>(List.of(rowFor("procedure_definition", "database", "DB", "schema", S,
            "procedure", "I944_P", "proceduresignature", "I944_P(INTEGER)", "arguments", ARGS, "returns", "INTEGER", "varargs", "f",
            "executedasowner", "t", "owner", "ADMIN", "proceduresource", "\nBEGIN\n  RETURN 1;\nEND;\n"))));
        d.put("synonym", new ArrayList<>(List.of(rowFor("synonym", "database", "DB", "schema", S, "synonym_name", "I944_S",
            "refdatabase", "DB", "refschema", S, "refobjname", "I944_T", "owner", "ADMIN"))));
        return d;
    }

    static List<String> render(Map<String, Object> doc, String kind, Map<String, List<Map<String, String>>> data, String... params) throws SQLException {
        Map<String, Object> p = new LinkedHashMap<>();
        for (int i = 0; i < params.length; i += 2) p.put(params[i], params[i + 1]);
        return CatalogQueries.renderDdl(doc, kind, V112, p, (q, sql) -> {
            List<Map<String, String>> rows = data.get(q.get("key").toString());
            if (rows == null) throw new AssertionError("FAIL an unexpected query " + q.get("key"));
            return rows;
        });
    }

    /** One catalog field of the first row of one query is other text, as when another user owns the object. */
    static Map<String, List<Map<String, String>>> with(String key, int index, String field, String value) throws SQLException {
        Map<String, List<Map<String, String>>> d = catalog();
        d.get(key).get(index).put(field, value);
        return d;
    }

    static List<String> table(String dflt) throws SQLException {
        return render(CatalogQueries.shipped(), "table", with("columns", 1, "coldefault", dflt), "schema", S, "relation", "I944_T");
    }
    static List<String> view(String definition) throws SQLException {
        return render(CatalogQueries.shipped(), "view", with("view", 0, "definition", definition), "schema", S, "view", "I944_V");
    }
    static List<String> proc(String field, String value) throws SQLException {
        return render(CatalogQueries.shipped(), "procedure", with("procedure_definition", 0, field, value),
            "schema", S, "procedure", "I944_P", "arguments", ARGS);
    }

    @SuppressWarnings("unchecked")
    static Map<String, Object> rule(Map<String, Object> doc, String kind) {
        for (Object o : (List<Object>) ((Map<String, Object>) doc.get("ddl")).get("objects")) {
            Map<String, Object> r = (Map<String, Object>) o;
            if (kind.equals(r.get("object"))) return r;
        }
        throw new AssertionError("FAIL no rule " + kind);
    }

    // ---- (d) a NULL is never a name or a literal -------------------------------------------

    @SuppressWarnings("unchecked")
    static void nullPlaceholders() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        // The guard fires for an identifier: a synonym whose target schema is NULL.
        refused("a NULL identifier", "XX000", "DDL field 'refschema' is NULL and cannot be an identifier",
            () -> render(doc, "synonym", with("synonym", 0, "refschema", null), "schema", S, "synonym", "I944_S"));
        // The guard fires for a literal: a comment clause with no if_set meets a NULL description.
        Map<String, Object> copy = CatalogExtTest.deepCopy(doc);
        ((Map<String, Object>) ((Map<String, Object>) rule(copy, "view").get("clauses")).get("comment")).remove("if_set");
        refused("a NULL literal", "XX000", "DDL field 'description' is NULL and cannot be a literal",
            () -> render(copy, "view", catalog(), "schema", S, "view", "I944_V"));
        // With if_set (the shipped rule) the NULL leaves the clause out.
        List<String> got = render(doc, "view", catalog(), "schema", S, "view", "I944_V");
        check(got.size() == 1 && !got.get(0).contains("null"), "if_set leaves out a NULL description: " + got);
    }

    // ---- (b) #944: untrusted catalog text --------------------------------------------------

    @SuppressWarnings("unchecked")
    static void untrustedCatalogText() throws Exception {
        // Data stays data: ', \ and ; inside a literal, a quoted name or a comment that ends.
        String quoted = "'it''s \\ ; x'::\"NVARCHAR\"";
        check(table(quoted).get(0).contains(" DEFAULT " + quoted + " NOT NULL"), "a default with ', \\ and ; in a literal: " + table(quoted));
        check(table("\"a;b\"(1)").get(0).contains("DEFAULT \"a;b\"(1)"), "a ';' in a quoted name");
        check(table("1 /* ; */ + 2").get(0).contains("DEFAULT 1 /* ; */ + 2"), "a ';' in a block comment");
        check(table("1 -- ;\n + 2").get(0).contains("DEFAULT 1 -- ;\n + 2"), "a ';' in a line comment that ends");
        // NPS nests block comments (live on 7.2 and 11.2): the ';' is inside the outer comment.
        check(table("1 /* a /* b */ ; */ + 2").get(0).contains("DEFAULT 1 /* a /* b */ ; */ + 2"), "a ';' in a nested block comment");
        String text = "SELECT ID FROM ADMIN.I944_T WHERE (CUST <> 'a''b\\ ;c');";
        List<String> got = view(text);
        check(got.size() == 1 && got.get(0).endsWith("AS\n" + text), "a view definition may end with one ';': " + got);
        check(view(text.substring(0, text.length() - 1)).get(0).endsWith("c');"), "the terminator is added");
        String body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n";
        check(proc("proceduresource", body).get(0).contains("BEGIN_PROC" + body + "END_PROC;"), "a body keeps its ';'");

        // A ';' outside a literal would start a second statement.
        refused("a default with a second statement", "0A000", "';'", () -> table("0; DROP TABLE X"));
        refused("a default that ends with ';'", "0A000", "';'", () -> table("0;"));
        refused("a view with a second statement", "0A000", "';'", () -> view("SELECT 1; DROP TABLE X;"));
        refused("a view with two final ';'", "0A000", "';'", () -> view("SELECT 1;;"));
        // A ';' after a nested comment that ends is code.
        refused("a ';' after a nested comment", "0A000", "';'", () -> table("1 /* a /* b */ c */ ; DROP TABLE X"));
        // A literal, a quoted name or a comment that does not end would take the rest of the DDL with it.
        refused("an unterminated literal", "0A000", "not complete", () -> table("'abc"));
        refused("an unterminated quoted name", "0A000", "not complete", () -> table("\"abc"));
        refused("an unterminated block comment", "0A000", "not complete", () -> table("0 /* x"));
        // Nesting: the inner '*/' does not end the outer comment.
        refused("an unterminated nested block comment", "0A000", "not complete", () -> table("0 /* a /* b */"));
        refused("a default that ends in a line comment", "0A000", "comment", () -> table("0 -- x"));
        refused("a view that ends in a line comment", "0A000", "comment", () -> view("SELECT 1 -- x"));
        refused("a view with an unterminated literal", "0A000", "not complete", () -> view("SELECT 'a"));
        refused("a NUL in a default", "0A000", "NUL", () -> table("0\u0000"));
        // The closing word ends a procedure body early, in any case and place.
        for (String bad : new String[]{"\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n"})
            refused("END_PROC in a body: " + bad.trim(), "0A000", "END_PROC", () -> proc("proceduresource", bad));
        refused("a NUL in a body", "0A000", "NUL", () -> proc("proceduresource", "\nBEGIN\u0000END;"));
        // A rule that adds text after a definition with a final ';' would make a second statement.
        Map<String, Object> doc = CatalogExtTest.deepCopy(CatalogQueries.shipped());
        Map<String, Object> v = rule(doc, "view");
        Map<String, Object> tail = new LinkedHashMap<>();
        tail.put("template", " WITH NO DATA");
        ((Map<String, Object>) v.get("clauses")).put("tail", tail);
        ((List<Object>) v.get("clause_order")).add(1, "tail");
        refused("text after the end of a statement", "0A000", "after the end", () -> render(doc, "view", catalog(), "schema", S, "view", "I944_V"));
        // Only a fragment that ends its statement may end with ';'.
        refused("RETURNS with a final ';'", "0A000", "';'", () -> proc("returns", "INTEGER;"));
        Map<String, Object> doc2 = CatalogExtTest.deepCopy(CatalogQueries.shipped());
        ((Map<String, Object>) ((Map<String, Object>) rule(doc2, "table").get("clauses")).get("close")).put("template", "\n)\n{description}");
        Map<String, List<Map<String, String>>> d2 = with("table", 0, "description", "x;");
        refused("a raw field of a clause that does not end its statement", "0A000", "';'",
            () -> render(doc2, "table", d2, "schema", S, "relation", "I944_T"));
        // The other raw fields have the same rule (a type text, RETURNS).
        refused("a type text with a second statement", "0A000", "DDL field 'format_type'",
            () -> render(CatalogQueries.shipped(), "table", with("columns", 0, "format_type", "INTEGER); DROP TABLE X; --"),
                "schema", S, "relation", "I944_T"));
        refused("RETURNS with a second statement", "0A000", "';'", () -> proc("returns", "INTEGER; DROP TABLE X"));
        // A raw field inside a part (the argument list) has the same rule.
        refused("arguments with a second statement", "0A000", "DDL field 'arguments'", () -> proc("arguments", "(INTEGER); DROP TABLE X"));
    }

    // ---- (c) names: the fold of section 5.1 ------------------------------------------------

    static CatalogQueries.CaseSource fixed(String c) { return () -> c; }
    static final CatalogQueries.CaseSource NEVER = () -> { throw new AssertionError("FAIL a quoted name read the identifier case"); };

    @SuppressWarnings("unchecked")
    static void foldUnits() throws Exception {
        Map<String, Object> doc = CatalogQueries.shipped();
        CatalogQueries.CaseSource up = fixed("UPPERCASE"), low = fixed("LOWERCASE");
        check("ADMIN".equals(CatalogQueries.foldName(doc, up, "admin")), "a plain name folds to upper case");
        check("ADMIN".equals(CatalogQueries.foldName(doc, up, "Admin")), "a mixed plain name folds too");
        // Per character: NPS stores icx_straße as ICX_STRAßE, never ICX_STRASSE.
        check("ICX_STRAßE".equals(CatalogQueries.foldName(doc, up, "icx_straße")), "ß has no single upper-case character and stays: "
            + CatalogQueries.foldName(doc, up, "icx_straße"));
        check("admin".equals(CatalogQueries.foldName(doc, low, "ADMIN")), "a LOWERCASE server folds to lower case");
        check("İx".equals(CatalogQueries.foldName(doc, low, "İX")), "a dotted capital I has no single lower-case character and stays");
        check("admin".equals(CatalogQueries.foldName(doc, NEVER, "\"admin\"")), "a quoted name keeps its case and reads no case");
        check("O'Brien".equals(CatalogQueries.foldName(doc, NEVER, "\"O'Brien\"")), "a single quote in a quoted name is a normal character");
        check("a\"b".equals(CatalogQueries.foldName(doc, NEVER, "\"a\"\"b\"")), "\"\" in a quoted name is one quote");
        check("".equals(CatalogQueries.foldName(doc, NEVER, "\"\"")), "\"\" is the empty name");
        check(CatalogQueries.foldName(doc, NEVER, null) == null, "null stays null");
        refused("a quoted name with no end", "HY024", "not complete", () -> CatalogQueries.foldName(doc, NEVER, "\"abc"));
        refused("a lone quote", "HY024", "not complete", () -> CatalogQueries.foldName(doc, NEVER, "\""));
        refused("a lone quote inside", "HY024", "not complete", () -> CatalogQueries.foldName(doc, NEVER, "\"a\"b\""));
        refused("an unknown identifier case", "XX000", "no active identifier_folds row for identifier_case 'MIXED'",
            () -> CatalogQueries.foldName(doc, fixed("MIXED"), "admin"));
        refused("no identifier case", "XX000", "identifier_case NULL", () -> CatalogQueries.foldName(doc, fixed(null), "admin"));
        // The rule is data: a row of a lower rule_order changes the fold with no code change.
        Map<String, Object> copy = CatalogExtTest.deepCopy(doc);
        List<Object> rows = (List<Object>) ((Map<String, Object>) copy.get("identifier_folds")).get("rows");
        Map<String, Object> added = new LinkedHashMap<>((Map<String, Object>) rows.get(0));
        added.put("rule_order", new java.math.BigDecimal(5));
        added.put("fold", "lower");
        rows.add(added);
        check("admin".equals(CatalogQueries.foldName(copy, up, "ADMIN")), "an added row of a lower rule_order wins");
        added.put("is_active", Boolean.FALSE);
        check("ADMIN".equals(CatalogQueries.foldName(copy, up, "admin")), "a row that is switched off is not chosen");
        added.put("is_active", Boolean.TRUE);
        added.put("fold", "title");
        refused("an unknown fold", "XX000", "unknown fold 'title'", () -> CatalogQueries.foldName(copy, up, "admin"));
        // foldParams: only the parameters that the file names fold; a pattern keeps its escape character.
        Map<String, Object> p = new LinkedHashMap<>();
        p.put("schema_pattern", "my\\_s%"); p.put("objtype_pattern", "table"); p.put("min_objid", 0); p.put("relation", "\"t1\"");
        p.put("arguments", "(integer)"); p.put("database", null);
        Map<String, Object> f = CatalogQueries.foldParams(doc, p, up);
        check("MY\\_S%".equals(f.get("schema_pattern")) && "table".equals(f.get("objtype_pattern")) && Integer.valueOf(0).equals(f.get("min_objid"))
            && "t1".equals(f.get("relation")) && "(integer)".equals(f.get("arguments")) && f.containsKey("database") && f.get("database") == null,
            "foldParams folds names and patterns only: " + f);
        int[] reads = {0};
        CatalogQueries.foldParams(doc, Map.of("schema", "a", "relation", "b", "database", "c"), () -> { reads[0]++; return "UPPERCASE"; });
        check(reads[0] == 1, "foldParams reads the case once for many plain names: " + reads[0]);
        Map<String, Object> quotedOnly = new LinkedHashMap<>();
        quotedOnly.put("schema", "\"S\""); quotedOnly.put("relation", null);
        CatalogQueries.foldParams(doc, quotedOnly, NEVER);
        checks++;   // NEVER did not fire: a fully quoted call reads no case
    }

    /** The answers of a scripted server: the version, then the identifier case. */
    static FakeWire server(String identifierCase) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T("VERSION").D("Release 11.2.1.10 [Build 300]").C("SELECT").Z();
        if (identifierCase != null) f.P().T("IDENTIFIER_CASE").D(identifierCase).C("SELECT").Z();
        return f;
    }

    @SuppressWarnings("unchecked")
    static String[] upperCols(String key) throws SQLException {
        List<Object> cols = (List<Object>) CatalogQueries.query(CatalogQueries.shipped(), key, V112).get("columns");
        String[] out = new String[cols.size()];
        for (int i = 0; i < out.length; i++) out[i] = cols.get(i).toString().toUpperCase(java.util.Locale.ROOT);
        return out;
    }

    static void foldThroughTheConnection() throws Exception {
        {   // exportDdl("admin") exports ADMIN on an UPPERCASE server.
            FakeWire f = server("UPPERCASE");
            f.P().T(upperCols("schemas")).D("DB", "ADMIN", "ADMIN", "2200").C("SELECT").Z();
            for (int i = 0; i < 6; i++) f.P().T("X").C("SELECT").Z();   // six empty lists
            SmartWireConnection c = f.connection();
            check(c.exportDdl("admin", null, null).isEmpty(), "an empty schema gives an empty export");
            check(f.queries().get(1).equals("SELECT identifier_case"), "the identifier_case query of the file: " + f.queries().get(1));
            check(f.queries().get(2).contains("LIKE 'ADMIN'"), "the schema check uses the folded name: " + f.queries().get(2));
            check(f.queries().size() == 9, "one version, one case, one schema check and six lists: " + f.queries().size());
            check(!c.inTransaction(), "the fold opens no transaction");
        }
        {   // '"admin"' keeps its case and sends no identifier_case query.
            FakeWire f = server(null);
            f.P().T(upperCols("schemas")).C("SELECT").Z();
            SmartWireConnection c = f.connection();
            refused("a quoted lower-case schema on an UPPERCASE server", "42704", "no schema \"admin\"", () -> c.exportDdl("\"admin\"", null, null));
            check(f.queries().size() == 2 && f.queries().get(1).contains("LIKE 'admin'"), "a quoted name reads no case: " + f.queries());
        }
        {   // The case is read once for each connection; a LOWERCASE server folds to lower case.
            FakeWire f = server("LOWERCASE");
            f.P().T(upperCols("plain_views")).C("SELECT").Z();
            f.P().T(upperCols("users")).C("SELECT").Z();
            SmartWireConnection c = f.connection();
            try (ResultSet rs = c.getPlainViews(null, "ADMIN", "V%")) { check(!rs.next(), "no view"); }
            try (ResultSet rs = c.getUsers("It's")) { check(!rs.next(), "no user"); }
            check(f.queries().get(2).contains("LIKE 'admin'") && f.queries().get(2).contains("LIKE 'v%'"), "LOWERCASE folds to lower: " + f.queries().get(2));
            check(f.queries().get(3).contains("LIKE 'it''s'"), "the user pattern folds, its quote is doubled: " + f.queries().get(3));
            check(f.queries().size() == 4, "the case is read once: " + f.queries());
            check("LOWERCASE".equals(c.getIdentifierCase()) && f.queries().size() == 4, "getIdentifierCase gives the kept value");
            check("abc".equals(c.foldName("ABC")) && "ABC".equals(c.foldName("\"ABC\"")), "foldName of the connection");
        }
        {   // An unknown identifier case is an error, and it is not kept.
            FakeWire f = server("MIXEDCASE");
            f.P().T("IDENTIFIER_CASE").D("UPPERCASE").C("SELECT").Z();
            f.P().T(upperCols("users")).C("SELECT").Z();
            SmartWireConnection c = f.connection();
            refused("an unknown identifier case", "XX000", "identifier_case 'MIXEDCASE'", () -> c.getUsers("a%"));
            try (ResultSet rs = c.getUsers("a%")) { check(!rs.next(), "the next call reads the case again"); }
            check(f.queries().get(3).contains("LIKE 'A%'"), "then the fold works: " + f.queries().get(3));
        }
        {   // No identifier_case row is an error, never a guess.
            FakeWire f = server(null);
            f.P().T("IDENTIFIER_CASE").C("SELECT").Z();
            SmartWireConnection c = f.connection();
            refused("no identifier_case row", "XX000", "0 identifier_case rows", () -> c.getUsers("a%"));
        }
        {   // The generic call does not fold, and a call with no plain name reads no case.
            FakeWire f = server(null);
            f.P().T(upperCols("users")).C("SELECT").Z();
            f.P().T(upperCols("external_table")).C("SELECT").Z();
            SmartWireConnection c = f.connection();
            Map<String, Object> p = new LinkedHashMap<>();
            p.put("user_pattern", "x%");
            try (ResultSet rs = c.catalogQuery("users", p)) { check(!rs.next(), "no user"); }
            check(f.queries().get(1).contains("LIKE 'x%'"), "catalogQuery does not fold: " + f.queries().get(1));
            refused("a quoted external table", "42704", "no such object", () -> c.getExternalTable("\"Db\"", "\"MixedCase\"", "\"e1\""));
            check(f.queries().size() == 3 && f.queries().get(2).contains("'MixedCase'") && f.queries().get(2).contains("'e1'")
                && f.queries().get(2).contains("\"Db\".."), "quoted names keep their case: " + f.queries());
        }
        {   // getDdlStatements folds the names of the caller.
            FakeWire f = server("UPPERCASE");
            f.P().T(upperCols("view")).D("DB", "ADMIN", "V1", "ADMIN", null, "SELECT 1", "VIEW").C("SELECT").Z();
            SmartWireConnection c = f.connection();
            List<String> got = c.getDdlStatements("view", null, "admin", "v1", null);
            check(got.equals(List.of("CREATE OR REPLACE VIEW \"ADMIN\".\"V1\" AS\nSELECT 1;")), "the DDL of a plain lower-case view name: " + got);
            check(f.queries().get(2).contains("'ADMIN'") && f.queries().get(2).contains("'V1'"), "the view query uses the folded names: " + f.queries().get(2));
        }
        {   // Through a pooled handle: the fold runs on the physical connection.
            FakeWire f = server("UPPERCASE");
            SmartWirePooledConnection pc = new SmartWirePooledConnection(f.connection());
            java.sql.Connection h = pc.getConnection();
            SmartWireCatalog cat = h.unwrap(SmartWireCatalog.class);
            check("STRAßE".equals(cat.foldName("straße")) && "UPPERCASE".equals(cat.getIdentifierCase()), "foldName through the pooled handle");
            h.close();
        }
    }
}
