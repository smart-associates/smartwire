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
 * must answer the server with EXTAB_SOCK_ERROR, not leave it waiting. The
 * server then ends the session, so the driver must report the file error and
 * treat the connection as closed.
 *
 * A loopback ServerSocket plays the server: it sends the 'l' message for a
 * file that does not exist, reads what the client writes and closes the
 * socket as NPS does. Plain main() test, no JUnit (see ExtTabPathTest).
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
                    // the answer: everything up to the frame's last byte
                    got.write(in.readNBytes(4));
                    int ml = in.readUnsignedShort();
                    got.write(new byte[]{(byte) (ml >> 8), (byte) ml});
                    got.write(in.readNBytes(ml));
                    int ol = in.readUnsignedShort();
                    got.write(new byte[]{(byte) (ol >> 8), (byte) ol});
                    got.write(in.readNBytes(ol));
                    // NPS ends the session after the ERROR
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
                    System.out.println("ok load error: " + e.getMessage());
                }
                server.join();

                java.io.DataInputStream f = new DataInputStream(
                        new java.io.ByteArrayInputStream(got.toByteArray()));
                check(f.readInt() == 2, "frame starts with EXTAB_SOCK_ERROR (2)");
                byte[] msg = new byte[f.readUnsignedShort()];
                f.readFully(msg);
                byte[] obj = new byte[f.readUnsignedShort()];
                f.readFully(obj);
                check(f.available() == 0, "no bytes after the frame (no DONE)");
                check(new String(msg, StandardCharsets.UTF_8).contains(osText),
                        "frame message has the OS error text: " + new String(msg, StandardCharsets.UTF_8));
                check(new String(obj, StandardCharsets.UTF_8).equals(fileName),
                        "frame object is the file name");

                check(!wc.isOpen(), "connection is marked closed");
                try {
                    wc.query("SELECT 1");
                    check(false, "the next query must fail at once");
                } catch (IOException e) {
                    check(e.getMessage().contains("connection is closed"),
                            "next query fails with the closed error: " + e.getMessage());
                    System.out.println("ok next call: " + e.getMessage());
                }
            }
        }
    }
}
