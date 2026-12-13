package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.*;
import java.lang.reflect.Field;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/**
 * Offline test helper (#149, #150, #151, #138): a scripted NPS answer stream
 * for a real {@link WireConnection}. The frames copy the bytes that NPS 7.2
 * and 11.2 send (raw-wire capture, 2026-12-07): every message is
 * [type][4-byte marker][int32 length][body]. The client bytes go to a buffer,
 * so a test can check which SQL texts the driver sent.
 */
final class FakeWire {
    private final ByteArrayOutputStream server = new ByteArrayOutputStream();
    private final ByteArrayOutputStream sent = new ByteArrayOutputStream();
    WireConnection wire;

    /** Row descriptor: int4 columns with these names. */
    FakeWire T(String... cols) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.writeShort(cols.length);
        for (String c : cols) {
            d.write(c.getBytes(StandardCharsets.UTF_8)); d.write(0);
            d.writeInt(23); d.writeShort(4); d.writeInt(-1); d.write(0);
        }
        return msg('T', b.toByteArray());
    }

    /** #229: row descriptor with a type OID per column. */
    FakeWire T(String[] cols, int[] oids) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.writeShort(cols.length);
        for (int i = 0; i < cols.length; i++) {
            d.write(cols[i].getBytes(StandardCharsets.UTF_8)); d.write(0);
            d.writeInt(oids[i]); d.writeShort(-1); d.writeInt(-1); d.write(0);
        }
        return msg('T', b.toByteArray());
    }

    /** #281: row descriptor with a type OID and a typmod per column. */
    FakeWire T(String[] cols, int[] oids, int[] mods) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.writeShort(cols.length);
        for (int i = 0; i < cols.length; i++) {
            d.write(cols[i].getBytes(StandardCharsets.UTF_8)); d.write(0);
            d.writeInt(oids[i]); d.writeShort(-1); d.writeInt(mods[i]); d.write(0);
        }
        return msg('T', b.toByteArray());
    }

    /** One 'D' data row; a null value is SQL NULL. */
    FakeWire D(String... vals) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        byte[] bm = new byte[(vals.length + 7) / 8];
        for (int i = 0; i < vals.length; i++) if (vals[i] != null) bm[i / 8] |= (byte) (0x80 >> (i % 8));
        d.write(bm);
        for (String v : vals) {
            if (v == null) continue;
            byte[] vb = v.getBytes(StandardCharsets.UTF_8);
            d.writeInt(vb.length + 4); d.write(vb);
        }
        return msg('D', b.toByteArray());
    }

    FakeWire C(String tag) throws IOException { return msg('C', z(tag)); }
    /** NPS sends "NOTICE:  text\n" with a NUL at the end. */
    FakeWire N(String text) throws IOException { return msg('N', z("NOTICE:  " + text + "\n")); }
    FakeWire E(String text) throws IOException { return msg('E', z("ERROR:  " + text + "\n")); }
    /** The 'P' "blank" portal message NPS sends before each statement of a query. */
    FakeWire P() throws IOException { return msg('P', z("blank")); }
    /** EmptyQueryResponse as NPS sends it: length 1, body one NUL byte. */
    FakeWire I() throws IOException { return msg('I', new byte[]{0}); }
    FakeWire Z() throws IOException { return msg('Z', new byte[0]); }

    /** #740: ends the bytes of one answer. With ends set, available() reports
     *  the unread bytes before the next end, as a real socket does when the
     *  server sent more than one answer. With no ends, available() is 0. */
    private final List<Integer> ends = new ArrayList<>();
    FakeWire end() { ends.add(server.size()); return this; }

    /** A complete one-row, one-column SELECT answer. */
    FakeWire select(String col, String v) throws IOException { return P().T(col).D(v).C("SELECT"); }

    private static byte[] z(String s) {
        byte[] b = s.getBytes(StandardCharsets.UTF_8);
        byte[] r = new byte[b.length + 1];
        System.arraycopy(b, 0, r, 0, b.length);
        return r;
    }

    FakeWire msg(char type, byte[] body) throws IOException {
        DataOutputStream d = new DataOutputStream(server);
        d.write(type); d.writeInt(-1);   // control byte, 4-byte marker
        d.writeInt(body.length); d.write(body);
        return this;
    }

    /** #184: raw server bytes (the external-table frames have their own layouts). */
    FakeWire raw(byte[] b) throws IOException { server.write(b); return this; }

    /** #184: 'x' parser abort, as NPS sends it: type, marker, 4 more bytes. */
    FakeWire x() throws IOException { return raw(new byte[]{'x', -1, -1, -1, -1, 0, 0, 0, 0}); }

    /** #184: the 'l' load request for {@code name}, with the format and block size the client reads after its version. */
    FakeWire l(String name, int blockSize) throws IOException {
        DataOutputStream d = new DataOutputStream(server);
        d.write('l'); d.writeInt(-1); d.writeInt(0);
        d.write(name.getBytes(StandardCharsets.UTF_8)); d.write(0);
        d.writeInt(1);            // host version
        d.writeInt(0);            // format
        d.writeInt(blockSize);
        return this;
    }

    /** #184: an 'e' log file: directory (NUL counted), name, type (1 nzlog, 2 nzbad), one block, end. */
    FakeWire e(String dir, String name, int type, String text) throws IOException {
        DataOutputStream d = new DataOutputStream(server);
        byte[] db = z(dir);
        d.write('e'); d.writeInt(-1);
        d.writeInt(db.length); d.write(db);
        d.write(name.getBytes(StandardCharsets.UTF_8)); d.write(0);
        d.writeInt(type);
        byte[] tb = text.getBytes(StandardCharsets.UTF_8);
        if (tb.length > 0) { d.writeInt(tb.length); d.write(tb); }
        d.writeInt(0);
        return this;
    }

    /** The 'u' unload init as NPS sends it: type, marker, 10 + 16 preamble bytes, name length, name. */
    FakeWire u(String name) throws IOException {
        DataOutputStream d = new DataOutputStream(server);
        byte[] nb = name.getBytes(StandardCharsets.UTF_8);
        d.write('u'); d.writeInt(-1); d.write(new byte[26]);
        d.writeInt(nb.length); d.write(nb);
        return this;
    }

    /** The 'U' unload data: type, marker, 4 pad bytes, one DATA block per text, then DONE. */
    FakeWire U(String... blocks) throws IOException {
        DataOutputStream d = new DataOutputStream(server);
        d.write('U'); d.writeInt(-1); d.writeInt(0);
        for (String b : blocks) { byte[] bb = b.getBytes(StandardCharsets.UTF_8); d.writeInt(1); d.writeInt(bb.length); d.write(bb); }
        d.writeInt(3);
        return this;
    }

    /** The 'U' unload data that ends in an ERROR status: pad, one DATA block, status 2, message, object (int16 lengths). */
    FakeWire Uerr(String data, String msg, String obj) throws IOException {
        DataOutputStream d = new DataOutputStream(server);
        d.write('U'); d.writeInt(-1); d.writeInt(0);
        byte[] bb = data.getBytes(StandardCharsets.UTF_8);
        d.writeInt(1); d.writeInt(bb.length); d.write(bb);
        d.writeInt(2);
        byte[] m = msg.getBytes(StandardCharsets.UTF_8), o = obj.getBytes(StandardCharsets.UTF_8);
        d.writeShort(m.length); d.write(m); d.writeShort(o.length); d.write(o);
        return this;
    }

    /** #473: the scripted server bytes, for a test that sends them on a real socket. */
    byte[] serverBytes() { return server.toByteArray(); }

    /** #184: every byte the client wrote, in order. */
    byte[] sentBytes() { synchronized (sent) { return sent.toByteArray(); } }

    /** The number of server bytes scripted so far (a gate offset for {@link #gate}). */
    int size() { return server.size(); }

    private int gateAt = -1;
    private java.util.concurrent.CountDownLatch gateReached, gateOpen;

    /** The reader blocks before server byte {@code at}: reached counts down, then it waits for open. */
    FakeWire gate(int at, java.util.concurrent.CountDownLatch reached, java.util.concurrent.CountDownLatch open) {
        gateAt = at; gateReached = reached; gateOpen = open;
        return this;
    }

    /** The wire over the script so far. Call it after the whole script is written. */
    WireConnection wire() throws Exception {
        WireConnection w = new WireConnection();
        set(w, "sock", new Socket());   // unconnected: isOpen() is true, no I/O
        set(w, "out", new OutputStream() {   // the client bytes, readable while a reader blocks
            @Override public void write(int b) { synchronized (sent) { sent.write(b); } }
            @Override public void write(byte[] b, int o, int l) { synchronized (sent) { sent.write(b, o, l); } }
        });
        final byte[] all = server.toByteArray();
        set(w, "in", new InputStream() {
            int pos;
            @Override public int read() throws IOException {
                if (pos == gateAt) {
                    gateAt = -1;
                    gateReached.countDown();
                    try { gateOpen.await(); } catch (InterruptedException e) { throw new IOException(e); }
                }
                return pos < all.length ? all[pos++] & 0xFF : -1;
            }
            @Override public int available() {
                if (pos == 0) return 0;
                for (int e : ends) { if (e == pos) return 0; if (e > pos) return e - pos; }
                return 0;
            }
            @Override public int read(byte[] b, int o, int l) throws IOException {
                if (l == 0) return 0;
                int c = read(); if (c < 0) return -1;
                b[o] = (byte) c; return 1;
            }
        });
        return wire = w;
    }

    /** A connection over the script so far. */
    SmartWireConnection connection() throws Exception {
        return new SmartWireConnection(SmartWireConnection.wireSender(wire()));
    }

    /** The SQL texts the client sent, in order. */
    List<String> queries() {
        byte[] b;
        synchronized (sent) { b = sent.toByteArray(); }
        List<String> out = new ArrayList<>();
        int i = 0;
        while (i < b.length) {
            if (b[i] != 'P') throw new IllegalStateException("client frame " + b[i] + " at " + i);
            int s = i + 5, e = s;
            while (b[e] != 0) e++;
            out.add(new String(b, s, e - s, StandardCharsets.UTF_8));
            i = e + 1;
        }
        return out;
    }

    static void set(Object o, String f, Object v) throws Exception {
        Field fl = WireConnection.class.getDeclaredField(f); fl.setAccessible(true); fl.set(o, v);
    }
}
