package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import static biz.smartassociates.smartwire.jdbc.BulkLoadB2Test.captureWarnings;
import static biz.smartassociates.smartwire.jdbc.BulkLoadB2Test.check;
import static biz.smartassociates.smartwire.jdbc.BulkLoadB2Test.raises;
import static biz.smartassociates.smartwire.jdbc.BulkLoadB2Test.row;
import static biz.smartassociates.smartwire.jdbc.BulkLoadB2Test.rows;
import static biz.smartassociates.smartwire.jdbc.BulkLoadB2Test.stopCapture;

/**
 * The follow-up rules of the bulk load (review of #1117), offline against
 * LoadNps: the server log of a load with localDataDir on a platform with no
 * safe descriptor walk, the sparse CSV line map, the rule keys of
 * bulk-load.json, the exception privacy and the name trim.
 */
public class LoadRulesFuTest {

    public static void main(String[] a) throws Exception {
        BulkLoad.workCreatedForTests = BulkLoadB2Test.WORK::add;
        localDataDirLogWithoutSecureWalk();
        sparseCsvLineMap();
        ruleKeys();
        exceptionPrivacy();
        failedLoadInCallerTransaction();
        drainAfterErrorFrames();
        System.out.println("[OK] LoadRulesFuTest: " + BulkLoadB2Test.checks + " checks passed");
    }

    /**
     * LOCAL_DATA_DIR LOGS OFF LINUX: Windows and macOS have no
     * SecureDirectoryStream. The work directory of a load lies below
     * localDataDir, so the general log open refused the .nzlog there, the
     * bad rows were lost and the load failed with no 22000. The test forces
     * that branch on Linux too.
     */
    static void localDataDirLogWithoutSecureWalk() throws Exception {
        Path root = Files.createTempDirectory("icx-fu-ldd").toRealPath();
        WireConnection.extTestNoSecureWalk = true;
        List<String> warned = captureWarnings();
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_FU", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            SmartWireConnection c = srv.connection();
            c.wire().localDataDir = root.toString();
            SmartWireLoad.BadRowsException e = raises(SmartWireLoad.BadRowsException.class,
                "one bad row, maxErrors 0, localDataDir, no secure walk",
                () -> c.loadRows("ICX_FU", rows(row(1, "a"), row(2, "toolong"))));
            check("22000".equals(e.getSQLState()), "the bad-rows error 22000: " + e.getSQLState());
            check(e.getBadRows().size() == 1 && e.getBadRows().get(0).getRow() == 2 && e.getBadRows().get(0).getColumn().equals("T"),
                "the bad row is read back: " + e.getBadRows());
            check(e.getMessage().contains("row 2"), "the message names the row: " + e.getMessage());
            check(warned.stream().noneMatch(w -> w.contains("discarded the server log")), "no log is discarded: " + warned);
            SmartWireLoad.Result r = c.loadRows("ICX_FU", rows(row(3, "c"), row(4, "toolong")), new SmartWireLoad.Options().maxErrors(1));
            check(r.getInserted() == 1 && r.getRejected() == 1 && r.getBadRows().size() == 1 && r.getBadRows().get(0).getRow() == 2,
                "maxErrors 1 counts the logged bad row: " + r.getBadRows());
            try (var s = Files.list(root)) { check(s.count() == 0, "no work directory stays in localDataDir"); }
        } finally {
            WireConnection.extTestNoSecureWalk = false;
            stopCapture();
            BulkLoad.removeTree(root, "test");
        }
    }

    /**
     * SPARSE CSV LINE MAP: the map from a record to its file line keeps an
     * entry only where the line is not the last entry plus the record
     * distance (after a skipped empty line or a quoted line break). A long[]
     * per record took 8 bytes a row and broke a load of 200M rows.
     */
    static void sparseCsvLineMap() throws Exception {
        BulkLoad.LineMap m = new BulkLoad.LineMap();
        for (long line = 2; line < 100_002; line++) m.add(line);
        check(m.entries() == 1, "100000 records on consecutive lines keep one entry: " + m.entries());
        check(m.lineOf(1) == 2 && m.lineOf(100_000) == 100_001 && m.lineOf(0) == 0 && m.lineOf(100_001) == 0,
            "the line of each record, and 0 outside the records");
        m.clear();
        // Records on lines 2, 4 (after an empty line 3), 5-6 (a quoted line break), 7, 8.
        for (long line : new long[]{2, 4, 5, 7, 8}) m.add(line);
        check(m.entries() == 3, "an entry only after a gap: " + m.entries());
        check(m.lineOf(1) == 2 && m.lineOf(2) == 4 && m.lineOf(3) == 5 && m.lineOf(4) == 7 && m.lineOf(5) == 8,
            "the lines 2, 4, 5, 7, 8: " + m.lineOf(1) + " " + m.lineOf(2) + " " + m.lineOf(3) + " " + m.lineOf(4) + " " + m.lineOf(5));

        Path tmp = Files.createTempDirectory("icx-fu-csv");
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_FU", "TABLE", "I", "INTEGER", "T", "VARCHAR(3)");
            Path p = tmp.resolve("a.csv");
            Files.write(p, "I,T\n1,a\n\n2,\"x\ny\"\n3,toolong\n4,b\n".getBytes(StandardCharsets.UTF_8));
            SmartWireConnection c = srv.connection();
            SmartWireLoad.BadRowsException e = raises(SmartWireLoad.BadRowsException.class, "csv bad row after an empty line and a quoted break",
                () -> c.loadCsv("ICX_FU", p));
            check(e.getBadRows().size() == 1 && e.getBadRows().get(0).getRow() == 3 && e.getBadRows().get(0).getLine() == 6,
                "row 3 is on line 6: " + e.getBadRows());
        } finally {
            BulkLoad.removeTree(tmp, "test");
        }
    }

    @SuppressWarnings("unchecked")
    static Map<String, Object> shippedDoc() throws Exception {
        String text;
        try (var in = BulkLoad.class.getResourceAsStream(BulkLoad.RESOURCE)) { text = new String(in.readAllBytes(), StandardCharsets.UTF_8); }
        return (Map<String, Object>) new SessionSettings.Json(text).parseDocument();
    }

    interface Edit { void apply(Map<String, Object> doc); }

    @SuppressWarnings("unchecked")
    static Map<String, Object> sec(Map<String, Object> doc, String k) { return (Map<String, Object>) doc.get(k); }

    @SuppressWarnings("unchecked")
    static Map<String, Object> first(Map<String, Object> doc, String k) { return ((List<Map<String, Object>>) doc.get(k)).get(0); }

    /**
     * RULE KEYS: every csv_rules and escape_rules key, and every encoding,
     * form and kind value, is one that the reader implements. Any other key
     * or value is an error (XX000) when the file is read, never a silent
     * hard-coded behaviour (an unknown encoding was read as ASCII).
     */
    static void ruleKeys() throws Exception {
        BulkLoad.check(shippedDoc());
        check(true, "the shipped bulk-load.json passes the rule-key check");
        Map<String, Edit> bad = new LinkedHashMap<>();
        bad.put("unquoted_empty", d -> sec(d, "csv_rules").put("unquoted_empty", "empty_string"));
        bad.put("quoted_empty", d -> sec(d, "csv_rules").put("quoted_empty", "null"));
        bad.put("record_ends", d -> sec(d, "csv_rules").put("record_ends", new ArrayList<>(List.of("\n"))));
        bad.put("csv_rules.encoding", d -> sec(d, "csv_rules").put("encoding", "latin1"));
        bad.put("csv_rules has the key", d -> sec(d, "csv_rules").put("trim_fields", Boolean.TRUE));
        bad.put("strip_bom", d -> sec(d, "csv_rules").put("strip_bom", "yes"));
        bad.put("skip_empty_lines", d -> sec(d, "csv_rules").remove("skip_empty_lines"));
        bad.put("conflict_kind", d -> sec(d, "csv_rules").put("conflict_kind", "blob"));
        bad.put("escape_rules has the key", d -> sec(d, "escape_rules").put("quote", "\""));
        bad.put("escape_rules.escape", d -> sec(d, "escape_rules").put("escape", "\\\\"));
        bad.put("escape_rules.delimiter", d -> sec(d, "escape_rules").put("delimiter", "\u00a7"));
        bad.put("escaped_characters", d -> sec(d, "escape_rules").put("escaped_characters", new ArrayList<>(List.of("ab"))));
        bad.put("column_encodings", d -> first(d, "column_encodings").put("encoding", "utf-16"));
        bad.put("float_text_rules", d -> first(d, "float_text_rules").put("form", "scientific"));
        bad.put("text_rules", d -> first(d, "text_rules").put("kind", "bytes"));
        bad.put("ignore_case", d -> first(d, "value_refusals").put("ignore_case", "yes"));
        bad.put("min_valu", d -> { Map<String, Object> r = first(d, "type_rules");
            r.put("limits", new ArrayList<Object>(List.of(new LinkedHashMap<String, Object>(Map.of("stat", "min_valu", "min", 1))))); });
        bad.put("{precison}", d -> first(d, "type_rules").put("template", "NUMERIC({precison},0)"));
        bad.put("{log_dir}", d -> first(d, "using_options").put("value", "{log_dir}"));
        for (Map.Entry<String, Edit> e : bad.entrySet()) {
            Map<String, Object> doc = shippedDoc();
            e.getValue().apply(doc);
            SQLException x = raises(SQLException.class, "bulk-load.json with a bad " + e.getKey(), () -> BulkLoad.check(doc));
            check("XX000".equals(x.getSQLState()) && x.getMessage().contains(e.getKey()), "the refusal names " + e.getKey() + ": " + x.getMessage());
        }
        // Active rows only: a switched-off row may name a value that the driver does not know.
        Map<String, Object> off = shippedDoc();
        first(off, "column_encodings").put("encoding", "utf-16");
        first(off, "column_encodings").put("is_active", Boolean.FALSE);
        BulkLoad.check(off);
        check(true, "a switched-off row with an unknown encoding passes the key check");
        // Defence in depth: an unchecked document with an unknown column
        // encoding fails the load before the CREATE or the INSERT.
        Map<String, Object> doc = shippedDoc();
        first(doc, "column_encodings").put("encoding", "utf-16");
        BulkLoad.docForTests = doc;
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            SQLException x = raises(SQLException.class, "an unknown column encoding at load time",
                () -> c.loadRows("ICX_FU", rows(row("a")), new SmartWireLoad.Options().column("T", "NVARCHAR(5)")));
            check("XX000".equals(x.getSQLState()) && x.getMessage().contains("utf-16"), "the load names the encoding: " + x.getMessage());
            check(srv.createdSql.isEmpty() && !srv.words().contains("insert"), "no CREATE and no INSERT: " + srv.words());
        } finally {
            BulkLoad.docForTests = null;
        }
    }

    /**
     * RULE 18: a load that the driver fails after the server's INSERT may
     * have run, inside the caller's open transaction, marks that transaction
     * failed: COMMIT throws, ROLLBACK works. Before, the driver's own checks
     * (file never read, count above rows sent, MAXERRORS ignored) left the
     * transaction open and a COMMIT kept the rows of a load that had failed.
     */
    static void failedLoadInCallerTransaction() throws Exception {
        Path other = Files.createTempDirectory("icx-fu-tx").toRealPath();
        try {
            for (String why : new String[]{"file never read", "count above rows sent", "MAXERRORS ignored", "log outside the work directory"}) {
                try (LoadNps srv = new LoadNps()) {
                    srv.addTable("ADMIN", "ICX_FU", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
                    SmartWireLoad.Options o = new SmartWireLoad.Options();
                    Object[] r1 = row(1, "a"), r2 = row(2, "a");
                    if (why.equals("file never read")) srv.readFile = false;
                    else if (why.equals("count above rows sent")) srv.extraCount = 1;
                    else if (why.equals("MAXERRORS ignored")) { srv.honourMaxErrors = false; r2 = row(2, "toolong"); }
                    else { srv.logDirOverride = other.toString(); r2 = row(2, "toolong"); o.maxErrors(1); }
                    SmartWireConnection c = srv.connection();
                    c.setAutoCommit(false);
                    Object[] f1 = r1, f2 = r2;
                    raises(SQLException.class, "a failed load in the caller's transaction: " + why, () -> c.loadRows("ICX_FU", rows(f1, f2), o));
                    SQLException x = raises(SQLException.class, "COMMIT after: " + why, c::commit);
                    check("25P02".equals(x.getSQLState()) || "40000".equals(x.getSQLState()), "COMMIT is refused (" + why + "): " + x.getSQLState() + " " + x);
                    c.rollback();
                    check(srv.rows("ADMIN", "ICX_FU").isEmpty(), "ROLLBACK works and no row stays (" + why + ")");
                }
            }
        } finally {
            BulkLoad.removeTree(other, "test");
        }
    }

    /**
     * RULES 14, 16, 19: after the 'E' frame of a failed or cancelled load, the
     * drain reads an 'e' log file frame, an 'x' parser abort with a non-zero
     * field and a late 'l' file request, each by its own layout, to 'Z'. The
     * late 'l' gets the error frame and no file. The connection stays usable.
     * Before, the drain read every frame as [marker][length][body]: the 'x'
     * field and the 'e' directory length were taken as body lengths.
     */
    static void drainAfterErrorFrames() throws Exception {
        for (String frame : new String[]{"e", "x", "l"})
            for (String how : new String[]{"server error", "cancel"}) {
                String what = "frame " + frame + " after " + how;
                try (LoadNps srv = new LoadNps()) {
                    srv.addTable("ADMIN", "ICX_FU", "TABLE", "I", "INTEGER");
                    srv.addTable("ADMIN", "ICX_C", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");   // the table of cancelLoad
                    srv.lateFrame = frame;
                    SmartWireConnection c = srv.connection();
                    if (how.equals("cancel")) {
                        srv.waitCancel = true;
                        raises(SQLException.class, what, () -> BulkLoadB2Test.cancelLoad(c));
                    } else {
                        srv.errorAfterFile = "Permission denied on the table";
                        raises(SQLException.class, what, () -> c.loadRows("ICX_FU", rows(row(1))));
                    }
                    if (frame.equals("l")) check(srv.lateLoadRefused, "the late file request got the error frame: " + what);
                    srv.lateFrame = null; srv.errorAfterFile = null; srv.waitCancel = false;
                    check(c.loadRows("ICX_FU", rows(row(2))).getInserted() == 1, "the connection is in step after: " + what);
                    check(!c.isClosed(), "the connection stays open: " + what);
                }
            }
    }

    /** No exception in the chain holds the text. */
    static void noValue(SQLException e, String text, String what) {
        for (Throwable t = e; t != null; t = t instanceof SQLException && ((SQLException) t).getNextException() != null
                ? ((SQLException) t).getNextException() : t.getCause())
            check(t.getMessage() == null || !t.getMessage().contains(text), what + ": the message holds no field value: " + t.getMessage());
    }

    /**
     * EXCEPTION PRIVACY: an exception message names the row, the line, the
     * column and the error class, never a field value. The full server
     * reason (NPS quotes the field) stays in getBadRows().
     */
    @SuppressWarnings("unchecked")
    static void exceptionPrivacy() throws Exception {
        String secret = "SeCrEt";
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_FU", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)", "R", "REAL", "N", "VARCHAR(9)");
            SmartWireConnection c = srv.connection();
            // The bad-rows error (more bad rows than maxErrors).
            SmartWireLoad.BadRowsException e = raises(SmartWireLoad.BadRowsException.class, "a bad row that quotes the field",
                () -> c.loadRows("ICX_FU", rows(row(1, secret, 1.0f, "a"))));
            noValue(e, secret, "the bad-rows error");
            check(e.getMessage().contains("row 1") && e.getMessage().contains("column T"), "the message names row and column: " + e.getMessage());
            check(e.getBadRows().get(0).getReason().contains(secret), "getBadRows() keeps the full reason: " + e.getBadRows());
            // A value refusal of bulk-load.json (REAL infinity).
            SQLException r = raises(SQLException.class, "a refused value",
                () -> c.loadRows("ICX_FU", rows(row(1, "a", Float.POSITIVE_INFINITY, "a"))));
            // The value text is "inf"; the reason of the rule says "infinite".
            check(!r.getMessage().matches("(?s).*\\binf\\b.*"), "the value refusal holds no field value: " + r.getMessage());
            check(r.getMessage().contains("column R") && r.getMessage().contains("row 1"), "the row and the column: " + r.getMessage());
            // A character that LATIN9 cannot hold: the code point, not the character.
            SQLException l = raises(SQLException.class, "a character outside LATIN9",
                () -> c.loadRows("ICX_FU", rows(row(1, "a", 1.0f, "x\u4e2dy"))));
            noValue(l, "\u4e2d", "LATIN9");
            check(l.getMessage().contains("U+4E2D") && l.getMessage().contains("column N"), "the code point and the column: " + l.getMessage());
            // A year outside 1 to 9999 (a part of the value).
            SQLException y = raises(SQLException.class, "a year outside 1 to 9999",
                () -> c.loadRows("ICX_D", rows(row(java.time.LocalDate.of(12345, 6, 7))), new SmartWireLoad.Options().column("D", "DATE")));
            noValue(y, "12345", "the year");
        }
        // The next exception after a server error (bad rows within maxErrors).
        try (LoadNps srv = new LoadNps()) {
            srv.addTable("ADMIN", "ICX_FU", "TABLE", "I", "INTEGER", "T", "VARCHAR(1)");
            srv.errorAfterFile = "Permission denied on the table";
            SmartWireConnection c = srv.connection();
            SQLException e = raises(SQLException.class, "a server error after one logged bad row",
                () -> c.loadRows("ICX_FU", rows(row(1, secret)), new SmartWireLoad.Options().maxErrors(5)));
            check(e.getNextException() instanceof SmartWireLoad.BadRowsException, "the bad rows are attached");
            noValue(e, secret, "the next exception");
        }
        // The CSV reader: a character after a closing quote, and no text rule.
        Path tmp = Files.createTempDirectory("icx-fu-priv");
        try (LoadNps srv = new LoadNps()) {
            SmartWireConnection c = srv.connection();
            Path q = tmp.resolve("q.csv");
            Files.write(q, "T\n\"a\"\u00a7\n".getBytes(StandardCharsets.UTF_8));
            SQLException a = raises(SQLException.class, "a character after a closing quote", () -> c.loadCsv("ICX_Q", q));
            noValue(a, "\u00a7", "after the quote");
            check(a.getMessage().contains("U+00A7") && a.getMessage().contains("line 2"), "the code point and the line: " + a.getMessage());
            Map<String, Object> doc = shippedDoc();
            ((List<Map<String, Object>>) doc.get("text_rules")).removeIf(x -> "text".equals(x.get("kind")));
            BulkLoad.docForTests = doc;
            Path t = tmp.resolve("t.csv");
            Files.write(t, ("T\n" + secret + "\n").getBytes(StandardCharsets.UTF_8));
            SQLException k = raises(SQLException.class, "no text rule reads the value", () -> c.loadCsv("ICX_T", t));
            noValue(k, secret, "text_rules");
            check(k.getMessage().contains("line 2") && k.getMessage().contains("column T"), "the line and the column: " + k.getMessage());
        } finally {
            BulkLoad.docForTests = null;
            BulkLoad.removeTree(tmp, "test");
        }
    }
}
