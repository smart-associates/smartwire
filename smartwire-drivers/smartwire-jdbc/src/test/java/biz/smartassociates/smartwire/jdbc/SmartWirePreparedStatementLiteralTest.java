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
        testOrdinaryEscapingUnaffected();
        System.out.println("[OK] SmartWirePreparedStatementLiteralTest: " + checks + " checks passed");
    }

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    private static void testRejectsEmbeddedNul() {
        try {
            SmartWirePreparedStatement.literal("evil\0 OR 1=1");
            throw new AssertionError("FAILED: embedded NUL must be rejected");
        } catch (SQLException e) {
            check(e.getMessage().contains("NUL"), "error message should mention NUL, got: " + e.getMessage());
        }
    }

    private static void testOrdinaryEscapingUnaffected() throws SQLException {
        check(SmartWirePreparedStatement.literal("o'brien; DROP TABLE x--")
                        .equals("'o''brien; DROP TABLE x--'"),
                "ordinary quote-doubling must still work");
        check(SmartWirePreparedStatement.literal(null).equals("NULL"), "null must render as NULL");
    }
}
