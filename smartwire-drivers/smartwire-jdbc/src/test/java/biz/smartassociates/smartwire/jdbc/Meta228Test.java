package biz.smartassociates.smartwire.jdbc;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.sql.DatabaseMetaData;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Types;

/**
 * Offline checks for #228 (DatabaseMetaData) against scripted catalog
 * answers. The rows copy what NPS 11.2 returned on 2026-12-08 for
 * _v_relation_column and _v_relation_keydata (a two-column foreign key with
 * ON DELETE CASCADE). The live proof is Meta228E2E.
 */
public class Meta228Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        columns();
        foreignKeys();
        versions();
        System.out.println("Meta228Test: " + checks + " checks passed");
    }

    /** A catalog answer: the column names, then rows of text values. */
    static FakeWire answer(FakeWire f, String[] cols, String[]... rows) throws Exception {
        f.T(cols);
        for (String[] r : rows) f.D(r);
        return f.C("SELECT").Z();
    }

    static void columns() throws Exception {
        FakeWire f = new FakeWire();
        String[] cols = {"NAME", "ATTNAME", "FORMAT_TYPE", "ATTNUM", "ATTNOTNULL", "SCHEMA", "DATABASE", "DESCRIPTION", "COLDEFAULT"};
        // #504: getColumns also reads DESCRIPTION and COLDEFAULT, so the fake catalog answers with 9 columns.
        String[][] rows = {
            {"T", "ID", "INTEGER", "1", "t", "ADMIN", "TEST", null, null},
            {"T", "NM", "CHARACTER VARYING(20)", "2", "f", "ADMIN", "TEST", null, null},
            {"T", "AMT", "NUMERIC(10,2)", "3", "f", "ADMIN", "TEST", null, null},
            {"T", "D", "DATE", "4", "f", "ADMIN", "TEST", null, null},
            {"T", "TS", "TIMESTAMP", "5", "f", "ADMIN", "TEST", null, null},
            {"T", "TM", "TIME", "6", "f", "ADMIN", "TEST", null, null},
            {"T", "TZ", "TIME WITH TIME ZONE", "7", "f", "ADMIN", "TEST", null, null},
            {"T", "B1", "BYTEINT", "8", "f", "ADMIN", "TEST", null, null},
            {"T", "I8", "BIGINT", "9", "f", "ADMIN", "TEST", null, null},
            {"T", "F", "REAL", "10", "f", "ADMIN", "TEST", null, null},
            {"T", "DD", "DOUBLE PRECISION", "11", "f", "ADMIN", "TEST", null, null},
            {"T", "BO", "BOOLEAN", "12", "f", "ADMIN", "TEST", null, null},
        };
        answer(f, cols, rows);
        DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
        // {name, DATA_TYPE, COLUMN_SIZE, DECIMAL_DIGITS}
        Object[][] want = {
            {"ID", Types.INTEGER, "10", "0"}, {"NM", Types.VARCHAR, "20", null}, {"AMT", Types.NUMERIC, "10", "2"},
            {"D", Types.DATE, "10", null}, {"TS", Types.TIMESTAMP, "26", "6"}, {"TM", Types.TIME, "15", "6"},
            {"TZ", Types.TIME_WITH_TIMEZONE, "21", "6"}, {"B1", Types.TINYINT, "3", "0"}, {"I8", Types.BIGINT, "19", "0"},
            {"F", Types.REAL, "7", null}, {"DD", Types.DOUBLE, "15", null}, {"BO", Types.BOOLEAN, "1", null},
        };
        try (ResultSet rs = md.getColumns("TEST", null, "T", null)) {
            for (Object[] w : want) {
                expect("getColumns has a row for " + w[0], rs.next());
                expect(w[0] + ": COLUMN_NAME", w[0].equals(rs.getString("COLUMN_NAME")), rs.getString("COLUMN_NAME"));
                expect(w[0] + ": DATA_TYPE " + w[1], rs.getInt("DATA_TYPE") == (Integer) w[1], rs.getString("DATA_TYPE"));
                expect(w[0] + ": COLUMN_SIZE " + w[2], String.valueOf(w[2]).equals(rs.getString("COLUMN_SIZE")), rs.getString("COLUMN_SIZE"));
                expect(w[0] + ": DECIMAL_DIGITS " + w[3], String.valueOf(w[3]).equals(String.valueOf(rs.getString("DECIMAL_DIGITS"))), rs.getString("DECIMAL_DIGITS"));
            }
            expect("getColumns: no more rows", !rs.next());
        }
    }

    static final String[] KEY_COLS = {"DATABASE", "SCHEMA", "RELATION", "CONSTRAINTNAME", "CONSEQ", "ATTNAME",
        "PKDATABASE", "PKSCHEMA", "PKRELATION", "PKATTNAME", "UPDT_TYPE", "DEL_TYPE", "DEFERRABLE", "DEFERRED", "REFCONSTRNAME"};
    static final String[][] KEY_ROWS = {
        {"TEST", "ADMIN", "C", "C_T_FK", "1", "ID", "TEST", "ADMIN", "T", "ID", "NO ACTION", "CASCADE", "NOT DEFERRABLE", "INITIALLY IMMEDIATE", "T_PK"},
        {"TEST", "ADMIN", "C", "C_T_FK", "2", "K2", "TEST", "ADMIN", "T", "K2", "NO ACTION", "CASCADE", "NOT DEFERRABLE", "INITIALLY IMMEDIATE", "T_PK"},
    };

    static void foreignKeys() throws Exception {
        for (String call : new String[]{"imported", "exported", "cross"}) {
            FakeWire f = answer(new FakeWire(), KEY_COLS, KEY_ROWS);
            DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
            ResultSet rs = call.equals("imported") ? md.getImportedKeys("TEST", null, "C")
                : call.equals("exported") ? md.getExportedKeys("TEST", null, "T")
                : md.getCrossReference("TEST", null, "T", "TEST", null, "C");
            String sent = f.queries().get(0);
            expect(call + ": reads foreign keys (contype 'f') from _v_relation_keydata",
                sent.contains("_v_relation_keydata") && sent.contains("contype='f'"), sent);
            expect(call + ": filters on the right table",
                call.equals("imported") ? sent.contains("relation='C'")
                : call.equals("exported") ? sent.contains("pkrelation='T'")
                : sent.contains("relation='C'") && sent.contains("pkrelation='T'"), sent);
            for (int i = 0; i < 2; i++) {
                expect(call + ": row " + (i + 1), rs.next());
                String[] k = KEY_ROWS[i];
                expect(call + " row " + (i + 1) + ": PK table and column",
                    "TEST".equals(rs.getString("PKTABLE_CAT")) && "ADMIN".equals(rs.getString("PKTABLE_SCHEM"))
                    && "T".equals(rs.getString("PKTABLE_NAME")) && k[9].equals(rs.getString("PKCOLUMN_NAME")), rs.getString("PKCOLUMN_NAME"));
                expect(call + " row " + (i + 1) + ": FK table and column",
                    "TEST".equals(rs.getString("FKTABLE_CAT")) && "ADMIN".equals(rs.getString("FKTABLE_SCHEM"))
                    && "C".equals(rs.getString("FKTABLE_NAME")) && k[5].equals(rs.getString("FKCOLUMN_NAME")), rs.getString("FKCOLUMN_NAME"));
                expect(call + " row " + (i + 1) + ": KEY_SEQ", rs.getInt("KEY_SEQ") == i + 1, rs.getString("KEY_SEQ"));
                expect(call + " row " + (i + 1) + ": UPDATE_RULE NO ACTION", rs.getInt("UPDATE_RULE") == DatabaseMetaData.importedKeyNoAction, rs.getString("UPDATE_RULE"));
                expect(call + " row " + (i + 1) + ": DELETE_RULE CASCADE", rs.getInt("DELETE_RULE") == DatabaseMetaData.importedKeyCascade, rs.getString("DELETE_RULE"));
                expect(call + " row " + (i + 1) + ": FK_NAME and PK_NAME", "C_T_FK".equals(rs.getString("FK_NAME")) && "T_PK".equals(rs.getString("PK_NAME")), rs.getString("PK_NAME"));
                expect(call + " row " + (i + 1) + ": DEFERRABILITY not deferrable", rs.getInt("DEFERRABILITY") == DatabaseMetaData.importedKeyNotDeferrable, rs.getString("DEFERRABILITY"));
            }
            expect(call + ": no more rows", !rs.next());
        }
        expect("rule SET NULL", SmartWireDatabaseMetaData.keyRule("SET NULL") == DatabaseMetaData.importedKeySetNull);
        expect("rule RESTRICT", SmartWireDatabaseMetaData.keyRule("RESTRICT") == DatabaseMetaData.importedKeyRestrict);
        expect("rule SET DEFAULT", SmartWireDatabaseMetaData.keyRule("SET DEFAULT") == DatabaseMetaData.importedKeySetDefault);
        expect("deferrable, initially deferred",
            SmartWireDatabaseMetaData.deferrability("DEFERRABLE", "INITIALLY DEFERRED") == DatabaseMetaData.importedKeyInitiallyDeferred);
        expect("deferrable, initially immediate",
            SmartWireDatabaseMetaData.deferrability("DEFERRABLE", "INITIALLY IMMEDIATE") == DatabaseMetaData.importedKeyInitiallyImmediate);
    }

    static void versions() throws Exception {
        for (String[] v : new String[][]{{"Release 11.2.1.10 [Build 300]", "11", "2"}, {"Release 7.2.1.11-P2 [Build 7]", "7", "2"}}) {
            FakeWire f = answer(new FakeWire(), new String[]{"VERSION"}, new String[]{v[0]});
            DatabaseMetaData md = new SmartWireDatabaseMetaData(f.connection(), null);
            expect(v[0] + ": major " + v[1], md.getDatabaseMajorVersion() == Integer.parseInt(v[1]));
            f = answer(new FakeWire(), new String[]{"VERSION"}, new String[]{v[0]});
            md = new SmartWireDatabaseMetaData(f.connection(), null);
            expect(v[0] + ": minor " + v[2], md.getDatabaseMinorVersion() == Integer.parseInt(v[2]));
        }
        // A version text with no release number is an error, never 0.
        FakeWire f = answer(new FakeWire(), new String[]{"VERSION"}, new String[]{"unknown"});
        try { new SmartWireDatabaseMetaData(f.connection(), null).getDatabaseMajorVersion(); expect("unparsable version throws", false); }
        catch (SQLException e) { expect("unparsable version throws", true); }

        // The driver version is the pom version (the jar version), not a fixed text.
        Path pom = Paths.get(Meta228Test.class.getProtectionDomain().getCodeSource().getLocation().toURI())
            .getParent().getParent().resolve("pom.xml");
        String text = new String(Files.readAllBytes(pom), StandardCharsets.UTF_8);
        int a = text.indexOf("<version>", text.indexOf("</artifactId>")) + 9;
        String pomVersion = text.substring(a, text.indexOf("</version>", a)).trim();
        DatabaseMetaData md = new SmartWireDatabaseMetaData(new FakeWire().connection(), null);
        expect("getDriverVersion is the pom version " + pomVersion, pomVersion.equals(md.getDriverVersion()), md.getDriverVersion());
        String[] p = pomVersion.split("[.-]");
        expect("getDriverMajorVersion", md.getDriverMajorVersion() == Integer.parseInt(p[0]), String.valueOf(md.getDriverMajorVersion()));
        expect("getDriverMinorVersion", md.getDriverMinorVersion() == Integer.parseInt(p[1]), String.valueOf(md.getDriverMinorVersion()));
        // N6 (review of #278): the pom version equals the jdbc version of packaging/manifest.yaml.
        Path manifest = pom.getParent().getParent().getParent().resolve("packaging").resolve("manifest.yaml");
        String mf = new String(Files.readAllBytes(manifest), StandardCharsets.UTF_8);
        java.util.regex.Matcher mm = java.util.regex.Pattern.compile("(?m)^  jdbc:\\s*\\n(?:    .*\\n)*?    version:\\s*\"([^\"]+)\"").matcher(mf);
        expect("packaging/manifest.yaml has a jdbc version", mm.find(), "none");
        expect("the pom version " + pomVersion + " equals the manifest jdbc version " + mm.group(1), pomVersion.equals(mm.group(1)), mm.group(1));
        SmartWireDriver d = new SmartWireDriver();
        expect("Driver.getMajorVersion", d.getMajorVersion() == Integer.parseInt(p[0]), String.valueOf(d.getMajorVersion()));
        expect("Driver.getMinorVersion", d.getMinorVersion() == Integer.parseInt(p[1]), String.valueOf(d.getMinorVersion()));
    }

    static void expect(String what, boolean ok) { expect(what, ok, ""); }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("[FAIL] " + what + " (got " + got + ")"); System.exit(1); }
        System.out.println("[ok] " + what);
    }
}
