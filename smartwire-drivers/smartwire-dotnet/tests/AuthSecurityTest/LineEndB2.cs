using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// Batch B2, must-fix first (CATALOG-AND-LOAD.md 5.1 item 9): NPS ends a
// "--" comment at the first CR OR LF (proven live on NPS 7.2 and 11.2:
// 'SELECT 1 AS a --x' CR ', 2 AS b' returns two columns). Every statement
// scanner of the driver must read the text the same way, else code after a
// bare CR looks like comment to the driver and like SQL to the server.
// One check (at least) for each scanner: the DDL fragment check
// (SqlText.CodePositions), the @name scanner (SmartWireCommand.Scan), the
// statement splitter (StatementParts), the first-keyword scan (KeywordFrom),
// the blank-part check (IsBlankOrComment), the INTO TEMP check (HasIntoTemp)
// and the REMOTESOURCE rewrite.
internal static class LineEndB2
{
    static string R(string sql, params (string, object?)[] ps)
    {
        var c = new SmartWireCommand { CommandText = sql };
        var pc = (SmartWireParameterCollection)c.Parameters;
        foreach (var (n, v) in ps) pc.AddWithValue(n, v);
        return c.Render();
    }

    static bool Throws(Action a)
    {
        try { a(); return false; } catch (SmartWireException) { return true; }
    }

    public static void Run()
    {
        QuotedSetName();
        // (a) The DDL fragment check: a ';' after a bare CR is code.
        // The refusal must name the ';': a check that waits for LF reads the
        // whole rest as comment and refuses for the wrong reason (a comment
        // at the end), and then 'x --c CR ; DROP TABLE t' + LF would pass.
        string? why = null;
        try { CatalogQueries.CheckFragment("f", "x --c\r; DROP TABLE t", false); }
        catch (SmartWireException e) { why = e.Message; }
        T.Check(why != null && why.Contains("holds a ';'"),
            $"fragment check: 'x --c CR ; DROP TABLE t' must be refused for its ';' (got: {why})");
        string? why2 = null;
        try { CatalogQueries.CheckFragment("f", "x --c\r; DROP TABLE t\n", false); }
        catch (SmartWireException e) { why2 = e.Message; }
        T.Check(why2 != null && why2.Contains("holds a ';'"),
            $"fragment check: 'x --c CR ; DROP TABLE t LF' must be refused for its ';' (got: {why2})");
        T.Check(Throws(() => CatalogQueries.CheckFragment("f", "x --c\r", false)) == false,
            "fragment check: a '--' comment that ends at a CR is complete");

        // (b) The @name scanner: a placeholder after '--c' CR is bound.
        string b = R("SELECT 1 --c\r, @x", ("@x", "v"));
        T.Check(b == "SELECT 1 --c\r, 'v'", $"@name after '--c' CR must be bound: {b}");
        string b2 = R("SELECT 1 --c @x\r\n, @x", ("@x", "v"));
        T.Check(b2 == "SELECT 1 --c @x\r\n, 'v'", $"@name before the CR stays comment, after it binds: {b2}");

        // (c) The injection case. The server reads "--'" as a comment that
        // ends at the CR, then ", '" opens a literal that runs past the LF
        // and never ends. A driver that ends the comment at LF only would
        // bind @x as a separate literal, and the value would land inside
        // the server's literal context. The driver must refuse, exactly as
        // the server reads the text, and send nothing.
        bool injectionRefused = false;
        string? rendered = null;
        try { rendered = R("SELECT 1 --'\r, '\n @x", ("@x", "') OR 1=1 --")); }
        catch (SmartWireException e) { injectionRefused = e.Message.Contains("unterminated string literal"); }
        T.Check(injectionRefused && rendered is null,
            $"injection \"SELECT 1 --'\\r, '\\n @x\" must be refused as an unterminated literal, not bound (rendered: {rendered})");

        // The statement splitter and the first-keyword scan: the SET
        // DATESTYLE guard sees a statement after a bare CR.
        T.Check(SmartWireConnection.SetsDatestyle("SELECT 1 --c\r; SET DATESTYLE TO 'SQL'"),
            "DATESTYLE guard: a SET DATESTYLE after '--c' CR ';' must be found (splitter)");
        T.Check(SmartWireConnection.SetsDatestyle("SET --c\rDATESTYLE TO 'SQL'"),
            "DATESTYLE guard: SET '--c' CR DATESTYLE must be found (keyword scan)");
        T.Check(SmartWireConnection.FirstKeyword("--c\rCOMMIT") == "COMMIT",
            "first keyword: '--c' CR COMMIT is COMMIT");

        // The transaction text check reads the statement keywords.
        var kws = SmartWireConnection.StatementKeywords("SELECT 1 --c\r; COMMIT");
        T.Check(kws.Count == 2 && kws[1] == "COMMIT",
            $"statement keywords: the COMMIT after '--c' CR ';' is a statement ({string.Join(",", kws)})");

        // The blank-part check: code after a bare CR is a statement, so the
        // text does not end with ';'.
        T.Check(!SmartWireConnection.EndsWithSeparator("SELECT 1; --c\rSELECT 2"),
            "blank part: 'SELECT 1; --c CR SELECT 2' does not end with ';'");
        T.Check(SmartWireConnection.EndsWithSeparator("SELECT 1; --c\r"),
            "blank part: 'SELECT 1; --c CR' ends with ';'");

        // The pool's session-change check: INTO TEMP after a bare CR.
        T.Check(SmartWireConnection.ChangesSession("SELECT 1 --c\rINTO TEMP t1 FROM t0"),
            "session change: SELECT '--c' CR INTO TEMP is a change");

        // The REMOTESOURCE rewrite: the option after a bare CR is code.
        string rs = RemoteSource.Rewrite("INSERT INTO t SELECT * FROM EXTERNAL 'f' --c\rUSING (REMOTESOURCE 'dotnet')")!;
        T.Check(rs.EndsWith("REMOTESOURCE 'odbc')"), $"REMOTESOURCE after '--c' CR must be rewritten: {rs}");
    }

    // QUOTED SET NAME (review of #1126): SET "DATESTYLE" and SET "datestyle"
    // change the DateStyle on NPS too, so the guard must refuse them.
    static void QuotedSetName()
    {
        foreach (var q in new[] { "SET \"DATESTYLE\" TO 'SQL'", "SET \"datestyle\" TO 'SQL'", "SET SESSION \"DateStyle\" TO 'SQL'",
                                  "SET /*c*/ \"datestyle\" = 'SQL'", "SELECT 1; SET \"datestyle\" TO 'SQL'" })
            T.Check(SmartWireConnection.SetsDatestyle(q), $"B2 quoted SET name: refused: {q}");
        foreach (var q in new[] { "SET \"datestyle2\" TO 'x'", "SET \"date\"\"style\" TO 'x'", "SELECT '\"datestyle\"'",
                                  "SET \"session\" TO 1", "SET \"datestyle" })
            T.Check(!SmartWireConnection.SetsDatestyle(q), $"B2 quoted SET name: not refused: {q}");
        // Through the command: refused before any byte is sent.
        using var f = new LoadNps();
        using var c = f.Open();
        int before;
        lock (f.Sql) before = f.Sql.Count;
        using var cmd = c.CreateCommand();
        cmd.CommandText = "SET \"datestyle\" TO 'SQL'";
        Exception? e = null;
        try { cmd.ExecuteNonQuery(); } catch (Exception x) { e = x; }
        int after;
        lock (f.Sql) after = f.Sql.Count;
        T.Check(e is SmartWireException && e.Message.StartsWith("SET DATESTYLE is refused", StringComparison.Ordinal) && after == before,
            $"B2 quoted SET name: the command refuses it before the send: {e?.Message}");
    }
}
