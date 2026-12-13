package biz.smartassociates.smartwire.jdbc.proto;

/**
 * (#107) The driver announces client type 2 (ODBC), so that a Kerberos user
 * gets the sendauth exchange with a verified AP-REP. NPS 7.2 and 11.2 then
 * refuse the external-table option {@code REMOTESOURCE 'jdbc'} ("Remotesource
 * option of external table was not defined to load/unload using a odbc/oledb
 * client"). This class rewrites the option value {@code jdbc} or
 * {@code dotnet} to {@code odbc}, as the Python driver does. The data-channel
 * protocol is the same for every value.
 *
 * <p>Only the option itself changes. The scanner skips string literals,
 * quoted identifiers and comments, needs the keyword as a word of its own,
 * and touches only a statement that contains the word EXTERNAL. The value
 * keeps its form: quoted stays quoted, bare stays bare.
 */
public final class RemoteSource {
    private RemoteSource() {}

    private static final String[] FROM = {"jdbc", "dotnet"};
    private static final String TO = "odbc";

    /** The SQL with each REMOTESOURCE jdbc/dotnet value set to odbc. */
    public static String rewrite(String sql) {
        if (sql == null || !containsWord(sql, "external") || !containsWord(sql, "remotesource")) return sql;
        StringBuilder out = null;
        int copied = 0, i = 0, n = sql.length();
        while (i < n) {
            char c = sql.charAt(i);
            if (c == '\'' || c == '"') { i = skipQuoted(sql, i, c); continue; }
            if (c == '-' && i + 1 < n && sql.charAt(i + 1) == '-') { i = skipLine(sql, i); continue; }
            if (c == '/' && i + 1 < n && sql.charAt(i + 1) == '*') { i = skipBlock(sql, i); continue; }
            if (isIdent(c)) {
                int end = i;
                while (end < n && isIdent(sql.charAt(end))) end++;
                boolean wordStart = i == 0 || !isIdentOrDot(sql.charAt(i - 1));
                if (wordStart && end - i == 12 && sql.regionMatches(true, i, "remotesource", 0, 12)
                        && (end >= n || sql.charAt(end) != '.')) {
                    int[] v = value(sql, end);
                    if (v != null) {
                        if (out == null) out = new StringBuilder(n);
                        out.append(sql, copied, v[0]).append(TO);
                        copied = v[1];
                        i = v[2];
                        continue;
                    }
                }
                i = end;
                continue;
            }
            i++;
        }
        if (out == null) return sql;
        return out.append(sql, copied, n).toString();
    }

    /** {start, end, next} of a jdbc/dotnet value after the keyword, else null. */
    private static int[] value(String s, int p) {
        int n = s.length(), q = p;
        while (q < n && Character.isWhitespace(s.charAt(q))) q++;
        if (q >= n) return null;
        boolean quoted = s.charAt(q) == '\'';
        if (!quoted && q == p) return null;          // a bare value needs white space first
        int start = quoted ? q + 1 : q;
        for (String f : FROM) {
            int end = start + f.length();
            if (end > n || !s.regionMatches(true, start, f, 0, f.length())) continue;
            if (quoted) {
                if (end < n && s.charAt(end) == '\'') return new int[]{start, end, end + 1};
            } else if (end >= n || !(isIdentOrDot(s.charAt(end)) || s.charAt(end) == '\'' || s.charAt(end) == '-')) {
                return new int[]{start, end, end};
            }
        }
        return null;
    }

    private static boolean containsWord(String s, String w) {
        int n = s.length(), k = w.length();
        for (int i = 0; i + k <= n; i++)
            if (s.regionMatches(true, i, w, 0, k)
                    && (i == 0 || !isIdentOrDot(s.charAt(i - 1)))
                    && (i + k == n || !isIdent(s.charAt(i + k))))
                return true;
        return false;
    }

    private static boolean isIdent(char c) { return Character.isLetterOrDigit(c) || c == '_' || c == '$'; }
    private static boolean isIdentOrDot(char c) { return isIdent(c) || c == '.'; }

    private static int skipQuoted(String s, int i, char q) {
        int n = s.length(), j = i + 1;
        while (j < n) {
            if (s.charAt(j) == q) {
                if (j + 1 < n && s.charAt(j + 1) == q) { j += 2; continue; }   // doubled quote
                return j + 1;
            }
            j++;
        }
        return n;
    }

    /** A CR or a LF ends a '--' comment, as on the server (CATALOG-AND-LOAD.md 5.1 rule 9). */
    private static int skipLine(String s, int i) {
        return SqlLexer.lineCommentEnd(s, i);
    }

    /** #185: block comments nest, as on the server. */
    private static int skipBlock(String s, int i) {
        int j = SqlLexer.skipBlockComment(s, i);
        return j < 0 ? s.length() : j;
    }
}
