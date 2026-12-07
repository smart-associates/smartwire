package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.RemoteSource;
import biz.smartassociates.smartwire.jdbc.proto.SqlLexer;

import java.sql.*;
import java.util.ArrayList;
import java.util.List;

/**
 * Offline checks for #185: NPS nests block comments (measured live on NPS
 * 7.2 and NPS 11.2: "/* a /* b *&#47; *&#47; SELECT 6" returns 6, and
 * "/* a /* b *&#47; SELECT 7 *&#47;" has no statement). Every client lexer
 * (placeholders, MaxRows, the COMMIT and ROLLBACK keyword check and the
 * REMOTESOURCE rewrite) follows the same rule. The live proof is StatementE2E.
 */
public class NestedComment185Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. The shared lexer.
        expect("skip: flat comment", SqlLexer.skipBlockComment("/* a */ X", 0) == 7, "");
        expect("skip: nested, closed twice", SqlLexer.skipBlockComment("/* a /* b */ */ X", 0) == 15, "");
        expect("skip: nested, closed once is unterminated", SqlLexer.skipBlockComment("/* a /* b */ X", 0) == -1, "");
        expect("skip: '/*/' opens only once", SqlLexer.skipBlockComment("/*/ x */ Y", 0) == 8, "");
        expect("skip: quotes inside a comment are not special", SqlLexer.skipBlockComment("/* it's */ X", 0) == 10, "");

        // 2. Placeholders: nested comments are accepted, and a '?' inside one is not a placeholder.
        expect("placeholders: '/* a /* b */ */ SELECT ?' has 1", placeholders("/* a /* b */ */ SELECT ?").equals(List.of(23)), placeholders("/* a /* b */ */ SELECT ?").toString());
        expect("placeholders: '/* a /* ? */ ? */ SELECT ?' has only the last",
            placeholders("/* a /* ? */ ? */ SELECT ?").equals(List.of(25)), placeholders("/* a /* ? */ ? */ SELECT ?").toString());
        expect("placeholders: '/* a /* b */ SELECT ? */' has none", placeholders("/* a /* b */ SELECT ? */").isEmpty(), "");
        try { placeholders("/* a /* b */ SELECT ?"); fail("unterminated nested comment did not throw"); }
        catch (SQLException e) {
            expect("placeholders: unterminated nested comment throws 42601", "42601".equals(e.getSQLState()), e.getSQLState());
            expect("placeholders: the message says unterminated", e.getMessage().contains("unterminated block comment"), e.getMessage());
        }
        // The value of a placeholder after a nested comment is rendered, the '?' in the comment is not.
        FakeWire w = new FakeWire();
        w.select("A", "5").Z();
        try (PreparedStatement ps = w.connection().prepareStatement("/* x /* ? */ ? */ SELECT ?")) {
            ps.setInt(1, 5);
            ps.executeQuery().close();
            expect("prepared: the comment stays, the value goes after it",
                w.queries().equals(List.of("/* x /* ? */ ? */ SELECT  5")), w.queries().toString());
        }

        // 3. MaxRows.
        expect("maxRows: a SELECT after a nested comment gets the LIMIT",
            MaxRows.apply("/* a /* b */ */ SELECT 6", 5).equals("/* a /* b */ */ SELECT 6\nLIMIT 5"), MaxRows.apply("/* a /* b */ */ SELECT 6", 5));
        expect("maxRows: a SELECT inside a nested comment is no statement",
            MaxRows.apply("/* a /* b */ SELECT 7 */", 5).equals("/* a /* b */ SELECT 7 */"), MaxRows.apply("/* a /* b */ SELECT 7 */", 5));
        expect("maxRows: a LIMIT inside a nested comment does not count",
            MaxRows.apply("SELECT a FROM t /* x /* y */ LIMIT 1 */", 3).equals("SELECT a FROM t /* x /* y */ LIMIT 1 */\nLIMIT 3"),
            MaxRows.apply("SELECT a FROM t /* x /* y */ LIMIT 1 */", 3));
        expect("maxRows: an unterminated nested comment leaves the SQL unchanged",
            MaxRows.apply("/* a /* b */ SELECT 7", 5).equals("/* a /* b */ SELECT 7"), MaxRows.apply("/* a /* b */ SELECT 7", 5));

        // 4. The COMMIT and ROLLBACK keyword check (#140).
        expect("isCommit: after a nested comment", SmartWireConnection.isCommit("/* a /* b */ */ COMMIT"), "");
        expect("isCommit: inside a nested comment is not a COMMIT", !SmartWireConnection.isCommit("/* a /* b */ COMMIT */ SELECT 1"), "");
        expect("isRollback: inside a nested comment is not a ROLLBACK", !SmartWireConnection.isRollback("/* a /* b */ ROLLBACK */ SELECT 1"), "");
        expect("isRollback: after a nested comment", SmartWireConnection.isRollback("/* /* */ */ ROLLBACK"), "");

        // 5. The REMOTESOURCE rewrite: a value inside a nested comment is not changed, the real one is.
        String rs = "INSERT INTO t SELECT * FROM EXTERNAL '/x' /* a /* b */ REMOTESOURCE 'jdbc' */ USING (REMOTESOURCE 'jdbc')";
        String want = "INSERT INTO t SELECT * FROM EXTERNAL '/x' /* a /* b */ REMOTESOURCE 'jdbc' */ USING (REMOTESOURCE 'odbc')";
        expect("remotesource: only the value outside the nested comment changes", want.equals(RemoteSource.rewrite(rs)), RemoteSource.rewrite(rs));
        System.out.println("NestedComment185Test: " + checks + " checks passed");
    }

    static List<Integer> placeholders(String sql) throws SQLException {
        List<Integer> at = new ArrayList<>();
        SmartWirePreparedStatement.scanPlaceholders(sql, at::add);
        return at;
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
