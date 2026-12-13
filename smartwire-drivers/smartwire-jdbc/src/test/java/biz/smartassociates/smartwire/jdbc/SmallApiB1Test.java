package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.net.ServerSocket;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.List;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Offline checks for CATALOG-AND-LOAD.md section 6 in the JDBC driver:
 * SmartWireSession.transaction(work), SmartWireDataSource.setOnConnect and
 * SmartWireStatus.getStatusMessage. Each guard has a check that makes it
 * fire and checks that nothing was sent. The live proof is CatalogB1E2E.
 */
public class SmallApiB1Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }
    interface Call { void run() throws Exception; }
    static SQLException refused(String what, String state, String part, Call c) throws Exception {
        try { c.run(); check(false, what + ": an error was expected"); return null; }
        catch (SQLException e) {
            check(state.equals(e.getSQLState()), what + ": SQLSTATE " + state + ", got " + e.getSQLState() + " " + e.getMessage());
            check(String.valueOf(e.getMessage()).contains(part), what + ": the message has '" + part + "': " + e.getMessage());
            return e;
        }
    }

    public static void main(String[] a) throws Exception {
        transactionCommits();
        transactionRollsBack();
        transactionRefusals();
        transactionPooled();
        onConnect();
        statusMessage();
        System.out.println("[OK] SmallApiB1Test: " + checks + " checks passed");
    }

    static int insert(Connection c) throws SQLException {
        try (Statement st = c.createStatement()) { return st.executeUpdate("INSERT INTO T1 VALUES (1)"); }
    }

    // ---- transaction(work) -----------------------------------------------------------------

    static void transactionCommits() throws Exception {
        FakeWire f = new FakeWire();
        f.C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").Z();
        SmartWireConnection c = f.connection();
        AtomicReference<Connection> got = new AtomicReference<>();
        int n = c.unwrap(SmartWireSession.class).transaction(x -> { got.set(x); check(!x.getAutoCommit(), "auto-commit is off in the work"); return insert(x); });
        check(n == 1 && got.get() == c, "the work gets the connection and its result comes back");
        check(f.queries().equals(List.of("BEGIN", "INSERT INTO T1 VALUES (1)", "COMMIT")), "BEGIN, the work, COMMIT: " + f.queries());
        check(c.getAutoCommit() && !c.inTransaction(), "auto-commit is on again and no transaction is open");
        // A work that runs nothing sends nothing.
        FakeWire e = new FakeWire();
        SmartWireConnection c2 = e.connection();
        check("x".equals(c2.transaction(x -> "x")) && e.queries().isEmpty(), "an empty work sends nothing");
        // With auto-commit off, the flag stays off after the work.
        FakeWire g = new FakeWire();
        g.C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").Z();
        SmartWireConnection c3 = g.connection();
        c3.setAutoCommit(false);
        c3.transaction(SmallApiB1Test::insert);
        check(!c3.getAutoCommit() && !c3.inTransaction() && g.queries().get(2).equals("COMMIT"), "manual commit: committed, the flag stays off");
    }

    static void transactionRollsBack() throws Exception {
        {   // The work throws: ROLLBACK, and the same error goes to the caller.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            SQLException mine = new SQLException("the work failed", "22000");
            try { c.transaction(x -> { insert(x); throw mine; }); check(false, "the error of the work must come back"); }
            catch (SQLException e) { check(e == mine, "the caller gets the error of the work: " + e); }
            check(f.queries().get(2).equals("ROLLBACK") && f.queries().size() == 3, "the driver sent ROLLBACK: " + f.queries());
            check(c.getAutoCommit() && !c.inTransaction(), "auto-commit is on again after the rollback");
        }
        {   // A RuntimeException: the same.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            IllegalStateException mine = new IllegalStateException("bug in the work");
            try { c.transaction(x -> { insert(x); throw mine; }); check(false, "the runtime error must come back"); }
            catch (IllegalStateException e) { check(e == mine, "the caller gets the runtime error"); }
            check(f.queries().get(2).equals("ROLLBACK"), "ROLLBACK after a runtime error: " + f.queries());
        }
        {   // A statement failed and the work caught the error: the end is 40000, never a commit.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().E("division by zero").Z().C("ROLLBACK").Z();
            SmartWireConnection c = f.connection();
            refused("a failed statement that the work caught", "40000", "rolled back, not committed", () -> c.transaction(x -> {
                try { insert(x); } catch (SQLException ignored) { /* the work goes on */ }
                return null;
            }));
            check(f.queries().get(2).equals("ROLLBACK"), "the end sent ROLLBACK, not COMMIT: " + f.queries());
            check(c.getAutoCommit() && !c.inTransaction(), "auto-commit is on again after the 40000");
        }
        {   // The ROLLBACK after the error of the work fails: the error of the work still goes to the caller.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z();   // then end of stream: the ROLLBACK gets no answer
            SmartWireConnection c = f.connection();
            SQLException mine = new SQLException("the work failed", "22000");
            try { c.transaction(x -> { insert(x); throw mine; }); check(false, "the error of the work must come back"); }
            catch (SQLException e) {
                check(e == mine, "the error of the work, not the error of the ROLLBACK: " + e);
                check(e.getSuppressed().length == 1, "the failed ROLLBACK is a suppressed exception: " + e.getSuppressed().length);
            }
            check(c.isClosed(), "the session with no ROLLBACK answer is closed (the server rolls back a closed session)");
        }
    }

    static void transactionRefusals() throws Exception {
        {   // Inside the work: commit, rollback, setAutoCommit and transaction-control SQL are refused and send nothing.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").Z();
            SmartWireConnection c = f.connection();
            AtomicInteger refusals = new AtomicInteger();
            c.transaction(x -> {
                insert(x);
                try {
                    refused("commit() in the work", "25000", "commit() inside transaction()", x::commit);
                    refused("rollback() in the work", "25000", "rollback() inside transaction()", x::rollback);
                    refused("setAutoCommit(true) in the work", "25000", "setAutoCommit() inside", () -> x.setAutoCommit(true));
                    refused("setAutoCommit(false) in the work", "25000", "setAutoCommit() inside", () -> x.setAutoCommit(false));
                    try (Statement st = x.createStatement()) {
                        for (String sql : new String[]{"COMMIT", "commit work", "END", "/* a /* b */ c */ rollback", "ABORT",
                                "INSERT INTO T1 VALUES (2); COMMIT"})
                            refused("SQL '" + sql + "' in the work", "25000", "inside transaction()", () -> st.execute(sql));
                    }
                    refused("a nested transaction()", "25000", "nested transaction()",
                        () -> x.unwrap(SmartWireSession.class).transaction(y -> { throw new AssertionError("FAIL the nested work ran"); }));
                    refusals.incrementAndGet();
                } catch (Exception e) { throw new SQLException(e); }
                return null;
            });
            check(refusals.get() == 1, "every refusal fired");
            check(f.queries().equals(List.of("BEGIN", "INSERT INTO T1 VALUES (1)", "COMMIT")), "the refusals sent nothing: " + f.queries());
            // After the work the same calls work again.
            c.setAutoCommit(false);
            c.setAutoCommit(true);
            checks++;
        }
        {   // A transaction that is already open: refused, the work does not run, nothing is sent.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z();
            SmartWireConnection c = f.connection();
            c.setAutoCommit(false);
            insert(c);
            refused("transaction() with an open transaction", "25000", "already open",
                () -> c.transaction(x -> { throw new AssertionError("FAIL the work ran"); }));
            check(f.queries().size() == 2 && c.inTransaction() && !c.getAutoCommit(), "nothing was sent, the open transaction stays");
        }
        {
            FakeWire f = new FakeWire();
            SmartWireConnection c = f.connection();
            refused("a null work", "HY009", "the work is null", () -> c.transaction(null));
        }
    }

    static void transactionPooled() throws Exception {
        {   // On a pooled connection the work gets the handle, never the physical connection.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").Z();
            SmartWirePooledConnection pc = new SmartWirePooledConnection(f.connection());
            Connection h = pc.getConnection();
            check(h.isWrapperFor(SmartWireSession.class) && h.unwrap(SmartWireSession.class) == h, "unwrap(SmartWireSession) gives the handle");
            h.unwrap(SmartWireSession.class).transaction(x -> {
                check(x == h, "the work gets the handle");
                try (Statement st = x.createStatement()) {
                    check(st.getConnection() == h, "a statement of the work belongs to the handle");
                    return st.executeUpdate("INSERT INTO T1 VALUES (1)");
                }
            });
            check(f.queries().get(2).equals("COMMIT"), "committed through the handle: " + f.queries());
            h.close();
        }
        {   // The work closes its handle: the end rolls back and throws, never a commit.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("ROLLBACK").Z();
            SmartWirePooledConnection pc = new SmartWirePooledConnection(f.connection());
            Connection h = pc.getConnection();
            refused("a work that closes its handle", "08003", "rolled back, not committed", () -> h.unwrap(SmartWireSession.class).transaction(x -> {
                insert(x);
                try { x.close(); } catch (SQLException ignored) { /* the cleanup refuses the rollback inside the work */ }
                return null;
            }));
            check(f.queries().get(f.queries().size() - 1).equals("ROLLBACK") && !f.queries().contains("COMMIT"), "ROLLBACK, no COMMIT: " + f.queries());
        }
    }

    // ---- onConnect -----------------------------------------------------------------------------

    static void onConnect() throws Exception {
        {   // The hook runs on the new connection and can set the session up.
            FakeWire f = new FakeWire();
            f.C("SET VARIABLE").Z();
            SmartWireConnection c = f.connection();
            AtomicReference<Connection> seen = new AtomicReference<>();
            SmartWireDataSource.runOnConnect(x -> { seen.set(x); try (Statement st = x.createStatement()) { st.execute("SET x = 1"); } }, c);
            check(seen.get() == c && !c.isClosed() && f.queries().equals(List.of("SET x = 1")), "the hook ran and the connection stays open");
        }
        {   // The hook throws: the connection closes and the caller gets the same error.
            SmartWireConnection c = new FakeWire().connection();
            SQLException mine = new SQLException("set-up failed", "42000");
            try { SmartWireDataSource.runOnConnect(x -> { throw mine; }, c); check(false, "the error must come back"); }
            catch (SQLException e) { check(e == mine, "the caller gets the error of the hook"); }
            check(c.isClosed(), "a failed hook closes the connection");
        }
        {
            SmartWireConnection c = new FakeWire().connection();
            IllegalArgumentException mine = new IllegalArgumentException("bug in the hook");
            try { SmartWireDataSource.runOnConnect(x -> { throw mine; }, c); check(false, "the error must come back"); }
            catch (IllegalArgumentException e) { check(e == mine, "the caller gets the runtime error of the hook"); }
            check(c.isClosed(), "a hook with a runtime error closes the connection");
        }
        {   // A transaction left open is refused, and the connection closes.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z();
            SmartWireConnection c = f.connection();
            refused("a hook that leaves a transaction open", "25000", "left a transaction open",
                () -> SmartWireDataSource.runOnConnect(x -> { x.setAutoCommit(false); insert(x); }, c));
            check(c.isClosed(), "the connection with the open transaction is closed");
        }
        {   // A hook that commits its transaction is fine.
            FakeWire f = new FakeWire();
            f.C("BEGIN").Z().C("INSERT 0 1").Z().C("COMMIT").Z();
            SmartWireConnection c = f.connection();
            SmartWireDataSource.runOnConnect(x -> { x.setAutoCommit(false); insert(x); x.commit(); x.setAutoCommit(true); }, c);
            check(!c.isClosed() && !c.inTransaction(), "a committed set-up is accepted");
        }
        {
            SmartWireConnection c = new FakeWire().connection();
            refused("a hook that closes the connection", "08003", "closed the connection", () -> SmartWireDataSource.runOnConnect(Connection::close, c));
        }
        {   // The data source runs the hook only after a login: a failed login never calls it.
            SmartWireDataSource ds = new SmartWireDataSource();
            AtomicInteger calls = new AtomicInteger();
            ds.setOnConnect(x -> calls.incrementAndGet());
            check(ds.getOnConnect() != null, "getOnConnect gives the hook");
            try (ServerSocket ss = new ServerSocket(0)) {
                ds.setServerName("127.0.0.1");
                ds.setPortNumber(ss.getLocalPort());
                ds.setDatabaseName("DB");
                ds.setUser("u");
                ds.setPassword("x");
                ds.setLoginTimeout(1);
                try { ds.getConnection(); check(false, "a silent server must time out"); }
                catch (SQLException e) { check(calls.get() == 0, "no hook call after a failed login"); }
            }
        }
    }

    // ---- getStatusMessage ----------------------------------------------------------------------

    static String status(Statement st) throws SQLException { return st.unwrap(SmartWireStatus.class).getStatusMessage(); }

    static void statusMessage() throws Exception {
        FakeWire f = new FakeWire();
        f.C("INSERT 0 5").Z();
        f.C("INSERT 0 1").C("UPDATE 3").Z();
        f.P().T("A").D("1").C("SELECT").Z();
        f.E("relation does not exist").Z();
        f.C("INSERT 0 1").Z().C("INSERT 0 1").Z();
        SmartWireConnection c = f.connection();
        Statement st = c.createStatement();
        check(status(st) == null, "no status before the first execute");
        st.executeUpdate("INSERT INTO T1 SELECT * FROM T2");
        check("INSERT 0 5".equals(status(st)), "the tag of an INSERT: " + status(st));
        st.execute("INSERT INTO T1 VALUES (1); UPDATE T1 SET A = 1");
        check("UPDATE 3".equals(status(st)), "the tag of the last statement of the text: " + status(st));
        try (ResultSet rs = st.executeQuery("SELECT 1")) { check(rs.next(), "a row"); }
        check("SELECT".equals(status(st)), "the tag of a SELECT: " + status(st));
        try { st.execute("SELECT * FROM NOPE"); check(false, "an error was expected"); } catch (SQLException expected) { checks++; }
        check(status(st) == null, "no status after a failed execute (never the tag of an older run)");
        st.addBatch("INSERT INTO T1 VALUES (1)");
        st.addBatch("INSERT INTO T1 VALUES (2)");
        st.executeBatch();
        check(status(st) == null, "no status after executeBatch");
        st.close();
        refused("the status of a closed statement", "HY010", "closed", () -> status(st));

        {   // A row set that streams: the tag comes at the end of the rows, so no status yet.
            FakeWire g = new FakeWire();
            g.C("INSERT 0 1").P().T("N");
            for (int i = 0; i < 300; i++) g.D(String.valueOf(i));
            g.C("SELECT").Z();
            WireConnection w = g.wire();
            SmartWireConnection sc = new SmartWireConnection(SmartWireConnection.wireSender(w), w);
            Statement s2 = sc.createStatement();
            s2.setFetchSize(100);
            try (ResultSet rs = s2.executeQuery("INSERT INTO T1 VALUES (1); SELECT N FROM T1")) {
                check(status(s2) == null, "no status while the rows stream (never the tag of the INSERT before them): " + status(s2));
                int n = 0;
                while (rs.next()) n++;
                check(n == 300, "the rows: " + n);
            }
            s2.close();
        }
        {   // A statement of a pooled handle gives the status too.
            FakeWire p = new FakeWire();
            p.C("DELETE 2").Z();
            SmartWirePooledConnection pc = new SmartWirePooledConnection(p.connection());
            Connection h = pc.getConnection();
            Statement ps = h.createStatement();
            check(ps.isWrapperFor(SmartWireStatus.class) && ps.unwrap(SmartWireStatus.class) == ps, "unwrap(SmartWireStatus) gives the statement of the handle");
            ps.executeUpdate("DELETE FROM T1");
            check("DELETE 2".equals(status(ps)), "the tag through the handle: " + status(ps));
            h.close();
        }
    }
}
