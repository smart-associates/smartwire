package biz.smartassociates.smartwire.jdbc;

import java.io.ByteArrayOutputStream;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;

/**
 * Test helper: builds the 'X' descriptor and the 'Y' tuples of the binary
 * (dbos) row format that NPS sends for a table query, so that a test can run
 * the real decoder with no appliance. The layout copies WireConnection:
 * little-endian record, null bitmap at offset 2 (bit set = NULL), fixed
 * fields at their offsets, then the varying fields, each with a uint16 length
 * that counts itself, padded to an even length.
 */
final class DbosRows {
    static final int NZ_DOUBLE = 2, NZ_INT = 3, NZ_DATE = 6, NZ_NUMERIC = 7, NZ_TIME = 8, NZ_TIMESTAMP = 9,
        NZ_BOOL = 12, NZ_VARCHAR = 16, NZ_INT8 = 20, NZ_NVARCHAR = 26;

    static final class Col {
        final String name; final int type, size, oid;
        int fixedSize, offset, varIndex;
        Col(String name, int type, int size, int oid) { this.name = name; this.type = type; this.size = size; this.oid = oid; }
    }

    final Col[] cols;
    private final int fixedFieldsSize;
    private final int numVarying;

    static Col col(String name, int type, int oid) {
        switch (type) {
            case NZ_INT: return new Col(name, type, 4, oid);
            case NZ_INT8: case NZ_DOUBLE: case NZ_TIMESTAMP: case NZ_TIME: return new Col(name, type, 8, oid);
            case NZ_DATE: return new Col(name, type, 4, oid);
            case NZ_BOOL: return new Col(name, type, 1, oid);
            default: return new Col(name, type, 40, oid);
        }
    }

    static Col numeric(String name, int precision, int scale) {
        return new Col(name, NZ_NUMERIC, (precision << 8) | scale, 1700);
    }

    private static int numericBytes(Col c) {
        int prec = (c.size >> 8) & 0x7F;
        return (prec <= 9 ? 1 : prec <= 18 ? 2 : 4) * 4;
    }

    DbosRows(Col... cols) {
        this.cols = cols;
        int pos = 2 + (cols.length + 7) / 8;
        pos = (pos + 7) & ~7;
        int v = 0;
        for (Col c : cols) {
            int n;
            switch (c.type) {
                case NZ_VARCHAR: case NZ_NVARCHAR: c.fixedSize = 0; c.varIndex = v++; c.offset = c.varIndex; continue;
                case NZ_NUMERIC: n = numericBytes(c); break;
                default: n = c.size;
            }
            pos = (pos + n - 1) / n * n;   // align to its size (at most 8)
            if (n > 8) pos = (pos + 7) & ~7;
            c.fixedSize = n; c.offset = pos; pos += n;
        }
        this.fixedFieldsSize = (pos + 1) & ~1;
        this.numVarying = v;
    }

    String[] names() { String[] n = new String[cols.length]; for (int i = 0; i < n.length; i++) n[i] = cols[i].name; return n; }
    int[] oids() { int[] o = new int[cols.length]; for (int i = 0; i < o.length; i++) o[i] = cols[i].oid; return o; }

    byte[] descriptor() {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        w32be(b, 1);                       // version
        w32be(b, 1);                       // nullsAllowed
        w32be(b, 0); w32be(b, 0);          // sizeWord, sizeWordSize
        w32be(b, cols.length - numVarying); w32be(b, numVarying);
        w32be(b, fixedFieldsSize);
        w32be(b, 65536);                   // maxRecordSize
        w32be(b, cols.length);
        for (int i = 0; i < cols.length; i++) {
            Col c = cols[i];
            w32be(b, c.type); w32be(b, c.size); w32be(b, c.size);
            w32be(b, c.offset); w32be(b, i);
            w32be(b, i); w32be(b, 1);
            w32be(b, c.fixedSize); w32be(b, 0);
        }
        return b.toByteArray();
    }

    /**
     * One 'Y' body. Values: null; Long (int8), Integer (int, and the days
     * since 2000-01-01 of a date), BigInteger (the unscaled numeric), Double,
     * byte[] (varchar bytes as stored), String (nvarchar, UTF-8), Boolean, and
     * Long micros for time and timestamp.
     */
    byte[] tuple(Object... vals) {
        ByteArrayOutputStream var = new ByteArrayOutputStream();
        byte[] rec = new byte[fixedFieldsSize];
        for (int i = 0; i < cols.length; i++) {
            Col c = cols[i]; Object v = vals[i];
            if (v == null) {
                rec[2 + i / 8] |= (byte) (1 << (i % 8));
                // The decoder walks the varying fields by their length words, so a NULL keeps an empty one.
                if (c.fixedSize == 0) { var.write(2); var.write(0); }
                continue;
            }
            switch (c.type) {
                case NZ_INT: case NZ_DATE: le(rec, c.offset, ((Number) v).intValue(), 4); break;
                case NZ_INT8: case NZ_TIMESTAMP: case NZ_TIME: le(rec, c.offset, ((Number) v).longValue(), 8); break;
                case NZ_DOUBLE: le(rec, c.offset, Double.doubleToLongBits((Double) v), 8); break;
                case NZ_BOOL: rec[c.offset] = (byte) ((Boolean) v ? 1 : 0); break;
                case NZ_NUMERIC: {
                    int n = numericBytes(c);
                    byte[] t = ((BigInteger) v).toByteArray();
                    byte[] be = new byte[n];
                    java.util.Arrays.fill(be, (byte) (((BigInteger) v).signum() < 0 ? 0xFF : 0));
                    System.arraycopy(t, 0, be, n - t.length, t.length);
                    for (int w = 0; w < n / 4; w++) {
                        int word = ((be[w * 4] & 0xFF) << 24) | ((be[w * 4 + 1] & 0xFF) << 16) | ((be[w * 4 + 2] & 0xFF) << 8) | (be[w * 4 + 3] & 0xFF);
                        le(rec, c.offset + w * 4, word, 4);
                    }
                    break;
                }
                case NZ_VARCHAR: case NZ_NVARCHAR: {
                    byte[] s = v instanceof byte[] ? (byte[]) v : ((String) v).getBytes(StandardCharsets.UTF_8);
                    int len = s.length + 2;
                    var.write(len & 0xFF); var.write(len >>> 8);
                    var.write(s, 0, s.length);
                    if (len % 2 != 0) var.write(0);
                    break;
                }
                default: throw new IllegalArgumentException("type " + c.type);
            }
        }
        byte[] all = new byte[rec.length + var.size()];
        System.arraycopy(rec, 0, all, 0, rec.length);
        System.arraycopy(var.toByteArray(), 0, all, rec.length, var.size());
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        w32be(b, all.length);
        b.write(all, 0, all.length);
        return b.toByteArray();
    }

    private static void le(byte[] b, int o, long v, int n) { for (int i = 0; i < n; i++) b[o + i] = (byte) (v >>> (8 * i)); }
    private static void w32be(ByteArrayOutputStream b, int v) { b.write(v >>> 24); b.write(v >>> 16); b.write(v >>> 8); b.write(v); }

    /** Days from 2000-01-01 to the proleptic Gregorian date (astronomical year). */
    static int days(int y, int m, int d) {
        return (int) (java.time.LocalDate.of(y, m, d).toEpochDay() - java.time.LocalDate.of(2000, 1, 1).toEpochDay());
    }

    /** Microseconds since 2000-01-01 00:00 for the fields. */
    static long micros(int y, int mo, int d, int h, int mi, int s, int us) {
        return days(y, mo, d) * 86_400_000_000L + ((h * 60L + mi) * 60 + s) * 1_000_000L + us;
    }
}
