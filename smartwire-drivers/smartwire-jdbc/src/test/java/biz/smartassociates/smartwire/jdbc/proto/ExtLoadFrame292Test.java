package biz.smartassociates.smartwire.jdbc.proto;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * #292: the answer to a failed local-file load is a fixed 12-byte
 * EXTAB_SOCK_ERROR frame, 000000020002455200024f52. Live NPS 7.2 and 11.2
 * read exactly 12 bytes after the load request. Every longer frame (the old
 * status + message + file name) left bytes that the server read as a new
 * command ("FATAL 1: Socket command type g unknown"), and the server ended
 * the session. With the 12-byte frame the server answers 'x', the log file
 * 'e', 'E' "Transaction rolled back by client" and 'Z', and the session runs
 * the next query.
 *
 * A loopback server plays NPS. It reads exactly 12 bytes after the load
 * request, answers as NPS does, and then reads the next byte as a new
 * command: any byte that is not 'P' is a stray command, and the server sends
 * FATAL and closes, as NPS does. The test then checks:
 *   - the frame bytes (no path, no OS error text: #51);
 *   - the error carries the local reason AND the server text;
 *   - the connection stays open, and the next query works and does not
 *     report the old load reason;
 *   - missing file, refused path, a read error after one DATA block, and an
 *     in-memory batch load (#184) with a wrong name;
 *   - the watchdog: a cancel at half of the drain deadline; when the server
 *     still does not answer, a second cancel at the full deadline and only
 *     then the close (#188 order).
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.proto.ExtLoadFrame292Test
 */
public class ExtLoadFrame292Test {

    static final byte[] FRAME = {0, 0, 0, 2, 0, 2, 'E', 'R', 0, 2, 'O', 'R'};
    static final String SERVER_TEXT = "ERROR:  Transaction rolled back by client";
    static int checks;

    public static void main(String[] args) throws Exception {
        Path dir = Files.createTempDirectory("jd292");
        try {
            missingFile(dir);
            refusedPath(dir);
            readErrorAfterOneBlock(dir);
            memLoadWrongName(dir);
            watchdogFirstCancelEnds(dir);
            watchdogTwoCancelsThenClose(dir);
        } finally {
            try (var s = Files.walk(dir)) {
                s.sorted(java.util.Comparator.reverseOrder()).forEach(p -> p.toFile().delete());
            }
        }
        System.out.println("[OK] ExtLoadFrame292Test: " + checks + " checks passed");
    }

    // ---- scenarios ---------------------------------------------------------

    static void missingFile(Path dir) throws Exception {
        String missing = dir.resolve("jd292_nosuch.dat").toString();
        try (Nps nps = new Nps(missing, 65536, dir, Nps.Answer.ROLLBACK)) {
            WireConnection w = nps.client();
            String m = failing(w, "SELECT 1 FROM EXTERNAL '" + missing + "'");
            expect("missing: the error has the local reason", m.contains("No such file") || m.contains("cannot find"), m);
            expect("missing: the error names the file", m.contains(missing), m);
            expect("missing: the error has the server text", m.contains("Transaction rolled back by client"), m);
            expect("missing: the error is a server answer (query error:)", m.startsWith("query error:"), m);
            nps.awaitFrame();
            expect("missing: the frame is the fixed 12 bytes", java.util.Arrays.equals(nps.frame(), FRAME), hex(nps.frame()));
            nextQueryWorks("missing", w, nps);
        }
    }

    static void refusedPath(Path dir) throws Exception {
        Path root = Files.createDirectories(dir.resolve("root"));
        String outside = dir.resolve("jd292_outside.dat").toString();
        Files.write(Path.of(outside), "1\n".getBytes(StandardCharsets.US_ASCII));
        try (Nps nps = new Nps(outside, 65536, root, Nps.Answer.ROLLBACK)) {
            WireConnection w = nps.client();
            w.localDataDir = root.toString();
            String m = failing(w, "SELECT 1 FROM EXTERNAL '" + outside + "'");
            expect("refused: the error has the local reason", m.contains("outside the configured localDataDir"), m);
            expect("refused: the error has the server text", m.contains("Transaction rolled back by client"), m);
            nps.awaitFrame();
            expect("refused: the frame is the fixed 12 bytes (no path: #51)", java.util.Arrays.equals(nps.frame(), FRAME), hex(nps.frame()));
            expect("refused: no file byte went up", nps.dataBlocks.isEmpty(), String.valueOf(nps.dataBlocks.size()));
            nextQueryWorks("refused", w, nps);
        }
    }

    static void readErrorAfterOneBlock(Path dir) throws Exception {
        Path file = dir.resolve("jd292_mid.dat");
        Files.write(file, new byte[64]);
        WireConnection.extTestLoadIn = in -> new InputStream() {
            int n;
            @Override public int read() throws IOException { throw new IOException("unused"); }
            @Override public int read(byte[] b, int o, int l) throws IOException {
                if (n >= 16) throw new IOException("Input/output error");
                int k = Math.min(l, 16 - n);
                java.util.Arrays.fill(b, o, o + k, (byte) 'a');
                n += k;
                return k;
            }
        };
        try (Nps nps = new Nps(file.toString(), 16, dir, Nps.Answer.ROLLBACK)) {
            WireConnection w = nps.client();
            String m = failing(w, "SELECT 1 FROM EXTERNAL '" + file + "'");
            expect("mid-file: the error has the local reason", m.contains("Input/output error"), m);
            expect("mid-file: the error has the server text", m.contains("Transaction rolled back by client"), m);
            nps.awaitFrame();
            expect("mid-file: one DATA block went up first", nps.dataBlocks.size() == 1 && nps.dataBlocks.get(0) == 16,
                String.valueOf(nps.dataBlocks));
            expect("mid-file: then the fixed 12-byte frame", java.util.Arrays.equals(nps.frame(), FRAME), hex(nps.frame()));
            nextQueryWorks("mid-file", w, nps);
        } finally {
            WireConnection.extTestLoadIn = null;
        }
    }

    /** #184: the in-memory batch load answers a wrong name with the same frame and keeps the session. */
    static void memLoadWrongName(Path dir) throws Exception {
        String other = dir.resolve("jd292_other.dat").toString();
        try (Nps nps = new Nps(other, 65536, dir, Nps.Answer.ROLLBACK)) {
            WireConnection w = nps.client();
            w.setMemLoad(new WireConnection.MemLoad("swmem-292", "1\n".getBytes(StandardCharsets.US_ASCII)));
            String m;
            try { m = failing(w, "INSERT INTO t SELECT * FROM EXTERNAL 'swmem-292' (a INT)"); }
            finally { w.setMemLoad(null); }
            expect("memload: the error has the local reason", m.contains("not the in-memory load"), m);
            expect("memload: the error has the server text", m.contains("Transaction rolled back by client"), m);
            nps.awaitFrame();
            expect("memload: the frame is the fixed 12 bytes", java.util.Arrays.equals(nps.frame(), FRAME), hex(nps.frame()));
            nextQueryWorks("memload", w, nps);
        }
    }

    /** The server answers only after the first cancel (at half of the deadline): one cancel, the session stays. */
    static void watchdogFirstCancelEnds(Path dir) throws Exception {
        long old = WireConnection.loadDrainDeadlineMs;
        WireConnection.loadDrainDeadlineMs = 1200;
        String missing = dir.resolve("jd292_wd1.dat").toString();
        try (Nps nps = new Nps(missing, 65536, dir, Nps.Answer.AFTER_CANCEL)) {
            WireConnection w = nps.client();
            long t0 = System.nanoTime();
            String m = failing(w, "SELECT 1 FROM EXTERNAL '" + missing + "'");
            long ms = (System.nanoTime() - t0) / 1_000_000L;
            expect("watchdog 1: the error has the local reason and the server text",
                m.contains(missing) && m.contains("Transaction rolled back by client"), m);
            expect("watchdog 1: the first cancel came at about half of the deadline", ms >= 500 && ms < 1200, ms + " ms");
            Thread.sleep(1200);   // past the full deadline: no second cancel, no close
            expect("watchdog 1: exactly one cancel", nps.cancels.size() == 1, String.valueOf(nps.cancels.size()));
            expect("watchdog 1: the cancel names the session key", nps.cancelOk(0), hex(nps.cancels.get(0)));
            nextQueryWorks("watchdog 1", w, nps);
        } finally {
            WireConnection.loadDrainDeadlineMs = old;
        }
    }

    /** The server never answers: a cancel at half, a cancel at the full deadline, then the close. */
    static void watchdogTwoCancelsThenClose(Path dir) throws Exception {
        long old = WireConnection.loadDrainDeadlineMs;
        WireConnection.loadDrainDeadlineMs = 1000;
        String missing = dir.resolve("jd292_wd2.dat").toString();
        try (Nps nps = new Nps(missing, 65536, dir, Nps.Answer.NEVER)) {
            WireConnection w = nps.client();
            String m = failing(w, "SELECT 1 FROM EXTERNAL '" + missing + "'");
            expect("watchdog 2: the error has the local reason", m.contains(missing), m);
            expect("watchdog 2: the error says why the driver closed", m.contains("two cancel"), m);
            nps.closeSeen.await(5, java.util.concurrent.TimeUnit.SECONDS);
            expect("watchdog 2: two cancels before the close", nps.cancels.size() == 2, String.valueOf(nps.cancels.size()));
            expect("watchdog 2: the second cancel came before the close",
                nps.secondCancelAt > 0 && nps.closedAt >= nps.secondCancelAt, nps.secondCancelAt + " / " + nps.closedAt);
            expect("watchdog 2: the connection is closed", !w.isOpen(), "");
            try { w.query("SELECT 1"); expect("watchdog 2: the next call fails", false, ""); }
            catch (IOException e) {
                expect("watchdog 2: the next call fails with the closed error, not the load reason",
                    e.getMessage().contains("connection is closed") && !e.getMessage().contains(missing), e.getMessage());
            }
        } finally {
            WireConnection.loadDrainDeadlineMs = old;
        }
    }

    // ---- helpers -----------------------------------------------------------

    static String failing(WireConnection w, String sql) {
        try { w.query(sql); }
        catch (IOException e) { return String.valueOf(e.getMessage()); }
        expect("the load must fail", false, sql);
        return "";
    }

    static void nextQueryWorks(String what, WireConnection w, Nps nps) throws Exception {
        expect(what + ": the connection stays open", w.isOpen(), "");
        try { w.query("SELECT 2"); }
        catch (IOException e) { expect(what + ": the next query works, with no old load reason", false, e.getMessage()); }
        expect(what + ": the server saw no stray command", nps.stray == null, String.valueOf(nps.stray));
        expect(what + ": the server ran the next query", nps.queries.contains("SELECT 2"), String.valueOf(nps.queries));
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }

    static String hex(byte[] b) {
        StringBuilder s = new StringBuilder();
        for (byte x : b) s.append(String.format("%02x", x));
        return s.toString();
    }

    /** A loopback NPS for one session plus its cancel requests. */
    static final class Nps implements AutoCloseable {
        enum Answer { ROLLBACK, AFTER_CANCEL, NEVER }
        static final int PID = 292, KEY = 0x29202920;
        final ServerSocket srv = new ServerSocket(0, 50, java.net.InetAddress.getLoopbackAddress());
        final String file; final int block; final Path logDir; final Answer answer;
        final List<byte[]> cancels = Collections.synchronizedList(new ArrayList<>());
        final List<Integer> dataBlocks = Collections.synchronizedList(new ArrayList<>());
        final List<String> queries = Collections.synchronizedList(new ArrayList<>());
        final java.util.concurrent.CountDownLatch frameRead = new java.util.concurrent.CountDownLatch(1);
        final java.util.concurrent.Semaphore cancelSeen = new java.util.concurrent.Semaphore(0);
        volatile byte[] frame = new byte[0];
        volatile String stray;
        volatile long secondCancelAt, closedAt;
        // The client close and the server's read of EOF run on two threads. The test must wait
        // for the server thread to see the close, or it reads closedAt before the thread sets it.
        final java.util.concurrent.CountDownLatch closeSeen = new java.util.concurrent.CountDownLatch(1);
        volatile Socket session;

        Nps(String file, int block, Path logDir, Answer answer) throws IOException {
            this.file = file; this.block = block; this.logDir = logDir; this.answer = answer;
            Thread t = new Thread(() -> {
                try {
                    while (true) {
                        Socket s = srv.accept();
                        if (session == null) { session = s; daemon(() -> serve(s)); }
                        else daemon(() -> cancel(s));
                    }
                } catch (IOException closed) { /* done */ }
            });
            t.setDaemon(true);
            t.start();
        }

        static void daemon(Runnable r) { Thread t = new Thread(r); t.setDaemon(true); t.start(); }

        WireConnection client() throws Exception {
            Socket c = new Socket(srv.getInetAddress(), srv.getLocalPort());
            WireConnection w = new WireConnection();
            w.sock = c;
            w.in = new BufferedInputStream(c.getInputStream());
            w.out = new BufferedOutputStream(c.getOutputStream());
            w.backendPid = PID; w.backendKey = KEY; w.haveBackendKey = true;
            set(w, "peerAddr", c.getInetAddress());
            set(w, "peerPort", c.getPort());
            return w;
        }

        static void set(Object o, String f, Object v) throws Exception {
            java.lang.reflect.Field x = WireConnection.class.getDeclaredField(f);
            x.setAccessible(true);
            x.set(o, v);
        }

        void cancel(Socket s) {
            try (Socket c = s) {
                c.setSoTimeout(2000);
                byte[] b = new DataInputStream(c.getInputStream()).readNBytes(16);
                cancels.add(b);
                if (cancels.size() == 2) secondCancelAt = System.nanoTime();
                cancelSeen.release();
            } catch (IOException e) { cancels.add(new byte[0]); }
        }

        boolean cancelOk(int i) {
            byte[] b = cancels.get(i);
            if (b.length != 16) return false;
            java.nio.ByteBuffer bb = java.nio.ByteBuffer.wrap(b);
            bb.getInt(); bb.getInt();
            return bb.getInt() == PID && bb.getInt() == KEY;
        }

        void awaitFrame() throws InterruptedException { frameRead.await(5, java.util.concurrent.TimeUnit.SECONDS); }
        byte[] frame() { return frame; }

        void serve(Socket s) {
            try (Socket so = s) {
                DataInputStream in = new DataInputStream(new BufferedInputStream(so.getInputStream()));
                DataOutputStream out = new DataOutputStream(new BufferedOutputStream(so.getOutputStream()));
                // The load query.
                expectQuery(in);
                out.write('l'); out.writeInt(-1); out.writeInt(0);
                out.write(file.getBytes(StandardCharsets.UTF_8)); out.write(0);
                out.writeInt(1);                               // host version
                out.flush();
                in.readInt();                                  // client version
                out.writeInt(0); out.writeInt(block); out.flush();
                // DATA blocks until a status that is not DATA.
                while (true) {
                    byte[] st = in.readNBytes(4);
                    if (st.length == 4 && st[3] == 1) {
                        int n = in.readInt();
                        in.readNBytes(n);
                        dataBlocks.add(n);
                        continue;
                    }
                    // NPS reads exactly 8 more bytes after the status.
                    byte[] rest = in.readNBytes(8);
                    byte[] f = new byte[st.length + rest.length];
                    System.arraycopy(st, 0, f, 0, st.length);
                    System.arraycopy(rest, 0, f, st.length, rest.length);
                    frame = f;
                    frameRead.countDown();
                    break;
                }
                if (answer == Answer.NEVER) {
                    // Wait for the client's close; the cancels change nothing.
                    try { while (in.read() >= 0) { } } catch (IOException e) { }
                    closedAt = System.nanoTime();
                    closeSeen.countDown();
                    return;
                }
                if (answer == Answer.AFTER_CANCEL) cancelSeen.acquire();
                // 'x' abort, the .nzlog file, 'E', 'Z' (live NPS 11.2).
                out.write('x'); out.writeInt(-1); out.writeInt(0);
                byte[] d = (logDir.toString() + "\0").getBytes(StandardCharsets.UTF_8);
                out.write('e'); out.writeInt(-1); out.writeInt(d.length); out.write(d);
                out.write("jd292_log".getBytes(StandardCharsets.UTF_8)); out.write(0);
                out.writeInt(1);
                byte[] lt = "load failed\n".getBytes(StandardCharsets.UTF_8);
                out.writeInt(lt.length); out.write(lt); out.writeInt(0);
                msg(out, 'E', SERVER_TEXT + "\0");
                out.write('Z'); out.writeInt(-1); out.writeInt(0);
                out.flush();
                // The next command: anything but 'P' is a stray byte of the frame.
                while (true) {
                    int b = in.read();
                    if (b < 0) return;
                    if (b != 'P') {
                        stray = "Socket command type " + (char) b + " unknown";
                        msg(out, 'E', "FATAL 1:  " + stray + "\0");
                        out.flush();
                        return;                                // NPS closes the session
                    }
                    String q = readQueryText(in);
                    queries.add(q);
                    out.write('C'); out.writeInt(-1);
                    byte[] tag = "SELECT\0".getBytes(StandardCharsets.UTF_8);
                    out.writeInt(tag.length); out.write(tag);
                    out.write('Z'); out.writeInt(-1); out.writeInt(0);
                    out.flush();
                }
            } catch (Exception e) {
                closedAt = System.nanoTime();
                closeSeen.countDown();
            }
        }

        static void expectQuery(DataInputStream in) throws IOException {
            if (in.read() != 'P') throw new IOException("no query");
            readQueryText(in);
        }

        static String readQueryText(DataInputStream in) throws IOException {
            in.readNBytes(4);
            ByteArrayOutputStream b = new ByteArrayOutputStream();
            int c;
            while ((c = in.read()) > 0) b.write(c);
            return b.toString(StandardCharsets.UTF_8);
        }

        static void msg(OutputStream o, char type, String body) throws IOException {
            byte[] b = body.getBytes(StandardCharsets.UTF_8);
            o.write(type); o.write(new byte[4]);
            o.write(new byte[]{(byte) (b.length >>> 24), (byte) (b.length >>> 16), (byte) (b.length >>> 8), (byte) b.length});
            o.write(b);
        }

        @Override public void close() throws IOException {
            srv.close();
            Socket s = session;
            if (s != null) s.close();
        }
    }
}
