package biz.smartassociates.smartwire.jdbc;

/**
 * Offline checks for #161: setMaxRows appends a top-level LIMIT only to one
 * SELECT or WITH statement that has no top-level LIMIT or OFFSET. Every
 * other SQL is sent as written. The live proof is MaxRowsE2E.
 */
public class MaxRows161Test {
    private static int checks;

    public static void main(String[] args) {
        same("no limit set", "SELECT * FROM t", 0);
        rw("plain select", "SELECT * FROM t", "SELECT * FROM t\nLIMIT 200");
        rw("lower case", "select a from t order by a", "select a from t order by a\nLIMIT 200");
        rw("trailing ;", "SELECT 1;", "SELECT 1\nLIMIT 200;");
        rw("trailing ; and newline", "SELECT 1 ;\n", "SELECT 1 \nLIMIT 200;\n");
        rw("trailing line comment", "SELECT 1 -- note", "SELECT 1 -- note\nLIMIT 200");
        rw("comment after ;", "SELECT 1; -- done", "SELECT 1\nLIMIT 200; -- done");
        rw("leading comments", "/* x */ -- y\nSELECT 1", "/* x */ -- y\nSELECT 1\nLIMIT 200");
        rw("the user's DBeaver query", "SELECT NPSID, \"USAGE\"\nFROM HISTDB.HISTUSR.\"$hist_column_access_3\" ",
            "SELECT NPSID, \"USAGE\"\nFROM HISTDB.HISTUSR.\"$hist_column_access_3\" \nLIMIT 200");
        rw("LIMIT in a subquery", "SELECT * FROM (SELECT a FROM t LIMIT 5) s", "SELECT * FROM (SELECT a FROM t LIMIT 5) s\nLIMIT 200");
        rw("WITH ... SELECT", "WITH x AS (SELECT 1 AS a LIMIT 3) SELECT a FROM x", "WITH x AS (SELECT 1 AS a LIMIT 3) SELECT a FROM x\nLIMIT 200");
        rw("UNION", "SELECT 1 UNION SELECT 2", "SELECT 1 UNION SELECT 2\nLIMIT 200");
        rw("parenthesised first select", "(SELECT 1) UNION (SELECT 2)", "(SELECT 1) UNION (SELECT 2)\nLIMIT 200");
        rw("limit inside strings and comments", "SELECT 'LIMIT 5; x', \"limit\" FROM t /* LIMIT 9 */",
            "SELECT 'LIMIT 5; x', \"limit\" FROM t /* LIMIT 9 */\nLIMIT 200");
        rw("escaped quote", "SELECT 'it''s' FROM t", "SELECT 'it''s' FROM t\nLIMIT 200");
        same("has LIMIT", "SELECT * FROM t LIMIT 500", 200);
        same("has LIMIT ALL", "SELECT * FROM t LIMIT ALL", 200);
        same("has OFFSET", "SELECT * FROM t OFFSET 10", 200);
        same("lower-case limit", "select * from t limit 10;", 200);
        same("two statements", "SELECT 1; SELECT 2", 200);
        same("statement after ; starting with (", "SELECT 1; (SELECT 2)", 200);
        same("statement after ; starting with a quote", "SELECT 1; 'x'", 200);
        same("double ;", "SELECT 1;;", 200);
        same("INSERT ... SELECT", "INSERT INTO t SELECT * FROM s", 200);
        same("CALL", "CALL p(1)", 200);
        same("EXPLAIN", "EXPLAIN SELECT 1", 200);
        same("SHOW", "SHOW ALL", 200);
        same("SET", "SET x = 1", 200);
        same("empty", "", 200);
        same("blank", "  \n", 200);
        same("comment only", "-- nothing", 200);
        same("unterminated quote", "SELECT 'x", 200);
        same("unterminated comment", "SELECT 1 /* x", 200);
        same("unbalanced parentheses", "SELECT (1", 200);
        same("null", null, 200);
        // review: statements that write data, and text the lexer is not certain of
        same("SELECT ... INTO", "SELECT * INTO newt FROM big", 200);
        same("WITH ... INSERT", "WITH x AS (SELECT 1 AS a) INSERT INTO t SELECT a FROM x", 200);
        same("WITH ... DELETE", "WITH x AS (SELECT 1) DELETE FROM t", 200);
        same("backslash in quoted text", "SELECT 'it\\'s; x' FROM t", 200);
        // #185: block comments nest, as on the server; the ';' is inside the comment.
        rw("nested block comment", "SELECT 1 /* a /* b */ ; c */", "SELECT 1 /* a /* b */ ; c */\nLIMIT 200");
        rw("INTO inside a subquery string is fine", "SELECT 'INSERT INTO' FROM t", "SELECT 'INSERT INTO' FROM t\nLIMIT 200");
        rw("CRLF line ends", "SELECT 1\r\n-- c\r\n", "SELECT 1\r\n-- c\r\n\nLIMIT 200");
        // #203 review: the backslash check of a literal scans only that literal.
        // 100 000 literals: a scan to the end of the SQL per literal took minutes.
        StringBuilder in = new StringBuilder("SELECT a FROM t WHERE b IN ('x'");
        for (int i = 0; i < 100_000; i++) in.append(", 'v").append(i).append('\'');
        in.append(")");
        // One warm-up run (JIT), then the best of 3 runs: CI runners share a
        // host, and one run alone can exceed the limit under load. The old
        // scan was quadratic (2 s and more), so the limit still catches it.
        String sql = in.toString();
        String out = MaxRows.apply(sql, 200);
        double sec = Double.MAX_VALUE;
        for (int run = 0; run < 3; run++) {
            long t0 = System.nanoTime();
            out = MaxRows.apply(sql, 200);
            sec = Math.min(sec, (System.nanoTime() - t0) / 1e9);
        }
        expect("long IN list: rewritten", out.endsWith(")\nLIMIT 200") ? "ok" : out.substring(out.length() - 20), "ok");
        expect("long IN list: linear time (" + sec + " s; the old scan took 2 s here)", sec < 0.5 ? "ok" : "slow", "ok");
        System.out.println("MaxRows161Test: " + checks + " checks passed");
    }

    static void rw(String what, String in, String want) { expect(what, MaxRows.apply(in, 200), want); }
    static void same(String what, String in, int max) { expect(what + " (unchanged)", MaxRows.apply(in, max), in); }

    static void expect(String what, String got, String want) {
        if (want == null ? got != null : !want.equals(got)) {
            System.out.println("[FAIL] " + what + ": got [" + got + "], want [" + want + "]");
            System.exit(1);
        }
        checks++;
        System.out.println("[ok] " + what);
    }
}
