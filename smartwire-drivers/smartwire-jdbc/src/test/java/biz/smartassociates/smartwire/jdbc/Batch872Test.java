package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * #872: with batchExternalTable=true a too-long CHAR or VARCHAR value gave
 * HY000. The loop path gives 22001. The reject log names the reason ("text
 * field too long for column"), and the driver maps it to 22001. Other
 * rejects keep the state of the server text (HY000 here).
 */
public class Batch872Test {
    static int checks;

    static FakeWire reject(String line) throws Exception {
        FakeWire f = new FakeWire();
        Batch184Test.catalog(f, "A", "INTEGER", "B", "CHARACTER VARYING(5)");
        f.l(Batch184Test.TOKEN, 1024).x()
            .e("/tmp", "T.DB", 1, "Found bad records\n\nbad #: input row #(byte offset to last char examined) [field #, declaration] diagnostic, \"text consumed\"[last char examined]\n"
                + "----\n" + line + "\n\nStatistics\n")
            .e("/tmp", "T.DB", 2, "2|xx\n")
            .E("External Table : count of bad input rows reached maxerrors limit").Z();
        return f;
    }

    static String stateOf(String line) throws Exception {
        FakeWire f = reject(line);
        SmartWireConnection c = Batch184Test.conn(f, true);
        try (PreparedStatement ps = c.prepareStatement(Batch184Test.SQL)) {
            ps.setInt(1, 1); ps.setString(2, "a"); ps.addBatch();
            ps.setInt(1, 2); ps.setString(2, "toolongvalue"); ps.addBatch();
            ps.executeBatch();
            throw new AssertionError("no exception");
        } catch (BatchUpdateException e) {
            if (e.getUpdateCounts().length != 0) throw new AssertionError("counts must stay empty");
            return e.getSQLState();
        }
    }

    public static void main(String[] args) throws Exception {
        eq("too long VARCHAR", stateOf("1: 2(10) [2, VARCHAR(5)] text field too long for column, \"toolo\"[n]"), "22001");
        eq("too long CHAR", stateOf("1: 4(5) [2, CHAR(3)] text field too long for column, \"abc\"[d]"), "22001");
        eq("other reject keeps HY000", stateOf("1: 4(12) [4, NUMERIC(5,2)] digits before decimal point exceed column's precision, \"12345\"[6]"), "HY000");
        System.out.println("[OK] Batch872Test: " + checks + " checks");
    }

    static void eq(String l, Object got, Object want) {
        if (!java.util.Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
