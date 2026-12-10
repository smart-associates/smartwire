package biz.smartassociates.smartwire.jdbc.proto;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/**
 * #656: an unload must not replace an existing local file unless the caller
 * sets unloadOverwrite=true. The refusal names the path and the property and
 * leaves the old file unchanged. A new file is still created.
 */
public class Unload656Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        File root = Files.createTempDirectory("sw656-").toFile().getCanonicalFile();
        File sub = new File(root, "sub"); sub.mkdirs();
        for (String dir : new String[]{null, root.getPath()}) {
            for (File f : new File[]{new File(root, "a.txt"), new File(sub, "b.txt")}) {
                String l = (dir == null ? "no localDataDir" : "localDataDir") + ", " + f.getName();
                Files.deleteIfExists(f.toPath());
                // A new file: the unload creates it.
                expect(l + ": new file is written", unload(dir, f.getPath(), false) == null
                    && read(f).equals("1|a\n"), read(f));
                // An existing file, default: refused, file unchanged.
                Files.write(f.toPath(), "OLD\n".getBytes(StandardCharsets.UTF_8));
                String err = unload(dir, f.getPath(), false);
                expect(l + ": existing file is refused", err != null && err.contains(f.getPath())
                    && err.contains("unloadOverwrite"), err);
                expect(l + ": existing file is unchanged", read(f).equals("OLD\n"), read(f));
                // unloadOverwrite=true: replaced.
                expect(l + ": overwrite=true replaces", unload(dir, f.getPath(), true) == null
                    && read(f).equals("1|a\n"), read(f));
                Files.delete(f.toPath());

                // Review of PR #841: even with unloadOverwrite=true, a link is
                // never followed. The link target stays unchanged.
                File victim = File.createTempFile("sw656victim", ".txt");
                Files.write(victim.toPath(), "PRECIOUS\n".getBytes(StandardCharsets.UTF_8));
                Files.createSymbolicLink(f.toPath(), victim.toPath());
                err = unload(dir, f.getPath(), true);
                expect(l + ": overwrite=true refuses a link", err != null && err.contains("symbolic link"), err);
                expect(l + ": the link target is unchanged", read(victim).equals("PRECIOUS\n"), read(victim));
                Files.delete(f.toPath()); victim.delete();

                // An existing FIFO is accepted (same rule as the other drivers):
                // no create, no truncate, data reaches the reader.
                for (boolean ow : new boolean[]{false, true}) {
                    new ProcessBuilder("mkfifo", f.getPath()).inheritIO().start().waitFor();
                    final byte[][] got = new byte[1][];
                    Thread rd = new Thread(() -> {
                        try { got[0] = Files.readAllBytes(f.toPath()); } catch (Exception e) { got[0] = new byte[0]; }
                    });
                    rd.start();
                    err = unload(dir, f.getPath(), ow);
                    rd.join(10000);
                    expect(l + ": a FIFO is accepted (overwrite=" + ow + ")", err == null, err);
                    expect(l + ": the FIFO reader gets the rows (overwrite=" + ow + ")",
                        got[0] != null && new String(got[0], StandardCharsets.UTF_8).equals("1|a\n"),
                        got[0] == null ? "null" : new String(got[0], StandardCharsets.UTF_8));
                    Files.delete(f.toPath());
                }
            }
        }
        System.out.println("[OK] Unload656Test: " + checks + " checks");
    }

    static String read(File f) throws Exception {
        return f.exists() ? new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8) : "<absent>";
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) throw new AssertionError(what + ": got " + got);
    }

    /** Returns null on success, else the recorded refusal. */
    static String unload(String dir, String name, boolean overwrite) throws Exception {
        ByteArrayOutputStream wire = new ByteArrayOutputStream();
        wire.write(new byte[26]);
        byte[] p = name.getBytes(StandardCharsets.UTF_8);
        wire.write(new byte[]{0, 0, (byte) (p.length >>> 8), (byte) p.length});
        wire.write(p);
        WireConnection wc = new WireConnection();
        wc.localDataDir = dir;
        WireConnection.class.getField("unloadOverwrite").setBoolean(wc, overwrite);
        wc.in = new ByteArrayInputStream(wire.toByteArray());
        wc.out = new ByteArrayOutputStream();
        Method m = WireConnection.class.getDeclaredMethod("extUnloadInit");
        m.setAccessible(true);
        OutputStream o = (OutputStream) m.invoke(wc);
        Field f = WireConnection.class.getDeclaredField("extRefused");
        f.setAccessible(true);
        if (o == null) return String.valueOf(f.get(wc));
        o.write("1|a\n".getBytes(StandardCharsets.UTF_8));
        o.close();
        return null;
    }
}
