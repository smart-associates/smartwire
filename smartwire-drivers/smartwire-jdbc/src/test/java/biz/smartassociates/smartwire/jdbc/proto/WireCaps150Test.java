package biz.smartassociates.smartwire.jdbc.proto;

import java.io.*;
import java.lang.reflect.Field;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/**
 * Offline checks for the memory caps of #150 (security review): with maxRows
 * set, the wire layer stores at most maxRows rows for the WHOLE query, across
 * all row sets; and it stores at most MAX_STEPS results per query. Past
 * either cap it reads the stream to ReadyForQuery and stores nothing more,
 * so the next query reads its own answer.
 */
public class WireCaps150Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. maxRows 3 over row sets of 2, 2 and 1 rows: 2 + 1 + 0 rows are stored.
        ByteArrayOutputStream s = new ByteArrayOutputStream();
        descriptor(s, "A"); row(s, "1"); row(s, "2"); msg(s, 'C', z("SELECT"));
        descriptor(s, "B"); row(s, "3"); row(s, "4"); msg(s, 'C', z("SELECT"));
        descriptor(s, "C"); row(s, "5"); msg(s, 'C', z("SELECT"));
        msg(s, 'Z', new byte[0]);
        descriptor(s, "D"); row(s, "42"); msg(s, 'C', z("SELECT")); msg(s, 'Z', new byte[0]);
        WireConnection w = wire(s);
        w.maxRows = 3;
        w.query("SELECT 1; SELECT 2; SELECT 3");
        int total = 0; for (WireConnection.Step st : w.lastSteps) total += st.rows.rows.size();
        check("maxRows 3: 3 rows stored over all row sets", total == 3, String.valueOf(total));
        check("maxRows 3: all 3 row sets are reported", w.lastSteps.size() == 3, String.valueOf(w.lastSteps.size()));
        check("maxRows 3: the sets hold 2, 1 and 0 rows",
            w.lastSteps.get(0).rows.rows.size() == 2 && w.lastSteps.get(1).rows.rows.size() == 1 && w.lastSteps.get(2).rows.rows.isEmpty(), "");
        w.maxRows = 0;
        WireConnection.Result r = w.query("SELECT 42");
        check("maxRows 3: the next query reads its own answer", "42".equals(r.rows.get(0)[0]), "");

        // 2. MAX_STEPS + 2 statements: MAX_STEPS results stored, 2 dropped, the stream stays in step.
        ByteArrayOutputStream t = new ByteArrayOutputStream();
        for (int i = 0; i < WireConnection.MAX_STEPS + 1; i++) msg(t, 'C', z("INSERT 0 1"));
        descriptor(t, "E"); row(t, "9"); msg(t, 'C', z("SELECT"));   // a row set past the cap: not stored
        msg(t, 'Z', new byte[0]);
        descriptor(t, "F"); row(t, "43"); msg(t, 'C', z("SELECT")); msg(t, 'Z', new byte[0]);
        WireConnection v = wire(t);
        v.query("INSERT ...; ...");
        check("MAX_STEPS: " + WireConnection.MAX_STEPS + " results stored", v.lastSteps.size() == WireConnection.MAX_STEPS, String.valueOf(v.lastSteps.size()));
        check("MAX_STEPS: 2 results dropped and counted", v.lastDroppedSteps == 2, String.valueOf(v.lastDroppedSteps));
        r = v.query("SELECT 43");
        check("MAX_STEPS: the next query reads its own answer", "43".equals(r.rows.get(0)[0]) && v.lastDroppedSteps == 0, "");
        System.out.println("WireCaps150Test: " + checks + " checks passed");
    }

    static WireConnection wire(ByteArrayOutputStream s) throws Exception {
        WireConnection w = new WireConnection();
        set(w, "sock", new Socket());
        set(w, "out", new ByteArrayOutputStream());
        set(w, "in", new ByteArrayInputStream(s.toByteArray()) {
            // #740: a real server sends the next answer only after the next
            // query, so nothing waits after a 'Z'. This script holds all answers.
            @Override public synchronized int available() { return 0; } });
        return w;
    }

    static byte[] z(String t) { byte[] b = t.getBytes(StandardCharsets.UTF_8); byte[] r = new byte[b.length + 1]; System.arraycopy(b, 0, r, 0, b.length); return r; }

    static void descriptor(ByteArrayOutputStream s, String col) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.writeShort(1); d.write(col.getBytes(StandardCharsets.UTF_8)); d.write(0);
        d.writeInt(23); d.writeShort(4); d.writeInt(-1); d.write(0);
        msg(s, 'T', b.toByteArray());
    }

    static void row(ByteArrayOutputStream s, String v) throws IOException {
        byte[] vb = v.getBytes(StandardCharsets.UTF_8);
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.write(0x80); d.writeInt(vb.length + 4); d.write(vb);
        msg(s, 'D', b.toByteArray());
    }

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
