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
 * moves forward). Plain main(), no appliance.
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
            String err = null;
            try { load.invoke(w); } catch (InvocationTargetException e) {
                check(e.getCause() instanceof IOException, "block " + bs + ": want IOException, got " + e.getCause());
                err = e.getCause().getMessage();
            }
            check(err != null && err.contains("out of range"), "block size " + bs + " must be refused, got " + err);
            byte[] sent = ((ByteArrayOutputStream) w.out).toByteArray();
            check(sent.length >= 8 && sent[7] == WireConnection.EXTAB_SOCK_ERROR, "block size " + bs + ": ERROR frame after the client version");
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

        System.out.println("[OK] ServerLengthBoundsTest: " + checks + " checks passed");
    }
}
