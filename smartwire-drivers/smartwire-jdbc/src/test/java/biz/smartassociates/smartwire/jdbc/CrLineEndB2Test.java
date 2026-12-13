package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.RemoteSource;
import biz.smartassociates.smartwire.jdbc.proto.SqlLexer;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;

/**
 * Batch B2, item 1 (CATALOG-AND-LOAD.md 5.1 rule 9): NPS ends a '--' comment
 * at the first CR or LF. Live on NPS 7.2 and NPS 11.2, 'SELECT 1 AS a --x' CR
 * ', 2 AS b' returns two columns. Every SQL scanner of the driver must use the
 * same rule, or code that the server runs reads as a comment on the client.
 * The worst case is the placeholder scan: "SELECT 1 --'" CR ", '" LF "?"
 * with LF alone put the bound value into SQL code. Each check here fails when
 * its scanner waits for LF alone.
 */
public class CrLineEndB2Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    public static void main(String[] a) throws Exception {
        helper();
        fragmentCheck();
        placeholders();
        injection();
        firstKeyword();
        txControls();
        dateStyle();
        maxRows();
        escapes();
        remoteSource();
        System.out.println("[OK] CrLineEndB2Test: " + checks + " checks passed");
    }

    static void helper() {
        check(SqlLexer.lineCommentEnd("--a\rb", 0) == 3, "lineCommentEnd stops at CR");
        check(SqlLexer.lineCommentEnd("--a\nb", 0) == 3, "lineCommentEnd stops at LF");
        check(SqlLexer.lineCommentEnd("--a", 0) == 3, "lineCommentEnd runs to the end");
    }

    /** (a) The DDL fragment check refuses 'x --c' CR '; DROP TABLE t'. */
    static void fragmentCheck() throws Exception {
        try {
            CatalogQueries.checkFragment("definition", "x --c\r; DROP TABLE t", false);
            check(false, "fragment 'x --c\\r; DROP TABLE t' must be refused");
        } catch (SQLException e) {
            check("0A000".equals(e.getSQLState()) && e.getMessage().contains("';'"),
                "fragment refusal names the ';': " + e.getMessage());
        }
        // A LF still ends it, and a comment with no ';' after it is accepted.
        CatalogQueries.checkFragment("definition", "x --c\r y", false);
        check(true, "fragment 'x --c\\r y' is accepted");
    }

    static List<Integer> marks(String sql) throws SQLException {
        List<Integer> at = new ArrayList<>();
        SmartWirePreparedStatement.scanPlaceholders(sql, at::add);
        return at;
    }

    /** (b) A placeholder after '--c' CR is a placeholder, and it is bound. */
    static void placeholders() throws Exception {
        String sql = "SELECT 1 --c\r, ?";
        check(marks(sql).equals(List.of(sql.indexOf('?'))), "the '?' after '--c\\r' is a placeholder: " + marks(sql));
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, sql);
        ps.setInt(1, 7);
        String r = ps.render();
        check(r.startsWith("SELECT 1 --c\r,") && r.endsWith("7") && r.indexOf('?') < 0, "the value is bound after the CR: " + r.replace("\r", "\\r"));
        // In a comment that a CR does not end yet, '?' is not a placeholder.
        check(marks("SELECT 1 --c ? \n").isEmpty(), "a '?' inside the comment is not a placeholder");
    }

    /**
     * (c) The injection case of the ORCHESTRATOR review: "SELECT 1 --'" CR
     * ", '" LF " ?" with one bound value. The server reads ", '" LF " ?" as
     * an open literal. The driver must see the same open literal and refuse;
     * it must never interpolate the value.
     */
    static void injection() throws Exception {
        String sql = "SELECT 1 --'\r, '\n ?";
        try {
            SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, sql);
            ps.setString(1, "x' OR 1=1 --");
            String r = ps.render();
            check(false, "the injection text must be refused, it rendered: " + r.replace("\r", "\\r").replace("\n", "\\n"));
        } catch (SQLException e) {
            check("42601".equals(e.getSQLState()) && e.getMessage().contains("unterminated string literal"),
                "the open literal after the CR is refused: " + e.getSQLState() + " " + e.getMessage());
        }
    }

    /** The transaction text check: COMMIT after '--c' CR is a COMMIT. */
    static void firstKeyword() {
        check(SmartWireConnection.isCommit("--c\rCOMMIT"), "isCommit sees COMMIT after '--c\\r'");
        check(SmartWireConnection.isRollback("--c\rROLLBACK"), "isRollback sees ROLLBACK after '--c\\r'");
        check(SmartWireConnection.isEnd("-- c\rEND"), "isEnd sees END after '-- c\\r'");
        check(!SmartWireConnection.isCommit("--c COMMIT"), "COMMIT inside a comment is not a COMMIT");
    }

    /** The statement splitter and first keyword of each statement. */
    static void txControls() {
        check(List.of("COMMIT").equals(SqlLexer.txControls("SELECT 1 --c\r; COMMIT")),
            "txControls splits after '--c\\r': " + SqlLexer.txControls("SELECT 1 --c\r; COMMIT"));
        check("BEGIN".equals(SqlLexer.txControl("--c\rBEGIN")), "txControl sees BEGIN after '--c\\r'");
    }

    /** The SET DATESTYLE guard. */
    static void dateStyle() {
        check(List.of("DMY").equals(SqlLexer.dateStyleSets("SELECT 1 --c\r; SET DATESTYLE TO 'DMY'")),
            "the DATESTYLE guard sees SET after '--c\\r': " + SqlLexer.dateStyleSets("SELECT 1 --c\r; SET DATESTYLE TO 'DMY'"));
        check(List.of("DMY").equals(SqlLexer.dateStyleSets("SET --c\rDATESTYLE TO 'DMY'")),
            "the DATESTYLE guard sees 'SET --c\\rDATESTYLE': " + SqlLexer.dateStyleSets("SET --c\rDATESTYLE TO 'DMY'"));
        check(List.of("DMY").equals(SqlLexer.dateStyleSets("SET /* c */ DATESTYLE TO 'DMY'")),
            "the DATESTYLE guard sees 'SET /* c */ DATESTYLE'");
        // QUOTED SET NAME (review of #1126): NPS accepts the parameter name in
        // double quotes, in any case. The guard reads the quoted name by its content.
        for (String sql : new String[]{"SET \"DATESTYLE\" TO 'SQL'", "SET \"datestyle\" TO 'SQL'", "SET SESSION \"DateStyle\" = 'SQL'"}) {
            check(List.of("SQL").equals(SqlLexer.dateStyleSets(sql)), "the DATESTYLE guard sees " + sql + ": " + SqlLexer.dateStyleSets(sql));
            boolean refused;
            try { SmartWireConnection.refuseDateStyle(sql); refused = false; }
            catch (java.sql.SQLException e) { refused = "0A000".equals(e.getSQLState()); }
            check(refused, "the connection refuses " + sql + " before it is sent");
        }
        check(List.of("").equals(SqlLexer.dateStyleSets("RESET \"datestyle\"")), "RESET \"datestyle\" is seen");
    }

    /** setMaxRows: a LIMIT after '--x' CR is a LIMIT, so no second LIMIT is added. */
    static void maxRows() {
        String sql = "SELECT * FROM t --x\rLIMIT 5";
        check(sql.equals(MaxRows.apply(sql, 10)), "MaxRows sees the LIMIT after '--x\\r': " + MaxRows.apply(sql, 10));
        String two = "SELECT 1 --x\r; DELETE FROM t";
        check(two.equals(MaxRows.apply(two, 10)), "MaxRows sees the second statement after '--x\\r'");
    }

    /** JDBC escapes: an escape after '--c' CR is translated. */
    static void escapes() throws Exception {
        String r = Escapes.translate("SELECT 1 --c\r, {fn UCASE('a')}");
        check(!r.contains("{fn"), "the escape after '--c\\r' is translated: " + r);
    }

    /** The REMOTESOURCE rewrite: the option after '--c' CR is rewritten. */
    static void remoteSource() {
        String r = RemoteSource.rewrite("INSERT INTO t SELECT * FROM EXTERNAL '/x' --c\rUSING (REMOTESOURCE 'jdbc')");
        check(r.contains("REMOTESOURCE 'odbc'"), "REMOTESOURCE after '--c\\r' is rewritten: " + r);
    }
}
