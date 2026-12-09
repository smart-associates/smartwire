package biz.smartassociates.smartwire.jdbc;

import java.io.ByteArrayOutputStream;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.Charset;
import java.nio.charset.CharsetEncoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * #184: the external-table fast path of a PreparedStatement batch. It is off
 * by default; the connection property {@code batchExternalTable=true} turns
 * it on. The default is the #138 loop, one INSERT per row.
 *
 * <p>The fast path sends the rows of the batch as ONE load:
 * {@code INSERT INTO t [(cols)] SELECT * FROM EXTERNAL '<token>' (typed
 * columns) USING (REMOTESOURCE 'odbc' ... MAXERRORS 1)}. The server asks for
 * the rows with the 'l' request, and the wire layer answers from memory, for
 * that random token only (see {@code WireConnection.MemLoad}). No file is
 * read or written.
 *
 * <p>The main risk is silent data corruption, so the rule is: when the driver
 * cannot prove that a value loads exactly as the loop would store it, the
 * whole batch runs the loop. This class decides that. It accepts only the
 * SQL shape {@code INSERT INTO t [(cols)] VALUES (?, ..., ?)}, only the
 * column types in {@link Kind}, and per type only the Java classes whose text
 * is the same as the loop literal. Live proof on NPS 7.2 and 11.2: the
 * {@code Batch184E2E} matrix reads back every row of both paths.
 *
 * <p>MAXERRORS 1, not 0: on NPS 7.2 and 11.2, MAXERRORS 0 means NO limit; a
 * bad row is skipped in silence and the other rows load (measured
 * 2026-12-08). With MAXERRORS 1 the first bad row aborts the load and
 * nothing is loaded.
 */
final class ExtBatch {
    private ExtBatch() {}

    /** The number of fast-path loads that succeeded in this JVM (diagnostics; the live test reads it). */
    static final java.util.concurrent.atomic.AtomicLong LOADS = new java.util.concurrent.atomic.AtomicLong();

    // ---- SQL shape ------------------------------------------------------------

    /** The parts of {@code INSERT INTO t [(cols)] VALUES (?, ..., ?)}. */
    static final class Shape {
        /** The table name as written (sent back as written). */
        final String table;
        /** Catalog names: unquoted folds to upper case, quoted is exact. Schema null = current schema. */
        final String schemaKey, tableKey;
        /** The column list as written and its catalog names, or null without a list. */
        final List<String> columns, columnKeys;
        final int params;
        Shape(String table, String schemaKey, String tableKey, List<String> columns, List<String> columnKeys, int params) {
            this.table = table; this.schemaKey = schemaKey; this.tableKey = tableKey;
            this.columns = columns; this.columnKeys = columnKeys; this.params = params;
        }
        @Override public String toString() {
            return "Shape[" + table + " -> " + schemaKey + "." + tableKey + " " + columns + " " + columnKeys + " ?" + params + "]";
        }
    }

    /** Lexer state over one SQL text; every method returns false on anything unexpected. */
    private static final class Lex {
        final String s; int i;
        Lex(String s) { this.s = s; }
        void blanks() { while (i < s.length() && Character.isWhitespace(s.charAt(i))) i++; }
        boolean word(String w) {
            blanks();
            int e = i + w.length();
            if (e > s.length()) return false;
            // ASCII only (review L2): regionMatches(true, ...) also matches a
            // dotless i or a long s, which the server does not read as a keyword.
            for (int k = 0; k < w.length(); k++) {
                char c = s.charAt(i + k);
                if (c >= 'a' && c <= 'z') c = (char) (c - 32);
                if (c != w.charAt(k)) return false;
            }
            if (e < s.length() && isIdentPart(s.charAt(e))) return false;
            i = e; return true;
        }
        boolean ch(char c) { blanks(); if (i < s.length() && s.charAt(i) == c) { i++; return true; } return false; }
        /** One identifier: {as written, catalog name}, or null. */
        String[] ident() {
            blanks();
            int st = i;
            if (i < s.length() && s.charAt(i) == '"') {
                StringBuilder k = new StringBuilder();
                i++;
                while (true) {
                    if (i >= s.length()) return null;
                    char c = s.charAt(i++);
                    if (c == '"') {
                        if (i < s.length() && s.charAt(i) == '"') { k.append('"'); i++; continue; }
                        break;
                    }
                    if (c == '\0') return null;
                    k.append(c);
                }
                if (k.length() == 0) return null;
                return new String[]{s.substring(st, i), k.toString()};
            }
            if (i >= s.length() || !(isAsciiLetter(s.charAt(i)) || s.charAt(i) == '_')) return null;
            while (i < s.length() && isIdentPart(s.charAt(i))) i++;
            String w = s.substring(st, i);
            // NPS folds an unquoted name to upper case (the catalog shows it so).
            return new String[]{w, w.toUpperCase(Locale.ROOT)};
        }
        boolean end() { blanks(); return i == s.length(); }
    }
    private static boolean isAsciiLetter(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
    private static boolean isIdentPart(char c) { return isAsciiLetter(c) || (c >= '0' && c <= '9') || c == '_' || c == '$'; }

    /**
     * The shape of a fast-path INSERT, or null for any other SQL text (the
     * loop runs it). Only blanks may stand between the tokens: a comment, a
     * literal, a second statement, a three-part name or RETURNING keeps the
     * loop.
     */
    static Shape parse(String sql) {
        if (sql == null) return null;
        Lex x = new Lex(sql);
        if (!x.word("INSERT") || !x.word("INTO")) return null;
        int nameStart; x.blanks(); nameStart = x.i;
        String[] a = x.ident();
        if (a == null) return null;
        String schemaKey = null, tableKey = a[1];
        if (x.i < sql.length() && sql.charAt(x.i) == '.') {
            x.i++;
            if (x.i < sql.length() && Character.isWhitespace(sql.charAt(x.i))) return null;
            String[] b = x.ident();
            if (b == null) return null;
            if (x.i < sql.length() && sql.charAt(x.i) == '.') return null;   // three-part name: loop
            schemaKey = a[1]; tableKey = b[1];
        }
        String table = sql.substring(nameStart, x.i);
        List<String> cols = null, keys = null;
        if (x.ch('(')) {
            cols = new ArrayList<>(); keys = new ArrayList<>();
            Set<String> seen = new HashSet<>();
            do {
                String[] c = x.ident();
                if (c == null || !seen.add(c[1])) return null;
                cols.add(c[0]); keys.add(c[1]);
            } while (x.ch(','));
            if (!x.ch(')')) return null;
        }
        if (!x.word("VALUES") || !x.ch('(')) return null;
        int n = 0;
        do {
            if (!x.ch('?')) return null;
            n++;
        } while (x.ch(','));
        if (!x.ch(')')) return null;
        x.ch(';');
        if (!x.end()) return null;
        if (cols != null && cols.size() != n) return null;
        return new Shape(table, schemaKey, tableKey, cols, keys, n);
    }

    // ---- column types ---------------------------------------------------------

    /** The column types the fast path proves; every other type keeps the loop. */
    enum Kind { BYTEINT, SMALLINT, INTEGER, BIGINT, NUMERIC, REAL, DOUBLE, BOOLEAN, DATE, TIME, TIMESTAMP, CHAR, VARCHAR, NCHAR, NVARCHAR }

    /** One target column: its catalog name, kind and the type text of the external column. */
    static final class Col {
        final String name; final Kind kind; final String ddl; final int scale;
        Col(String name, Kind kind, String ddl, int scale) { this.name = name; this.kind = kind; this.ddl = ddl; this.scale = scale; }
        @Override public String toString() { return name + " " + ddl; }
    }

    private static final Pattern SIZED = Pattern.compile(
        "(CHARACTER|CHARACTER VARYING|NATIONAL CHARACTER|NATIONAL CHARACTER VARYING)\\(([1-9][0-9]{0,5})\\)");
    private static final Pattern NUMERIC = Pattern.compile("NUMERIC\\(([1-9][0-9]?),([0-9][0-9]?)\\)");

    /**
     * The column for a catalog FORMAT_TYPE, or null for a type the fast path
     * does not prove. The external column gets a type text that the driver
     * builds from the parsed parts, never the catalog text itself.
     */
    static Col col(String name, String fmt) {
        if (fmt == null) return null;
        switch (fmt) {
            case "BYTEINT": return new Col(name, Kind.BYTEINT, "BYTEINT", 0);
            case "SMALLINT": return new Col(name, Kind.SMALLINT, "SMALLINT", 0);
            case "INTEGER": return new Col(name, Kind.INTEGER, "INTEGER", 0);
            case "BIGINT": return new Col(name, Kind.BIGINT, "BIGINT", 0);
            case "REAL": return new Col(name, Kind.REAL, "REAL", 0);
            case "DOUBLE PRECISION": return new Col(name, Kind.DOUBLE, "DOUBLE PRECISION", 0);
            case "BOOLEAN": return new Col(name, Kind.BOOLEAN, "BOOLEAN", 0);
            case "DATE": return new Col(name, Kind.DATE, "DATE", 0);
            case "TIME": return new Col(name, Kind.TIME, "TIME", 0);
            case "TIMESTAMP": return new Col(name, Kind.TIMESTAMP, "TIMESTAMP", 0);
            default: break;
        }
        Matcher m = NUMERIC.matcher(fmt);
        if (m.matches()) {
            int p = Integer.parseInt(m.group(1)), s = Integer.parseInt(m.group(2));
            if (p > 38 || s > p) return null;
            return new Col(name, Kind.NUMERIC, "NUMERIC(" + p + "," + s + ")", s);
        }
        m = SIZED.matcher(fmt);
        if (m.matches()) {
            int len = Integer.parseInt(m.group(2));
            String t = m.group(1);
            Kind k = t.equals("CHARACTER") ? Kind.CHAR : t.equals("CHARACTER VARYING") ? Kind.VARCHAR
                : t.equals("NATIONAL CHARACTER") ? Kind.NCHAR : Kind.NVARCHAR;
            return new Col(name, k, t + "(" + len + ")", 0);
        }
        return null;
    }

    // ---- row encoding ---------------------------------------------------------

    /** addBatch stores this for a value it cannot snapshot; it routes the batch to the loop. */
    static final Object NOT_FAST = new Object() { @Override public String toString() { return "<not snapshotted>"; } };

    /**
     * A copy of a bound value that later changes of the caller's object
     * cannot reach. The loop renders the text at addBatch, so a caller may
     * reuse one Timestamp for every row; the fast path encodes at
     * executeBatch, so it must copy the mutable java.sql date types. A value
     * of any other class that is not immutable gives NOT_FAST.
     */
    static Object snapshot(Object v) {
        if (v == null) return null;
        Class<?> k = v.getClass();
        if (k == String.class || k == Boolean.class || k == Byte.class || k == Short.class || k == Integer.class
                || k == Long.class || k == Float.class || k == Double.class || k == BigDecimal.class || k == BigInteger.class)
            return v;
        if (k == java.sql.Timestamp.class) {
            java.sql.Timestamp t = (java.sql.Timestamp) v, c = new java.sql.Timestamp(t.getTime());
            c.setNanos(t.getNanos());
            return c;
        }
        if (k == java.sql.Date.class) return new java.sql.Date(((java.sql.Date) v).getTime());
        if (k == java.sql.Time.class) return new java.sql.Time(((java.sql.Time) v).getTime());
        return NOT_FAST;
    }

    /** The encoded rows, or (data null) the reason the batch runs the loop. */
    static final class Encoded {
        final byte[] data; final String reason;
        Encoded(byte[] data, String reason) { this.data = data; this.reason = reason; }
    }

    static final Charset LATIN9 = Charset.forName("ISO-8859-15");
    static final byte DELIM = '|', ESC = '\\', REC = '\n';
    static final String NULL_TOKEN = "NULL";

    /**
     * Encode the rows as the external-table text the options of
     * {@link #loadSql} describe: fields split by '|', rows ended by LF, the
     * NULL token for SQL NULL, an empty field for an empty string. In text
     * a backslash escapes '|', '\', CR and LF; a text equal to the NULL token
     * (NPS compares it without case) gets a backslash before its first
     * character, so it stays text (live: '\NULL' loads the text NULL).
     * CHAR/VARCHAR are LATIN9 and NCHAR/NVARCHAR are UTF-8 (ENCODING
     * 'internal'). Any value without a proven text routes the batch to the
     * loop.
     */
    static Encoded encode(List<Col> cols, List<Object[]> rows) {
        ByteArrayOutputStream out = new ByteArrayOutputStream(Math.max(32, rows.size() * cols.size() * 8));
        CharsetEncoder latin9 = LATIN9.newEncoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT);
        CharsetEncoder utf8 = StandardCharsets.UTF_8.newEncoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT);
        for (int r = 0; r < rows.size(); r++) {
            Object[] row = rows.get(r);
            if (row.length != cols.size()) return new Encoded(null, "row " + (r + 1) + " has " + row.length + " values for " + cols.size() + " columns");
            for (int c = 0; c < row.length; c++) {
                if (c > 0) out.write(DELIM);
                Col col = cols.get(c);
                Object v = row[c];
                byte[] b;
                if (v == null) b = NULL_TOKEN.getBytes(StandardCharsets.US_ASCII);
                else {
                    switch (col.kind) {
                        case CHAR: case VARCHAR: b = text(v, latin9); break;
                        case NCHAR: case NVARCHAR:
                            // NPS refuses text that is not NFC on both paths (live
                            // 7.2 and 11.2); the loop runs and gives its own error.
                            b = v instanceof String && !java.text.Normalizer.isNormalized((String) v, java.text.Normalizer.Form.NFC)
                                ? null : text(v, utf8);
                            break;
                        default: {
                            String t = scalar(col, v);
                            b = t == null ? null : t.getBytes(StandardCharsets.US_ASCII);
                        }
                    }
                }
                if (b == null)
                    return new Encoded(null, "row " + (r + 1) + ", column " + col.name + " (" + col.ddl + "): a value of "
                        + (v == null ? "null" : v.getClass().getName()) + " has no proven external-table text");
                out.write(b, 0, b.length);
            }
            out.write(REC);
        }
        return new Encoded(out.toByteArray(), null);
    }

    /** The escaped bytes of a text, or null (not a String, or not encodable). */
    private static byte[] text(Object v, CharsetEncoder enc) {
        if (v.getClass() != String.class) return null;   // the loop renders a number or a date for a text column
        String s = (String) v;
        StringBuilder e = new StringBuilder(s.length() + 4);
        if (s.equalsIgnoreCase(NULL_TOKEN)) e.append('\\');
        for (int i = 0; i < s.length(); i++) {
            char ch = s.charAt(i);
            if (ch == '\0') return null;                   // render() already refuses it; never send it
            if (ch == '|' || ch == '\\' || ch == '\n' || ch == '\r') e.append('\\');
            e.append(ch);
        }
        try {
            java.nio.ByteBuffer bb = enc.reset().encode(CharBuffer.wrap(e));
            byte[] b = new byte[bb.remaining()];
            bb.get(b);
            return b;
        } catch (CharacterCodingException notInCharset) {
            return null;
        }
    }

    /** The text of a non-text value, or null when the class is not proven for the column type. */
    private static String scalar(Col col, Object v) {
        Class<?> k = v.getClass();
        boolean small = k == Byte.class || k == Short.class;
        switch (col.kind) {
            case BYTEINT: case SMALLINT: case INTEGER: case BIGINT:
                // A range error fails on the server in both paths.
                return small || k == Integer.class || k == Long.class || k == BigInteger.class ? v.toString() : null;
            case NUMERIC:
                if (small || k == Integer.class || k == Long.class || k == BigInteger.class) return v.toString();
                if (k == BigDecimal.class) {
                    BigDecimal d = (BigDecimal) v;
                    if (d.scale() > col.scale) d = d.stripTrailingZeros();
                    // A value that needs rounding: the SQL cast and the external
                    // parser are not proven to round the same way.
                    if (d.scale() > col.scale) return null;
                    return d.toPlainString();
                }
                return null;
            case REAL:
                // A Double into REAL: the loop casts a numeric literal, the
                // parser reads a float; not proven to round the same.
                return small || k == Float.class ? v.toString() : null;
            case DOUBLE:
                // S3 (review of #278): a Float gets the text the loop sends
                // (#268: the exact double of an extreme float), so both paths
                // store the same value.
                if (k == Float.class) return SmartWirePreparedStatement.floatNumberText((Float) v);
                return small || k == Integer.class || k == Double.class ? v.toString() : null;
            case BOOLEAN:
                return k == Boolean.class ? (((Boolean) v) ? "T" : "F") : null;
            case DATE: {
                if (k != java.sql.Date.class) return null;
                int y = ((java.sql.Date) v).toLocalDate().getYear();
                return y >= 1 && y <= 9999 ? v.toString() : null;
            }
            case TIME:
                return k == java.sql.Time.class ? v.toString() : null;
            case TIMESTAMP: {
                if (k != java.sql.Timestamp.class) return null;
                java.sql.Timestamp t = (java.sql.Timestamp) v;
                int y = t.toLocalDateTime().getYear();
                // NPS keeps microseconds; a nanosecond part is not proven.
                if (y < 1 || y > 9999 || t.getNanos() % 1000 != 0) return null;
                return t.toString();
            }
            default:
                return null;
        }
    }

    // ---- the load SQL ---------------------------------------------------------

    /** The load statement for the shape, the target columns (in parameter order) and the token. */
    static String loadSql(Shape s, List<Col> cols, String token) {
        StringBuilder q = new StringBuilder(128 + cols.size() * 32);
        q.append("INSERT INTO ").append(s.table);
        if (s.columns != null) q.append(" (").append(String.join(", ", s.columns)).append(')');
        q.append(" SELECT * FROM EXTERNAL '").append(token).append("' (");
        for (int i = 0; i < cols.size(); i++) {
            if (i > 0) q.append(", ");
            q.append('C').append(i + 1).append(' ').append(cols.get(i).ddl);
        }
        q.append(") USING (REMOTESOURCE 'odbc' DELIMITER '|' ESCAPECHAR '\\' NULLVALUE '").append(NULL_TOKEN)
         .append("' MAXERRORS 1 ENCODING 'internal' BOOLSTYLE 'T_F' DATESTYLE 'YMD' DATEDELIM '-'")
         .append(" TIMESTYLE '24HOUR' TIMEDELIM ':' CTRLCHARS true)");
        return q.toString();
    }

    private static final java.security.SecureRandom RNG = new java.security.SecureRandom();
    /** Tests: a fixed token, so a scripted server can name it. */
    static volatile String tokenForTests;

    /** A new random token: "swmem-" and 128 random bits in hex. Only the wire layer's MemLoad answers it. */
    static String token() {
        String fixed = tokenForTests;
        if (fixed != null) return fixed;
        byte[] b = new byte[16];
        RNG.nextBytes(b);
        StringBuilder t = new StringBuilder("swmem-");
        for (byte x : b) t.append(String.format(java.util.Locale.ROOT, "%02x", x & 0xFF));
        return t.toString();
    }

    // ---- the catalog --------------------------------------------------------

    /**
     * The target columns of the shape in parameter order, from the catalog
     * view _v_relation_column, or null when the loop
     * must run: the table is not a table of the current database (a view, a
     * synonym, another database, a missing table), a listed column is not
     * in it, the column count does not match, or a target column has a type
     * the fast path does not prove.
     */
    static List<Col> targets(SmartWireConnection c, Shape s) throws java.io.IOException, java.sql.SQLException {
        // Read for every batch, never cached (review M1): a cached type can be
        // stale after a rollback of DDL, a procedure, or DDL of another
        // session, and a load with a wrong type is not sure to fail. One small
        // catalog query costs little next to the load.
        String schema = s.schemaKey == null ? "CURRENT_SCHEMA" : "'" + lit(s.schemaKey) + "'";
        biz.smartassociates.smartwire.jdbc.proto.WireConnection.Result r = c.metaQuery(
            "SELECT ATTNAME, FORMAT_TYPE FROM _V_RELATION_COLUMN WHERE TYPE IN ('TABLE', 'TEMP TABLE') AND SCHEMA = "
            + schema + " AND NAME = '" + lit(s.tableKey) + "' ORDER BY ATTNUM");
        if (r == null || r.rows.isEmpty()) return null;
        List<Col> all = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (String[] row : r.rows) {
            if (row.length < 2 || row[0] == null || !seen.add(row[0])) return null;
            Col k = col(row[0], row[1]);
            all.add(k != null ? k : new Col(row[0], null, row[1], 0));   // kind null: not proven
        }
        List<Col> t;
        if (s.columnKeys == null) {
            if (all.size() != s.params) return null;
            t = all;
        } else {
            t = new ArrayList<>();
            for (String k : s.columnKeys) {
                Col hit = null;
                for (Col x : all) if (x.name.equals(k)) { hit = x; break; }
                if (hit == null) return null;
                t.add(hit);
            }
        }
        for (Col x : t) if (x.kind == null) return null;
        return t;
    }

    private static String lit(String v) { return v.replace("'", "''"); }

    /**
     * The rejected-row lines of an .nzlog ("1: 2(3) [1, INT4] ..."), at most
     * 5, each cut at 300 characters; empty when there are none. The .nzbad
     * file (whole rows of data) is never used.
     */
    static String rejected(String nzlog) {
        if (nzlog == null) return "";
        String[] lines = nzlog.split("\\r?\\n");
        List<String> out = new ArrayList<>();
        boolean in = false;
        for (String l : lines) {
            if (l.startsWith("bad #:")) { in = true; continue; }
            if (!in) continue;
            if (l.startsWith("---")) continue;
            if (l.trim().isEmpty()) { if (!out.isEmpty()) break; else continue; }
            out.add(l.length() > 300 ? l.substring(0, 300) + "..." : l);
            if (out.size() == 5) break;
        }
        return String.join("; ", out);
    }
}
