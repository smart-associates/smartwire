package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.concurrent.CountDownLatch;

/**
 * Offline checks for #349, the JDBC contract points that pools and tools use:
 * isValid with a timeout on a stalled answer, setNetworkTimeout, SQLSTATE of
 * server errors, NO_GENERATED_KEYS, setReadOnly, setCatalog, getSchema,
 * setClientInfo, closeOnCompletion, the downgrade warning and the metadata
 * holdability. Live proof: Pool349E2E.
 */
public class Pool349Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1 and 3: isValid
        FakeWire v = new FakeWire();
        v.select("A", "1").Z();
        Connection cv = v.connection();
        try { cv.isValid(-1); fail("isValid(-1) did not throw"); }
        catch (SQLException e) { expect("isValid(-1) throws", true); }
        expect("isValid(1) is true when the server answers", cv.isValid(1));

        FakeWire stall = new FakeWire();
        stall.select("A", "1").Z();
        CountDownLatch reached = new CountDownLatch(1), open = new CountDownLatch(1);
        stall.gate(0, reached, open);
        Connection cs = stall.connection();
        long t0 = System.nanoTime();
        boolean ok = cs.isValid(1);
        long ms = (System.nanoTime() - t0) / 1_000_000L;
        expect("isValid(1) is false when the answer stalls", !ok);
        expect("isValid(1) returns within 3 s on a stall (took " + ms + " ms)", ms < 3000);
        open.countDown();

        // 2: setNetworkTimeout
        try { cv.setNetworkTimeout(Runnable::run, 2000); fail("setNetworkTimeout(2000) was accepted and does nothing"); }
        catch (SQLFeatureNotSupportedException e) { expect("setNetworkTimeout(2000) throws SQLFeatureNotSupportedException", true); }
        try { cv.setNetworkTimeout(Runnable::run, -1); fail("setNetworkTimeout(-1) accepted"); }
        catch (SQLException e) { expect("setNetworkTimeout(-1) throws", !(e instanceof SQLFeatureNotSupportedException)); }
        expect("getNetworkTimeout is 0", cv.getNetworkTimeout() == 0);

        // 4: SQLSTATE
        state("ERROR:  relation does not exist SWTEST.ADMIN.SW349_NOPE", "relation does not exist SWTEST.ADMIN.SW349_NOPE", "42P01", SQLSyntaxErrorException.class);
        state("syntax", "'SELEC 1'\nerror    ^ found \"SELEC\" (at char 1) expecting a keyword", "42601", SQLSyntaxErrorException.class);
        state("divide", "Divide by 0", "22012", SQLDataException.class);
        state("not null", "Column 1 : Field cannot contain null values", "23502", SQLIntegrityConstraintViolationException.class);
        state("read only", "INSERT not permitted in read-only session", "25006", SQLException.class);
        state("unknown text", "something new", "HY000", SQLException.class);

        // 5: NO_GENERATED_KEYS
        FakeWire k = new FakeWire();
        k.P().C("INSERT 0 1").Z().P().C("INSERT 0 1").Z();
        Connection ck = k.connection();
        try (Statement s = ck.createStatement()) {
            expect("executeUpdate(sql, NO_GENERATED_KEYS) runs", s.executeUpdate("INSERT INTO T VALUES (1)", Statement.NO_GENERATED_KEYS) == 1);
            expect("execute(sql, NO_GENERATED_KEYS) runs", !s.execute("INSERT INTO T VALUES (1)", Statement.NO_GENERATED_KEYS));
            try { s.executeUpdate("INSERT INTO T VALUES (1)", Statement.RETURN_GENERATED_KEYS); fail("RETURN_GENERATED_KEYS accepted"); }
            catch (SQLFeatureNotSupportedException e) { expect("RETURN_GENERATED_KEYS is refused", true); }
        }
        try { ck.prepareStatement("INSERT INTO T VALUES (1)", Statement.RETURN_GENERATED_KEYS); fail("prepareStatement RETURN_GENERATED_KEYS accepted"); }
        catch (SQLFeatureNotSupportedException e) { expect("prepareStatement(sql, RETURN_GENERATED_KEYS) is refused", true); }
        ck.prepareStatement("SELECT 1", Statement.NO_GENERATED_KEYS).close();
        expect("prepareStatement(sql, NO_GENERATED_KEYS) is accepted", true);

        // 6, 7, 8: setReadOnly, setCatalog, getSchema, setSchema
        FakeWire r = new FakeWire();
        r.P().C("SET VARIABLE").Z()          // SET SESSION READ ONLY
         .P().C("SET VARIABLE").Z()          // SET CATALOG SYSTEM
         .select("CURRENT_SCHEMA", "ADMIN").Z()
         .P().C("SET VARIABLE").Z();         // SET SCHEMA
        Connection cr = r.connection();
        cr.setReadOnly(true);
        expect("isReadOnly after setReadOnly(true)", cr.isReadOnly());
        cr.setCatalog("SYSTEM");
        expect("getCatalog after setCatalog", "SYSTEM".equals(cr.getCatalog()));
        expect("getSchema asks the server", "ADMIN".equals(cr.getSchema()));
        cr.setSchema("ADMIN");
        expect("the driver sent the session commands: " + r.queries(), r.queries().equals(java.util.Arrays.asList(
            "SET SESSION READ ONLY", "SET CATALOG SYSTEM", "SELECT CURRENT_SCHEMA", "SET SCHEMA ADMIN")));
        expect("a mixed-case name is quoted", "\"Mixed\"\"x\"".equals(SmartWireConnection.ident("Mixed\"x")));

        FakeWire tx = new FakeWire();
        tx.P().C("BEGIN").Z().P().C("INSERT 0 1").Z();
        Connection ct = tx.connection();
        ct.setAutoCommit(false);
        try (Statement s = ct.createStatement()) { s.executeUpdate("INSERT INTO T VALUES (1)"); }
        try { ct.setReadOnly(true); fail("setReadOnly in a transaction accepted"); }
        catch (SQLException e) { expect("setReadOnly in a transaction throws 25001", "25001".equals(e.getSQLState())); }

        // 9: setClientInfo
        // #691: ApplicationName is supported now; an unknown name still throws.
        try { cv.setClientInfo("NoSuchName", "SW349"); fail("setClientInfo dropped the value in silence"); }
        catch (SQLClientInfoException e) { expect("setClientInfo throws SQLClientInfoException", e.getFailedProperties().containsKey("NoSuchName")); }

        // 10: closeOnCompletion
        FakeWire c = new FakeWire();
        c.select("A", "1").Z().select("A", "1").Z();
        Connection cc = c.connection();
        Statement s = cc.createStatement();
        s.closeOnCompletion();
        expect("isCloseOnCompletion", s.isCloseOnCompletion());
        ResultSet rs1 = s.executeQuery("SELECT 1");
        ResultSet rs2 = s.executeQuery("SELECT 1");   // the driver closes rs1: the statement stays open
        expect("an execute does not complete the statement", !s.isClosed() && rs1.isClosed());
        rs2.close();
        expect("the statement closes when its result set closes", s.isClosed());

        // 11: downgrade warning
        Statement d = cv.createStatement(ResultSet.TYPE_SCROLL_INSENSITIVE, ResultSet.CONCUR_UPDATABLE);
        SQLWarning w = cv.getWarnings();
        expect("createStatement(scroll, updatable) gives a connection warning", w != null && w.getMessage().contains("TYPE_FORWARD_ONLY"));
        d.close();

        // 12: holdability in the metadata
        DatabaseMetaData md = cv.getMetaData();
        // #691: the driver holds cursors over commit.
        expect("getResultSetHoldability is HOLD_CURSORS_OVER_COMMIT", md.getResultSetHoldability() == ResultSet.HOLD_CURSORS_OVER_COMMIT);
        expect("supportsResultSetHoldability(HOLD_CURSORS_OVER_COMMIT)", md.supportsResultSetHoldability(ResultSet.HOLD_CURSORS_OVER_COMMIT));

        System.out.println("PASS Pool349Test: " + checks + " checks");
    }

    static void state(String what, String serverText, String want, Class<?> cls) throws Exception {
        FakeWire f = new FakeWire();
        f.P().E(serverText).Z();
        try (Statement s = f.connection().createStatement()) {
            s.executeQuery("SELECT 1");
            fail(what + ": no error");
        } catch (SQLException e) {
            expect(what + ": SQLSTATE " + want + " (got " + e.getSQLState() + ")", want.equals(e.getSQLState()));
            expect(what + ": class " + cls.getSimpleName() + " (got " + e.getClass().getSimpleName() + ")", cls.isInstance(e));
        }
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) {
        System.out.println("FAIL " + what);
        System.exit(1);
    }
}
