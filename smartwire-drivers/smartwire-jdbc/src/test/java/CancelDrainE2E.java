import java.sql.*;
import java.util.*;

/**
 * Live proof for #188 (rule F2): a query timeout and Statement.cancel() send
 * the NPS cancel request, drain the answer to 'Z' and keep the connection
 * open. No socket closes while a query runs.
 *
 * Light on purpose: the slow statement is a CPU-only NZPLSQL loop (about
 * 5 s on the lab appliances) with no table data. Never a cross join.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password, or
 *   SMARTWIRE_TEST_KERBEROS  1 = use the ticket in KRB5CCNAME
 *   SMARTWIRE_TEST_DB        a database where the user may create objects
 *                            (default SWTEST)
 *
 * It creates SWJ_188_SPIN and SWJ_188_T and drops them at the end. Exit: 0
 * all passed, 1 a check failed, 2 a variable is missing.
 */
public class CancelDrainE2E {
    static int failed = 0, passed = 0;
    static String url;
    static Properties props;
    static final String PROC = "CREATE OR REPLACE PROCEDURE SWJ_188_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS\n"
        + "BEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\n  i INTEGER;\nBEGIN\n  i := 0;\n  WHILE i < n LOOP\n    i := i + 1;\n"
        + "  END LOOP;\n  RETURN i;\nEND;\nEND_PROC";
    static final String SPIN = "CALL SWJ_188_SPIN(200000)";

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        boolean krb = "1".equals(System.getenv("SMARTWIRE_TEST_KERBEROS"));
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || (!krb && pwd == null)) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1");
            System.exit(2);
        }
        Properties props = new Properties();
        if (!krb) props.setProperty("password", pwd);
        for (String h : hosts.split(",")) {
            String url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user + (krb ? "&kerberos=true" : "");
            CancelDrainE2E.url = url;
            CancelDrainE2E.props = props;
            try (Connection c = DriverManager.getConnection(url, props); Connection other = DriverManager.getConnection(url, props)) {
                try {
                    exec(c, "DROP TABLE SWJ_188_T", true);
                    exec(c, PROC, false);
                    exec(c, "CREATE TABLE SWJ_188_T (a INTEGER) DISTRIBUTE ON (a)", false);
                    run(h, c, other);
                } finally {
                    exec(c, "DROP TABLE SWJ_188_T", true);
                    exec(c, "DROP PROCEDURE SWJ_188_SPIN(INTEGER)", true);
                    try (Statement s = other.createStatement();
                         ResultSet r = s.executeQuery("SELECT COUNT(*) FROM _V_OBJECT_DATA WHERE OBJNAME LIKE 'SWJ_188%'")) {
                        r.next();
                        check(h, "cleanup: no SWJ_188 objects remain", r.getInt(1) == 0, String.valueOf(r.getInt(1)));
                    }
                }
            } catch (Exception e) {
                fail(h, "connection or unexpected error: " + e);
            }
        }
        System.out.println("CancelDrainE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static void run(String h, Connection c, Connection other) throws Exception {
        // 1. setQueryTimeout(1): cancel, drain, the next query gets its own answer.
        try (Statement s = c.createStatement()) {
            s.setQueryTimeout(1);
            long t0 = System.nanoTime();
            try { s.execute(SPIN); fail(h, "timeout: CALL returned"); }
            catch (SQLTimeoutException e) {
                double sec = (System.nanoTime() - t0) / 1e9;
                System.out.println("  [" + h + "] timeout: " + e.getMessage());
                check(h, "timeout: SQLTimeoutException 57014", "57014".equals(e.getSQLState()), e.getSQLState());
                check(h, "timeout: one of the two cancel texts", e.getMessage().contains("Query was cancelled")
                    || e.getMessage().contains("Current transaction block is aborted"), e.getMessage());
                check(h, "timeout: the call ended soon after 1 s", sec < 4, String.valueOf(sec));
            }
            s.setQueryTimeout(0);
            check(h, "timeout: the connection stays open", !c.isClosed(), "");
            check(h, "timeout: SELECT 42 returns 42", one(s, "SELECT 42") == 42, "");
        }
        // 2. cancel() from another thread.
        try (Statement s = c.createStatement()) {
            Thread t = new Thread(() -> {
                try { Thread.sleep(1000); s.cancel(); } catch (Exception e) { System.out.println("  cancel thread: " + e); }
            });
            t.start();
            try { s.execute(SPIN); fail(h, "cancel(): CALL returned"); }
            catch (SQLException e) {
                System.out.println("  [" + h + "] cancel(): " + e.getMessage());
                check(h, "cancel(): 57014", "57014".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
            }
            t.join();
            check(h, "cancel(): SELECT 43 returns 43", one(s, "SELECT 43") == 43, "");
        }
        // 3. Manual commit: the cancelled transaction is failed (#140) and rolls back to nothing.
        c.setAutoCommit(false);
        try (Statement s = c.createStatement()) {
            s.execute("INSERT INTO SWJ_188_T VALUES (1)");
            s.setQueryTimeout(1);
            try { s.execute(SPIN); fail(h, "tx: CALL returned"); }
            catch (SQLTimeoutException e) { check(h, "tx: timeout", true, ""); }
            s.setQueryTimeout(0);
            try { s.execute("SELECT 1"); fail(h, "tx: no 25P02 after the cancelled statement"); }
            catch (SQLException e) { check(h, "tx: the next statement throws 25P02", "25P02".equals(e.getSQLState()), e.getSQLState()); }
            c.rollback();
            check(h, "tx: after rollback(), SELECT 44 returns 44", one(s, "SELECT 44") == 44, "");
            c.commit();
        } finally {
            c.setAutoCommit(true);
        }
        // 4. The session setting query_timeout (#102) is the statement default and is enforced.
        Properties p = new Properties();
        p.putAll(props);
        p.setProperty("session.query_timeout", "1");
        try (Connection t = DriverManager.getConnection(url, p); Statement s = t.createStatement()) {
            check(h, "session query_timeout: the statement default is 1", s.getQueryTimeout() == 1, "");
            try { s.execute(SPIN); fail(h, "session query_timeout: CALL returned"); }
            catch (SQLTimeoutException e) { check(h, "session query_timeout: a timeout", "57014".equals(e.getSQLState()), e.getSQLState()); }
            check(h, "session query_timeout: SELECT 46 returns 46", one(s, "SELECT 46") == 46, "");
        }
        // 5. close() while a statement runs on another thread: cancel, drain, then close (F2 addendum 4).
        try (Connection t = DriverManager.getConnection(url, props)) {
            Statement s = t.createStatement();
            SQLException[] err = new SQLException[1];
            Thread run = new Thread(() -> { try { s.execute(SPIN); } catch (SQLException e) { err[0] = e; } });
            run.start();
            Thread.sleep(1000);
            long t0 = System.nanoTime();
            t.close();
            double sec = (System.nanoTime() - t0) / 1e9;
            run.join(15000);
            check(h, "close() during a CALL: the running statement ends with the cancel error",
                err[0] != null && "57014".equals(err[0].getSQLState()), String.valueOf(err[0]));
            check(h, "close() during a CALL: returns within a few seconds", sec < 4, String.valueOf(sec));
        }
        try (Statement s = other.createStatement()) {
            check(h, "tx: the cancelled transaction committed nothing", one(s, "SELECT COUNT(*) FROM SWJ_188_T") == 0, "");
            // A restart of the system would have ended this second session too.
            check(h, "the other session lived through every cancel (no backend restart)", one(s, "SELECT 45") == 45, "");
        }
    }

    static int one(Statement s, String sql) throws SQLException {
        try (ResultSet r = s.executeQuery(sql)) { r.next(); return r.getInt(1); }
    }

    static void exec(Connection c, String sql, boolean quiet) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); }
        catch (SQLException e) { if (!quiet) throw e; }
    }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("[ok] [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("[FAIL] [" + h + "] " + what); }
}
