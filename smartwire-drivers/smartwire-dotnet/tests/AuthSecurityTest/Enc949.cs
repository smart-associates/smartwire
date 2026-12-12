using System.Data;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// #949 part 3: the connection string key char_varchar_encoding selects how the
// driver decodes CHAR, VARCHAR and VARFIXEDCHAR bytes (latin9 default, latin1,
// utf8). An unknown value fails at Open before any I/O. Invalid UTF-8 under
// utf8 is an error, never NULL, an empty string or U+FFFD, and the connection
// stays in step.
internal static class Enc949
{
    private const int NZ_CHAR = 15, NZ_VARCHAR = 16, NZ_VARFIXEDCHAR = 21, NZ_NCHAR = 25;

    // '€uro Š ž œ Ÿ' in LATIN9 (ISO-8859-15).
    internal static readonly byte[] Euro9 = { 0xA4, 0x75, 0x72, 0x6F, 0x20, 0xA6, 0x20, 0xB8, 0x20, 0xBD, 0x20, 0xBE };
    internal const string EuroText = "€uro Š ž œ Ÿ";
    internal const string EuroAsLatin1 = "¤uro ¦ ¸ ½ ¾";
    private static readonly byte[] BadUtf8 = { 0x61, 0xC3, 0x28, 0x62 };

    private static byte[] Be32(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };

    /// <summary>An 'X' body with one field: fixed (at offset 4) or varying.</summary>
    private static byte[] Desc(int type, int size, bool isFixed, int fixedLen = 0)
    {
        int fixedSize = isFixed ? 4 + fixedLen : 4;
        var l = new[] { 1, 0, 0, 0, isFixed ? 1 : 0, isFixed ? 0 : 1, fixedSize, 64, 1,
                        type, size, size, isFixed ? 4 : 0, 0, 0, 0, isFixed ? 1 : 0, 0 };
        return l.SelectMany(Be32).ToArray();
    }

    /// <summary>A 'Y' body with one value.</summary>
    private static byte[] Tuple(byte[] value, bool isFixed)
    {
        var rec = new List<byte>(new byte[4]);
        if (isFixed) rec.AddRange(value);
        else { int n = value.Length + 2; rec.Add((byte)n); rec.Add((byte)(n >> 8)); rec.AddRange(value); if (n % 2 == 1) rec.Add(0); }
        return Be32(rec.Count).Concat(rec).ToArray();
    }

    private static string Decode(CharVarcharEncoding enc, int type, int size, byte[] value, bool isFixed)
    {
        try { return DbosDesc.Parse(Desc(type, size, isFixed, value.Length), enc).DecodeTuple(Tuple(value, isFixed), 1)[0] ?? "<NULL>"; }
        catch (Exception e) { return "ERR " + e.GetType().Name + ": " + e.Message; }
    }

    /// <summary>The frames of a one-column VARCHAR table scan, one 'Y' per value.</summary>
    private static byte[] Scan(params byte[][] values) => Cat(
        new[] { RowDesc("V", 1043), Frame('X', Desc(NZ_VARCHAR, 64, false)) }
        .Concat(values.Select(v => Frame('Y', Tuple(v, false))))
        .Append(Tag("SELECT")).ToArray());

    private static (List<string?> Rows, string Error) ReadAll(SmartWireConnection c, string sql)
    {
        var rows = new List<string?>();
        string err = "OK";
        try
        {
            using var cmd = c.CreateCommand();
            cmd.CommandText = sql;
            using var r = cmd.ExecuteReader();
            while (r.Read()) rows.Add(r.IsDBNull(0) ? null : r.GetString(0));
        }
        catch (SmartWireException e) { err = (e.SqlState is null ? "" : $"[{e.SqlState}] ") + e.Message; }
        catch (Exception e) { err = $"BAD {e.GetType().Name}: {e.Message}"; }
        return (rows, err);
    }

    public static void Run()
    {
        // 1. The accepted spellings (as smartwire-python), in any case.
        var ok = new (string, CharVarcharEncoding)[]
        {
            ("latin9", CharVarcharEncoding.Latin9), ("latin-9", CharVarcharEncoding.Latin9),
            ("iso-8859-15", CharVarcharEncoding.Latin9), ("LATIN9", CharVarcharEncoding.Latin9),
            ("latin1", CharVarcharEncoding.Latin1), ("latin", CharVarcharEncoding.Latin1),
            ("iso-8859-1", CharVarcharEncoding.Latin1), ("ISO-8859-1", CharVarcharEncoding.Latin1),
            ("utf8", CharVarcharEncoding.Utf8), ("utf-8", CharVarcharEncoding.Utf8),
            ("UTF-8", CharVarcharEncoding.Utf8), (" Utf8 ", CharVarcharEncoding.Utf8),
        };
        foreach (var (v, want) in ok)
        {
            string got;
            try { got = CharVarchar.Parse(v).ToString(); } catch (Exception e) { got = "ERR " + e.Message; }
            T.Check(got == want.ToString(), $"#949 char_varchar_encoding={v} is {want}: {got}");
        }
        T.Check(CharVarchar.Parse(null) == CharVarcharEncoding.Latin9, "#949 no key: the default is latin9");
        foreach (var v in new[] { "", "latin2", "utf16", "cp1252", "win1252", "ascii", "latin 9" })
        {
            string got;
            try { got = "accepted as " + CharVarchar.Parse(v); } catch (SmartWireException e) { got = e.Message; }
            T.Check(got.Contains("char_varchar_encoding must be latin9, latin1 or utf8"), $"#949 char_varchar_encoding='{v}' is refused: {got}");
        }

        // 2. The decoder: each value on CHAR, VARCHAR and VARFIXEDCHAR.
        string l9 = Decode(CharVarcharEncoding.Latin9, NZ_VARCHAR, 64, Euro9, false);
        T.Check(l9 == EuroText, $"#949 latin9 VARCHAR: [{l9}]");
        string l1 = Decode(CharVarcharEncoding.Latin1, NZ_VARCHAR, 64, Euro9, false);
        T.Check(l1 == EuroAsLatin1, $"#949 latin1 VARCHAR: [{l1}]");
        string u8 = Decode(CharVarcharEncoding.Utf8, NZ_VARCHAR, 64, Encoding.UTF8.GetBytes(EuroText), false);
        T.Check(u8 == EuroText, $"#949 utf8 VARCHAR: [{u8}]");
        string c9 = Decode(CharVarcharEncoding.Latin9, NZ_CHAR, 12, Euro9, true);
        T.Check(c9 == EuroText, $"#949 latin9 CHAR: [{c9}]");
        string c1 = Decode(CharVarcharEncoding.Latin1, NZ_CHAR, 12, Euro9, true);
        T.Check(c1 == EuroAsLatin1, $"#949 latin1 CHAR: [{c1}]");
        string cu = Decode(CharVarcharEncoding.Utf8, NZ_CHAR, 3, Encoding.UTF8.GetBytes("é "), true);
        T.Check(cu == "é ", $"#949 utf8 CHAR: [{cu}]");
        string vf = Decode(CharVarcharEncoding.Utf8, NZ_VARFIXEDCHAR, 4, Encoding.UTF8.GetBytes("é"), false);
        T.Check(vf == "é   ", $"#949 utf8 VARFIXEDCHAR(4) is padded to 4: [{vf}]");
        string vf1 = Decode(CharVarcharEncoding.Latin1, NZ_VARFIXEDCHAR, 3, new byte[] { 0xA4 }, false);
        T.Check(vf1 == "¤  ", $"#949 latin1 VARFIXEDCHAR(3): [{vf1}]");
        // NCHAR and NVARCHAR stay UTF-8 whatever the option says (JSON: see Json1063).
        string nc = Decode(CharVarcharEncoding.Latin1, NZ_NCHAR, 2, Encoding.UTF8.GetBytes("€"), false);
        T.Check(nc == "€ ", $"#949 NCHAR stays UTF-8 under latin1: [{nc}]");
        // The guard: invalid UTF-8 is an error, never U+FFFD, NULL or empty.
        foreach (var (type, isFixed) in new[] { (NZ_VARCHAR, false), (NZ_CHAR, true), (NZ_VARFIXEDCHAR, false) })
        {
            string bad = Decode(CharVarcharEncoding.Utf8, type, 4, BadUtf8, isFixed);
            T.Check(bad.StartsWith("ERR CharDecodeException") && bad.Contains("not valid UTF-8"), $"#949 utf8 refuses invalid UTF-8 (type {type}): [{bad}]");
        }
        string badL9 = Decode(CharVarcharEncoding.Latin9, NZ_VARCHAR, 64, BadUtf8, false);
        T.Check(badL9 == "aÃ(b", $"#949 latin9 reads any byte: [{badL9}]");

        // 3. Open: an unknown value fails before any I/O; the key is not case-sensitive.
        foreach (var v in new[] { "latin2", "" })
        {
            using var f = new Nps();
            string e = Err(() => Open(f, ";char_varchar_encoding=" + v).Dispose());
            T.Check(e.Contains("char_varchar_encoding must be latin9, latin1 or utf8") && e.Contains("no connection was opened"),
                $"#949 Open refuses char_varchar_encoding='{v}': {e}");
            T.Check(!f.Accepted, $"#949 Open with char_varchar_encoding='{v}' made no connection");
        }

        // 4. End to end through the wire: the option reaches the decoder.
        foreach (var (extra, value, want) in new[]
        {
            ("", Euro9, EuroText),
            (";char_varchar_encoding=latin9", Euro9, EuroText),
            (";Char_Varchar_Encoding=LATIN1", Euro9, EuroAsLatin1),
            (";CHAR_VARCHAR_ENCODING=utf-8", Encoding.UTF8.GetBytes(EuroText), EuroText),
        })
        {
            using var f = new Nps();
            f.Extra = st => st == "SCAN" ? Scan(value) : null;
            using var c = Open(f, extra);
            var (rows, err) = ReadAll(c, "SCAN");
            T.Check(err == "OK" && rows.Count == 1 && rows[0] == want, $"#949 wire '{extra}': {err} [{string.Join("|", rows)}]");
        }

        // 5. Invalid UTF-8 on the wire: an error with the column and SQLSTATE
        // 22021, no row with U+FFFD, and the connection stays open and in step.
        {
            using var f = new Nps();
            var good = Encoding.UTF8.GetBytes("ok");
            f.Extra = st => st switch
            {
                "BADFIRST" => Scan(BadUtf8, good),
                "BADLATER" => Scan(good, BadUtf8, good),
                "BADTHENERR" => Cat(RowDesc("V", 1043), Frame('X', Desc(NZ_VARCHAR, 64, false)),
                    Frame('Y', Tuple(BadUtf8, false)), Frame('E', Encoding.UTF8.GetBytes("ERROR:  later failure\n\0"))),
                _ => null,
            };
            using var c = Open(f, ";char_varchar_encoding=utf8");
            foreach (var sql in new[] { "BADFIRST", "BADLATER" })
            {
                var (rows, err) = ReadAll(c, sql);
                T.Check(err.StartsWith("[22021]") && err.Contains("column 1 (V)") && err.Contains("not valid UTF-8")
                        && err.Contains("char_varchar_encoding"), $"#949 {sql}: a clear error: {err}");
                T.Check(rows.All(r => r == "ok"), $"#949 {sql}: no row holds a replacement, NULL or empty value: [{string.Join("|", rows)}]");
                // A row read before the error can reach the reader; no row after it does.
                T.Check(rows.Count <= (sql == "BADLATER" ? 1 : 0), $"#949 {sql}: no row after the bad value: {rows.Count} rows");
                T.Check(c.State == ConnectionState.Open, $"#949 {sql}: the connection stays open: {c.State}");
                string next = Scalar(c, "SELECT 42");
                T.Check(next == "42", $"#949 {sql}: the next statement reads its own answer: {next}");
            }
            // The buffered path (no data reader).
            string q = Err(() => c.Wire.Query("BADLATER"));
            T.Check(q.StartsWith("[22021]") && q.Contains("not valid UTF-8"), $"#949 buffered query: {q}");
            T.Check(Scalar(c, "SELECT 43") == "43", "#949 buffered query: the next statement reads its own answer");
            // A server error after the decode error: both texts, server first.
            var (_, both) = ReadAll(c, "BADTHENERR");
            T.Check(both.Contains("later failure") && both.Contains("not valid UTF-8"), $"#949 server error after a decode error: {both}");
            T.Check(Scalar(c, "SELECT 44") == "44", "#949 after the server error the connection is in step");
            // In a transaction: the server statement did not fail, so the
            // transaction is not aborted (no 25P02 on the next statement).
            using var tx = c.BeginTransaction();
            var (_, txErr) = ReadAll(c, "BADLATER");
            T.Check(txErr.StartsWith("[22021]"), $"#949 in a transaction: {txErr}");
            string ins = Err(() => { using var cmd = c.CreateCommand(); cmd.CommandText = "INSERT INTO T VALUES (1)"; cmd.ExecuteNonQuery(); });
            T.Check(ins == "OK", $"#949 the transaction goes on after a decode error: {ins}");
            tx.Commit();
            T.Check(f.Table.Count == 1, $"#949 the transaction commits: {f.Table.Count} rows");
            T.Check(!f.SawEof, "#949 the driver never closed the socket");
        }
    }
}
