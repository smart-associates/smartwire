using System.Globalization;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#439) A bound value became SQL text through the thread culture: de-DE sent
// '03.04.2026' (the server swapped day and month), ar-SA and th-TH sent
// another calendar. TimeOnly lost its fraction, byte[] became 'System.Byte[]'.
// The decoder had the same class: under ar-SA a negative int decoded with
// U+061C before the minus sign. Every check runs under each culture.
internal static class Culture439
{
    private enum Color : short { Red = -2, Blue = 7 }

    public static void Run()
    {
        var saved = CultureInfo.CurrentCulture;
        try
        {
            foreach (var name in new[] { "en-US", "de-DE", "fr-FR", "ar-SA", "th-TH" })
            {
                CultureInfo.CurrentCulture = CultureInfo.CurrentUICulture = new CultureInfo(name);
                void Eq(object v, string want)
                {
                    string got;
                    try { got = SmartWireCommand.Literal(v); } catch (Exception e) { got = "EXC " + e.Message; }
                    T.Check(got == want, $"#439 {name} {v.GetType().Name}: want {want}, got {got}");
                }
                Eq(new DateTime(2026, 4, 3, 13, 2, 3, 500), "TIMESTAMP '2026-04-03 13:02:03.500000'");
                Eq(new DateTimeOffset(2026, 4, 3, 13, 2, 3, TimeSpan.Zero), "TIMESTAMP '2026-04-03 13:02:03.000000'");
                string off;
                try { off = SmartWireCommand.Literal(new DateTimeOffset(2026, 4, 3, 13, 2, 3, TimeSpan.FromHours(2))); }
                catch (NotSupportedException e) { off = "refused " + e.Message; }
                T.Check(off.StartsWith("refused") && off.Contains("02:00:00"), $"#439 {name} DateTimeOffset +02:00 refused, got {off}");
                Eq(new DateOnly(2026, 4, 3), "DATE '2026-04-03'");
                Eq(new TimeOnly(13, 45, 6, 500), "TIME '13:45:06.500000'");
                Eq(TimeSpan.FromMinutes(-5), "'-00:05:00'");
                Eq(new byte[] { 1, 2, 0xAB }, "X'0102AB'");
                Eq(Array.Empty<byte>(), "X''");
                Eq(Color.Red, " -2");
                Eq(Color.Blue, " 7");
                Eq('x', "'x'");
                Eq('\'', "''''");
                Eq(-5, " -5");
                Eq(-1.5m, " -1.5");
                Eq(-2.5d, " CAST('-2.5' AS DOUBLE PRECISION)");
                Eq(new System.Numerics.BigInteger(-12), " -12");
                Eq(Guid.Empty, "'00000000-0000-0000-0000-000000000000'");
                string unk;
                try { unk = SmartWireCommand.Literal(new Uri("http://x/")); } catch (NotSupportedException e) { unk = "refused " + e.Message; }
                T.Check(unk.StartsWith("refused") && unk.Contains("System.Uri"), $"#439 {name} unknown type refused, got {unk}");

                // decoder: INT4 -5, INT8 -7 in one dbos tuple
                var desc = DbosDesc.Parse(Desc((3, 4, 4), (20, 8, 8)));
                var rec = new byte[16];
                BitConverter.GetBytes(-5).CopyTo(rec, 4);
                BitConverter.GetBytes(-7L).CopyTo(rec, 8);
                var body = new byte[4 + rec.Length];
                body[3] = (byte)rec.Length; rec.CopyTo(body, 4);
                var row = desc.DecodeTuple(body, 2);
                T.Check(row[0] == "-5" && row[1] == "-7", $"#439 {name} decoder gives ASCII numbers: [{row[0]}] [{row[1]}]");
            }
        }
        finally { CultureInfo.CurrentCulture = CultureInfo.CurrentUICulture = saved; }
    }

    // An 'X' descriptor of fixed, not-null fields: (type, size, offset).
    private static byte[] Desc(params (int Type, int Size, int Offset)[] f)
    {
        var l = new List<int> { 1, 0, 0, 0, f.Length, 0, 16, 16, f.Length };
        for (int i = 0; i < f.Length; i++) l.AddRange(new[] { f[i].Type, f[i].Size, f[i].Size, f[i].Offset, i, i, 0, 1, 0 });
        var b = new byte[l.Count * 4];
        for (int i = 0; i < l.Count; i++) { b[i * 4] = (byte)(l[i] >> 24); b[i * 4 + 1] = (byte)(l[i] >> 16); b[i * 4 + 2] = (byte)(l[i] >> 8); b[i * 4 + 3] = (byte)l[i]; }
        return b;
    }
}
