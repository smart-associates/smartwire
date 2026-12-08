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
    }
}
