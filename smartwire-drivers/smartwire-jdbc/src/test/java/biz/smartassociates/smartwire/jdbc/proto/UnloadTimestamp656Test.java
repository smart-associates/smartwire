package biz.smartassociates.smartwire.jdbc.proto;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.time.Clock;
import java.time.LocalDateTime;
import java.time.ZoneId;

/**
 * #656 owner decision: with unloadTimestamp=true and a taken name, the unload
 * writes NAME.YYYYMMDD-HHMMSS (local time), then .2, .3 when that is taken too.
 * The open is exclusive with no link follow; a warning names the new file.
 * Overwrite wins when both options are on. The option is off by default.
 */
public class UnloadTimestamp656Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        ZoneId z = ZoneId.systemDefault();
        WireConnection.unloadClock = Clock.fixed(LocalDateTime.of(2026, 12, 10, 9, 8, 7).atZone(z).toInstant(), z);
        try {
            File root = Files.createTempDirectory("sw656ts-").toFile().getCanonicalFile();
            for (String dir : new String[]{null, root.getPath()}) {
                String l = dir == null ? "no localDataDir: " : "localDataDir: ";
                File f = new File(root, "out.txt");
                File ts = new File(root, "out.txt.20261210-090807");
                File ts2 = new File(root, "out.txt.20261210-090807.2");
                write(f, "OLD\n");
                // Off by default: refused, as before.
                String[] r = unload(dir, f.getPath(), false, false);
                expect(l + "default: an existing file is refused", r[0] != null && r[0].contains("unloadOverwrite"), r[0]);
                // On: the timestamp name.
                r = unload(dir, f.getPath(), false, true);
                expect(l + "timestamp: the unload succeeds", r[0] == null, r[0]);
                expect(l + "timestamp: the rows go to NAME.YYYYMMDD-HHMMSS", read(ts).equals("1|a\n"), read(ts));
                expect(l + "timestamp: the existing file is unchanged", read(f).equals("OLD\n"), read(f));
                expect(l + "timestamp: a warning names the new file", r[1].contains(ts.getPath()), r[1]);
                // The timestamp name is taken too: .2. A link at .2 is skipped to .3.
                r = unload(dir, f.getPath(), false, true);
                expect(l + "timestamp taken: the rows go to .2", r[0] == null && read(ts2).equals("1|a\n"), r[0] + " " + read(ts2));
                File victim = File.createTempFile("sw656v", ".txt");
                write(victim, "PRECIOUS\n");
                File ts3 = new File(root, "out.txt.20261210-090807.3");
                Files.createSymbolicLink(ts3.toPath(), victim.toPath());
                File ts4 = new File(root, "out.txt.20261210-090807.4");
                r = unload(dir, f.getPath(), false, true);
                expect(l + "a link name is skipped, not followed", r[0] == null && read(ts4).equals("1|a\n")
                    && read(victim).equals("PRECIOUS\n"), r[0] + " " + read(ts4) + " " + read(victim));
                // Both on: overwrite wins.
                r = unload(dir, f.getPath(), true, true);
                expect(l + "both on: overwrite wins", r[0] == null && read(f).equals("1|a\n"), r[0] + " " + read(f));
                for (File x : root.listFiles()) x.delete();
                victim.delete();
                // A free name: no timestamp, no warning.
                r = unload(dir, f.getPath(), false, true);
                expect(l + "a free name is used as is", r[0] == null && read(f).equals("1|a\n") && r[1].isEmpty(), r[1]);
                f.delete();
            }
        } finally { WireConnection.unloadClock = null; }
        System.out.println("[OK] UnloadTimestamp656Test: " + checks + " checks");
    }

    static void write(File f, String s) throws Exception { Files.write(f.toPath(), s.getBytes(StandardCharsets.UTF_8)); }

    static String read(File f) throws Exception {
        return Files.isRegularFile(f.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)
            ? new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8) : "<absent>";
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) throw new AssertionError(what + ": got " + got);
    }

    /** Returns {refusal or null, notices}. */
    static String[] unload(String dir, String name, boolean overwrite, boolean timestamp) throws Exception {
        ByteArrayOutputStream wire = new ByteArrayOutputStream();
        wire.write(new byte[26]);
        byte[] p = name.getBytes(StandardCharsets.UTF_8);
        wire.write(new byte[]{0, 0, (byte) (p.length >>> 8), (byte) p.length});
        wire.write(p);
        WireConnection wc = new WireConnection();
        wc.localDataDir = dir;
        wc.unloadOverwrite = overwrite;
        WireConnection.class.getField("unloadTimestamp").setBoolean(wc, timestamp);
        wc.in = new ByteArrayInputStream(wire.toByteArray());
        wc.out = new ByteArrayOutputStream();
        Method m = WireConnection.class.getDeclaredMethod("extUnloadInit");
        m.setAccessible(true);
        OutputStream o = (OutputStream) m.invoke(wc);
        Field f = WireConnection.class.getDeclaredField("extRefused");
        f.setAccessible(true);
        Field n = WireConnection.class.getDeclaredField("lastNotices");
        n.setAccessible(true);
        String notices = String.valueOf(n.get(wc));
        if (o == null) return new String[]{String.valueOf(f.get(wc)), notices};
        o.write("1|a\n".getBytes(StandardCharsets.UTF_8));
        o.close();
        return new String[]{null, "[]".equals(notices) ? "" : notices};
    }
}
