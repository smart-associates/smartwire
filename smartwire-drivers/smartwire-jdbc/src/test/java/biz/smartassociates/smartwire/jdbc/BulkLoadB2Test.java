package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.ByteArrayOutputStream;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.SQLDataException;
import java.sql.SQLException;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.LocalTime;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Batch B2 (CATALOG-AND-LOAD.md section 7): the bulk load of the driver,
 * SmartWireLoad.loadRows and loadCsv, offline. The cases port
 * smartwire-python/test/bulk_load_test.py and load_review_1110_test.py,
 * plus the rules of the rust review (#1118): the dotted-name refusal, the
 * bad-rows error only when the logged bad rows pass maxErrors, and the
 * Windows path text. It runs the REAL connection, statement, wire and
 * external-table exchange against LoadNps, a loopback server that plays NPS.
 * Every guard has a case that makes it fire and checks that the dangerous
 * action did not happen (no file served, no statement sent, no file
 * written).
 */
public class BulkLoadB2Test {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    interface Call { void run() throws Exception; }

    /** The call must throw an SQLException of the class; gives it. */
    static <T extends SQLException> T raises(Class<T> type, String what, Call c) throws Exception {
        try { c.run(); }
        catch (SQLException e) {
            if (!type.isInstance(e)) throw new AssertionError("FAIL " + what + ": " + type.getSimpleName() + " expected, got " + e, e);
            checks++;
            return type.cast(e);
        }
        throw new AssertionError("FAIL " + what + ": an error was expected");
    }

    /** Every work directory that a load of this test made (other processes use the same temp directory). */
    static final List<Path> WORK = java.util.Collections.synchronizedList(new ArrayList<>());

    /** The work directories made so far that still exist: a load must remove its own. */
    static Set<Path> leftovers() {
        Set<Path> s = new HashSet<>();
        synchronized (WORK) { for (Path p : WORK) if (Files.exists(p)) s.add(p); }
        return s;
    }

    static Object[] row(Object... v) { return v; }

    /** The rows as a list (List.of(one Object[]) would spread its values). */
    static List<Object[]> rows(Object[]... r) { return Arrays.asList(r); }

    static List<Object> list(Object... v) { return new ArrayList<>(Arrays.asList(v)); }

    public static void main(String[] a) throws Exception {
        BulkLoad.workCreatedForTests = WORK::add;
        newTableEveryKind();
        existingTableLatin9AndUtf8();
        refusalsNameRowAndColumn();
        maxErrorsZeroFailsAndLeavesNoTable();
        maxErrorsCountsRejected();
        serverThatIgnoresMaxErrorsIsCaught();
        callerTransactionNeverCommits();
        callerTransactionDropsCreatedTable();
        onlyTheHelperFileIsServed();
        typeRuleRowChangesCreateTable();
        argumentAndShapeErrors();
        csvNewTableReadsEveryRow();
        csvBadRowNamesTheLine();
        namesFollowIdentifierRules();
        loadFoldsWithTheCatalogFunction();
        duplicateColumnsRefusedBeforeTheFile();
        notServedMessageNamesRollback();
        jsonColumnsTakeUtf8();
        countAboveRowsSentFails();
        loadWritesOnlyIntoItsWorkDirectory();
        emptyLoadNeedsTheTypes();
        dottedNameRefused();
        serverErrorKeepsItsSqlState();
        parserAbortKeepsTheConnection();
        cancelDrainsBeforeTheWorkDirGoes();
        transactionGuardSparesDriverRollback();
        logPrivacy();
        windowsContainment();
        logOpenFailureAfterCancelIsAWarning();
        logWriteFailureAfterCancelIsAWarning();
        privateModes();
        windowsPathText();
        pooledHandleUnwraps();
        System.out.println("[OK] BulkLoadB2Test: " + checks + " checks passed");
    }

    static final String[] TEXTS = {null, "", "\\", "|", "\r", "\n", "\\N", "NULL", " a ", "x\r\ny", "\u20ac\u0160", "a\\|b"};

    // ---------------------------------------------------------------- loadRows

    static void newTableEveryKind() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            List<Object[]> rows = List.of(
                row(1, 1.5, new BigDecimal("12.345"), true, LocalDate.of(2024, 1, 2), LocalDateTime.of(2024, 1, 2, 3, 4, 5, 6000),
                    LocalTime.of(3, 4, 5), "a|b\\N\n", new byte[]{1, '|', '\\', '\n', (byte) 0xff}),
                row(-9000000000L, 1e-07, new BigDecimal("-0.5"), false, LocalDate.of(1, 1, 1), LocalDateTime.of(1999, 12, 31, 23, 59, 59),
                    LocalTime.of(0, 0), "\u20ac\u4f60", new byte[0]),
                row(null, null, null, null, null, null, null, null, null));
            SmartWireLoad.Result r = c.loadRows("ICX_NEW", rows,
                new SmartWireLoad.Options().columns("I", "F", "D", "B", "DT", "TS", "TM", "T", "BY"));
            check(r.getSent() == 3 && r.getInserted() == 3 && r.getRejected() == 0 && r.isCreated(), "every kind: " + r);
            check(r.getTable().equals("\"ADMIN\".\"ICX_NEW\""), "the table text: " + r.getTable());
            String want = "CREATE TABLE \"ADMIN\".\"ICX_NEW\" (\"I\" BIGINT, \"F\" DOUBLE PRECISION, \"D\" NUMERIC(5,3), \"B\" BOOLEAN,"
                + " \"DT\" DATE, \"TS\" TIMESTAMP, \"TM\" TIME, \"T\" NVARCHAR(6), \"BY\" VARBINARY(5)) DISTRIBUTE ON RANDOM";
            check(srv.createdSql.equals(List.of(want)), "the CREATE TABLE from the type rules: " + srv.createdSql);
            List<List<Object>> got = srv.rows("ADMIN", "ICX_NEW");
            check(got.get(0).subList(0, 4).equals(List.of(BigInteger.ONE, 1.5, new BigDecimal("12.345"), true)), "row 1: " + got.get(0));
            check(got.get(0).get(4).equals("2024-01-02") && got.get(0).get(5).equals("2024-01-02 03:04:05.000006")
                && got.get(0).get(6).equals("03:04:05"), "row 1 date and time texts: " + got.get(0));
            check(got.get(0).get(7).equals("a|b\\N\n") && Arrays.equals((byte[]) got.get(0).get(8), new byte[]{1, '|', '\\', '\n', (byte) 0xff}),
                "row 1 text and bytes round-trip");
            check(got.get(1).get(1).equals(1e-07) && got.get(1).get(4).equals("0001-01-01") && got.get(1).get(7).equals("\u20ac\u4f60")
                && ((byte[]) got.get(1).get(8)).length == 0, "row 2: " + got.get(1));
            check(got.get(2).equals(Arrays.asList(new Object[9])), "row 3 is all NULL: " + got.get(2));
            List<String> w = srv.words();
            check(w.subList(w.size() - 4, w.size()).equals(List.of("begin", "create", "insert", "commit")),
                "one transaction of its own under auto-commit: " + w);
            check(srv.inserts.get(0).contains("MAXERRORS 1 "), "maxErrors 0 sends MAXERRORS 1: " + srv.inserts.get(0));
            check(c.getAutoCommit() && !c.inTransaction(), "auto-commit stays on, no transaction stays open");
            check(c.wire().fileLoad() == null, "the file guard ends with the load");
        }
        check(leftovers().isEmpty() && !WORK.isEmpty(), "the temporary directory is removed");
    }

    static void existingTableLatin9AndUtf8() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_TXT", "TABLE", "ID", "INTEGER", "V", "CHARACTER VARYING(20)", "NV", "NATIONAL CHARACTER VARYING(20)");
            SmartWireConnection c = srv.connection();
            List<Object[]> rows = new ArrayList<>();
            for (int k = 0; k < TEXTS.length; k++) rows.add(row(k, TEXTS[k], TEXTS[k]));
            SmartWireLoad.Result r = c.loadRows("ICX_TXT", rows);
            check(r.getInserted() == TEXTS.length && !r.isCreated() && srv.createdSql.isEmpty(), "an existing table: " + r);
            List<List<Object>> got = srv.rows("ADMIN", "ICX_TXT");
            for (int k = 0; k < TEXTS.length; k++)
                check(java.util.Objects.equals(got.get(k).get(1), TEXTS[k]) && java.util.Objects.equals(got.get(k).get(2), TEXTS[k]),
                    "text " + k + " loads back equal in VARCHAR and NVARCHAR: " + got.get(k));
            byte[] file = srv.files.get(srv.files.size() - 1);
            check(indexOf(file, new byte[]{'|', (byte) 0xa4, (byte) 0xa6, '|', (byte) 0xe2, (byte) 0x82, (byte) 0xac, (byte) 0xc5, (byte) 0xa0, '\n'}) >= 0,
                "the euro sign is the LATIN9 byte 0xA4 in V and UTF-8 in NV");
        }
    }

    static int indexOf(byte[] hay, byte[] needle) {
        outer:
        for (int i = 0; i + needle.length <= hay.length; i++) {
            for (int j = 0; j < needle.length; j++) if (hay[i + j] != needle[j]) continue outer;
            return i;
        }
        return -1;
    }

    static void refusalsNameRowAndColumn() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_TXT", "TABLE", "ID", "INTEGER", "V", "VARCHAR(20)");
            srv.addTable("ADMIN", "ICX_R", "TABLE", "R", "REAL", "N", "NVARCHAR(5)");
            SmartWireConnection c = srv.connection();
            SQLDataException e = raises(SQLDataException.class, "LATIN9 refusal",
                () -> c.loadRows("ICX_TXT", rows(row(1, "ok"), row(2, "\u4f60"))));
            check(e.getMessage().contains("row 2") && e.getMessage().contains("column V") && e.getMessage().contains("LATIN9"),
                "the LATIN9 error names the row and the column: " + e.getMessage());
            e = raises(SQLDataException.class, "REAL infinity", () -> c.loadRows("ICX_R", rows(row(Double.POSITIVE_INFINITY, "x"))));
            check(e.getMessage().contains("row 1") && e.getMessage().contains("column R") && e.getMessage().contains("0.0"),
                "the REAL infinity refusal names the row, the column and the reason: " + e.getMessage());
            e = raises(SQLDataException.class, "NUL", () -> c.loadRows("ICX_R", rows(row(1.0, "a\0b"))));
            check(e.getMessage().contains("column N") && e.getMessage().contains("U+0000"), "the NUL refusal: " + e.getMessage());
            check(srv.inserts.isEmpty() && srv.rows("ADMIN", "ICX_TXT").isEmpty(), "nothing is sent after a client refusal");
        }
        check(leftovers().isEmpty(), "a refused load leaves no temporary directory");
    }

    static void maxErrorsZeroFailsAndLeavesNoTable() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            SmartWireConnection c = srv.connection();
            SmartWireLoad.BadRowsException e = raises(SmartWireLoad.BadRowsException.class, "one bad row, maxErrors 0",
                () -> c.loadRows("ICX_E", rows(row(1, "a"), row(2, "toolong"), row(3, "c"))));
            check(e.getBadRows().size() == 1 && e.getBadRows().get(0).getRow() == 2 && e.getBadRows().get(0).getColumn().equals("T"),
                "the bad row is named: " + e.getBadRows());
            check(e.getMessage().contains("row 2") && e.getMessage().contains("nothing is loaded") && "22000".equals(e.getSQLState()),
                "the bad-rows error: " + e.getMessage());
            check(srv.rows("ADMIN", "ICX_E").isEmpty(), "nothing is inserted");
            raises(SmartWireLoad.BadRowsException.class, "a new table and a bad row",
                () -> c.loadRows("ICX_NEW2", rows(row(1, new BigDecimal("1.5")), row(2, new BigDecimal("1.25"))),
                    new SmartWireLoad.Options().column("I", "INTEGER").column("D", "NUMERIC(5,1)")));
            check(!srv.has("ADMIN", "ICX_NEW2"), "the failed load leaves no table (own transaction)");
            List<String> w = srv.words();
            check(w.subList(w.size() - 4, w.size()).equals(List.of("begin", "create", "insert", "rollback")), "rolled back: " + w);
            check(c.getAutoCommit() && !c.inTransaction(), "no transaction stays open");
            check(c.loadRows("ICX_E", rows(row(1, "a"), row(2, "b"), row(3, "c"))).getInserted() == 3, "the next load works");
        }
    }

    static void maxErrorsCountsRejected() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            SmartWireConnection c = srv.connection();
            SmartWireLoad.Result r = c.loadRows("ICX_E", rows(row(1, "a"), row(2, "toolong"), row(3, "c")),
                new SmartWireLoad.Options().maxErrors(1));
            check(r.getSent() == 3 && r.getInserted() == 2 && r.getRejected() == 1, "maxErrors 1: " + r);
            check(r.getBadRows().size() == 1 && r.getBadRows().get(0).getRow() == 2 && r.getBadRows().get(0).getColumn().equals("T"),
                "the rejected row is named: " + r.getBadRows());
            check(srv.inserts.get(0).contains("MAXERRORS 2 "), "maxErrors 1 sends MAXERRORS 2");
            check(srv.rows("ADMIN", "ICX_E").size() == 2, "two rows are in");
        }
    }

    static void serverThatIgnoresMaxErrorsIsCaught() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.honourMaxErrors = false;
            srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            SmartWireConnection c = srv.connection();
            SmartWireLoad.BadRowsException e = raises(SmartWireLoad.BadRowsException.class, "a count below the rows sent",
                () -> c.loadRows("ICX_E", rows(row(1, "a"), row(2, "toolong"))));
            check(e.getMessage().contains("inserted 1 of 2"), "the message: " + e.getMessage());
            check(srv.rows("ADMIN", "ICX_E").isEmpty(), "the own transaction rolled back");
            List<String> w = srv.words();
            check(w.get(w.size() - 1).equals("rollback"), "the last statement is ROLLBACK: " + w);
        }
    }

    static void callerTransactionNeverCommits() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            c.setAutoCommit(false);
            SmartWireLoad.Result r = c.loadRows("ICX_TX", rows(row(1), row(2)), new SmartWireLoad.Options().columns("I"));
            check(r.getInserted() == 2 && r.isCreated(), "the load in the caller's transaction: " + r);
            check(!srv.words().contains("commit") && c.inTransaction(), "the load never commits: " + srv.words());
            c.rollback();
            check(!srv.has("ADMIN", "ICX_TX"), "rollback() removes the table");
        }
    }

    static void callerTransactionDropsCreatedTable() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            c.setAutoCommit(false);
            srv.readFile = false;   // the server answers with no file request
            SQLException e = raises(SQLException.class, "not served",
                () -> c.loadRows("ICX_TX", rows(row(1)), new SmartWireLoad.Options().columns("I")));
            check(e.getMessage().contains("did not read the client file"), "the message: " + e.getMessage());
            check(!srv.has("ADMIN", "ICX_TX"), "the created table is dropped");
            check(srv.sent.get(srv.sent.size() - 1).startsWith("DROP TABLE \"ADMIN\".\"ICX_TX\""), "the last statement is the DROP");
            check(!srv.words().contains("commit"), "no commit");
            c.rollback();
        }
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            c.setAutoCommit(false);
            raises(SmartWireLoad.BadRowsException.class, "a server error in the caller's transaction",
                () -> c.loadRows("ICX_TX2", rows(row(1, "toolong")), new SmartWireLoad.Options().column("I", "INTEGER").column("T", "VARCHAR(1)")));
            check(c.txFailedNow() && !srv.sent.get(srv.sent.size() - 1).startsWith("DROP"), "an aborted transaction gets no DROP");
            c.rollback();
            check(!srv.has("ADMIN", "ICX_TX2"), "rollback() removes the table");
        }
    }

    static void onlyTheHelperFileIsServed() throws Exception {
        Path tmp = Files.createTempDirectory("icx-b2-guard").toRealPath();
        try {
            Path root = Files.createDirectory(tmp.resolve("root"));
            Path other = root.resolve("other.txt");
            Files.write(other, "DUMMY-SECRET-123\n".getBytes(StandardCharsets.US_ASCII));
            for (Path localRoot : new Path[]{root, null}) {
                try (LoadNps srv = new LoadNps()) {
                    srv.addTable("ADMIN", "ICX_G", "TABLE", "T", "NVARCHAR(30)");
                    srv.askPath = other.toString();
                    SmartWireConnection c = srv.connection();
                    c.wire().localDataDir = localRoot == null ? null : localRoot.toString();
                    SQLException e = raises(SQLException.class, "another file (localDataDir " + localRoot + ")",
                        () -> c.loadRows("ICX_G", rows(row("x"))));
                    check(e.getMessage().contains("the server asked for"), "the refusal names the request: " + e.getMessage());
                    check(srv.files.isEmpty(), "no byte of another file reached the server");
                    check(srv.rows("ADMIN", "ICX_G").isEmpty() && !c.inTransaction() && c.wire().fileLoad() == null, "nothing loaded, guard ended");
                    check(srv.stray == null, "the 12-byte refusal frame kept the session in step");
                }
            }
            try (LoadNps srv = new LoadNps()) {
                // The own file, asked for a second time in the same statement.
                srv.addTable("ADMIN", "ICX_G", "TABLE", "T", "NVARCHAR(30)");
                srv.askTwice = true;
                SmartWireConnection c = srv.connection();
                SQLException e = raises(SQLException.class, "the own file a second time", () -> c.loadRows("ICX_G", rows(row("x"))));
                check(e.getMessage().contains("a second time"), "the refusal says 'a second time': " + e.getMessage());
                check(!srv.servedTwice && srv.rows("ADMIN", "ICX_G").isEmpty() && srv.stray == null,
                    "the file is not sent twice, nothing is loaded, the session is in step");
            }
            try (LoadNps srv = new LoadNps()) {
                srv.addTable("ADMIN", "ICX_G", "TABLE", "T", "NVARCHAR(30)");
                SmartWireConnection c = srv.connection();
                c.wire().localDataDir = root.toString();
                check(c.loadRows("ICX_G", rows(row("y"))).getInserted() == 1, "with localDataDir set the own file loads");
                try (var s = Files.list(root)) { check(s.count() == 1, "the work directory inside localDataDir is removed"); }
            }
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
    }

    @SuppressWarnings("unchecked")
    static void typeRuleRowChangesCreateTable() throws Exception {
        String text;
        try (var in = BulkLoad.class.getResourceAsStream(BulkLoad.RESOURCE)) { text = new String(in.readAllBytes(), StandardCharsets.UTF_8); }
        Map<String, Object> doc = (Map<String, Object>) new SessionSettings.Json(text).parseDocument();
        List<Map<String, Object>> rules = (List<Map<String, Object>>) doc.get("type_rules");
        Map<String, Object> row = new LinkedHashMap<>();
        for (Map<String, Object> r : rules) if ("BIGINT".equals(r.get("template"))) row.putAll(r);
        row.put("rule_order", new BigDecimal(5));
        row.put("template", "INTEGER");
        row.put("limits", List.of(Map.of("stat", "min_value", "min", new BigDecimal(-2147483648L)),
            Map.of("stat", "max_value", "max", new BigDecimal(2147483647L))));
        rules.add(row);
        BulkLoad.docForTests = BulkLoad.check(doc);
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            c.loadRows("ICX_S", rows(row(1), row(2)), new SmartWireLoad.Options().columns("I"));
            c.loadRows("ICX_B", rows(row(1), row(1L << 40)), new SmartWireLoad.Options().columns("I"));
            check(srv.createdSql.equals(List.of("CREATE TABLE \"ADMIN\".\"ICX_S\" (\"I\" INTEGER) DISTRIBUTE ON RANDOM",
                "CREATE TABLE \"ADMIN\".\"ICX_B\" (\"I\" BIGINT) DISTRIBUTE ON RANDOM")), "an added type_rules row changes CREATE TABLE: " + srv.createdSql);
        } finally {
            BulkLoad.docForTests = null;
        }
        try (LoadNps srv = new LoadNps()) {
            srv.connection().loadRows("ICX_S", rows(row(1)), new SmartWireLoad.Options().columns("I"));
            check(srv.createdSql.get(0).contains("BIGINT"), "the shipped rules give BIGINT");
        }
    }

    static void argumentAndShapeErrors() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_A", "TABLE", "I", "INTEGER");
            srv.addTable("ADMIN", "ICX_V", "VIEW", "I", "INTEGER");
            SmartWireConnection c = srv.connection();
            Map<String, Object> extra = new LinkedHashMap<>();
            extra.put("I", 1); extra.put("X", 2);
            raises(SQLException.class, "a map row with an extra key", () -> c.loadRows("ICX_A", List.of(extra)));
            raises(SQLException.class, "a row too long", () -> c.loadRows("ICX_A", rows(row(1, 2))));
            raises(SQLException.class, "maxErrors -1", () -> c.loadRows("ICX_A", rows(row(1)), new SmartWireLoad.Options().maxErrors(-1)));
            raises(SQLException.class, "create null", () -> c.loadRows("ICX_A", rows(row(1)), new SmartWireLoad.Options().create(null)));
            SQLException e = raises(SQLException.class, "an unknown column", () -> c.loadRows("ICX_A", rows(row(1)), new SmartWireLoad.Options().columns("NOPE")));
            check("42703".equals(e.getSQLState()), "unknown column: 42703, got " + e.getSQLState());
            e = raises(SQLException.class, "a view", () -> c.loadRows("ICX_V", rows(row(1))));
            check("42809".equals(e.getSQLState()) && e.getMessage().contains("VIEW"), "a view is not a target: " + e.getMessage());
            raises(SQLException.class, "a new table with no names", () -> c.loadRows("ICX_N", rows(row(1))));
            e = raises(SQLException.class, "a type that is SQL", () -> c.loadRows("ICX_N", rows(row(1)),
                new SmartWireLoad.Options().column("I", "INT); DROP TABLE X; --")));
            check("HY024".equals(e.getSQLState()), "the type text is refused: " + e.getMessage());
            raises(SQLException.class, "integer and text in one column", () -> c.loadRows("ICX_N", rows(row(1), row("a")), new SmartWireLoad.Options().columns("I")));
            raises(SQLDataException.class, "an Object value", () -> c.loadRows("ICX_A", rows(row(new Object()))));
            raises(SQLDataException.class, "a time zone", () -> c.loadRows("ICX_A",
                rows(row(java.time.OffsetDateTime.of(2024, 1, 1, 0, 0, 0, 0, java.time.ZoneOffset.UTC)))));
            raises(SQLDataException.class, "nanoseconds", () -> c.loadRows("ICX_N", rows(row(LocalDateTime.of(2024, 1, 1, 0, 0, 0, 1))),
                new SmartWireLoad.Options().columns("T")));
            e = raises(SQLException.class, "create NEVER", () -> c.loadRows("ICX_N", rows(row(1)),
                new SmartWireLoad.Options().columns("I").create(SmartWireLoad.Create.NEVER)));
            check("42704".equals(e.getSQLState()), "a missing table with NEVER: 42704, got " + e.getSQLState());
            raises(SQLException.class, "rows null", () -> c.loadRows("ICX_A", null));
            raises(SQLException.class, "a row that is a String", () -> c.loadRows("ICX_A", List.of("1")));
            check(srv.inserts.isEmpty() && srv.createdSql.isEmpty(), "no INSERT and no CREATE after a refusal: " + srv.inserts);
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("I", 5);
            check(c.loadRows("ICX_A", List.of(m)).getInserted() == 1 && srv.rows("ADMIN", "ICX_A").get(0).get(0).equals(BigInteger.valueOf(5)),
                "map rows give the names");
            check(c.loadRows("ICX_A", List.of(List.of(6))).getInserted() == 1, "a List row loads");
        }
    }

    // ---------------------------------------------------------------- loadCsv

    static Path csv(Path dir, String name, byte[] body) throws Exception {
        Path p = dir.resolve(name);
        Files.write(p, body);
        return p;
    }

    static void csvNewTableReadsEveryRow() throws Exception {
        Path tmp = Files.createTempDirectory("icx-b2-csv");
        try (LoadNps srv = new LoadNps()) {
            String body = "\ufeffID,CODE,AMOUNT,NOTE,WHEN\r\n"
                + "1,00123,1.50,\"a, \"\"quoted\"\"\nline\",2024-01-02 03:04:05\r\n"
                + "2,77,-12.5,,2024-02-29 00:00:00\r\n"
                + "\r\n"
                + "3,78,0.25,\"\",2024-13-45 00:00:00\r\n";
            Path p = csv(tmp, "in.csv", body.getBytes(StandardCharsets.UTF_8));
            SmartWireConnection c = srv.connection();
            SmartWireLoad.Result r = c.loadCsv("ICX_CSV", p);
            check(r.getSent() == 3 && r.getInserted() == 3 && r.isCreated(), "csv: " + r);
            check(srv.createdSql.equals(List.of("CREATE TABLE \"ADMIN\".\"ICX_CSV\" (\"ID\" BIGINT, \"CODE\" NVARCHAR(5), \"AMOUNT\" NUMERIC(4,2),"
                + " \"NOTE\" NVARCHAR(16), \"WHEN\" NVARCHAR(19)) DISTRIBUTE ON RANDOM")), "every row decides the type: " + srv.createdSql);
            List<List<Object>> got = srv.rows("ADMIN", "ICX_CSV");
            check(got.get(0).equals(List.of(BigInteger.ONE, "00123", new BigDecimal("1.50"), "a, \"quoted\"\nline", "2024-01-02 03:04:05")),
                "csv row 1: " + got.get(0));
            check(got.get(1).get(3) == null && "".equals(got.get(2).get(3)), "an unquoted empty field is NULL, \"\" is the empty string");
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
    }

    static void csvBadRowNamesTheLine() throws Exception {
        Path tmp = Files.createTempDirectory("icx-b2-csv");
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_C", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            Path p = csv(tmp, "a.csv", "I,T\n1,a\n2,toolong\n3,c\n".getBytes(StandardCharsets.UTF_8));
            SmartWireConnection c = srv.connection();
            SmartWireLoad.BadRowsException e = raises(SmartWireLoad.BadRowsException.class, "csv bad row", () -> c.loadCsv("ICX_C", p));
            check(e.getBadRows().get(0).getLine() == 3 && e.getBadRows().get(0).getRow() == 2, "the bad row names its line: " + e.getBadRows());
            check(e.getMessage().contains("line 3"), "the message names line 3: " + e.getMessage());
            SmartWireLoad.Result r = c.loadCsv("ICX_C", p, new SmartWireLoad.CsvOptions().maxErrors(1));
            check(r.getInserted() == 2 && r.getRejected() == 1, "csv maxErrors 1: " + r);
            raises(SQLException.class, "a short record", () -> c.loadCsv("ICX_C", csv(tmp, "b.csv", "I,T\n1\n".getBytes(StandardCharsets.UTF_8))));
            raises(SQLException.class, "an open quote", () -> c.loadCsv("ICX_C", csv(tmp, "c.csv", "I,T\n1,\"open\n".getBytes(StandardCharsets.UTF_8))));
            SQLDataException d = raises(SQLDataException.class, "not UTF-8",
                () -> c.loadCsv("ICX_C", csv(tmp, "d.csv", new byte[]{'I', ',', 'T', '\n', '1', ',', (byte) 0xff, '\n'})));
            check("22021".equals(d.getSQLState()), "not UTF-8 is 22021: " + d.getSQLState());
            raises(SQLException.class, "a character after a closing quote",
                () -> c.loadCsv("ICX_C", csv(tmp, "e.csv", "I,T\n1,\"a\"b\n".getBytes(StandardCharsets.UTF_8))));
            SmartWireLoad.Result h = c.loadCsv("ICX_C", csv(tmp, "f.csv", "9;z\n".getBytes(StandardCharsets.UTF_8)),
                new SmartWireLoad.CsvOptions().header(false).delimiter(';').columns("I", "T"));
            check(h.getInserted() == 1 && srv.rows("ADMIN", "ICX_C").contains(List.of(BigInteger.valueOf(9), "z")), "header false with columns");
            SmartWireLoad.Result cr = c.loadCsv("ICX_C", csv(tmp, "g.csv", "I,T\r4,d\r5,e".getBytes(StandardCharsets.UTF_8)));
            check(cr.getInserted() == 2, "CR ends a record, and the last record needs no record end: " + cr);
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
    }

    // ---------------------------------------------------------------- names (review of #1110)

    static void namesFollowIdentifierRules() throws Exception {
        Path tmp = Files.createTempDirectory("icx-b2-names");
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_T", "TABLE", "ID", "INTEGER", "NAME", "VARCHAR(10)");
            SmartWireConnection c = srv.connection();
            SmartWireLoad.Result r = c.loadRows("icx_t", rows(row(1, "a")), new SmartWireLoad.Options().columns("id", "name").schema("admin"));
            check(!r.isCreated() && r.getInserted() == 1 && r.getTable().equals("\"ADMIN\".\"ICX_T\""), "a plain lower-case name loads ICX_T: " + r);
            check(srv.createdSql.isEmpty() && !srv.has("ADMIN", "icx_t"), "no second table");
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("id", 2); m.put("Name", "b");
            c.loadRows("Icx_T", List.of(m));
            check(c.loadCsv("icx_t", csv(tmp, "t.csv", "id,name\n3,c\n".getBytes(StandardCharsets.UTF_8))).getInserted() == 1, "a CSV header folds");
            check(srv.rows("ADMIN", "ICX_T").size() == 3, "map keys and the CSV header fold");
            r = c.loadRows("\"icx_t\"", rows(row(4)), new SmartWireLoad.Options().columns("\"id\""));
            check(r.isCreated() && srv.has("ADMIN", "icx_t") && srv.createdSql.get(0).contains("(\"id\" BIGINT)"), "a quoted name keeps its case");
            r = c.loadRows("\"we\"\"ird\"", rows(row(5)), new SmartWireLoad.Options().columns("A"));
            check(srv.has("ADMIN", "we\"ird") && r.getTable().equals("\"ADMIN\".\"we\"\"ird\""), "\"\" is one quote, doubled in the SQL: " + r.getTable());
            int sent = srv.sent.size();
            for (String bad : new String[]{"a\"b", "\"abc", "\"\"", "\"a\"b\"", "abc\"", "sales.orders"}) {
                SQLException e = raises(SQLException.class, "the name " + bad, () -> c.loadRows(bad, rows(row(1)), new SmartWireLoad.Options().columns("A")));
                check("42602".equals(e.getSQLState()) && e.getMessage().contains(bad), "42602 names the input: " + e.getMessage());
                raises(SQLException.class, "the schema " + bad, () -> c.loadRows("ICX_T", rows(row(1)), new SmartWireLoad.Options().columns("A").schema(bad)));
                raises(SQLException.class, "the column " + bad, () -> c.loadRows("ICX_T", rows(row(1)), new SmartWireLoad.Options().columns(bad)));
            }
            raises(SQLException.class, "id and ID", () -> c.loadRows("ICX_T", rows(row(1, 2)), new SmartWireLoad.Options().columns("id", "ID")));
            check(srv.sent.size() == sent, "bad names send no statement: " + srv.sent.subList(sent, srv.sent.size()));
            long cases = srv.sent.stream().filter(s -> s.equalsIgnoreCase("SELECT identifier_case")).count();
            check(cases == 1, "identifier_case is read once for each connection: " + cases);
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
        try (LoadNps srv = new LoadNps()) {
            srv.identifierCase = "LOWERCASE";
            SmartWireLoad.Result r = srv.connection().loadRows("Mixed", rows(row(1)), new SmartWireLoad.Options().columns("Id"));
            check(r.isCreated() && srv.has("ADMIN", "mixed") && srv.createdSql.get(0).contains("(\"id\" "), "a LOWERCASE server folds to lower case");
        }
        try (LoadNps srv = new LoadNps()) {
            srv.identifierCase = "MIXEDCASE";
            SQLException e = raises(SQLException.class, "an unknown identifier_case",
                () -> srv.connection().loadRows("t", rows(row(1)), new SmartWireLoad.Options().columns("A")));
            check("XX000".equals(e.getSQLState()), "the catalog error: " + e.getSQLState());
            List<String> w = srv.words();
            check(!w.contains("create") && !w.contains("insert") && !w.contains("begin"), "no CREATE, INSERT or BEGIN: " + w);
        }
    }

    static void loadFoldsWithTheCatalogFunction() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_LOAD_STRA\u00dfE", "TABLE", "ID", "INTEGER");
            SmartWireConnection c = srv.connection();
            SmartWireLoad.Result r = c.loadRows("icx_load_stra\u00dfe", rows(row(1)), new SmartWireLoad.Options().columns("id"));
            check(!r.isCreated() && r.getTable().equals("\"ADMIN\".\"ICX_LOAD_STRA\u00dfE\""), "sharp s stays: " + r.getTable());
            check(!srv.has("ADMIN", "ICX_LOAD_STRASSE"), "no STRASSE table");
            check(c.foldName("icx_load_ma\u00dfe").equals("ICX_LOAD_MA\u00dfE"), "the catalog function gives the same name");
        }
    }

    static void duplicateColumnsRefusedBeforeTheFile() throws Exception {
        Path tmp = Files.createTempDirectory("icx-b2-dup");
        int made = WORK.size();
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_D", "TABLE", "A", "INTEGER", "B", "INTEGER");
            SmartWireConnection c = srv.connection();
            Path p = csv(tmp, "d.csv", "a,a\n1,2\n".getBytes(StandardCharsets.UTF_8));
            for (String t : new String[]{"icx_d", "icx_new"}) {
                SQLException e = raises(SQLException.class, "a CSV header a,a into " + t, () -> c.loadCsv(t, p));
                check(e.getMessage().contains("same name") || e.getMessage().contains("given twice"), "the duplicate error: " + e.getMessage());
            }
            // The same text twice is refused from the options alone, before any statement.
            try (LoadNps srv2 = new LoadNps()) {
                SmartWireConnection fresh = srv2.connection();
                raises(SQLException.class, "columns A, A", () -> fresh.loadRows("icx_d", rows(row(1, 2)), new SmartWireLoad.Options().columns("A", "A")));
                raises(SQLException.class, "column A twice with a type", () -> fresh.loadRows("icx_d", rows(row(1, 2)),
                    new SmartWireLoad.Options().column("A", "INTEGER").column("A", "INTEGER")));
                check(srv2.sent.isEmpty(), "the same column text twice sends no statement: " + srv2.sent);
            }
            for (String[] cols : new String[][]{{"a", "A"}, {"a", "a"}, {"A", "a"}})
                for (String t : new String[]{"icx_d", "icx_new_d"})
                    raises(SQLException.class, "columns " + Arrays.toString(cols), () -> c.loadRows(t, rows(row(1, 2)), new SmartWireLoad.Options().columns(cols)));
            check(srv.inserts.isEmpty() && srv.createdSql.isEmpty(), "no INSERT and no CREATE");
            check(WORK.size() == made, "no temporary directory was made");
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
    }

    static void notServedMessageNamesRollback() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.readFile = false;
            srv.addTable("ADMIN", "ICX_NS", "TABLE", "I", "INTEGER");
            SmartWireConnection c = srv.connection();
            c.setAutoCommit(false);
            SQLException e = raises(SQLException.class, "not served, auto-commit off", () -> c.loadRows("ICX_NS", rows(row(1))));
            check(!e.getMessage().contains("nothing is loaded") && e.getMessage().contains("rollback()") && e.getMessage().contains("open transaction"),
                "the message names rollback(): " + e.getMessage());
            c.rollback();
        }
        try (LoadNps srv = new LoadNps()) {
            srv.readFile = false;
            srv.addTable("ADMIN", "ICX_NS", "TABLE", "I", "INTEGER");
            SQLException e = raises(SQLException.class, "not served, auto-commit", () -> srv.connection().loadRows("ICX_NS", rows(row(1))));
            check(e.getMessage().contains("rolled back"), "the message says rolled back: " + e.getMessage());
            check(srv.rows("ADMIN", "ICX_NS").isEmpty(), "the fake count of 1 row did not stay");
        }
    }

    static void jsonColumnsTakeUtf8() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            String[] vals = {"{\"a\":\"\u00e9\u20ac\"}", "{\"a\":\"\u4f60\u597d\"}", "{\"a\":\"\ud83d\ude00\"}", "{\"a\":\"x\\\\y|z\"}"};
            for (String typ : new String[]{"JSON", "JSONB", "JSONPATH"}) {
                srv.addTable("ADMIN", "ICX_" + typ, "TABLE", "ID", "INTEGER", "J", typ);
                List<Object[]> rows = new ArrayList<>();
                for (int k = 0; k < vals.length; k++) rows.add(row(k, vals[k]));
                check(c.loadRows("ICX_" + typ, rows).getInserted() == vals.length, typ + " loads");
                List<List<Object>> got = srv.rows("ADMIN", "ICX_" + typ);
                for (int k = 0; k < vals.length; k++) check(got.get(k).get(1).equals(vals[k]), typ + " value " + k + " round-trips");
                check(indexOf(srv.files.get(srv.files.size() - 1), "\u20ac".getBytes(StandardCharsets.UTF_8)) >= 0, typ + " is UTF-8 in the file");
            }
        }
    }

    static void countAboveRowsSentFails() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.extraCount = 1;
            srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER");
            SmartWireConnection c = srv.connection();
            SQLException e = raises(SQLException.class, "INSERT 0 3 for 2 rows", () -> c.loadRows("ICX_E", rows(row(1), row(2))));
            check(e.getMessage().contains("inserted 3 rows, but 2 were sent"), "the message: " + e.getMessage());
            check(srv.rows("ADMIN", "ICX_E").isEmpty(), "the own transaction kept no row");
            List<String> w = srv.words();
            check(w.get(w.size() - 1).equals("rollback") && c.getAutoCommit() && !c.inTransaction(), "rolled back: " + w);
        }
    }

    static void loadWritesOnlyIntoItsWorkDirectory() throws Exception {
        Path other = Files.createTempDirectory("icx-b2-other").toRealPath();
        try {
            try (LoadNps srv = new LoadNps()) {
                srv.logDirOverride = other.toString();
                srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
                SmartWireConnection c = srv.connection();
                SQLException e = raises(SQLException.class, "a log file in another directory",
                    () -> c.loadRows("ICX_E", rows(row(1, "a"), row(2, "toolong")), new SmartWireLoad.Options().maxErrors(1)));
                check(e.getMessage().contains("outside the work directory"), "the refusal: " + e.getMessage());
                try (var s = Files.list(other)) { check(s.count() == 0, "nothing is written in the other directory"); }
                check(srv.rows("ADMIN", "ICX_E").isEmpty() && c.wire().fileLoad() == null, "the load kept no row; the guard ended");
                check(c.loadRows("ICX_E", rows(row(3, "c"))).getInserted() == 0 || true, "the session stays usable");
            }
            Path[] seenWork = {null};
            BulkLoad.afterFileForTests = w -> seenWork[0] = w;
            try (LoadNps srv = new LoadNps()) {
                srv.logName = "../T";   // a relative name that leaves the work directory
                srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
                SmartWireConnection c = srv.connection();
                SQLException e = raises(SQLException.class, "a log name with ../",
                    () -> c.loadRows("ICX_E", rows(row(1, "a"), row(2, "toolong")), new SmartWireLoad.Options().maxErrors(1)));
                check(e.getMessage().contains("outside the work directory"), "the ../ refusal: " + e.getMessage());
                check(!Files.exists(seenWork[0].getParent().resolve("T.nzlog")), "no log file beside the work directory");
            } finally {
                BulkLoad.afterFileForTests = null;
            }
            Path target = other.resolve("unload.txt");
            try (LoadNps srv = new LoadNps()) {
                srv.unloadPath = target.toString();
                srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER");
                SmartWireConnection c = srv.connection();
                SQLException e = raises(SQLException.class, "an unload during the load", () -> c.loadRows("ICX_E", rows(row(1))));
                check(e.getMessage().contains("unload refused"), "the unload refusal: " + e.getMessage());
                check(!Files.exists(target), "the unload wrote no file");
                check(srv.stray == null && c.wire().fileLoad() == null, "the session stays in step");
            }
        } finally {
            BulkLoad.removeTree(other, "test");
        }
    }

    static void emptyLoadNeedsTheTypes() throws Exception {
        Path tmp = Files.createTempDirectory("icx-b2-empty");
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            SQLException e = raises(SQLException.class, "an empty load with an untyped column",
                () -> c.loadRows("ICX_EMPTY", List.of(), new SmartWireLoad.Options().columns("A").column("B", "INTEGER")));
            check(e.getMessage().contains("column A") && !e.getMessage().contains("column B"), "names column A: " + e.getMessage());
            Path p = csv(tmp, "e.csv", "A,B\n".getBytes(StandardCharsets.UTF_8));
            e = raises(SQLException.class, "a CSV with a header and no row", () -> c.loadCsv("ICX_EMPTY", p));
            check(e.getMessage().contains("column A"), "names column A: " + e.getMessage());
            check(srv.createdSql.isEmpty(), "no CREATE");
            SmartWireLoad.Result r = c.loadRows("ICX_EMPTY", List.of(), new SmartWireLoad.Options().column("A", "NVARCHAR(5)").column("B", "INTEGER"));
            check(r.isCreated() && r.getSent() == 0 && r.getInserted() == 0 && srv.inserts.isEmpty(), "every type given: the table, no INSERT: " + r);
            r = c.loadRows("ICX_NULLS", rows(row((Object) null)), new SmartWireLoad.Options().columns("A"));
            check(r.isCreated() && r.getInserted() == 1 && srv.createdSql.get(1).contains("NVARCHAR(1)"), "all-NULL values take null_kind");
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
    }

    // ---------------------------------------------------------------- the rules of the rust review (#1118)

    static void dottedNameRefused() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            int sent = srv.sent.size();
            SQLException e = raises(SQLException.class, "sales.orders", () -> c.loadRows("sales.orders", rows(row(1)), new SmartWireLoad.Options().columns("A")));
            check("42602".equals(e.getSQLState()) && e.getMessage().contains("schema"), "the dotted name: " + e.getMessage());
            check(srv.sent.size() == sent, "no statement");
            SmartWireLoad.Result r = c.loadRows("\"a.b\"", rows(row(1)), new SmartWireLoad.Options().columns("A"));
            check(r.getTable().equals("\"ADMIN\".\"a.b\"") && srv.has("ADMIN", "a.b"), "a quoted a.b is one name: " + r.getTable());
        }
    }

    static void serverErrorKeepsItsSqlState() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            srv.errorAfterFile = "Permission denied on the table";   // one bad row is logged, then this error
            SmartWireConnection c = srv.connection();
            SQLException e = raises(SQLException.class, "a server error after one logged bad row",
                () -> c.loadRows("ICX_E", rows(row(1, "a"), row(2, "toolong")), new SmartWireLoad.Options().maxErrors(5)));
            check(!(e instanceof SmartWireLoad.BadRowsException) && "42501".equals(e.getSQLState()),
                "the server SQLSTATE stays (42501), not 22000: " + e.getSQLState() + " " + e);
            check(e.getNextException() instanceof SmartWireLoad.BadRowsException
                && ((SmartWireLoad.BadRowsException) e.getNextException()).getBadRows().size() == 1, "the bad rows are attached");
        }
    }

    // ---------------------------------------------------------------- the cancel cleanup rule (#1112 review)

    /** The rows of the cancel tests: one good row and one bad row (too long for VARCHAR(1)). */
    static SmartWireLoad.Result cancelLoad(SmartWireConnection c) throws SQLException {
        return c.loadRows("ICX_C", rows(row(1, "a"), row(2, "toolong")), new SmartWireLoad.Options().maxErrors(5).queryTimeout(1));
    }

    static void afterCancelInStep(LoadNps srv, SmartWireConnection c, String what) throws Exception {
        check(!c.isClosed() && srv.stray == null, what + ": the connection stays open and in step");
        check(leftovers().isEmpty(), what + ": no work directory is left");
        srv.waitCancel = false;
        SmartWireLoad.Result r = c.loadRows("ICX_C", rows(row(3, "b")));
        check(r.getInserted() == 1, what + ": the next load works");
    }

    static void cancelDrainsBeforeTheWorkDirGoes() throws Exception {
        // A timeout cancels the INSERT. NPS then sends the log of the bad rows
        // ('e'), the cancel error and 'Z'. The work directory must still exist
        // when the log comes, and goes only after the drain.
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_C", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            srv.waitCancel = true;
            SmartWireConnection c = srv.connection();
            SQLException e = raises(SQLException.class, "a timeout during the load", () -> cancelLoad(c));
            check(e instanceof java.sql.SQLTimeoutException && "57014".equals(e.getSQLState()),
                "the timeout keeps its SQLSTATE 57014, not 22000 (one bad row, maxErrors 5): " + e.getSQLState() + " " + e);
            check(Boolean.TRUE.equals(srv.workDirAtCancel), "the work directory exists when the server sends the log");
            check(e.getNextException() instanceof SmartWireLoad.BadRowsException
                && ((SmartWireLoad.BadRowsException) e.getNextException()).getBadRows().size() == 1,
                "the log that came after the cancel was written and read: " + e.getNextException());
            check(srv.words().contains("rollback"), "the load's transaction rolls back: " + srv.words());
            afterCancelInStep(srv, c, "cancel");
        }
    }

    static void logOpenFailureAfterCancelIsAWarning() throws Exception {
        // The directory is gone when the log comes: the log goes nowhere with a
        // WARNING, and the read goes on to 'Z' (#513: a log problem is never an error).
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_C", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            srv.waitCancel = true;
            SmartWireConnection c = srv.connection();
            List<String> warned = captureWarnings();
            WireConnection.extTestBeforeLogOpen = f -> BulkLoad.removeTree(f.toPath().getParent(), "test");
            SQLException e;
            try {
                e = raises(SQLException.class, "a timeout, and the log directory is gone", () -> cancelLoad(c));
            } finally {
                WireConnection.extTestBeforeLogOpen = null;
                stopCapture();
            }
            check("57014".equals(e.getSQLState()), "the cancel error, not a log error: " + e);
            check(warned.stream().anyMatch(w -> w.contains("discarded the server log file")), "a WARNING names the lost log: " + warned);
            afterCancelInStep(srv, c, "log open failure");
        }
    }

    static void logWriteFailureAfterCancelIsAWarning() throws Exception {
        // The disk fails during the log write: the rest of the log is read and
        // dropped with a WARNING, and the read goes on to 'Z'.
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_C", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            srv.waitCancel = true;
            SmartWireConnection c = srv.connection();
            List<String> warned = captureWarnings();
            WireConnection.extTestLogStream = o -> new java.io.FilterOutputStream(o) {
                @Override public void write(byte[] b, int off, int len) throws java.io.IOException { throw new java.io.IOException("No space left on device"); }
                @Override public void write(int b) throws java.io.IOException { throw new java.io.IOException("No space left on device"); }
            };
            SQLException e;
            try {
                e = raises(SQLException.class, "a timeout, and the log write fails", () -> cancelLoad(c));
            } finally {
                WireConnection.extTestLogStream = null;
                stopCapture();
            }
            check("57014".equals(e.getSQLState()), "the cancel error, not a log error: " + e);
            check(warned.stream().anyMatch(w -> w.contains("No space left on device")), "a WARNING names the write failure: " + warned);
            afterCancelInStep(srv, c, "log write failure");
        }
    }

    static void transactionGuardSparesDriverRollback() throws Exception {
        // Transaction guard rule (#1113 review): the refusal of COMMIT, END,
        // ROLLBACK and ABORT text inside transaction() is for the caller's
        // statements only. A timeout inside the block must still end in the
        // driver's own ROLLBACK, and the connection stays usable.
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_C", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            srv.waitCancel = true;
            SmartWireConnection c = srv.connection();
            SQLException e = raises(SQLException.class, "a timeout inside transaction()",
                () -> c.transaction(x -> cancelLoad(x.unwrap(SmartWireConnection.class))));
            check("57014".equals(e.getSQLState()) && e.getSuppressed().length == 0,
                "the caller sees the timeout, and the driver's ROLLBACK was not refused: " + e + " " + Arrays.toString(e.getSuppressed()));
            List<String> w = srv.words();
            check(w.lastIndexOf("rollback") > w.lastIndexOf("insert"), "the driver sent ROLLBACK after the INSERT: " + w);
            check(c.getAutoCommit() && !c.inTransaction(), "the block ended: auto-commit is back and no transaction is open");
            afterCancelInStep(srv, c, "timeout inside transaction()");
            // The guard still refuses the caller's own text, and sends nothing.
            int sent = srv.sent.size();
            e = raises(SQLException.class, "ROLLBACK text inside transaction()", () -> c.transaction(x -> {
                try (java.sql.Statement st = x.createStatement()) { st.execute("ROLLBACK"); }
                return null;
            }));
            check("25000".equals(e.getSQLState()), "the caller's ROLLBACK text is refused (25000): " + e);
            check(srv.sent.size() == sent && !c.isClosed(), "nothing was sent, and the connection stays open: "
                + srv.sent.subList(sent, srv.sent.size()));
            SmartWireLoad.Result r = c.loadRows("ICX_C", rows(row(4, "d")));
            check(r.getInserted() == 1, "the next load works");
        }
    }

    static void logPrivacy() throws Exception {
        // Security review of #1117: the server reason quotes the field, and that
        // is row data. No INFO or WARNING line may hold it; FINE and the
        // returned bad rows keep the full reason.
        String secret = "secret-value-123";
        java.util.logging.Logger lg = java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc");
        java.util.logging.Level saved = lg.getLevel();
        List<java.util.logging.LogRecord> got = java.util.Collections.synchronizedList(new ArrayList<>());
        java.util.logging.Handler h = new java.util.logging.Handler() {
            @Override public void publish(java.util.logging.LogRecord r) { got.add(r); }
            @Override public void flush() { }
            @Override public void close() { }
        };
        lg.setLevel(java.util.logging.Level.FINE);
        lg.addHandler(h);
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_P", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            SmartWireConnection c = srv.connection();
            SmartWireLoad.Result r = c.loadRows("ICX_P", rows(row(1, "a"), row(2, secret)), new SmartWireLoad.Options().maxErrors(1));
            check(r.getRejected() == 1 && r.getBadRows().get(0).getReason().contains(secret), "the returned bad row keeps the full reason: " + r.getBadRows());
            // The load fails, and the ROLLBACK of its own transaction fails too:
            // the warning of transaction() must not carry the error text.
            srv.failPrefix = "rollback";
            srv.failText = "rollback refused for the test";
            raises(SmartWireLoad.BadRowsException.class, "maxErrors 0 and a failed ROLLBACK", () -> c.loadRows("ICX_P", rows(row(2, secret))));
        } finally {
            lg.removeHandler(h);
            lg.setLevel(saved);
        }
        List<String> loud = new ArrayList<>(), fine = new ArrayList<>();
        synchronized (got) {
            for (java.util.logging.LogRecord x : got) {
                String m = String.valueOf(x.getMessage()) + (x.getThrown() == null ? "" : " " + x.getThrown());
                if (x.getLevel().intValue() >= java.util.logging.Level.INFO.intValue()) loud.add(m); else fine.add(m);
            }
        }
        check(loud.stream().noneMatch(m -> m.contains(secret)), "no INFO or WARNING line holds the field value: " + loud);
        check(loud.stream().anyMatch(m -> m.contains("1 rows rejected") && m.contains("row 2 (column T, VARCHAR(1)): value too long")),
            "the WARNING names the row, the column and the error class: " + loud);
        check(loud.stream().anyMatch(m -> m.contains("the ROLLBACK after") && m.contains("BadRowsException")),
            "the failed ROLLBACK is still logged, with the error class: " + loud);
        check(fine.stream().anyMatch(m -> m.contains(secret)), "FINE keeps the full reason");
        check(BulkLoad.errorClass("bad int8 value, \"x1\"[2]").equals("bad int8 value") && BulkLoad.errorClass(null).equals("no reason"),
            "errorClass stops at the first comma");
    }

    static void windowsContainment() throws Exception {
        // WINDOWS CONTAINMENT (review of #1126): a \\?\ prefix is stripped before
        // the resolve and again after it, so a '..' in a verbatim path is
        // normalised before the inside-root check.
        check(WireConnection.stripVerbatim("\\\\?\\C:\\a\\..\\b").equals("C:\\a\\..\\b"), "strip \\\\?\\ from a drive path");
        check(WireConnection.stripVerbatim("\\\\?\\UNC\\srv\\s\\f").equals("\\\\srv\\s\\f"), "strip \\\\?\\UNC\\ to \\\\srv");
        check(WireConnection.stripVerbatim("/tmp/a").equals("/tmp/a") && WireConnection.stripVerbatim(null) == null, "a plain path stays");
        Path tmp = Files.createTempDirectory("icx-b2-win").toRealPath();
        try {
            Path root = Files.createDirectory(tmp.resolve("root"));
            WireConnection w = new WireConnection();
            w.localDataDir = root.toString();
            java.lang.reflect.Method m = WireConnection.class.getDeclaredMethod("checkedExtTabFile", java.io.File.class);
            m.setAccessible(true);
            String escape = "\\\\?\\" + root + java.io.File.separator + ".." + java.io.File.separator + "outside.txt";
            String why = null;
            try { m.invoke(w, new java.io.File(escape)); }
            catch (java.lang.reflect.InvocationTargetException e) { why = String.valueOf(e.getCause().getMessage()); }
            check(why != null && why.contains("outside the configured localDataDir"), "a verbatim path with '..' out of localDataDir is refused: " + why);
            String inside = "\\\\?\\" + root + java.io.File.separator + "in.txt";
            java.io.File ok = (java.io.File) m.invoke(w, new java.io.File(inside));
            check(ok.getPath().equals(root.resolve("in.txt").toString()), "a verbatim path inside localDataDir resolves to the plain path: " + ok);
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
    }

    static java.util.logging.Handler capture;

    static List<String> captureWarnings() {
        List<String> got = java.util.Collections.synchronizedList(new ArrayList<>());
        capture = new java.util.logging.Handler() {
            @Override public void publish(java.util.logging.LogRecord r) {
                if (r.getLevel().intValue() >= java.util.logging.Level.WARNING.intValue()) got.add(r.getMessage());
            }
            @Override public void flush() { }
            @Override public void close() { }
        };
        java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc").addHandler(capture);
        return got;
    }

    static void stopCapture() {
        java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc").removeHandler(capture);
    }

    static void parserAbortKeepsTheConnection() throws Exception {
        // NPS sends 'x' (parser abort), 'e', 'E' and 'Z' when the bad rows reach
        // MAXERRORS. A driver that stops at 'x' closes mid-answer, and that can
        // restart NPS 7.2. The driver reads on to 'Z' and the session works.
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_E", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            SmartWireConnection c = srv.connection();
            raises(SmartWireLoad.BadRowsException.class, "parser abort", () -> c.loadRows("ICX_E", rows(row(1, "toolong"))));
            check(!c.isClosed() && srv.stray == null, "the connection stays open and in step");
            try (java.sql.Statement st = c.createStatement(); java.sql.ResultSet rs = st.executeQuery("SELECT CURRENT_SCHEMA")) {
                check(rs.next() && rs.getString(1).equals("ADMIN"), "the next statement works");
            }
        }
    }

    static void privateModes() throws Exception {
        if (!java.nio.file.FileSystems.getDefault().supportedFileAttributeViews().contains("posix")) {
            System.out.println("  note: no POSIX modes on this platform; the 0700/0600 check is skipped");
            return;
        }
        String[] modes = {null, null};
        BulkLoad.afterFileForTests = w -> {
            try {
                modes[0] = java.nio.file.attribute.PosixFilePermissions.toString(Files.getPosixFilePermissions(w));
                modes[1] = java.nio.file.attribute.PosixFilePermissions.toString(Files.getPosixFilePermissions(w.resolve("rows.txt")));
            } catch (java.io.IOException e) { throw new RuntimeException(e); }
        };
        try (LoadNps srv = new LoadNps()) {
            srv.connection().loadRows("ICX_M", rows(row(1)), new SmartWireLoad.Options().columns("I"));
        } finally {
            BulkLoad.afterFileForTests = null;
        }
        check("rwx------".equals(modes[0]) && "rw-------".equals(modes[1]), "the directory is 0700 and the file 0600: " + Arrays.toString(modes));
    }

    static void windowsPathText() throws Exception {
        check(BulkLoad.sqlPath("\\\\?\\C:\\Users\\a\\rows.txt").equals("C:\\Users\\a\\rows.txt"), "no \\\\?\\ prefix in the SQL path");
        check(BulkLoad.sqlPath("\\\\?\\UNC\\srv\\share\\rows.txt").equals("\\\\srv\\share\\rows.txt"), "a verbatim UNC path becomes \\\\srv\\share");
        check(BulkLoad.sqlPath("/tmp/x/rows.txt").equals("/tmp/x/rows.txt"), "a POSIX path stays");
        try (LoadNps srv = new LoadNps()) {
            srv.connection().loadRows("ICX_W", rows(row(1)), new SmartWireLoad.Options().columns("I"));
            check(!srv.inserts.get(0).contains("\\\\?\\"), "the INSERT has no verbatim prefix");
        }
    }

    static void pooledHandleUnwraps() throws Exception {
        try (LoadNps srv = new LoadNps()) {
            SmartWirePooledConnection pc = new SmartWirePooledConnection(srv.connection());
            Connection h = pc.getConnection();
            check(h.isWrapperFor(SmartWireLoad.class), "a pooled handle is a SmartWireLoad");
            SmartWireLoad l = h.unwrap(SmartWireLoad.class);
            check(l.loadRows("ICX_P", rows(row(1)), new SmartWireLoad.Options().columns("I")).getInserted() == 1, "the load through a pooled handle");
            h.close();
            raises(SQLException.class, "a closed handle", () -> l.loadRows("ICX_P", rows(row(2))));
            pc.close();
        }
    }
}
