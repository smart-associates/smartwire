package biz.smartassociates.smartwire.jdbc;

import java.sql.Connection;
import java.sql.SQLException;

/**
 * CATALOG-AND-LOAD.md section 6: the connection methods of this driver that
 * JDBC has no standard method for. A connection of this driver (also a
 * pooled handle) gives it through {@code connection.unwrap(SmartWireSession.class)}.
 *
 * <p>The other items of section 6 have a JDBC form: {@code callproc} is a
 * {@link java.sql.CallableStatement}, {@code rownumber} is
 * {@link java.sql.ResultSet#getRow}, and {@code statusmessage} is
 * {@link SmartWireStatus#getStatusMessage}. {@code on_connect} is
 * {@link SmartWireDataSource#setOnConnect}.
 */
public interface SmartWireSession {

    /** The work of one transaction. It gets the connection that the caller holds (on a pool: the handle). */
    @FunctionalInterface
    interface Work<T> {
        T run(Connection connection) throws SQLException;
    }

    /**
     * Runs the work in one transaction and returns its result:
     * <pre>{@code
     * long n = conn.unwrap(SmartWireSession.class).transaction(c -> {
     *     try (Statement s = c.createStatement()) {
     *         s.executeUpdate("INSERT INTO T1 VALUES (1)");
     *         return (long) s.executeUpdate("DELETE FROM T2");
     *     }
     * });
     * }</pre>
     * The driver commits when the work returns. When the work throws, the
     * driver rolls back and throws the error of the work again; a failed
     * ROLLBACK is a WARNING in the log and a suppressed exception of that
     * error. When a statement of the work failed and the work caught the
     * error, NPS rolled the transaction back, so the end of the work throws
     * SQLSTATE 40000 and never reads as a commit.
     *
     * <p>Under auto-commit the driver switches auto-commit off for the work
     * and back on at its end. NPS has no savepoints: a nested call, and a
     * call while a transaction is open, throw SQLSTATE 25000 and send
     * nothing. Inside the work, {@code commit()}, {@code rollback()},
     * {@code setAutoCommit} and COMMIT, END, ROLLBACK or ABORT in SQL text
     * throw SQLSTATE 25000: only the end of the work ends the transaction.
     */
    <T> T transaction(Work<T> work) throws SQLException;
}
