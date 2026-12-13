using SmartAssociates.SmartWire;

// (#80) The @name scanner must skip -- and block comments, "..." identifiers
// and '' escapes, so a bound value stays one literal. Render() is internal.
internal static class Lexer80
{
    static string R(string sql, params (string, object?)[] ps)
    {
        var c = new SmartWireCommand { CommandText = sql };
        var pc = (SmartWireParameterCollection)c.Parameters;
        foreach (var (n, v) in ps) pc.AddWithValue(n, v);
        return c.Render();
    }

    static bool Throws(string sql)
    {
        try { R(sql, ("@x", "x")); return false; } catch (SmartWireException) { return true; }
    }

    public static void Run()
    {
        const string inj = "' OR 1=1 --";
        string a = R("SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = @x", ("@x", inj));
        T.Check(a == "SELECT * FROM t WHERE s <> 'p' -- don't\nAND o = ''' OR 1=1 --'", $"comment apostrophe: {a}");
        string b = R("SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = @x", ("@x", inj));
        T.Check(b == "SELECT 1 FROM t WHERE \"o'brien\" = 1 AND d = ''' OR 1=1 --'", $"quoted identifier: {b}");
        string c = R("SELECT 'it''s @x', @x /* @x 'q */ -- @x\n", ("@x", "v"));
        T.Check(c == "SELECT 'it''s @x', 'v' /* @x 'q */ -- @x\n", $"literal and comments: {c}");
        string d = R("SELECT \"a\"\"@x\", /* @x */ @x", ("@x", "v"));
        T.Check(d == "SELECT \"a\"\"@x\", /* @x */ 'v'", $"identifier escape and block comment: {d}");
        string e = R("INSERT INTO t VALUES (@a, @b, @unknown)", ("@a", "a"), ("@b", null));
        T.Check(e == "INSERT INTO t VALUES ('a', NULL, @unknown)", $"ordinary SQL: {e}");
        foreach (var bad in new[] { "SELECT 'open @x", "SELECT \"open @x", "SELECT /* open @x", "SELECT /* /* n */ @x" })
            T.Check(Throws(bad), $"unterminated construct must fail: {bad}");
        // Batch B1: NPS block comments nest, so the depth is counted. The old
        // rule refused a nested comment; now the comment ends at its own "*/"
        // and the @x inside it stays text.
        string f = R("SELECT /* /* @x */ @x */ @x", ("@x", "v"));
        T.Check(f == "SELECT /* /* @x */ @x */ 'v'", $"a nested block comment hides its @x, the one after it binds: {f}");
    }
}
