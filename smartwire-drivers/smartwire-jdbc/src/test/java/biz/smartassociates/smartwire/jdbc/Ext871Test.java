package biz.smartassociates.smartwire.jdbc;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.sql.*;

/**
 * #871: a local-file error of an external-table unload had SQLSTATE null, and
 * its text ended with "statement 2 of the SQL text failed; the 1 statement(s)
 * before it ran and are committed" for a text of ONE statement: the tag of the
 * failed statement itself was counted. The state is HY000 now, and the suffix
 * counts only statements that were complete before the refused frame.
 */
public class Ext871Test {
    static int checks;

    static byte[] unloadFrames(String target) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.write('u'); d.writeInt(-1);
        d.write(new byte[10]); d.write(new byte[16]);
        byte[] name = target.getBytes(StandardCharsets.UTF_8);
        d.writeInt(name.length); d.write(name);
        d.write('U'); d.writeInt(-1); d.writeInt(0);
        d.writeInt(1); d.writeInt(3); d.write("x|y".getBytes(StandardCharsets.US_ASCII));
        d.writeInt(3);
        return b.toByteArray();
    }

    static SQLException run(String sql, boolean firstStatement) throws Exception {
        FakeWire f = new FakeWire();
        f.P();
        if (firstStatement) f.C("INSERT 0 1");           // a statement that ran before the unload
        f.raw(unloadFrames("/nonexistent-dir-871/x.txt")).C("INSERT 0 1").Z();
        Connection c = f.connection();
        Statement s = c.createStatement();
        try { s.execute(sql); }
        catch (SQLException e) { return e; }
        throw new AssertionError("the unload must fail");
    }

    public static void main(String[] args) throws Exception {
        SQLException one = run("CREATE EXTERNAL TABLE '/nonexistent-dir-871/x.txt' USING (REMOTESOURCE 'jdbc') AS SELECT 1", false);
        eq("state of a local-file error", one.getSQLState(), "HY000");
        check("no false suffix for one statement: " + one.getMessage(), !one.getMessage().contains("statement(s) before it ran"));
        SQLException two = run("INSERT INTO t VALUES (1); CREATE EXTERNAL TABLE '/nonexistent-dir-871/x.txt' USING (REMOTESOURCE 'jdbc') AS SELECT 1", true);
        eq("state with an earlier statement", two.getSQLState(), "HY000");
        check("the real earlier statement is counted: " + two.getMessage(),
            two.getMessage().contains("statement 2 of the SQL text failed; the 1 statement(s) before it ran"));
        System.out.println("[OK] Ext871Test: " + checks + " checks");
    }

    static void check(String l, boolean ok) { if (!ok) throw new AssertionError(l); checks++; }
    static void eq(String l, Object got, Object want) { check(l + ": got " + got + ", want " + want, java.util.Objects.equals(got, want)); }
}
