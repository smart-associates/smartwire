package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.File;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * #350: the server sends the load log ('e') AFTER the load. With localDataDir
 * set and the log directory outside it, the driver failed the statement at 'Z',
 * but the server had already committed the rows. A retry loaded them twice.
 * The driver must not write the log, must warn, and must not fail the load.
 */
public class LogOutside350Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        Path root = Files.createTempDirectory("sw350root");
        Path outside = Files.createTempDirectory("sw350out");
        try {
            FakeWire f = new FakeWire();
            f.e(outside.toString(), "T.SWTEST", 1, "load log text\n")
             .C("INSERT 0 6").Z().select("A", "7").Z();
            WireConnection w = f.wire();
            w.localDataDir = root.toString();
            WireConnection.Result r = null; String err = null;
            try { w.query("INSERT INTO t SELECT * FROM EXTERNAL 'x'"); }
            catch (java.io.IOException e) { err = e.getMessage(); }
            expect("a committed load with a log outside localDataDir does not throw", err == null, err);
            expect("the log outside localDataDir is not written",
                !new File(outside.toFile(), "T.SWTEST.nzlog").exists(), "written");
            expect("a warning names the discarded log",
                w.lastNotices.stream().anyMatch(n -> n.contains("T.SWTEST.nzlog") && n.contains("localDataDir")),
                String.valueOf(w.lastNotices));
            expect("the session stays in step", "7".equals(w.query("SELECT 7").rows.get(0)[0]), "");

            // A log inside localDataDir is still written.
            FakeWire g = new FakeWire();
            g.e(root.toString(), "T.SWTEST", 1, "inside\n").C("INSERT 0 1").Z();
            WireConnection w2 = g.wire();
            w2.localDataDir = root.toString();
            w2.query("INSERT INTO t SELECT * FROM EXTERNAL 'x'");
            expect("a log inside localDataDir is written",
                new File(root.toFile(), "T.SWTEST.nzlog").exists(), "missing");
        } finally {
            for (Path d : new Path[]{root, outside}) {
                try (var s = Files.list(d)) { s.forEach(p -> p.toFile().delete()); }
                Files.deleteIfExists(d);
            }
        }
        System.out.println("[OK] LogOutside350Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
