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
