package biz.smartassociates.smartwire.jdbc.proto;

import java.io.IOException;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;

/**
 * Regression test for #56 (JDBC counterpart): the 'X' dbos descriptor comes
 * from the server. A field count that the body cannot hold, or a field size
 * outside 0..65536 (it drives the CHAR padding), must raise IOException.
 * Plain main(), no appliance.
 */
public class DbosDescriptorBoundsTest {
    private static int checks = 0;

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    private static byte[] desc(int numFields, int fieldSize, int fieldsPresent) {
        ByteBuffer b = ByteBuffer.allocate(36 + 36 * fieldsPresent);
        for (int i = 0; i < 8; i++) b.putInt(0);
        b.putInt(numFields);
        for (int f = 0; f < fieldsPresent; f++) {
            b.putInt(21); b.putInt(fieldSize); b.putInt(fieldSize);
            for (int i = 0; i < 6; i++) b.putInt(0);
        }
        return b.array();
    }

    /** Returns null on success, else the IOException message; any other throwable fails the test. */
    private static String parse(byte[] body) throws Exception {
        WireConnection wc = new WireConnection();
        Field rbuf = WireConnection.class.getDeclaredField("rbuf"); rbuf.setAccessible(true);
        Field rpos = WireConnection.class.getDeclaredField("rpos"); rpos.setAccessible(true);
        rbuf.set(wc, body); rpos.setInt(wc, 0);
        Method m = WireConnection.class.getDeclaredMethod("parseDbosDescriptor"); m.setAccessible(true);
        try {
            m.invoke(wc);
            return null;
        } catch (InvocationTargetException e) {
            if (e.getCause() instanceof IOException) return e.getCause().getMessage();
            throw new AssertionError("FAILED: wrong exception " + e.getCause(), e.getCause());
        }
    }

    public static void main(String[] args) throws Exception {
        for (int size : new int[]{65537, Integer.MAX_VALUE, -1}) {
            String m = parse(desc(1, size, 1));
            check(m != null && m.contains("field size"), "field size " + size + " must be refused, got " + m);
        }
        check(parse(desc(1, 65536, 1)) == null, "control: field size 65536 parses");
        for (int n : new int[]{Integer.MAX_VALUE, 2, -1}) {
            String m = parse(desc(n, 4, 1));
            check(m != null && m.contains("fields in"), "num_fields " + n + " must be refused, got " + m);
        }
        System.out.println("[OK] DbosDescriptorBoundsTest: " + checks + " checks passed");
    }
}
