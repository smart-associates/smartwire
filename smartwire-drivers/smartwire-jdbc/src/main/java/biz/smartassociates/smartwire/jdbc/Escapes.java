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
        fn(STRING, "LOCATE", null, null, "POSITION($1 IN $2)");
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

    /** The comma list of names for DatabaseMetaData. */
    static String names(Map<String, String[]> m) { return String.join(",", m.keySet()); }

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
            int k = i;
            while (k < n && s.charAt(k) != '\n') k++;
            return k;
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
        String[] forms = NUMERIC.get(key);
        if (forms == null) forms = STRING.get(key);
        if (forms == null) forms = TIMEDATE.get(key);
        if (forms == null) forms = SYSTEM.get(key);
        if (forms == null) return p < 0 ? name : text.trim();
        String form = args.size() < forms.length ? forms[args.size()] : null;
        if (form == null)
            throw new SQLException("{fn " + name + "} with " + args.size() + " argument(s) is not supported", "42601");
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < form.length(); i++) {
            char c = form.charAt(i);
            if (c == '$' && i + 1 < form.length() && Character.isDigit(form.charAt(i + 1))) {
                out.append(args.get(form.charAt(++i) - '1'));
            } else out.append(c);
        }
        return out.toString();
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
