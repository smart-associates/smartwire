package biz.smartassociates.smartwire.jdbc.proto;

/**
 * #185: the block-comment rule of the NPS SQL lexer, shared by every client
 * lexer of the driver (placeholders, MaxRows, the COMMIT and ROLLBACK check,
 * the REMOTESOURCE rewrite). They must agree with the server about what is
 * a comment, or a bound value can land inside one.
 *
 * <p>NPS nests block comments, as PostgreSQL does. Measured live on NPS 7.2
 * and NPS 11.2: {@code /* a /* b *}{@code / *}{@code / SELECT 6} returns 6,
 * and {@code /* a /* b *}{@code / SELECT 7 *}{@code /} has no statement.
 * Quotes and line comments inside a block comment are not special.
 */
public final class SqlLexer {
    private SqlLexer() { }

    /**
     * The index after the block comment that opens at {@code i} (the
     * {@code /*} is at {@code i}), with nesting; -1 when it is not closed.
     */
    private static final String[] TX = {"BEGIN", "COMMIT", "ROLLBACK", "END", "ABORT", "START"};

    /**
     * #188: the first transaction-control keyword (BEGIN, COMMIT, ROLLBACK,
     * END, ABORT, START) that starts a statement of the SQL text, or null.
     * Statements split at a top-level ';' outside quotes and comments. A
     * procedure body (BEGIN_PROC) has ';' of its own, so only its first
     * statement counts.
     */
    public static String txControl(String sql) {
        java.util.List<String> all = txControls(sql, true);
        return all.isEmpty() ? null : all.get(0);
    }

    /**
     * #249: every transaction-control keyword that starts a statement of
     * the SQL text, in order (the same rules as {@link #txControl}). The
     * driver needs all of them to know whether a ROLLBACK tag of the server
     * answers a COMMIT or END of the text, or a ROLLBACK the text asked for.
     */
    public static java.util.List<String> txControls(String sql) { return txControls(sql, false); }

    private static java.util.List<String> txControls(String sql, boolean firstOnly) {
        java.util.List<String> out = new java.util.ArrayList<>();
        if (sql == null) return out;
        boolean proc = sql.toUpperCase(java.util.Locale.ROOT).contains("BEGIN_PROC");
        int n = sql.length(), i = 0;
        boolean start = true;
        while (i < n) {
            char c = sql.charAt(i);
            if (Character.isWhitespace(c)) { i++; continue; }
            if (c == '-' && i + 1 < n && sql.charAt(i + 1) == '-') {
                int e = sql.indexOf('\n', i);
                i = e < 0 ? n : e + 1;
                continue;
            }
            if (c == '/' && i + 1 < n && sql.charAt(i + 1) == '*') {
                int e = skipBlockComment(sql, i);
                if (e < 0) return out;   // unterminated: the server refuses the text
                i = e;
                continue;
            }
            if (start) {
                String found = null;
                for (String k : TX) {
                    int m = k.length();
                    if (sql.regionMatches(true, i, k, 0, m)
                            && (i + m == n || !(Character.isLetterOrDigit(sql.charAt(i + m)) || sql.charAt(i + m) == '_'))) {
                        found = k; break;
                    }
                }
                if (found != null) {
                    out.add(found);
                    if (firstOnly || proc) return out;
                } else if (proc) return out;
                start = false;
            }
            if (c == '\'' || c == '"') {
                int j = i + 1;
                while (j < n) {
                    if (sql.charAt(j) == c) { if (j + 1 < n && sql.charAt(j + 1) == c) { j += 2; continue; } break; }
                    j++;
                }
                i = j + 1;
            } else if (c == ';') { start = true; i++; }
            else i++;
        }
        return out;
    }

    public static int skipBlockComment(String s, int i) {
        int n = s.length(), depth = 0;
        while (i < n) {
            if (s.charAt(i) == '/' && i + 1 < n && s.charAt(i + 1) == '*') { depth++; i += 2; }
            else if (s.charAt(i) == '*' && i + 1 < n && s.charAt(i + 1) == '/') {
                depth--; i += 2;
                if (depth == 0) return i;
            } else i++;
        }
        return -1;
    }
}
