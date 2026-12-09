package biz.smartassociates.smartwire.jdbc;

import java.lang.reflect.Method;
import java.sql.DatabaseMetaData;
import java.sql.Types;
import java.util.Locale;

/**
 * #633: under a Turkish default locale, "i".toUpperCase() is "İ" and
 * "I".toLowerCase() is "ı". A case conversion with no Locale then broke
 * the match of type names, key rules and the sslVerify value.
 */
public class LocaleRoot633Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        Locale saved = Locale.getDefault();
        try {
            Locale.setDefault(new Locale("tr", "TR"));
            Method type = SmartWireDatabaseMetaData.class.getDeclaredMethod("jdbcTypeOf", String.class);
            type.setAccessible(true);
            eq("jdbcTypeOf(bigint)", type.invoke(null, "bigint"), Types.BIGINT);
            eq("jdbcTypeOf(time with time zone)", type.invoke(null, "time with time zone"), Types.TIME_WITH_TIMEZONE);
            eq("fixedSize(bigint)", SmartWireDatabaseMetaData.fixedSize("bigint"), "19");
            eq("fixedDigits(bigint)", SmartWireDatabaseMetaData.fixedDigits("bigint"), "0");
            eq("keyRule(restrict)", SmartWireDatabaseMetaData.keyRule("restrict"), DatabaseMetaData.importedKeyRestrict);
            Method ssl = SmartWireDriver.class.getDeclaredMethod("normaliseSslVerify", String.class);
            ssl.setAccessible(true);
            eq("sslVerify VERIFY-FULL", ssl.invoke(null, "VERIFY-FULL"), "full");
            eq("sslVerify VERIFY-CA", ssl.invoke(null, "VERIFY-CA"), "ca");
        } finally { Locale.setDefault(saved); }
        System.out.println("[OK] LocaleRoot633Test: " + checks + " checks");
    }

    static void eq(String label, Object got, Object want) {
        checks++;
        if (!want.equals(got)) throw new AssertionError(label + ": got " + got + ", want " + want);
    }
}
