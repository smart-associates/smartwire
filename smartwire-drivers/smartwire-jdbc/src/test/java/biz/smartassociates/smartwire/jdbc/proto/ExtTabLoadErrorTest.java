package biz.smartassociates.smartwire.jdbc.proto;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/**
 * (#29) A client-side external-table load whose local file cannot be opened
 * must answer the server with EXTAB_SOCK_ERROR, not leave it waiting.
 * (#292) The frame is the fixed 12 bytes; the server answers it with 'E' and
 * 'Z', and the connection stays open. The driver reports the file error
 * with the server text. ExtLoadFrame292Test covers the rest of #292.
 *
 * A loopback ServerSocket plays the server: it sends the 'l' message for a
 * file that does not exist, reads exactly 12 bytes as NPS does, and answers
 * with 'E' and 'Z'. Plain main() test, no JUnit (see ExtTabPathTest).
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.proto.ExtTabLoadErrorTest
 */
public class ExtTabLoadErrorTest {

    private static int checks = 0;

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    public static void main(String[] args) throws Exception {
        String missing = "/tmp/sw29_missing_" + System.nanoTime() + ".dat";
        testLoadError(missing, "No such file or directory");
        System.out.println("[OK] ExtTabLoadErrorTest: " + checks + " checks passed");
    }

    private static void testLoadError(String fileName, String osText) throws Exception {
        final ByteArrayOutputStream got = new ByteArrayOutputStream();
        try (ServerSocket srv = new ServerSocket(0)) {
            Thread server = new Thread(() -> {
                try (Socket s = srv.accept()) {
                    DataInputStream in = new DataInputStream(new BufferedInputStream(s.getInputStream()));
                    java.io.OutputStream out = s.getOutputStream();
                    // the client's 'P' query message: 5 header bytes up to the NUL
                    in.readNBytes(5);
                    while (in.readByte() != 0) { }
                    // 'l' + marker + length + name\0 + host version
                    out.write(new byte[]{'l', -1, -1, -1, -1, 0, 0, 0, 0});
                    out.write(fileName.getBytes(StandardCharsets.ISO_8859_1));
                    out.write(0);
                    out.write(new byte[]{0, 0, 0, 1});
                    out.flush();
                    in.readNBytes(4);                         // client version
                    out.write(new byte[]{0, 0, 0, 1, 0, 1, 0, 0});  // format, block size 65536
                    out.flush();
                    // #292: NPS reads exactly 12 bytes, then answers.
                    got.write(in.readNBytes(12));
                    byte[] e = "ERROR:  Transaction rolled back by client\0".getBytes(StandardCharsets.UTF_8);
                    out.write(new byte[]{'E', 0, 0, 0, 0, 0, 0, 0, (byte) e.length});
                    out.write(e);
                    out.write(new byte[]{'Z', 0, 0, 0, 0, 0, 0, 0, 0});
                    out.flush();
                    // Any later byte would be a stray command; the client sends nothing more.
                    s.setSoTimeout(300);
                    try { if (in.read() >= 0) got.write('!'); } catch (java.net.SocketTimeoutException quiet) { }
                } catch (IOException ignored) {
                }
            });
            server.start();

            try (Socket client = new Socket("127.0.0.1", srv.getLocalPort())) {
                WireConnection wc = new WireConnection();
                wc.sock = client;
                wc.in = new BufferedInputStream(client.getInputStream());
                wc.out = new BufferedOutputStream(client.getOutputStream());
                check(wc.isOpen(), "connection starts open");
                try {
                    wc.query("SELECT 1 FROM EXTERNAL '" + fileName + "'");
                    check(false, "query must throw the file error");
                } catch (IOException e) {
                    check(e.getMessage().contains(osText),
                            "error must carry the OS error text: " + e.getMessage());
                    check(e.getMessage().contains(fileName),
                            "error must name the file: " + e.getMessage());
                    check(e.getMessage().contains("Transaction rolled back by client"),
                            "error must carry the server text: " + e.getMessage());
                    System.out.println("ok load error: " + e.getMessage());
                }
                server.join();

                check(java.util.Arrays.equals(got.toByteArray(),
                        new byte[]{0, 0, 0, 2, 0, 2, 'E', 'R', 0, 2, 'O', 'R'}),
                        "the frame is the fixed 12 bytes, with no stray byte after it");
                check(wc.isOpen(), "the connection stays open (#292)");
            }
        }
    }
}
