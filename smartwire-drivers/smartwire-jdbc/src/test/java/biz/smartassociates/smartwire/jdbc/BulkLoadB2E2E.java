package biz.smartassociates.smartwire.jdbc;

import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.LocalTime;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * Live proof of batch B2 of CATALOG-AND-LOAD.md (section 7.4) through this
 * driver, on each host:
 * <ol>
 *   <li>3 rows of every kind into a new table; the values come back.</li>
 *   <li>An existing table with VARCHAR (LATIN9) and NVARCHAR (UTF-8) columns.</li>
 *   <li>A CSV file with a header line.</li>
 *   <li>One bad row: maxErrors 0 fails the load, nothing is inserted, and the
 *       connection still works (the parser abort read on to 'Z'); maxErrors 1
 *       loads the good row and counts the bad row.</li>
 *   <li>Rollback: with auto-commit off, rollback() removes the table and the
 *       rows of the load.</li>
 *   <li>NULL, the empty string, a backslash, the delimiter, CR, LF and the
 *       NULL-marker text load back exactly.</li>
 *   <li>A plain lower-case table name with ß loads into the upper-case table.</li>
 *   <li>A plain dotted name is refused before any statement (42602).</li>
 * </ol>
 * Every object is ICX_JDBC_B2_* in the test database and is dropped at the
 * end; the test then checks that none is left.
 *
 * Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_DB,
 * SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD. Exit 0: pass on every host;
 * 1: a check failed; 2: a variable is missing. The output names no host.
 * Every file is tiny (NPS 7.2 restarts when a client closes its socket under
 * a running query); no statement is cancelled.
 */
public class BulkLoadB2E2E {
    static int failed, passed;

    static void check(String label, String what, boolean ok, String detail) {
        System.out.printf("%s %s %-70s %s%n", ok ? "ok  " : "FAIL", label, what, detail == null ? "" : detail);
        if (ok) passed++; else failed++;
    }

    static final List<String> DROPS = List.of("DROP TABLE ICX_JDBC_B2_NEW", "DROP TABLE ICX_JDBC_B2_EX", "DROP TABLE ICX_JDBC_B2_CSV",
        "DROP TABLE ICX_JDBC_B2_BAD", "DROP TABLE ICX_JDBC_B2_RB", "DROP TABLE ICX_JDBC_B2_SPEC", "DROP TABLE icx_jdbc_b2_straße",
        "DROP TABLE ICX_JDBC_B2_DOT");

    public static void main(String[] a) throws Exception {
        String hosts = System.getenv("SMARTWIRE_TEST_HOSTS"), user = System.getenv("SMARTWIRE_TEST_USER");
        String pwd = System.getenv("SMARTWIRE_TEST_PASSWORD"), db = System.getenv("SMARTWIRE_TEST_DB");
        if (hosts == null || user == null || pwd == null || db == null) {
            System.out.println("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
            System.exit(2);
        }
        int n = 0;
        for (String h : hosts.split(",")) {
            String label = "host " + (++n);
            SmartWireDataSource ds = new SmartWireDataSource();
            ds.setServerName(h.trim());
            ds.setDatabaseName(db);
            ds.setUser(user);
            ds.setPassword(pwd);
            try (Connection c = ds.getConnection()) {
                try {
                    run(label, c);
                } finally {
                    if (!c.getAutoCommit()) { c.rollback(); c.setAutoCommit(true); }
                    dropAll(c);
                    left(label, c);
                }
            } catch (Exception e) {
                e.printStackTrace(System.out);
                check(label, "connection or unexpected error", false, String.valueOf(e).split("\n")[0]);
            }
        }
        System.out.println("passed " + passed + ", failed " + failed);
        System.exit(failed == 0 ? 0 : 1);
    }

    static void exec(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement()) { s.execute(sql); }
    }

    static String one(Connection c, String sql) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) { return r.next() ? r.getString(1) : null; }
    }

    static List<List<Object>> all(Connection c, String sql) throws SQLException {
        List<List<Object>> out = new ArrayList<>();
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(sql)) {
            int n = r.getMetaData().getColumnCount();
            while (r.next()) {
                List<Object> row = new ArrayList<>();
                for (int i = 1; i <= n; i++) row.add(r.getObject(i));
                out.add(row);
            }
        }
        return out;
    }

    static void dropAll(Connection c) {
        for (String d : DROPS) {
            try { exec(c, d); } catch (SQLException ignore) { /* the object is not there: nothing to drop */ }
        }
    }

    static void left(String label, Connection c) throws SQLException {
        String count = one(c, "SELECT COUNT(*) FROM _v_objects WHERE objname LIKE 'ICX\\_JDBC\\_B2\\_%'");
        check(label, "no ICX_JDBC_B2_* object is left", "0".equals(count), count + " left");
    }

    static Object[] row(Object... v) { return v; }

    /** A list of rows. Arrays.asList(oneArray) would spread the values of one row. */
    static List<Object[]> rows(Object[]... r) { return Arrays.asList(r); }

    static void run(String label, Connection c) throws Exception {
        SmartWireLoad load = c.unwrap(SmartWireLoad.class);
        dropAll(c);

        // ---- 1. every kind into a new table ------------------------------------------------
        byte[] b1 = {1, (byte) 0x7C, (byte) 0xFF};   // a NUL byte is refused by value_refusals
        List<Object[]> kinds = Arrays.asList(
            row(true, 1, new BigDecimal("12.50"), 1.5d, "Café ß €", b1, LocalDate.of(2024, 2, 29), LocalTime.of(13, 45, 7),
                LocalDateTime.of(2024, 2, 29, 13, 45, 7, 123456000)),
            row(false, -9_000_000_000L, new BigDecimal("-0.25"), -2.25d, "日本語", new byte[0], LocalDate.of(1, 1, 1),
                LocalTime.of(0, 0), LocalDateTime.of(9999, 12, 31, 23, 59, 59)),
            row(null, null, null, null, null, null, null, null, null));
        SmartWireLoad.Result r = load.loadRows("ICX_JDBC_B2_NEW", kinds,
            new SmartWireLoad.Options().columns("B", "I", "D", "F", "T", "Y", "DT", "TM", "TS"));
        check(label, "new table: 3 sent, 3 inserted, created", r.getSent() == 3 && r.getInserted() == 3 && r.isCreated(), r.toString());
        String types = String.join(",", col(all(c, "SELECT format_type FROM _v_relation_column WHERE name = 'ICX_JDBC_B2_NEW' ORDER BY attnum")));
        check(label, "new table: the types come from type_rules",
            types.equals("BOOLEAN,BIGINT,NUMERIC(4,2),DOUBLE PRECISION,NATIONAL CHARACTER VARYING(8),BINARY VARYING(3),DATE,TIME,TIMESTAMP"),
            types);
        List<List<Object>> got = all(c, "SELECT B, I, D, F, T, Y, DT, TM, TS FROM ICX_JDBC_B2_NEW ORDER BY I NULLS LAST");
        check(label, "new table: row 1 comes back", got.size() == 3
            && Objects.equals(got.get(1).get(0), true) && ((Number) got.get(1).get(1)).longValue() == 1
            && new BigDecimal("12.50").compareTo((BigDecimal) got.get(1).get(2)) == 0
            && ((Number) got.get(1).get(3)).doubleValue() == 1.5 && "Café ß €".equals(got.get(1).get(4))
            && Arrays.equals(b1, (byte[]) got.get(1).get(5))
            && got.get(1).get(6).toString().equals("2024-02-29") && got.get(1).get(7).toString().equals("13:45:07")
            && got.get(1).get(8).toString().startsWith("2024-02-29 13:45:07.123456"), String.valueOf(got));
        check(label, "new table: row 2 (BIGINT, year 1 and 9999, UTF-8) comes back",
            ((Number) got.get(0).get(1)).longValue() == -9_000_000_000L && "日本語".equals(got.get(0).get(4))
            && got.get(0).get(6).toString().equals("0001-01-01") && got.get(0).get(8).toString().startsWith("9999-12-31 23:59:59"),
            String.valueOf(got.get(0)));
        boolean allNull = true;
        for (Object o : got.get(2)) allNull &= o == null;
        check(label, "new table: the NULL row comes back as NULL", allNull, String.valueOf(got.get(2)));

        // ---- 2. an existing table with VARCHAR and NVARCHAR ----------------------------------
        exec(c, "CREATE TABLE ICX_JDBC_B2_EX (I INTEGER, V VARCHAR(20), N NVARCHAR(20)) DISTRIBUTE ON RANDOM");
        r = load.loadRows("ICX_JDBC_B2_EX", rows(row(1, "€uro Š ž", "日本 ß"), row(2, "plain", "Ωμέγα"), row(3, null, "")),
            new SmartWireLoad.Options().columns("I", "V", "N"));
        check(label, "existing table: 3 inserted, not created", r.getInserted() == 3 && !r.isCreated(), r.toString());
        got = all(c, "SELECT I, V, N FROM ICX_JDBC_B2_EX ORDER BY I");
        check(label, "existing table: LATIN9 and UTF-8 values come back", got.size() == 3
            && "€uro Š ž".equals(got.get(0).get(1)) && "日本 ß".equals(got.get(0).get(2)) && "Ωμέγα".equals(got.get(1).get(2))
            && got.get(2).get(1) == null && "".equals(got.get(2).get(2)), String.valueOf(got));
        SQLException e = null;
        try { load.loadRows("ICX_JDBC_B2_EX", rows(row(4, "日本", "x")), new SmartWireLoad.Options().columns("I", "V", "N")); }
        catch (SQLException x) { e = x; }
        check(label, "existing table: a character that LATIN9 cannot hold is refused before the load",
            e != null && e.getMessage().contains("V") && "1".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B2_EX WHERE I = 1")),
            e == null ? "no error" : e.getSQLState() + " " + e.getMessage());

        // ---- 3. a CSV with a header ----------------------------------------------------------
        Path csv = Files.createTempFile("icx-jdbc-b2-", ".csv");
        try {
            Files.write(csv, "id,name,price\r\n1,\"a, b\",1.25\r\n2,\"\",2\r\n3,,3.5\r\n".getBytes(StandardCharsets.UTF_8));
            r = load.loadCsv("ICX_JDBC_B2_CSV", csv);
            check(label, "CSV: 3 inserted into a new table", r.getInserted() == 3 && r.isCreated(), r.toString());
            got = all(c, "SELECT ID, NAME, PRICE FROM ICX_JDBC_B2_CSV ORDER BY ID");
            check(label, "CSV: quoted delimiter, \"\" is empty, an empty field is NULL", got.size() == 3
                && "a, b".equals(got.get(0).get(1)) && "".equals(got.get(1).get(1)) && got.get(2).get(1) == null
                && new BigDecimal("3.5").compareTo(new BigDecimal(got.get(2).get(2).toString())) == 0, String.valueOf(got));
        } finally {
            Files.deleteIfExists(csv);
        }

        // ---- 4. one bad row: maxErrors 0 and 1 ------------------------------------------------
        exec(c, "CREATE TABLE ICX_JDBC_B2_BAD (I INTEGER, T VARCHAR(1)) DISTRIBUTE ON RANDOM");
        List<Object[]> oneBad = rows(row(1, "a"), row(2, "toolong"));
        e = null;
        try { load.loadRows("ICX_JDBC_B2_BAD", oneBad, new SmartWireLoad.Options().columns("I", "T")); }
        catch (SQLException x) { e = x; }
        check(label, "maxErrors 0: BadRowsException (22000) names row 2",
            e instanceof SmartWireLoad.BadRowsException && "22000".equals(e.getSQLState())
            && ((SmartWireLoad.BadRowsException) e).getBadRows().size() == 1
            && ((SmartWireLoad.BadRowsException) e).getBadRows().get(0).getRow() == 2, e == null ? "no error" : e.getMessage());
        check(label, "maxErrors 0: nothing is inserted", "0".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B2_BAD")), null);
        check(label, "maxErrors 0: the connection still works after the parser abort",
            !c.isClosed() && "1".equals(one(c, "SELECT 1")), null);
        r = load.loadRows("ICX_JDBC_B2_BAD", oneBad, new SmartWireLoad.Options().columns("I", "T").maxErrors(1));
        check(label, "maxErrors 1: 1 inserted, 1 rejected, the bad row is named",
            r.getInserted() == 1 && r.getRejected() == 1 && r.getBadRows().size() == 1 && r.getBadRows().get(0).getRow() == 2
            && "T".equals(r.getBadRows().get(0).getColumn()), r + " " + r.getBadRows());
        check(label, "maxErrors 1: the good row is in", "1".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B2_BAD WHERE I = 1")), null);

        // ---- 4b. rule 8 (no field value in the message) and rule 18 (a failed load in the caller's transaction) ----
        List<Object[]> secretBad = rows(row(3, "SeCrEtVaL"));
        e = null;
        try { load.loadRows("ICX_JDBC_B2_BAD", secretBad, new SmartWireLoad.Options().columns("I", "T")); }
        catch (SQLException x) { e = x; }
        check(label, "rule 8: the message of the bad-rows error holds no field value",
            e instanceof SmartWireLoad.BadRowsException && !e.getMessage().contains("SeCrEtVaL")
            && ((SmartWireLoad.BadRowsException) e).getBadRows().size() == 1, e == null ? "no error" : e.getMessage());
        c.setAutoCommit(false);
        e = null;
        try { load.loadRows("ICX_JDBC_B2_BAD", secretBad, new SmartWireLoad.Options().columns("I", "T")); }
        catch (SQLException x) { e = x; }
        SQLException ce = null;
        try { c.commit(); } catch (SQLException x) { ce = x; }
        check(label, "rule 18: a failed load in the caller's transaction: COMMIT throws (25P02 or 40000)",
            e != null && ce != null && ("25P02".equals(ce.getSQLState()) || "40000".equals(ce.getSQLState())),
            ce == null ? "COMMIT passed" : ce.getSQLState() + " " + ce.getMessage());
        c.rollback();
        c.setAutoCommit(true);
        check(label, "rule 18: after ROLLBACK the connection works and the table is unchanged",
            "1".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B2_BAD")), null);

        // ---- 5. rollback ------------------------------------------------------------------------
        c.setAutoCommit(false);
        r = load.loadRows("ICX_JDBC_B2_RB", rows(row(1), row(2)), new SmartWireLoad.Options().columns("X"));
        check(label, "rollback: the load in the caller's transaction", r.getInserted() == 2 && r.isCreated(), r.toString());
        check(label, "rollback: the rows are visible before rollback()", "2".equals(one(c, "SELECT COUNT(*) FROM ICX_JDBC_B2_RB")), null);
        c.rollback();
        c.setAutoCommit(true);
        check(label, "rollback: rollback() removes the table of the load",
            "0".equals(one(c, "SELECT COUNT(*) FROM _v_table WHERE tablename = 'ICX_JDBC_B2_RB'")), null);

        // ---- 6. the special texts ---------------------------------------------------------------
        String[] spec = {null, "", "\\", "|", "a\rb", "a\nb", "\\N", "NULL", "x\r\n|\\y"};
        List<Object[]> specRows = new ArrayList<>();
        for (int i = 0; i < spec.length; i++) specRows.add(row(i, spec[i], spec[i]));
        exec(c, "CREATE TABLE ICX_JDBC_B2_SPEC (I INTEGER, V VARCHAR(20), N NVARCHAR(20)) DISTRIBUTE ON RANDOM");
        r = load.loadRows("ICX_JDBC_B2_SPEC", specRows, new SmartWireLoad.Options().columns("I", "V", "N"));
        got = all(c, "SELECT I, V, N FROM ICX_JDBC_B2_SPEC ORDER BY I");
        boolean same = r.getInserted() == spec.length && got.size() == spec.length;
        StringBuilder diff = new StringBuilder();
        for (int i = 0; same && i < spec.length; i++) {
            if (!Objects.equals(spec[i], got.get(i).get(1)) || !Objects.equals(spec[i], got.get(i).get(2))) {
                same = false;
                diff.append("row ").append(i).append(": ").append(got.get(i));
            }
        }
        check(label, "NULL, '', \\, |, CR, LF, \\N and NULL text load back exactly (VARCHAR and NVARCHAR)", same, diff.toString());

        // ---- 7. a plain lower-case name with ß ----------------------------------------------------
        r = load.loadRows("icx_jdbc_b2_straße", rows(row(7)), new SmartWireLoad.Options().columns("x"));
        check(label, "ß: the plain name loads into the upper-case table ICX_JDBC_B2_STRAßE",
            r.getTable().endsWith(".\"ICX_JDBC_B2_STRAßE\"") && "1".equals(one(c, "SELECT COUNT(*) FROM _v_table WHERE tablename = 'ICX_JDBC_B2_STRAßE'"))
            && "7".equals(one(c, "SELECT X FROM icx_jdbc_b2_straße")), r.getTable());

        // ---- 8. a plain dotted name ---------------------------------------------------------------
        e = null;
        try { load.loadRows("icx_jdbc_b2.dot", rows(row(1)), new SmartWireLoad.Options().columns("x")); }
        catch (SQLException x) { e = x; }
        check(label, "a plain dotted name is refused with 42602 and creates nothing",
            e != null && "42602".equals(e.getSQLState()) && "0".equals(one(c, "SELECT COUNT(*) FROM _v_table WHERE tablename LIKE 'ICX\\_JDBC\\_B2\\_DOT%' OR tablename LIKE 'ICX\\_JDBC\\_B2.%'")),
            e == null ? "no error" : e.getSQLState() + " " + e.getMessage());
    }

    static List<String> col(List<List<Object>> rows) {
        List<String> out = new ArrayList<>();
        for (List<Object> r : rows) out.add(String.valueOf(r.get(0)));
        return out;
    }
}
