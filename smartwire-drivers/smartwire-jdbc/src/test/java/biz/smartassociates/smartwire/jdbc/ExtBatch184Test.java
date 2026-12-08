package biz.smartassociates.smartwire.jdbc;

import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.sql.Date;
import java.sql.Time;
import java.sql.Timestamp;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/**
 * #184 offline checks of the batch fast path: the SQL shape it accepts, the
 * catalog types it maps, the row encoding of each type, and every value it
 * must give back to the #138 loop. The live proof of the same matrix, read
 * back value by value against the loop, is Batch184E2E.
 */
public class ExtBatch184Test {
    static int checks;
    static final Charset LATIN9 = Charset.forName("ISO-8859-15");

    public static void main(String[] args) throws Exception {
        shapes();
        columns();
        encoding();
        fallbacks();
        sql();
        System.out.println("[OK] ExtBatch184Test: " + checks + " checks passed");
    }

    static void shapes() {
        ExtBatch.Shape s = ExtBatch.parse("INSERT INTO t VALUES (?, ?)");
        expect("shape: no column list", s != null && s.table.equals("t") && s.tableKey.equals("T") && s.schemaKey == null
            && s.columns == null && s.params == 2, String.valueOf(s));
        s = ExtBatch.parse("  insert into Sch.\"My \"\"T\"\" \" ( a , \"b\" ) values(?,?) ; ");
        expect("shape: schema, quoted name, column list, blanks, one ';'", s != null && s.schemaKey.equals("SCH")
            && s.tableKey.equals("My \"T\" ") && s.table.equals("Sch.\"My \"\"T\"\" \"")
            && s.columns.equals(List.of("a", "\"b\"")) && s.columnKeys.equals(List.of("A", "b")) && s.params == 2, String.valueOf(s));
        for (String no : new String[]{
                "INSERT INTO t VALUES (?, 1)",                 // a literal
                "INSERT INTO t VALUES (?), (?)",               // two rows
                "INSERT INTO t SELECT ?",                      // not VALUES
                "INSERT INTO t VALUES (?) RETURNING a",
                "INSERT INTO t VALUES (?); DELETE FROM t",     // a second statement
                "INSERT INTO t VALUES (?) -- c",              // a comment
                "/* c */ INSERT INTO t VALUES (?)",
                "INSERT INTO d.s.t VALUES (?)",                // three-part name
                "INSERT INTO d..t VALUES (?)",
                "INSERT INTO t (a, b) VALUES (?)",             // count mismatch
                "INSERT INTO t (a, A) VALUES (?, ?)",          // the same column twice
                "INSERT INTO \"\" VALUES (?)",
                "INSERT INTO t VALUES ()",
                "UPDATE t SET a = ?",
                "INSERT INTO t VALUES (?, ?",
                "INSERT INTO t VALUES (?)) ",
                "WITH x AS (SELECT 1) INSERT INTO t VALUES (?)",
                "\u0131nsert \u0131nto t valueS (?)",          // review L2: dotless i is not a keyword letter
                "INSERT INTO t VALUE\u017f (?)"})
            expect("shape refused: " + no, ExtBatch.parse(no) == null, String.valueOf(ExtBatch.parse(no)));
    }

    static void columns() {
        String[][] ok = {
            {"BYTEINT", "BYTEINT"}, {"SMALLINT", "SMALLINT"}, {"INTEGER", "INTEGER"}, {"BIGINT", "BIGINT"},
            {"NUMERIC(12,3)", "NUMERIC(12,3)"}, {"NUMERIC(38,0)", "NUMERIC(38,0)"}, {"REAL", "REAL"},
            {"DOUBLE PRECISION", "DOUBLE PRECISION"}, {"BOOLEAN", "BOOLEAN"}, {"DATE", "DATE"}, {"TIME", "TIME"},
            {"TIMESTAMP", "TIMESTAMP"}, {"CHARACTER(5)", "CHARACTER(5)"}, {"CHARACTER VARYING(20)", "CHARACTER VARYING(20)"},
            {"NATIONAL CHARACTER(5)", "NATIONAL CHARACTER(5)"},
            {"NATIONAL CHARACTER VARYING(20)", "NATIONAL CHARACTER VARYING(20)"}};
        for (String[] t : ok) {
            ExtBatch.Col c = ExtBatch.col("X", t[0]);
            expect("type mapped: " + t[0], c != null && c.ddl.equals(t[1]), String.valueOf(c));
        }
        for (String t : new String[]{"TIME WITH TIME ZONE", "INTERVAL", "VARBINARY(10)", "ST_GEOMETRY(100)",
                "NUMERIC", "CHARACTER VARYING(ANY)", "JSON", "NUMERIC(12,3) ", "CHARACTER(5); DROP TABLE x", ""})
            expect("type routed to the loop: '" + t + "'", ExtBatch.col("X", t) == null, "");
        expect("NUMERIC scale read", ExtBatch.col("X", "NUMERIC(12,3)").scale == 3, "");
    }

    static ExtBatch.Col c(String fmt) { return ExtBatch.col("X", fmt); }

    /** The bytes of one row of one column, without the record delimiter; null = routed to the loop. */
    static byte[] one(String fmt, Object v) {
        ExtBatch.Encoded e = ExtBatch.encode(List.of(c(fmt)), Collections.singletonList(new Object[]{v}));
        if (e.data == null) return null;
        byte[] d = e.data;
        if (d.length == 0 || d[d.length - 1] != '\n') throw new AssertionError("no record delimiter");
        return Arrays.copyOf(d, d.length - 1);
    }
    static void enc(String what, String fmt, Object v, String want, Charset cs) {
        byte[] got = one(fmt, v);
        byte[] w = want.getBytes(cs);
        expect("encode " + what, got != null && Arrays.equals(got, w), got == null ? "routed to the loop" : new String(got, cs));
    }
    static void loop(String what, String fmt, Object v) {
        expect("loop for " + what, one(fmt, v) == null, "encoded");
    }

    static void encoding() {
        Charset a = StandardCharsets.US_ASCII;
        // NULL and the empty string are different on the wire.
        enc("NULL in VARCHAR", "CHARACTER VARYING(9)", null, "NULL", a);
        enc("NULL in INTEGER", "INTEGER", null, "NULL", a);
        enc("empty VARCHAR", "CHARACTER VARYING(9)", "", "", a);
        // A text equal to the NULL token in any case is escaped, so it stays text.
        enc("text 'NULL'", "CHARACTER VARYING(9)", "NULL", "\\NULL", a);
        enc("text 'null'", "NATIONAL CHARACTER VARYING(9)", "null", "\\null", a);
        enc("text ' NULL' (not the token)", "CHARACTER VARYING(9)", " NULL", " NULL", a);
        // Delimiter, escape, CR and LF are escaped; other control characters pass (CTRLCHARS).
        enc("delimiter and escape", "CHARACTER VARYING(9)", "a|b\\c", "a\\|b\\\\c", a);
        enc("CR and LF", "CHARACTER VARYING(9)", "l1\nl2\rx", "l1\\\nl2\\\rx", a);
        enc("tab and 0x01", "CHARACTER VARYING(9)", "t\tx\u0001", "t\tx\u0001", a);
        // LATIN9 for CHAR/VARCHAR, UTF-8 for NCHAR/NVARCHAR.
        enc("VARCHAR euro and e-acute as LATIN9", "CHARACTER VARYING(9)", "\u20ac\u00e9", "\u20ac\u00e9", LATIN9);
        enc("CHAR as LATIN9", "CHARACTER(5)", " \u00e9", " \u00e9", LATIN9);
        enc("NVARCHAR as UTF-8, non-BMP too", "NATIONAL CHARACTER VARYING(9)", "x\ud83d\ude00\u20ac", "x\ud83d\ude00\u20ac", StandardCharsets.UTF_8);
        // Numbers.
        enc("BIGINT max", "BIGINT", Long.MAX_VALUE, "9223372036854775807", a);
        enc("BIGINT min", "BIGINT", Long.MIN_VALUE, "-9223372036854775808", a);
        enc("INTEGER from Short", "INTEGER", (short) -5, "-5", a);
        enc("BYTEINT from Byte", "BYTEINT", (byte) -128, "-128", a);
        enc("BIGINT from BigInteger", "BIGINT", BigInteger.valueOf(42), "42", a);
        enc("NUMERIC negative, scale 3", "NUMERIC(12,3)", new BigDecimal("-12.345"), "-12.345", a);
        enc("NUMERIC smaller scale", "NUMERIC(12,3)", new BigDecimal("0.5"), "0.5", a);
        enc("NUMERIC exponent form written plain", "NUMERIC(12,3)", new BigDecimal("1E+3"), "1000", a);
        enc("NUMERIC trailing zeros past the scale", "NUMERIC(12,3)", new BigDecimal("1.50000"), "1.5", a);
        enc("NUMERIC from Long", "NUMERIC(20,0)", 123L, "123", a);
        enc("REAL from Float", "REAL", 3.4028235E38f, "3.4028235E38", a);
        enc("DOUBLE from Double", "DOUBLE PRECISION", 4.9E-324, "4.9E-324", a);
        enc("DOUBLE 0.1", "DOUBLE PRECISION", 0.1, "0.1", a);
        enc("DOUBLE from Float (same text as the loop)", "DOUBLE PRECISION", 0.1f, "0.1", a);
        // S3 (review of #278): an extreme Float gets its exact double, as the loop sends it (#268).
        enc("DOUBLE from Float.MAX_VALUE (same value as the loop)", "DOUBLE PRECISION", Float.MAX_VALUE, "3.4028234663852886E38", a);
        enc("DOUBLE from a denormal Float (same value as the loop)", "DOUBLE PRECISION", Float.MIN_VALUE, "1.401298464324817E-45", a);
        enc("DOUBLE negative zero", "DOUBLE PRECISION", -0.0, "-0.0", a);
        // Booleans, dates and times: the same text as the loop literal.
        enc("BOOLEAN true", "BOOLEAN", true, "T", a);
        enc("BOOLEAN false", "BOOLEAN", false, "F", a);
        enc("DATE", "DATE", Date.valueOf("2024-02-29"), "2024-02-29", a);
        enc("DATE year 1", "DATE", Date.valueOf("0001-01-01"), "0001-01-01", a);
        enc("TIME", "TIME", Time.valueOf("23:59:59"), "23:59:59", a);
        enc("TIMESTAMP micros", "TIMESTAMP", Timestamp.valueOf("2024-02-29 23:59:59.123456"), "2024-02-29 23:59:59.123456", a);
        enc("TIMESTAMP whole second", "TIMESTAMP", Timestamp.valueOf("2000-01-01 00:00:00"), "2000-01-01 00:00:00.0", a);
        // Two columns, two rows: '|' between fields, '\n' after each row.
        ExtBatch.Encoded e = ExtBatch.encode(List.of(c("INTEGER"), c("CHARACTER VARYING(5)")),
            List.of(new Object[]{1, "a"}, new Object[]{null, ""}));
        expect("two rows", e.data != null && new String(e.data, a).equals("1|a\nNULL|\n"), e.data == null ? e.reason : new String(e.data, a));
    }

    static void fallbacks() {
        loop("VARCHAR with a character outside LATIN9", "CHARACTER VARYING(9)", "\u0100");
        loop("VARCHAR with a non-BMP character", "CHARACTER VARYING(9)", "\ud83d\ude00");
        loop("NVARCHAR with a lone surrogate", "NATIONAL CHARACTER VARYING(9)", "a\uD800b");
        // NPS refuses text that is not NFC in both paths (live, 11.2 and 7.2); the loop gives its error.
        loop("NVARCHAR not in NFC (e + combining acute)", "NATIONAL CHARACTER VARYING(9)", "e\u0301");
        loop("NCHAR not in NFC", "NATIONAL CHARACTER(5)", "e\u0301");
        loop("NUMERIC that needs rounding", "NUMERIC(12,3)", new BigDecimal("1.2345"));
        loop("NUMERIC from Double", "NUMERIC(12,3)", 1.5);
        loop("NUMERIC from String", "NUMERIC(12,3)", "1.5");
        loop("INTEGER from String", "INTEGER", "5");
        loop("INTEGER from BigDecimal", "INTEGER", new BigDecimal("5"));
        loop("REAL from Double", "REAL", 0.1);
        loop("DOUBLE from Long", "DOUBLE PRECISION", 5L);
        loop("BOOLEAN from Integer", "BOOLEAN", 1);
        loop("BOOLEAN from String", "BOOLEAN", "true");
        loop("VARCHAR from Integer", "CHARACTER VARYING(9)", 5);
        loop("DATE from String", "DATE", "2024-01-01");
        loop("DATE from Timestamp", "DATE", Timestamp.valueOf("2024-01-01 00:00:00"));
        loop("DATE year 10000", "DATE", Date.valueOf(java.time.LocalDate.of(10000, 1, 1)));
        loop("TIMESTAMP with nanoseconds", "TIMESTAMP", Timestamp.valueOf("2024-01-01 00:00:00.123456789"));
        loop("TIMESTAMP year 10000", "TIMESTAMP", Timestamp.valueOf(java.time.LocalDateTime.of(10000, 1, 1, 0, 0)));
        loop("TIME from Timestamp", "TIME", Timestamp.valueOf("2024-01-01 00:00:00"));
        loop("a subclass of BigDecimal", "NUMERIC(12,3)", new BigDecimal("1") { });
        loop("the not-snapshotted marker", "INTEGER", ExtBatch.NOT_FAST);
        // One routed value routes the whole batch.
        ExtBatch.Encoded e = ExtBatch.encode(List.of(c("INTEGER")), List.of(new Object[]{1}, new Object[]{"2"}));
        expect("one routed value routes the batch, with a reason", e.data == null && e.reason.contains("row 2"), String.valueOf(e.reason));
    }

    static void sql() {
        ExtBatch.Shape s = ExtBatch.parse("insert into s.t (b, \"a\") values (?, ?)");
        String q = ExtBatch.loadSql(s, List.of(c("CHARACTER VARYING(5)"), c("NUMERIC(12,3)")), "swmem-00ff");
        expect("load SQL: target and columns as written, typed external columns, the options",
            q.equals("INSERT INTO s.t (b, \"a\") SELECT * FROM EXTERNAL 'swmem-00ff' (C1 CHARACTER VARYING(5), C2 NUMERIC(12,3))"
                + " USING (REMOTESOURCE 'odbc' DELIMITER '|' ESCAPECHAR '\\' NULLVALUE 'NULL' MAXERRORS 1 ENCODING 'internal'"
                + " BOOLSTYLE 'T_F' DATESTYLE 'YMD' DATEDELIM '-' TIMESTYLE '24HOUR' TIMEDELIM ':' CTRLCHARS true)"), q);
        String t1 = ExtBatch.token(), t2 = ExtBatch.token();
        expect("token: random, swmem- and 32 hex digits", t1.matches("swmem-[0-9a-f]{32}") && !t1.equals(t2), t1 + " " + t2);
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
