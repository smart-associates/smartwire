package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLDataException;
import java.sql.SQLException;
import java.sql.SQLIntegrityConstraintViolationException;
import java.sql.SQLSyntaxErrorException;
import java.sql.SQLTransactionRollbackException;
import java.util.regex.Pattern;

/**
 * #349: a SQLSTATE for a server error. NPS sends an error as text only
 * ("ERROR:  relation does not exist ..."), with no SQLSTATE field, so the
 * driver gave state null and code 0. Tools and Spring classify an error on
 * its SQLSTATE, so a null state made every error "unknown".
 *
 * The rules are an ordered table: the first pattern that matches the server
 * text gives the state. Each pattern copies a text that NPS 7.2 and 11.2
 * sent (lab, 2026-12-08). A server error that no rule matches gets HY000
 * (general error), never null. The SQLException subclass follows the class
 * of the state (42 syntax, 22 data, 23 integrity, 40 rollback).
 */
final class SqlStates {
    private SqlStates() { }

    /** The rule table: {pattern, SQLSTATE}. First match wins. */
    static final Object[][] RULES = {
        {"expecting a keyword|found \".*\" \\(at char \\d+\\)|syntax error", "42601"},
        {"relation does not exist", "42P01"},
        {"Attribute '.*' not found", "42703"},
        {"Function '.*' does not exist", "42883"},
        {"already exists", "42710"},
        {"Permission denied|permission denied", "42501"},
        {"not permitted in read-only session", "25006"},
        {"Divide by 0|division by zero", "22012"},
        {"pg_atoi: error in|can't parse|invalid input syntax", "22P02"},
        {"out of range", "22003"},
        {"too large for column|value too long", "22001"},
        {"cannot contain null values|violates not-null", "23502"},
    };
    private static final Pattern[] COMPILED = new Pattern[RULES.length];
    static {
        for (int i = 0; i < RULES.length; i++) COMPILED[i] = Pattern.compile((String) RULES[i][0]);
    }

    /** The SQLSTATE for a server error text; HY000 when no rule matches. */
    static String of(String serverText) {
        String t = serverText == null ? "" : serverText;
        for (int i = 0; i < COMPILED.length; i++)
            if (COMPILED[i].matcher(t).find()) return (String) RULES[i][1];
        return "HY000";
    }

    /** A SQLException of the subclass that matches the state of the server text. */
    static SQLException exception(String message, String serverText, Throwable cause) {
        // #1064: the late answer of a cancel request that the next statement
        // found first. The server cancelled, so the state is 57014.
        if (cause instanceof biz.smartassociates.smartwire.jdbc.proto.WireConnection.LateCancelAbort)
            return new SQLException(message, "57014", cause);
        String s = of(serverText);
        switch (s.substring(0, 2)) {
            case "42": return new SQLSyntaxErrorException(message, s, cause);
            case "22": return new SQLDataException(message, s, cause);
            case "23": return new SQLIntegrityConstraintViolationException(message, s, cause);
            case "40": return new SQLTransactionRollbackException(message, s, cause);
            default:   return new SQLException(message, s, cause);
        }
    }
}
