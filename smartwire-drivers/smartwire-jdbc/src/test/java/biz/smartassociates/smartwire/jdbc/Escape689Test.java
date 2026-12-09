package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;

/**
 * #689: DatabaseMetaData listed RAND and LOCATE, but {fn RAND(1)} and the
 * 3-argument {fn LOCATE} threw 42601. TIMESTAMPADD, TIMESTAMPDIFF and
 * CONVERT went to the server untranslated (SQL_TSI_DAY read as a column).
 * The expected forms ran live on NPS 7.2 and 11.2.
 */
public class Escape689Test {
    static int checks;
    static void eq(String sql, String want) throws SQLException {
        String got = Escapes.translate(sql);
        if (!got.equals(want)) throw new AssertionError(sql + "\n got  " + got + "\n want " + want);
        checks++;
    }
    static void refused(String sql) {
        try { Escapes.translate(sql); throw new AssertionError("not refused: " + sql); }
        catch (SQLException e) { if (!"42601".equals(e.getSQLState())) throw new AssertionError(sql + " state " + e.getSQLState()); checks++; }
    }

    public static void main(String[] a) throws Exception {
        eq("SELECT {fn LOCATE('b', 'abcb', 3)}", "SELECT NVL(NULLIF(POSITION('b' IN SUBSTR('abcb', 3)), 0) + (3) - 1, 0)");
        eq("SELECT {fn LOCATE(?, ?, 3)}", "SELECT NVL(NULLIF(POSITION(? IN SUBSTR(?, 3)), 0) + (3) - 1, 0)");
        refused("SELECT {fn LOCATE(?, ?, ?)}");   // the start argument repeats: a marker there would shift
        eq("SELECT {fn TIMESTAMPADD(SQL_TSI_DAY, 1, {ts '2020-01-01 00:00:00'})}",
           "SELECT (TIMESTAMP '2020-01-01 00:00:00' + (1) * INTERVAL '1 DAY')");
        eq("SELECT {fn TIMESTAMPADD(SQL_TSI_QUARTER, ?, ?)}", "SELECT (? + (?) * INTERVAL '3 MONTH')");
        eq("SELECT {fn TIMESTAMPDIFF(SQL_TSI_DAY, a, b)}", "SELECT CAST(-(EXTRACT(EPOCH FROM a) - EXTRACT(EPOCH FROM b)) / 86400 AS BIGINT)");
        eq("SELECT {fn TIMESTAMPDIFF(sql_tsi_month, a, b)}", "SELECT CAST(TRUNC(-MONTHS_BETWEEN(a, b)) AS BIGINT)");
        eq("SELECT {fn TIMESTAMPDIFF(SQL_TSI_YEAR, a, b)}", "SELECT CAST(TRUNC(-MONTHS_BETWEEN(a, b) / 12) AS BIGINT)");
        refused("SELECT {fn TIMESTAMPADD(SQL_TSI_FRAC_SECOND, 1, a)}");
        refused("SELECT {fn TIMESTAMPDIFF(SQL_TSI_DAY, a)}");
        eq("SELECT {fn CONVERT('12', SQL_INTEGER)}", "SELECT CAST('12' AS INTEGER)");
        eq("SELECT {fn CONVERT(?, SQL_DOUBLE)}", "SELECT CAST(? AS DOUBLE PRECISION)");
        refused("SELECT {fn CONVERT('12', SQL_BLOB)}");
        refused("SELECT {fn RAND(1)}");
        eq("SELECT {fn RAND()}", "SELECT RANDOM()");
        DefaultDatabaseMetaData md = new SmartWireDatabaseMetaData(null, null);
        String num = "," + md.getNumericFunctions() + ",", td = "," + md.getTimeDateFunctions() + ",";
        if (num.contains(",RAND,")) throw new AssertionError("RAND must not be listed: " + num); checks++;
        if (!td.contains(",TIMESTAMPADD,") || !td.contains(",TIMESTAMPDIFF,")) throw new AssertionError("TIMESTAMPADD/DIFF must be listed: " + td); checks++;
        if (!("," + md.getStringFunctions() + ",").contains(",LOCATE,")) throw new AssertionError("LOCATE stays listed"); checks++;
        System.out.println("[OK] Escape689Test: " + checks + " checks passed");
    }
}
