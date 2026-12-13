package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * #400: the JDBC escape syntax (JDBC 4.2, chapter 13.4). NPS does not know
 * the escapes and refuses a '{' in SQL, so the driver translates them before
 * the text goes to the server: {@code {fn f(...)}}, {@code {d '...'}},
 * {@code {t '...'}}, {@code {ts '...'}}, {@code {oj ...}},
 * {@code {escape 'c'}}, {@code {limit n [offset m]}} and {@code {call ...}}.
 *
 * <p>The scanner uses the rules of the placeholder lexer (GH #80, #185):
 * it skips {@code '...'} literals, {@code "..."} identifiers, {@code --}
 * comments and nested block comments. A brace inside them is data, never
 * an escape, so a literal {@code '{fn x}'} goes to the server unchanged.
 * Escapes nest ({@code {fn UCASE({fn LTRIM(x)})}}): the inner one is
 * translated first.
 */
final class Escapes {
    private Escapes() { }

    /**
     * The {fn} names that the driver maps, with the NPS form. $1, $2 are the
     * arguments. Each target was run live on NPS 7.2 and NPS 11.2
     * (2026-12-08); a JDBC name that NPS cannot do is not in the map and is
     * not listed by DatabaseMetaData.
     */
    static final Map<String, String[]> NUMERIC = new LinkedHashMap<>();
    static final Map<String, String[]> STRING = new LinkedHashMap<>();
    static final Map<String, String[]> TIMEDATE = new LinkedHashMap<>();
    static final Map<String, String[]> SYSTEM = new LinkedHashMap<>();

    private static void fn(Map<String, String[]> m, String name, String... forms) { m.put(name, forms); }

    static {
        // A form per argument count; index = arg count. null = that count is refused.
        for (String f : new String[]{"ABS", "ACOS", "ASIN", "ATAN", "COS", "COT", "DEGREES", "EXP", "FLOOR",
                "RADIANS", "SIGN", "SIN", "SQRT", "TAN"})
            fn(NUMERIC, f, null, f + "($1)");
        fn(NUMERIC, "ATAN2", null, null, "ATAN2($1, $2)");
        fn(NUMERIC, "CEILING", null, "CEIL($1)");          // NPS has CEIL only
        fn(NUMERIC, "LOG", null, "LN($1)");                // JDBC LOG is the natural log; NPS LOG is base 10
        fn(NUMERIC, "LOG10", null, "LOG($1)");
        fn(NUMERIC, "MOD", null, null, "MOD($1, $2)");
        fn(NUMERIC, "PI", "PI()");
        fn(NUMERIC, "POWER", null, null, "POW($1, $2)");   // NPS has POW only
        fn(NUMERIC, "RAND", "RANDOM()");                   // NPS RANDOM() takes no seed
        fn(NUMERIC, "ROUND", null, "ROUND($1)", "ROUND($1, $2)");
        fn(NUMERIC, "TRUNCATE", null, null, "TRUNC($1, $2)");

        fn(STRING, "ASCII", null, "ASCII($1)");
        fn(STRING, "CHAR", null, "CHR($1)");
        fn(STRING, "CHAR_LENGTH", null, "CHARACTER_LENGTH($1)");
        fn(STRING, "CHARACTER_LENGTH", null, "CHARACTER_LENGTH($1)");
        fn(STRING, "CONCAT", null, null, "($1 || $2)");
        fn(STRING, "LCASE", null, "LOWER($1)");
        fn(STRING, "LEFT", null, null, "SUBSTR($1, 1, $2)");
        fn(STRING, "LENGTH", null, "LENGTH(RTRIM($1))");   // JDBC LENGTH excludes trailing blanks
        // #510: keep the argument order. The '?' markers keep their text order
        // when this form is applied, so STRPOS($2, $1) swapped the bound values.
        // POSITION(a IN b) takes the needle first, as JDBC LOCATE does.
        // #689: LOCATE(needle, text, start), the JDBC 3-argument form. Live on
        // NPS 7.2 and 11.2: ('b','abcb',3) gives 4; no match gives 0. $3
        // comes twice; function() refuses a '?' in it, so no bound value moves.
        fn(STRING, "LOCATE", null, null, "POSITION($1 IN $2)",
            "NVL(NULLIF(POSITION($1 IN SUBSTR($2, $3)), 0) + ($3) - 1, 0)");
        fn(STRING, "LTRIM", null, "LTRIM($1)");
        fn(STRING, "OCTET_LENGTH", null, "OCTET_LENGTH($1)");
        fn(STRING, "REPEAT", null, null, "REPEAT($1, $2)");
        fn(STRING, "RTRIM", null, "RTRIM($1)");
        fn(STRING, "SPACE", null, "LPAD('', $1)");
        fn(STRING, "SUBSTRING", null, null, "SUBSTRING($1, $2)", "SUBSTRING($1, $2, $3)");
        fn(STRING, "UCASE", null, "UPPER($1)");

        fn(TIMEDATE, "CURDATE", "CURRENT_DATE");
        fn(TIMEDATE, "CURTIME", "CURRENT_TIME");
        fn(TIMEDATE, "CURRENT_DATE", "CURRENT_DATE");
        fn(TIMEDATE, "CURRENT_TIME", "CURRENT_TIME");
        fn(TIMEDATE, "CURRENT_TIMESTAMP", "CURRENT_TIMESTAMP");
        fn(TIMEDATE, "NOW", "NOW()");
        fn(TIMEDATE, "DAYNAME", null, "TO_CHAR($1, 'FMDay')");
        fn(TIMEDATE, "DAYOFMONTH", null, "EXTRACT(DAY FROM $1)");
        fn(TIMEDATE, "DAYOFWEEK", null, "EXTRACT(DOW FROM $1)");   // NPS DOW: Sunday = 1, as JDBC
        fn(TIMEDATE, "DAYOFYEAR", null, "EXTRACT(DOY FROM $1)");
        fn(TIMEDATE, "HOUR", null, "EXTRACT(HOUR FROM $1)");
        fn(TIMEDATE, "MINUTE", null, "EXTRACT(MINUTE FROM $1)");
        fn(TIMEDATE, "MONTH", null, "EXTRACT(MONTH FROM $1)");
        fn(TIMEDATE, "MONTHNAME", null, "TO_CHAR($1, 'FMMonth')");
        fn(TIMEDATE, "QUARTER", null, "EXTRACT(QUARTER FROM $1)");
        fn(TIMEDATE, "SECOND", null, "EXTRACT(SECOND FROM $1)");
        fn(TIMEDATE, "WEEK", null, "EXTRACT(WEEK FROM $1)");
        fn(TIMEDATE, "YEAR", null, "EXTRACT(YEAR FROM $1)");

        fn(SYSTEM, "DATABASE", "CURRENT_CATALOG");
        fn(SYSTEM, "IFNULL", null, null, "NVL($1, $2)");
        fn(SYSTEM, "USER", "CURRENT_USER");
    }

    /**
     * #689: mapped but not listed. JDBC lists RAND(integer), a seeded RAND;
     * NPS RANDOM() takes no seed, so only {fn RAND()} works, and a tool must
     * not offer RAND as listed.
     */
    static final java.util.Set<String> UNLISTED = java.util.Collections.singleton("RAND");

    /** #689: the JDBC interval names of TIMESTAMPADD and TIMESTAMPDIFF, with the NPS interval unit. */
    static final Map<String, String> TSI = new LinkedHashMap<>();
    /** #689: TIMESTAMPDIFF in seconds, as a divisor; month units use MONTHS_BETWEEN. */
    static final Map<String, Integer> TSI_SECONDS = new LinkedHashMap<>();
    /** #689: the JDBC type names of {fn CONVERT(value, SQL_type)}, with the NPS type. */
    static final Map<String, String> CONVERT = new LinkedHashMap<>();
    static {
        String[][] tsi = {{"SECOND", "1 SECOND"}, {"MINUTE", "1 MINUTE"}, {"HOUR", "1 HOUR"}, {"DAY", "1 DAY"},
            {"WEEK", "7 DAY"}, {"MONTH", "1 MONTH"}, {"QUARTER", "3 MONTH"}, {"YEAR", "1 YEAR"}};
        for (String[] t : tsi) TSI.put("SQL_TSI_" + t[0], t[1]);
        TSI_SECONDS.put("SQL_TSI_SECOND", 1); TSI_SECONDS.put("SQL_TSI_MINUTE", 60);
        TSI_SECONDS.put("SQL_TSI_HOUR", 3600); TSI_SECONDS.put("SQL_TSI_DAY", 86400); TSI_SECONDS.put("SQL_TSI_WEEK", 604800);
        String[][] cv = {{"BIGINT", "BIGINT"}, {"INTEGER", "INTEGER"}, {"SMALLINT", "SMALLINT"}, {"TINYINT", "BYTEINT"},
            {"BIT", "BOOLEAN"}, {"BOOLEAN", "BOOLEAN"}, {"CHAR", "CHAR"}, {"VARCHAR", "VARCHAR(64000)"},
            {"LONGVARCHAR", "VARCHAR(64000)"}, {"WCHAR", "NCHAR"}, {"WVARCHAR", "NVARCHAR(16000)"},
            {"WLONGVARCHAR", "NVARCHAR(16000)"}, {"DECIMAL", "NUMERIC"}, {"NUMERIC", "NUMERIC"},
            {"DOUBLE", "DOUBLE PRECISION"}, {"FLOAT", "DOUBLE PRECISION"}, {"REAL", "REAL"},
            {"DATE", "DATE"}, {"TIME", "TIME"}, {"TIMESTAMP", "TIMESTAMP"},
            {"VARBINARY", "VARBINARY(64000)"}, {"BINARY", "VARBINARY(64000)"}};
        for (String[] t : cv) CONVERT.put("SQL_" + t[0], t[1]);
    }

    /** The comma list of names for DatabaseMetaData. */
    static String names(Map<String, String[]> m) {
        List<String> out = new ArrayList<>();
        for (String k : m.keySet()) if (!UNLISTED.contains(k)) out.add(k);
        if (m == TIMEDATE) { out.add("TIMESTAMPADD"); out.add("TIMESTAMPDIFF"); }   // #689
        return String.join(",", out);
    }

    /** Translate every escape of the text. Text without '{' comes back as the same object. */
    static String translate(String sql) throws SQLException {
        if (sql == null || sql.indexOf('{') < 0) return sql;
        StringBuilder out = new StringBuilder(sql.length());
        int n = sql.length();
        int i = 0;
        while (i < n) {
            int j = skip(sql, i);
            if (j != i) { out.append(sql, i, j); i = j; continue; }
            char ch = sql.charAt(i);
            if (ch == '{') {
                int close = matchBrace(sql, i);
                out.append(escape(translate(sql.substring(i + 1, close))));
                i = close + 1;
            } else {
                out.append(ch);
                i++;
            }
        }
        return out.toString();
    }

    /**
     * The index after a literal, identifier or comment that starts at i, or
     * i when none starts there. An open one throws, because a guess is unsafe.
     */
    private static int skip(String s, int i) throws SQLException {
        int n = s.length();
        char ch = s.charAt(i);
        if (ch == '\'' || ch == '"') {
            int k = i + 1;
            while (true) {
                if (k >= n) throw new SQLException(ch == '\'' ? "unterminated string literal in SQL text"
                        : "unterminated quoted identifier in SQL text", "42601");
                if (s.charAt(k) == ch) {
                    k++;
                    if (k < n && s.charAt(k) == ch) { k++; continue; }
                    return k;
                }
                k++;
            }
        }
        if (ch == '-' && i + 1 < n && s.charAt(i + 1) == '-') {
            // A CR or a LF ends the comment, as on the server (5.1 rule 9).
            return biz.smartassociates.smartwire.jdbc.proto.SqlLexer.lineCommentEnd(s, i);
        }
        if (ch == '/' && i + 1 < n && s.charAt(i + 1) == '*') {
            int k = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.skipBlockComment(s, i);
            if (k < 0) throw new SQLException("unterminated block comment in SQL text", "42601");
            return k;
        }
        return i;
    }

    /** The index of the '}' that closes the '{' at open. */
    private static int matchBrace(String s, int open) throws SQLException {
        int depth = 0;
        int i = open;
        while (i < s.length()) {
            int j = skip(s, i);
            if (j != i) { i = j; continue; }
            char ch = s.charAt(i);
            if (ch == '{') depth++;
            else if (ch == '}' && --depth == 0) return i;
            i++;
        }
        throw new SQLException("unterminated JDBC escape (a '{' has no '}') in SQL text", "42601");
    }

    /** Translate the body of one escape (the text between the braces; inner escapes already done). */
    private static String escape(String body) throws SQLException {
        String b = body.trim();
        int k = 0;
        while (k < b.length() && (Character.isLetter(b.charAt(k)) || b.charAt(k) == '?')) k++;
        String kw = b.substring(0, k).toLowerCase(Locale.ROOT);
        String rest = b.substring(k).trim();
        switch (kw) {
            case "fn": return function(rest);
            case "d": return "DATE " + rest;
            case "t": return "TIME " + rest;
            case "ts": return "TIMESTAMP " + rest;
            case "oj": return rest;
            case "escape": return "ESCAPE " + rest;
            case "limit": return "LIMIT " + rest;
            case "call": return "CALL " + rest;
            default:
                // A '{' outside quotes is never valid NPS SQL, so an unknown
                // escape fails here with its text, not later with a parse error.
                throw new SQLException("unsupported JDBC escape {" + body + "}"
                    + (b.startsWith("?") ? ": use Connection.prepareCall for {? = call ...}" : ""), "42601");
        }
    }

    /** {fn name(args)}: a mapped name gets the NPS form; any other name goes as written. */
    private static String function(String text) throws SQLException {
        int p = text.indexOf('(');
        String name = (p < 0 ? text : text.substring(0, p)).trim();
        List<String> args = new ArrayList<>();
        if (p >= 0) {
            String t = text.trim();
            if (!t.endsWith(")")) throw new SQLException("malformed {fn " + text + "}", "42601");
            args = splitArgs(t.substring(t.indexOf('(') + 1, t.length() - 1));
        }
        String key = name.toUpperCase(Locale.ROOT);
        if (key.equals("TIMESTAMPADD") || key.equals("TIMESTAMPDIFF") || key.equals("CONVERT"))
            return special(key, args);
        String[] forms = NUMERIC.get(key);
        if (forms == null) forms = STRING.get(key);
        if (forms == null) forms = TIMEDATE.get(key);
        if (forms == null) forms = SYSTEM.get(key);
        if (forms == null) return p < 0 ? name : text.trim();
        String form = args.size() < forms.length ? forms[args.size()] : null;
        if (form == null)
            throw new SQLException("{fn " + name + "} with " + args.size() + " argument(s) is not supported", "42601");
        // #689: an argument that a form repeats must not hold a '?' marker:
        // the markers bind in text order, so the repeat would shift every
        // later bound value.
        for (int d = 1; d <= args.size(); d++)
            if (form.indexOf("$" + d) != form.lastIndexOf("$" + d) && args.get(d - 1).indexOf('?') >= 0)
                throw new SQLException("{fn " + name + "}: argument " + d + " must be a literal or a column, not a '?' marker", "42601");
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < form.length(); i++) {
            char c = form.charAt(i);
            if (c == '$' && i + 1 < form.length() && Character.isDigit(form.charAt(i + 1))) {
                out.append(args.get(form.charAt(++i) - '1'));
            } else out.append(c);
        }
        return out.toString();
    }

    /**
     * #689: TIMESTAMPADD(interval, count, ts), TIMESTAMPDIFF(interval, ts1, ts2)
     * and CONVERT(value, type). The first or last argument is a JDBC keyword
     * (SQL_TSI_DAY, SQL_INTEGER), never a value. Each form was run live on
     * NPS 7.2 and 11.2; the argument order stays the text order (#510).
     */
    private static String special(String key, List<String> args) throws SQLException {
        if (args.size() != (key.equals("CONVERT") ? 2 : 3))
            throw new SQLException("{fn " + key + "} with " + args.size() + " argument(s) is not supported", "42601");
        if (key.equals("CONVERT")) {
            String type = CONVERT.get(args.get(1).trim().toUpperCase(Locale.ROOT));
            if (type == null) throw new SQLException("{fn CONVERT}: type " + args.get(1) + " is not supported", "42601");
            return "CAST(" + args.get(0) + " AS " + type + ")";
        }
        String unit = args.get(0).trim().toUpperCase(Locale.ROOT);
        if (!TSI.containsKey(unit))
            throw new SQLException("{fn " + key + "}: interval " + args.get(0) + " is not supported", "42601");
        if (key.equals("TIMESTAMPADD"))
            return "(" + args.get(2) + " + (" + args.get(1) + ") * INTERVAL '" + TSI.get(unit) + "')";
        // TIMESTAMPDIFF: whole units from ts1 to ts2, truncated toward zero.
        // -(f(ts1) - f(ts2)) keeps ts1 before ts2 in the text.
        Integer secs = TSI_SECONDS.get(unit);
        if (secs != null)
            return "CAST(-(EXTRACT(EPOCH FROM " + args.get(1) + ") - EXTRACT(EPOCH FROM " + args.get(2) + ")) / " + secs + " AS BIGINT)";
        int months = unit.equals("SQL_TSI_YEAR") ? 12 : unit.equals("SQL_TSI_QUARTER") ? 3 : 1;
        return "CAST(TRUNC(-MONTHS_BETWEEN(" + args.get(1) + ", " + args.get(2) + ")" + (months == 1 ? "" : " / " + months) + ") AS BIGINT)";
    }

    /** Split at top-level commas (outside parentheses, literals and comments). */
    private static List<String> splitArgs(String s) throws SQLException {
        List<String> out = new ArrayList<>();
        if (s.trim().isEmpty()) return out;
        int depth = 0, start = 0, i = 0;
        while (i < s.length()) {
            int j = skip(s, i);
            if (j != i) { i = j; continue; }
            char ch = s.charAt(i);
            if (ch == '(') depth++;
            else if (ch == ')') depth--;
            else if (ch == ',' && depth == 0) { out.add(s.substring(start, i).trim()); start = i + 1; }
            i++;
        }
        out.add(s.substring(start).trim());
        return out;
    }
}
