using SmartAssociates.SmartWire;

// (#290) The statement splitter, IsBlankOrComment and FirstKeyword.
//   1. Nested /* */ comments: a comment ends at its matching "*/".
//   2. CREATE PROCEDURE bodies (BEGIN_PROC .. END_PROC) are one statement.
//   3. A repeated key spelled with U+212A (Kelvin sign) gives a
//      SmartWireException, not an InvalidOperationException.
internal static class Split290
{
    private static string Kw(string sql) => string.Join(",", SmartWireConnection.StatementKeywords(sql));

    public static void Run()
    {
        // 1. Nested comments.
        T.Check(Kw("/* /* x */ COMMIT; */ ROLLBACK") == "ROLLBACK",
            "#290 1: a COMMIT inside a nested comment is no statement: " + Kw("/* /* x */ COMMIT; */ ROLLBACK"));
        T.Check(Kw("/* a /* b */ c; */ COMMIT") == "COMMIT",
            "#290 1: a ';' inside a nested comment does not split: " + Kw("/* a /* b */ c; */ COMMIT"));
        T.Check(Kw("/* /* x */ */") == "", "#290 1: a nested comment only is no statement: " + Kw("/* /* x */ */"));
        T.Check(SmartWireConnection.FirstKeyword("/* /* x */ COMMIT */ ROLLBACK") == "ROLLBACK",
            "#290 1: FirstKeyword counts comment depth");
        T.Check(SmartWireConnection.FirstKeyword("/* /* x */ COMMIT") == "",
            "#290 1: FirstKeyword of an unclosed nested comment is empty");

        // 2. Procedure bodies.
        string proc = "CREATE OR REPLACE PROCEDURE p() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC "
                    + "BEGIN a := 1; COMMIT; RETURN 1; END; END_PROC";
        T.Check(SmartWireConnection.FirstKeyword("END_PROC") == "END_PROC", "#290 2: END_PROC is not END");
        T.Check(SmartWireConnection.FirstKeyword("BEGIN_PROC") == "BEGIN_PROC", "#290 2: BEGIN_PROC is not BEGIN");
        T.Check(Kw(proc) == "CREATE", "#290 2: a CREATE PROCEDURE is one statement: " + Kw(proc));
        T.Check(Kw(proc + "; COMMIT") == "CREATE,COMMIT", "#290 2: a statement after the procedure is seen: " + Kw(proc + "; COMMIT"));
        T.Check(Kw("create procedure p() language nzplsql as begin_proc begin x; end; end_proc;select 1") == "CREATE,SELECT",
            "#290 2: lower case, no space after the semicolon");
        T.Check(Kw("BEGIN; SELECT 1; COMMIT") == "BEGIN,SELECT,COMMIT", "#290 2: plain BEGIN and COMMIT still count");
        T.Check(Kw("SELECT 'BEGIN_PROC'; COMMIT") == "SELECT,COMMIT", "#290 2: a quoted BEGIN_PROC is not a body");

        // 3. Kelvin sign key (U+212A lower-cases to 'k').
        string kelvin = "Kerberos";
        Exception? ex = null;
        try { SmartWireConnection.Parse("Kerberos=false;" + kelvin + "=true"); }
        catch (Exception e) { ex = e; }
        T.Check(ex is SmartWireException && ex.Message.Contains("'Kerberos' is given twice"),
            "#290 3: a repeated Kelvin-spelled key gives SmartWireException: " + (ex?.GetType().Name ?? "none") + " " + ex?.Message);
    }
}
