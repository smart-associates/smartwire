package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * #320: a load that the driver refuses locally (here: an unload request during
 * an in-memory batch load) fails with a message that has NO "query error:"
 * prefix, at 'Z' with no 'E' and also when the link breaks first. The
 * server never confirmed a rollback, so #249/#282 must read both as outcome
 * unknown (serverAnswered false). A real 'E' keeps the prefix.
 */
public class LoadOutcome320Test {
    static int checks;

    static byte[] unloadFrames(Path target) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.write('u'); d.writeInt(-1);
        d.write(new byte[10]); d.write(new byte[16]);
        byte[] name = target.toString().getBytes(StandardCharsets.UTF_8);
        d.writeInt(name.length); d.write(name);
        d.write('U'); d.writeInt(-1); d.writeInt(0);
        d.writeInt(1); d.writeInt(3); d.write("x|y".getBytes(StandardCharsets.US_ASCII));
        d.writeInt(3);
        return b.toByteArray();
    }

    public static void main(String[] args) throws Exception {
        Path dir = Files.createTempDirectory("sw320");
        try {
            byte[] frames = unloadFrames(dir.resolve("u320.txt"));

            // 'Z' with no 'E': refused load, then ReadyForQuery.
            FakeWire f = new FakeWire();
            f.raw(frames).C("SELECT").Z().select("A", "5").Z();
            WireConnection w = f.wire();
            w.setMemLoad(new WireConnection.MemLoad("swmem-320", new byte[0]));
            IOException z = null;
            try { w.query("INSERT INTO t SELECT * FROM EXTERNAL 'swmem-320' (a INT)"); }
            catch (IOException e) { z = e; } finally { w.setMemLoad(null); }
            expect("Z without E: the statement fails", z != null, "no exception");
            expect("Z without E: no 'query error:' prefix", !z.getMessage().startsWith("query error:"), z.getMessage());
            expect("Z without E: SmartWireConnection reads it as outcome unknown", !SmartWireConnection.serverAnswered(z), z.getMessage());
            expect("Z without E: the session stays open and in step",
                w.isOpen() && "5".equals(w.query("SELECT 5").rows.get(0)[0]), "");

            // I/O error after the failed load: the script ends before 'Z'.
            FakeWire g = new FakeWire();
            g.raw(frames);
            WireConnection w2 = g.wire();
            w2.setMemLoad(new WireConnection.MemLoad("swmem-320b", new byte[0]));
            IOException io = null;
            try { w2.query("INSERT INTO t SELECT * FROM EXTERNAL 'swmem-320b' (a INT)"); }
            catch (IOException e) { io = e; } finally { w2.setMemLoad(null); }
            expect("I/O error: the statement fails", io != null, "no exception");
            expect("I/O error: the local reason is in the message", io.getMessage().contains("during an in-memory batch load"), io.getMessage());
            expect("I/O error: no 'query error:' prefix", !io.getMessage().startsWith("query error:"), io.getMessage());
            expect("I/O error: read as outcome unknown", !SmartWireConnection.serverAnswered(io), io.getMessage());
            expect("I/O error: the connection is closed", !w2.isOpen(), "open");

            // A real 'E' keeps the prefix: the server answered.
            FakeWire h = new FakeWire();
            h.raw(frames).E("load failed").Z();
            WireConnection w3 = h.wire();
            w3.setMemLoad(new WireConnection.MemLoad("swmem-320c", new byte[0]));
            IOException er = null;
            try { w3.query("INSERT INTO t SELECT * FROM EXTERNAL 'swmem-320c' (a INT)"); }
            catch (IOException e) { er = e; } finally { w3.setMemLoad(null); }
            expect("E: the server answered", er != null && SmartWireConnection.serverAnswered(er), String.valueOf(er));
        } finally {
            try (var s = Files.list(dir)) { s.forEach(p -> p.toFile().delete()); }
            Files.deleteIfExists(dir);
        }
        System.out.println("[OK] LoadOutcome320Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
