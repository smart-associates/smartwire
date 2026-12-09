using System.Globalization;
using SmartAssociates.SmartWire;

// (#677) A double renders as CAST('<shortest text>' AS DOUBLE PRECISION), as
// JDBC does (#268/#358). NPS reads a bare number as NUMERIC first, and a
// 17-digit double with a large or small exponent failed with "make_const:
// numeric value out of range".
internal static class Float677
{
    public static void Run()
    {
        const string pre = " CAST('", post = "' AS DOUBLE PRECISION)";
        foreach (double v in new[] { double.MaxValue, 2.2250738585072014E-308, 1.2345678901234567E+38, -2.5, 0.1, 0.0 })
        {
            string got = SmartWireCommand.Literal(v);
            bool shape = got.StartsWith(pre) && got.EndsWith(post);
            T.Check(shape, $"#677 {v:R} renders as a double cast, got {got}");
            if (!shape) continue;
            string text = got.Substring(pre.Length, got.Length - pre.Length - post.Length);
            T.Check(double.Parse(text, CultureInfo.InvariantCulture) == v, $"#677 text {text} reads back as {v:R}");
        }
        T.Check(SmartWireCommand.Literal(0.5f) == pre + "0.5" + post, "#677 a float goes as its exact double");
        T.Check(SmartWireCommand.Literal(7) == " 7", "#677 an int stays bare");
    }
}
