package biz.smartassociates.smartwire.jdbc;

/**
 * #161: {@link java.sql.Statement#setMaxRows} on the server. When a limit is
 * set and the SQL is one top-level SELECT (or WITH ... SELECT) with no
 * top-level LIMIT, the driver appends {@code LIMIT n}, as the IBM driver
 * does. The server then sends at most n rows. Any other SQL is sent
 * unchanged, and the wire layer stores at most n rows of it.
 *
 * <p>The lexer skips quoted text ('...' and "..."), line comments and block
 * comments (nested, as on the server: #185), and tracks parentheses. It
 * leaves the SQL unchanged when it is not certain: a backslash in quoted
 * text, an unterminated comment, or a
 * top-level word that writes data (INTO, INSERT, UPDATE, ...). It tracks parentheses, so a LIMIT or a ';' inside a subquery,
 * a string or a comment does not count. A trailing ';' stays at the end:
 * the LIMIT goes before it, on a new line, so a trailing line comment
 * cannot swallow it. The driver never sends a cancel for a limit: a cancel
 * would abort an open transaction.
 */
final class MaxRows {
    private MaxRows() { }

    private static final java.util.Set<String> WRITES =
        java.util.Set.of("INTO", "INSERT", "UPDATE", "DELETE", "MERGE", "CREATE", "ALTER", "DROP", "TRUNCATE");

    static String apply(String sql, int max) {
        if (max <= 0 || sql == null) return sql;
        int n = sql.length(), depth = 0, end = n;
        String first = null;
        boolean hasLimit = false;
        for (int i = 0; i < n; ) {
            char c = sql.charAt(i);
            boolean comment = (c == '-' && i + 1 < n && sql.charAt(i + 1) == '-')
                || (c == '/' && i + 1 < n && sql.charAt(i + 1) == '*');
            if (end != n && !comment && !Character.isWhitespace(c)) return sql;   // a second statement after ';'
            if (c == '\'' || c == '"') {                       // quoted text; '' and "" escape
                int j = i + 1;
                while (j < n) {
                    if (sql.charAt(j) == c) { if (j + 1 < n && sql.charAt(j + 1) == c) { j += 2; continue; } break; }
                    j++;
                }
                if (j >= n) return sql;                         // unterminated: leave it to the server
                // A backslash may be an escape: the end of the text is then not certain (review).
                // Only inside this literal (#203 review): a scan to the end of the SQL was quadratic.
                for (int k = i + 1; k < j; k++) if (sql.charAt(k) == '\\') return sql;
                i = j + 1;
            } else if (c == '-' && i + 1 < n && sql.charAt(i + 1) == '-') {
                // A CR or a LF ends the comment, as on the server (5.1 rule 9).
                i = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.lineCommentEnd(sql, i);
            } else if (c == '/' && i + 1 < n && sql.charAt(i + 1) == '*') {
                int j = biz.smartassociates.smartwire.jdbc.proto.SqlLexer.skipBlockComment(sql, i);   // #185: nested
                if (j < 0) return sql;                          // unterminated: leave it to the server
                i = j;
            } else if (c == '(') { depth++; i++; }
            else if (c == ')') { depth--; i++; }
            else if (c == ';') {
                if (depth != 0) return sql;
                if (end == n) end = i;                          // the first top-level ';'
                i++;
            } else if (Character.isLetter(c) || c == '_') {
                int j = i;
                while (j < n && (Character.isLetterOrDigit(sql.charAt(j)) || sql.charAt(j) == '_' || sql.charAt(j) == '$')) j++;
                String w = sql.substring(i, j);
                if (first == null) first = w;
                // OFFSET too: "OFFSET n LIMIT m" is not proven on NPS, so the SQL stays as written.
                if (depth == 0 && (w.equalsIgnoreCase("LIMIT") || w.equalsIgnoreCase("OFFSET"))) hasLimit = true;
                // A statement that writes data is never limited (review): SELECT ... INTO,
                // WITH ... INSERT/UPDATE/DELETE/MERGE. A LIMIT would silently drop rows.
                if (depth == 0 && WRITES.contains(w.toUpperCase(java.util.Locale.ROOT))) return sql;
                i = j;
            } else i++;
        }
        if (depth != 0 || first == null || hasLimit) return sql;
        if (!first.equalsIgnoreCase("SELECT") && !first.equalsIgnoreCase("WITH")) return sql;
        return sql.substring(0, end) + "\nLIMIT " + max + sql.substring(end);
    }
}
