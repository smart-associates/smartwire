package biz.smartassociates.smartwire.jdbc;

import java.sql.ParameterMetaData;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.sql.Types;
import java.util.List;

/**
 * Offline checks for #137: the JDBC call escape becomes NPS CALL, parameters
 * shift past the {? = call} return value, OUT parameters other than the
 * return value are refused, and the _v_procedure ARGUMENTS text splits into
 * one type per argument.
 *
 * The live proof (CALL on NPS 7.2 and 11.2, return values, NULL, errors,
 * getProcedures/getProcedureColumns) is CallableE2E.
 */
public class CallableStatement137Test {

    private static int checks;

    public static void main(String[] args) throws Exception {
        // ---- escape rewrite ----
        rewrite("{call p(?, ?)}", "CALL p(?, ?)", false);
        rewrite("{? = call p(?)}", "CALL p(?)", true);
        rewrite("  { ?=CALL  SWTEST.ADMIN.P ( ? ) }  ", "CALL SWTEST.ADMIN.P ( ? )", true);
        rewrite("{call p}", "CALL p", false);
        rewrite("{Call \"Mixed\"..p('}')}", "CALL \"Mixed\"..p('}')", false);
        rewrite("call p(?)", "CALL p(?)", false);
        rewrite("? = call p(?)", "CALL p(?)", true);
        rewrite("{call p(1,\n 2)}", "CALL p(1,\n 2)", false);
        // Not an escape: sent as written.
        rewrite("EXEC p(?)", "EXEC p(?)", false);
        rewrite("SELECT p(?)", "SELECT p(?)", false);
        refused("braces without call", () -> SmartWireCallableStatement.rewrite("{select 1}"));
        refused("unterminated escape", () -> SmartWireCallableStatement.rewrite("{call p(?)"));
        refused("call with no name", () -> SmartWireCallableStatement.rewrite("{call }"));

        // ---- parameter binding with and without the return value ----
        SmartWireCallableStatement ret = new SmartWireCallableStatement(null, null, "{? = call p(?, ?)}");
        ret.registerOutParameter(1, Types.INTEGER);
        ret.setInt(2, 5);
        ret.setString(3, "it's");
        expect("? = call: parameter 2 is the first argument", ret.render(), "CALL p( 5, 'it''s')");
        refused("? = call: setting parameter 1 (the return value)", () -> ret.setInt(1, 1));
        try { ret.setInt(4, 1); fail("? = call: parameter 4 accepted"); }
        catch (SQLException e) { expect("? = call: range error names the caller's index",
            String.valueOf(e.getMessage().startsWith("Parameter index out of range: 4 (have 3")), "true"); }
        notSupported("? = call: OUT on an argument index", () -> ret.registerOutParameter(2, Types.INTEGER));
        refused("? = call: getter before execute", () -> ret.getInt(1));
        notSupported("? = call: getter on an argument index", () -> ret.getInt(2));
        ParameterMetaData pm = ret.getParameterMetaData();
        expect("? = call: parameter count includes the return value", String.valueOf(pm.getParameterCount()), "3");
        expect("? = call: parameter 1 is OUT", String.valueOf(pm.getParameterMode(1)),
            String.valueOf(ParameterMetaData.parameterModeOut));
        expect("? = call: parameter 2 is IN", String.valueOf(pm.getParameterMode(2)),
            String.valueOf(ParameterMetaData.parameterModeIn));

        SmartWireCallableStatement plain = new SmartWireCallableStatement(null, null, "{call p(?)}");
        plain.setLong(1, -1L);
        expect("call: parameter 1 is the first argument", plain.render(), "CALL p( -1)");
        notSupported("call: OUT parameter 1", () -> plain.registerOutParameter(1, Types.INTEGER));
        notSupported("call: named parameter", () -> plain.setInt("a", 1));
        notSupported("call: named getter", () -> plain.getInt("a"));
        expect("call: parameter count", String.valueOf(plain.getParameterMetaData().getParameterCount()), "1");

        // ---- _v_procedure ARGUMENTS ----
        args("()", List.of());
        args("(INTEGER, INTEGER)", List.of("INTEGER", "INTEGER"));
        args("(NUMERIC(10,2), CHARACTER VARYING(100))", List.of("NUMERIC(10,2)", "CHARACTER VARYING(100)"));
        args("(CHARACTER VARYING(ANY))", List.of("CHARACTER VARYING(ANY)"));
        args(null, List.of());

        // ---- sizes are digits only: a tool reads them with getInt ----
        expect("size NUMERIC(10,2)", String.valueOf(SmartWireDatabaseMetaData.sizeOf("NUMERIC(10,2)")), "10");
        expect("scale NUMERIC(10,2)", String.valueOf(SmartWireDatabaseMetaData.digitsOf("NUMERIC(10,2)")), "2");
        expect("size CHARACTER VARYING(ANY) is null",
            String.valueOf(SmartWireDatabaseMetaData.sizeOf("CHARACTER VARYING(ANY)")), "null");
        expect("size NUMERIC(ANY) is null", String.valueOf(SmartWireDatabaseMetaData.sizeOf("NUMERIC(ANY)")), "null");
        expect("size REFTABLE(DB.S.T) is null", String.valueOf(SmartWireDatabaseMetaData.sizeOf("REFTABLE(DB.S.T)")), "null");
        expect("size INTEGER is null", String.valueOf(SmartWireDatabaseMetaData.sizeOf("INTEGER")), "null");

        // ---- client-side column pattern ----
        expect("pattern % matches all", String.valueOf(SmartWireDatabaseMetaData.jdbcPattern("%")), "null");
        expect("pattern $_ matches $1",
            String.valueOf(SmartWireDatabaseMetaData.jdbcPattern("$_").matcher("$1").matches()), "true");
        expect("pattern RETURN\\_VALUE is literal",
            String.valueOf(SmartWireDatabaseMetaData.jdbcPattern("RETURN\\_VALUE").matcher("RETURNXVALUE").matches()), "false");
        expect("pattern match ignores case",
            String.valueOf(SmartWireDatabaseMetaData.jdbcPattern("return%").matcher("RETURN_VALUE").matches()), "true");

        System.out.println("CallableStatement137Test: " + checks + " checks passed");
    }

    interface Action { void run() throws Exception; }

    private static void rewrite(String in, String sql, boolean hasReturn) throws SQLException {
        SmartWireCallableStatement.Rewrite r = SmartWireCallableStatement.rewrite(in);
        expect("rewrite " + in.trim(), r.sql + " / " + r.hasReturn, sql + " / " + hasReturn);
    }

    private static void args(String in, List<String> want) {
        expect("arguments " + in, SmartWireDatabaseMetaData.splitArgs(in).toString(), want.toString());
    }

    /** The action must throw a SQLException that is not "feature not supported". */
    private static void refused(String what, Action a) {
        try { a.run(); } catch (SQLFeatureNotSupportedException e) {
            fail(what + ": got SQLFeatureNotSupportedException, want SQLException: " + e.getMessage());
        } catch (SQLException e) { pass(what + " (" + e.getMessage() + ")"); return; }
        catch (Exception e) { fail(what + ": got " + e); }
        fail(what + ": no exception");
    }

    private static void notSupported(String what, Action a) {
        try { a.run(); } catch (SQLFeatureNotSupportedException e) { pass(what + " (" + e.getMessage() + ")"); return; }
        catch (Exception e) { fail(what + ": got " + e); }
        fail(what + ": no exception");
    }

    private static void expect(String what, String got, String want) {
        if (!want.equals(got)) fail(what + ": got [" + got + "], want [" + want + "]");
        pass(what);
    }

    private static void pass(String what) { checks++; System.out.println("[ok] " + what); }

    private static void fail(String what) {
        System.out.println("[FAIL] " + what);
        System.exit(1);
    }

}
