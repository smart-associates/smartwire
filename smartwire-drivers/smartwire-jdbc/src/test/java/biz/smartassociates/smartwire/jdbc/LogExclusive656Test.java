package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * #656: the server names the load log and bad files (.nzlog, .nzbad). The
 * driver must open them exclusively and never follow a link. Owner decision:
 * an existing file or link is not written; the log goes to the first free name
 * NAME.2, NAME.3, ... and a warning names it. The load does not fail (#350).
 * Runs with and without localDataDir.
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
                Path log2 = dir.resolve("T.SWTEST.nzlog.2"), bad2 = dir.resolve("T.SWTEST.nzbad.2");
                expect(l + "the log goes to the next free name",
                    Files.exists(log2) && new String(Files.readAllBytes(log2), StandardCharsets.UTF_8).equals("new log\n"), "missing");
                expect(l + "the bad file goes to the next free name, not through the link",
                    Files.isRegularFile(bad2, java.nio.file.LinkOption.NOFOLLOW_LINKS)
                    && new String(Files.readAllBytes(bad2), StandardCharsets.UTF_8).equals("bad row\n"), "missing");
                expect(l + "a warning names the new log file",
                    w.lastNotices.stream().anyMatch(n -> n.contains(log2.toString())), String.valueOf(w.lastNotices));
                // A third load with .2 taken goes to .3.
                FakeWire h = new FakeWire();
                h.e(dir.toString(), "T.SWTEST", 1, "third\n").C("INSERT 0 1").Z();
                WireConnection w3 = h.wire();
                if (confined) w3.localDataDir = dir.toString();
                w3.query("INSERT INTO t SELECT * FROM EXTERNAL 'x'");
                expect(l + "the next load goes to .3",
                    new String(Files.readAllBytes(dir.resolve("T.SWTEST.nzlog.3")), StandardCharsets.UTF_8).equals("third\n"), "missing");
                expect(l + "the session stays in step", "7".equals(w.query("SELECT 7").rows.get(0)[0]), "");

                // Review of PR #841: an existing FIFO counts as taken (next name),
                // and a link that appears between the check and the open also
                // moves the log to the next name; it is never dropped.
                Path nzstats = dir.resolve("T.SWTEST.nzstats");
                new ProcessBuilder("mkfifo", nzstats.toString()).inheritIO().start().waitFor();
                Path raceName = dir.resolve("T.SWTEST.nzlog.4");
                java.util.concurrent.atomic.AtomicBoolean raced = new java.util.concurrent.atomic.AtomicBoolean();
                WireConnection.extTestBeforeLogOpen = file -> {
                    if (file.toPath().equals(raceName) && raced.compareAndSet(false, true)) {
                        try { Files.createSymbolicLink(raceName, victim); } catch (Exception e) { throw new RuntimeException(e); }
                    }
                };
                try {
                    FakeWire k = new FakeWire();
                    k.e(dir.toString(), "T.SWTEST", 3, "stats\n").e(dir.toString(), "T.SWTEST", 1, "fourth\n")
                     .C("INSERT 0 1").Z();
                    WireConnection wk = k.wire();
                    if (confined) wk.localDataDir = dir.toString();
                    wk.query("INSERT INTO t SELECT * FROM EXTERNAL 'x'");
                    expect(l + "a FIFO log name counts as taken",
                        new String(Files.readAllBytes(dir.resolve("T.SWTEST.nzstats.2")), StandardCharsets.UTF_8).equals("stats\n"), "missing");
                    expect(l + "the race hook fired", raced.get(), "no");
                    expect(l + "a link that appears in the window moves the log to the next name",
                        Files.isRegularFile(dir.resolve("T.SWTEST.nzlog.5"), java.nio.file.LinkOption.NOFOLLOW_LINKS)
                        && new String(Files.readAllBytes(dir.resolve("T.SWTEST.nzlog.5")), StandardCharsets.UTF_8).equals("fourth\n"),
                        String.valueOf(wk.lastNotices));
                    expect(l + "the race link target is unchanged",
                        new String(Files.readAllBytes(victim), StandardCharsets.UTF_8).equals("PRECIOUS\n"), "changed");
                } finally { WireConnection.extTestBeforeLogOpen = null; }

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
