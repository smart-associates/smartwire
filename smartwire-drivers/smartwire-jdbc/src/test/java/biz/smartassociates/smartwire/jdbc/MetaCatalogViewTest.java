package biz.smartassociates.smartwire.jdbc;

/**
 * Offline checks for #142: DatabaseMetaData reads the catalog views of the
 * database the caller names, not always those of the connected database.
 *
 * The live proof (getSchemas/getTables/getColumns on another database) is
 * MetaCatalogE2E; this pins the SQL form that the live run proved on NPS 7.2
 * and 11.2 ("DB"..view) and the quoting of the database name.
 */
public class MetaCatalogViewTest {

    public static void main(String[] args) {
        int checks = 0;
        // The guard: another database must not read the connected one's view.
        checks += expect("other database is prefixed",
            SmartWireDatabaseMetaData.catalogView("HISTDB", "SYSTEM", "_v_table"), "\"HISTDB\".._v_table");
        checks += expect("connected database uses the plain view",
            SmartWireDatabaseMetaData.catalogView("SYSTEM", "SYSTEM", "_v_schema"), "_v_schema");
        checks += expect("connected database matches without case (URL may be lower case)",
            SmartWireDatabaseMetaData.catalogView("SYSTEM", "system", "_v_view"), "_v_view");
        checks += expect("null catalog means the connected database",
            SmartWireDatabaseMetaData.catalogView(null, "SYSTEM", "_v_relation_column"), "_v_relation_column");
        checks += expect("empty catalog means the connected database",
            SmartWireDatabaseMetaData.catalogView("", "SYSTEM", "_v_relation_keydata"), "_v_relation_keydata");
        checks += expect("a quoted (lower-case) database name keeps its case",
            SmartWireDatabaseMetaData.catalogView("histdb", "SYSTEM", "_v_table"), "\"histdb\".._v_table");
        // A '"' in a name cannot leave the identifier and add SQL.
        checks += expect("a double quote in the name is doubled",
            SmartWireDatabaseMetaData.catalogView("A\"..x; DROP TABLE t; --", "SYSTEM", "_v_table"),
            "\"A\"\"..x; DROP TABLE t; --\".._v_table");
        System.out.println("MetaCatalogViewTest: " + checks + " checks passed");
    }

    private static int expect(String what, String got, String want) {
        if (!want.equals(got)) {
            System.out.println("[FAIL] " + what + ": got " + got + ", want " + want);
            System.exit(1);
        }
        System.out.println("[ok] " + what);
        return 1;
    }
}
