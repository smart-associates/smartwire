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
 * on NPS. #347: names and patterns match the name as NPS stores it (with
 * case), as JDBC requires; a quoted lower-case "t" and T are two tables.
 *
 * <p>#142: the catalog argument selects the database whose catalog views are
 * read ({@code "DB".._v_table}, live-checked on 7.2 and 11.2). Before, every
 * call read the connected database, so a tool showed the connected
 * database's schemas and tables under every other database. A null catalog
 * means every database: the {@code _xdb} view when the user may read it,
 * else the same query on each database of {@code _v_database}.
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
        try { return connection.metaQuery("SELECT version()").rows.get(0)[0]; }
        catch (IOException e) { throw new SQLException(e.getMessage(), e); }
    }
    @Override public String getDriverName() { return "Smart Associates Netezza JDBC Driver"; }
    // #228: the pom version (it was the fixed text "0.1.0").
    @Override public String getDriverVersion() { return DriverVersion.VERSION; }
    @Override public int getDriverMajorVersion() { return DriverVersion.part(0); }
    @Override public int getDriverMinorVersion() { return DriverVersion.part(1); }

    /**
     * #228: the release numbers of version(), "Release 11.2.1.10 [Build 300]"
     * (NPS 11.2) or "Release 7.2.1.11-P2 [Build 7]" (NPS 7.2). A text with no
     * release number is an error: a 0 would read as a real version.
     */
    /** The release {major, minor} of the server, from one version() query. */
    private int[] release() throws SQLException {
        String v = getDatabaseProductVersion();
        java.util.regex.Matcher m = java.util.regex.Pattern.compile("Release\\s+(\\d+)\\.(\\d+)").matcher(String.valueOf(v));
        if (!m.find()) throw new SQLException("the server version text has no release number: " + v);
        return new int[]{Integer.parseInt(m.group(1)), Integer.parseInt(m.group(2))};
    }
    @Override public int getDatabaseMajorVersion() throws SQLException { return release()[0]; }
    @Override public int getDatabaseMinorVersion() throws SQLException { return release()[1]; }
    @Override public int getJDBCMajorVersion() { return DriverVersion.JDBC_MAJOR; }
    @Override public int getJDBCMinorVersion() { return DriverVersion.JDBC_MINOR; }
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
    // #137: CALL p(...), CALL SCHEMA.p(...) and CALL DB..p(...) run (live 7.2, 11.2).
    @Override public boolean supportsStoredProcedures() { return true; }
    @Override public boolean supportsSchemasInProcedureCalls() { return true; }
    @Override public boolean supportsCatalogsInProcedureCalls() { return true; }
    @Override public int getMaxProcedureNameLength() { return 128; }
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
    // #545: NPS sorts NULL low: first in ASC, last in DESC (live, 7.2 and 11.2).
    @Override public boolean nullsAreSortedHigh() { return false; }
    @Override public boolean nullsAreSortedLow() { return true; }
    @Override public boolean supportsNonNullableColumns() { return true; }
    @Override public boolean supportsMinimumSQLGrammar() { return true; }
    @Override public boolean supportsCoreSQLGrammar() { return true; }
    @Override public boolean supportsANSI92EntryLevelSQL() { return true; }
    @Override public boolean supportsTransactions() { return true; }
    @Override public boolean supportsResultSetType(int type) { return type == ResultSet.TYPE_FORWARD_ONLY; }
    @Override public boolean supportsResultSetConcurrency(int type, int c) {
        return type == ResultSet.TYPE_FORWARD_ONLY && c == ResultSet.CONCUR_READ_ONLY;
    }
    // #140: NPS runs every transaction as SERIALIZABLE (measured, NPS 11.2);
    // the driver accepts the lower levels as SERIALIZABLE, as JDBC allows.
    @Override public int getDefaultTransactionIsolation() { return Connection.TRANSACTION_SERIALIZABLE; }
    @Override public boolean supportsTransactionIsolationLevel(int level) {
        return level == Connection.TRANSACTION_SERIALIZABLE;
    }
    @Override public boolean supportsMultipleTransactions() { return true; }
    // DDL is transactional: CREATE TABLE inside BEGIN ... ROLLBACK leaves no table (NPS 11.2).
    @Override public boolean supportsDataDefinitionAndDataManipulationTransactions() { return true; }
    // #138: addBatch/executeBatch run the batch (Spring batchUpdate reads this flag).
    @Override public boolean supportsBatchUpdates() { return true; }
    // #150: a multi-statement text gives every result; getMoreResults(KEEP_CURRENT_RESULT) keeps one open.
    @Override public boolean supportsMultipleResultSets() { return true; }
    @Override public boolean supportsMultipleOpenResults() { return true; }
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

    /**
     * #545: the JDBC type of each metadata column that is not a String (the
     * javadoc of each DatabaseMetaData method). Before, every column was
     * VARCHAR, so (Integer) getObject("DATA_TYPE") threw ClassCastException.
     * A JDBC "short" column is int2: getObject gives Integer, as JDBC maps SMALLINT.
     */
    private static final java.util.Map<String, Integer> COLUMN_OIDS = new java.util.HashMap<>();
    static {
        for (String c : new String[]{"DATA_TYPE", "COLUMN_SIZE", "BUFFER_LENGTH", "DECIMAL_DIGITS", "NUM_PREC_RADIX",
                "NULLABLE", "SQL_DATA_TYPE", "SQL_DATETIME_SUB", "CHAR_OCTET_LENGTH", "ORDINAL_POSITION", "PRECISION",
                "LENGTH", "MAX_LEN"})
            COLUMN_OIDS.put(c, 23);
        for (String c : new String[]{"SOURCE_DATA_TYPE", "KEY_SEQ", "UPDATE_RULE", "DELETE_RULE", "DEFERRABILITY",
                "SEARCHABLE", "MINIMUM_SCALE", "MAXIMUM_SCALE", "TYPE", "SCOPE", "PSEUDO_COLUMN", "PROCEDURE_TYPE",
                "COLUMN_TYPE", "FUNCTION_TYPE", "SCALE", "RADIX"})
            COLUMN_OIDS.put(c, 21);
        for (String c : new String[]{"CARDINALITY", "PAGES"}) COLUMN_OIDS.put(c, 20);
        for (String c : new String[]{"CASE_SENSITIVE", "UNSIGNED_ATTRIBUTE", "FIXED_PREC_SCALE", "AUTO_INCREMENT", "NON_UNIQUE"})
            COLUMN_OIDS.put(c, 16);
    }

    /** Build a client-side result set (no server round trip). */
    private static ResultSet local(String[] cols, java.util.List<String[]> rows) {
        int[] oids = new int[cols.length];
        for (int i = 0; i < cols.length; i++) oids[i] = COLUMN_OIDS.getOrDefault(cols[i], Wire.OID_VARCHAR);
        WireConnection.Result r = new WireConnection.Result(cols, oids);
        r.rows.addAll(rows);
        return new SmartWireResultSet(null, r);
    }

    /** Run a catalog query and re-shape rows via the mapper. */
    private ResultSet mapped(String sql, String[] outCols,
                             java.util.function.Function<String[], String[]> mapper) throws SQLException {
        try {
            WireConnection.Result in = connection.metaQuery(sql);
            java.util.List<String[]> rows = new java.util.ArrayList<>();
            if (in != null) for (String[] r : in.rows) rows.add(mapper.apply(r));
            return local(outCols, rows);
        } catch (IOException e) {
            throw new SQLException("catalog query failed: " + e.getMessage(), e);
        }
    }

    /**
     * #142: the catalog view {@code view} of database {@code catalog}: the
     * plain view for the connected database (or a null/empty catalog), else
     * {@code "CATALOG"..view} with the name quoted as stored.
     */
    static String catalogView(String catalog, String connectedDb, String view) {
        if (catalog == null || catalog.isEmpty() || catalog.equalsIgnoreCase(connectedDb)) return view;
        return "\"" + catalog.replace("\"", "\"\"") + "\".." + view;
    }

    /** The connected database (a test connection has no wire client). */
    // #349: setCatalog runs SET CATALOG, so the unqualified catalog views are
    // those of the current catalog, not of the database of the login.
    private String connectedDb() { return connection.getCatalog(); }

    private String view(String catalog, String view) {
        return catalogView(catalog, connectedDb(), view);
    }

    /** Placeholder for the FROM view in a catalog query. */
    static final String FROM = "{FROM}";

    /**
     * #142: run a catalog query for one database, or for all when catalog is
     * null. All databases: first {@code view_xdb} (one query; an ordinary user
     * gets "Permission denied" on most _xdb views, live 7.2 and 11.2), then the
     * same query on {@code "DB"..view} for every database the user can see.
     * Both paths return the same rows; duplicate rows (the SYSTEM built-in
     * views that every database shows) are removed.
     */
    private WireConnection.Result catalogQuery(String catalog, String view, String sql) throws IOException, SQLException {
        return catalogQuery(catalog, view, sql, true);
    }

    /** {@code xdb} false: the view has no _xdb form (_v_procedure, live 7.2 and 11.2). */
    private WireConnection.Result catalogQuery(String catalog, String view, String sql, boolean xdb)
            throws IOException, SQLException {
        if (catalog != null) return connection.metaQuery(sql.replace(FROM, view(catalog, view)));
        // #140: the probe of an _xdb view runs once per connection, and never
        // inside a transaction: its expected "Permission denied" would abort
        // the caller's transaction. Inside one, an unknown view takes the
        // per-database path, which gives the same rows.
        Boolean readable = xdb ? connection.xdbReadable.get(view) : Boolean.FALSE;
        if (Boolean.TRUE.equals(readable)) return connection.metaQuery(sql.replace(FROM, view + "_xdb"));
        if (readable == null && !connection.inTransaction()) {
            try {
                WireConnection.Result r = connection.metaQuery(sql.replace(FROM, view + "_xdb"));
                connection.xdbReadable.put(view, Boolean.TRUE);
                return r;
            } catch (IOException e) {
                String m = String.valueOf(e.getMessage());
                // Remember only an answer about the view itself; a timeout or a
                // dropped socket says nothing about it, so the next call probes again.
                boolean answer = m.contains("Permission denied") || m.contains("does not exist");
                if (answer) connection.xdbReadable.put(view, Boolean.FALSE);
                java.util.logging.Level lvl = m.contains("Permission denied")
                    ? java.util.logging.Level.FINE : java.util.logging.Level.WARNING;
                SmartWireConnection.LOG.log(lvl, "DatabaseMetaData: " + view + "_xdb not readable ("
                    + m + "); reading " + view + " of each database for this connection");
            }
        }
        WireConnection.Result all = null;
        java.util.Set<java.util.List<String>> seen = new java.util.HashSet<>();
        for (String[] db : connection.metaQuery("SELECT database FROM _v_database ORDER BY database").rows) {
            WireConnection.Result r = connection.metaQuery(sql.replace(FROM, catalogView(db[0], connectedDb(), view)));
            if (all == null) all = new WireConnection.Result(r.colNames, r.oids);
            for (String[] row : r.rows) if (seen.add(java.util.Arrays.asList(row))) all.rows.add(row);
        }
        return all != null ? all : connection.metaQuery(sql.replace(FROM, view));
    }

    /** {@link #mapped} over {@link #catalogQuery}. */
    private ResultSet mappedCatalog(String catalog, String view, String sql, String[] outCols,
                                    java.util.function.Function<String[], String[]> mapper) throws SQLException {
        try {
            WireConnection.Result in = catalogQuery(catalog, view, sql);
            java.util.List<String[]> rows = new java.util.ArrayList<>();
            for (String[] r : in.rows) rows.add(mapper.apply(r));
            return local(outCols, rows);
        } catch (IOException e) {
            throw new SQLException("catalog query failed: " + e.getMessage(), e);
        }
    }

    /** SQL literal for a LIKE pattern (JDBC % patterns pass through).
     *  #347: no UPPER(). JDBC says a pattern matches the name as stored, and
     *  NPS stores a quoted lower-case name as written. With UPPER() the
     *  tables "swj2_case" and SWJ2_CASE gave the columns of both. */
    private static String like(String col, String pattern) {
        if (pattern == null || pattern.isEmpty() || pattern.equals("%")) return "";
        return " AND " + col + " LIKE '" + pattern.replace("'", "''") + "'";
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
        return mappedCatalog(catalog, "_v_schema", "SELECT database, schema FROM " + FROM + " WHERE 1=1"
            + like("schema", schemaPattern) + " ORDER BY database, schema",
            new String[]{"TABLE_SCHEM", "TABLE_CATALOG"},
            r -> new String[]{r[1], r[0]});
    }

    @Override
    public ResultSet getTableTypes() throws SQLException {
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        // #505: NPS external tables are a table type of their own (OBJTYPE
        // 'EXTERNAL TABLE'); JDBC orders the rows by TABLE_TYPE.
        rows.add(new String[]{"EXTERNAL TABLE"}); rows.add(new String[]{"TABLE"}); rows.add(new String[]{"VIEW"});
        return local(new String[]{"TABLE_TYPE"}, rows);
    }

    @Override
    public ResultSet getTables(String catalog, String schemaPattern, String tableNamePattern,
                               String[] types) throws SQLException {
        boolean wantTables = true, wantViews = true, wantExternal = true;
        if (types != null && types.length > 0) {
            wantTables = false; wantViews = false; wantExternal = false;
            for (String t : types) {
                if ("TABLE".equalsIgnoreCase(t)) wantTables = true;
                if ("VIEW".equalsIgnoreCase(t)) wantViews = true;
                if ("EXTERNAL TABLE".equalsIgnoreCase(t)) wantExternal = true;
            }
        }
        String[] cols = {"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","TABLE_TYPE","REMARKS"};
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        // #504: REMARKS is the catalog DESCRIPTION (COMMENT ON). It was always NULL.
        try {
            // #505: _v_table also lists external tables (OBJTYPE 'EXTERNAL TABLE',
            // live 7.2 and 11.2); before, the filter objtype='TABLE' hid them.
            if (wantTables || wantExternal) {
                String kinds = wantTables && wantExternal ? "objtype IN ('TABLE', 'EXTERNAL TABLE')"
                    : wantTables ? "objtype='TABLE'" : "objtype='EXTERNAL TABLE'";
                WireConnection.Result r = catalogQuery(catalog, "_v_table",
                    "SELECT database, schema, tablename, description, objtype FROM " + FROM + " WHERE " + kinds
                    + like("schema", schemaPattern) + like("tablename", tableNamePattern)
                    + " ORDER BY tablename");
                for (String[] row : r.rows) rows.add(new String[]{row[0], row[1], row[2], row[4], row[3]});
            }
            if (wantViews) {
                WireConnection.Result r = catalogQuery(catalog, "_v_view",
                    "SELECT database, schema, viewname, description FROM " + FROM + " WHERE 1=1"
                    + like("schema", schemaPattern) + like("viewname", tableNamePattern)
                    + " ORDER BY viewname");
                for (String[] row : r.rows) rows.add(new String[]{row[0], row[1], row[2], "VIEW", row[3]});
            }
        } catch (IOException e) {
            throw new SQLException("getTables failed: " + e.getMessage(), e);
        }
        // #505: JDBC orders by TABLE_TYPE, TABLE_CAT, TABLE_SCHEM, TABLE_NAME.
        rows.sort(java.util.Comparator.comparing((String[] x) -> x[3])
            .thenComparing(x -> x[0], java.util.Comparator.nullsFirst(java.util.Comparator.<String>naturalOrder()))
            .thenComparing(x -> x[1], java.util.Comparator.nullsFirst(java.util.Comparator.<String>naturalOrder()))
            .thenComparing(x -> x[2]));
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
        return mappedCatalog(catalog, "_v_relation_column",
            // #504: DESCRIPTION gives REMARKS and COLDEFAULT gives COLUMN_DEF, as
            // the catalog text (e.g. 7, 'zz'::"NVARCHAR", NOW()). Both were always NULL.
            "SELECT name, attname, format_type, attnum, attnotnull, schema, database, description, coldefault"
            + " FROM " + FROM + " WHERE 1=1"
            + like("schema", schemaPattern) + like("name", tableNamePattern) + like("attname", columnNamePattern)
            + " ORDER BY name, attnum",
            cols,
            r -> {
                String fmt = r[2];                       // e.g. "CHARACTER VARYING(20)", "NUMERIC(12,3)"
                int jdbc = jdbcTypeOf(fmt);
                String size = sizeOf(fmt), digits = digitsOf(fmt);
                // #228: a type with no "(n)" has a fixed size (JDBC: the
                // precision of a number, the text length of a date or time).
                if (size == null) size = fixedSize(fmt);
                if (digits == null) digits = fixedDigits(fmt);
                // #765: ATTNOTNULL is BOOLEAN; since #674 the cell is "true"/"false", not "t"/"f".
                boolean notNull = isTrue(r[4]);
                return new String[]{ r[6], r[5], r[0], r[1],
                    // #505: TYPE_NAME without the size; COLUMN_SIZE and
                    // DECIMAL_DIGITS carry it. "NUMERIC(18,4)" made a tool write
                    // NUMERIC(18,4)(18,4) and match no getTypeInfo row.
                    String.valueOf(jdbc), baseTypeName(fmt), size, null, digits, "10",
                    String.valueOf(notNull ? columnNoNulls : columnNullable), r[7],
                    r[8], null, null, isText(jdbc) ? size : null, r[3],
                    notNull ? "NO" : "YES", null, null, null, null, "NO", "NO" };
            });
    }

    /** #505: the FORMAT_TYPE without its "(...)" part: "CHARACTER VARYING(20)" gives "CHARACTER VARYING". */
    static String baseTypeName(String fmt) {
        int a = fmt.indexOf('(');
        return a < 0 ? fmt : fmt.substring(0, a).trim();
    }

    // #633: every case conversion here uses Locale.ROOT. Under a Turkish default
    // locale "i" becomes a dotted capital I, and type names and key rules no longer match.
    /** Map a catalog FORMAT_TYPE string to a {@link Types} constant. */
    static int jdbcTypeOf(String fmt) {
        String f = fmt.toUpperCase(java.util.Locale.ROOT);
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
        // #228: TIMESTAMP before TIME; "TIMESTAMP" starts with "TIME", so
        // the old order typed every TIMESTAMP column as TIME.
        if (f.startsWith("TIMESTAMP")) return Types.TIMESTAMP;
        if (f.startsWith("TIME WITH")) return Types.TIME_WITH_TIMEZONE;
        if (f.startsWith("TIME")) return Types.TIME;
        if (f.startsWith("INTERVAL")) return Types.OTHER;
        if (f.startsWith("ST_GEOMETRY") || f.startsWith("VARBINARY") || f.startsWith("BINARY")) return Types.VARBINARY;
        // #1044: the same type as ResultSetMetaData (Unicode text, getObject gives a String).
        if (f.equals("JSON") || f.equals("JSONB") || f.equals("JSONPATH")) return Types.LONGNVARCHAR;
        return Types.OTHER;
    }
    /** #1044: the getTypeInfo rows plus the JSON types that NPS release major.minor has (precision 0: not known). */
    static Object[][] withJsonTypes(Object[][] types, int major, int minor) {
        java.util.List<Object[]> all = new java.util.ArrayList<>(java.util.Arrays.asList(types));
        if (major >= 11) all.add(new Object[]{"JSON", Types.LONGNVARCHAR, 0, null, 0});
        if (major > 11 || (major == 11 && minor >= 1)) all.add(new Object[]{"JSONB", Types.LONGNVARCHAR, 0, null, 0});
        if (major > 11 || (major == 11 && minor >= 2)) all.add(new Object[]{"JSONPATH", Types.LONGNVARCHAR, 0, null, 0});
        return all.toArray(new Object[0][]);
    }

    private static boolean isText(int jdbc) {
        return jdbc == Types.CHAR || jdbc == Types.VARCHAR || jdbc == Types.NCHAR || jdbc == Types.NVARCHAR;
    }

    /**
     * #228: COLUMN_SIZE of a type with no "(n)", the same numbers as
     * getTypeInfo PRECISION. NPS keeps microseconds in TIME, TIME WITH TIME
     * ZONE and TIMESTAMP (live: '03:04:05.123456'::time), so the text is
     * hh:mm:ss.ffffff (15), with +hh:mm (21), and a date before it (26).
     */
    static String fixedSize(String fmt) {
        String f = fmt.toUpperCase(java.util.Locale.ROOT);
        if (f.startsWith("TIMESTAMP")) return "26";
        if (f.startsWith("TIME WITH")) return "21";
        switch (f) {
            case "BOOLEAN": return "1";
            case "BYTEINT": return "3";
            case "SMALLINT": return "5";
            case "INTEGER": case "OID": return "10";
            case "BIGINT": return "19";
            case "REAL": return "7";
            case "DOUBLE PRECISION": return "15";
            case "DATE": return "10";
            case "TIME": return "15";
            case "INTERVAL": return String.valueOf(SmartWireResultSetMetaData.INTERVAL_SIZE);   // #506
            default: return null;
        }
    }

    /** #228: DECIMAL_DIGITS of a type with no "(p,s)": 0 for an integer, 6 (microseconds) for a time. */
    static String fixedDigits(String fmt) {
        String f = fmt.toUpperCase(java.util.Locale.ROOT);
        if (f.startsWith("TIME")) return "6";
        switch (f) {
            case "BYTEINT": case "SMALLINT": case "INTEGER": case "BIGINT": case "OID": return "0";
            default: return null;
        }
    }

    /**
     * "(p[,s])" size component of a FORMAT_TYPE, or null. Only digits count:
     * NPS also writes {@code (ANY)} and {@code REFTABLE(DB.SCHEMA.T)}, and a
     * tool reads these columns with getInt (#137).
     */
    static String sizeOf(String fmt) {
        int a = fmt.indexOf('('), b = fmt.indexOf(',', a), c = fmt.indexOf(')', a);
        if (a < 0 || c < 0) return null;
        return digits(fmt.substring(a + 1, b > 0 && b < c ? b : c));
    }
    static String digitsOf(String fmt) {
        int a = fmt.indexOf('('), b = fmt.indexOf(',', a), c = fmt.indexOf(')', a);
        if (a < 0 || b < 0 || c < 0 || b > c) return null;
        return digits(fmt.substring(b + 1, c));
    }
    private static String digits(String s) {
        s = s.trim();
        return s.matches("[0-9]+") ? s : null;
    }

    @Override
    public ResultSet getPrimaryKeys(String catalog, String schema, String table) throws SQLException {
        // Netezza PKs are informational (not enforced) but tools still show
        // them. contype 'p' = primary key in _v_relation_keydata.
        String[] cols = {"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","COLUMN_NAME","KEY_SEQ","PK_NAME"};
        return mappedCatalog(catalog, "_v_relation_keydata",
            "SELECT relation, attname, conseq, constraintname, database, schema FROM " + FROM
            + " WHERE contype='p'" + eq("relation", table) + eq("schema", schema)
            + " ORDER BY conseq",
            cols,
            r -> new String[]{ r[4], r[5], r[0], r[1], r[2] == null ? "1" : r[2], r[3] });
    }

    /**
     * #228: foreign keys. NPS does not enforce them, but it records them in
     * _v_relation_keydata (contype 'f', one row per column; live 7.2 and
     * 11.2), and tools draw ER links from them. The empty answer before
     * read as "no foreign keys" while the catalog had them.
     */
    private ResultSet foreignKeys(String catalog, String pkSchema, String pkTable, String fkSchema, String fkTable,
                                  String order) throws SQLException {
        String[] cols = {"PKTABLE_CAT","PKTABLE_SCHEM","PKTABLE_NAME","PKCOLUMN_NAME",
            "FKTABLE_CAT","FKTABLE_SCHEM","FKTABLE_NAME","FKCOLUMN_NAME","KEY_SEQ","UPDATE_RULE",
            "DELETE_RULE","FK_NAME","PK_NAME","DEFERRABILITY"};
        return mappedCatalog(catalog, "_v_relation_keydata",
            "SELECT database, schema, relation, constraintname, conseq, attname, pkdatabase, pkschema, pkrelation,"
            + " pkattname, updt_type, del_type, deferrable, deferred, refconstrname FROM " + FROM
            + " WHERE contype='f'" + eq("relation", fkTable) + eq("schema", fkSchema)
            + eq("pkrelation", pkTable) + eq("pkschema", pkSchema) + " ORDER BY " + order,
            cols,
            r -> new String[]{ r[6], r[7], r[8], r[9], r[0], r[1], r[2], r[5], r[4],
                String.valueOf(keyRule(r[10])), String.valueOf(keyRule(r[11])), r[3],
                r[14] == null || r[14].isEmpty() ? null : r[14], String.valueOf(deferrability(r[12], r[13])) });
    }

    /** A filter on the name exactly as stored, or nothing for null.
     *  #347: an exact name (getPrimaryKeys, the key calls) matches with case;
     *  UPPER() on both sides joined a table with its other-case namesake. */
    private static String eq(String col, String value) {
        return value == null ? "" : " AND " + col + "='" + value.replace("'", "''") + "'";
    }

    /** #228: the UPDT_TYPE / DEL_TYPE text of the catalog as a JDBC rule. */
    static int keyRule(String t) {
        String s = t == null ? "" : t.trim().toUpperCase(java.util.Locale.ROOT);
        switch (s) {
            case "CASCADE": return importedKeyCascade;
            case "SET NULL": return importedKeySetNull;
            case "SET DEFAULT": return importedKeySetDefault;
            case "RESTRICT": return importedKeyRestrict;
            default: return importedKeyNoAction;   // "NO ACTION", the NPS default
        }
    }

    /** #228: the DEFERRABLE / DEFERRED texts of the catalog as JDBC DEFERRABILITY. */
    static int deferrability(String deferrable, String deferred) {
        if (deferrable == null || !deferrable.trim().equalsIgnoreCase("DEFERRABLE")) return importedKeyNotDeferrable;
        return deferred != null && deferred.toUpperCase(java.util.Locale.ROOT).contains("DEFERRED")
            ? importedKeyInitiallyDeferred : importedKeyInitiallyImmediate;
    }

    @Override public ResultSet getImportedKeys(String c, String s, String t) throws SQLException {
        return foreignKeys(c, null, null, s, t, "pkdatabase, pkschema, pkrelation, constraintname, conseq");
    }
    @Override public ResultSet getExportedKeys(String c, String s, String t) throws SQLException {
        return foreignKeys(c, s, t, null, null, "database, schema, relation, constraintname, conseq");
    }
    @Override public ResultSet getCrossReference(String pc, String ps, String pt, String fc, String fs, String ft)
            throws SQLException {
        // NPS keeps a foreign key in the catalog of its own (foreign) table's database.
        return foreignKeys(fc != null ? fc : pc, ps, pt, fs, ft, "database, schema, relation, constraintname, conseq");
    }
    /**
     * #404: NPS has no indexes, but it records PRIMARY KEY and UNIQUE constraints
     * in _v_relation_keydata (contype 'p' and 'u'; one row per column). The empty
     * answer before told a tool that the table had no key. Each constraint is a
     * unique index of TYPE tableIndexOther. Every row is unique, so the
     * {@code unique} filter changes nothing. The row count is not known
     * (CARDINALITY null).
     */
    @Override public ResultSet getIndexInfo(String c, String s, String t, boolean u, boolean a) throws SQLException {
        String[] cols = {"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","NON_UNIQUE","INDEX_QUALIFIER",
            "INDEX_NAME","TYPE","ORDINAL_POSITION","COLUMN_NAME","ASC_OR_DESC","CARDINALITY","PAGES",
            "FILTER_CONDITION"};
        return mappedCatalog(c, "_v_relation_keydata",
            "SELECT relation, attname, conseq, constraintname, database, schema, contype FROM " + FROM
            + " WHERE contype IN ('p','u')" + eq("relation", t) + eq("schema", s)
            + " ORDER BY constraintname, conseq",
            cols,
            r -> new String[]{ r[4], r[5], r[0], "false", null, r[3], String.valueOf(tableIndexOther),
                r[2] == null ? "1" : r[2], r[1], "A", null, null, null });
    }

    // #404: the JDBC columns of the answers that NPS has nothing for. An empty
    // result with the right columns tells a tool "none here"; an exception
    // stopped the tool. NPS has no row-id or version column that a tool could
    // use, no table inheritance, and no per-user client info.
    @Override public ResultSet getFunctions(String c, String s, String f) {
        return local(new String[]{"FUNCTION_CAT","FUNCTION_SCHEM","FUNCTION_NAME","REMARKS","FUNCTION_TYPE",
            "SPECIFIC_NAME"}, java.util.Collections.emptyList());
    }
    @Override public ResultSet getFunctionColumns(String c, String s, String f, String col) {
        return local(new String[]{"FUNCTION_CAT","FUNCTION_SCHEM","FUNCTION_NAME","COLUMN_NAME","COLUMN_TYPE",
            "DATA_TYPE","TYPE_NAME","PRECISION","LENGTH","SCALE","RADIX","NULLABLE","REMARKS",
            "CHAR_OCTET_LENGTH","ORDINAL_POSITION","IS_NULLABLE","SPECIFIC_NAME"}, java.util.Collections.emptyList());
    }
    @Override public ResultSet getClientInfoProperties() {
        // #691: ApplicationName, the session's CLIENT_APPLICATION_NAME.
        return local(new String[]{"NAME","MAX_LEN","DEFAULT_VALUE","DESCRIPTION"}, java.util.Collections.singletonList(
            new String[]{SmartWireConnection.APP_INFO, "512", null, "CLIENT_APPLICATION_NAME of the session (printable ASCII)"}));
    }
    /**
     * #691: NPS keeps no column grants in a catalog view this driver reads, so
     * the result is empty with the JDBC columns. It threw
     * SQLFeatureNotSupportedException before; DBeaver calls it for the
     * column permission view. getTablePrivileges gives the table grants.
     */
    @Override public ResultSet getColumnPrivileges(String c, String s, String t, String col) {
        return local(new String[]{"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","COLUMN_NAME","GRANTOR","GRANTEE","PRIVILEGE","IS_GRANTABLE"},
            java.util.Collections.emptyList());
    }
    private static final String[] ROW_ID_COLUMNS = {"SCOPE","COLUMN_NAME","DATA_TYPE","TYPE_NAME","COLUMN_SIZE",
        "BUFFER_LENGTH","DECIMAL_DIGITS","PSEUDO_COLUMN"};
    @Override public ResultSet getBestRowIdentifier(String c, String s, String t, int scope, boolean nullable) {
        return local(ROW_ID_COLUMNS, java.util.Collections.emptyList());
    }
    @Override public ResultSet getVersionColumns(String c, String s, String t) {
        return local(ROW_ID_COLUMNS, java.util.Collections.emptyList());
    }
    /**
     * #423: NPS keeps an object privilege as a bit mask in _v_user_priv and
     * _v_group_priv (UOPOBJPRIV, and UOPGOBJPRIV for WITH GRANT OPTION). The
     * bits, measured with one GRANT each on NPS 7.2 and 11.2 (2026-12-08). Other
     * bits of the mask belong to other object classes and are not shown.
     */
    static final Object[][] PRIV_BITS = {
        {1, "LIST"}, {2, "SELECT"}, {4, "INSERT"}, {8, "UPDATE"}, {16, "DELETE"}, {32, "TRUNCATE"},
        {128, "ALTER"}, {256, "DROP"}, {512, "ABORT"}, {4096, "GENSTATS"}, {16384, "GROOM"},
    };
    /** #423: the OBJID of a class grant ("GRANT SELECT ON TABLE"): TABLE, VIEW (live, 7.2 and 11.2). */
    static final String CLASS_TABLE = "4905", CLASS_VIEW = "4906";

    /**
     * #423: the grants of each matching table and view. Before, the result was
     * always empty, which a tool reads as "no grants". The rows come from the
     * grants that the catalog shows to this user: the owner (all privileges),
     * a grant on the object, and a class grant (ON TABLE, ON VIEW) of its
     * database and schema or of GLOBAL. GRANTOR is null: NPS does not keep it.
     */
    @Override public ResultSet getTablePrivileges(String c, String s, String t) throws SQLException {
        String[] cols = {"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","GRANTOR","GRANTEE","PRIVILEGE","IS_GRANTABLE"};
        java.util.List<String[]> out = new java.util.ArrayList<>();
        try {
            java.util.List<String[]> objs = new java.util.ArrayList<>();   // db, schema, name, objid, owner, class
            for (String[] r : catalogQuery(c, "_v_table", "SELECT database, schema, tablename, objid, owner FROM " + FROM
                    + " WHERE objtype='TABLE'" + like("schema", s) + like("tablename", t)).rows)
                objs.add(new String[]{r[0], r[1], r[2], r[3], r[4], CLASS_TABLE});
            for (String[] r : catalogQuery(c, "_v_view", "SELECT database, schema, viewname, objid, owner FROM " + FROM
                    + " WHERE 1=1" + like("schema", s) + like("viewname", t)).rows)
                objs.add(new String[]{r[0], r[1], r[2], r[3], r[4], CLASS_VIEW});
            java.util.List<String[]> grants = objs.isEmpty() ? java.util.Collections.emptyList() : connection.metaQuery(
                "SELECT username, databasename, schema, objid, uopobjpriv, uopgobjpriv FROM _v_user_priv"
                + " UNION ALL SELECT groupname, databasename, schema, objid, gopobjpriv, gopgobjpriv FROM _v_group_priv").rows;
            for (String[] o : objs) {
                // grantee -> privilege -> grantable
                java.util.Map<String, java.util.Map<String, Boolean>> got = new java.util.TreeMap<>();
                java.util.Map<String, Boolean> own = got.computeIfAbsent(o[4], k -> new java.util.TreeMap<>());
                for (Object[] b : PRIV_BITS) own.put((String) b[1], true);
                for (String[] g : grants) {
                    boolean onObject = o[3].equals(g[3]);
                    boolean onClass = o[5].equals(g[3]) && (o[0].equalsIgnoreCase(g[1]) || "GLOBAL".equals(g[1]))
                        && (o[1] == null || o[1].equalsIgnoreCase(g[2]) || "GLOBAL".equals(g[2]));
                    if (!onObject && !onClass) continue;
                    long mask = Long.parseLong(g[4].trim()), grant = g[5] == null ? 0 : Long.parseLong(g[5].trim());
                    java.util.Map<String, Boolean> m = got.computeIfAbsent(g[0], k -> new java.util.TreeMap<>());
                    for (Object[] b : PRIV_BITS) {
                        int bit = (Integer) b[0];
                        if ((mask & bit) != 0 || (grant & bit) != 0) m.merge((String) b[1], (grant & bit) != 0, Boolean::logicalOr);
                    }
                }
                for (java.util.Map.Entry<String, java.util.Map<String, Boolean>> e : got.entrySet())
                    for (java.util.Map.Entry<String, Boolean> p : e.getValue().entrySet())
                        out.add(new String[]{o[0], o[1], o[2], null, e.getKey(), p.getKey(), p.getValue() ? "YES" : "NO"});
            }
        } catch (IOException | NumberFormatException e) {
            throw new SQLException("getTablePrivileges failed: " + e.getMessage(), e);
        }
        // JDBC order: TABLE_CAT, TABLE_SCHEM, TABLE_NAME, PRIVILEGE.
        out.sort(java.util.Comparator.<String[], String>comparing(r -> String.valueOf(r[0])).thenComparing(r -> String.valueOf(r[1]))
            .thenComparing(r -> r[2]).thenComparing(r -> r[5]).thenComparing(r -> r[4]));
        return local(cols, out);
    }
    @Override public ResultSet getPseudoColumns(String c, String s, String t, String col) {
        return local(new String[]{"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","COLUMN_NAME","DATA_TYPE","COLUMN_SIZE",
            "DECIMAL_DIGITS","NUM_PREC_RADIX","COLUMN_USAGE","REMARKS","CHAR_OCTET_LENGTH","IS_NULLABLE"},
            java.util.Collections.emptyList());
    }
    @Override public ResultSet getSuperTables(String c, String s, String t) {
        return local(new String[]{"TABLE_CAT","TABLE_SCHEM","TABLE_NAME","SUPERTABLE_NAME"}, java.util.Collections.emptyList());
    }
    @Override public ResultSet getSuperTypes(String c, String s, String t) {
        return local(new String[]{"TYPE_CAT","TYPE_SCHEM","TYPE_NAME","SUPERTYPE_CAT","SUPERTYPE_SCHEM",
            "SUPERTYPE_NAME"}, java.util.Collections.emptyList());
    }

    /**
     * #404: the words that NPS reserves and SQL:2003 does not. Measured on NPS 7.2
     * and 11.2: each word fails as an alias ({@code SELECT 1 AS word}).
     */
    @Override public String getSQLKeywords() {
        return "ABORT,ANALYSE,ANALYZE,CLUSTER,COPY,CURRENT_DB,DISTRIBUTE,DO,EXPLAIN,GENSTATS,ILIKE,ISNULL,"
            + "LIMIT,LOCK,MINUS,NOTNULL,OFFSET,RESET,SHOW,TRANSACTION,VACUUM,VERBOSE";
    }

    // ---- stored procedures (#137) ------------------------------------------

    /** The _v_procedure columns that getProcedures and getProcedureColumns read. */
    private WireConnection.Result procedures(String catalog, String schemaPattern, String procedurePattern)
            throws SQLException {
        try {
            return catalogQuery(catalog, "_v_procedure",
                "SELECT database, schema, procedure, description, proceduresignature, arguments, returns, varargs"
                + " FROM " + FROM + " WHERE 1=1"
                + like("schema", schemaPattern) + like("procedure", procedurePattern)
                + " ORDER BY database, schema, procedure, proceduresignature", false);
        } catch (IOException e) {
            throw new SQLException("procedure catalog query failed: " + e.getMessage(), e);
        }
    }

    @Override
    public ResultSet getProcedures(String catalog, String schemaPattern, String procedurePattern) throws SQLException {
        String[] cols = {"PROCEDURE_CAT","PROCEDURE_SCHEM","PROCEDURE_NAME","R1","R2","R3",
            "REMARKS","PROCEDURE_TYPE","SPECIFIC_NAME"};
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        // Every NPS procedure has a RETURNS clause, so each one returns a result.
        // A VARARGS procedure lists no arguments (ARGUMENTS is "()", live 7.2
        // and 11.2), so REMARKS says that it takes any number.
        for (String[] r : procedures(catalog, schemaPattern, procedurePattern).rows) {
            String remarks = r[3];
            if (isTrue(r[7])) remarks = remarks == null ? "VARARGS" : remarks + " (VARARGS)";
            rows.add(new String[]{ r[0], r[1], r[2], null, null, null, remarks,
                String.valueOf(procedureReturnsResult), r[4] });
        }
        return local(cols, rows);
    }

    @Override
    public ResultSet getProcedureColumns(String catalog, String schemaPattern, String procedurePattern,
                                         String columnPattern) throws SQLException {
        String[] cols = {"PROCEDURE_CAT","PROCEDURE_SCHEM","PROCEDURE_NAME","COLUMN_NAME","COLUMN_TYPE",
            "DATA_TYPE","TYPE_NAME","PRECISION","LENGTH","SCALE","RADIX","NULLABLE","REMARKS","COLUMN_DEF",
            "SQL_DATA_TYPE","SQL_DATETIME_SUB","CHAR_OCTET_LENGTH","ORDINAL_POSITION","IS_NULLABLE","SPECIFIC_NAME"};
        java.util.regex.Pattern want = jdbcPattern(columnPattern);
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        for (String[] r : procedures(catalog, schemaPattern, procedurePattern).rows) {
            // The RETURNS value is ordinal 0. NPS arguments have no names: NZPLSQL
            // reads them as $1, $2, ..., so those are the column names.
            java.util.List<String> types = new java.util.ArrayList<>();
            types.add(r[6]);
            types.addAll(splitArgs(r[5]));
            for (int i = 0; i < types.size(); i++) {
                String name = i == 0 ? "RETURN_VALUE" : "$" + i;
                if (want != null && !want.matcher(name).matches()) continue;
                String fmt = types.get(i) == null ? "" : types.get(i);
                String size = sizeOf(fmt), digits = digitsOf(fmt);
                // RETURNS REFTABLE(...) returns a table: a result column, not a scalar return.
                boolean table = i == 0 && fmt.toUpperCase(java.util.Locale.ROOT).startsWith("REFTABLE");
                rows.add(new String[]{ r[0], r[1], r[2], name,
                    String.valueOf(i == 0 ? (table ? procedureColumnResult : procedureColumnReturn) : procedureColumnIn),
                    String.valueOf(jdbcTypeOf(fmt)), fmt, size, size, digits, "10",
                    String.valueOf(procedureNullableUnknown), null, null, null, null, size,
                    String.valueOf(i), "", r[4] });
            }
        }
        return local(cols, rows);
    }

    /** A catalog BOOLEAN cell: "t" from a text cast, "true" from a BOOLEAN column (#674, #765). */
    static boolean isTrue(String v) {
        return v != null && (v.equalsIgnoreCase("t") || v.equalsIgnoreCase("true"));
    }

    /**
     * Split _v_procedure.ARGUMENTS, for example
     * {@code (INTEGER, NUMERIC(10,2), CHARACTER VARYING(100))}, at the commas
     * outside parentheses. {@code ()} gives an empty list.
     */
    static java.util.List<String> splitArgs(String arguments) {
        java.util.List<String> out = new java.util.ArrayList<>();
        if (arguments == null) return out;
        String a = arguments.trim();
        if (a.startsWith("(") && a.endsWith(")")) a = a.substring(1, a.length() - 1);
        int depth = 0, start = 0;
        for (int i = 0; i < a.length(); i++) {
            char ch = a.charAt(i);
            if (ch == '(') depth++;
            else if (ch == ')') depth--;
            else if (ch == ',' && depth == 0) { out.add(a.substring(start, i).trim()); start = i + 1; }
        }
        String last = a.substring(start).trim();
        if (!last.isEmpty() || !out.isEmpty()) out.add(last);
        return out;
    }

    /**
     * A JDBC search pattern ({@code %}, {@code _}, escape {@code \}) as a
     * case-insensitive regex, or null for "match all". Used where the match
     * is client-side (procedure argument names are not stored on the server).
     */
    static java.util.regex.Pattern jdbcPattern(String pattern) {
        if (pattern == null || pattern.isEmpty() || pattern.equals("%")) return null;
        StringBuilder re = new StringBuilder();
        for (int i = 0; i < pattern.length(); i++) {
            char ch = pattern.charAt(i);
            if (ch == '\\' && i + 1 < pattern.length()) re.append(java.util.regex.Pattern.quote(String.valueOf(pattern.charAt(++i))));
            else if (ch == '%') re.append(".*");
            else if (ch == '_') re.append('.');
            else re.append(java.util.regex.Pattern.quote(String.valueOf(ch)));
        }
        return java.util.regex.Pattern.compile(re.toString(), java.util.regex.Pattern.CASE_INSENSITIVE | java.util.regex.Pattern.DOTALL);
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
        // #505: ordered by DATA_TYPE as JDBC requires, with every type that
        // getColumns reports (TIME WITH TIME ZONE, BINARY VARYING, INTERVAL were
        // missing), and CREATE_PARAMS for the types that take a size. The names
        // are the getColumns TYPE_NAME and ResultSetMetaData names (#506).
        // NUMERIC takes a scale of 0..38 (live: NUMERIC(38,38), 7.2 and 11.2).
        // {name, DATA_TYPE, PRECISION, CREATE_PARAMS, MAXIMUM_SCALE}
        Object[][] types = {
            {"NATIONAL CHARACTER VARYING", Types.NVARCHAR, 16000, "length", 0},
            {"NATIONAL CHARACTER", Types.NCHAR, 16000, "length", 0},
            {"BIGINT", Types.BIGINT, 19, null, 0},
            {"BYTEINT", Types.TINYINT, 3, null, 0},
            {"BINARY VARYING", Types.VARBINARY, 64000, "length", 0},
            {"CHARACTER", Types.CHAR, 64000, "length", 0},
            {"NUMERIC", Types.NUMERIC, 38, "precision,scale", 38},
            {"INTEGER", Types.INTEGER, 10, null, 0},
            {"SMALLINT", Types.SMALLINT, 5, null, 0},
            {"REAL", Types.REAL, 7, null, 0},
            {"DOUBLE PRECISION", Types.DOUBLE, 15, null, 0},
            {"CHARACTER VARYING", Types.VARCHAR, 64000, "length", 0},
            {"BOOLEAN", Types.BOOLEAN, 1, null, 0},
            {"DATE", Types.DATE, 10, null, 0},
            {"TIME", Types.TIME, 15, null, 6},
            {"TIMESTAMP", Types.TIMESTAMP, 26, null, 6},
            {"INTERVAL", Types.OTHER, SmartWireResultSetMetaData.INTERVAL_SIZE, null, 6},
            {"TIME WITH TIME ZONE", Types.TIME_WITH_TIMEZONE, 21, null, 6},
        };
        // #1044: the JSON types exist from NPS 11.0.10 (JSON), 11.1 (JSONB)
        // and 11.2 (JSONPATH). NPS 7.2 has none, so its list is unchanged.
        // A failed version read is an error here, never a list without the JSON types.
        int[] rel = release();
        types = withJsonTypes(types, rel[0], rel[1]);
        java.util.Arrays.sort(types, java.util.Comparator.comparingInt(t -> (Integer) t[1]));
        java.util.List<String[]> rows = new java.util.ArrayList<>();
        for (Object[] t : types) {
            int dt = (Integer) t[1];
            boolean text = dt == Types.CHAR || dt == Types.VARCHAR || dt == Types.NCHAR || dt == Types.NVARCHAR
                || dt == Types.LONGNVARCHAR;
            boolean number = dt == Types.TINYINT || dt == Types.SMALLINT || dt == Types.INTEGER || dt == Types.BIGINT
                || dt == Types.REAL || dt == Types.DOUBLE || dt == Types.NUMERIC;
            String quote = text || dt == Types.OTHER ? "'" : null;
            rows.add(new String[]{ (String) t[0], String.valueOf(dt), String.valueOf(t[2]),
                quote, quote, (String) t[3],
                String.valueOf(typeNullable), String.valueOf(text), String.valueOf(typeSearchable),
                "false", "false", "false", (String) t[0], "0", String.valueOf(t[4]),
                null, null, number ? "10" : null });
        }
        return local(cols, rows);
    }
}
