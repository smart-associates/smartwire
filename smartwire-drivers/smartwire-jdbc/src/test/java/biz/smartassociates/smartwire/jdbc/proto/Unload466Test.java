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
 * #466: an unload replaces an existing file (it appended, so a repeated export
 * doubled the rows). With localDataDir, a relative file name resolves against
 * localDataDir (it resolved against the JVM working directory and was refused).
 */
public class Unload466Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        File root = Files.createTempDirectory("sw466-").toFile().getCanonicalFile();
        File sub = new File(root, "sub"); sub.mkdirs();

        File top = new File(root, "out.txt");
        twice("localDataDir, file in the root", root.getPath(), top.getPath(), top);
        File below = new File(sub, "out.txt");
        twice("localDataDir, file below a subdirectory", root.getPath(), below.getPath(), below);
        File plain = new File(root, "plain.txt");
        twice("no localDataDir", null, plain.getPath(), plain);

        File rel = new File(root, "rel.txt");
        twice("relative name resolves against localDataDir", root.getPath(), "rel.txt", rel);
        File relSub = new File(sub, "rel2.txt");
        twice("relative name with a directory", root.getPath(), "sub/rel2.txt", relSub);
        System.out.println("[OK] Unload466Test: " + checks + " checks");
    }

    /** Two unloads of the same rows must leave one copy of the rows. */
    static void twice(String label, String dir, String name, File expected) throws Exception {
        Files.write(expected.toPath(), "OLD ROW 1\nOLD ROW 2\nOLD ROW 3\n".getBytes(StandardCharsets.UTF_8));
        unload(dir, name, "1|a\n");
        unload(dir, name, "1|a\n");
        String got = new String(Files.readAllBytes(expected.toPath()), StandardCharsets.UTF_8);
        checks++;
        if (!got.equals("1|a\n")) throw new AssertionError(label + ": file holds " + got.replace("\n", "\\n"));
    }

    static void unload(String dir, String name, String data) throws Exception {
        ByteArrayOutputStream wire = new ByteArrayOutputStream();
        wire.write(new byte[26]);
        byte[] p = name.getBytes(StandardCharsets.UTF_8);
        wire.write(new byte[]{0, 0, (byte) (p.length >>> 8), (byte) p.length});
        wire.write(p);
        WireConnection wc = new WireConnection();
        wc.localDataDir = dir;
        wc.unloadOverwrite = true;   // #656: this test covers the overwrite mode
        wc.in = new ByteArrayInputStream(wire.toByteArray());
        wc.out = new ByteArrayOutputStream();
        Method m = WireConnection.class.getDeclaredMethod("extUnloadInit");
        m.setAccessible(true);
        OutputStream o = (OutputStream) m.invoke(wc);
        Field f = WireConnection.class.getDeclaredField("extRefused");
        f.setAccessible(true);
        if (o == null) throw new AssertionError(name + ": unload refused: " + f.get(wc));
        o.write(data.getBytes(StandardCharsets.UTF_8));
        o.close();
    }
}
