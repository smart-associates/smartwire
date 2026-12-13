package biz.smartassociates.smartwire.jdbc.proto;

import java.nio.charset.StandardCharsets;

/**
 * Decoder for Netezza CHAR/VARCHAR values, which are LATIN9 (ISO 8859-15) on
 * the wire even when the session {@code nz_encoding} is utf8. Decoding these
 * bytes as UTF-8 or Latin-1 silently corrupts €/Š/š/Ž/ž/Œ/œ/Ÿ — the #1 charset
 * bug across every Netezza driver. NCHAR/NVARCHAR/TEXT/JSON are UTF-8 and use
 * {@link #utf8} instead.
 *
 * ISO 8859-15 == ISO 8859-1 (Latin-1) with eight substituted positions.
 * Dependency-free (no ICU / external charset).
 */
public final class Latin9 {
    private Latin9() {}

    public static String decode(byte[] b) { return decode(b, 0, b.length); }

    /** The same decode of b[off .. off+len): a row reads the value in place, with no copy of the bytes first. */
    public static String decode(byte[] b, int off, int len) {
        boolean ascii = true;
        for (int i = off, end = off + len; i < end; i++) { if ((b[i] & 0x80) != 0) { ascii = false; break; } }
        if (ascii) return new String(b, off, len, StandardCharsets.US_ASCII);
        StringBuilder sb = new StringBuilder(len);
        for (int i = off, end = off + len; i < end; i++) {
            int u = b[i] & 0xFF;
            switch (u) {
                case 0xA4: sb.append('€'); break; // €
                case 0xA6: sb.append('Š'); break; // Š
                case 0xA8: sb.append('š'); break; // š
                case 0xB4: sb.append('Ž'); break; // Ž
                case 0xB8: sb.append('ž'); break; // ž
                case 0xBC: sb.append('Œ'); break; // Œ
                case 0xBD: sb.append('œ'); break; // œ
                case 0xBE: sb.append('Ÿ'); break; // Ÿ
                default:   sb.append((char) u);         // Latin-1 identity
            }
        }
        return sb.toString();
    }

    /**
     * #996: strict UTF-8 for NCHAR, NVARCHAR, JSON and text-format values.
     * new String(b, UTF_8) turned each invalid byte into U+FFFD with no error,
     * so damaged data read as a success. A fresh decoder per call: a
     * CharsetDecoder holds state and this method is static (thread-safe).
     */
    public static String utf8(byte[] b) throws java.nio.charset.CharacterCodingException { return utf8(b, 0, b.length); }

    /** The same strict decode of b[off .. off+len), with no copy of the bytes first. */
    public static String utf8(byte[] b, int off, int len) throws java.nio.charset.CharacterCodingException {
        boolean ascii = true;
        for (int i = off, end = off + len; i < end; i++) { if ((b[i] & 0x80) != 0) { ascii = false; break; } }
        if (ascii) return new String(b, off, len, StandardCharsets.US_ASCII);
        return StandardCharsets.UTF_8.newDecoder()
            .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
            .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
            .decode(java.nio.ByteBuffer.wrap(b, off, len)).toString();
    }

    /** Self-test (no network). Run: java biz...Latin9 */
    public static void main(String[] args) {
        byte[] latin9 = new byte[] { (byte)0xA4, 'u','r','o',' ',
                (byte)0xA6,' ',(byte)0xB8,' ',(byte)0xBD,' ',(byte)0xBE };
        String got = decode(latin9);
        String want = "€uro Š ž œ Ÿ"; // €uro Š ž œ Ÿ
        if (!got.equals(want)) {
            System.err.println("FAIL: got=" + got + " want=" + want);
            System.exit(1);
        }
        System.out.println("Latin9 self-test OK: " + got);
    }
}
