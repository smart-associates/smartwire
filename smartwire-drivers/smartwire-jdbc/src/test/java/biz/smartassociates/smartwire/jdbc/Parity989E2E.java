package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.ArrayList;
import java.util.List;
import javax.sql.ConnectionEvent;
import javax.sql.ConnectionEventListener;
import javax.sql.PooledConnection;

/**
 * Live proof for #989: SmartWireDataSource, SmartWireConnectionPoolDataSource
 * (logical handle close: rollback, drain of an open set, reuse, #1031 session
 * restore) and the CallableStatement batch; #1024: JSON, JSONB and JSONPATH
 * on NPS 11.x. Objects I989_T, I989_P, I989_FAIL, I989_REF and the schema
 * I989_S are dropped at the end. Small data only (NPS 7.2 is fragile); every
 * answer is read to its end, and no connection closes under a query.
 * Env: SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB (a scratch database).
 */
public class Parity989E2E {
    static int failed, passed;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        String db = System.getenv("SMARTWIRE_TEST_DB");
        if (hosts == null || user == null || pwd == null || db == null) { System.out.println("set SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD, _DB"); System.exit(2); }
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "appliance " + (++n);
            SmartWireDataSource ds = new SmartWireDataSource();
            ds.setServerName(h);
            ds.setDatabaseName(db);
            ds.setUser(user);
            ds.setPassword(pwd);
            ds.setLoginTimeout(30);
            try (Connection c = ds.getConnection()) {
                try {
                    setup(c);
                    dataSource(label, ds, h, db, user, pwd);
                    pool(label, h, db, user, pwd);
                    poolSession(label, c, h, db, user, pwd);
                    json(label, c);
                    callableBatch(label, c);
                } finally { cleanup(c); }
            } catch (SQLException e) {
                check(label, "run: " + e.getSQLState() + " " + e.getMessage(), false);
            }
        }
        System.out.println("Parity989E2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }

    static void setup(Connection c) throws SQLException {
        cleanup(c);
        exec(c, "CREATE TABLE I989_T (A INTEGER)");
        exec(c, "CREATE OR REPLACE PROCEDURE I989_P(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN INSERT INTO I989_T VALUES ($1); RETURN $1; END; END_PROC");
        exec(c, "CREATE OR REPLACE PROCEDURE I989_FAIL(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RAISE EXCEPTION 'i989 boom %', $1; END; END_PROC");
        exec(c, "CREATE OR REPLACE PROCEDURE I989_REF() RETURNS REFTABLE(I989_T) LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN EXECUTE IMMEDIATE 'INSERT INTO ' || REFTABLENAME || ' VALUES (1)'; "
            + "EXECUTE IMMEDIATE 'INSERT INTO ' || REFTABLENAME || ' VALUES (2)'; RETURN REFTABLE; END; END_PROC");
    }

    static void cleanup(Connection c) {
        for (String s : new String[]{"DROP PROCEDURE I989_P(INTEGER)", "DROP PROCEDURE I989_FAIL(INTEGER)",
                "DROP PROCEDURE I989_REF()", "DROP TABLE I989_T IF EXISTS", "DROP SCHEMA I989_S RESTRICT", "DROP TABLE I989_RO IF EXISTS", "DROP TABLE I989_J IF EXISTS"}) {
            try { exec(c, s); } catch (SQLException ignore) { /* not there */ }
        }
    }

    static void dataSource(String label, SmartWireDataSource ds, String h, String db, String user, String pwd) throws SQLException {
        try (Connection c = ds.getConnection(); Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT CURRENT_USER, CURRENT_CATALOG")) {
            rs.next();
            check(label, "DataSource serverName/databaseName: user " + rs.getString(1) + ", database " + rs.getString(2),
                user.equalsIgnoreCase(rs.getString(1)) && db.equalsIgnoreCase(rs.getString(2)));
        }
        SmartWireDataSource u = new SmartWireDataSource();
        u.setUrl("jdbc:smartwire://" + h + ":5480/" + db);
        u.setUser("I989_NOSUCHUSER");
        // getConnection(user, password) replaces the bean user.
        try (Connection c = u.getConnection(user, pwd); Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT CURRENT_USER")) {
            rs.next();
            check(label, "DataSource url + getConnection(user, password)", user.equalsIgnoreCase(rs.getString(1)));
        }
        try (Connection c = u.getConnection()) {
            check(label, "a bean user that does not exist must fail", false);
        } catch (SQLException e) {
            check(label, "a bean user that does not exist fails: " + e.getSQLState(), e.getSQLState() != null);
        }
    }

    static final class Events implements ConnectionEventListener {
        final List<String> got = new ArrayList<>();
        @Override public void connectionClosed(ConnectionEvent e) { got.add("closed"); }
        @Override public void connectionErrorOccurred(ConnectionEvent e) { got.add("error " + e.getSQLException().getSQLState()); }
    }

    static void pool(String label, String h, String db, String user, String pwd) throws SQLException {
        SmartWireConnectionPoolDataSource cpds = new SmartWireConnectionPoolDataSource();
        cpds.setServerName(h);
        cpds.setDatabaseName(db);
        cpds.setUser(user);
        cpds.setPassword(pwd);
        PooledConnection pc = cpds.getPooledConnection();
        Events ev = new Events();
        pc.addConnectionEventListener(ev);
        try {
            // Handle 1: work in a transaction, then close the handle without commit.
            Connection h1 = pc.getConnection();
            h1.setAutoCommit(false);
            try (Statement s = h1.createStatement()) { s.executeUpdate("INSERT INTO I989_T VALUES (101)"); }
            h1.close();
            check(label, "pool: connectionClosed after the handle close: " + ev.got, ev.got.equals(List.of("closed")));
            // Handle 2: the insert of handle 1 is rolled back, auto-commit is on.
            Connection h2 = pc.getConnection();
            check(label, "pool: the next handle has auto-commit on", h2.getAutoCommit());
            check(label, "pool: the uncommitted insert of handle 1 is rolled back", count(h2, "SELECT COUNT(*) FROM I989_T WHERE A = 101") == 0);
            // An open streamed set at the handle close: drained, the socket stays.
            try (Statement s = h2.createStatement()) { s.executeUpdate("INSERT INTO I989_T SELECT 200 + X FROM (SELECT 1 AS X UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5) T"); }
            Statement s = h2.createStatement();
            s.setFetchSize(1);
            ResultSet rs = s.executeQuery("SELECT A FROM I989_T WHERE A > 200 ORDER BY A");
            check(label, "pool: the first streamed row", rs.next() && rs.getInt(1) == 201);
            h2.close();
            check(label, "pool: the handle close closed its statement", s.isClosed());
            Connection h3 = pc.getConnection();
            check(label, "pool: the third handle runs on the same connection", count(h3, "SELECT COUNT(*) FROM I989_T WHERE A > 200") == 5);
            h3.close();
            check(label, "pool: three connectionClosed events, no error: " + ev.got, ev.got.equals(List.of("closed", "closed", "closed")));
        } finally {
            pc.close();
        }
    }

    /**
     * #1031 S2: read-only, catalog, schema and ApplicationName that a handle
     * set through the Connection API are back to the first values for the
     * next handle. The schema check needs CREATE SCHEMA; without the
     * privilege it is printed as SKIP, not counted.
     */
    static void poolSession(String label, Connection c, String h, String db, String user, String pwd) throws SQLException {
        // A schema to switch to: I989_S, or else another schema of the database.
        String other = null;
        try { exec(c, "CREATE SCHEMA I989_S"); other = "I989_S"; }
        catch (SQLException e) {
            try (Statement s = c.createStatement();
                 ResultSet rs = s.executeQuery("SELECT SCHEMA FROM _V_SCHEMA WHERE SCHEMA <> CURRENT_SCHEMA ORDER BY SCHEMA LIMIT 1")) {
                if (rs.next()) other = rs.getString(1).trim();
            } catch (SQLException e2) { /* no schema list: the check is skipped below */ }
            if (other == null) System.out.println("  SKIP " + label + ": pool schema restore (CREATE SCHEMA: " + e.getSQLState() + ", no other schema)");
        }
        boolean haveSchema = other != null;
        SmartWireConnectionPoolDataSource cpds = new SmartWireConnectionPoolDataSource();
        cpds.setServerName(h);
        cpds.setDatabaseName(db);
        cpds.setUser(user);
        cpds.setPassword(pwd);
        PooledConnection pc = cpds.getPooledConnection();
        Events ev = new Events();
        pc.addConnectionEventListener(ev);
        try {
            Connection h1 = pc.getConnection();
            String cat0 = text(h1, "SELECT CURRENT_CATALOG"), schema0 = text(h1, "SELECT CURRENT_SCHEMA");
            String app0 = h1.getClientInfo("ApplicationName");
            // NPS refuses SET CATALOG in a read-only session: the catalog first.
            h1.setCatalog("SYSTEM");
            check(label, "pool session: setCatalog(SYSTEM) works on handle 1", "SYSTEM".equalsIgnoreCase(text(h1, "SELECT CURRENT_CATALOG")));
            // (before setReadOnly: NPS refuses SET SCHEMA in a read-only session)
            // #1031 MUST-1: a schema in the other database. The close must restore
            // the schema of the FIRST database, not the one of SYSTEM.
            h1.setSchema("ADMIN");
            check(label, "pool session: setSchema(ADMIN) in SYSTEM works", "ADMIN".equalsIgnoreCase(text(h1, "SELECT CURRENT_SCHEMA")));
            h1.setReadOnly(true);
            try (Statement s = h1.createStatement()) {
                s.executeUpdate("CREATE TABLE I989_RO (A INTEGER)");
                check(label, "pool session: a read-only handle must not write", false);
            } catch (SQLException e) {
                check(label, "pool session: the read-only handle cannot write (" + e.getSQLState() + ")", true);
            }
            h1.setClientInfo("ApplicationName", "I989_APP");
            h1.close();
            Connection h2 = pc.getConnection();
            check(label, "pool session: the next handle is not read-only", !h2.isReadOnly());
            check(label, "pool session: the next handle is in " + cat0, cat0.equalsIgnoreCase(text(h2, "SELECT CURRENT_CATALOG")));
            check(label, "pool session: the schema after the catalog restore is " + schema0, schema0.equalsIgnoreCase(text(h2, "SELECT CURRENT_SCHEMA")));
            check(label, "pool session: the ApplicationName is back to " + app0,
                java.util.Objects.equals(app0, h2.getClientInfo("ApplicationName")));
            try (Statement s = h2.createStatement()) {
                check(label, "pool session: the next handle writes again", s.executeUpdate("INSERT INTO I989_T VALUES (302)") == 1);
            }
            if (haveSchema) {
                h2.setSchema(other);
                check(label, "pool session: setSchema(" + other + ") works on handle 2", other.equalsIgnoreCase(text(h2, "SELECT CURRENT_SCHEMA")));
            }
            h2.close();
            Connection h3 = pc.getConnection();
            check(label, "pool session: handle 3 is in schema " + schema0, schema0.equalsIgnoreCase(text(h3, "SELECT CURRENT_SCHEMA")));
            h3.close();
            check(label, "pool session: three connectionClosed events, no error: " + ev.got, ev.got.equals(List.of("closed", "closed", "closed")));
        } finally {
            pc.close();
        }
    }

    /** #1024: SET CLIENT_VERSION at login: NPS 11.x sends JSON, JSONB and JSONPATH. NPS 7.2 has no JSON type: the login and a query are the check. */
    static void json(String label, Connection c) throws SQLException {
        String v = text(c, "SELECT VERSION()");
        boolean json72 = false;
        try (ResultSet ti = c.getMetaData().getTypeInfo()) {
            while (ti.next()) if (ti.getString("TYPE_NAME").startsWith("JSON")) json72 = true;
        }
        if (v.contains("Release 7.")) {
            check(label, "CLIENT_VERSION: the login works on " + v, text(c, "SELECT 1").equals("1"));
            check(label, "#1044: getTypeInfo on NPS 7.2 lists no JSON type", !json72);
            return;
        }
        // #1044: getTypeInfo and getColumns name the JSON types.
        java.util.Map<String, Integer> info = new java.util.HashMap<>();
        try (ResultSet ti = c.getMetaData().getTypeInfo()) {
            while (ti.next()) info.put(ti.getString("TYPE_NAME"), ti.getInt("DATA_TYPE"));
        }
        check(label, "#1044: getTypeInfo lists JSON, JSONB, JSONPATH as LONGNVARCHAR",
            Integer.valueOf(Types.LONGNVARCHAR).equals(info.get("JSON")) && Integer.valueOf(Types.LONGNVARCHAR).equals(info.get("JSONB"))
            && Integer.valueOf(Types.LONGNVARCHAR).equals(info.get("JSONPATH")));
        exec(c, "CREATE TABLE I989_J (ID INTEGER, J JSON)");
        try {
            exec(c, "INSERT INTO I989_J VALUES (1, '{\"k\":\"v\"}')");
            try (ResultSet col = c.getMetaData().getColumns(null, null, "I989_J", "J")) {
                check(label, "#1044: getColumns of a JSON column", col.next() && "JSON".equals(col.getString("TYPE_NAME"))
                    && col.getInt("DATA_TYPE") == Types.LONGNVARCHAR);
            }
            try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery("SELECT J FROM I989_J")) {
                ResultSetMetaData md = rs.getMetaData();
                check(label, "#1044: a JSON table column: " + md.getColumnTypeName(1) + " " + md.getColumnType(1),
                    rs.next() && "JSON".equals(md.getColumnTypeName(1)) && md.getColumnType(1) == Types.LONGNVARCHAR
                    && rs.getObject(1) instanceof String && rs.getString(1).contains("\"k\""));
            }
        } finally { exec(c, "DROP TABLE I989_J IF EXISTS"); }
        try (Statement s = c.createStatement();
             ResultSet rs = s.executeQuery("SELECT '{\"a\":1}'::JSON AS J, '{\"a\":1}'::JSONB AS JB, '$.\"a\"'::JSONPATH AS JP, NULL::JSON AS JN")) {
            ResultSetMetaData md = rs.getMetaData();
            check(label, "CLIENT_VERSION: a JSON row", rs.next());
            check(label, "CLIENT_VERSION: JSON value " + rs.getString(1), rs.getString(1) != null && rs.getString(1).contains("\"a\""));
            check(label, "CLIENT_VERSION: JSONB value " + rs.getString(2), rs.getString(2) != null && rs.getString(2).contains("\"a\""));
            check(label, "CLIENT_VERSION: JSONPATH value " + rs.getString(3), rs.getString(3) != null && rs.getString(3).contains("a"));
            check(label, "CLIENT_VERSION: NULL JSON is null", rs.getString(4) == null && rs.wasNull());
            check(label, "#1044: type names " + md.getColumnTypeName(1) + ", " + md.getColumnTypeName(2) + ", " + md.getColumnTypeName(3),
                "JSON".equals(md.getColumnTypeName(1)) && "JSONB".equals(md.getColumnTypeName(2)) && "JSONPATH".equals(md.getColumnTypeName(3))
                && md.getColumnType(1) == Types.LONGNVARCHAR && "java.lang.String".equals(md.getColumnClassName(3)));
        } catch (SQLException e) {
            check(label, "CLIENT_VERSION: JSON types on " + v + ": " + e.getSQLState() + " " + e.getMessage(), false);
        }
    }

    static String text(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery(sql)) { rs.next(); return String.valueOf(rs.getString(1)).trim(); }
    }

    static void callableBatch(String label, Connection c) throws SQLException {
        exec(c, "DELETE FROM I989_T");
        try (CallableStatement cs = c.prepareCall("{call I989_P(?)}")) {
            for (int i = 1; i <= 3; i++) { cs.setInt(1, i); cs.addBatch(); }
            int[] n = cs.executeBatch();
            check(label, "callable batch: 3 counts of SUCCESS_NO_INFO " + java.util.Arrays.toString(n),
                n.length == 3 && n[0] == Statement.SUCCESS_NO_INFO && n[1] == Statement.SUCCESS_NO_INFO && n[2] == Statement.SUCCESS_NO_INFO);
            check(label, "callable batch: the 3 calls inserted their rows", count(c, "SELECT COUNT(*) FROM I989_T WHERE A IN (1, 2, 3)") == 3);
        }
        // A call that fails on the server: the counts of the calls before it.
        try (CallableStatement ok = c.prepareCall("{call I989_P(?)}")) {
            ok.setInt(1, 4); ok.addBatch();
            ok.setInt(1, 5); ok.addBatch();
            ok.executeBatch();
        }
        c.setAutoCommit(false);
        try (CallableStatement cs = c.prepareCall("CALL I989_FAIL(?)")) {
            cs.setInt(1, 9); cs.addBatch();
            try { cs.executeBatch(); check(label, "callable batch: a failing call must throw", false); }
            catch (BatchUpdateException e) {
                check(label, "callable batch: the server error " + e.getSQLState() + " " + e.getMessage(),
                    e.getUpdateCounts().length == 0 && e.getMessage().contains("i989 boom"));
            }
        } finally {
            c.rollback();
            c.setAutoCommit(true);
        }
        // A REFTABLE procedure returns a result set: the batch refuses it.
        try (CallableStatement cs = c.prepareCall("{call I989_REF()}")) {
            cs.addBatch();
            try { cs.executeBatch(); check(label, "callable batch: a REFTABLE call must throw", false); }
            catch (BatchUpdateException e) {
                check(label, "callable batch: REFTABLE refused with " + e.getSQLState(), "0A000".equals(e.getSQLState()));
            }
        }
        check(label, "callable batch: the connection stays usable", c.isValid(5));
    }

    static int count(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet rs = s.executeQuery(sql)) { rs.next(); return rs.getInt(1); }
    }

    static void exec(Connection c, String sql) throws SQLException {
        if (c == null) return;
        try (Statement s = c.createStatement()) { s.execute(sql); }
    }

    static void check(String label, String what, boolean ok) {
        System.out.println((ok ? "  PASS " : "  FAIL ") + label + ": " + what);
        if (ok) passed++; else failed++;
    }
}
