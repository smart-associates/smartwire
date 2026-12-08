package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;

/**
 * #184: the wire layer serves the 'l' load request of a batch fast path from
 * memory. It answers only the exact random token of the registered load, it
 * never opens a file for it, it refuses any other name while the load is
 * registered, and it keeps the .nzlog text in memory (no file in LOGDIR).
 */
public class MemLoad184Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        Path logs = Files.createTempDirectory("sw184m");
        try {
            served(logs);
            otherName(logs);
            fileNamedLikeToken(logs);
            secondRequest(logs);
            unloadRefused(logs);
        } finally {
            try (var s = Files.list(logs)) { s.forEach(p -> p.toFile().delete()); }
            Files.deleteIfExists(logs);
        }
        System.out.println("[OK] MemLoad184Test: " + checks + " checks passed");
    }

    /** The registered token gets the bytes in DATA blocks of the server's block size, then DONE. */
    static void served(Path logs) throws Exception {
        byte[] data = "1|a\n2|b\n3|c\n".getBytes(StandardCharsets.US_ASCII);   // 12 bytes
        String token = "swmem-0123456789abcdef";
        FakeWire f = new FakeWire();
        f.l(token, 5).e(logs.toString(), "T.DB", 1, "number of records loaded:    3\n").C("INSERT 0 3").Z();
        WireConnection w = f.wire();
        WireConnection.MemLoad m = new WireConnection.MemLoad(token, data);
        w.setMemLoad(m);
        try { w.query("INSERT INTO t SELECT * FROM EXTERNAL '" + token + "' (a INT, b VARCHAR(1))"); }
        finally { w.setMemLoad(null); }
        expect("served: the update count is 3", w.lastUpdateCount == 3, String.valueOf(w.lastUpdateCount));
        expect("served: the load was served", m.served(), "");
        expect("served: the nzlog text is kept in memory", m.log().contains("number of records loaded:    3"), m.log());
        try (var s = Files.list(logs)) { expect("served: no log file was written", s.count() == 0, ""); }

        byte[] sent = f.sentBytes();
        int q = 0; while (sent[q] != 0) q++;          // end of the 'P' query text
        ByteArrayOutputStream want = new ByteArrayOutputStream();
        want.write(new byte[]{0, 0, 0, 1});            // client version
        for (int o = 0; o < data.length; o += 5) {
            int n = Math.min(5, data.length - o);
            want.write(new byte[]{0, 0, 0, 1, 0, 0, 0, (byte) n});
            want.write(data, o, n);
        }
        want.write(new byte[]{0, 0, 0, 3});            // DONE
        byte[] got = Arrays.copyOfRange(sent, q + 1, sent.length);
        expect("served: version, DATA blocks of 5 bytes, DONE", Arrays.equals(got, want.toByteArray()), Arrays.toString(got));
    }

    /** Any other name while a load is registered: ERROR frame, no file, the statement fails. */
    static void otherName(Path logs) throws Exception {
        Path victim = logs.resolve("victim.txt");
        Files.write(victim, "secret\n".getBytes(StandardCharsets.US_ASCII));
        FakeWire f = new FakeWire();
        f.l(victim.toString(), 64).Z();
        WireConnection w = f.wire();
        WireConnection.MemLoad m = new WireConnection.MemLoad("swmem-ffff", new byte[]{'1', '\n'});
        w.setMemLoad(m);
        try {
            w.query("INSERT INTO t SELECT * FROM EXTERNAL 'swmem-ffff' (a INT)");
            fail("other name: no exception");
        } catch (IOException e) {
            expect("other name: the error says the name is not the registered load", e.getMessage().contains("not the in-memory load"), e.getMessage());
        } finally { w.setMemLoad(null); }
        String sent = new String(f.sentBytes(), StandardCharsets.ISO_8859_1);
        expect("other name: the file content was not sent", !sent.contains("secret"), sent);
        expect("other name: the memory rows were not sent", !m.served(), "");
        expect("other name: the client sent the ERROR status", sent.contains(new String(new byte[]{0, 0, 0, 2}, StandardCharsets.ISO_8859_1)), "");
    }

    /** A file whose path equals the token is never read: the token is served from memory only. */
    static void fileNamedLikeToken(Path logs) throws Exception {
        Path file = logs.resolve("swmem-abcd");
        Files.write(file, "secret\n".getBytes(StandardCharsets.US_ASCII));
        FakeWire f = new FakeWire();
        f.l(file.toString(), 64).C("INSERT 0 1").Z();
        WireConnection w = f.wire();
        WireConnection.MemLoad m = new WireConnection.MemLoad(file.toString(), "9\n".getBytes(StandardCharsets.US_ASCII));
        w.setMemLoad(m);
        try { w.query("INSERT INTO t SELECT * FROM EXTERNAL '" + file + "' (a INT)"); }
        finally { w.setMemLoad(null); }
        String sent = new String(f.sentBytes(), StandardCharsets.ISO_8859_1);
        expect("token equal to a path: memory bytes sent, the file not read", sent.contains("9\n") && !sent.contains("secret"), sent);
    }

    /** A second 'l' for the same token: refused, the rows go up once only. */
    static void secondRequest(Path logs) throws Exception {
        String token = "swmem-2222";
        FakeWire f = new FakeWire();
        f.l(token, 64).l(token, 64).Z();
        WireConnection w = f.wire();
        WireConnection.MemLoad m = new WireConnection.MemLoad(token, "77\n".getBytes(StandardCharsets.US_ASCII));
        w.setMemLoad(m);
        try { w.query("INSERT INTO t SELECT * FROM EXTERNAL '" + token + "' (a INT)"); fail("second request: no exception"); }
        catch (IOException e) { expect("second request: refused", e.getMessage().contains("not the in-memory load"), e.getMessage()); }
        finally { w.setMemLoad(null); }
        String sent = new String(f.sentBytes(), StandardCharsets.ISO_8859_1);
        expect("second request: the rows went up once", sent.indexOf("77\n") >= 0 && sent.indexOf("77\n") == sent.lastIndexOf("77\n"), sent);
    }

    /** An unload ('u') during an in-memory load: no file is created, the statement fails at 'Z'. */
    static void unloadRefused(Path logs) throws Exception {
        Path target = logs.resolve("unload184.txt");
        java.io.ByteArrayOutputStream b = new java.io.ByteArrayOutputStream();
        java.io.DataOutputStream d = new java.io.DataOutputStream(b);
        d.write('u'); d.writeInt(-1);
        d.write(new byte[10]); d.write(new byte[16]);
        byte[] name = target.toString().getBytes(StandardCharsets.UTF_8);
        d.writeInt(name.length); d.write(name);
        d.write('U'); d.writeInt(-1); d.writeInt(0);
        d.writeInt(1); d.writeInt(3); d.write("x|y".getBytes(StandardCharsets.US_ASCII));
        d.writeInt(3);
        FakeWire f = new FakeWire();
        f.raw(b.toByteArray()).C("SELECT").Z();
        WireConnection w = f.wire();
        w.setMemLoad(new WireConnection.MemLoad("swmem-3333", new byte[0]));
        try { w.query("CREATE EXTERNAL TABLE x ..."); fail("unload: no exception"); }
        catch (IOException e) { expect("unload during a memory load: refused at 'Z'", e.getMessage().contains("during an in-memory batch load"), e.getMessage()); }
        finally { w.setMemLoad(null); }
        expect("unload during a memory load: no file", !Files.exists(target), target.toString());
        expect("unload during a memory load: the session stays in step", w.isOpen(), "");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
    static void fail(String what) { expect(what, false, ""); }
}
