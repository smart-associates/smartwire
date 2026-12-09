package biz.smartassociates.smartwire.jdbc;

import java.io.*;
import java.sql.*;
import java.util.Arrays;

/**
 * Offline checks for #403: getCharacterStream, getClob, getBlob,
 * setCharacterStream, setBinaryStream, setClob, setBlob, createClob and
 * createBlob over in-memory values. Live proof: Lob403E2E.
 */
public class Lob403Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"T", "B"}, new int[]{25, 2568}).D("abc", "\u0001A").C("SELECT").Z()
         .P().C("INSERT 0 1").Z();
        Connection c = f.connection();
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("SELECT t, b")) {
            r.next();
            expect("getCharacterStream reads the text", "abc".equals(Lobs.read(r.getCharacterStream(1), -1)));
            Clob cl = r.getClob("T");
            expect("getClob length and text", cl.length() == 3 && "bc".equals(cl.getSubString(2, 5)));
            Blob bl = r.getBlob(2);
            expect("getBlob gives the bytes", Arrays.equals(new byte[]{1, 65}, bl.getBytes(1, 2)));
        }
        Clob nc = c.createClob();
        nc.setString(1, "hello");
        nc.setString(6, " world");
        expect("createClob grows with setString", "hello world".equals(nc.getSubString(1, 100)));
        Blob nb = c.createBlob();
        nb.setBytes(1, new byte[]{1, 2, 3});
        expect("createBlob grows with setBytes", nb.length() == 3);

        PreparedStatement ps = c.prepareStatement("INSERT INTO T VALUES (?, ?, ?, ?, ?)");
        ps.setCharacterStream(1, new StringReader("it's"));
        ps.setBinaryStream(2, new ByteArrayInputStream(new byte[]{(byte) 0xAB}), 1);
        ps.setClob(3, nc);
        ps.setBlob(4, nb);
        ps.setClob(5, new StringReader("xyz"), 2);
        ps.executeUpdate();
        String sent = f.queries().get(f.queries().size() - 1);
        expect("the values went as literals: " + sent,
            sent.equals("INSERT INTO T VALUES ('it''s', x'ab', 'hello world', x'010203', 'xy')")
            || sent.equalsIgnoreCase("INSERT INTO T VALUES ('it''s', x'AB', 'hello world', x'010203', 'xy')"));
        try { ps.setCharacterStream(1, new StringReader("ab"), 5); fail("a short stream was accepted"); }
        catch (SQLException e) { expect("a stream shorter than its length throws", true); }
        System.out.println("PASS Lob403Test: " + checks + " checks");
    }

    static void expect(String what, boolean ok) {
        if (!ok) fail(what);
        checks++;
        System.out.println("ok   " + what);
    }

    static void fail(String what) { System.out.println("FAIL " + what); System.exit(1); }
}
