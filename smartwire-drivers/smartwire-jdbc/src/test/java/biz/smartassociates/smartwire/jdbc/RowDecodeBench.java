package biz.smartassociates.smartwire.jdbc;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.math.BigInteger;
import java.sql.ResultSet;
import java.sql.Statement;

/**
 * Speed check of the row path: the binary tuple decoder and the getObject
 * loop of a SELECT * over ten column types, over a recorded stream in memory
 * (no appliance, no socket). It prints rows per second and asserts nothing, so
 * CI never fails on a slow host. Run it by hand:
 * java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.RowDecodeBench [rows] [rounds]
 */
public class RowDecodeBench {
    public static void main(String[] a) throws Exception {
        int rows = a.length > 0 ? Integer.parseInt(a[0]) : 300_000;
        int rounds = a.length > 1 ? Integer.parseInt(a[1]) : 6;
        DbosRows L = new DbosRows(
            DbosRows.col("ID", DbosRows.NZ_INT8, 20), DbosRows.col("I4", DbosRows.NZ_INT, 23), DbosRows.col("I8", DbosRows.NZ_INT8, 20),
            DbosRows.numeric("N", 18, 4), DbosRows.col("D", DbosRows.NZ_DOUBLE, 701), DbosRows.col("V", DbosRows.NZ_VARCHAR, 1043),
            DbosRows.col("NV", DbosRows.NZ_NVARCHAR, 2530), DbosRows.col("DT", DbosRows.NZ_DATE, 1082),
            DbosRows.col("TS", DbosRows.NZ_TIMESTAMP, 1114), DbosRows.col("B", DbosRows.NZ_BOOL, 16));
        FakeWire f = new FakeWire();
        f.P().T(L.names(), L.oids()).msg('X', L.descriptor());
        ByteArrayOutputStream body = new ByteArrayOutputStream();
        for (long r = 1; r <= rows; r++) {
            byte[] t = L.tuple(r, (int) ((r * 7919) % 2000000 - 1000000), r * 1000003, BigInteger.valueOf(((r * 31337) % 100000000) * 100 - 50000000L),
                (r % 9973) * 1.37 + 0.123456789, ("row-" + r + "-" + ((r * 2654435761L) % 1000003)).getBytes("ISO-8859-1"),
                "nv" + r + "-" + ((r * 40503) % 65521), (int) (r % 9000), DbosRows.micros(2000, 1, 1, 0, 0, 0, 0) + (r % 86400) * 1_000_000L + (r % 5000) * 86_400_000_000L,
                r % 3 == 0);
            body.write('Y'); body.write(new byte[]{-1, -1, -1, -1});
            body.write(new byte[]{(byte) (t.length >>> 24), (byte) (t.length >>> 16), (byte) (t.length >>> 8), (byte) t.length});
            body.write(t);
        }
        f.raw(body.toByteArray());
        f.C("SELECT").Z();
        byte[] script = f.serverBytes();
        for (int round = 1; round <= rounds; round++) {
            var w = new biz.smartassociates.smartwire.jdbc.proto.WireConnection();
            FakeWire.set(w, "sock", new java.net.Socket());
            FakeWire.set(w, "out", new java.io.OutputStream() { @Override public void write(int b) { } });
            FakeWire.set(w, "in", new ByteArrayInputStream(script));
            long t0 = System.nanoTime();
            long n = 0, sum = 0;
            try (SmartWireConnection c = new SmartWireConnection(SmartWireConnection.wireSender(w));
                 Statement st = c.createStatement(); ResultSet rs = st.executeQuery("SELECT * FROM T")) {
                int nc = rs.getMetaData().getColumnCount();
                Object[] v = new Object[nc];
                while (rs.next()) {
                    for (int i = 0; i < nc; i++) v[i] = rs.getObject(i + 1);
                    n++; sum += ((Number) v[0]).longValue() + ((String) v[5]).length();
                }
            }
            double s = (System.nanoTime() - t0) / 1e9;
            System.out.printf("round %d: %d rows in %.2f s = %.0f rows/s (check %d)%n", round, n, s, n / s, sum);
        }
    }
}
