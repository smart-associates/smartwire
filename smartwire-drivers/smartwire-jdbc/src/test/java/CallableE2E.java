import java.sql.*;
import java.util.*;

/**
 * Live proof for #137: CallableStatement runs NZPLSQL procedures, and
 * DatabaseMetaData lists them.
 *
 *   SMARTWIRE_TEST_HOSTS     comma-separated appliances
 *   SMARTWIRE_TEST_USER      NPS user
 *   SMARTWIRE_TEST_PASSWORD  password, or
 *   SMARTWIRE_TEST_KERBEROS  1 = use the ticket in KRB5CCNAME
 *   SMARTWIRE_TEST_DB        a database where the user may CREATE PROCEDURE,
 *                            CREATE TABLE and TEMP TABLE (default SWTEST)
 *
 * The test creates SW137_* procedures and one table in that database and
 * drops them at the end. The cross-database rows connect to SYSTEM.
 * Exit: 0 all passed, 1 a check failed, 2 a variable is missing.
 */
public class CallableE2E {
    static int failed = 0, passed = 0;

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD");
        boolean krb = "1".equals(System.getenv("SMARTWIRE_TEST_KERBEROS"));
        String db = Optional.ofNullable(System.getenv("SMARTWIRE_TEST_DB")).orElse("SWTEST");
        if (hosts == null || user == null || (!krb && pwd == null)) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1");
            System.exit(2);
        }
        for (String h : hosts.split(",")) {
            Properties p = new Properties();
            if (!krb) p.setProperty("password", pwd);
            String tail = "?user=" + user + (krb ? "&kerberos=true" : "");
            try (Connection c = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/" + db + tail, p)) {
                setup(c);
                try {
                    run(h, c, db);
                    try (Connection sys = DriverManager.getConnection("jdbc:smartwire://" + h + ":5480/SYSTEM" + tail, p)) {
                        crossDatabase(h, sys, db);
                    }
                } finally {
                    teardown(c);
                }
            } catch (Exception e) {
                fail(h, "connection or unexpected error: " + e);
            }
        }
        System.out.println("CallableE2E: " + passed + " passed, " + failed + " failed");
        System.exit(failed > 0 ? 1 : 0);
    }

    static final String[] DDL = {
        "CREATE OR REPLACE PROCEDURE SW137_ADD(INTEGER, INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RETURN $1 + $2; END; END_PROC",
        "CREATE OR REPLACE PROCEDURE SW137_ECHO(VARCHAR(100)) RETURNS VARCHAR(100) LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RETURN 'x' || $1; END; END_PROC",
        "CREATE OR REPLACE PROCEDURE SW137_NUM(NUMERIC(10,2), DATE) RETURNS NUMERIC(12,2) LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RETURN $1 * 2; END; END_PROC",
        "CREATE OR REPLACE PROCEDURE SW137_NOARG() RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RAISE NOTICE 'sw137 notice'; RETURN 7; END; END_PROC",
        "CREATE OR REPLACE PROCEDURE SW137_FAIL() RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RAISE EXCEPTION 'sw137 boom'; END; END_PROC",
        "CREATE TABLE SW137_SRC (a INTEGER, b VARCHAR(10))",
        "INSERT INTO SW137_SRC VALUES (1, 'one')",
        "INSERT INTO SW137_SRC VALUES (2, 'two')",
        "CREATE OR REPLACE PROCEDURE SW137_REF() RETURNS REFTABLE(SW137_SRC) LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN EXECUTE IMMEDIATE 'INSERT INTO ' || REFTABLENAME || ' SELECT * FROM SW137_SRC'; RETURN REFTABLE; END; END_PROC",
        "CREATE OR REPLACE PROCEDURE SW137_VAR(VARARGS) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RETURN PROC_ARGUMENT_TYPES.count; END; END_PROC",
        "CREATE OR REPLACE PROCEDURE SW137_ANY(CHARACTER VARYING(ANY)) RETURNS CHARACTER VARYING(ANY) LANGUAGE NZPLSQL AS BEGIN_PROC\n"
            + "BEGIN RETURN $1; END; END_PROC",
    };

    static void setup(Connection c) throws SQLException {
        teardown(c);
        try (Statement s = c.createStatement()) { for (String d : DDL) s.execute(d); }
    }

    static void teardown(Connection c) {
        String[] drops = {"DROP PROCEDURE SW137_ADD(INTEGER, INTEGER)", "DROP PROCEDURE SW137_ECHO(VARCHAR(100))",
            "DROP PROCEDURE SW137_NUM(NUMERIC(10,2), DATE)", "DROP PROCEDURE SW137_NOARG()",
            "DROP PROCEDURE SW137_FAIL()", "DROP PROCEDURE SW137_REF()", "DROP TABLE SW137_SRC",
            "DROP PROCEDURE SW137_VAR(VARARGS)", "DROP PROCEDURE SW137_ANY(CHARACTER VARYING(ANY))"};
        for (String d : drops) {
            try (Statement s = c.createStatement()) { s.execute(d); } catch (SQLException ignored) {
                // Absent before the first run: nothing to drop.
            }
        }
    }

    static void run(String h, Connection c, String db) throws SQLException {
        // 1. {? = call} return value, and the result set keeps its own cursor.
        try (CallableStatement cs = c.prepareCall("{? = call SW137_ADD(?, ?)}")) {
            cs.registerOutParameter(1, Types.INTEGER);
            cs.setInt(2, 2); cs.setInt(3, 3);
            boolean rs = cs.execute();
            check(h, "{? = call ADD(2,3)} getInt(1) = 5", cs.getInt(1) == 5, String.valueOf(cs.getInt(1)));
            check(h, "{? = call} wasNull false", !cs.wasNull(), "");
            check(h, "{? = call} getObject(1) is Integer 5", Integer.valueOf(5).equals(cs.getObject(1)), String.valueOf(cs.getObject(1)));
            ResultSet r = cs.getResultSet();
            check(h, "{? = call} result set still has the row", rs && r.next() && r.getInt(1) == 5, "");
            // Re-execute: the return value must follow the new arguments.
            cs.setInt(2, -10); cs.setInt(3, 4);
            cs.execute();
            check(h, "re-execute ADD(-10,4) = -6", cs.getInt(1) == -6, String.valueOf(cs.getInt(1)));
            cs.setInt(2, 1); cs.setInt(3, 1);
            check(h, "executeUpdate on a call does not throw, return value set",
                cs.executeUpdate() >= 0 && cs.getInt(1) == 2, String.valueOf(cs.getInt(1)));
        }
        // 2. Text, quoting, NULL return.
        try (CallableStatement cs = c.prepareCall("{? = call SW137_ECHO(?)}")) {
            cs.registerOutParameter(1, Types.VARCHAR);
            String evil = "a'); DROP TABLE SW137_SRC; --";
            cs.setString(2, evil);
            cs.execute();
            check(h, "ECHO returns the quoted text unchanged", ("x" + evil).equals(cs.getString(1)), cs.getString(1));
            cs.setNull(2, Types.VARCHAR);
            cs.execute();
            check(h, "ECHO(NULL) returns SQL NULL", cs.getString(1) == null && cs.wasNull(), String.valueOf(cs.getString(1)));
        }
        check(h, "the injected DROP did not run", count(c, "SELECT COUNT(*) FROM SW137_SRC") == 2, "");
        // 3. NUMERIC and DATE arguments; schema-qualified and catalog-qualified names.
        try (CallableStatement cs = c.prepareCall("{? = call " + db + ".ADMIN.SW137_NUM(?, ?)}")) {
            cs.setBigDecimal(2, new java.math.BigDecimal("12.34"));
            cs.setDate(3, java.sql.Date.valueOf("2026-12-07"));
            cs.execute();
            check(h, "NUM(12.34, date) via DB.SCHEMA.name = 24.68",
                new java.math.BigDecimal("24.68").compareTo(cs.getBigDecimal(1)) == 0, String.valueOf(cs.getBigDecimal(1)));
        }
        try (CallableStatement cs = c.prepareCall("{? = call " + db + "..SW137_ADD(?, ?)}")) {
            cs.setInt(2, 40); cs.setInt(3, 2);
            cs.execute();
            check(h, "ADD via DB..name = 42", cs.getInt(1) == 42, String.valueOf(cs.getInt(1)));
        }
        // 4. {call} with and without parentheses; the procedure result is a result set.
        for (String sql : new String[]{"{call SW137_NOARG()}", "{call SW137_NOARG}", "call SW137_NOARG()"}) {
            try (CallableStatement cs = c.prepareCall(sql); ResultSet r = cs.executeQuery()) {
                check(h, sql + " executeQuery row = 7", r.next() && r.getInt(1) == 7, "");
            }
        }
        // 5. REFTABLE procedure: the rows come back as the result set.
        try (CallableStatement cs = c.prepareCall("{call SW137_REF()}"); ResultSet r = cs.executeQuery()) {
            List<String> rows = new ArrayList<>();
            while (r.next()) rows.add(r.getInt(1) + ":" + r.getString(2));
            Collections.sort(rows);
            check(h, "REFTABLE procedure returns its rows", rows.equals(List.of("1:one", "2:two")), rows.toString());
        }
        // 5b. {? = call} on a REFTABLE procedure must not read a table cell as the return value.
        try (CallableStatement cs = c.prepareCall("{? = call SW137_REF()}")) {
            cs.execute();
            fail(h, "{? = call REFTABLE} accepted, getObject(1) = " + cs.getObject(1));
        } catch (SQLException e) {
            check(h, "{? = call REFTABLE} refused (21000)", "21000".equals(e.getSQLState()), e.getSQLState() + " " + e.getMessage());
        }
        // 5c. VARARGS and (ANY) arguments.
        try (CallableStatement cs = c.prepareCall("{? = call SW137_VAR(?, ?, ?)}")) {
            cs.setInt(2, 1); cs.setString(3, "a"); cs.setBigDecimal(4, new java.math.BigDecimal("2.5"));
            cs.execute();
            check(h, "VARARGS call with 3 arguments = 3", cs.getInt(1) == 3, String.valueOf(cs.getInt(1)));
        }
        try (CallableStatement cs = c.prepareCall("{? = call SW137_ANY(?)}")) {
            cs.setString(2, "abc");
            cs.execute();
            check(h, "VARCHAR(ANY) call returns its argument", "abc".equals(cs.getString(1)), cs.getString(1));
            // 5d. A Statement-form execute on the same object drops the return value.
            cs.execute("SELECT 1");
            try { cs.getString(1); fail(h, "return value kept after execute(String)"); }
            catch (SQLException e) { check(h, "execute(String) drops the return value", true, ""); }
            cs.execute();
            cs.close();
            try { cs.getString(1); fail(h, "getter after close returned a value"); }
            catch (SQLException e) { check(h, "getter after close throws", true, ""); }
        }
        // 6. Errors.
        try (CallableStatement cs = c.prepareCall("{call SW137_FAIL()}")) {
            cs.execute();
            fail(h, "RAISE EXCEPTION did not throw");
        } catch (SQLException e) {
            check(h, "RAISE EXCEPTION throws with the server text", String.valueOf(e.getMessage()).contains("sw137 boom"), e.getMessage());
        }
        try (CallableStatement cs = c.prepareCall("{call SW137_ADD(?, ?)}")) {
            cs.registerOutParameter(2, Types.INTEGER);
            fail(h, "registerOutParameter(2) accepted");
        } catch (SQLFeatureNotSupportedException e) {
            check(h, "OUT on an argument is refused", true, "");
        }
        try (CallableStatement cs = c.prepareCall("{call SW137_ADD(?)}")) {
            cs.setInt(1, 1);
            cs.execute();
            fail(h, "wrong argument count did not throw");
        } catch (SQLException e) {
            check(h, "wrong argument count throws the server error", String.valueOf(e.getMessage()).contains("does not exist"), e.getMessage());
        }
        // 7. Metadata in the connected database.
        DatabaseMetaData md = c.getMetaData();
        check(h, "supportsStoredProcedures", md.supportsStoredProcedures(), "");
        Map<String, String[]> procs = new TreeMap<>();
        try (ResultSet r = md.getProcedures(null, null, "SW137\\_%")) {
            while (r.next()) procs.put(r.getString("PROCEDURE_NAME"), new String[]{r.getString("PROCEDURE_CAT"),
                r.getString("PROCEDURE_SCHEM"), r.getString("PROCEDURE_TYPE"), r.getString("SPECIFIC_NAME")});
        }
        check(h, "getProcedures lists the 8 SW137 procedures", procs.keySet().equals(new TreeSet<>(List.of(
            "SW137_ADD", "SW137_ECHO", "SW137_NUM", "SW137_NOARG", "SW137_FAIL", "SW137_REF", "SW137_VAR", "SW137_ANY"))),
            procs.keySet().toString());
        try (ResultSet r = md.getProcedures(db, null, "SW137\\_VAR")) {
            check(h, "VARARGS procedure: REMARKS says VARARGS", r.next() && "VARARGS".equals(r.getString("REMARKS")), "");
        }
        String[] add = procs.get("SW137_ADD");
        check(h, "SW137_ADD row: catalog, schema, returns-result, signature", add != null
            && db.equalsIgnoreCase(add[0]) && "ADMIN".equals(add[1])
            && String.valueOf(DatabaseMetaData.procedureReturnsResult).equals(add[2])
            && "SW137_ADD(INTEGER, INTEGER)".equals(add[3]), add == null ? "missing" : Arrays.toString(add));
        List<String> cols = new ArrayList<>();
        try (ResultSet r = md.getProcedureColumns(db, null, "SW137_NUM", null)) {
            while (r.next()) cols.add(r.getString("COLUMN_NAME") + "/" + r.getInt("COLUMN_TYPE") + "/" + r.getInt("DATA_TYPE")
                + "/" + r.getString("PRECISION") + "/" + r.getString("SCALE") + "/" + r.getInt("ORDINAL_POSITION"));
        }
        List<String> wantCols = List.of(
            "RETURN_VALUE/" + DatabaseMetaData.procedureColumnReturn + "/" + Types.NUMERIC + "/12/2/0",
            "$1/" + DatabaseMetaData.procedureColumnIn + "/" + Types.NUMERIC + "/10/2/1",
            "$2/" + DatabaseMetaData.procedureColumnIn + "/" + Types.DATE + "/null/null/2");
        check(h, "getProcedureColumns(SW137_NUM)", cols.equals(wantCols), cols + " vs " + wantCols);
        cols.clear();
        try (ResultSet r = md.getProcedureColumns(db, null, "SW137_ECHO", "$%")) {
            while (r.next()) cols.add(r.getString("COLUMN_NAME") + "/" + r.getString("TYPE_NAME") + "/" + r.getString("LENGTH"));
        }
        check(h, "getProcedureColumns(SW137_ECHO, $%) = the argument only",
            cols.equals(List.of("$1/CHARACTER VARYING(100)/100")), cols.toString());
        // Every numeric column must read with getInt, also for REFTABLE and (ANY).
        cols.clear();
        try (ResultSet r = md.getProcedureColumns(db, null, "SW137\\_%", null)) {
            while (r.next()) {
                r.getInt("PRECISION"); r.getInt("LENGTH"); r.getInt("SCALE"); r.getInt("CHAR_OCTET_LENGTH");
                if (r.getString("PROCEDURE_NAME").equals("SW137_REF") || r.getString("PROCEDURE_NAME").equals("SW137_ANY"))
                    cols.add(r.getString("PROCEDURE_NAME") + "/" + r.getString("COLUMN_NAME") + "/" + r.getInt("COLUMN_TYPE")
                        + "/" + r.getString("PRECISION"));
            }
        } catch (RuntimeException e) {
            fail(h, "getInt on a numeric metadata column threw " + e);
        }
        List<String> wantAny = List.of(
            "SW137_ANY/RETURN_VALUE/" + DatabaseMetaData.procedureColumnReturn + "/null",
            "SW137_ANY/$1/" + DatabaseMetaData.procedureColumnIn + "/null",
            "SW137_REF/RETURN_VALUE/" + DatabaseMetaData.procedureColumnResult + "/null");
        check(h, "REFTABLE is a result column; (ANY) and REFTABLE have no size", cols.equals(wantAny), cols + " vs " + wantAny);
    }

    /** From SYSTEM: the procedures of another database, by name and with a null catalog. */
    static void crossDatabase(String h, Connection sys, String db) throws SQLException {
        DatabaseMetaData md = sys.getMetaData();
        Set<String> named = new TreeSet<>(), all = new TreeSet<>();
        try (ResultSet r = md.getProcedures(db, null, "SW137\\_ADD")) {
            while (r.next()) named.add(r.getString("PROCEDURE_CAT") + "." + r.getString("PROCEDURE_NAME"));
        }
        check(h, "SYSTEM: getProcedures(" + db + ") finds SW137_ADD", named.equals(Set.of(db + ".SW137_ADD")), named.toString());
        try (ResultSet r = md.getProcedures(null, null, "SW137\\_ADD")) {
            while (r.next()) all.add(r.getString("PROCEDURE_CAT") + "." + r.getString("PROCEDURE_NAME"));
        }
        check(h, "SYSTEM: getProcedures(null) reads every database", all.contains(db + ".SW137_ADD"), all.toString());
        try (CallableStatement cs = sys.prepareCall("{? = call " + db + "..SW137_ADD(?, ?)}")) {
            cs.setInt(2, 1); cs.setInt(3, 2);
            cs.execute();
            check(h, "SYSTEM: {? = call " + db + "..SW137_ADD} = 3", cs.getInt(1) == 3, String.valueOf(cs.getInt(1)));
        }
    }

    static int count(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) { r.next(); return r.getInt(1); }
    }

    static void check(String h, String what, boolean ok, String detail) {
        if (ok) { passed++; System.out.println("[ok] [" + h + "] " + what); }
        else fail(h, what + ": " + detail);
    }

    static void fail(String h, String what) { failed++; System.out.println("[FAIL] [" + h + "] " + what); }
}
