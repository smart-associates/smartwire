package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;
import biz.smartassociates.smartwire.jdbc.proto.Wire;

import java.io.IOException;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Types;

/**
 * {@link java.sql.DatabaseMetaData} backed by the NPS system catalog views
 * ({@code _v_database}, {@code _v_schema}, {@code _v_table}, {@code _v_view},
 * {@code _v_relation_column}, {@code _v_relation_keydata}) — all verified
 * live on NPS 7.2 and 11.2. This is what lets DBeaver/DataGrip show the
 * database tree (catalogs → schemas → tables → columns) instead of just a
 * bare SQL console.
 *
 * <p>Identity mapping: JDBC "catalog" = Netezza DATABASE, JDBC "schema" =
 * Netezza SCHEMA (ADMIN by default). Unquoted identifiers fold to upper case
 * on NPS, so patterns are matched case-insensitively via UPPER().
 */
final class SmartWireDatabaseMetaData extends DefaultDatabaseMetaData {

    private final SmartWireConnection connection;
    private final WireConnection wire;

    SmartWireDatabaseMetaData(SmartWireConnection connection, WireConnection wire) {
        this.connection = connection;
        this.wire = wire;
    }

    // ---- identity ----------------------------------------------------------

    @Override public String getDatabaseProductName() { return "IBM Netezza (Smart Associates JDBC)"; }
    @Override public String getDatabaseProductVersion() throws SQLException {
        try { return wire.query("SELECT version()").rows.get(0)[0]; }
        catch (IOException e) { throw new SQLException(e.getMessage(), e); }
    }
    @Override public String getDriverName() { return "Smart Associates Netezza JDBC Driver"; }
    @Override public String getDriverVersion() { return "0.1.0"; }
    @Override public int getDriverMajorVersion() { return 0; }
    @Override public int getDriverMinorVersion() { return 1; }
    @Override public int getJDBCMajorVersion() { return 4; }
    @Override public int getJDBCMinorVersion() { return 2; }
    @Override public String getUserName() { return wire.user; }
    @Override public String getURL() { return "jdbc:smartwire://" + wire.host + "/" + wire.database; }
    @Override public Connection getConnection() { return connection; }

    // ---- SQL dialect facts (fixed properties of the NPS engine) ------------

    @Override public String getIdentifierQuoteString() { return "\""; }
    @Override public boolean supportsMixedCaseIdentifiers() { return false; }
    @Override public boolean storesUpperCaseIdentifiers() { return true; }  // unquoted fold to UPPER
    @Override public boolean supportsMixedCaseQuotedIdentifiers() { return true; }
    @Override public String getSearchStringEscape() { return "\\"; }
    @Override public String getCatalogTerm() { return "database"; }
    @Override public String getSchemaTerm() { return "schema"; }
    @Override public String getProcedureTerm() { return "procedure"; }
    @Override public boolean isCatalogAtStart() { return true; }
    @Override public String getCatalogSeparator() { return "."; }
    @Override public boolean supportsCatalogsInDataManipulation() { return true; }
    @Override public boolean supportsSchemasInDataManipulation() { return true; }
    @Override public boolean supportsSchemasInTableDefinitions() { return true; }
    @Override public boolean supportsCatalogsInTableDefinitions() { return true; }
    @Override public boolean supportsAlterTableWithAddColumn() { return true; }
    @Override public boolean supportsColumnAliasing() { return true; }
    @Override public boolean supportsTableCorrelationNames() { return true; }
    @Override public boolean supportsExpressionsInOrderBy() { return true; }
    @Override public boolean supportsOrderByUnrelated() { return true; }
    @Override public boolean supportsGroupBy() { return true; }
    @Override public boolean supportsGroupByUnrelated() { return true; }
    @Override public boolean supportsLikeEscapeClause() { return true; }
    @Override public boolean supportsOuterJoins() { return true; }
    @Override public boolean supportsFullOuterJoins() { return true; }
    @Override public boolean supportsLimitedOuterJoins() { return true; }
    @Override public boolean supportsSubqueriesInComparisons() { return true; }
    @Override public boolean supportsSubqueriesInExists() { return true; }
    @Override public boolean supportsSubqueriesInIns() { return true; }
    @Override public boolean supportsCorrelatedSubqueries() { return true; }
    @Override public boolean supportsUnion() { return true; }
    @Override public boolean supportsUnionAll() { return true; }
    @Override public boolean nullsAreSortedHigh() { return true; }
    @Override public boolean supportsNonNullableColumns() { return true; }
    @Override public boolean supportsMinimumSQLGrammar() { return true; }
    @Override public boolean supportsCoreSQLGrammar() { return true; }
    @Override public boolean supportsANSI92EntryLevelSQL() { return true; }
    @Override public boolean supportsTransactions() { return true; }
    @Override public boolean supportsResultSetType(int type) { return type == ResultSet.TYPE_FORWARD_ONLY; }
    @Override public boolean supportsResultSetConcurrency(int type, int c) {
        return type == ResultSet.TYPE_FORWARD_ONLY && c == ResultSet.CONCUR_READ_ONLY;
    }
    @Override public int getDefaultTransactionIsolation() { return Connection.TRANSACTION_READ_COMMITTED; }
    @Override public boolean supportsTransactionIsolationLevel(int level) {
        return level == Connection.TRANSACTION_READ_COMMITTED || level == Connection.TRANSACTION_SERIALIZABLE;
    }
    @Override public int getMaxColumnNameLength() { return 128; }
    @Override public int getMaxTableNameLength() { return 128; }
    @Override public int getMaxSchemaNameLength() { return 128; }
    @Override public int getMaxCatalogNameLength() { return 128; }
    @Override public boolean isReadOnly() { return false; }
    @Override public boolean nullPlusNonNullIsNull() { return true; }
    @Override public boolean usesLocalFiles() { return false; }
    @Override public boolean usesLocalFilePerTable() { return false; }
    @Override public boolean allProceduresAreCallable() { return false; }
    @Override public boolean allTablesAreSelectable() { return false; }

    // ---- catalogue reflection ----------------------------------------------

    /** Build a client-side result set (no server round trip). */
    private static ResultSet local(String[] cols, java.util.List<String[]> rows) {
        int[] oids = new int[cols.length];
        java.util.Arrays.fill(oids, Wire.OID_VARCHAR);
        WireConnection.Result r = new WireConnection.Result(cols, oids);
        r.rows.addAll(rows);
        return new SmartWireResultSet(null, r);
    }

    /** Run a catalog query and re-shape rows via the mapper. */
    private ResultSet mapped(String sql, String[] outCols,
                             java.util.function.Function<String[], String[]> mapper) throws SQLException {
        try {
            WireConnection.Result in = wire.query(sql);
            java.util.List<String[]> rows = new java.util.ArrayList<>();
            if (in != null) for (String[] r : in.rows) rows.add(mapper.apply(r));
            return local(outCols, rows);
        } catch (IOException e) {
            throw new SQLException("catalog query failed: " + e.getMessage(), e);
        }
    }

    /** SQL literal for a LIKE pattern (JDBC % patterns pass through). */
    private static String like(String col, String pattern) {
        if (pattern == null || pattern.isEmpty() || pattern.equals("%")) return "";
        return " AND UPPER(" + col + ") LIKE UPPER('" + pattern.replace("'", "''") + "')";
    }

    @Override
    public ResultSet getCatalogs() throws SQLException {
        return mapped("SELECT database FROM _v_database ORDER BY database",
            new String[]{"TABLE_CAT"}, r -> new String[]{r[0]});
    }

    @Override
    public ResultSet getSchemas() throws SQLException { return getSchemas(null, null); }

    @Override
    public ResultSet getSchemas(String catalog, String schemaPattern) throws SQLException {
        return mapped("SELECT schema FROM _v_schema WHERE 1=1" + like("schema", schemaPattern) + " ORDER BY schema",
            new String[]{"TABLE_SCHEM", "TABLE_CATALOG"},
            r -> new String[]{r[0], wire.database});
    }

    @Override
    public ResultSet getTableTypes() throws SQLException {
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        rows.add(new String[]{"TABLE"}); rows.add(new String[]{"VIEW"});
        return local(new String[]{"TABLE_TYPE"}, rows);
    }

    @Override
    public ResultSet getTables(String catalog, String schemaPattern, String tableNamePattern,
                               String[] types) throws SQLException {
        boolean wantTables = true, wantViews = true;
        if (types != null && types.length > 0) {
            wantTables = false; wantViews = false;
            for (String t : types) {
                if ("TABLE".equalsIgnoreCase(t)) wantTables = true;
                if ("VIEW".equalsIgnoreCase(t)) wantViews = true;
            }
        }
        String[] cols = {"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","TABLE_TYPE","REMARKS"};
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        try {
            if (wantTables) {
                WireConnection.Result r = wire.query(
                    "SELECT database, schema, tablename FROM _v_table WHERE objtype='TABLE'"
                    + like("schema", schemaPattern) + like("tablename", tableNamePattern)
                    + " ORDER BY tablename");
                for (String[] row : r.rows) rows.add(new String[]{row[0], row[1], row[2], "TABLE", null});
            }
            if (wantViews) {
                WireConnection.Result r = wire.query(
                    "SELECT database, schema, viewname FROM _v_view WHERE 1=1"
                    + like("schema", schemaPattern) + like("viewname", tableNamePattern)
                    + " ORDER BY viewname");
                for (String[] row : r.rows) rows.add(new String[]{row[0], row[1], row[2], "VIEW", null});
            }
        } catch (IOException e) {
            throw new SQLException("getTables failed: " + e.getMessage(), e);
        }
        return local(cols, rows);
    }

    @Override
    public ResultSet getColumns(String catalog, String schemaPattern, String tableNamePattern,
                                String columnNamePattern) throws SQLException {
        String[] cols = {"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","COLUMN_NAME","DATA_TYPE","TYPE_NAME",
            "COLUMN_SIZE","BUFFER_LENGTH","DECIMAL_DIGITS","NUM_PREC_RADIX","NULLABLE","REMARKS",
            "COLUMN_DEF","SQL_DATA_TYPE","SQL_DATETIME_SUB","CHAR_OCTET_LENGTH","ORDINAL_POSITION",
            "IS_NULLABLE","SCOPE_CATALOG","SCOPE_SCHEMA","SCOPE_TABLE","SOURCE_DATA_TYPE",
            "IS_AUTOINCREMENT","IS_GENERATEDCOLUMN"};
        return mapped(
            "SELECT name, attname, format_type, attnum, attnotnull, schema, database"
            + " FROM _v_relation_column WHERE 1=1"
            + like("schema", schemaPattern) + like("name", tableNamePattern) + like("attname", columnNamePattern)
            + " ORDER BY name, attnum",
            cols,
            r -> {
                String fmt = r[2];                       // e.g. "CHARACTER VARYING(20)", "NUMERIC(12,3)"
                int jdbc = jdbcTypeOf(fmt);
                String size = sizeOf(fmt), digits = digitsOf(fmt);
                boolean notNull = "t".equalsIgnoreCase(r[4]);
                return new String[]{ r[6], r[5], r[0], r[1],
                    String.valueOf(jdbc), fmt, size, null, digits, "10",
                    String.valueOf(notNull ? columnNoNulls : columnNullable), null,
                    null, null, null, size, r[3],
                    notNull ? "NO" : "YES", null, null, null, null, "NO", "NO" };
            });
    }

    /** Map a catalog FORMAT_TYPE string to a {@link Types} constant. */
    private static int jdbcTypeOf(String fmt) {
        String f = fmt.toUpperCase();
        if (f.startsWith("CHARACTER VARYING")) return Types.VARCHAR;
        if (f.startsWith("NATIONAL CHARACTER VARYING")) return Types.NVARCHAR;
        if (f.startsWith("NATIONAL CHARACTER")) return Types.NCHAR;
        if (f.startsWith("CHARACTER")) return Types.CHAR;
        if (f.startsWith("NUMERIC")) return Types.NUMERIC;
        if (f.equals("BYTEINT")) return Types.TINYINT;
        if (f.equals("SMALLINT")) return Types.SMALLINT;
        if (f.equals("INTEGER") || f.equals("OID")) return Types.INTEGER;
        if (f.equals("BIGINT")) return Types.BIGINT;
        if (f.equals("REAL")) return Types.REAL;
        if (f.startsWith("DOUBLE")) return Types.DOUBLE;
        if (f.equals("BOOLEAN")) return Types.BOOLEAN;
        if (f.equals("DATE")) return Types.DATE;
        if (f.startsWith("TIME WITH")) return Types.TIME_WITH_TIMEZONE;
        if (f.startsWith("TIME")) return Types.TIME;
        if (f.startsWith("TIMESTAMP")) return Types.TIMESTAMP;
        if (f.startsWith("INTERVAL")) return Types.OTHER;
        if (f.startsWith("ST_GEOMETRY") || f.startsWith("VARBINARY") || f.startsWith("BINARY")) return Types.VARBINARY;
        return Types.OTHER;
    }
    /** "(p[,s])" size component of a FORMAT_TYPE, or null. */
    private static String sizeOf(String fmt) {
        int a = fmt.indexOf('('), b = fmt.indexOf(',', a), c = fmt.indexOf(')', a);
        if (a < 0 || c < 0) return null;
        return fmt.substring(a + 1, b > 0 && b < c ? b : c).trim();
    }
    private static String digitsOf(String fmt) {
        int a = fmt.indexOf('('), b = fmt.indexOf(',', a), c = fmt.indexOf(')', a);
        if (a < 0 || b < 0 || c < 0 || b > c) return null;
        return fmt.substring(b + 1, c).trim();
    }

    @Override
    public ResultSet getPrimaryKeys(String catalog, String schema, String table) throws SQLException {
        // Netezza PKs are informational (not enforced) but tools still show
        // them. contype 'p' = primary key in _v_relation_keydata.
        String[] cols = {"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","COLUMN_NAME","KEY_SEQ","PK_NAME"};
        return mapped(
            "SELECT relation, attname, conseq, constraintname FROM _v_relation_keydata"
            + " WHERE contype='p'" + (table != null ? " AND UPPER(relation)=UPPER('" + table.replace("'","''") + "')" : "")
            + " ORDER BY conseq",
            cols,
            r -> new String[]{ null, schema, r[0], r[1], r[2] == null ? "1" : r[2], r[3] });
    }

    // Referential metadata NPS doesn't enforce: return honest empties so
    // tools render "no foreign keys / indexes" instead of erroring.
    @Override public ResultSet getImportedKeys(String c, String s, String t) {
        return local(new String[]{"PKTABLE_CAT","PKTABLE_SCHEM","PKTABLE_NAME","PKCOLUMN_NAME",
            "FKTABLE_CAT","FKTABLE_SCHEM","FKTABLE_NAME","FKCOLUMN_NAME","KEY_SEQ","UPDATE_RULE",
            "DELETE_RULE","FK_NAME","PK_NAME","DEFERRABILITY"}, java.util.Collections.emptyList());
    }
    @Override public ResultSet getExportedKeys(String c, String s, String t) { return getImportedKeys(c, s, t); }
    @Override public ResultSet getIndexInfo(String c, String s, String t, boolean u, boolean a) {
        return local(new String[]{"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","NON_UNIQUE","INDEX_QUALIFIER",
            "INDEX_NAME","TYPE","ORDINAL_POSITION","COLUMN_NAME","ASC_OR_DESC","CARDINALITY","PAGES",
            "FILTER_CONDITION"}, java.util.Collections.emptyList());
    }
    @Override public ResultSet getProcedures(String c, String s, String p) {
        return local(new String[]{"PROCEDURE_CAT","PROCEDURE_SCHEM","PROCEDURE_NAME","R1","R2","R3",
            "REMARKS","PROCEDURE_TYPE","SPECIFIC_NAME"}, java.util.Collections.emptyList());
    }
    @Override public ResultSet getUDTs(String c, String s, String t, int[] types) {
        return local(new String[]{"TYPE_CAT","TYPE_SCHEM","TYPE_NAME","CLASS_NAME","DATA_TYPE",
            "REMARKS","BASE_TYPE"}, java.util.Collections.emptyList());
    }

    @Override
    public ResultSet getTypeInfo() throws SQLException {
        // One row per NPS SQL type: name, JDBC type, precision, nullable etc.
        String[] cols = {"TYPE_NAME","DATA_TYPE","PRECISION","LITERAL_PREFIX","LITERAL_SUFFIX",
            "CREATE_PARAMS","NULLABLE","CASE_SENSITIVE","SEARCHABLE","UNSIGNED_ATTRIBUTE",
            "FIXED_PREC_SCALE","AUTO_INCREMENT","LOCAL_TYPE_NAME","MINIMUM_SCALE","MAXIMUM_SCALE",
            "SQL_DATA_TYPE","SQL_DATETIME_SUB","NUM_PREC_RADIX"};
        Object[][] types = {
            {"BOOLEAN",Types.BOOLEAN,1},{"BYTEINT",Types.TINYINT,3},{"SMALLINT",Types.SMALLINT,5},
            {"INTEGER",Types.INTEGER,10},{"BIGINT",Types.BIGINT,19},{"REAL",Types.REAL,7},
            {"DOUBLE PRECISION",Types.DOUBLE,15},{"NUMERIC",Types.NUMERIC,38},
            {"CHARACTER",Types.CHAR,64000},{"CHARACTER VARYING",Types.VARCHAR,64000},
            {"NATIONAL CHARACTER",Types.NCHAR,16000},{"NATIONAL CHARACTER VARYING",Types.NVARCHAR,16000},
            {"DATE",Types.DATE,10},{"TIME",Types.TIME,8},{"TIMESTAMP",Types.TIMESTAMP,26},
        };
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        for (Object[] t : types) {
            boolean text = ((Integer)t[1]) == Types.CHAR || ((Integer)t[1]) == Types.VARCHAR
                        || ((Integer)t[1]) == Types.NCHAR || ((Integer)t[1]) == Types.NVARCHAR;
            rows.add(new String[]{ (String)t[0], String.valueOf(t[1]), String.valueOf(t[2]),
                text ? "'" : null, text ? "'" : null, null,
                String.valueOf(typeNullable), String.valueOf(text), String.valueOf(typeSearchable),
                "false", "false", "false", (String)t[0], "0", "0", null, null, "10" });
        }
        return local(cols, rows);
    }
}
