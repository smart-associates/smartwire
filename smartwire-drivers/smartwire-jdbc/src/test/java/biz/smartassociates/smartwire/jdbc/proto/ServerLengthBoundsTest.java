package biz.smartassociates.smartwire.jdbc.proto;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.net.Socket;
import java.nio.ByteBuffer;

/**
 * Offline regression tests for #67 (server-chosen lengths are bounded before
 * allocation) and #72 (the DBOS varying-field walk is bounded and always
 * moves forward), and #81 (the 'Y' recLen, the varying length words and
 * the 'D' inclLen are bounded by the body). Plain main(), no appliance.
 */
public class ServerLengthBoundsTest {
    private static int checks = 0;

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    private static WireConnection wc(byte[] input) {
        WireConnection w = new WireConnection();
        w.in = new ByteArrayInputStream(input);
        w.out = new ByteArrayOutputStream();
        w.sock = new Socket();
        return w;
    }

    private static String fails(ThrowingRunnable r) {
        try { r.run(); return null; }
        catch (IOException e) { return e.getMessage() == null ? e.toString() : e.getMessage(); }
        catch (Throwable t) { throw new AssertionError("FAILED: wrong exception " + t, t); }
    }
    interface ThrowingRunnable { void run() throws Exception; }

    public static void main(String[] args) throws Exception {
        // #67 readN: a length above 1 GiB is refused before any allocation.
        WireConnection a = wc(new byte[3]);
        String m = fails(() -> a.readN(0x7ffffff0));
        check(m != null && m.contains("out of range"), "readN 0x7ffffff0 must be refused, got " + m);
        check(a.sock.isClosed(), "readN refusal must close the socket");
        // A large legal length with a short stream: EOF, and the buffer grows
        // only with arriving bytes (no 512 MiB array; would fail under -Xmx).
        WireConnection b = wc(new byte[10]);
        m = fails(() -> b.readN(512 << 20));
        check(m != null, "readN 512 MiB with 10 bytes must hit EOF");
        check(new String(wc(new byte[]{'h','i'}).readN(2)).equals("hi"), "control: readN(2) reads 2 bytes");

        // #67 readLen: names and blocks have their own caps.
        WireConnection c = wc(ByteBuffer.allocate(4).putInt(70000).array());
        m = fails(() -> c.readLen(0, WireConnection.MAX_EXT_NAME, "unload file name length"));
        check(m != null && m.contains("out of range"), "name length 70000 must be refused, got " + m);

        // #67 load block size: -1, 0 and 16 MiB + 1 are refused with the ERROR frame.
        Method load = WireConnection.class.getDeclaredMethod("extLoadFile");
        load.setAccessible(true);
        for (int bs : new int[]{-1, 0, (16 << 20) + 1}) {
            ByteBuffer in = ByteBuffer.allocate(4 + 3 + 4 + 4 + 4);
            in.putInt(0).put(new byte[]{'/', 'x', 0}).putInt(1).putInt(0).putInt(bs);
            WireConnection w = wc(in.array());
            // #292: the refusal is recorded (reported at the server's 'E' or
            // 'Z'), not thrown, so the connection stays in step.
            try { load.invoke(w); } catch (InvocationTargetException e) {
                check(false, "block " + bs + ": the refusal must be recorded, not thrown: " + e.getCause());
            }
            java.lang.reflect.Field rf = WireConnection.class.getDeclaredField("extRefused");
            rf.setAccessible(true);
            String err = (String) rf.get(w);
            check(err != null && err.contains("out of range"), "block size " + bs + " must be refused, got " + err);
            byte[] sent = ((ByteArrayOutputStream) w.out).toByteArray();
            check(java.util.Arrays.equals(sent, new byte[]{0, 0, 0, 1, 0, 0, 0, 2, 0, 2, 'E', 'R', 0, 2, 'O', 'R'}),
                    "block size " + bs + ": the 12-byte ERROR frame after the client version");
        }

        // #72 fieldPos: bounded index, length >= 2, inside the record.
        WireConnection.DbosDesc d = new WireConnection.DbosDesc();
        d.numFields = 2; d.fixedFieldsSize = 2;
        d.fixedSize = new int[]{0}; d.offset = new int[]{Integer.MAX_VALUE};
        byte[] zero = new byte[8];
        long t0 = System.nanoTime();
        m = fails(() -> WireConnection.fieldPos(d, zero, 0));
        check(m != null && m.contains("varying index"), "index MAX_VALUE must be refused, got " + m);
        d.offset[0] = -1;
        m = fails(() -> WireConnection.fieldPos(d, zero, 0));
        check(m != null && m.contains("varying index"), "index -1 must be refused, got " + m);
        d.offset[0] = 2;
        m = fails(() -> WireConnection.fieldPos(d, zero, 0));
        check(m != null && m.contains("length 0"), "zero-length word must be refused, got " + m);
        d.offset[0] = 2;
        m = fails(() -> WireConnection.fieldPos(d, new byte[]{0, 0, 4, 0, 'a', 'b'}, 0));
        check(m != null && m.contains("past record end"), "walk past the record must be refused, got " + m);
        check((System.nanoTime() - t0) / 1_000_000 < 1000, "refusals must be fast");
        d.offset[0] = 1;
        check(WireConnection.fieldPos(d, new byte[]{0, 0, 4, 0, 'a', 'b', 0, 0}, 0) == 6, "control: one 4-byte field ends at 6");

        // #81 'Y': recLen and the varying length words are bounded by the body.
        for (long recLen : new long[]{0x7ffffff0L, 0xffffffffL, 64}) {
            WireConnection w = wc(new byte[0]);
            m = fails(() -> tuple(w, ByteBuffer.allocate(8).putInt((int) recLen).putInt(0).array()));
            check(m != null && m.contains("malformed server message") && m.contains("exceeds"),
                    "'Y' recLen " + recLen + " must be refused, got " + m);
            check(w.sock.isClosed(), "'Y' recLen refusal must close the socket");
        }
        for (int word : new int[]{0, 1, 0xffff, 7}) {     // record: 2 pad bytes + word + 2 bytes
            WireConnection w = wc(new byte[0]);
            byte[] body = ByteBuffer.allocate(10).putInt(6).put(new byte[]{0, 0, (byte) word, (byte) (word >>> 8), 'a', 'b'}).array();
            m = fails(() -> tuple(w, body));
            check(m != null && m.contains("varying field"), "'Y' varying word " + word + " must be refused, got " + m);
            check(w.sock.isClosed(), "'Y' varying word refusal must close the socket");
        }
        WireConnection okY = wc(new byte[0]);
        String[] row = tuple(okY, ByteBuffer.allocate(10).putInt(6).put(new byte[]{0, 0, 4, 0, 'a', 'b'}).array());
        check("ab".equals(row[0]), "control: 'Y' VARCHAR 'ab' decodes, got " + row[0]);
        // A short body: the tuple runs past rbuf inside the record walk.
        WireConnection shortY = wc(new byte[0]);
        m = fails(() -> tuple(shortY, new byte[]{0, 0}));
        check(m != null && m.contains("malformed server message"), "'Y' 2-byte body must be refused, got " + m);

        // #81 'D': inclLen must be >= 4 and fit in the body.
        for (int inclLen : new int[]{0x7fffffff, 0, 3, -1, 9}) {
            WireConnection w = wc(cat(frameT(), frame('D', ByteBuffer.allocate(5 + 1).put((byte) 0x80).putInt(inclLen).put((byte) 'x').array())));
            m = fails(() -> w.query("SELECT 1"));
            check(m != null && m.contains("malformed server message"), "'D' inclLen " + inclLen + " must be refused, got " + m);
            check(w.sock.isClosed(), "'D' inclLen refusal must close the socket");
        }
        WireConnection okD = wc(cat(frameT(), frame('D', ByteBuffer.allocate(6).put((byte) 0x80).putInt(5).put((byte) '7').array()),
                frame('Z', new byte[0])));
        WireConnection.Result rs = okD.query("SELECT 1");
        check(rs.rows.size() == 1 && "7".equals(rs.rows.get(0)[0]), "control: 'D' row with one value decodes");

        // #95: the NUL-terminated load and log file names are capped at
        // MAX_EXT_NAME. A peer that streams 70000 non-NUL bytes is refused
        // (IOException, socket closed) instead of growing the heap.
        byte[] longName = new byte[70000];
        java.util.Arrays.fill(longName, (byte) 'A');
        WireConnection ln = wc(cat(new byte[4], longName));
        String lm = fails(() -> invoke(ln, "extLoadFile"));
        check(lm != null && lm.contains("load file name longer than 65536"), "#95 load name cap must fire, got " + lm);
        check(ln.sock.isClosed(), "#95 load name refusal must close the socket");
        WireConnection lg = wc(cat(i32(2), new byte[]{'/', 0}, longName));
        lm = fails(() -> invoke(lg, "extReceiveLogFile"));
        check(lm != null && lm.contains("log file name longer than 65536"), "#95 log name cap must fire, got " + lm);
        StringBuilder okName = new StringBuilder();
        wc(cat(str("short.dat"))).readExtName(okName, "x");
        check(okName.toString().equals("short.dat"), "control: a short name reads, got " + okName);

        System.out.println("[OK] ServerLengthBoundsTest: " + checks + " checks passed");
    }

    private static String[] tuple(WireConnection w, byte[] body) throws Exception {
        WireConnection.DbosDesc d = new WireConnection.DbosDesc();
        d.numFields = 1; d.fixedFieldsSize = 2; d.nullsAllowed = 0;
        d.type = new int[]{WireConnection.NZ_VARCHAR}; d.size = new int[]{10}; d.trueSize = new int[]{10};
        d.offset = new int[]{0}; d.physField = new int[]{0}; d.fixedSize = new int[]{0};
        java.lang.reflect.Field f = WireConnection.class.getDeclaredField("dbos"); f.setAccessible(true); f.set(w, d);
        f = WireConnection.class.getDeclaredField("rbuf"); f.setAccessible(true); f.set(w, body);
        f = WireConnection.class.getDeclaredField("rpos"); f.setAccessible(true); f.setInt(w, 0);
        Method m = WireConnection.class.getDeclaredMethod("decodeDbosTuple", int.class); m.setAccessible(true);
        try { return (String[]) m.invoke(w, 1); }
        catch (InvocationTargetException e) { throw (Exception) e.getCause(); }
    }

    private static void invoke(WireConnection w, String name) throws Exception {
        Method m = WireConnection.class.getDeclaredMethod(name); m.setAccessible(true);
        try { m.invoke(w); } catch (InvocationTargetException e) { throw (Exception) e.getCause(); }
    }
    private static byte[] i32(int n) { return ByteBuffer.allocate(4).putInt(n).array(); }
    private static byte[] str(String x) { return WireConnection.str(x); }

    private static byte[] frame(char type, byte[] body) {
        return ByteBuffer.allocate(9 + body.length).put((byte) type).putInt(0).putInt(body.length).put(body).array();
    }

    /** 'T' with one int4 column named "c". */
    private static byte[] frameT() {
        return frame('T', ByteBuffer.allocate(2 + 2 + 4 + 2 + 4 + 1).putShort((short) 1).put(new byte[]{'c', 0})
                .putInt(23).putShort((short) 4).putInt(-1).put((byte) 0).array());
    }

    private static byte[] cat(byte[]... parts) {
        java.io.ByteArrayOutputStream o = new java.io.ByteArrayOutputStream();
        for (byte[] p : parts) o.writeBytes(p);
        return o.toByteArray();
    }
}
