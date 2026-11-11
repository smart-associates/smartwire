package biz.smartassociates.smartwire.jdbc.proto;

/** #107: the REMOTESOURCE rewrite changes only the option value, never text
 *  in a string literal, a quoted identifier, a comment or another word. */
public class RemoteSourceTest {
    static int checks, failures;

    static void eq(String in, String want) {
        checks++;
        String got = RemoteSource.rewrite(in);
        if (!want.equals(got)) {
            failures++;
            System.err.println("FAIL: rewrite(" + in + ")\n  got  " + got + "\n  want " + want);
        }
    }

    public static void main(String[] a) throws Exception {
        String ext = "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE ";
        eq(ext + "'jdbc' DELIMITER '|') AS SELECT 1", ext + "'odbc' DELIMITER '|') AS SELECT 1");
        eq(ext + "'JDBC')", ext + "'odbc')");
        eq(ext + "'dotnet')", ext + "'odbc')");
        eq(ext + "jdbc DELIMITER '|')", ext + "odbc DELIMITER '|')");
        eq(ext + "jdbc)", ext + "odbc)");
        eq("insert into t select * from external '/tmp/x' (a int) using (remotesource 'jdbc')",
           "insert into t select * from external '/tmp/x' (a int) using (remotesource 'odbc')");
        eq("CREATE EXTERNAL TABLE '/tmp/x' USING (RemoteSource\n\t'Jdbc')", "CREATE EXTERNAL TABLE '/tmp/x' USING (RemoteSource\n\t'odbc')");
        // two options in one statement
        eq("SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCE 'jdbc') UNION SELECT * FROM EXTERNAL 'b' USING (REMOTESOURCE jdbc)",
           "SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCE 'odbc') UNION SELECT * FROM EXTERNAL 'b' USING (REMOTESOURCE odbc)");
        // values that stay
        eq(ext + "'odbc')", ext + "'odbc')");
        eq(ext + "'python')", ext + "'python')");
        eq(ext + "'jdbcx')", ext + "'jdbcx')");
        eq(ext + "jdbc_x)", ext + "jdbc_x)");
        eq(ext + "'jdbc ')", ext + "'jdbc ')");
        // no EXTERNAL keyword: never rewritten
        eq("SELECT 'x' AS remotesource, 1 AS jdbc", "SELECT 'x' AS remotesource, 1 AS jdbc");
        eq("UPDATE t SET note = 'REMOTESOURCE ''jdbc''' WHERE id = 1", "UPDATE t SET note = 'REMOTESOURCE ''jdbc''' WHERE id = 1");
        // inside a string literal, a quoted identifier or a comment
        String lit = "SELECT 'USING (REMOTESOURCE ''jdbc'')' FROM EXTERNAL '/tmp/x' (a int) USING (REMOTESOURCE 'odbc')";
        eq(lit, lit);
        String qid = "CREATE EXTERNAL TABLE \"remotesource jdbc\" ('/tmp/x') USING (REMOTESOURCE 'odbc')";
        eq(qid, qid);
        String cm = "-- REMOTESOURCE 'jdbc'\nCREATE EXTERNAL TABLE '/x' USING (REMOTESOURCE 'odbc') /* remotesource jdbc */ AS SELECT 1";
        eq(cm, cm);
        // the keyword must be a word of its own
        eq("SELECT * FROM EXTERNAL 'a' WHERE my_remotesource 'jdbc'", "SELECT * FROM EXTERNAL 'a' WHERE my_remotesource 'jdbc'");
        eq("SELECT t.remotesource FROM EXTERNAL 'a' (remotesource varchar(9))", "SELECT t.remotesource FROM EXTERNAL 'a' (remotesource varchar(9))");
        eq("SELECT remotesource.jdbc FROM EXTERNAL 'a'", "SELECT remotesource.jdbc FROM EXTERNAL 'a'");
        // a bare value needs white space after the keyword
        eq("SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCEjdbc)", "SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCEjdbc)");
        // the keyword is inside the literal 'a USING (REMOTESOURCE ': no change
        eq("CREATE EXTERNAL TABLE 'a USING (REMOTESOURCE 'jdbc'", "CREATE EXTERNAL TABLE 'a USING (REMOTESOURCE 'jdbc'");
        // unterminated comment: no crash, no change
        eq("CREATE EXTERNAL /* REMOTESOURCE 'jdbc'", "CREATE EXTERNAL /* REMOTESOURCE 'jdbc'");
        // The hook in query(): rewrite by default, SQL as written with the opt-out.
        String sql = "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE 'jdbc') AS SELECT 1";
        for (boolean on : new boolean[]{true, false}) {
            WireConnection wc = new WireConnection();
            wc.sock = new java.net.Socket();                 // unconnected, not closed: isOpen() is true
            java.io.ByteArrayOutputStream sent = new java.io.ByteArrayOutputStream();
            wc.out = sent;
            wc.in = new java.io.ByteArrayInputStream(new byte[0]);
            wc.remoteSourceRewrite = on;
            try { wc.query(sql); } catch (Exception expectedEof) { }
            String wire = new String(sent.toByteArray(), java.nio.charset.StandardCharsets.UTF_8);
            checks++;
            String want = on ? "REMOTESOURCE 'odbc'" : "REMOTESOURCE 'jdbc'";
            if (!wire.contains(want)) { failures++; System.err.println("FAIL: query() with remoteSourceRewrite=" + on + " did not send " + want); }
        }
        // The URL property reaches the parsed properties.
        java.util.Properties none = new java.util.Properties();
        checks++;
        if (biz.smartassociates.smartwire.jdbc.SmartWireDriver.parse("jdbc:smartwire://h:5480/DB?remoteSourceRewrite=false", none).remoteSourceRewrite
                || !biz.smartassociates.smartwire.jdbc.SmartWireDriver.parse("jdbc:smartwire://h:5480/DB", none).remoteSourceRewrite) {
            failures++; System.err.println("FAIL: remoteSourceRewrite URL property");
        }
        checks++;
        if (RemoteSource.rewrite(null) != null) { failures++; System.err.println("FAIL: rewrite(null) is not null"); }
        if (failures > 0) { System.err.println("RemoteSourceTest: " + failures + " of " + checks + " failed"); System.exit(1); }
        System.out.println("[OK] RemoteSourceTest: " + checks + " checks passed");
    }
}
