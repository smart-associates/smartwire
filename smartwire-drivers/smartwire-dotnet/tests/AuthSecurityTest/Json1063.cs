using System.Data;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// #1063 (docs/session-settings.md 9.11): NPS 11.2 sends a JSON, JSONB or
// JSONPATH value in LATIN9 when all its characters exist in LATIN9, and in
// UTF-8 otherwise. The driver decodes UTF-8 and, when the bytes are not
// valid UTF-8, LATIN9. It never raises 22021 for these types, unless
// json_encoding=utf8 forces UTF-8. Before, strict UTF-8 failed every
// LATIN9 value with a non-ASCII character.
internal static class Json1063
{
    private const int NZ_NVARCHAR = 26, NZ_JSON = 30, NZ_JSONB = 31, NZ_JSONPATH = 32;
    // The bytes of #1063 (measured on NPS 11.2).
    private static readonly byte[] Latin9Json = { 0x7b, 0x22, 0x61, 0x22, 0x3a, 0x22, 0xe9, 0xa4, 0x22, 0x7d };          // {"a":"é€"}
    private static readonly byte[] Utf8Json = Encoding.UTF8.GetBytes("{\"a\":\"é€ż\"}");
    private const string Latin9Text = "{\"a\":\"é€\"}", Utf8Text = "{\"a\":\"é€ż\"}";

    private static byte[] Be32(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };
    private static byte[] Desc(int type, int size)
    {
        var l = new[] { 1, 0, 0, 0, 0, 1, 4, 64, 1, type, size, size, 0, 0, 0, 0, 0, 0 };
        return l.SelectMany(Be32).ToArray();
    }
    private static byte[] Tuple(byte[] value)
    {
        var rec = new List<byte>(new byte[4]);
        int n = value.Length + 2;
        rec.Add((byte)n); rec.Add((byte)(n >> 8)); rec.AddRange(value);
        if (n % 2 == 1) rec.Add(0);
        return Be32(rec.Count).Concat(rec).ToArray();
    }
    private static string Decode(int type, byte[] value, JsonEncoding json, CharVarcharEncoding cv = CharVarcharEncoding.Latin9)
    {
        try { return DbosDesc.Parse(Desc(type, 64), cv, json).DecodeTuple(Tuple(value), 1)[0] ?? "<NULL>"; }
        catch (Exception e) { return "ERR " + e.GetType().Name + ": " + e.Message; }
    }
    private static byte[] Scan(int type, int oid, params byte[][] values) => Cat(
        new[] { RowDesc("J", oid), Frame('X', Desc(type, 64)) }
        .Concat(values.Select(v => Frame('Y', Tuple(v))))
        .Append(Tag("SELECT")).ToArray());
    private static byte[] TextRows(int oid, params byte[][] values) => Cat(
        new[] { RowDesc("J", oid) }
        .Concat(values.Select(v => Frame('D', Cat(new byte[] { 0x80 }, BE(v.Length + 4), v))))
        .Append(Tag("SELECT")).ToArray());

    private static (List<string> Rows, string Error) ReadAll(SmartWireConnection c, string sql)
    {
        var rows = new List<string>();
        string err = "OK";
        try
        {
            using var cmd = c.CreateCommand();
            cmd.CommandText = sql;
            using var r = cmd.ExecuteReader();
            while (r.Read()) rows.Add(r.GetString(0));
        }
        catch (SmartWireException e) { err = (e.SqlState is null ? "" : $"[{e.SqlState}] ") + e.Message; }
        catch (Exception e) { err = $"BAD {e.GetType().Name}: {e.Message}"; }
        return (rows, err);
    }

    public static void Run()
    {
        // 1. The decoder of the table path.
        foreach (var type in new[] { NZ_JSON, NZ_JSONB, NZ_JSONPATH })
        {
            T.Check(Decode(type, Latin9Json, JsonEncoding.Auto) == Latin9Text, $"#1063 auto, type {type}: LATIN9 bytes read as LATIN9: [{Decode(type, Latin9Json, JsonEncoding.Auto)}]");
            T.Check(Decode(type, Utf8Json, JsonEncoding.Auto) == Utf8Text, $"#1063 auto, type {type}: UTF-8 bytes read as UTF-8: [{Decode(type, Utf8Json, JsonEncoding.Auto)}]");
            string forced = Decode(type, Latin9Json, JsonEncoding.Utf8);
            T.Check(forced.StartsWith("ERR CharDecodeException") && forced.Contains("not valid UTF-8") && forced.Contains("json_encoding"),
                $"#1063 utf8, type {type}: invalid bytes are the decode error: [{forced}]");
            T.Check(Decode(type, Utf8Json, JsonEncoding.Utf8) == Utf8Text, $"#1063 utf8, type {type}: UTF-8 bytes read");
            T.Check(Decode(type, Latin9Json, JsonEncoding.Latin9) == Latin9Text, $"#1063 latin9, type {type}: LATIN9 bytes read");
            string l9 = Decode(type, Utf8Json, JsonEncoding.Latin9);
            T.Check(l9 == Latin9.Decode(Utf8Json) && l9 != Utf8Text, $"#1063 latin9, type {type}: every byte is one LATIN9 character: [{l9}]");
            // The JSON rule does not follow char_varchar_encoding.
            T.Check(Decode(type, Latin9Json, JsonEncoding.Auto, CharVarcharEncoding.Utf8) == Latin9Text, $"#1063 type {type}: char_varchar_encoding=utf8 does not change the JSON rule");
        }
        // The documented limit: LATIN9 bytes that are also valid UTF-8 read as UTF-8.
        T.Check(Decode(NZ_JSON, new byte[] { 0xc3, 0xa9 }, JsonEncoding.Auto) == "é", "#1063 the documented limit: bytes c3 a9 read as the UTF-8 character");
        // NVARCHAR stays strict UTF-8.
        string nv = Decode(NZ_NVARCHAR, Latin9Json, JsonEncoding.Auto);
        T.Check(nv.StartsWith("ERR CharDecodeException"), $"#1063 NVARCHAR stays strict UTF-8: [{nv}]");

        // 2. The option value.
        T.Check(CharVarchar.ParseJson(null) == JsonEncoding.Auto && CharVarchar.ParseJson(" AUTO ") == JsonEncoding.Auto, "#1063 json_encoding: auto is the default");
        T.Check(CharVarchar.ParseJson("utf8") == JsonEncoding.Utf8 && CharVarchar.ParseJson("UTF-8") == JsonEncoding.Utf8, "#1063 json_encoding: utf8");
        T.Check(CharVarchar.ParseJson("latin9") == JsonEncoding.Latin9 && CharVarchar.ParseJson("ISO-8859-15") == JsonEncoding.Latin9, "#1063 json_encoding: latin9");
        foreach (var bad in new[] { "", "latin1", "ascii", "utf16" })
        {
            string e = Err(() => { using var x = new SmartWireConnection($"Host=127.0.0.1;Port=1;Database=D;Username=u;Password=p;json_encoding={bad}"); x.Open(); });
            T.Check(e.Contains("json_encoding must be auto, utf8 or latin9") && e.Contains("no connection was opened"), $"#1063 json_encoding={bad} fails before any I/O: {e}");
        }

        // 3. Through the wire: the table path ('Y') and the text-row path ('D').
        using var f = new Nps();
        f.Extra = st => st switch
        {
            "SCAN" => Scan(NZ_JSON, WireProtocol.OidJson, Latin9Json, Utf8Json),
            "SCANB" => Scan(NZ_JSONB, WireProtocol.OidJsonb, Latin9Json, Utf8Json),
            "SCANP" => Scan(NZ_JSONPATH, WireProtocol.OidJsonpath, Latin9Json, Utf8Json),
            "TEXT" => TextRows(WireProtocol.OidJson, Latin9Json, Utf8Json),
            "TEXTB" => TextRows(WireProtocol.OidJsonb, Latin9Json, Utf8Json),
            "TEXTP" => TextRows(WireProtocol.OidJsonpath, Latin9Json, Utf8Json),
            "TEXTV" => TextRows(1043, Latin9Json),
            _ => null,
        };
        using (var c = Open(f))
        {
            foreach (var sql in new[] { "SCAN", "SCANB", "SCANP", "TEXT", "TEXTB", "TEXTP" })
            {
                var (rows, err) = ReadAll(c, sql);
                T.Check(err == "OK" && rows.Count == 2 && rows[0] == Latin9Text && rows[1] == Utf8Text,
                    $"#1063 {sql}: the LATIN9 value and the UTF-8 value both read right: {err} [{string.Join("|", rows)}]");
            }
            // A text-format value of another type stays strict UTF-8.
            var (_, verr) = ReadAll(c, "TEXTV");
            T.Check(verr.StartsWith("[22021]"), $"#1063 a VARCHAR text row stays strict UTF-8: {verr}");
            using var cmd = c.CreateCommand();
            cmd.CommandText = "TEXT";
            using var r = cmd.ExecuteReader();
            T.Check(r.GetDataTypeName(0) == "JSON" && r.GetFieldType(0) == typeof(string), $"#1063 the type name of OID 2652 is JSON: {r.GetDataTypeName(0)} {r.GetFieldType(0).Name}");
        }
        // json_encoding=utf8: 22021 under the decode-error rule (the
        // transaction stays usable and the connection stays in step).
        using var f2 = new Nps();
        f2.Extra = f.Extra;
        using (var c = Open(f2, ";json_encoding=utf8"))
        {
            using var tx = c.BeginTransaction();
            foreach (var sql in new[] { "SCAN", "TEXT" })
            {
                var (rows, err) = ReadAll(c, sql);
                T.Check(err.StartsWith("[22021]") && err.Contains("column 1 (J)") && err.Contains("not valid UTF-8"), $"#1063 utf8 {sql}: 22021 with the column: {err}");
                T.Check(c.State == ConnectionState.Open && Scalar(c, "SELECT 42") == "42", $"#1063 utf8 {sql}: the connection stays in step");
            }
            string commit = Err(() => tx.Commit());
            T.Check(commit == "OK", $"#1063 utf8: a decode error does not fail the transaction: {commit}");
        }
        using var f3 = new Nps();
        f3.Extra = f.Extra;
        using (var c = Open(f3, ";json_encoding=latin9"))
        {
            var (rows, err) = ReadAll(c, "TEXT");
            T.Check(err == "OK" && rows.Count == 2 && rows[0] == Latin9Text && rows[1] == Latin9.Decode(Utf8Json), $"#1063 latin9 through the wire: {err} [{string.Join("|", rows)}]");
        }
    }
}
