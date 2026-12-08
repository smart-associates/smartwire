package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * #184: an external-table load that hits MAXERRORS gets the 'x' parser-abort
 * frame, then the log files ('e'), then the ERROR and 'Z' (raw-wire trace on
 * NPS 7.2 and 11.2, 2026-12-08). The driver threw at 'x' and closed the
 * socket while the server was still in the query; a close at that point can
 * restart NPS 7.2. The driver must read on to 'Z', report the server error
 * and keep the session.
 */
public class ExtAbort184Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        Path logs = Files.createTempDirectory("sw184");
        try {
            FakeWire f = new FakeWire();
            f.x().e(logs.toString(), "T.DB", 1, "bad #: 1: 2(11) [6, NUMERIC(12,3)]\n")
             .E("External Table : count of bad input rows reached maxerrors limit").Z()
             .select("A", "7").Z();
            WireConnection w = f.wire();
            try {
                w.query("INSERT INTO t SELECT * FROM EXTERNAL 'f' (a INT) USING (REMOTESOURCE 'odbc' MAXERRORS 1)");
                fail("a parser abort did not throw");
            } catch (IOException e) {
                expect("parser abort: the error is the server text, not the abort frame",
                    e.getMessage().contains("count of bad input rows reached maxerrors limit"), e.getMessage());
            }
            expect("parser abort: the session stays open", w.isOpen(), "closed");
            WireConnection.Result r = w.query("SELECT 7");
            expect("parser abort: the next query reads its own answer", r != null && "7".equals(r.rows.get(0)[0]), String.valueOf(r));

            // An 'x' with no ERROR after it must still fail the statement at 'Z'.
            FakeWire g = new FakeWire();
            g.x().C("INSERT 0 0").Z().select("A", "8").Z();
            WireConnection w2 = g.wire();
            try {
                w2.query("INSERT INTO t SELECT * FROM EXTERNAL 'f' (a INT)");
                fail("a parser abort without an ERROR read as success");
            } catch (IOException e) {
                expect("abort without ERROR: the error names the parser abort", e.getMessage().contains("parser abort"), e.getMessage());
            }
            expect("abort without ERROR: the session stays open and in step",
                w2.isOpen() && "8".equals(w2.query("SELECT 8").rows.get(0)[0]), "");
        } finally {
            try (var s = Files.list(logs)) { s.forEach(p -> p.toFile().delete()); }
            Files.deleteIfExists(logs);
        }
        System.out.println("[OK] ExtAbort184Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
    static void fail(String what) { expect(what, false, ""); }
}
