using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#528) Decoded values that were wrong with no error: a BC date read as
// "-0043-03-15", a negative INTERVAL lost its sign, NCHAR(4) 'ab' lost its
// blanks, and a VARBINARY came back as text (also X'hex' text from a 'D'
// row). The server texts are from NPS 7.2 and 11.2.
internal static class Types528
{
    // One field per descriptor: fixed (type, size) at offset 4, or one varying field.
    private static string? Decode(int type, int size, byte[] value, bool isFixed)
    {
        int fixedSize = isFixed ? 4 + value.Length : 4;
        var l = new List<int> { 1, 0, 0, 0, isFixed ? 1 : 0, isFixed ? 0 : 1, fixedSize, 64, 1,
                                type, size, size, isFixed ? 4 : 0, 0, 0, 0, isFixed ? 1 : 0, 0 };
        var d = new byte[l.Count * 4];
        for (int i = 0; i < l.Count; i++) { d[i * 4] = (byte)(l[i] >> 24); d[i * 4 + 1] = (byte)(l[i] >> 16); d[i * 4 + 2] = (byte)(l[i] >> 8); d[i * 4 + 3] = (byte)l[i]; }
        var rec = new List<byte>(new byte[4]);
        if (isFixed) rec.AddRange(value);
        else { int n = value.Length + 2; rec.Add((byte)n); rec.Add((byte)(n >> 8)); rec.AddRange(value); if (n % 2 == 1) rec.Add(0); }
        var body = new byte[4 + rec.Count];
        body[2] = (byte)(rec.Count >> 8); body[3] = (byte)rec.Count; rec.CopyTo(body, 4);
        return DbosDesc.Parse(d).DecodeTuple(body, 1)[0];
    }

    private static byte[] I64I32(long a, int b) => BitConverter.GetBytes(a).Concat(BitConverter.GetBytes(b)).ToArray();

    public static void Run()
    {
        int bcDays = (int)(DbosDesc.Date2J(-43, 3, 15) - DbosDesc.Date2J(2000, 1, 1));
        string? bc = Decode(6, 4, BitConverter.GetBytes(bcDays), true);
        T.Check(bc == "0044-03-15 BC", $"#528 a BC date reads as the server writes it: {bc}");
        string? ad1 = Decode(6, 4, BitConverter.GetBytes((int)(DbosDesc.Date2J(1, 1, 1) - DbosDesc.Date2J(2000, 1, 1))), true);
        T.Check(ad1 == "0001-01-01", $"#528 year 1 AD has no BC: {ad1}");
        long bcUs = bcDays * 86_400_000_000L + 13L * 3_600_000_000L;
        string? bts = Decode(9, 8, BitConverter.GetBytes(bcUs), true);
        T.Check(bts == "0044-03-15 13:00:00 BC", $"#528 a BC timestamp reads as the server writes it: {bts}");

        string? iv1 = Decode(10, 12, I64I32(-22L * 3_600_000_000L, 0), true);
        T.Check(iv1 == "-22:00:00", $"#528 '-1 day 02:00:00' keeps its sign: {iv1}");
        string? iv2 = Decode(10, 12, I64I32(-3L * 3_600_000_000L, 0), true);
        T.Check(iv2 == "-03:00:00", $"#528 '-3 hours' keeps its sign: {iv2}");
        string? iv3 = Decode(10, 12, I64I32(-(2L * 24 + 3) * 3_600_000_000L, 0), true);
        T.Check(iv3 == "-2 days -03:00:00", $"#528 '-2 days -03:00:00': {iv3}");

        string? nc = Decode(25, 4, Encoding.UTF8.GetBytes("ab"), false);
        T.Check(nc == "ab  ", $"#528 NCHAR(4) 'ab' is padded to 4 characters: [{nc}]");
        // #789: an emoji is one character to the server but two UTF-16 units.
        string? ncE = Decode(25, 10, Encoding.UTF8.GetBytes("\U0001F600x"), false);
        T.Check(ncE == "\U0001F600x" + new string(' ', 8), $"#789 NCHAR(10) with an emoji keeps 8 blanks: [{ncE}]");
        string? ncB = Decode(25, 10, Encoding.UTF8.GetBytes("\uFEFFbom"), false);
        T.Check(ncB == "\uFEFFbom" + new string(' ', 6), $"#789 NCHAR(10) with U+FEFF keeps 6 blanks: [{ncB}]");

        string? vb = Decode(23, 4, new byte[] { 0x00, 0xFF, 0x00 }, false);
        var r = new NpsResult();
        r.Columns.Add(new NpsColumn("VB", 2568));
        r.Columns.Add(new NpsColumn("VD", 2568));
        r.Rows.Add(new[] { vb, WireProtocol.BinaryText("X'FF01'") });
        var rd = new SmartWireDataReader(new List<NpsResult> { r }, -1, Array.Empty<string>());
        rd.Read();
        T.Check(rd.GetFieldType(0) == typeof(byte[]) && rd.GetValue(0) is byte[] b && b.SequenceEqual(new byte[] { 0, 0xFF, 0 }), "#528 VARBINARY with NUL bytes is byte[] 00FF00");
        T.Check(rd.GetValue(1) is byte[] d && d.SequenceEqual(new byte[] { 0xFF, 0x01 }), "#528 a 'D' row X'FF01' is byte[] FF01");
        T.Check(rd.GetBytes(0, 0, null, 0, 0) == 3, "#528 GetBytes with no buffer gives the length");
        var buf = new byte[2];
        T.Check(rd.GetBytes(0, 1, buf, 0, 2) == 2 && buf[0] == 0xFF && buf[1] == 0, "#528 GetBytes copies from the offset");
        string bad;
        try { bad = WireProtocol.BinaryText("ff01"); } catch (SmartWireException e) { bad = "refused " + e.Message; }
        T.Check(bad.StartsWith("refused"), "#528 a binary text in an unknown form is refused: " + bad);

        var br = new NpsResult();
        br.Columns.Add(new NpsColumn("D", 1082));
        br.Rows.Add(new[] { "0044-03-15 BC" });
        var bd = new SmartWireDataReader(new List<NpsResult> { br }, -1, Array.Empty<string>());
        bd.Read();
        string bce;
        try { bce = "value " + bd.GetValue(0); } catch (SmartWireException e) { bce = e.Message; }
        T.Check(bce.Contains("BC date") && bd.GetString(0) == "0044-03-15 BC", "#528 GetValue of a BC date is a clear error; GetString reads it: " + bce);
    }
}
