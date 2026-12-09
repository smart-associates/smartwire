using SmartAssociates.SmartWire;

// (#46) A bare negative number after a template '-' formed '--', a line
// comment that dropped the rest of the statement. Numbers now render with a
// leading space, which also keeps ORDER BY ? and VARCHAR(?) valid. Literal() is internal; the assembly exposes it to this test.
internal static class Literal46
{
    public static void Run()
    {
        T.Check(SmartWireCommand.Literal(-1) == " -1", "int -1 renders with a leading space");
        T.Check(SmartWireCommand.Literal(5L) == " 5", "long renders with a leading space");
        T.Check(SmartWireCommand.Literal(-2.5d) == " CAST('-2.5' AS DOUBLE PRECISION)", "double renders with a leading space");
        T.Check(SmartWireCommand.Literal(-1.5f) == " CAST('-1.5' AS DOUBLE PRECISION)", "float renders with a leading space");
        T.Check(SmartWireCommand.Literal(-1.50m) == " -1.50", "decimal renders with a leading space");
        T.Check(SmartWireCommand.Literal(true) == "true", "bool stays bare");
        // #93: NaN and infinity are refused, not rendered as identifiers.
        foreach (object nf in new object[] { double.NaN, double.PositiveInfinity, double.NegativeInfinity,
                                             float.NaN, float.PositiveInfinity, float.NegativeInfinity })
        {
            string got;
            try { got = "rendered:" + SmartWireCommand.Literal(nf); }
            catch (SmartWireException e) { got = e.Message; }
            T.Check(got.Contains("NaN and infinity"), $"#93 non-finite {nf} refused, got: {got}");
        }
        T.Check(SmartWireCommand.Literal("o'b") == "'o''b'", "text quoting is unchanged");
        string rendered = "100-" + SmartWireCommand.Literal(-1);
        T.Check(!rendered.Contains("--"), $"'100-' + literal(-1) must not contain '--': {rendered}");
    }
}
