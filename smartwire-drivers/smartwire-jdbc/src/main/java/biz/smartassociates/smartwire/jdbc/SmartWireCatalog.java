package biz.smartassociates.smartwire.jdbc;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * #956: the catalog lists and the DDL reconstruction of this driver. A
 * connection of this driver (also a pooled handle) gives it through
 * {@code connection.unwrap(SmartWireCatalog.class)}.
 *
 * <p>The queries and the DDL rules are data: the driver reads them from its
 * copy of {@code catalog-queries.json}, which every SmartWire driver ships.
 *
 * <p>Names (CATALOG-AND-LOAD.md 5.1): each named method reads a name the
 * way an SQL statement reads it. A plain name folds to the identifier case
 * of the server ({@link #getIdentifierCase}), so {@code exportDdl("admin",
 * null, null)} exports the schema ADMIN on an UPPERCASE server. A name in
 * double quotes keeps its case: {@code "\"MixedCase\""} finds MixedCase, and
 * {@code ""} inside is one quote. A {@code ...Pattern} argument is a LIKE
 * pattern with the same rule; null matches every name. A {@code database}
 * argument of null is the current database. Only {@link #catalogQuery}
 * does not fold: it takes a name as NPS stores it.
 *
 * <p>The lists come back as a {@link ResultSet} that the driver holds in
 * memory, as the result sets of {@link java.sql.DatabaseMetaData} do. The
 * column names are the lower-case names of the file (for example
 * {@code allocated_bytes}), and each column has the type that the server
 * gave. An empty list is a valid answer. A failed catalog read is an
 * error, never an empty list.
 *
 * <p>An object that does not exist (SQLSTATE 42704), and an object that
 * the rules cannot rebuild (SQLSTATE 0A000, for example a fixed-length
 * external table), are errors. The DDL methods never return empty or
 * partial DDL.
 */
public interface SmartWireCatalog {
    /**
     * The object kinds that {@link #getDdl} knows on this server: table,
     * view, procedure, synonym, sequence and external_table.
     */
    List<String> getDdlKinds() throws SQLException;

    /**
     * The DDL of one object of the current database, as one text. Each
     * statement ends with ';', and a line feed separates two statements.
     * kind is one of {@link #getDdlKinds}, for example {@code "table"} or
     * {@code "external_table"}. For a procedure, use the form with
     * {@code arguments}.
     */
    String getDdl(String kind, String schema, String name) throws SQLException;

    /**
     * The DDL statements of one object, in the order to run them.
     * {@code database}: null is the current database. {@code arguments}:
     * only for a procedure, the argument list as the catalog stores it, for
     * example {@code (INTEGER, CHARACTER VARYING(10))}; else null.
     */
    List<String> getDdlStatements(String kind, String database, String schema, String name, String arguments) throws SQLException;

    /**
     * The DDL of every object of one schema, as statements in the order to
     * run them. The order is data (ddl.export of the file): sequences,
     * tables, external tables, views, procedures, synonyms. Views follow
     * their creation order, so a view that reads another view comes after
     * it. The export covers these six kinds only: functions, aggregates,
     * libraries and materialized views are not exported.
     *
     * @param schema   the schema as SQL reads it ({@code admin} is ADMIN on
     *                 an UPPERCASE server). A schema that does not exist is
     *                 an error (42704), never an empty list.
     * @param database null for the current database
     * @param objects  null for every kind, or a list of kinds such as
     *                 {@code List.of("table", "view")} (any case). An empty
     *                 list and a kind with no export rule are errors.
     * @throws SQLException when a rule refuses an object (for example a
     *                 TEMP TABLE or a compressed external table): the message
     *                 names the object, and nothing is returned. A schema
     *                 with no object gives an empty list.
     */
    List<String> exportDdl(String schema, String database, List<String> objects) throws SQLException;

    /**
     * Runs the catalog query {@code key} of the file with its named
     * parameters (null values take the default of the file). A query row
     * that a later file adds works with no new code. A query whose empty
     * answer means "no such object" raises 42704 when it finds no row.
     */
    ResultSet catalogQuery(String key, Map<String, ?> params) throws SQLException;

    /**
     * The identifier case of the server ({@code UPPERCASE} on a default NPS),
     * read once for each connection with the query {@code identifier_case}
     * of the file. A value with no active identifier_folds row is an error.
     */
    String getIdentifierCase() throws SQLException;

    /**
     * A name as an SQL statement reads it (CATALOG-AND-LOAD.md 5.1): a plain
     * name folds to the identifier case of the server ({@code admin} gives
     * {@code ADMIN}), and a name in double quotes keeps its case without the
     * quotes ({@code "\"O'Brien\""} gives {@code O'Brien}). The fold works on
     * each character on its own: {@code straße} gives {@code STRAßE}, as NPS
     * stores it. A quoted name that does not end, or that holds a lone
     * double quote, is an error (HY024). null gives null.
     */
    default String foldName(String name) throws SQLException {
        return CatalogQueries.foldName(CatalogQueries.shipped(), this::getIdentifierCase, name);
    }

    /**
     * The storage of each table and external table: allocated_bytes,
     * used_bytes and skew. They are NULL for a table with no data on disk:
     * NULL means "no storage", never 0.
     */
    default ResultSet getTableSizes(String database, String schemaPattern, String tablePattern, boolean includeSystem) throws SQLException {
        return named("table_sizes", params("database", database, "schema_pattern", schemaPattern,
            "table_pattern", tablePattern, "min_objid", includeSystem ? 0 : null));
    }

    /**
     * The sessions. A user without the ADMIN privilege sees only some
     * sessions: a short list is a valid answer, not an error.
     */
    default ResultSet getSessions(String userPattern, String databasePattern) throws SQLException {
        return named("sessions", params("user_pattern", userPattern, "database_pattern", databasePattern));
    }

    /** The queries that run now. An empty list is a valid answer. */
    default ResultSet getRunningQueries() throws SQLException {
        return named("running_queries", params());
    }

    /**
     * The recent queries, newest first. NPS keeps only the recent ones. For
     * a user without the ADMIN privilege, NPS gives the rows of other users
     * with qh_user, qh_database and qh_sql NULL; a pattern skips them.
     */
    default ResultSet getQueryHistory(String userPattern, String databasePattern) throws SQLException {
        return named("query_history", params("user_pattern", userPattern, "database_pattern", databasePattern));
    }

    /** The users. Without the ADMIN privilege: only the own user. */
    default ResultSet getUsers(String userPattern) throws SQLException {
        return named("users", params("user_pattern", userPattern));
    }

    /** The groups that the user may see. */
    default ResultSet getGroups(String groupPattern) throws SQLException {
        return named("groups", params("group_pattern", groupPattern));
    }

    /** The (groupname, username) pairs of the groups. */
    default ResultSet getGroupMembers(String groupPattern, String userPattern) throws SQLException {
        return named("group_members", params("group_pattern", groupPattern, "user_pattern", userPattern));
    }

    /**
     * The user-defined functions, one row for each signature.
     * includeSystem also lists the built-in functions.
     */
    default ResultSet getFunctions(String database, String schemaPattern, String functionPattern, boolean includeSystem) throws SQLException {
        return named("functions", params("database", database, "schema_pattern", schemaPattern,
            "function_pattern", functionPattern, "min_objid", includeSystem ? 0 : null));
    }

    /**
     * The user-defined aggregates, one row for each signature.
     * includeSystem also lists the built-in aggregates.
     */
    default ResultSet getAggregates(String database, String schemaPattern, String aggregatePattern, boolean includeSystem) throws SQLException {
        return named("aggregates", params("database", database, "schema_pattern", schemaPattern,
            "aggregate_pattern", aggregatePattern, "min_objid", includeSystem ? 0 : null));
    }

    /**
     * A search across the object types of a database: tables, external
     * tables, views, sequences, synonyms, procedures and more (objtype).
     */
    default ResultSet getObjects(String database, String schemaPattern, String objectPattern, String objtypePattern,
                                 boolean includeSystem) throws SQLException {
        return named("objects", params("database", database, "schema_pattern", schemaPattern,
            "object_pattern", objectPattern, "objtype_pattern", objtypePattern, "min_objid", includeSystem ? 0 : null));
    }

    /**
     * The plain views only (objtype VIEW): never a materialized, system or
     * management view. exportDdl lists the views with this query.
     */
    default ResultSet getPlainViews(String database, String schemaPattern, String viewPattern) throws SQLException {
        return named("plain_views", params("database", database, "schema_pattern", schemaPattern, "view_pattern", viewPattern));
    }

    /**
     * The options of one external table: one row with dataobject and each
     * option of the USING clause. No such external table is an error
     * (42704). schema and name are names, not patterns.
     */
    default ResultSet getExternalTable(String database, String schema, String name) throws SQLException {
        return named("external_table", params("database", database, "schema", schema, "relation", name));
    }

    /**
     * A named method: each name and LIKE pattern of the parameters folds as
     * the file says (identifier_folds), then the query runs. catalogQuery
     * alone does not fold.
     */
    private ResultSet named(String key, Map<String, Object> params) throws SQLException {
        return catalogQuery(key, CatalogQueries.foldParams(CatalogQueries.shipped(), params, this::getIdentifierCase));
    }

    /** The named parameters of a catalog query, in order. A null value takes the default of the file. */
    private static Map<String, Object> params(Object... kv) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i < kv.length; i += 2) m.put((String) kv[i], kv[i + 1]);
        return m;
    }
}
