package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * #506: the table that the columns of a result come from. The NPS row
 * descriptor carries no table OID (unlike PostgreSQL), so the driver reads
 * the SQL text. Only one simple form is trusted: one SELECT of plain columns
 * or '*' from one table, with an optional WHERE, ORDER BY or LIMIT. Any other
 * text (a join, an expression, DISTINCT, GROUP BY, a comment, two statements)
 * gives no source. Then the answers stay "not known": empty names, read-only,
 * nullability unknown. A wrong table name is worse than none, because a tool
 * would write to it.
 */
final class ResultSource {
    /** One column of the source table. */
    static final class Col {
        final String table, schema, catalog;
        final boolean notNull, writable;
        Col(String table, String schema, String catalog, boolean notNull, boolean writable) {
            this.table = table; this.schema = schema; this.catalog = catalog;
            this.notNull = notNull; this.writable = writable;
        }
    }

    private static final String ID = "(?:\"(?:[^\"]|\"\")+\"|[A-Za-z_][A-Za-z0-9_$]*)";
    private static final String ITEM = "(?:" + ID + "\\.)?" + ID + "(?:\\s+(?:AS\\s+)?" + ID + ")?";
    private static final Pattern SIMPLE = Pattern.compile(
        "\\s*SELECT\\s+(?!DISTINCT\\b|ALL\\b|TOP\\b)(\\*|" + ID + "\\.\\*|" + ITEM + "(?:\\s*,\\s*" + ITEM + ")*)"
        + "\\s+FROM\\s+(" + ID + "(?:\\.(?:" + ID + ")?){0,2})"
        + "(?:\\s+(?:AS\\s+)?(" + ID + "))?"
        + "(?:\\s+(?:WHERE|ORDER\\s+BY|LIMIT)\\b[^;]*)?\\s*;?\\s*",
        Pattern.CASE_INSENSITIVE | Pattern.DOTALL);
    private static final Pattern ITEM_P = Pattern.compile(
        "(?:(" + ID + ")\\.)?(" + ID + ")(?:\\s+(?:AS\\s+)?(" + ID + "))?", Pattern.CASE_INSENSITIVE);
    private static final java.util.Set<String> KEYWORDS = new java.util.HashSet<>(java.util.Arrays.asList(
        "WHERE", "ORDER", "LIMIT", "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "NATURAL",
        "GROUP", "HAVING", "UNION", "EXCEPT", "INTERSECT", "MINUS", "ON", "USING", "FROM", "SELECT", "DISTINCT"));

    /** The parsed text: table parts and, for a column list, the source column of each result column. */
    static final class Parsed {
        String catalog, schema, table;
        String[] sourceCols;   // null for '*'
    }

    /** The parsed form of the text, or null when the text is not the one trusted form. */
    static Parsed parse(String sql) {
        if (sql == null || sql.contains("--") || sql.contains("/*")) return null;
        // A quote inside the WHERE part can hide a ';' or a keyword; the [^;] tail does not see into it.
        Matcher m = SIMPLE.matcher(sql);
        if (!m.matches()) return null;
        // A set operation adds the rows of another table: no single source.
        if (Pattern.compile("\\b(UNION|EXCEPT|INTERSECT|MINUS)\\b", Pattern.CASE_INSENSITIVE).matcher(sql).find()) return null;
        String alias = m.group(3);
        if (alias != null && KEYWORDS.contains(alias.toUpperCase(Locale.ROOT))) return null;
        String[] parts = splitName(m.group(2));
        if (parts == null) return null;
        Parsed p = new Parsed();
        p.table = parts[parts.length - 1];
        if (parts.length == 2) p.schema = parts[0];
        if (parts.length == 3) { p.catalog = parts[0]; p.schema = parts[1]; }
        String list = m.group(1).trim();
        if (list.endsWith("*")) return p;
        String[] items = list.split("\\s*,\\s*");
        p.sourceCols = new String[items.length];
        for (int i = 0; i < items.length; i++) {
            Matcher im = ITEM_P.matcher(items[i].trim());
            if (!im.matches()) return null;
            String q = im.group(1);
            // A qualifier must name the table or its alias, never another table.
            if (q != null && !norm(q).equals(alias != null ? norm(alias) : p.table)) return null;
            String c = norm(im.group(2));
            if (KEYWORDS.contains(c) || im.group(3) != null && KEYWORDS.contains(norm(im.group(3)))) return null;
            p.sourceCols[i] = c;
        }
        return p;
    }

    /** "a.b.c", "a..c", "b.c" or "c" into folded parts; null part = not given. */
    private static String[] splitName(String s) {
        java.util.List<String> out = new java.util.ArrayList<>();
        Matcher m = Pattern.compile(ID + "|\\.").matcher(s);
        String cur = null; boolean lastDot = false;
        while (m.find()) {
            String t = m.group();
            if (t.equals(".")) { out.add(cur); cur = null; lastDot = true; }
            else { cur = norm(t); lastDot = false; }
        }
        if (lastDot || cur == null) return null;
        out.add(cur);
        return out.toArray(new String[0]);
    }

    /** NPS folds an unquoted name to upper case and keeps a quoted name as written. */
    static String norm(String id) {
        if (id.startsWith("\"")) return id.substring(1, id.length() - 1).replace("\"\"", "\"");
        return id.toUpperCase(Locale.ROOT);
    }

    /**
     * The source of each result column (null entries = not known), or null
     * when there is no trusted source. One catalog query, by name.
     */
    static Col[] lookup(SmartWireConnection conn, String sql, String[] resultCols) {
        Parsed p = parse(sql);
        if (p == null || conn == null) return null;
        if (p.sourceCols != null && p.sourceCols.length != resultCols.length) return null;
        String view = SmartWireDatabaseMetaData.catalogView(p.catalog, conn.getCatalog(), "_v_relation_column");
        String q = "SELECT attname, attnotnull, type, schema, database FROM " + view
            + " WHERE name='" + p.table.replace("'", "''") + "'"
            + (p.schema != null ? " AND schema='" + p.schema.replace("'", "''") + "'"
               : p.catalog == null ? " AND schema=CURRENT_SCHEMA" : "");
        WireConnection.Result r;
        try {
            r = conn.metaQuery(q);
        } catch (Exception e) {
            // The answers then stay "not known"; that is a correct answer, not a guess.
            SmartWireConnection.LOG.warning("ResultSetMetaData: the source table lookup failed: " + e.getMessage());
            return null;
        }
        Map<String, String[]> byName = new HashMap<>();
        String schema = null;
        for (String[] row : r.rows) {
            if (schema != null && !schema.equals(row[3])) return null;   // two schemas: not known which
            schema = row[3];
            byName.put(row[0], row);
        }
        if (byName.isEmpty()) return null;
        Col[] out = new Col[resultCols.length];
        for (int i = 0; i < resultCols.length; i++) {
            String[] row = byName.get(p.sourceCols != null ? p.sourceCols[i] : resultCols[i]);
            if (row == null) continue;
            // Only a plain table is writable; NPS refuses DML on a view.
            boolean table = "TABLE".equalsIgnoreCase(row[2]);
            // #765: ATTNOTNULL is a BOOLEAN column. Since #674 its text cell is
            // "true"/"false", so a check for "t" only read every column as nullable.
            out[i] = new Col(p.table, row[3], row[4], SmartWireDatabaseMetaData.isTrue(row[1]), table);
        }
        return out;
    }
}
