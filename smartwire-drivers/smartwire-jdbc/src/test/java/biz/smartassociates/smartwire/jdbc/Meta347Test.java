package biz.smartassociates.smartwire.jdbc;

import java.sql.DatabaseMetaData;
import java.sql.ResultSet;

/**
 * #347: DatabaseMetaData matches names as NPS stores them. Before the fix,
 * like() sent UPPER(col) LIKE UPPER('p') and getPrimaryKeys sent
 * UPPER(relation)=UPPER('t'), so "swj2_case" and SWJ2_CASE gave the rows of
 * both tables. The live proof is Meta347E2E.
 */
public class Meta347Test {
    static int checks;

    interface Call { ResultSet run(DatabaseMetaData md) throws Exception; }

    public static void main(String[] args) throws Exception {
        sql("getTables", md -> md.getTables("SWTEST", "ADMIN", "swj2_case", null),
            "tablename LIKE 'swj2_case'", "schema LIKE 'ADMIN'");
        sql("getColumns", md -> md.getColumns("SWTEST", "ADMIN", "swj2_case", "lower_%"),
            "name LIKE 'swj2_case'", "attname LIKE 'lower_%'");
        sql("getSchemas", md -> md.getSchemas("SWTEST", "admin"), "schema LIKE 'admin'");
        sql("getPrimaryKeys", md -> md.getPrimaryKeys("SWTEST", "ADMIN", "SWJ2_CASE"),
            "relation='SWJ2_CASE'", "schema='ADMIN'");
        sql("getImportedKeys", md -> md.getImportedKeys("SWTEST", "ADMIN", "swj2_case"),
            "relation='swj2_case'", "schema='ADMIN'");
        sql("getExportedKeys", md -> md.getExportedKeys("SWTEST", "ADMIN", "swj2_case"),
            "pkrelation='swj2_case'");
        sql("getProcedures", md -> md.getProcedures("SWTEST", null, "sw_p"), "procedure LIKE 'sw_p'");
        System.out.println("[OK] Meta347Test: " + checks + " checks passed");
    }

    static void sql(String label, Call c, String... want) throws Exception {
        FakeWire f = new FakeWire();
        for (int i = 0; i < 4; i++) f.T(new String[]{"A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O"}).C("SELECT").Z();
        DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
        try (ResultSet rs = c.run(md)) { /* rows not needed */ }
        String all = String.join("\n", f.queries());
        if (all.contains("UPPER(")) throw new AssertionError(label + ": name compared without case: " + all);
        checks++;
        for (String w : want) {
            if (!all.contains(w)) throw new AssertionError(label + ": want [" + w + "] in: " + all);
            checks++;
        }
    }
}
