package biz.smartassociates.smartwire.jdbc;

import java.nio.file.Path;
import java.sql.SQLDataException;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * CATALOG-AND-LOAD.md section 7: the bulk load of this driver. A connection
 * of this driver (also a pooled handle) gives it through
 * {@code connection.unwrap(SmartWireLoad.class)}.
 *
 * <pre>{@code
 * SmartWireLoad load = conn.unwrap(SmartWireLoad.class);
 * SmartWireLoad.Result r = load.loadRows("orders",
 *     List.of(new Object[]{1, "a"}, new Object[]{2, "b"}),
 *     new SmartWireLoad.Options().columns("id", "name"));
 * r.getInserted();   // 2, from the command tag of the INSERT
 *
 * load.loadCsv("orders", Path.of("/data/orders.csv"));
 * }</pre>
 *
 * <p>Each load is ONE statement, {@code INSERT INTO t (...) SELECT * FROM
 * EXTERNAL '<file>' (...) USING (...)}, from a private temporary client file
 * (a new directory with mode 0700 and a file with mode 0600, deleted in every
 * case), with the REMOTESOURCE handling of the driver. So the load works on
 * NPS 7.2 and NPS 11.2. During the statement the server may read only that
 * file and write its log files only into that directory; any other file
 * request and any unload fail the load.
 *
 * <p>Every rule is data: the file {@code bulk-load.json} in the jar (a
 * byte-equal copy of {@code smartwire-drivers/bulk-load.json}) gives the SQL,
 * the USING options, the type of a new column, the CSV reading of a value,
 * the encoding of a column and the escapes of a value.
 *
 * <p>Rules:
 * <ul>
 * <li>Names follow the SQL rules (section 5.1): a plain table, schema or
 *     column name, a key of a mapping row and a CSV header fold to the
 *     identifier case of the server, so {@code orders} loads ORDERS on an
 *     UPPERCASE server. A name in double quotes keeps its case, with
 *     {@code ""} for a quote inside. The SQL quotes every resolved name. The
 *     load refuses an empty quoted name, a plain name with a double quote
 *     or a '.' in it ({@code sales.orders}: give the schema, or quote the
 *     name), an incomplete quoted name, and two names that resolve to the
 *     same name, before any statement (SQLSTATE 42602).</li>
 * <li>{@link Result#getInserted} comes from the command tag of the INSERT,
 *     never from the number of rows sent. A load never drops a row in
 *     silence.</li>
 * <li>{@code maxErrors} 0 (the default): one bad row fails the whole load
 *     with {@link BadRowsException}, and nothing is inserted. {@code
 *     maxErrors} n: up to n bad rows are left out, and the result counts and
 *     names them.</li>
 * <li>The load runs in the caller's transaction. With auto-commit off the
 *     load never commits. Under auto-commit the load runs CREATE TABLE and
 *     the INSERT in one transaction of its own. A table that the load
 *     created does not stay after a failed load.</li>
 * </ul>
 */
public interface SmartWireLoad {

    /** The {@code create} rule: make a missing table, or refuse it. */
    enum Create { IF_MISSING, NEVER }

    /** The options of {@link #loadRows}. Each setter returns this object. */
    class Options {
        final List<String[]> columns = new ArrayList<>();
        String schema;
        Create create = Create.IF_MISSING;
        int maxErrors;
        int queryTimeout = -1;

        /**
         * The loaded columns, by name. For a new table, the type of each
         * column comes from the type rules of bulk-load.json (every value
         * counts). For an existing table, the table's types decide.
         */
        public Options columns(String... names) {
            for (String n : names) columns.add(new String[]{n, null});
            return this;
        }
        /** One column with the SQL type for a new table, for example {@code NUMERIC(12,2)}. */
        public Options column(String name, String sqlType) { columns.add(new String[]{name, sqlType}); return this; }
        /** The schema of the table; null (the default) is the current schema. */
        public Options schema(String schema) { this.schema = schema; return this; }
        /** IF_MISSING (the default) or NEVER. */
        public Options create(Create create) { this.create = create; return this; }
        /** The number of bad rows that the load may leave out; 0 (the default) fails on one bad row. */
        public Options maxErrors(int maxErrors) { this.maxErrors = maxErrors; return this; }
        /**
         * The query timeout in seconds of each statement of the load, as
         * {@link java.sql.Statement#setQueryTimeout}; 0 is no timeout. The
         * default is the connection's query timeout. At the timeout the driver
         * cancels the statement, reads the answer of the server to its end and
         * only then removes the temporary directory.
         */
        public Options queryTimeout(int seconds) { this.queryTimeout = seconds; return this; }
    }

    /** The options of {@link #loadCsv}: {@link Options} plus the CSV form. */
    class CsvOptions extends Options {
        boolean header = true;
        char delimiter = ',';
        Character quote = '"';

        /** true (the default): the first record names the columns. {@link #columns} replaces the names. */
        public CsvOptions header(boolean header) { this.header = header; return this; }
        /** The field delimiter: one character, not CR or LF (default ','). */
        public CsvOptions delimiter(char delimiter) { this.delimiter = delimiter; return this; }
        /** The quote character, or null for no quoting (default '"'). */
        public CsvOptions quote(Character quote) { this.quote = quote; return this; }
        @Override public CsvOptions columns(String... names) { super.columns(names); return this; }
        @Override public CsvOptions column(String name, String sqlType) { super.column(name, sqlType); return this; }
        @Override public CsvOptions schema(String schema) { super.schema(schema); return this; }
        @Override public CsvOptions create(Create create) { super.create(create); return this; }
        @Override public CsvOptions maxErrors(int maxErrors) { super.maxErrors(maxErrors); return this; }
        @Override public CsvOptions queryTimeout(int seconds) { super.queryTimeout(seconds); return this; }
    }

    /**
     * One row that the server logged as bad: the 1-based record of the load
     * file, the CSV line (loadCsv only, else 0), the column, the column type
     * and the reason that the server gave.
     */
    final class BadRow {
        private final long row, line;
        private final String column, type, reason;
        BadRow(long row, long line, String column, String type, String reason) {
            this.row = row; this.line = line; this.column = column; this.type = type; this.reason = reason;
        }
        public long getRow() { return row; }
        /** The CSV line of the row (loadCsv), else 0. */
        public long getLine() { return line; }
        public String getColumn() { return column; }
        public String getType() { return type; }
        public String getReason() { return reason; }
        @Override public String toString() {
            return "row " + row + (line > 0 ? " line " + line : "") + " (column " + column + ", " + type + "): " + reason;
        }
    }

    /** The result of a load. */
    final class Result {
        private final String table;
        private final long sent, inserted;
        private final boolean created;
        private final List<BadRow> badRows;
        Result(String table, long sent, long inserted, boolean created, List<BadRow> badRows) {
            this.table = table; this.sent = sent; this.inserted = inserted; this.created = created;
            this.badRows = Collections.unmodifiableList(new ArrayList<>(badRows));
        }
        /** The table as {@code "SCHEMA"."TABLE"}. */
        public String getTable() { return table; }
        /** The number of rows written to the load file. */
        public long getSent() { return sent; }
        /** The number of rows that the INSERT command tag reports. */
        public long getInserted() { return inserted; }
        /** sent - inserted. */
        public long getRejected() { return sent - inserted; }
        /** True when the load created the table. */
        public boolean isCreated() { return created; }
        /** The bad rows that the server logged. */
        public List<BadRow> getBadRows() { return badRows; }
        @Override public String toString() {
            return "Result[" + table + " sent=" + sent + " inserted=" + inserted + " rejected=" + getRejected()
                + " created=" + created + "]";
        }
    }

    /**
     * The server refused more rows than {@code maxErrors} allows (SQLSTATE
     * 22000). Nothing of the load stays: under auto-commit the load rolled
     * back; with auto-commit off the message says to call rollback().
     */
    final class BadRowsException extends SQLDataException {
        private static final long serialVersionUID = 1L;
        private final List<BadRow> badRows;
        private final long sent;
        BadRowsException(String message, List<BadRow> badRows, long sent, Throwable cause) {
            super(message, "22000", cause);
            this.badRows = Collections.unmodifiableList(new ArrayList<>(badRows));
            this.sent = sent;
        }
        /** The bad rows that the server logged. */
        public List<BadRow> getBadRows() { return badRows; }
        /** The number of rows that the load sent. */
        public long getSent() { return sent; }
    }

    /**
     * Loads rows from memory into a table. Each row is an {@code Object[]} or
     * a {@link List} (one value per loaded column), or a {@link java.util.Map}
     * from column name to value; with maps, the names are the keys of the
     * first row (use a LinkedHashMap for a fixed order), and every row must
     * have exactly these keys. The value types: null, Boolean, Byte, Short,
     * Integer, Long, BigInteger, BigDecimal, Float, Double, String,
     * java.sql.Date, LocalDate, java.sql.Time, LocalTime, java.sql.Timestamp,
     * LocalDateTime and byte[]. A value with a time zone, a timestamp with
     * nanoseconds and any other type are errors that name the row and the
     * column.
     */
    Result loadRows(String table, List<?> rows, Options options) throws SQLException;

    /** {@link #loadRows(String, List, Options)} with the default options. */
    default Result loadRows(String table, List<?> rows) throws SQLException {
        return loadRows(table, rows, new Options());
    }

    /**
     * Loads a CSV file (UTF-8; a BOM is removed) into a table. An unquoted
     * empty field is NULL; a quoted empty field ({@code ""}) is the empty
     * string. For a new table the type of each column comes from the text
     * rules and the type rules of bulk-load.json: the load reads EVERY row of
     * the file before it decides. The values go to the server as their CSV
     * text. A bad row names its CSV line.
     */
    Result loadCsv(String table, Path path, CsvOptions options) throws SQLException;

    /** {@link #loadCsv(String, Path, CsvOptions)} with the default options. */
    default Result loadCsv(String table, Path path) throws SQLException {
        return loadCsv(table, path, new CsvOptions());
    }
}
