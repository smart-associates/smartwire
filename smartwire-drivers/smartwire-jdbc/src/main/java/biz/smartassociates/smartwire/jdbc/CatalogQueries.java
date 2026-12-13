package biz.smartassociates.smartwire.jdbc;

import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * #956: the reader of catalog-queries.json (the catalog queries and the DDL
 * rules that every SmartWire driver shares, #943). The jar ships a
 * byte-equal copy of smartwire-drivers/catalog-queries.json. The queries and
 * the rules are DATA: a change of a query or of a DDL clause is a change of
 * the file, not of this class. The reference reader is
 * packaging/catalog_queries.py; this class follows it rule for rule.
 *
 * <p>The class builds SQL from values, so it is a security boundary: a
 * 'value' or 'like' parameter becomes a string literal through the literal
 * renderer of the PreparedStatement (quotes doubled, a NUL refused), an
 * 'int' becomes digits, and an 'identifier' becomes a quoted name with each
 * double quote doubled. The placeholders of one text are filled in ONE
 * pass, so a value is never scanned again for a placeholder.
 */
final class CatalogQueries {
    static final String RESOURCE = "/biz/smartassociates/smartwire/jdbc/catalog-queries.json";

    /** Runs a built catalog query; gives each row as column name (lower case) to text (null for NULL). */
    interface Fetch { List<Map<String, String>> rows(Map<String, Object> queryRow, String sql) throws SQLException; }

    private static Map<String, Object> shipped;

    /** The shipped file, parsed once per process. */
    @SuppressWarnings("unchecked")
    static synchronized Map<String, Object> shipped() throws SQLException {
        if (shipped != null) return shipped;
        try (InputStream in = CatalogQueries.class.getResourceAsStream(RESOURCE)) {
            if (in == null) throw new SQLException("the driver jar has no catalog-queries.json", "XX000");
            Object root = new SessionSettings.Json(new String(in.readAllBytes(), StandardCharsets.UTF_8)).parseDocument();
            if (!(root instanceof Map) || !(((Map<String, Object>) root).get("queries") instanceof List)
                    || !(((Map<String, Object>) root).get("ddl") instanceof Map))
                throw new SQLException("catalog-queries.json has no 'queries' list or no 'ddl' object", "XX000");
            shipped = (Map<String, Object>) root;
            return shipped;
        } catch (java.io.IOException | RuntimeException e) {
            throw new SQLException("catalog-queries.json cannot be read: " + e.getMessage(), "XX000", e);
        }
    }

    // ---- version and row choice ------------------------------------------------

    private static final Pattern VERSION = Pattern.compile("(\\d+(?:\\.\\d+)*)");

    /** "Release 7.2.1.11-P2 [Build 7]" or "11.2.1.10" gives {11, 2, 1, 10}. */
    static int[] parseVersion(String text) throws SQLException {
        String t = String.valueOf(text);
        int rel = t.indexOf("Release");
        Matcher m = VERSION.matcher(rel >= 0 ? t.substring(rel + 7) : t);
        if (!m.find()) throw new SQLException("no NPS version in the text '" + t + "'", "XX000");
        String[] parts = m.group(1).split("\\.");
        int[] v = new int[parts.length];
        try { for (int i = 0; i < parts.length; i++) v[i] = Integer.parseInt(parts[i]); }
        catch (NumberFormatException e) { throw new SQLException("no NPS version in the text '" + t + "'", "XX000"); }
        return v;
    }

    /** A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11. */
    private static int compareTo(int[] version, int[] bound) {
        for (int i = 0; i < bound.length; i++) {
            int have = i < version.length ? version[i] : -1;   // a shorter version sorts first, as a Python tuple does
            if (have != bound[i]) return have < bound[i] ? -1 : 1;
        }
        return 0;
    }

    private static boolean inRange(Map<String, Object> row, int[] version) throws SQLException {
        Object lo = row.get("min_nps"), hi = row.get("max_nps");
        if (lo != null && compareTo(version, parseVersion(lo.toString())) < 0) return false;
        if (hi != null && compareTo(version, parseVersion(hi.toString())) > 0) return false;
        return true;
    }

    /** The first active row in rule_order whose version range holds the version. */
    @SuppressWarnings("unchecked")
    private static Map<String, Object> pick(List<?> rows, String field, String name, int[] version, String what) throws SQLException {
        Map<String, Object> best = null;
        for (Object o : rows) {
            Map<String, Object> r = (Map<String, Object>) o;
            if (!name.equals(r.get(field)) || !Boolean.TRUE.equals(r.get("is_active")) || !inRange(r, version)) continue;
            if (best == null || order(r) < order(best)) best = r;
        }
        if (best == null) {
            StringBuilder v = new StringBuilder();
            for (int n : version) v.append(v.length() == 0 ? "" : ".").append(n);
            throw new SQLException("catalog-queries.json has no active row for " + what + " '" + name + "' on NPS " + v, "0A000");
        }
        return best;
    }

    private static long order(Map<String, Object> r) { return ((Number) r.get("rule_order")).longValue(); }

    static Map<String, Object> query(Map<String, Object> doc, String key, int[] version) throws SQLException {
        return pick((List<?>) doc.get("queries"), "key", key, version, "the query");
    }

    @SuppressWarnings("unchecked")
    static Map<String, Object> ddlObject(Map<String, Object> doc, String kind, int[] version) throws SQLException {
        return pick((List<?>) ((Map<String, Object>) doc.get("ddl")).get("objects"), "object", kind, version, "the DDL object");
    }

    /** The object kinds with an active DDL rule for the version, in file order. */
    @SuppressWarnings("unchecked")
    static List<String> ddlKinds(Map<String, Object> doc, int[] version) throws SQLException {
        List<String> out = new ArrayList<>();
        for (Object o : (List<?>) ((Map<String, Object>) doc.get("ddl")).get("objects")) {
            Map<String, Object> r = (Map<String, Object>) o;
            String k = String.valueOf(r.get("object"));
            if (Boolean.TRUE.equals(r.get("is_active")) && inRange(r, version) && !out.contains(k)) out.add(k);
        }
        return out;
    }

    // ---- SQL building ------------------------------------------------------------

    static String quoteIdent(Object name) { return "\"" + String.valueOf(name).replace("\"", "\"\"") + "\""; }

    static String quoteLiteral(Object text) { return "'" + String.valueOf(text).replace("'", "''") + "'"; }

    /** {FROM}, {FROM:_v_view} and {IDENT:name}, found in one pass. */
    private static final Pattern SQL_PLACEHOLDER = Pattern.compile("\\{FROM(?::(_v_[a-z0-9_]+))?\\}|\\{IDENT:([a-z_][a-z0-9_]*)\\}");

    /**
     * The SQL of a query row with its placeholders filled and each :name
     * replaced by the literal of its value. A missing required parameter and
     * a parameter that the row does not have are errors, never a NULL bind:
     * "schema LIKE NULL" gives zero rows, which reads as "no tables".
     */
    @SuppressWarnings("unchecked")
    static String build(Map<String, Object> row, Map<String, ?> params) throws SQLException {
        String key = String.valueOf(row.get("key"));
        Map<String, Map<String, Object>> defs = new LinkedHashMap<>();
        for (Object o : (List<?>) row.get("params")) {
            Map<String, Object> p = (Map<String, Object>) o;
            defs.put(String.valueOf(p.get("name")), p);
        }
        for (String given : params.keySet())
            if (!defs.containsKey(given)) throw new SQLException("the catalog query '" + key + "' has no parameter '" + given + "'", "HY024");
        Map<String, Object> values = new LinkedHashMap<>();
        for (Map.Entry<String, Map<String, Object>> e : defs.entrySet()) {
            Map<String, Object> p = e.getValue();
            Object v = params.get(e.getKey());
            if (v == null) v = p.get("default");
            if (v == null && Boolean.TRUE.equals(p.get("required")))
                throw new SQLException("the catalog query '" + key + "' needs the parameter '" + e.getKey() + "'", "HY024");
            String kind = String.valueOf(p.get("kind"));
            // An empty database name must not mean "the current database" in silence.
            if (kind.equals("identifier") && v != null && v.toString().isEmpty())
                throw new SQLException("the catalog query '" + key + "': the identifier '" + e.getKey() + "' is empty", "HY024");
            if (v != null && kind.equals("int")) {
                try { v = new java.math.BigDecimal(v.toString()).toBigIntegerExact(); }
                catch (ArithmeticException | NumberFormatException ex) {
                    throw new SQLException("the catalog query '" + key + "': the parameter '" + e.getKey() + "' is not a whole number", "HY024");
                }
            }
            values.put(e.getKey(), v);
        }
        Matcher m = SQL_PLACEHOLDER.matcher(String.valueOf(row.get("sql")));
        StringBuilder filled = new StringBuilder();
        int last = 0;
        while (m.find()) {
            filled.append(String.valueOf(row.get("sql")), last, m.start());
            if (m.group(2) == null) {   // {FROM} or {FROM:_v_view}
                Object db = values.get("database");
                Object view = m.group(1) != null ? m.group(1) : row.get("view");
                if (view == null) throw new SQLException("the catalog query '" + key + "' uses {FROM} and has no view", "XX000");
                filled.append(db != null ? quoteIdent(db) + ".." : "").append(view);
            } else {
                Object v = values.get(m.group(2));
                if (v == null) throw new SQLException("the catalog query '" + key + "' needs the identifier '" + m.group(2) + "'", "HY024");
                filled.append(quoteIdent(v));
            }
            last = m.end();
        }
        filled.append(String.valueOf(row.get("sql")).substring(last));
        // Each :name outside a literal, a quoted name and a :: cast becomes the literal of its value.
        String sql = filled.toString();
        StringBuilder out = new StringBuilder();
        int i = 0, n = sql.length();
        while (i < n) {
            char ch = sql.charAt(i);
            if (ch == '\'' || ch == '"') {
                int j = i + 1;
                while (j < n) {
                    if (sql.charAt(j) == ch) {
                        if (j + 1 < n && sql.charAt(j + 1) == ch) { j += 2; continue; }
                        break;
                    }
                    j++;
                }
                int end = Math.min(n, j + 1);
                out.append(sql, i, end);
                i = end;
                continue;
            }
            if (ch == ':') {
                if (i + 1 < n && sql.charAt(i + 1) == ':') { out.append("::"); i += 2; continue; }
                int j = i + 1;
                if (j < n && (Character.isLetter(sql.charAt(j)) && sql.charAt(j) < 128 || sql.charAt(j) == '_')) {
                    while (j < n && ((Character.isLetterOrDigit(sql.charAt(j)) && sql.charAt(j) < 128) || sql.charAt(j) == '_')) j++;
                    String name = sql.substring(i + 1, j);
                    Map<String, Object> def = defs.get(name);
                    if (def == null) throw new SQLException("the catalog query '" + key + "' uses :" + name + ", which is not in its params", "XX000");
                    Object v = values.get(name);
                    if (v == null) throw new SQLException("the catalog query '" + key + "' has no value for :" + name, "HY024");
                    // The literal renderer of the PreparedStatement: quotes doubled, a NUL refused.
                    out.append("int".equals(def.get("kind")) ? " " + v : SmartWirePreparedStatement.literal(v.toString()));
                    i = j;
                    continue;
                }
            }
            out.append(ch);
            i++;
        }
        return out.toString();
    }

    // ---- DDL rendering -------------------------------------------------------------

    static boolean isTrue(Object v) {
        if (v == null) return false;
        if (v instanceof Boolean) return (Boolean) v;
        if (v instanceof Number) return ((Number) v).doubleValue() != 0;
        String t = v.toString().trim().toLowerCase(Locale.ROOT);
        return !(t.isEmpty() || t.equals("f") || t.equals("false") || t.equals("0") || t.equals("no"));
    }

    /** 'if_set': a value is there. DEFAULT 0 is set although '0' is not true. */
    static boolean isSet(Object v) { return v != null && !v.toString().isEmpty(); }

    private interface Lookup {
        Object get(String name) throws SQLException;
        /** The fields that this class built from checked pieces (a part, a list): they are not raw catalog text. */
        default java.util.Set<String> composed() { return java.util.Collections.emptySet(); }
    }

    private static boolean passes(Map<String, Object> spec, Lookup get) throws SQLException {
        Object f = spec.get("if");
        if (f != null && !f.toString().isEmpty() && !isTrue(get.get(f.toString()))) return false;
        Object s = spec.get("if_set");
        return s == null || s.toString().isEmpty() || isSet(get.get(s.toString()));
    }

    private static final Pattern PLACEHOLDER = Pattern.compile("\\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\\}");

    /**
     * Fills the placeholders of a DDL template. endsStatement is true only
     * for the template of a clause whose text is the end of its statement:
     * a raw fragment at the end of such a template may end with one ';' (a
     * view definition does).
     */
    private static String fmt(String template, Lookup lookup, boolean endsStatement) throws SQLException {
        Matcher m = PLACEHOLDER.matcher(template);
        StringBuilder out = new StringBuilder();
        int last = 0;
        while (m.find()) {
            out.append(template, last, m.start());
            String name = m.group(1);
            Object v = lookup.get(name);
            if (v == null && m.group(2) != null)
                // A NULL must never become the quoted name "null" or an empty
                // literal in DDL. A rule that can meet a NULL uses if_set and
                // leaves the clause out.
                throw new SQLException("DDL field '" + name + "' is NULL and cannot be "
                    + ("ident".equals(m.group(2)) ? "an identifier" : "a literal"), "XX000");
            if ("ident".equals(m.group(2))) out.append(quoteIdent(v));
            else if ("literal".equals(m.group(2))) out.append(quoteLiteral(v));
            else {
                String text = v == null ? "" : v.toString();
                if (lookup.composed().contains(name)) out.append(text);
                else if (template.substring(0, m.start()).replaceAll("\\s+$", "").toUpperCase(Locale.ROOT).endsWith(BODY_OPEN))
                    out.append(checkBody(name, text));
                else out.append(checkFragment(name, text, endsStatement && template.substring(m.end()).trim().isEmpty()));
            }
            last = m.end();
        }
        return out.append(template, last, template.length()).toString();
    }

    // ---- #944: raw catalog text in DDL -----------------------------------------------

    /** The words that open and close a procedure body. The server reads the body as raw text up to the closing word. */
    static final String BODY_OPEN = "BEGIN_PROC", BODY_CLOSE = "END_PROC";

    /**
     * #944: a procedure body (a raw field right after BEGIN_PROC). The owner
     * of the procedure wrote it, and that can be another user. The closing
     * word inside the body would end the body early, and the rest would run
     * as SQL of the person who runs the DDL. So the word is refused in any
     * letter case and in any place, also in a literal or a comment: the
     * server does not lex the body.
     */
    static String checkBody(String name, String text) throws SQLException {
        if (text.indexOf('\0') >= 0) throw new SQLException("the DDL field '" + name + "' holds a NUL character", "0A000");
        if (text.toUpperCase(Locale.ROOT).contains(BODY_CLOSE))
            throw new SQLException("the DDL field '" + name + "' holds the word " + BODY_CLOSE
                + ", which would close the procedure body early: the driver does not render this DDL", "0A000");
        return text;
    }

    /**
     * #944: a raw SQL fragment of the catalog (a placeholder with no ':ident'
     * and no ':literal'): a column default, a view definition, a type text.
     * Another user can own the object, so the text is not trusted. It must
     * stay ONE piece of ONE statement: no ';' outside a literal, a quoted
     * name or a comment; no literal, name or block comment that does not
     * end; and no '--' comment that runs to the end of the text (it would
     * take the rest of the DDL line with it). last is true for a fragment
     * that ends its statement (a view definition): it may end with one ';'.
     */
    static String checkFragment(String name, String text, boolean last) throws SQLException {
        if (text.indexOf('\0') >= 0) throw new SQLException("the DDL field '" + name + "' holds a NUL character", "0A000");
        // The mark is a code character after the text. When it is not the
        // last code position, a comment swallowed it.
        String probe = text + " \u0001";
        List<Integer> code;
        try { code = codePositions(probe); }
        catch (SQLException e) {
            throw new SQLException("the DDL field '" + name + "' is not complete SQL text (" + e.getMessage()
                + "): the driver does not render this DDL", "0A000");
        }
        if (code.isEmpty() || code.get(code.size() - 1) != probe.length() - 1)
            throw new SQLException("the DDL field '" + name + "' ends inside a '--' comment: the driver does not render this DDL", "0A000");
        int n = code.size() - 1;   // without the mark
        if (last && n > 0 && probe.charAt(code.get(n - 1)) == ';') n--;
        for (int i = 0; i < n; i++)
            if (probe.charAt(code.get(i)) == ';')
                throw new SQLException("the DDL field '" + name + "' holds a ';' outside a literal: it would start a second"
                    + " statement, so the driver does not render this DDL", "0A000");
        return text;
    }

    /**
     * The indexes of the code characters of an SQL text: each character
     * that is not blank and not in a comment. A literal or a quoted name
     * counts once, at its opening quote. A literal, a quoted name or a block
     * comment that does not end is an error. Block comments nest, as on the
     * server (SqlLexer, #185).
     */
    static List<Integer> codePositions(String sql) throws SQLException {
        List<Integer> out = new ArrayList<>();
        int i = 0, n = sql.length();
        while (i < n) {
            char c = sql.charAt(i);
            if (c == '\'' || c == '"') {
                int j = i + 1;
                while (true) {
                    int k = sql.indexOf(c, j);
                    if (k < 0) throw new SQLException("unterminated " + (c == '\'' ? "string literal" : "quoted identifier")
                        + " at offset " + i, "42601");
                    if (k + 1 < n && sql.charAt(k + 1) == c) { j = k + 2; continue; }
                    out.add(i);
                    i = k + 1;
                    break;
                }
            } else if (c == '-' && sql.startsWith("--", i)) {
                // A CR ends the comment too, as on the server (5.1 rule 9):
                // else "x --c" CR "; DROP TABLE t" hides a second statement.
                i = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.lineCommentEnd(sql, i);
            } else if (c == '/' && sql.startsWith("/*", i)) {
                int k = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.skipBlockComment(sql, i);
                if (k < 0) throw new SQLException("unterminated /* comment at offset " + i, "42601");
                i = k;
            } else {
                if (!Character.isWhitespace(c)) out.add(i);
                i++;
            }
        }
        return out;
    }

    /** A field comes from the lists of the group, a part, the current row, the object row, then the parameters. */
    @SuppressWarnings("unchecked")
    private static Lookup lookup(Map<String, Object> clause, Map<String, String> row, Map<String, String> objRow,
                                 Map<String, ?> params, Map<String, String> extra) {
        Map<String, Object> parts = clause.get("parts") instanceof Map ? (Map<String, Object>) clause.get("parts") : new LinkedHashMap<>();
        java.util.Set<String> composed = new java.util.HashSet<>(extra.keySet());
        composed.addAll(parts.keySet());
        return new Lookup() {
            @Override public java.util.Set<String> composed() { return composed; }
            @Override public Object get(String name) throws SQLException {
                if (extra.containsKey(name)) return extra.get(name);
                if (parts.containsKey(name)) {
                    Map<String, Object> p = (Map<String, Object>) parts.get(name);
                    Object t = passes(p, this) ? p.get("then") : p.get("else");
                    // The raw fields of a part are checked here, so the part itself is composed text.
                    return fmt(t == null ? "" : t.toString(), this, false);
                }
                if (row != null && row.containsKey(name)) return row.get(name);
                if (objRow != null && objRow.containsKey(name)) return objRow.get(name);
                if (params.containsKey(name)) return params.get(name);
                throw new SQLException("the DDL field '" + name + "' is not in the row, the object row or the parameters", "XX000");
            }
        };
    }

    private static String text(Map<String, Object> clause, String field) {
        Object v = clause.get(field);
        return v == null ? "" : v.toString();
    }

    /**
     * The DDL statements of one object, each with its terminator. An object
     * that does not exist, more than one object row, and a guard that does
     * not hold are errors: the result is never empty DDL.
     */
    @SuppressWarnings("unchecked")
    static List<String> renderDdl(Map<String, Object> doc, String kind, int[] version, Map<String, ?> params, Fetch fetch) throws SQLException {
        Map<String, Object> obj = ddlObject(doc, kind, version);
        String term = String.valueOf(((Map<String, Object>) doc.get("ddl")).get("statement_terminator"));
        String what = kind + " " + describe(params);
        Map<String, List<Map<String, String>>> rows = new LinkedHashMap<>();
        for (Map.Entry<String, Object> src : ((Map<String, Object>) obj.get("sources")).entrySet()) {
            Map<String, Object> q = query(doc, src.getValue().toString(), version);
            Map<String, Object> mine = new LinkedHashMap<>();
            for (Object o : (List<?>) q.get("params")) {
                String name = String.valueOf(((Map<String, Object>) o).get("name"));
                if (params.containsKey(name)) mine.put(name, params.get(name));
            }
            List<Map<String, String>> got = fetch.rows(q, build(q, mine));
            if (got == null) throw new SQLException("the catalog query '" + q.get("key") + "' gave no result", "XX000");
            if (got.isEmpty() && "not_found".equals(q.get("empty_means")))
                throw new SQLException("no " + what + ": the catalog query '" + q.get("key") + "' found no row (no such object;"
                    + " a plain name folds to the identifier case of the server, a name in double quotes keeps its case)", "42704");
            rows.put(src.getKey(), got);
        }
        List<Map<String, String>> found = rows.get(String.valueOf(obj.get("object_source")));
        if (found == null || found.size() != 1)
            // Two object rows must not give the DDL of one of them.
            throw new SQLException(what + ": " + (found == null ? 0 : found.size()) + " object rows, not 1", "42704");
        Map<String, String> objRow = found.get(0);
        if (obj.get("guards") instanceof List) for (Object o : (List<?>) obj.get("guards")) {
            Map<String, Object> g = (Map<String, Object>) o;
            String v = objRow.get(String.valueOf(g.get("field")));
            boolean bad = (g.get("in") instanceof List && !((List<?>) g.get("in")).contains(v))
                || (Boolean.TRUE.equals(g.get("set")) && !isSet(v));
            if (bad) throw new SQLException(what + ": " + g.get("field") + " is " + (v == null ? "NULL" : "'" + v + "'") + ": " + g.get("reason"), "0A000");
        }
        List<String> statements = new ArrayList<>();
        int current = -1;
        Map<String, Object> clauses = (Map<String, Object>) obj.get("clauses");
        for (Object cn : (List<?>) obj.get("clause_order")) {
            Map<String, Object> clause = (Map<String, Object>) clauses.get(cn.toString());
            if (clause == null) throw new SQLException("the DDL rule of " + kind + " has no clause '" + cn + "'", "XX000");
            boolean hasSource = isSet(clause.get("source"));
            List<Map<String, String>> all = hasSource ? rows.get(clause.get("source").toString()) : java.util.Collections.singletonList(objRow);
            if (all == null) throw new SQLException("the DDL rule of " + kind + " has no source '" + clause.get("source") + "'", "XX000");
            List<Map<String, String>> srcRows = new ArrayList<>();
            for (Map<String, String> r : all) if (passes(clause, r::get)) srcRows.add(r);
            List<String> items = new ArrayList<>();
            String template = text(clause, "template");
            // #944: only the text of a clause that starts a statement, with
            // nothing put after it, can be the end of that statement.
            boolean ends = Boolean.TRUE.equals(clause.get("new_statement")) && !isSet(clause.get("suffix")) && !isSet(clause.get("separator"));
            Object gb = clause.get("group_by");
            if (isSet(gb)) {
                Map<String, List<Map<String, String>>> groups = new LinkedHashMap<>();
                for (Map<String, String> r : srcRows)
                    groups.computeIfAbsent("*".equals(gb) ? "*" : String.valueOf(r.get(gb.toString())), k -> new ArrayList<>()).add(r);
                for (List<Map<String, String>> grp : groups.values()) {
                    Map<String, String> extra = new LinkedHashMap<>();
                    if (clause.get("lists") instanceof Map)
                        for (Map.Entry<String, Object> l : ((Map<String, Object>) clause.get("lists")).entrySet()) {
                            StringBuilder b = new StringBuilder();
                            for (Map<String, String> r : grp) {
                                if (!r.containsKey(l.getValue().toString()))
                                    throw new SQLException("the DDL field '" + l.getValue() + "' is not in the rows of '" + clause.get("source") + "'", "XX000");
                                b.append(b.length() == 0 ? "" : ", ").append(quoteIdent(r.get(l.getValue().toString())));
                            }
                            extra.put(l.getKey(), b.toString());
                        }
                    items.add(fmt(template, lookup(clause, grp.get(0), objRow, params, extra), ends));
                }
            } else {
                for (Map<String, String> r : srcRows) items.add(fmt(template, lookup(clause, r, objRow, params, java.util.Collections.emptyMap()), ends));
            }
            boolean newStatement = Boolean.TRUE.equals(clause.get("new_statement"));
            String textOut;
            if (!items.isEmpty()) {
                if (hasSource && newStatement) {
                    for (String t : items) statements.add(text(clause, "prefix") + t + text(clause, "suffix"));
                    current = -1;
                    continue;
                }
                textOut = text(clause, "prefix") + String.join(text(clause, "separator"), items) + text(clause, "suffix");
            } else if (hasSource && clause.containsKey("if_empty")) {
                textOut = text(clause, "if_empty");
            } else continue;
            if (newStatement || current < 0) { statements.add(textOut); current = statements.size() - 1; }
            else {
                if (statements.get(current).replaceAll("\\s+$", "").endsWith(term))
                    // #944: a fragment with a final ';' ended the statement (a view
                    // definition). Text after it would be a second statement.
                    throw new SQLException(what + ": the clause '" + cn + "' adds text after the end of a statement", "0A000");
                statements.set(current, statements.get(current) + textOut);
            }
        }
        if (statements.isEmpty()) throw new SQLException(what + ": the DDL rule gave no statement", "XX000");
        List<String> out = new ArrayList<>();
        for (String s : statements) {
            String stripped = s.replaceAll("\\s+$", "");
            out.add(stripped.endsWith(term) ? s : s.replaceAll("\\n+$", "") + term);
        }
        return out;
    }

    private static String describe(Map<String, ?> params) {
        StringBuilder b = new StringBuilder();
        for (String k : new String[]{"database", "schema"}) if (params.get(k) != null) b.append(quoteIdent(params.get(k))).append('.');
        for (Map.Entry<String, ?> e : params.entrySet())
            if (!e.getKey().equals("database") && !e.getKey().equals("schema") && !e.getKey().equals("arguments") && e.getValue() != null)
                b.append(quoteIdent(e.getValue()));
        if (params.get("arguments") != null) b.append(params.get("arguments"));
        return b.toString();
    }

    // ---- names (CATALOG-AND-LOAD.md section 5.1) ------------------------------------

    /** Gives the identifier_case of the server; called only when a plain name must fold. */
    interface CaseSource { String get() throws SQLException; }

    @SuppressWarnings("unchecked")
    static Map<String, Object> folds(Map<String, Object> doc) throws SQLException {
        Object spec = doc.get("identifier_folds");
        if (!(spec instanceof Map) || !(((Map<String, Object>) spec).get("rows") instanceof List)
                || !(((Map<String, Object>) spec).get("query") instanceof String))
            throw new SQLException("catalog-queries.json has no identifier_folds section", "XX000");
        return (Map<String, Object>) spec;
    }

    /**
     * The fold of the first active identifier_folds row in rule_order for
     * the identifier_case of the server: "upper" or "lower". An unknown case
     * is an error, never a guess: a wrong fold would look up another name.
     */
    @SuppressWarnings("unchecked")
    static String foldOf(Map<String, Object> doc, String identifierCase) throws SQLException {
        Map<String, Object> best = null;
        for (Object o : (List<?>) folds(doc).get("rows")) {
            Map<String, Object> r = (Map<String, Object>) o;
            if (identifierCase == null || !identifierCase.equals(r.get("identifier_case")) || !Boolean.TRUE.equals(r.get("is_active"))) continue;
            if (best == null || order(r) < order(best)) best = r;
        }
        if (best == null)
            throw new SQLException("no active identifier_folds row for identifier_case "
                + (identifierCase == null ? "NULL" : "'" + identifierCase + "'"), "XX000");
        Object fold = best.get("fold");
        if (!"upper".equals(fold) && !"lower".equals(fold))
            throw new SQLException("the identifier_folds row '" + identifierCase + "' has the unknown fold '" + fold + "'", "XX000");
        return fold.toString();
    }

    /**
     * A name as an SQL statement reads it. A plain name folds the way the
     * server folds an unquoted name. A name in double quotes keeps its case:
     * the quotes go and a doubled quote is one quote ('"O'Brien"' is
     * O'Brien). A name that starts with a double quote must end with one,
     * with every quote inside doubled. identifierCase is read only for a
     * plain name, so a fully quoted call sends no identifier_case query.
     */
    static String foldName(Map<String, Object> doc, CaseSource identifierCase, String text) throws SQLException {
        if (text == null) return null;
        if (text.startsWith("\"")) {
            String body = text.length() >= 2 && text.endsWith("\"") ? text.substring(1, text.length() - 1) : null;
            if (body == null || body.replace("\"\"", "").indexOf('"') >= 0)
                throw new SQLException("the quoted name " + text + " is not complete: a quote inside must be doubled", "HY024");
            return body.replace("\"\"", "\"");
        }
        boolean upper = "upper".equals(foldOf(doc, identifierCase.get()));
        // NPS folds each character on its own and keeps a character that has
        // no single-character form: it stores icx_straße as ICX_STRAßE. A fold
        // of the whole text (String.toUpperCase) gives ICX_STRASSE, another name.
        StringBuilder b = new StringBuilder(text.length());
        for (int i = 0; i < text.length(); ) {
            int cp = text.codePointAt(i);
            String one = new String(Character.toChars(cp));
            String f = upper ? one.toUpperCase(Locale.ROOT) : one.toLowerCase(Locale.ROOT);
            b.append(f.codePointCount(0, f.length()) == 1 ? f : one);
            i += Character.charCount(cp);
        }
        return b.toString();
    }

    /**
     * The parameters of a named catalog function with each name and LIKE
     * pattern read by foldName (identifier_folds.name_params and
     * pattern_params). Any other value (a number, an object type, the
     * arguments of a procedure, null) stays as it is.
     */
    @SuppressWarnings("unchecked")
    static Map<String, Object> foldParams(Map<String, Object> doc, Map<String, ?> params, CaseSource identifierCase) throws SQLException {
        Map<String, Object> spec = folds(doc);
        java.util.Set<String> names = new java.util.HashSet<>();
        for (String list : new String[]{"name_params", "pattern_params"}) {
            if (!(spec.get(list) instanceof List)) throw new SQLException("catalog-queries.json: identifier_folds has no " + list, "XX000");
            for (Object o : (List<?>) spec.get(list)) names.add(String.valueOf(o));
        }
        // The case is read once, and only when a plain name needs it.
        String[] cached = new String[1];
        CaseSource once = () -> cached[0] != null ? cached[0] : (cached[0] = identifierCase.get());
        Map<String, Object> out = new LinkedHashMap<>();
        for (Map.Entry<String, ?> e : params.entrySet()) {
            Object v = e.getValue();
            if (v instanceof String && names.contains(e.getKey())) v = foldName(doc, once, (String) v);
            out.put(e.getKey(), v);
        }
        return out;
    }

    // ---- DDL export (CATALOG-AND-LOAD.md section 5) -------------------------------

    /**
     * A LIKE pattern that matches the name and nothing else: the escape
     * character of the file (parameter_contract.like_escape) before each
     * '_', '%' and escape character. So the schema MY_S does not also give
     * the objects of the schema MYXS.
     */
    @SuppressWarnings("unchecked")
    static String escapeLike(Map<String, Object> doc, String name) throws SQLException {
        Object pc = doc.get("parameter_contract");
        Object esc = pc instanceof Map ? ((Map<String, Object>) pc).get("like_escape") : null;
        if (esc == null || esc.toString().isEmpty()) throw new SQLException("catalog-queries.json has no parameter_contract.like_escape", "XX000");
        String e = esc.toString();
        StringBuilder b = new StringBuilder();
        for (int i = 0; i < name.length(); i++) {
            String ch = name.substring(i, i + 1);
            if (ch.equals("_") || ch.equals("%") || ch.equals(e)) b.append(e);
            b.append(ch);
        }
        return b.toString();
    }

    /**
     * The rows of ddl.export.order for the version: active, in the range,
     * in rule_order. kinds null gives every row. A kind of the filter with no
     * such row is an error: the export must not leave a kind out in silence.
     */
    @SuppressWarnings("unchecked")
    static List<Map<String, Object>> exportRows(Map<String, Object> doc, int[] version, List<String> kinds) throws SQLException {
        Object export = ((Map<String, Object>) doc.get("ddl")).get("export");
        if (!(export instanceof Map) || !(((Map<String, Object>) export).get("order") instanceof List))
            throw new SQLException("catalog-queries.json has no ddl.export order", "XX000");
        List<Map<String, Object>> rows = new ArrayList<>();
        for (Object o : (List<?>) ((Map<String, Object>) export).get("order")) {
            Map<String, Object> r = (Map<String, Object>) o;
            if (Boolean.TRUE.equals(r.get("is_active")) && inRange(r, version)) rows.add(r);
        }
        rows.sort((x, y) -> Long.compare(order(x), order(y)));
        if (kinds == null) return rows;
        // An empty filter would export nothing and read as "the schema is empty".
        if (kinds.isEmpty()) throw new SQLException("exportDdl: the object kind list is empty; give null for every kind", "HY024");
        List<String> wanted = new ArrayList<>();
        for (String k : kinds) {
            if (k == null || k.trim().isEmpty()) throw new SQLException("exportDdl: an object kind is empty", "HY024");
            wanted.add(k.trim().toLowerCase(Locale.ROOT));   // the kinds of the file are lower case
        }
        List<String> missing = new ArrayList<>();
        for (String k : wanted) {
            boolean has = false;
            for (Map<String, Object> r : rows) has |= k.equals(r.get("object"));
            if (!has && !missing.contains(k)) missing.add(k);
        }
        if (!missing.isEmpty()) {
            java.util.Collections.sort(missing);
            StringBuilder v = new StringBuilder();
            for (int n : version) v.append(v.length() == 0 ? "" : ".").append(n);
            throw new SQLException("the DDL export has no active row for " + String.join(", ", missing) + " on NPS " + v, "0A000");
        }
        List<Map<String, Object>> out = new ArrayList<>();
        for (Map<String, Object> r : rows) if (wanted.contains(String.valueOf(r.get("object")))) out.add(r);
        return out;
    }

    /** Sorts on the number when both values are numbers (objid "9" before "11"), else on the text. */
    private static int compareField(String a, String b) {
        if (a == null || b == null) return a == null ? (b == null ? 0 : -1) : 1;
        try { return new java.math.BigDecimal(a.trim()).compareTo(new java.math.BigDecimal(b.trim())); }
        catch (NumberFormatException e) { return a.compareTo(b); }
    }

    /**
     * The parameters of the list query of an export row or of the
     * schema_check: list_values as they are, then each list_args entry
     * {param: "schema" or "database"}. A null argument is not given. An
     * argument that goes to a LIKE parameter is escaped, so it matches only
     * that name.
     */
    @SuppressWarnings("unchecked")
    private static Map<String, Object> listParams(Map<String, Object> doc, Map<String, Object> listQuery, Map<String, Object> row,
                                                  Map<String, String> args) throws SQLException {
        Map<String, String> kindOf = new LinkedHashMap<>();
        for (Object o : (List<?>) listQuery.get("params")) {
            Map<String, Object> p = (Map<String, Object>) o;
            kindOf.put(String.valueOf(p.get("name")), String.valueOf(p.get("kind")));
        }
        Map<String, Object> params = new LinkedHashMap<>();
        if (row.get("list_values") instanceof Map) params.putAll((Map<String, Object>) row.get("list_values"));
        if (row.get("list_args") instanceof Map)
            for (Map.Entry<String, Object> a : ((Map<String, Object>) row.get("list_args")).entrySet()) {
                String arg = String.valueOf(a.getValue());
                if (!args.containsKey(arg)) throw new SQLException("ddl.export: the list argument '" + arg + "' is not schema or database", "XX000");
                String value = args.get(arg);
                if (value == null) continue;
                if (!kindOf.containsKey(a.getKey()))
                    throw new SQLException("ddl.export: '" + a.getKey() + "' is not a parameter of the query '" + listQuery.get("key") + "'", "XX000");
                params.put(a.getKey(), "like".equals(kindOf.get(a.getKey())) ? escapeLike(doc, value) : value);
            }
        return params;
    }

    /**
     * The DDL of every object of one schema, in the order of ddl.export (the
     * same algorithm as packaging/catalog_queries.py). The schema must
     * exist: the schemas query with the exact name gives no row, and that
     * is an error (42704), never an empty export. A rule that refuses an
     * object, or an object that is gone, stops the export with an error
     * that names the object: the result is never a schema with a hole.
     */
    @SuppressWarnings("unchecked")
    static List<String> exportDdl(Map<String, Object> doc, int[] version, String schema, String database, List<String> kinds, Fetch fetch)
            throws SQLException {
        if (schema == null || schema.isEmpty()) throw new SQLException("exportDdl: the DDL export needs a schema name", "HY024");
        if (database != null && database.isEmpty()) throw new SQLException("exportDdl: the database name is empty; give null for the current database", "HY024");
        List<Map<String, Object>> rows = exportRows(doc, version, kinds);
        Map<String, String> args = new LinkedHashMap<>();
        args.put("schema", schema);
        args.put("database", database);
        // The schema must exist (ddl.export.schema_check). A wrong name (an
        // unquoted name is upper case in the catalog) would else give an
        // empty export, and an empty export reads as "the schema has no objects".
        Object export = ((Map<String, Object>) doc.get("ddl")).get("export");
        Object check = ((Map<String, Object>) export).get("schema_check");
        if (!(check instanceof Map)) throw new SQLException("catalog-queries.json has no ddl.export schema_check", "XX000");
        Map<String, Object> sc = (Map<String, Object>) check;
        Map<String, Object> sq = query(doc, String.valueOf(sc.get("list_query")), version);
        List<Map<String, String>> found = fetch.rows(sq, build(sq, listParams(doc, sq, sc, args)));
        if (found == null) throw new SQLException("the catalog query '" + sq.get("key") + "' gave no result", "XX000");
        String matchField = String.valueOf(sc.get("match_field"));
        boolean exists = false;
        // The list query matches with LIKE; the check needs the exact name.
        for (Map<String, String> r : found) exists |= schema.equals(r.get(matchField));
        if (!exists)
            throw new SQLException("exportDdl: no schema " + quoteIdent(schema) + (database == null ? "" : " in the database " + quoteIdent(database))
                + " (no such object; a plain name folds to the identifier case of the server, a name in double quotes keeps its case)", "42704");
        List<String> statements = new ArrayList<>();
        for (Map<String, Object> row : rows) {
            Map<String, Object> listQuery = query(doc, String.valueOf(row.get("list_query")), version);
            Map<String, Object> params = listParams(doc, listQuery, row, args);
            List<Map<String, String>> listed = fetch.rows(listQuery, build(listQuery, params));
            if (listed == null) throw new SQLException("the catalog query '" + listQuery.get("key") + "' gave no result", "XX000");
            Object sortField = row.get("sort_field");
            if (isSet(sortField)) {
                String f = sortField.toString();
                listed = new ArrayList<>(listed);
                listed.sort((x, y) -> compareField(x.get(f), y.get(f)));   // List.sort is stable: equal values keep the list order
            }
            String object = String.valueOf(row.get("object"));
            for (Map<String, String> item : listed) {
                Map<String, Object> ddlParams = new LinkedHashMap<>();
                for (Map.Entry<String, Object> d : ((Map<String, Object>) row.get("ddl_params")).entrySet()) {
                    String col = String.valueOf(d.getValue());
                    if (!item.containsKey(col))
                        throw new SQLException("ddl.export: the column '" + col + "' is not in the rows of '" + listQuery.get("key") + "'", "XX000");
                    ddlParams.put(d.getKey(), item.get(col));
                }
                try {
                    statements.addAll(renderDdl(doc, object, version, ddlParams, fetch));
                } catch (SQLException e) {
                    // A refused or vanished object stops the export and names the
                    // object: a skip would give a schema with a hole.
                    throw new SQLException("DDL export of " + object + " " + describe(ddlParams) + ": " + e.getMessage(), e.getSQLState(), e);
                }
            }
        }
        return statements;
    }

    /**
     * The parameters of the DDL rule of kind from the JDBC arguments: the
     * rule names its own object parameter ('relation', 'view', ...). A rule
     * that needs the database gets the current one when the caller gave none.
     */
    @SuppressWarnings("unchecked")
    static Map<String, Object> ddlParams(Map<String, Object> obj, String database, String currentDatabase, String schema, String name, String arguments) throws SQLException {
        Map<String, Object> out = new LinkedHashMap<>();
        boolean named = false, hasArguments = false;
        for (Object o : (List<?>) obj.get("params")) {
            Map<String, Object> p = (Map<String, Object>) o;
            String n = String.valueOf(p.get("name"));
            switch (n) {
                case "database":
                    if (database != null) out.put(n, database);
                    else if (Boolean.TRUE.equals(p.get("required"))) out.put(n, currentDatabase);
                    break;
                case "schema": out.put(n, schema); break;
                case "arguments": hasArguments = true; out.put(n, arguments); break;
                default:
                    if (named) throw new SQLException("the DDL rule of " + obj.get("object") + " has the parameter '" + n + "', which this driver cannot fill", "0A000");
                    out.put(n, name);
                    named = true;
            }
        }
        if (arguments != null && !hasArguments)
            throw new SQLException("the DDL of a " + obj.get("object") + " takes no arguments", "HY024");
        return out;
    }
}
