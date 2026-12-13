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
     * Statements split at a top-level ';' outside quotes and comments. The
     * body of a procedure (BEGIN_PROC ... END_PROC after CREATE [OR REPLACE]
     * PROCEDURE) has ';' of its own and is skipped.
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

    private static boolean wordChar(char c) { return Character.isLetterOrDigit(c) || c == '_' || c == '$'; }

    private static java.util.List<String> txControls(String sql, boolean firstOnly) {
        java.util.List<String> out = new java.util.ArrayList<>();
        if (sql == null) return out;
        int n = sql.length(), i = 0;
        // The first words of the current statement, to know a CREATE [OR REPLACE] PROCEDURE.
        java.util.List<String> words = new java.util.ArrayList<>(4);
        while (i < n) {
            char c = sql.charAt(i);
            if (Character.isWhitespace(c)) { i++; continue; }
            if (c == '-' && i + 1 < n && sql.charAt(i + 1) == '-') {
                i = lineCommentEnd(sql, i);   // a CR ends the comment too (5.1 rule 9)
                continue;
            }
            if (c == '/' && i + 1 < n && sql.charAt(i + 1) == '*') {
                int e = skipBlockComment(sql, i);
                if (e < 0) return out;   // unterminated: the server refuses the text
                i = e;
                continue;
            }
            if (c == '\'' || c == '"') {
                int j = i + 1;
                while (j < n) {
                    if (sql.charAt(j) == c) { if (j + 1 < n && sql.charAt(j + 1) == c) { j += 2; continue; } break; }
                    j++;
                }
                i = j + 1;
                words.add("");   // a token that is not a keyword
                continue;
            }
            if (c == ';') { words.clear(); i++; continue; }
            if (!wordChar(c)) { words.add(""); i++; continue; }
            int j = i;
            while (j < n && wordChar(sql.charAt(j))) j++;
            String w = sql.substring(i, j).toUpperCase(java.util.Locale.ROOT);
            i = j;
            if (words.isEmpty()) {
                for (String k : TX) {
                    if (k.equals(w)) {
                        out.add(k);
                        if (firstOnly) return out;
                        break;
                    }
                }
            }
            // S1 (review of #278): BEGIN_PROC opens a body only as a top-level
            // word of a CREATE [OR REPLACE] PROCEDURE statement. In an
            // identifier, a literal or a comment it is not special: before,
            // "begin_proc_ts" or "-- BEGIN_PROC" hid the statements after it.
            if (w.equals("BEGIN_PROC") && isCreateProcedure(words)) {
                int e = indexOfWord(sql, "END_PROC", i);
                i = e < 0 ? n : e + "END_PROC".length();
            }
            if (words.size() < 4) words.add(w);
        }
        return out;
    }

    /**
     * #478: the statements of the SQL text that set or reset DATESTYLE
     * (SET [SESSION] DATESTYLE TO|= v, RESET DATESTYLE), each as the value
     * text: the words and literals after TO or '=', joined by ',' and upper
     * case; "" for RESET. Same split rules as txControls: quotes, comments
     * and procedure bodies are not statements.
     */
    public static java.util.List<String> dateStyleSets(String sql) {
        java.util.List<String> out = new java.util.ArrayList<>();
        if (sql == null) return out;
        int n = sql.length(), i = 0;
        java.util.List<String> words = new java.util.ArrayList<>();
        while (i <= n) {
            char c = i < n ? sql.charAt(i) : ';';
            if (Character.isWhitespace(c)) { i++; continue; }
            if (c == '-' && i + 1 < n && sql.charAt(i + 1) == '-') { i = lineCommentEnd(sql, i); continue; }   // CR or LF ends it
            if (c == '/' && i + 1 < n && sql.charAt(i + 1) == '*') { int e = skipBlockComment(sql, i); if (e < 0) break; i = e; continue; }
            if (c == '\'' || c == '"') {
                int j = i + 1;
                StringBuilder lit = new StringBuilder();
                while (j < n) {
                    if (sql.charAt(j) == c) { if (j + 1 < n && sql.charAt(j + 1) == c) { lit.append(c); j += 2; continue; } break; }
                    lit.append(sql.charAt(j++));
                }
                words.add(lit.toString().toUpperCase(java.util.Locale.ROOT));
                i = j + 1;
                continue;
            }
            if (c == ';') { dateStyle(words, out); words.clear(); i++; continue; }
            if (!wordChar(c)) { words.add(String.valueOf(c)); i++; continue; }
            int j = i;
            while (j < n && wordChar(sql.charAt(j))) j++;
            String w = sql.substring(i, j).toUpperCase(java.util.Locale.ROOT);
            i = j;
            if (w.equals("BEGIN_PROC") && isCreateProcedure(words)) {
                int e = indexOfWord(sql, "END_PROC", i);
                i = e < 0 ? n : e + "END_PROC".length();
            }
            if (words.size() < 64) words.add(w);
        }
        return out;
    }

    private static void dateStyle(java.util.List<String> w, java.util.List<String> out) {
        if (w.size() >= 2 && w.get(0).equals("RESET") && w.get(1).equals("DATESTYLE")) { out.add(""); return; }
        if (w.isEmpty() || !w.get(0).equals("SET")) return;
        int k = 1;
        if (k < w.size() && (w.get(k).equals("SESSION") || w.get(k).equals("LOCAL"))) k++;
        if (k >= w.size() || !w.get(k).equals("DATESTYLE")) return;
        k++;
        if (k < w.size() && (w.get(k).equals("TO") || w.get(k).equals("="))) k++;
        StringBuilder v = new StringBuilder();
        for (; k < w.size(); k++) {
            String t = w.get(k).trim();
            if (t.equals(",") || t.isEmpty()) continue;
            for (String part : t.split("\\s*,\\s*")) { if (v.length() > 0) v.append(','); v.append(part.trim()); }
        }
        out.add(v.toString());
    }

    /** The statement starts CREATE PROCEDURE or CREATE OR REPLACE PROCEDURE. */
    private static boolean isCreateProcedure(java.util.List<String> w) {
        if (w.size() >= 2 && w.get(0).equals("CREATE") && w.get(1).equals("PROCEDURE")) return true;
        return w.size() >= 4 && w.get(0).equals("CREATE") && w.get(1).equals("OR") && w.get(2).equals("REPLACE")
            && w.get(3).equals("PROCEDURE");
    }

    /** The index of {@code word} (no case) as a whole word at or after {@code from}, or -1. */
    private static int indexOfWord(String s, String word, int from) {
        int m = word.length();
        for (int k = from; k + m <= s.length(); k++) {
            if (s.regionMatches(true, k, word, 0, m)
                    && (k == 0 || !wordChar(s.charAt(k - 1)))
                    && (k + m == s.length() || !wordChar(s.charAt(k + m)))) return k;
        }
        return -1;
    }

    /**
     * The index of the first CR or LF at or after {@code i}, or the length of
     * the text: the end of a {@code --} comment that starts at {@code i}.
     * NPS ends a {@code --} comment at a bare CR too (live on NPS 7.2 and NPS
     * 11.2: {@code SELECT 1 AS a --x} CR {@code , 2 AS b} returns two
     * columns). A scanner that waits for LF alone reads SQL code as comment:
     * a bound value can then land outside a literal (CATALOG-AND-LOAD.md 5.1
     * rule 9). Every scanner of the driver uses this one rule.
     */
    public static int lineCommentEnd(String s, int i) {
        int n = s.length();
        while (i < n) {
            char c = s.charAt(i);
            if (c == '\n' || c == '\r') return i;
            i++;
        }
        return n;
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
