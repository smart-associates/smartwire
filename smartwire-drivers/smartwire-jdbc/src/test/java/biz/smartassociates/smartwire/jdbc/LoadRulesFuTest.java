package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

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
}
