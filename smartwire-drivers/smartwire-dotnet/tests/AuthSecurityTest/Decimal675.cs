using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#675) GetDecimal, GetValue and GetFieldValue<decimal> of a NUMERIC(38,10)
// with more than 28 significant digits rounded in silence. They must throw;
// GetString must keep the exact server text. Values are from NPS 7.2 and 11.2.
internal static class Decimal675
{
    public static void Run()
    {
        string big1 = "-12345678901234567890123456.1234567890";
        string big2 = "1234567890123456789012345678.1234567890";
        var r = new NpsResult();
        foreach (var n in new[] { "A", "B", "C", "D", "E" }) r.Columns.Add(new NpsColumn(n, 1700));
        r.Rows.Add(new[] { big1, big2, "-123.4500000000", "0.0000000000", "79228162514264337593543950335" });
        var rd = new SmartWireDataReader(new List<NpsResult> { r }, -1, Array.Empty<string>());
        rd.Read();
        foreach (int i in new[] { 0, 1 })
        {
            T.Check(Throws(() => rd.GetDecimal(i)), $"#675 GetDecimal({i}) of a 38-digit NUMERIC throws");
            T.Check(Throws(() => rd.GetValue(i)), $"#675 GetValue({i}) of a 38-digit NUMERIC throws");
            T.Check(Throws(() => rd.GetFieldValue<decimal>(i)), $"#675 GetFieldValue<decimal>({i}) throws");
        }
        T.Check(rd.GetString(0) == big1, "#675 GetString keeps the exact text");
        T.Check(rd.GetDecimal(2) == -123.45m && rd.GetDecimal(2).ToString(System.Globalization.CultureInfo.InvariantCulture) == "-123.4500000000", "#675 a short NUMERIC keeps value and scale");
        T.Check(rd.GetDecimal(3) == 0m, "#675 zero reads as 0");
        T.Check(rd.GetDecimal(4) == decimal.MaxValue, "#675 a 29-digit value that fits reads exactly");
    }

    private static bool Throws(Func<object> f)
    {
        try { f(); return false; }
        catch (SmartWireException e) { return e.Message.Contains("GetString"); }
    }
}
