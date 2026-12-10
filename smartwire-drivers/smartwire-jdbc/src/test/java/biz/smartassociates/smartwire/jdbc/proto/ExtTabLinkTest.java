package biz.smartassociates.smartwire.jdbc.proto;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.IOException;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/**
 * (#51) With localDataDir set, a symlink or a multiply-linked file at the final
 * component of an external-table path must be refused, and every refused LOAD
 * must answer with the fixed 12-byte EXTAB error frame (#292: int32 2, then
 * "ER" and "OR" with int16 lengths; no path, no reason), never DONE.
 *
 * Unload goes through extUnloadInit() with in-memory streams; load goes through
 * query() on a loopback socket, as in ExtTabLoadErrorTest. Plain main() test.
 */
public class ExtTabLinkTest {

    private static int checks = 0;
    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }


    public static void main(String[] args) throws Exception {
        File base = Files.createTempDirectory("sw51-").toFile().getCanonicalFile();
        File root = new File(base, "root"); root.mkdirs();
        File secret = new File(base, "outside_secret");
        Files.write(secret.toPath(), "TOPSECRETBODY".getBytes(StandardCharsets.UTF_8));

        File link = new File(root, "link");
        boolean haveSymlink = true;
        try { Files.createSymbolicLink(link.toPath(), secret.toPath()); }
        catch (UnsupportedOperationException | IOException e) {
            haveSymlink = false; System.out.println("skip symlink cases: " + e);
        }
        File hard = new File(root, "hard");
        boolean haveHard = true;
        try { Files.createLink(hard.toPath(), secret.toPath()); }
        catch (UnsupportedOperationException | IOException e) {
            haveHard = false; System.out.println("skip hard link cases: " + e);
        }

        if (haveSymlink) {
            expectUnloadRefused("unload symlink at final component", root, link, secret, "symbolic link");
            expectLoadRefused("load symlink at final component", root, link, "symbolic link");
        }
        if (haveHard) {
            expectUnloadRefused("unload hard link to outside file", root, hard, secret, "hard links");
            expectLoadRefused("load hard link to outside file", root, hard, "hard links");
        }
        // the older #5 refusal must use the same frame
        expectLoadRefused("load path outside the root", root, secret, "outside the configured localDataDir");

        // controls: a plain file works for unload; unset localDataDir is unchanged
        File plain = new File(root, "plain.out");
        WireConnection wc = unloadInit(root, plain);
        check(wc != null && extRefused(wc) == null, "plain file unload not refused: " + extRefused(wc));
        check(plain.exists(), "plain file created");
        if (haveSymlink) {
            WireConnection open = unloadInit(null, link);
            // #656: without unloadOverwrite, an existing name (a link too) is refused.
            String why = extRefused(open);
            check(why != null && why.contains("unloadOverwrite"), "unset localDataDir: an existing link is refused by #656: " + why);
        }

        System.out.println("[OK] ExtTabLinkTest: " + checks + " checks passed");
    }

    // ---- unload --------------------------------------------------------

    private static WireConnection unloadInit(File root, File path) throws Exception {
        ByteArrayOutputStream wire = new ByteArrayOutputStream();
        wire.write(new byte[26]);
        byte[] p = path.getPath().getBytes(StandardCharsets.UTF_8);
        wire.write(new byte[]{(byte) (p.length >>> 24), (byte) (p.length >>> 16), (byte) (p.length >>> 8), (byte) p.length});
        wire.write(p);
        WireConnection wc = new WireConnection();
        wc.localDataDir = root == null ? null : root.getPath();
        wc.in = new ByteArrayInputStream(wire.toByteArray());
        wc.out = new ByteArrayOutputStream();
        Method m = WireConnection.class.getDeclaredMethod("extUnloadInit");
        m.setAccessible(true);
        Object o = m.invoke(wc);
        if (o != null) ((OutputStream) o).close();
        return wc;
    }

    private static String extRefused(WireConnection wc) throws Exception {
        Field f = WireConnection.class.getDeclaredField("extRefused");
        f.setAccessible(true);
        return (String) f.get(wc);
    }

    private static void expectUnloadRefused(String label, File root, File path, File outside, String needle) throws Exception {
        byte[] before = Files.readAllBytes(outside.toPath());
        // open + write through the real handler: the handler must not hand back
        // a stream onto the outside file
        ByteArrayOutputStream wire = new ByteArrayOutputStream();
        wire.write(new byte[26]);
        byte[] p = path.getPath().getBytes(StandardCharsets.UTF_8);
        wire.write(new byte[]{0, 0, (byte) (p.length >>> 8), (byte) p.length});
        wire.write(p);
        WireConnection wc = new WireConnection();
        wc.localDataDir = root.getPath();
        // #656: overwrite on, so the link checks (not the exists refusal) must fire.
        wc.unloadOverwrite = true;
        wc.in = new ByteArrayInputStream(wire.toByteArray());
        wc.out = new ByteArrayOutputStream();
        Method m = WireConnection.class.getDeclaredMethod("extUnloadInit");
        m.setAccessible(true);
        Object stream = m.invoke(wc);
        check(stream == null, label + ": a stream was returned for a refused path");
        String why = extRefused(wc);
        check(why != null && why.contains(needle), label + ": refusal not recorded: " + why);
        check(java.util.Arrays.equals(before, Files.readAllBytes(outside.toPath())), label + ": outside file changed");
        System.out.println("ok " + label + ": " + why);
    }

    // ---- load ----------------------------------------------------------

    private static void expectLoadRefused(String label, File root, File path, String needle) throws Exception {
        String fileName = path.getPath();
        final ByteArrayOutputStream got = new ByteArrayOutputStream();
        try (ServerSocket srv = new ServerSocket(0)) {
            Thread server = new Thread(() -> {
                try (Socket s = srv.accept()) {
                    DataInputStream in = new DataInputStream(new BufferedInputStream(s.getInputStream()));
                    OutputStream out = s.getOutputStream();
                    in.readNBytes(5);
                    while (in.readByte() != 0) { }
                    out.write(new byte[]{'l', -1, -1, -1, -1, 0, 0, 0, 0});
                    out.write(fileName.getBytes(StandardCharsets.UTF_8));
                    out.write(0);
                    out.write(new byte[]{0, 0, 0, 1});
                    out.flush();
                    in.readNBytes(4);                                  // client version
                    out.write(new byte[]{0, 0, 0, 1, 0, 1, 0, 0});     // format, block size 65536
                    out.flush();
                    got.write(in.readNBytes(12));                      // #292: NPS reads 12 bytes
                    byte[] e = "ERROR:  Transaction rolled back by client\0".getBytes(StandardCharsets.UTF_8);
                    out.write(new byte[]{'E', 0, 0, 0, 0, 0, 0, 0, (byte) e.length});
                    out.write(e);
                    out.write(new byte[]{'Z', 0, 0, 0, 0, 0, 0, 0, 0});
                    out.flush();
                    s.setSoTimeout(300);
                    try { if (in.read() >= 0) got.write('!'); } catch (java.net.SocketTimeoutException quiet) { }
                } catch (IOException ignored) {
                }
            });
            server.start();
            try (Socket client = new Socket("127.0.0.1", srv.getLocalPort())) {
                WireConnection wc = new WireConnection();
                wc.sock = client;
                wc.localDataDir = root.getPath();
                wc.in = new BufferedInputStream(client.getInputStream());
                wc.out = new BufferedOutputStream(client.getOutputStream());
                try {
                    wc.query("SELECT 1 FROM EXTERNAL '" + fileName + "'");
                    check(false, label + ": query must fail");
                } catch (IOException e) {
                    check(e.getMessage().contains(needle), label + ": local error lacks the reason: " + e.getMessage());
                }
                server.join();
            }
        }
        ByteArrayOutputStream want = new ByteArrayOutputStream();
        want.write(new byte[]{0, 0, 0, 2, 0, 2, 'E', 'R', 0, 2, 'O', 'R'});
        check(java.util.Arrays.equals(want.toByteArray(), got.toByteArray()),
              label + ": exact frame bytes differ. got=" + new String(got.toByteArray(), StandardCharsets.ISO_8859_1));
        check(!new String(got.toByteArray(), StandardCharsets.ISO_8859_1).contains("TOPSECRETBODY"), label + ": content leaked");
        System.out.println("ok " + label);
    }
}
