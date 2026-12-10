package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * #351: (1) the server sends the load file name as UTF-8 bytes; the driver
 * decoded it as ISO-8859-1, so a non-ASCII path was not found. (2) a local
 * write error during an unload closed the socket mid-query (#188: a close
 * mid-query can restart NPS 7.2). The driver must stop the writes, drain the
 * blocks to 'Z', fail the statement and keep the session.
 */
public class ExtFiles351Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        Path dir = Files.createTempDirectory("sw351");
        // #351: a JVM with a non-UTF-8 file-name encoding cannot open the
        // path at all. Say so loudly; the pom runs this test with C.UTF-8.
        boolean utf8 = "UTF-8".equalsIgnoreCase(System.getProperty("sun.jnu.encoding"));
        Path cafe = utf8 ? Files.createDirectories(dir.resolve("café")) : dir;
        Path csv = Files.writeString(cafe.resolve("u.csv"), "1|a\n");
        try {
            if (!utf8) System.out.println("  SKIP non-ASCII load path: sun.jnu.encoding is " + System.getProperty("sun.jnu.encoding"));
            else {
            FakeWire f = new FakeWire();
            f.l(csv.toString(), 65536).C("INSERT 0 1").Z();
            String err1 = null;
            try { f.wire().query("INSERT INTO t SELECT * FROM EXTERNAL 'x'"); }
            catch (IOException e) { err1 = e.getMessage(); }
            expect("a load from a non-ASCII path finds the file", err1 == null, err1);
            }
            String err = null;

            // Every write fails with "No space left on device". #656 refuses
            // /dev/full (a device file), so a test hook makes the writes fail.
            Path full = dir.resolve("full.csv");
            FakeWire g = new FakeWire();
            g.raw(unload(full.toString(), new int[]{1, 1, 3})).C("CREATE EXTERNAL TABLE").Z().select("A", "7").Z();
            WireConnection w = g.wire();
            WireConnection.extTestUnloadOut = o -> new java.io.FilterOutputStream(o) {
                @Override public void write(byte[] b, int off, int len) throws IOException { throw new IOException("No space left on device"); }
                @Override public void write(byte[] b) throws IOException { throw new IOException("No space left on device"); }
            };
            try { w.query("CREATE EXTERNAL TABLE 'full' USING (REMOTESOURCE 'jdbc') AS SELECT 1"); }
            catch (IOException e) { err = e.getMessage(); }
            finally { WireConnection.extTestUnloadOut = null; Files.deleteIfExists(full); }
            expect("a local write error fails the unload", err != null && err.contains("No space left"), err);
            expect("a local write error keeps the session open", w.isOpen(), "closed");
            expect("the next query reads its own answer", "7".equals(w.query("SELECT 7").rows.get(0)[0]), "");

            // #656 review: a FIFO with no reader must not hang the connection.
            Path fifo = dir.resolve("noreader.fifo");
            new ProcessBuilder("mkfifo", fifo.toString()).inheritIO().start().waitFor();
            long saved = WireConnection.fifoOpenTimeoutMs;
            WireConnection.fifoOpenTimeoutMs = 500;
            try {
                FakeWire q = new FakeWire();
                q.raw(unload(fifo.toString(), new int[]{1, 1, 3})).C("CREATE EXTERNAL TABLE").Z().select("A", "9").Z();
                WireConnection wq = q.wire();
                err = null;
                long t0 = System.nanoTime();
                try { wq.query("CREATE EXTERNAL TABLE 'f' USING (REMOTESOURCE 'jdbc') AS SELECT 1"); }
                catch (IOException e) { err = e.getMessage(); }
                long ms = (System.nanoTime() - t0) / 1_000_000;
                expect("a FIFO with no reader fails the unload with a clear error",
                    err != null && err.contains("has no reader") && err.contains(fifo.toString()), err);
                expect("a FIFO with no reader does not hang (" + ms + " ms)", ms < 5000, "" + ms);
                expect("a FIFO with no reader keeps the session", wq.isOpen() && "9".equals(wq.query("SELECT 9").rows.get(0)[0]), "");
            } finally { WireConnection.fifoOpenTimeoutMs = saved; Files.deleteIfExists(fifo); }

            // EXTAB_SOCK_ERROR from the server: fail at 'Z', keep the session.
            FakeWire h = new FakeWire();
            h.raw(unload(dir.resolve("e.csv").toString(), new int[]{1, 2})).E("unload failed").Z().select("A", "8").Z();
            WireConnection w3 = h.wire();
            err = null;
            try { w3.query("CREATE EXTERNAL TABLE 'e' USING (REMOTESOURCE 'jdbc') AS SELECT 1"); }
            catch (IOException e) { err = e.getMessage(); }
            expect("a server unload error fails the statement", err != null && err.contains("disk gone"), err);
            expect("a server unload error keeps the session", w3.isOpen() && "8".equals(w3.query("SELECT 8").rows.get(0)[0]), "");
        } finally {
            Files.deleteIfExists(csv); if (!cafe.equals(dir)) Files.deleteIfExists(cafe);
            Files.deleteIfExists(dir.resolve("e.csv")); Files.deleteIfExists(dir);
        }
        System.out.println("[OK] ExtFiles351Test: " + checks + " checks passed");
    }

    /** 'u' (init) and 'U' (blocks). Status 1 = one 4-byte block, 2 = error frame, 3 = done. */
    static byte[] unload(String name, int[] statuses) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        byte[] nb = (name + "\0").getBytes(StandardCharsets.UTF_8);
        d.write('u'); d.writeInt(-1); d.write(new byte[26]); d.writeInt(nb.length); d.write(nb);
        d.write('U'); d.writeInt(-1); d.writeInt(0);
        for (int s : statuses) {
            d.writeInt(s);
            if (s == 1) { d.writeInt(4); d.write("1|a\n".getBytes(StandardCharsets.UTF_8)); }
            if (s == 2) { d.writeShort(9); d.write("disk gone".getBytes(StandardCharsets.UTF_8)); d.writeShort(1); d.write('o'); }
        }
        return b.toByteArray();
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
