package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * #862: a failed unload removes the file that the statement created by an
 * exclusive create, so the same unload can run again. The name is removed only
 * when it still points at the created file. A success keeps the file; overwrite
 * mode never removes; an error of a LATER statement keeps the file of an
 * earlier one. With and without localDataDir.
 */
public class UnloadCleanup862Test {
    static int checks;

    static byte[] frames(Path target, boolean tagFirst) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.write('u'); d.writeInt(-1);
        d.write(new byte[10]); d.write(new byte[16]);
        byte[] name = target.toString().getBytes(StandardCharsets.UTF_8);
        d.writeInt(name.length); d.write(name);
        d.write('U'); d.writeInt(-1); d.writeInt(0);
        d.writeInt(1); d.writeInt(4); d.write("a,b\n".getBytes(StandardCharsets.US_ASCII));
        d.writeInt(3);
        if (tagFirst) {
            byte[] tag = "INSERT 0 1\0".getBytes(StandardCharsets.US_ASCII);
            d.write('C'); d.writeInt(-1); d.writeInt(tag.length); d.write(tag);
        }
        return b.toByteArray();
    }

    /** Runs one unload statement; fail = the server ends it with an error. Returns the exception or null. */
    static IOException run(Path dir, Path target, boolean overwrite, boolean fail, boolean tagFirst, boolean withRoot) throws Exception {
        FakeWire f = new FakeWire();
        f.raw(frames(target, tagFirst));
        if (fail) f.E("a value holds the delimiter");
        f.Z();
        WireConnection w = f.wire();
        w.unloadOverwrite = overwrite;
        if (withRoot) w.localDataDir = dir.toString();
        try { w.query("INSERT INTO t SELECT * FROM EXTERNAL 'x'"); return null; }
        catch (IOException e) { return e; }
    }

    public static void main(String[] args) throws Exception {
        Path dir = Files.createTempDirectory("sw862").toRealPath();
        try {
            for (boolean withRoot : new boolean[]{true, false}) {
                String tag = withRoot ? "localDataDir" : "no localDataDir";
                Path t = dir.resolve(withRoot ? "out1.csv" : "out0.csv");
                IOException e = run(dir, t, false, true, false, withRoot);
                check(tag + ": the server error stays the error: " + e, e != null && e.getMessage().contains("delimiter") && !e.getMessage().contains("could not remove"));
                check(tag + ": the failed unload removed its file", !Files.exists(t));
                e = run(dir, t, false, false, true, withRoot);
                check(tag + ": the same unload works now: " + e, e == null && "a,b\n".equals(Files.readString(t)));
                Files.delete(t);

                // two statements: the first unloads fine and its tag arrives, the second fails
                e = run(dir, t, false, true, true, withRoot);
                check(tag + ": an error of a later statement keeps the earlier unload", e != null && Files.exists(t));
                Files.deleteIfExists(t);

                // a swapped name: another file is put under the name after the open
                WireConnection.extTestUnloadOut = out -> {
                    try { Files.move(t, t.resolveSibling(t.getFileName() + ".orig")); Files.writeString(t, "someone else"); } catch (IOException x) { throw new RuntimeException(x); }
                    return out;
                };
                try { e = run(dir, t, false, true, false, withRoot); } finally { WireConnection.extTestUnloadOut = null; }
                check(tag + ": a swapped name is not removed", e != null && Files.exists(t) && "someone else".equals(Files.readString(t)));
                Files.deleteIfExists(t);

                // overwrite mode: a failed unload keeps the file
                Files.writeString(t, "old\n");
                e = run(dir, t, true, true, false, withRoot);
                check(tag + ": with unloadOverwrite a failed unload keeps the file", e != null && Files.exists(t));
                Files.deleteIfExists(t);
            }
        } finally {
            try (var s = Files.list(dir)) { s.forEach(p -> p.toFile().delete()); }
            Files.deleteIfExists(dir);
        }
        System.out.println("[OK] UnloadCleanup862Test: " + checks + " checks");
    }

    static void check(String l, boolean ok) { if (!ok) throw new AssertionError("FAIL " + l); checks++; }
}
