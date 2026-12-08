package biz.smartassociates.smartwire.jdbc;

import java.sql.*;
import java.util.Objects;

/**
 * #506: ResultSetMetaData names the source table, its writability and the
 * nullability from the catalog, and uses the getColumns type names. Before
 * the fix every column had empty names, read-only, nullable unknown, and the
 * internal names INT4, BPCHAR, FLOAT8. Live proof: Meta506E2E.
 */
public class Meta506Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. SELECT * FROM a table: the catalog answer follows the query answer.
        FakeWire f = new FakeWire();
        f.P().T(new String[]{"ID", "V1", "R", "D", "C1", "IV"}, new int[]{23, 1043, 700, 701, 1042, 1186})
            .D("1", "a", "1.5", "2.5", "x    ", "1 day").C("SELECT").Z();
        f.P().T("ATTNAME", "ATTNOTNULL", "TYPE", "SCHEMA", "DATABASE")
            .D("ID", "t", "TABLE", "ADMIN", "SWTEST").D("V1", "f", "TABLE", "ADMIN", "SWTEST")
            .D("R", "f", "TABLE", "ADMIN", "SWTEST").D("D", "f", "TABLE", "ADMIN", "SWTEST")
            .D("C1", "f", "TABLE", "ADMIN", "SWTEST").D("IV", "f", "TABLE", "ADMIN", "SWTEST").C("SELECT").Z();
        try (Statement s = f.connection().createStatement(); ResultSet rs = s.executeQuery("SELECT * FROM SW506_T ORDER BY ID")) {
            ResultSetMetaData m = rs.getMetaData();
            eq("table", m.getTableName(1), "SW506_T");
            eq("schema", m.getSchemaName(1), "ADMIN");
            eq("catalog", m.getCatalogName(1), "SWTEST");
            eq("ID read-only", m.isReadOnly(1), false);
            eq("ID writable", m.isWritable(1), true);
            eq("ID nullable", m.isNullable(1), ResultSetMetaData.columnNoNulls);
            eq("V1 nullable", m.isNullable(2), ResultSetMetaData.columnNullable);
            eq("INT name", m.getColumnTypeName(1), "INTEGER");
            eq("VARCHAR name", m.getColumnTypeName(2), "CHARACTER VARYING");
            eq("REAL name", m.getColumnTypeName(3), "REAL");
            eq("REAL precision", m.getPrecision(3), 7);
            eq("DOUBLE name", m.getColumnTypeName(4), "DOUBLE PRECISION");
            eq("DOUBLE precision", m.getPrecision(4), 15);
            eq("CHAR name", m.getColumnTypeName(5), "CHARACTER");
            eq("INTERVAL size", m.getColumnDisplaySize(6) > 0, true);
        }
        String q = String.join("\n", f.queries());
        if (!q.contains("name='SW506_T'") || !q.contains("schema=CURRENT_SCHEMA")) throw new AssertionError(q);
        checks++;

        // 2. A text the driver cannot trust sends no catalog query and keeps "not known".
        String[] untrusted = {"SELECT ID + 1 FROM SW506_T", "SELECT a.ID FROM SW506_T a JOIN SW506_U b ON a.ID=b.ID",
            "SELECT ID FROM SW506_T, SW506_U", "SELECT DISTINCT ID FROM SW506_T", "SELECT ID FROM SW506_T GROUP BY ID",
            "SELECT ID FROM SW506_T UNION SELECT ID FROM SW506_U", "SELECT 1; SELECT ID FROM SW506_T",
            "SELECT ID FROM SW506_T -- c", "SELECT count(*) FROM SW506_T", "SELECT x.ID FROM SW506_T"};
        for (String u : untrusted) {
            if (ResultSource.parse(u) != null) throw new AssertionError("trusted: " + u);
            checks++;
        }
        FakeWire g = new FakeWire();
        g.P().T(new String[]{"ID"}, new int[]{23}).D("1").C("SELECT").Z();
        try (Statement s = g.connection().createStatement(); ResultSet rs = s.executeQuery("SELECT ID + 1 AS ID FROM SW506_T")) {
            ResultSetMetaData m = rs.getMetaData();
            eq("expression table", m.getTableName(1), "");
            eq("expression read-only", m.isReadOnly(1), true);
            eq("expression nullable", m.isNullable(1), ResultSetMetaData.columnNullableUnknown);
        }
        eq("no catalog query", g.queries().size(), 1);

        // 3. Parsed forms: qualified names, quoted names, a column list with an alias.
        ResultSource.Parsed p = ResultSource.parse("select t.id, \"v\" as w from swtest.admin.sw506_t t where id > 0");
        eq("3-part catalog", p.catalog, "SWTEST"); eq("3-part schema", p.schema, "ADMIN"); eq("3-part table", p.table, "SW506_T");
        eq("item 1", p.sourceCols[0], "ID"); eq("item 2", p.sourceCols[1], "v");
        p = ResultSource.parse("SELECT * FROM SWTEST..\"lower\" LIMIT 5");
        eq("db..t catalog", p.catalog, "SWTEST"); eq("db..t schema", p.schema, null); eq("db..t table", p.table, "lower");

        // 4. A view is read-only.
        FakeWire v = new FakeWire();
        v.P().T(new String[]{"ID"}, new int[]{23}).D("1").C("SELECT").Z();
        v.P().T("ATTNAME", "ATTNOTNULL", "TYPE", "SCHEMA", "DATABASE").D("ID", "f", "VIEW", "ADMIN", "SWTEST").C("SELECT").Z();
        try (Statement s = v.connection().createStatement(); ResultSet rs = s.executeQuery("SELECT ID FROM SW506_V")) {
            ResultSetMetaData m = rs.getMetaData();
            eq("view table", m.getTableName(1), "SW506_V");
            eq("view read-only", m.isReadOnly(1), true);
        }
        System.out.println("[OK] Meta506Test: " + checks + " checks");
    }

    static void eq(String l, Object got, Object want) {
        if (!Objects.equals(got, want)) throw new AssertionError(l + ": got " + got + ", want " + want);
        checks++;
    }
}
