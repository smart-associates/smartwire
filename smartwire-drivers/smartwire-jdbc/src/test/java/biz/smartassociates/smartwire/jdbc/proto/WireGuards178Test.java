package biz.smartassociates.smartwire.jdbc.proto;

import java.io.*;
import java.lang.reflect.Field;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * Review L8 of PR #178: each check fails when only its guard is removed.
 * 1. {@code synchronized} on WireConnection.query: a second thread does not
 *    send while the first reads its answer.
 * 2. The MAX_STEPS row cap on 'D' rows and on dbos 'Y' tuples: the rows of
 *    a result past the cap are not stored.
 */
public class WireGuards178Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        synchronizedQuery();
        dbosControl();
        stepCapRows(false);
        stepCapRows(true);
        System.out.println("WireGuards178Test: " + checks + " checks passed");
    }

    static void synchronizedQuery() throws Exception {
        ByteArrayOutputStream s = new ByteArrayOutputStream();
        msg(s, 'T', descT());
        int gateAt = s.size();
        msg(s, 'D', rowD("1")); msg(s, 'C', z("SELECT")); msg(s, 'Z', new byte[0]);
        msg(s, 'T', descT()); msg(s, 'D', rowD("2")); msg(s, 'C', z("SELECT")); msg(s, 'Z', new byte[0]);
        final byte[] all = s.toByteArray();
        CountDownLatch reached = new CountDownLatch(1), open = new CountDownLatch(1);
        ByteArrayOutputStream sent = new ByteArrayOutputStream();
        WireConnection w = new WireConnection();
        set(w, "sock", new Socket());
        set(w, "out", new OutputStream() {
            @Override public void write(int b) { synchronized (sent) { sent.write(b); } }
            @Override public void write(byte[] b, int o, int l) { synchronized (sent) { sent.write(b, o, l); } }
        });
        set(w, "in", new InputStream() {
            int pos; boolean gated;
            @Override public int read() throws IOException {
                if (pos == gateAt && !gated) {
                    gated = true; reached.countDown();
                    try { open.await(); } catch (InterruptedException e) { throw new IOException(e); }
                }
                return pos < all.length ? all[pos++] & 0xFF : -1;
            }
            @Override public int read(byte[] b, int o, int l) throws IOException {
                if (l == 0) return 0;
                int c = read(); if (c < 0) return -1; b[o] = (byte) c; return 1;
            }
        });
        String[] got = new String[2];
        Thread t1 = new Thread(() -> { try { got[0] = w.query("SELECT 1").rows.get(0)[0]; } catch (Exception e) { got[0] = e.toString(); } });
        t1.start();
        check("thread 1 is inside its read", reached.await(10, TimeUnit.SECONDS), "");
        Thread t2 = new Thread(() -> { try { got[1] = w.query("SELECT 2").rows.get(0)[0]; } catch (Exception e) { got[1] = e.toString(); } });
        t2.start();
        t2.join(500);
        int sentQueries;
        synchronized (sent) { sentQueries = count(sent.toByteArray()); }
        check("synchronized query(): thread 2 has not sent while thread 1 reads", sentQueries == 1, sentQueries + " queries sent");
        open.countDown();
        t1.join(10000); t2.join(10000);
        check("synchronized query(): both threads read their own answers", "1".equals(got[0]) && "2".equals(got[1]), got[0] + " " + got[1]);
    }

    /** MAX_STEPS results, then one more row set of 3 rows ('D' or dbos 'Y'): its rows are not stored. */
    static void stepCapRows(boolean dbos) throws Exception {
        ByteArrayOutputStream s = new ByteArrayOutputStream();
        for (int i = 0; i < WireConnection.MAX_STEPS; i++) msg(s, 'C', z("INSERT 0 1"));
        msg(s, 'T', descT());
        if (dbos) msg(s, 'X', descX());
        for (int v = 1; v <= 3; v++) msg(s, dbos ? 'Y' : 'D', dbos ? rowY(v) : rowD(String.valueOf(v)));
        msg(s, 'C', z("SELECT")); msg(s, 'Z', new byte[0]);
        WireConnection w = new WireConnection();
        set(w, "sock", new Socket());
        set(w, "out", new ByteArrayOutputStream());
        set(w, "in", new ByteArrayInputStream(s.toByteArray()));
        WireConnection.Result r = w.query("...");
        String kind = dbos ? "'Y'" : "'D'";
        check("MAX_STEPS " + kind + ": the set past the cap is dropped", w.lastSteps.size() == WireConnection.MAX_STEPS && w.lastDroppedSteps == 1, "");
        check("MAX_STEPS " + kind + ": its rows are not stored", r != null && r.rows.isEmpty(), r == null ? "null" : r.rows.size() + " rows");
    }

    /** Control: the fake dbos frames decode, so the cap check below tests the cap only. */
    static void dbosControl() throws Exception {
        ByteArrayOutputStream s = new ByteArrayOutputStream();
        msg(s, 'T', descT()); msg(s, 'X', descX()); msg(s, 'Y', rowY(5)); msg(s, 'Y', rowY(-6));
        msg(s, 'C', z("SELECT")); msg(s, 'Z', new byte[0]);
        WireConnection w = new WireConnection();
        set(w, "sock", new Socket());
        set(w, "out", new ByteArrayOutputStream());
        set(w, "in", new ByteArrayInputStream(s.toByteArray()));
        WireConnection.Result r = w.query("SELECT a FROM t");
        check("control: dbos tuples decode to 5 and -6", r.rows.size() == 2 && "5".equals(r.rows.get(0)[0]) && "-6".equals(r.rows.get(1)[0]),
            r.rows.size() + " " + (r.rows.isEmpty() ? "" : r.rows.get(0)[0]));
    }

    static int count(byte[] b) {
        int n = 0;
        for (int i = 0; i < b.length; ) { if (b[i] != 'P') break; n++; i += 5; while (b[i] != 0) i++; i++; }
        return n;
    }

    static byte[] descT() throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.writeShort(1); d.write('A'); d.write(0); d.writeInt(23); d.writeShort(4); d.writeInt(-1); d.write(0);
        return b.toByteArray();
    }

    static byte[] rowD(String v) throws IOException {
        byte[] vb = v.getBytes(StandardCharsets.UTF_8);
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.write(0x80); d.writeInt(vb.length + 4); d.write(vb);
        return b.toByteArray();
    }

    /** dbos descriptor: one fixed INT4 field at record offset 4, no nulls. */
    static byte[] descX() {
        ByteBuffer b = ByteBuffer.allocate(36 + 36);
        b.putInt(0); b.putInt(0); b.putInt(0); b.putInt(0); b.putInt(1); b.putInt(0); b.putInt(8); b.putInt(8); b.putInt(1);
        b.putInt(WireConnection.NZ_INT); b.putInt(4); b.putInt(4); b.putInt(4); b.putInt(0); b.putInt(0); b.putInt(0); b.putInt(4); b.putInt(0);
        return b.array();
    }

    /** dbos tuple: int32 record length (8), then the record with the INT4 little-endian at offset 4. */
    static byte[] rowY(int v) {
        ByteBuffer b = ByteBuffer.allocate(12);
        b.putInt(8); b.putInt(0);
        b.put((byte) v); b.put((byte) (v >> 8)); b.put((byte) (v >> 16)); b.put((byte) (v >> 24));
        return b.array();
    }

    static byte[] z(String t) { byte[] b = t.getBytes(StandardCharsets.UTF_8); byte[] r = new byte[b.length + 1]; System.arraycopy(b, 0, r, 0, b.length); return r; }

    static void msg(ByteArrayOutputStream s, char type, byte[] body) throws IOException {
        DataOutputStream d = new DataOutputStream(s);
        d.write(type); d.writeInt(0); d.writeInt(body.length); d.write(body);
    }

    static void set(Object o, String f, Object v) throws Exception {
        Field fl = WireConnection.class.getDeclaredField(f); fl.setAccessible(true); fl.set(o, v);
    }

    static void check(String what, boolean ok, String d) {
        if (!ok) { System.out.println("[FAIL] " + what + ": " + d); System.exit(1); }
        checks++;
        System.out.println("[ok] " + what);
    }
}
