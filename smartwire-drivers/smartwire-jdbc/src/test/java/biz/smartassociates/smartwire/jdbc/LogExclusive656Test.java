package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * #656: the server names the load log and bad files (.nzlog, .nzbad). The
 * driver must open them exclusively and never follow a link: an existing file
 * or link is not written (the log is discarded with a warning, #350), and the
 * load does not fail. Runs with and without localDataDir.
 */
public class LogExclusive656Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        for (boolean confined : new boolean[]{false, true}) {
            Path dir = Files.createTempDirectory("sw656log");
            Path victim = Files.createTempFile("sw656victim", ".txt");
            String l = confined ? "localDataDir: " : "no localDataDir: ";
            try {
                Files.write(victim, "PRECIOUS\n".getBytes(StandardCharsets.UTF_8));
                Path existing = dir.resolve("T.SWTEST.nzlog");
                Files.write(existing, "OLD LOG\n".getBytes(StandardCharsets.UTF_8));
                Files.createSymbolicLink(dir.resolve("T.SWTEST.nzbad"), victim);

                FakeWire f = new FakeWire();
                f.e(dir.toString(), "T.SWTEST", 1, "new log\n")
                 .e(dir.toString(), "T.SWTEST", 2, "bad row\n")
                 .C("INSERT 0 1").Z().select("A", "7").Z();
                WireConnection w = f.wire();
                if (confined) w.localDataDir = dir.toString();
                String err = null;
                try { w.query("INSERT INTO t SELECT * FROM EXTERNAL 'x'"); }
                catch (java.io.IOException e) { err = e.getMessage(); }
                expect(l + "the load does not fail", err == null, err);
                expect(l + "an existing log file is unchanged",
                    new String(Files.readAllBytes(existing), StandardCharsets.UTF_8).equals("OLD LOG\n"),
                    new String(Files.readAllBytes(existing), StandardCharsets.UTF_8));
                expect(l + "a link at the bad file name is not followed",
                    new String(Files.readAllBytes(victim), StandardCharsets.UTF_8).equals("PRECIOUS\n"),
                    new String(Files.readAllBytes(victim), StandardCharsets.UTF_8));
                expect(l + "a warning names the discarded log",
                    w.lastNotices.stream().anyMatch(n -> n.contains("T.SWTEST.nzlog")), String.valueOf(w.lastNotices));
                expect(l + "the session stays in step", "7".equals(w.query("SELECT 7").rows.get(0)[0]), "");

                // A new log name is still written.
                Files.delete(existing);
                FakeWire g = new FakeWire();
                g.e(dir.toString(), "T.SWTEST", 1, "fresh\n").C("INSERT 0 1").Z();
                WireConnection w2 = g.wire();
                if (confined) w2.localDataDir = dir.toString();
                w2.query("INSERT INTO t SELECT * FROM EXTERNAL 'x'");
                expect(l + "a new log file is written",
                    new String(Files.readAllBytes(existing), StandardCharsets.UTF_8).equals("fresh\n"), "missing");
            } finally {
                try (var s = Files.list(dir)) { s.forEach(p -> p.toFile().delete()); }
                Files.deleteIfExists(dir); Files.deleteIfExists(victim);
            }
        }
        System.out.println("[OK] LogExclusive656Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
