package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;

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
}
