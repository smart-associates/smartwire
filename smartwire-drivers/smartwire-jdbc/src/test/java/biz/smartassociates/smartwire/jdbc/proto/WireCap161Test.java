package biz.smartassociates.smartwire.jdbc.proto;

import java.io.*;
import java.lang.reflect.Field;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/**
 * Offline check for #161: with maxRows set, the wire layer stores at most
 * maxRows 'D' rows, still reads the stream to ReadyForQuery, and the next
 * query reads its own answer. The live proof (including dbos 'Y' tuples
 * from a table scan) is MaxRowsE2E.
 */
public class WireCap161Test {
    public static void main(String[] args) throws Exception {
        ByteArrayOutputStream s = new ByteArrayOutputStream();
        // query 1: one int4 column, five rows 1..5
        descriptor(s, "A");
        for (int v = 1; v <= 5; v++) row(s, String.valueOf(v));
        msg(s, 'C', "SELECT".getBytes(StandardCharsets.UTF_8));
        msg(s, 'Z', new byte[0]);
        // query 2: one row 42
        descriptor(s, "B");
        row(s, "42");
        msg(s, 'C', "SELECT".getBytes(StandardCharsets.UTF_8));
        msg(s, 'Z', new byte[0]);

        try (ServerSocket srv = new ServerSocket(0); Socket client = new Socket("127.0.0.1", srv.getLocalPort());
             Socket server = srv.accept()) {
            WireConnection w = new WireConnection();
            set(w, "sock", client);
            set(w, "out", new BufferedOutputStream(client.getOutputStream()));
            set(w, "in", new ByteArrayInputStream(s.toByteArray()) {
            // #740: a real server sends the next answer only after the next
            // query, so nothing waits after a 'Z'. This script holds all answers.
            @Override public synchronized int available() { return 0; } });
            w.maxRows = 2;
            WireConnection.Result r1 = w.query("SELECT A FROM T");
            check("maxRows 2 stores 2 of 5 rows", r1.rows.size() == 2, String.valueOf(r1.rows.size()));
            check("the stored rows are the first two", "1".equals(r1.rows.get(0)[0]) && "2".equals(r1.rows.get(1)[0]), "");
            w.maxRows = 0;
            WireConnection.Result r2 = w.query("SELECT B");
            check("the next query reads its own answer (stream in step)",
                r2 != null && r2.rows.size() == 1 && "42".equals(r2.rows.get(0)[0]) && "B".equals(r2.colNames[0]),
                r2 == null ? "null" : r2.colNames[0] + " " + r2.rows.size());
        }
        System.out.println("WireCap161Test: 3 checks passed");
    }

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
        d.write(0x80);                 // null bitmap: column 1 present
        d.writeInt(vb.length + 4); d.write(vb);
        msg(s, 'D', b.toByteArray());
    }

    static void msg(ByteArrayOutputStream s, char type, byte[] body) throws IOException {
        DataOutputStream d = new DataOutputStream(s);
        d.write(type); d.writeInt(0);   // control byte, 4-byte marker
        d.writeInt(body.length); d.write(body);
    }

    static void set(Object o, String f, Object v) throws Exception {
        Field fl = WireConnection.class.getDeclaredField(f); fl.setAccessible(true); fl.set(o, v);
    }

    static void check(String what, boolean ok, String d) {
        if (!ok) { System.out.println("[FAIL] " + what + ": " + d); System.exit(1); }
        System.out.println("[ok] " + what);
    }
}
