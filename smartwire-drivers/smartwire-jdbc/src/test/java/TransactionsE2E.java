import java.nio.file.*;
import java.sql.*;
import java.util.*;

/**
 * Live proof for #140: setAutoCommit(false), commit() and rollback() are real
 * transactions, and a failed statement can never read as committed.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password, or
 *   SMARTWIRE_TEST_KERBEROS  1 = use the ticket in KRB5CCNAME
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE
 *                            (default SWTEST)
 *
 * The test creates the table SW140_E2E and drops it at the end. A second
 * connection checks what is really committed. Exit: 0 all passed, 1 a check
 * failed, 2 a variable is missing.
 */
public class TransactionsE2E {
    static int failed = 0, passed = 0;
    static String url;
    static Properties props = new Properties();

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        boolean krb = "1".equals(System.getenv("SMARTWIRE_TEST_KERBEROS"));
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || (!krb && pwd == null)) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1");
            System.exit(2);
        }
        if (!krb) props.setProperty("password", pwd);
        for (String h : hosts.split(",")) {
            url = "jdbc:smartwire://" + h + ":5480/" + db + "?user=" + user + (krb ? "&kerberos=true" : "");
            try (Connection o = DriverManager.getConnection(url, props)) {
                exec(o, "DROP TABLE SW140_E2E", true);
                exec(o, "CREATE TABLE SW140_E2E (a INTEGER)", false);
                try { run(h, o); } finally { exec(o, "DROP TABLE SW140_E2E", true); exec(o, "DROP TABLE SW140_DDL", true); }
            } catch (Exception e) {
                fail(h, "connection or unexpected error: " + e);
            }
        }
        System.out.println("TransactionsE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    /** o: an auto-commit observer connection; it sees only committed rows. */
    static void run(String h, Connection o) throws Exception {
        // 1. Auto-commit is the default and commits at once.
        try (Connection c = DriverManager.getConnection(url, props)) {
            check(h, "auto-commit is the default", c.getAutoCommit(), "");
            exec(c, "INSERT INTO SW140_E2E VALUES (1)", false);
            check(h, "auto-commit: the row is visible at once", rows(o).equals(List.of(1)), rows(o).toString());
            sqlState(h, "commit() in auto-commit mode", "25000", c::commit);
        }
        // 2. Manual commit: rollback, commit, and a SECOND transaction (the #146 defect).
        try (Connection c = DriverManager.getConnection(url, props)) {
            c.setAutoCommit(false);
            exec(c, "INSERT INTO SW140_E2E VALUES (2)", false);
            check(h, "uncommitted row is invisible to another session", rows(o).equals(List.of(1)), rows(o).toString());
            c.rollback();
            check(h, "rollback() removes the row", rows(o).equals(List.of(1)), rows(o).toString());
            exec(c, "INSERT INTO SW140_E2E VALUES (3)", false);
            c.commit();
            check(h, "commit() makes the row visible", rows(o).equals(List.of(1, 3)), rows(o).toString());
            exec(c, "INSERT INTO SW140_E2E VALUES (4)", false);
            c.rollback();
            check(h, "the transaction after a commit is real: rollback removes its row",
                rows(o).equals(List.of(1, 3)), rows(o).toString());
            // PreparedStatement and CallableStatement-free DML in a transaction.
            try (PreparedStatement ps = c.prepareStatement("INSERT INTO SW140_E2E VALUES (?)")) {
                ps.setInt(1, 5); ps.executeUpdate();
                ps.setInt(1, 6); ps.executeUpdate();
            }
            c.rollback();
            check(h, "PreparedStatement rows roll back", rows(o).equals(List.of(1, 3)), rows(o).toString());

            // 3. A failed statement: throw until rollback, never commit.
            exec(c, "INSERT INTO SW140_E2E VALUES (7)", false);
            try { exec(c, "SELECT * FROM SW140_NO_SUCH_TABLE", false); fail(h, "bad SQL did not throw"); }
            catch (SQLException e) { check(h, "the failing statement throws", true, ""); }
            sqlState(h, "next statement in the failed transaction", "25P02",
                () -> exec(c, "INSERT INTO SW140_E2E VALUES (8)", false));
            sqlState(h, "commit() of the failed transaction", "40000", c::commit);
            check(h, "nothing of the failed transaction is committed", rows(o).equals(List.of(1, 3)), rows(o).toString());
            exec(c, "INSERT INTO SW140_E2E VALUES (9)", false);
            c.commit();
            check(h, "after the failure, the next transaction commits", rows(o).equals(List.of(1, 3, 9)), rows(o).toString());

            // SQL text COMMIT of a failed transaction acts as commit(): ROLLBACK, 40000, closed.
            for (String text : new String[]{"COMMIT", "COMMIT WORK"}) {
                exec(c, "INSERT INTO SW140_E2E VALUES (17)", false);
                try { exec(c, "SELECT * FROM SW140_NO_SUCH_TABLE", false); fail(h, "bad SQL did not throw"); }
                catch (SQLException e) { /* expected */ }
                sqlState(h, "SQL '" + text + "' of the failed transaction", "40000", () -> exec(c, text, false));
                check(h, "SQL '" + text + "': nothing committed", rows(o).equals(List.of(1, 3, 9)), rows(o).toString());
                exec(c, "SELECT COUNT(*) FROM SW140_E2E", false);
                c.rollback();
                check(h, "SQL '" + text + "': the transaction is closed, the next statement runs", true, "");
            }

            // GROOM is refused inside a transaction: the transaction fails, rollback recovers.
            try { exec(c, "GROOM TABLE SW140_E2E", false); fail(h, "GROOM in a transaction did not throw"); }
            catch (SQLException e) { check(h, "GROOM in a transaction throws the server error",
                String.valueOf(e.getMessage()).contains("BEGIN/COMMIT"), e.getMessage()); }
            c.rollback();
            exec(c, "SELECT COUNT(*) FROM SW140_E2E", false);
            c.rollback();
            check(h, "rollback() recovers after a refused GROOM", true, "");

            // 4. DDL is transactional.
            exec(c, "CREATE TABLE SW140_DDL (a INTEGER)", false);
            c.rollback();
            check(h, "CREATE TABLE rolls back", count(o, "SELECT COUNT(*) FROM _v_table WHERE tablename='SW140_DDL'") == 0, "");

            // 5. An external-table load is part of the transaction.
            Path f = Files.createTempFile("sw140", ".csv");
            try {
                Files.write(f, "10\n11\n".getBytes());
                exec(c, "INSERT INTO SW140_E2E SELECT * FROM EXTERNAL '" + f + "' (a INTEGER) USING (REMOTESOURCE 'JDBC' DELIMITER ',')", false);
                check(h, "external-table rows are invisible before commit", rows(o).equals(List.of(1, 3, 9)), rows(o).toString());
                c.rollback();
                check(h, "external-table load rolls back", rows(o).equals(List.of(1, 3, 9)), rows(o).toString());
            } finally { Files.deleteIfExists(f); }

            // 6. Isolation: NPS is SERIALIZABLE; a lower level is accepted as SERIALIZABLE.
            c.setTransactionIsolation(Connection.TRANSACTION_READ_COMMITTED);
            check(h, "getTransactionIsolation() = SERIALIZABLE", c.getTransactionIsolation() == Connection.TRANSACTION_SERIALIZABLE, "");
            int before = count(c, "SELECT COUNT(*) FROM SW140_E2E");
            exec(o, "INSERT INTO SW140_E2E VALUES (12)", false);
            int after = count(c, "SELECT COUNT(*) FROM SW140_E2E");
            check(h, "snapshot: another session's commit is invisible inside the transaction", before == after, before + " then " + after);
            c.commit();
            check(h, "after commit the new snapshot sees it", count(c, "SELECT COUNT(*) FROM SW140_E2E") == after + 1, "");
            c.commit();

            // 7. setAutoCommit(true) commits the open transaction.
            exec(c, "INSERT INTO SW140_E2E VALUES (13)", false);
            c.setAutoCommit(true);
            check(h, "setAutoCommit(true) commits", rows(o).contains(13), rows(o).toString());
        }
        // 8. Metadata with a null catalog inside a transaction does not abort it (fresh connection: no _xdb cache).
        try (Connection c = DriverManager.getConnection(url, props)) {
            c.setAutoCommit(false);
            exec(c, "INSERT INTO SW140_E2E VALUES (14)", false);
            int n = 0;
            try (ResultSet r = c.getMetaData().getTables(null, null, "SW140\\_E2E", null)) { while (r.next()) n++; }
            check(h, "getTables(null) inside a transaction finds the table", n >= 1, String.valueOf(n));
            try (ResultSet r = c.getMetaData().getSchemas()) { while (r.next()) { } }
            c.commit();
            check(h, "the transaction survives null-catalog metadata", rows(o).contains(14), rows(o).toString());
            // Outside a transaction the probe is cached; inside the next one it is reused.
            try (ResultSet r = c.getMetaData().getSchemas()) { while (r.next()) { } }
            exec(c, "INSERT INTO SW140_E2E VALUES (15)", false);
            try (ResultSet r = c.getMetaData().getSchemas()) { while (r.next()) { } }
            c.commit();
            check(h, "cached _xdb probe: the next transaction also commits", rows(o).contains(15), rows(o).toString());
        }
        // 9. Close with an open transaction: the server rolls it back.
        try (Connection c = DriverManager.getConnection(url, props)) {
            c.setAutoCommit(false);
            exec(c, "INSERT INTO SW140_E2E VALUES (16)", false);
        }
        check(h, "close() with an open transaction: rolled back", !rows(o).contains(16), rows(o).toString());
    }

    static void exec(Connection c, String sql, boolean quiet) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); }
        catch (SQLException e) { if (!quiet) throw e; }
    }

    static int count(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) { r.next(); return r.getInt(1); }
    }

    static List<Integer> rows(Connection o) throws SQLException {
        List<Integer> out = new ArrayList<>();
        try (Statement s = o.createStatement(); ResultSet r = s.executeQuery("SELECT a FROM SW140_E2E WHERE a < 12 OR a > 12 ORDER BY a")) {
            while (r.next()) out.add(r.getInt(1));
        }
        return out;
    }

    interface Action { void run() throws Exception; }

    static void sqlState(String h, String what, String want, Action a) {
        try { a.run(); fail(h, what + ": no exception"); }
        catch (SQLException e) { check(h, what + " throws " + want, want.equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage()); }
        catch (Exception e) { fail(h, what + ": " + e); }
    }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("[ok] [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("[FAIL] [" + h + "] " + what); }
}
