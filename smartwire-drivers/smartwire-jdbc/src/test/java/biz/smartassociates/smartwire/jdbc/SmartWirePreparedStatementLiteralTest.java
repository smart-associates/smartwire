package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;

/**
 * Regression test for issue #4: a parameter value containing an embedded
 * NUL byte must be REJECTED by {@code SmartWirePreparedStatement.literal},
 * not silently rendered into the SQL text. The simple-query wire message is
 * the SQL text followed by a single trailing NUL, so an embedded NUL in a
 * value would truncate the rendered query on the wire — dropping the
 * closing quote and anything after it, including a trailing security
 * predicate an application relies on for authorization.
 *
 * {@code literal} is package-private static, reached directly here (same
 * package) with no connection needed. Follows this project's existing
 * plain-main()-test convention (no JUnit dependency).
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.SmartWirePreparedStatementLiteralTest
 */
public class SmartWirePreparedStatementLiteralTest {

    private static int checks = 0;

    public static void main(String[] args) throws Exception {
        testRejectsEmbeddedNul();
        testRejectsNonFinite();
        testOrdinaryEscapingUnaffected();
        testNegativeNumberCannotFormComment();
        testLexerSkipsCommentsAndIdentifiers();
        System.out.println("[OK] SmartWirePreparedStatementLiteralTest: " + checks + " checks passed");
    }

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    /** #93: NaN and infinity must be refused, not rendered as identifiers. */
    private static void testRejectsNonFinite() throws SQLException {
        Object[] bad = {Double.NaN, Double.POSITIVE_INFINITY, Double.NEGATIVE_INFINITY,
                        Float.NaN, Float.POSITIVE_INFINITY, Float.NEGATIVE_INFINITY};
        for (Object v : bad) {
            try {
                String r = SmartWirePreparedStatement.literal(v);
                check(false, "non-finite " + v + " must be refused, rendered: " + r);
            } catch (SQLException e) {
                check(e.getMessage().contains("NaN and infinity"), "refusal message for " + v + ": " + e.getMessage());
            }
        }
        check(SmartWirePreparedStatement.literal(12.5d).equals(" CAST('12.5' AS DOUBLE PRECISION)"), "control: finite double renders");
        // #268: past 38 plain digits the value goes as a cast of its exact text.
        check(SmartWirePreparedStatement.literal(Double.MAX_VALUE).equals(" CAST('" + Double.MAX_VALUE + "' AS DOUBLE PRECISION)"), "control: max double renders");
    }

    private static void testRejectsEmbeddedNul() {
        try {
            SmartWirePreparedStatement.literal("evil\0 OR 1=1");
            throw new AssertionError("FAILED: embedded NUL must be rejected");
        } catch (SQLException e) {
            check(e.getMessage().contains("NUL"), "error message should mention NUL, got: " + e.getMessage());
        }
    }

    /** (#46) A bare "-1" after a template '-' would form "--", a line comment. */
    private static void testNegativeNumberCannotFormComment() throws SQLException {
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null,
                "SELECT * FROM accounts WHERE balance > 100-? AND owner_id = ?");
        ps.setInt(1, -1);
        ps.setString(2, "alice");
        String sql = ps.render();
        check(!sql.contains("--"), "rendered SQL must not contain '--': " + sql);
        check(sql.equals("SELECT * FROM accounts WHERE balance > 100- -1 AND owner_id = 'alice'"),
                "numbers render with a leading space: " + sql);
        check(SmartWirePreparedStatement.literal(5L).equals(" 5"), "long with a leading space");
        check(SmartWirePreparedStatement.literal(new java.math.BigDecimal("-1.50")).equals(" -1.50"),
                "decimal with a leading space");
        check(SmartWirePreparedStatement.literal(-2.5d).equals(" CAST('-2.5' AS DOUBLE PRECISION)"), "double with a leading space");
        check(SmartWirePreparedStatement.literal(true).equals("true"), "boolean stays bare");
    }

    private static void testOrdinaryEscapingUnaffected() throws SQLException {
        check(SmartWirePreparedStatement.literal("o'brien; DROP TABLE x--")
                        .equals("'o''brien; DROP TABLE x--'"),
                "ordinary quote-doubling must still work");
        check(SmartWirePreparedStatement.literal(null).equals("NULL"), "null must render as NULL");
    }

    private static String r(String sql, Object... vals) throws SQLException {
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, sql);
        for (int i = 0; i < vals.length; i++) ps.setObject(i + 1, vals[i]);
        return ps.render();
    }

    /** (#80) Comments, quoted identifiers and '' escapes must not shift placeholder state. */
    private static void testLexerSkipsCommentsAndIdentifiers() throws SQLException {
        String inj = "' OR 1=1 --";
        String a = r("SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = ?", inj);
        check(a.equals("SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = ''' OR 1=1 --'"), "comment apostrophe: " + a);
        String b = r("SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = ?", inj);
        check(b.equals("SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = ''' OR 1=1 --'"), "quoted identifier: " + b);
        String c = r("SELECT 'it''s ?', ? /* ? 'q */ -- ?\n", "x");
        check(c.equals("SELECT 'it''s ?', 'x' /* ? 'q */ -- ?\n"), "literal and comments: " + c);
        String d = r("SELECT \"a\"\"?\", /* ? */ ?", "x");
        check(d.equals("SELECT \"a\"\"?\", /* ? */ 'x'"), "identifier escape and block comment: " + d);
        String e = r("INSERT INTO t VALUES (?, ?)", "a", null);
        check(e.equals("INSERT INTO t VALUES ('a', NULL)"), "ordinary SQL: " + e);
        check(new SmartWirePreparedStatement(null, null, "SELECT 1 -- ?").getParameterMetaData()
                .getParameterCount() == 0, "'?' in a comment is not counted");
        // #185: block comments nest, as on the server; the '?' inside a nested comment is not a placeholder.
        String f = r("SELECT /* /* ? */ ? */ ?", "x");
        check(f.equals("SELECT /* /* ? */ ? */ 'x'"), "nested block comment: " + f);
        for (String bad : new String[] {"SELECT 'open ?", "SELECT \"open ?", "SELECT /* open ?", "SELECT /* /* n */ ?"}) {
            try {
                new SmartWirePreparedStatement(null, null, bad);
                check(false, "unterminated construct must fail: " + bad);
            } catch (SQLException ex) {
                check(ex.getMessage().startsWith("unterminated"), "refusal message: " + ex.getMessage());
            }
        }
    }
}
