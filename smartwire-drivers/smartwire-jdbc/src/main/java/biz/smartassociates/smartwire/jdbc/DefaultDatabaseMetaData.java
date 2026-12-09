package biz.smartassociates.smartwire.jdbc;

import java.sql.DatabaseMetaData;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;

/**
 * Base for {@link SmartWireDatabaseMetaData}: every {@link DatabaseMetaData}
 * method gets a conservative default (capability booleans false, counts 0,
 * strings empty) and the catalogue-reflection ResultSet methods throw a clear
 * "not supported" until implemented in the subclass. Generated mechanically
 * from the JDBC interface; the subclass overrides everything that matters
 * with real answers (and real catalog queries) verified against live NPS.
 */
abstract class DefaultDatabaseMetaData implements DatabaseMetaData {
    static SQLFeatureNotSupportedException unsupported(String what) {
        return new SQLFeatureNotSupportedException("netezza-jdbc: DatabaseMetaData." + what + " not supported yet", "0A000");   // #691
    }

    @Override public boolean allProceduresAreCallable() throws java.sql.SQLException { return false; }
    @Override public boolean allTablesAreSelectable() throws java.sql.SQLException { return false; }
    @Override public java.lang.String getURL() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getUserName() throws java.sql.SQLException { return ""; }
    @Override public boolean isReadOnly() throws java.sql.SQLException { return false; }
    @Override public boolean nullsAreSortedHigh() throws java.sql.SQLException { return false; }
    @Override public boolean nullsAreSortedLow() throws java.sql.SQLException { return false; }
    @Override public boolean nullsAreSortedAtStart() throws java.sql.SQLException { return false; }
    @Override public boolean nullsAreSortedAtEnd() throws java.sql.SQLException { return false; }
    @Override public java.lang.String getDatabaseProductName() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getDatabaseProductVersion() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getDriverName() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getDriverVersion() throws java.sql.SQLException { return ""; }
    @Override public int getDriverMajorVersion() { return 0; }
    @Override public int getDriverMinorVersion() { return 0; }
    @Override public boolean usesLocalFiles() throws java.sql.SQLException { return false; }
    @Override public boolean usesLocalFilePerTable() throws java.sql.SQLException { return false; }
    @Override public boolean supportsMixedCaseIdentifiers() throws java.sql.SQLException { return false; }
    @Override public boolean storesUpperCaseIdentifiers() throws java.sql.SQLException { return false; }
    @Override public boolean storesLowerCaseIdentifiers() throws java.sql.SQLException { return false; }
    @Override public boolean storesMixedCaseIdentifiers() throws java.sql.SQLException { return false; }
    @Override public boolean supportsMixedCaseQuotedIdentifiers() throws java.sql.SQLException { return false; }
    @Override public boolean storesUpperCaseQuotedIdentifiers() throws java.sql.SQLException { return false; }
    @Override public boolean storesLowerCaseQuotedIdentifiers() throws java.sql.SQLException { return false; }
    @Override public boolean storesMixedCaseQuotedIdentifiers() throws java.sql.SQLException { return false; }
    @Override public java.lang.String getIdentifierQuoteString() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getSQLKeywords() throws java.sql.SQLException { return ""; }
    // #400: the {fn} names that the escape processor maps (each one checked live).
    @Override public java.lang.String getNumericFunctions() throws java.sql.SQLException { return Escapes.names(Escapes.NUMERIC); }
    @Override public java.lang.String getStringFunctions() throws java.sql.SQLException { return Escapes.names(Escapes.STRING); }
    @Override public java.lang.String getSystemFunctions() throws java.sql.SQLException { return Escapes.names(Escapes.SYSTEM); }
    @Override public java.lang.String getTimeDateFunctions() throws java.sql.SQLException { return Escapes.names(Escapes.TIMEDATE); }
    @Override public java.lang.String getSearchStringEscape() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getExtraNameCharacters() throws java.sql.SQLException { return ""; }
    @Override public boolean supportsAlterTableWithAddColumn() throws java.sql.SQLException { return false; }
    @Override public boolean supportsAlterTableWithDropColumn() throws java.sql.SQLException { return false; }
    @Override public boolean supportsColumnAliasing() throws java.sql.SQLException { return false; }
    @Override public boolean nullPlusNonNullIsNull() throws java.sql.SQLException { return false; }
    @Override public boolean supportsConvert() throws java.sql.SQLException { return false; }
    @Override public boolean supportsConvert(int p1, int p2) throws java.sql.SQLException { return false; }
    @Override public boolean supportsTableCorrelationNames() throws java.sql.SQLException { return false; }
    @Override public boolean supportsDifferentTableCorrelationNames() throws java.sql.SQLException { return false; }
    @Override public boolean supportsExpressionsInOrderBy() throws java.sql.SQLException { return false; }
    @Override public boolean supportsOrderByUnrelated() throws java.sql.SQLException { return false; }
    @Override public boolean supportsGroupBy() throws java.sql.SQLException { return false; }
    @Override public boolean supportsGroupByUnrelated() throws java.sql.SQLException { return false; }
    @Override public boolean supportsGroupByBeyondSelect() throws java.sql.SQLException { return false; }
    @Override public boolean supportsLikeEscapeClause() throws java.sql.SQLException { return false; }
    @Override public boolean supportsMultipleResultSets() throws java.sql.SQLException { return false; }
    @Override public boolean supportsMultipleTransactions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsNonNullableColumns() throws java.sql.SQLException { return false; }
    @Override public boolean supportsMinimumSQLGrammar() throws java.sql.SQLException { return false; }
    @Override public boolean supportsCoreSQLGrammar() throws java.sql.SQLException { return false; }
    @Override public boolean supportsExtendedSQLGrammar() throws java.sql.SQLException { return false; }
    @Override public boolean supportsANSI92EntryLevelSQL() throws java.sql.SQLException { return false; }
    @Override public boolean supportsANSI92IntermediateSQL() throws java.sql.SQLException { return false; }
    @Override public boolean supportsANSI92FullSQL() throws java.sql.SQLException { return false; }
    @Override public boolean supportsIntegrityEnhancementFacility() throws java.sql.SQLException { return false; }
    @Override public boolean supportsOuterJoins() throws java.sql.SQLException { return false; }
    @Override public boolean supportsFullOuterJoins() throws java.sql.SQLException { return false; }
    @Override public boolean supportsLimitedOuterJoins() throws java.sql.SQLException { return false; }
    @Override public java.lang.String getSchemaTerm() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getProcedureTerm() throws java.sql.SQLException { return ""; }
    @Override public java.lang.String getCatalogTerm() throws java.sql.SQLException { return ""; }
    @Override public boolean isCatalogAtStart() throws java.sql.SQLException { return false; }
    @Override public java.lang.String getCatalogSeparator() throws java.sql.SQLException { return ""; }
    @Override public boolean supportsSchemasInDataManipulation() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSchemasInProcedureCalls() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSchemasInTableDefinitions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSchemasInIndexDefinitions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSchemasInPrivilegeDefinitions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsCatalogsInDataManipulation() throws java.sql.SQLException { return false; }
    @Override public boolean supportsCatalogsInProcedureCalls() throws java.sql.SQLException { return false; }
    @Override public boolean supportsCatalogsInTableDefinitions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsCatalogsInIndexDefinitions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsCatalogsInPrivilegeDefinitions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsPositionedDelete() throws java.sql.SQLException { return false; }
    @Override public boolean supportsPositionedUpdate() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSelectForUpdate() throws java.sql.SQLException { return false; }
    @Override public boolean supportsStoredProcedures() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSubqueriesInComparisons() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSubqueriesInExists() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSubqueriesInIns() throws java.sql.SQLException { return false; }
    @Override public boolean supportsSubqueriesInQuantifieds() throws java.sql.SQLException { return false; }
    @Override public boolean supportsCorrelatedSubqueries() throws java.sql.SQLException { return false; }
    @Override public boolean supportsUnion() throws java.sql.SQLException { return false; }
    @Override public boolean supportsUnionAll() throws java.sql.SQLException { return false; }
    @Override public boolean supportsOpenCursorsAcrossCommit() throws java.sql.SQLException { return false; }
    @Override public boolean supportsOpenCursorsAcrossRollback() throws java.sql.SQLException { return false; }
    @Override public boolean supportsOpenStatementsAcrossCommit() throws java.sql.SQLException { return false; }
    @Override public boolean supportsOpenStatementsAcrossRollback() throws java.sql.SQLException { return false; }
    @Override public int getMaxBinaryLiteralLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxCharLiteralLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxColumnNameLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxColumnsInGroupBy() throws java.sql.SQLException { return 0; }
    @Override public int getMaxColumnsInIndex() throws java.sql.SQLException { return 0; }
    @Override public int getMaxColumnsInOrderBy() throws java.sql.SQLException { return 0; }
    @Override public int getMaxColumnsInSelect() throws java.sql.SQLException { return 0; }
    @Override public int getMaxColumnsInTable() throws java.sql.SQLException { return 0; }
    @Override public int getMaxConnections() throws java.sql.SQLException { return 0; }
    @Override public int getMaxCursorNameLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxIndexLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxSchemaNameLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxProcedureNameLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxCatalogNameLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxRowSize() throws java.sql.SQLException { return 0; }
    @Override public boolean doesMaxRowSizeIncludeBlobs() throws java.sql.SQLException { return false; }
    @Override public int getMaxStatementLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxStatements() throws java.sql.SQLException { return 0; }
    @Override public int getMaxTableNameLength() throws java.sql.SQLException { return 0; }
    @Override public int getMaxTablesInSelect() throws java.sql.SQLException { return 0; }
    @Override public int getMaxUserNameLength() throws java.sql.SQLException { return 0; }
    @Override public int getDefaultTransactionIsolation() throws java.sql.SQLException { return 0; }
    @Override public boolean supportsTransactions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsTransactionIsolationLevel(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean supportsDataDefinitionAndDataManipulationTransactions() throws java.sql.SQLException { return false; }
    @Override public boolean supportsDataManipulationTransactionsOnly() throws java.sql.SQLException { return false; }
    @Override public boolean dataDefinitionCausesTransactionCommit() throws java.sql.SQLException { return false; }
    @Override public boolean dataDefinitionIgnoredInTransactions() throws java.sql.SQLException { return false; }
    @Override public java.sql.ResultSet getProcedures(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getProcedures"); }
    @Override public java.sql.ResultSet getProcedureColumns(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String p4) throws java.sql.SQLException { throw unsupported("getProcedureColumns"); }
    @Override public java.sql.ResultSet getTables(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String[] p4) throws java.sql.SQLException { throw unsupported("getTables"); }
    @Override public java.sql.ResultSet getSchemas() throws java.sql.SQLException { throw unsupported("getSchemas"); }
    @Override public java.sql.ResultSet getCatalogs() throws java.sql.SQLException { throw unsupported("getCatalogs"); }
    @Override public java.sql.ResultSet getTableTypes() throws java.sql.SQLException { throw unsupported("getTableTypes"); }
    @Override public java.sql.ResultSet getColumns(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String p4) throws java.sql.SQLException { throw unsupported("getColumns"); }
    @Override public java.sql.ResultSet getColumnPrivileges(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String p4) throws java.sql.SQLException { throw unsupported("getColumnPrivileges"); }
    @Override public java.sql.ResultSet getTablePrivileges(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getTablePrivileges"); }
    @Override public java.sql.ResultSet getBestRowIdentifier(java.lang.String p1, java.lang.String p2, java.lang.String p3, int p4, boolean p5) throws java.sql.SQLException { throw unsupported("getBestRowIdentifier"); }
    @Override public java.sql.ResultSet getVersionColumns(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getVersionColumns"); }
    @Override public java.sql.ResultSet getPrimaryKeys(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getPrimaryKeys"); }
    @Override public java.sql.ResultSet getImportedKeys(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getImportedKeys"); }
    @Override public java.sql.ResultSet getExportedKeys(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getExportedKeys"); }
    @Override public java.sql.ResultSet getCrossReference(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String p4, java.lang.String p5, java.lang.String p6) throws java.sql.SQLException { throw unsupported("getCrossReference"); }
    @Override public java.sql.ResultSet getTypeInfo() throws java.sql.SQLException { throw unsupported("getTypeInfo"); }
    @Override public java.sql.ResultSet getIndexInfo(java.lang.String p1, java.lang.String p2, java.lang.String p3, boolean p4, boolean p5) throws java.sql.SQLException { throw unsupported("getIndexInfo"); }
    @Override public boolean supportsResultSetType(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean supportsResultSetConcurrency(int p1, int p2) throws java.sql.SQLException { return false; }
    @Override public boolean ownUpdatesAreVisible(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean ownDeletesAreVisible(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean ownInsertsAreVisible(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean othersUpdatesAreVisible(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean othersDeletesAreVisible(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean othersInsertsAreVisible(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean updatesAreDetected(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean deletesAreDetected(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean insertsAreDetected(int p1) throws java.sql.SQLException { return false; }
    @Override public boolean supportsBatchUpdates() throws java.sql.SQLException { return false; }
    @Override public java.sql.ResultSet getUDTs(java.lang.String p1, java.lang.String p2, java.lang.String p3, int[] p4) throws java.sql.SQLException { throw unsupported("getUDTs"); }
    @Override public java.sql.Connection getConnection() throws java.sql.SQLException { return null; }
    @Override public boolean supportsSavepoints() throws java.sql.SQLException { return false; }
    @Override public boolean supportsNamedParameters() throws java.sql.SQLException { return false; }
    @Override public boolean supportsMultipleOpenResults() throws java.sql.SQLException { return false; }
    @Override public boolean supportsGetGeneratedKeys() throws java.sql.SQLException { return false; }
    @Override public java.sql.ResultSet getSuperTypes(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getSuperTypes"); }
    @Override public java.sql.ResultSet getSuperTables(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getSuperTables"); }
    @Override public java.sql.ResultSet getAttributes(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String p4) throws java.sql.SQLException { throw unsupported("getAttributes"); }
    @Override public boolean supportsResultSetHoldability(int p1) throws java.sql.SQLException { return p1 == java.sql.ResultSet.HOLD_CURSORS_OVER_COMMIT; }   // #691   // #349: as Connection.getHoldability
    @Override public int getResultSetHoldability() throws java.sql.SQLException { return java.sql.ResultSet.HOLD_CURSORS_OVER_COMMIT; }   // #691   // #349: 0 is no valid constant
    @Override public int getDatabaseMajorVersion() throws java.sql.SQLException { return 0; }
    @Override public int getDatabaseMinorVersion() throws java.sql.SQLException { return 0; }
    @Override public int getJDBCMajorVersion() throws java.sql.SQLException { return 0; }
    @Override public int getJDBCMinorVersion() throws java.sql.SQLException { return 0; }
    @Override public int getSQLStateType() throws java.sql.SQLException { return 0; }
    @Override public boolean locatorsUpdateCopy() throws java.sql.SQLException { return false; }
    @Override public boolean supportsStatementPooling() throws java.sql.SQLException { return false; }
    @Override public java.sql.RowIdLifetime getRowIdLifetime() throws java.sql.SQLException { return java.sql.RowIdLifetime.ROWID_UNSUPPORTED; }
    @Override public java.sql.ResultSet getSchemas(java.lang.String p1, java.lang.String p2) throws java.sql.SQLException { throw unsupported("getSchemas"); }
    @Override public boolean supportsStoredFunctionsUsingCallSyntax() throws java.sql.SQLException { return false; }
    @Override public boolean autoCommitFailureClosesAllResultSets() throws java.sql.SQLException { return false; }
    @Override public java.sql.ResultSet getClientInfoProperties() throws java.sql.SQLException { throw unsupported("getClientInfoProperties"); }
    @Override public java.sql.ResultSet getFunctions(java.lang.String p1, java.lang.String p2, java.lang.String p3) throws java.sql.SQLException { throw unsupported("getFunctions"); }
    @Override public java.sql.ResultSet getFunctionColumns(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String p4) throws java.sql.SQLException { throw unsupported("getFunctionColumns"); }
    @Override public java.sql.ResultSet getPseudoColumns(java.lang.String p1, java.lang.String p2, java.lang.String p3, java.lang.String p4) throws java.sql.SQLException { throw unsupported("getPseudoColumns"); }
    @Override public boolean generatedKeyAlwaysReturned() throws java.sql.SQLException { return false; }

    @Override public <T> T unwrap(Class<T> iface) throws SQLException {
        if (iface.isInstance(this)) return iface.cast(this);
        throw new SQLException("Not a wrapper for " + iface);
    }
    @Override public boolean isWrapperFor(Class<?> iface) { return iface.isInstance(this); }
}
