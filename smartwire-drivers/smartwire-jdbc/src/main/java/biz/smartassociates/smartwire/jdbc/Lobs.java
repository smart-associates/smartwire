package biz.smartassociates.smartwire.jdbc;

import java.io.*;
import java.sql.Blob;
import java.sql.Clob;
import java.sql.SQLException;

/**
 * #403: in-memory Clob and Blob over the VARCHAR, NVARCHAR and VARBINARY
 * values of NPS. NPS has no LOB type, and the driver holds every value in
 * memory, so a LOB is a copy of the value. Hibernate @Lob and DBeaver call
 * these methods; before, each one threw SQLFeatureNotSupportedException.
 * javax.sql.rowset.serial.SerialClob cannot grow, so createClob() followed
 * by setString(1, s) failed with it; these classes grow.
 */
final class Lobs {
    private Lobs() { }

    /** Read a whole Reader; length -1 means to the end. */
    static String read(Reader r, long length) throws SQLException {
        if (r == null) return null;
        try {
            StringBuilder sb = new StringBuilder();
            char[] buf = new char[8192];
            long left = length < 0 ? Long.MAX_VALUE : length;
            int n;
            while (left > 0 && (n = r.read(buf, 0, (int) Math.min(buf.length, left))) > 0) { sb.append(buf, 0, n); left -= n; }
            if (length >= 0 && left > 0)
                throw new SQLException("the reader ended after " + (length - left) + " of " + length + " characters", "22023");
            return sb.toString();
        } catch (IOException e) {
            throw new SQLException("reading the character stream failed: " + e.getMessage(), "HY000", e);
        }
    }

    /** Read a whole InputStream; length -1 means to the end. */
    static byte[] read(InputStream in, long length) throws SQLException {
        if (in == null) return null;
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            long left = length < 0 ? Long.MAX_VALUE : length;
            int n;
            while (left > 0 && (n = in.read(buf, 0, (int) Math.min(buf.length, left))) > 0) { out.write(buf, 0, n); left -= n; }
            if (length >= 0 && left > 0)
                throw new SQLException("the stream ended after " + (length - left) + " of " + length + " bytes", "22023");
            return out.toByteArray();
        } catch (IOException e) {
            throw new SQLException("reading the binary stream failed: " + e.getMessage(), "HY000", e);
        }
    }

    static void pos(long pos, long len) throws SQLException {
        if (pos < 1 || pos > len + 1) throw new SQLException("position " + pos + " is outside 1.." + (len + 1), "22023");
    }

    /** A growable in-memory Clob. */
    // #688: an NClob too (NClob adds no method to Clob), so getNClob and
    // createNClob give the same in-memory value as getClob and createClob.
    static final class MemClob implements java.sql.NClob {
        private StringBuilder v;
        MemClob(String s) { v = new StringBuilder(s == null ? "" : s); }
        private StringBuilder open() throws SQLException {
            if (v == null) throw new SQLException("the Clob was freed", "HY000");
            return v;
        }
        @Override public long length() throws SQLException { return open().length(); }
        @Override public String getSubString(long pos, int length) throws SQLException {
            StringBuilder b = open();
            pos(pos, b.length());
            if (length < 0) throw new SQLException("length " + length + " is negative", "22023");
            int from = (int) pos - 1;
            return b.substring(from, Math.min(b.length(), from + length));
        }
        @Override public Reader getCharacterStream() throws SQLException { return new StringReader(open().toString()); }
        @Override public Reader getCharacterStream(long pos, long length) throws SQLException {
            return new StringReader(getSubString(pos, (int) Math.min(Integer.MAX_VALUE, length)));
        }
        @Override public InputStream getAsciiStream() throws SQLException {
            return new ByteArrayInputStream(open().toString().getBytes(java.nio.charset.StandardCharsets.US_ASCII));
        }
        @Override public long position(String search, long start) throws SQLException {
            StringBuilder b = open();
            pos(start, b.length());
            int i = b.indexOf(search, (int) start - 1);
            return i < 0 ? -1 : i + 1;
        }
        @Override public long position(Clob search, long start) throws SQLException {
            return position(search.getSubString(1, (int) search.length()), start);
        }
        @Override public int setString(long pos, String str) throws SQLException { return setString(pos, str, 0, str.length()); }
        @Override public int setString(long pos, String str, int offset, int len) throws SQLException {
            StringBuilder b = open();
            pos(pos, b.length());
            String part = str.substring(offset, offset + len);
            int from = (int) pos - 1;
            b.replace(from, Math.min(b.length(), from + part.length()), part);
            return part.length();
        }
        @Override public OutputStream setAsciiStream(long pos) throws SQLException {
            throw new java.sql.SQLFeatureNotSupportedException("Clob.setAsciiStream: use setString or setCharacterStream", "0A000");
        }
        @Override public Writer setCharacterStream(long pos) throws SQLException {
            pos(pos, open().length());
            return new Writer() {
                long at = pos;
                @Override public void write(char[] c, int o, int l) throws IOException {
                    try { at += setString(at, new String(c, o, l)); } catch (SQLException e) { throw new IOException(e); }
                }
                @Override public void flush() { }
                @Override public void close() { }
            };
        }
        @Override public void truncate(long len) throws SQLException {
            StringBuilder b = open();
            if (len < 0 || len > b.length()) throw new SQLException("truncate length " + len + " is outside 0.." + b.length(), "22023");
            b.setLength((int) len);
        }
        @Override public void free() { v = null; }
        @Override public String toString() { return v == null ? "" : v.toString(); }
    }

    /** A growable in-memory Blob. */
    static final class MemBlob implements Blob {
        private byte[] v;
        private int n;
        MemBlob(byte[] b) { v = b == null ? new byte[0] : b.clone(); n = v.length; }
        private byte[] open() throws SQLException {
            if (v == null) throw new SQLException("the Blob was freed", "HY000");
            return v;
        }
        @Override public long length() throws SQLException { open(); return n; }
        @Override public byte[] getBytes(long pos, int length) throws SQLException {
            byte[] b = open();
            pos(pos, n);
            if (length < 0) throw new SQLException("length " + length + " is negative", "22023");
            int from = (int) pos - 1;
            return java.util.Arrays.copyOfRange(b, from, Math.min(n, from + length));
        }
        byte[] bytes() throws SQLException { return java.util.Arrays.copyOf(open(), n); }
        @Override public InputStream getBinaryStream() throws SQLException { return new ByteArrayInputStream(open(), 0, n); }
        @Override public InputStream getBinaryStream(long pos, long length) throws SQLException {
            return new ByteArrayInputStream(getBytes(pos, (int) Math.min(Integer.MAX_VALUE, length)));
        }
        @Override public long position(byte[] p, long start) throws SQLException {
            byte[] b = open();
            pos(start, n);
            outer:
            for (int i = (int) start - 1; i + p.length <= n; i++) {
                for (int j = 0; j < p.length; j++) if (b[i + j] != p[j]) continue outer;
                return i + 1;
            }
            return -1;
        }
        @Override public long position(Blob p, long start) throws SQLException { return position(p.getBytes(1, (int) p.length()), start); }
        @Override public int setBytes(long pos, byte[] bytes) throws SQLException { return setBytes(pos, bytes, 0, bytes.length); }
        @Override public int setBytes(long pos, byte[] bytes, int offset, int len) throws SQLException {
            open();
            pos(pos, n);
            int from = (int) pos - 1, end = from + len;
            if (end > v.length) v = java.util.Arrays.copyOf(v, Math.max(end, v.length * 2));
            System.arraycopy(bytes, offset, v, from, len);
            n = Math.max(n, end);
            return len;
        }
        @Override public OutputStream setBinaryStream(long pos) throws SQLException {
            pos(pos, length());
            return new OutputStream() {
                long at = pos;
                @Override public void write(int b) throws IOException { write(new byte[]{(byte) b}, 0, 1); }
                @Override public void write(byte[] b, int o, int l) throws IOException {
                    try { at += setBytes(at, b, o, l); } catch (SQLException e) { throw new IOException(e); }
                }
            };
        }
        @Override public void truncate(long len) throws SQLException {
            open();
            if (len < 0 || len > n) throw new SQLException("truncate length " + len + " is outside 0.." + n, "22023");
            n = (int) len;
        }
        @Override public void free() { v = null; }
    }
}
