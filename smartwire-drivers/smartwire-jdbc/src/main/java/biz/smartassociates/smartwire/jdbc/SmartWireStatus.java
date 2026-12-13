package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;

/**
 * CATALOG-AND-LOAD.md section 6 ({@code statusmessage}): the command tag of
 * the server, which JDBC has no standard method for. A statement of this
 * driver (also one of a pooled handle) gives it through
 * {@code statement.unwrap(SmartWireStatus.class)}.
 */
public interface SmartWireStatus {
    /**
     * The last command tag of the last execute of this statement, as the
     * server sent it: for example {@code INSERT 0 5}, {@code UPDATE 3},
     * {@code SELECT} or {@code CREATE TABLE}. For a text with more than one
     * statement it is the tag of the last statement. null before the first
     * execute, after a failed execute, after executeBatch, and while a row
     * set streams (the tag comes at the end of the rows).
     */
    String getStatusMessage() throws SQLException;
}
