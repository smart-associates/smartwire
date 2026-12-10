package biz.smartassociates.smartwire.jdbc.proto;

import java.io.File;
import java.io.IOException;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * (#122) With localDataDir set, a directory on an unload path that a co-user
 * swaps for a symlink to outside the root, after checkedExtTabFile approved
 * the path, must not make the driver create or write a file outside the
 * root. Runs the REAL checkedExtTabFile and openExtOut on a temp tree. Where
 * the JDK gives a SecureDirectoryStream (Linux) the walk refuses the swapped
 * directory; elsewhere a write below a subdirectory is refused outright.
 * Plain main() test.
 */
public class ExtTabParentSwap122Test {

    private static int checks = 0;
    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    static WireConnection conn(Path root) throws Exception {
        Field uf = Class.forName("sun.misc.Unsafe").getDeclaredField("theUnsafe");
        uf.setAccessible(true);
        Object u = uf.get(null);
        WireConnection wc = (WireConnection) u.getClass().getMethod("allocateInstance", Class.class)
            .invoke(u, WireConnection.class);
        wc.localDataDir = root.toString();
        return wc;
    }

    static Object call(WireConnection wc, String name, File f) throws Exception {
        // #466/#656: openExtOut takes an output mode; OUT_TRUNCATE (1) is the
        // unloadOverwrite=true open, the path with the most file access.
        boolean open = name.equals("openExtOut");
        Method m = open ? WireConnection.class.getDeclaredMethod(name, File.class, int.class)
                        : WireConnection.class.getDeclaredMethod(name, File.class);
        m.setAccessible(true);
        try { return open ? m.invoke(wc, f, WireConnection.OUT_TRUNCATE) : m.invoke(wc, f); }
        catch (InvocationTargetException e) {
            if (e.getCause() instanceof Exception) throw (Exception) e.getCause();
            throw e;
        }
    }

    public static void main(String[] args) throws Exception {
        Path base = Files.createTempDirectory("sw122-").toRealPath();
        Path root = base.resolve("root"), sub = root.resolve("sub"), out = base.resolve("outside");
        Files.createDirectories(sub);
        Files.createDirectories(out);
        WireConnection wc = conn(root);
        boolean secure = Files.newDirectoryStream(root) instanceof java.nio.file.SecureDirectoryStream;

        for (boolean inWindow : new boolean[] { false, true }) {
            String label = inWindow ? "swap after the walk opened the root" : "swap before the open";
            File f = (File) call(wc, "checkedExtTabFile", sub.resolve("unload.dat").toFile());
            boolean[] swapped = { false };
            Runnable swap = () -> {
                swapped[0] = true;
                try {
                    Files.move(sub, root.resolve("sub.old"));
                    Files.createSymbolicLink(sub, out);
                } catch (IOException e) { throw new RuntimeException(e); }
            };
            if (inWindow) WireConnection.extTestAfterRoot = () -> { WireConnection.extTestAfterRoot = null; swap.run(); };
            else swap.run();
            try {
                OutputStream o = (OutputStream) call(wc, "openExtOut", f);
                o.write("SERVER-DATA\n".getBytes(StandardCharsets.UTF_8));
                o.close();
                check(false, label + ": the write was not refused");
            } catch (IOException e) {
                check(e.getMessage().contains("#122") || e.getMessage().contains("#51"),
                    label + ": unexpected error " + e);
                System.out.println("ok   " + label + ": " + e.getMessage());
            } finally {
                WireConnection.extTestAfterRoot = null;
            }
            check(!Files.exists(out.resolve("unload.dat")), label + ": a file was created outside localDataDir");
            // Without a SecureDirectoryStream the refusal comes before the
            // in-window hook, so no swap ran.
            if (swapped[0]) {
                Files.delete(sub);
                Files.move(root.resolve("sub.old"), sub);
            }
        }

        // control: a write directly in the root always works
        OutputStream o = (OutputStream) call(wc, "openExtOut",
            (File) call(wc, "checkedExtTabFile", root.resolve("top.dat").toFile()));
        o.write("DATA\n".getBytes(StandardCharsets.UTF_8));
        o.close();
        check(new String(Files.readAllBytes(root.resolve("top.dat")), StandardCharsets.UTF_8).equals("DATA\n"),
            "control: write directly in the root");
        System.out.println("ok   control: write directly in the root");

        // control: below a subdirectory with no swap, the walk writes inside
        // (SecureDirectoryStream platforms); elsewhere it is refused (#122).
        File f = (File) call(wc, "checkedExtTabFile", sub.resolve("ok.dat").toFile());
        try {
            o = (OutputStream) call(wc, "openExtOut", f);
            o.write("SUB\n".getBytes(StandardCharsets.UTF_8));
            o.close();
            check(secure, "control: a subdirectory write was accepted without a SecureDirectoryStream");
            check(Files.exists(sub.resolve("ok.dat")), "control: the walked write did not land inside");
            System.out.println("ok   control: write below a subdirectory through the walk");
        } catch (IOException e) {
            check(!secure && e.getMessage().contains("#122"), "control: subdirectory write failed: " + e);
            System.out.println("ok   control: subdirectory write refused (no SecureDirectoryStream)");
        }
        System.out.println("PASS ExtTabParentSwap122Test (" + checks + " checks)");
    }
}
