package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;
import java.util.List;

/**
 * #956: DDL reconstruction from the catalog. A connection of this driver
 * (also a pooled handle) gives it through
 * {@code connection.unwrap(SmartWireCatalog.class)}.
 *
 * <p>The queries and the DDL rules are data: the driver reads them from its
 * copy of {@code catalog-queries.json}, which every SmartWire driver ships.
 * A name is the name as NPS stores it: an unquoted name is upper case, a
 * quoted name keeps its case. The driver does not fold the case.
 *
 * <p>A failed catalog read, an object that does not exist, and an object
 * that the rules cannot rebuild (for example an external table) are errors.
 * The methods never return empty DDL.
 */
public interface SmartWireCatalog {
    /** The object kinds that {@link #getDdl} knows on this server (for example table, view, procedure, synonym, sequence). */
    List<String> getDdlKinds() throws SQLException;

    /**
     * The DDL of one object of the current database, as one text. Each
     * statement ends with ';', and a line feed separates two statements.
     * For a procedure, use the form with {@code arguments}.
     */
    String getDdl(String kind, String schema, String name) throws SQLException;

    /**
     * The DDL statements of one object, in the order to run them.
     * {@code database}: null is the current database. {@code arguments}:
     * only for a procedure, the argument list as the catalog stores it, for
     * example {@code (INTEGER, CHARACTER VARYING(10))}; else null.
     */
    List<String> getDdlStatements(String kind, String database, String schema, String name, String arguments) throws SQLException;
}
