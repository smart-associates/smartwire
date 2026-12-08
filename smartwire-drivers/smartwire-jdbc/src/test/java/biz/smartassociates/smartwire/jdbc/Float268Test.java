package biz.smartassociates.smartwire.jdbc;

import java.math.BigDecimal;
import java.sql.SQLException;

/**
 * Offline checks for #268: the SQL text of float4, float8 and NUMERIC binds.
 *
 * Measured on NPS 11.2 (2026-12-08): a bare numeric constant with more than
 * 38 digits in its plain form fails with "make_const: numeric value out of
 * range" (1.2345678901234567E-30, Double.MAX_VALUE), and the shortest text
 * of Float.MAX_VALUE (3.4028235E38) is above FLT_MAX, so float4 input says
 * "overflow". CAST('<text>' AS DOUBLE PRECISION) stores every double exactly,
 * and the exact double of a float converts to REAL exactly. The live proof
 * is Float268E2E.
 */
public class Float268Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // A value that fits a numeric constant keeps the bare form (the #46 leading blank too).
        lit("ordinary double (#358: always the cast)", 12.5d, " CAST('12.5' AS DOUBLE PRECISION)");
        lit("ordinary float", 0.1f, " 0.1");
        lit("negative float", -123.456f, " -123.456");
        lit("float 1E-10", 1e-10f, " 1.0E-10");
        lit("double 1/3", 1.0 / 3.0, " CAST('0.3333333333333333' AS DOUBLE PRECISION)");
        lit("double with 38 plain digits (17 significant, scale 38)", 1.2345678901234567E-22, " CAST('" + 1.2345678901234567E-22 + "' AS DOUBLE PRECISION)");
        lit("double with 38 integer digits", 1.2345678901234567E37, " CAST('" + 1.2345678901234567E37 + "' AS DOUBLE PRECISION)");
        lit("zero", 0.0d, " CAST('0.0' AS DOUBLE PRECISION)");

        // Past 38 plain digits: a cast of the exact text to DOUBLE PRECISION.
        lit("Double.MAX_VALUE", Double.MAX_VALUE, " CAST('1.7976931348623157E308' AS DOUBLE PRECISION)");
        lit("-Double.MAX_VALUE", -Double.MAX_VALUE, " CAST('-1.7976931348623157E308' AS DOUBLE PRECISION)");
        lit("Double.MIN_VALUE", Double.MIN_VALUE, " CAST('4.9E-324' AS DOUBLE PRECISION)");
        lit("-Double.MIN_NORMAL", -2.2250738585072014E-308, " CAST('-2.2250738585072014E-308' AS DOUBLE PRECISION)");
        lit("double 1.2345678901234567E-30", 1.2345678901234567E-30, " CAST('" + 1.2345678901234567E-30 + "' AS DOUBLE PRECISION)");
        lit("double 1e-300", 1e-300, " CAST('1.0E-300' AS DOUBLE PRECISION)");

        // Float: the exact double of the float, so REAL gets the same bits back.
        lit("Float.MAX_VALUE", Float.MAX_VALUE, " CAST('3.4028234663852886E38' AS DOUBLE PRECISION)");
        lit("-Float.MAX_VALUE", -Float.MAX_VALUE, " CAST('-3.4028234663852886E38' AS DOUBLE PRECISION)");
        lit("Float.MIN_NORMAL", Float.MIN_NORMAL, " CAST('1.1754943508222875E-38' AS DOUBLE PRECISION)");
        // A REAL denormal: NPS refuses every SQL text form ("underflow"); a
        // DOUBLE PRECISION column takes the exact value.
        lit("Float.MIN_VALUE (denormal)", Float.MIN_VALUE, " CAST('1.401298464324817E-45' AS DOUBLE PRECISION)");
        lit("float 1.0E-38 (denormal with a short text)", 1.0E-38f, " CAST('" + (double) 1.0E-38f + "' AS DOUBLE PRECISION)");

        // Every rendered form gives back the same Java value.
        double[] ds = {Double.MAX_VALUE, Double.MIN_VALUE, 0.1, 1e-300, -2.2250738585072014E-308, 123456789.123456789, 1.0 / 3.0};
        for (double d : ds) check("double " + d + " round-trips from its text", Double.parseDouble(text(SmartWirePreparedStatement.literal(d))) == d);
        float[] fs = {Float.MAX_VALUE, Float.MIN_VALUE, Float.MIN_NORMAL, 0.1f, 16777217f, 1e-10f};
        for (float f : fs) check("float " + f + " round-trips from its text", (float) Double.parseDouble(text(SmartWirePreparedStatement.literal(f))) == f);

        // BigDecimal: measured, NPS reads the E form exactly as NUMERIC
        // (1.2345678901234567890123E-7 into NUMERIC(38,30) keeps every digit), so toString stays.
        lit("BigDecimal 1E+3", new BigDecimal("1E+3"), " 1E+3");
        lit("BigDecimal 1.50", new BigDecimal("1.50"), " 1.50");

        // The #46 guard: a value after a template '-' never forms "--".
        SmartWirePreparedStatement ps = new SmartWirePreparedStatement(null, null, "SELECT 100-?");
        ps.setDouble(1, -Double.MAX_VALUE);
        check("no '--' after a template '-'", !ps.render().contains("--"));

        // S3 (review of #278): the #184 fast path writes the same number text for a Float in DOUBLE PRECISION.
        check("fast-path text of Float.MAX_VALUE is its exact double",
            SmartWirePreparedStatement.floatNumberText(Float.MAX_VALUE).equals("3.4028234663852886E38"));
        check("fast-path text of 0.1f stays 0.1", SmartWirePreparedStatement.floatNumberText(0.1f).equals("0.1"));
        check("fast-path text of a denormal float is its exact double",
            SmartWirePreparedStatement.floatNumberText(Float.MIN_VALUE).equals("1.401298464324817E-45"));
        // N8: every rendered number starts with a blank.
        check("the cast form starts with a blank", SmartWirePreparedStatement.literal(Double.MAX_VALUE).startsWith(" CAST("));

        System.out.println("[OK] Float268Test: " + checks + " checks passed");
    }

    /** The number text inside a rendered literal. */
    static String text(String lit) {
        String t = lit.trim();
        return t.startsWith("CAST('") ? t.substring(6, t.indexOf('\'', 6)) : t;
    }

    static void lit(String what, Object v, String want) throws SQLException {
        String got = SmartWirePreparedStatement.literal(v);
        check(what + ": got [" + got + "], want [" + want + "]", got.equals(want));
    }

    static void check(String what, boolean ok) {
        checks++;
        if (!ok) { System.out.println("[FAIL] " + what); System.exit(1); }
        System.out.println("[ok] " + what);
    }
}
