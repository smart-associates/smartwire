// dbos tuple decoding.
//
// DBOS is the appliance's storage/execution engine. Real table scans do NOT
// use the PG-style 'D' row format (only frontend-computed rows do) — they
// stream DBOS engine tuples: one 'X' descriptor per statement, one 'Y' per
// row. Records are LITTLE-endian (unlike the big-endian message envelope):
// fixed-size fields sit at byte offsets from record start; variable-size
// fields are appended after FixedFieldsSize, each prefixed with a
// little-endian ushort that INCLUDES its own two bytes, padded to even
// length. The null bitmap starts at record offset 2, bit k = PHYSICAL field
// k, LSB-first within each byte. CHAR/VARCHAR carry the STORED encoding
// (LATIN9 by default) regardless of the session nz_encoding; the connection
// string key char_varchar_encoding selects it (#949). N-types are UTF-8.
// JSON, JSONB and JSONPATH: UTF-8, else LATIN9 (#1063, key json_encoding).
//
// Verified live against NPS 7.2 and 11.2 (full type matrix E2E).

using System.Numerics;
using System.Text;

namespace SmartAssociates.SmartWire.Protocol;

internal sealed class DbosDesc
{
    // #439: a decoded value is text that the typed getters parse with the
    // invariant culture. The thread culture must not change it: under ar-SA
    // int.ToString() puts U+061C before the minus sign, and the parse fails.
    private static readonly System.Globalization.CultureInfo Inv = System.Globalization.CultureInfo.InvariantCulture;
    private int _nullsAllowed;
    private int _fixedFieldsSize;
    private int _numFields;
    private int[] _type = [], _size = [], _offset = [], _phys = [];
    private bool[] _fixed = [];
    // #949: the decoder of CHAR, VARCHAR and VARFIXEDCHAR (char_varchar_encoding).
    private CharVarcharEncoding _enc;
    // #1063: the decoder of JSON, JSONB and JSONPATH (json_encoding).
    private JsonEncoding _json;

    public static DbosDesc Parse(byte[] body, CharVarcharEncoding enc = CharVarcharEncoding.Latin9,
        JsonEncoding json = JsonEncoding.Auto)
    {
        var d = new DbosDesc { _enc = enc, _json = json };
        int p = 0;
        int I32() { int v = (body[p] << 24) | (body[p + 1] << 16) | (body[p + 2] << 8) | body[p + 3]; p += 4; return v; }
        I32();                        // version
        d._nullsAllowed = I32();
        I32(); I32();                 // sizeWord, sizeWordSize
        I32(); I32();                 // numFixedFields, numVaryingFields
        d._fixedFieldsSize = I32();
        I32();                        // maxRecordSize
        d._numFields = I32();
        // #52: each field descriptor is 9 int32s; a count the body cannot
        // hold is malformed (and would otherwise allocate 5 huge arrays).
        if (d._numFields < 0 || d._numFields > (body.Length - p) / 36)
            throw new SmartWireException($"malformed 'X' dbos descriptor: {d._numFields} fields in {body.Length} bytes");
        d._type = new int[d._numFields]; d._size = new int[d._numFields];
        d._offset = new int[d._numFields]; d._phys = new int[d._numFields];
        d._fixed = new bool[d._numFields];
        for (int i = 0; i < d._numFields; i++)
        {
            d._type[i] = I32();
            d._size[i] = I32();
            // #56: a Netezza row holds at most 64 KiB; the size drives the CHAR padding.
            if (d._size[i] < 0 || d._size[i] > 65536)
                throw new SmartWireException($"malformed 'X' dbos descriptor: field size {d._size[i]} out of range");
            I32();                    // trueSize
            d._offset[i] = I32();
            d._phys[i] = I32();
            if (d._phys[i] < 0)        // #52: would read the wrong null-bitmap bit
                throw new SmartWireException($"malformed 'X' dbos descriptor: physical index {d._phys[i]}");
            I32();                    // logField
            I32();                    // per-field nullAllowed (record flag governs)
            d._fixed[i] = I32() != 0;
            I32();                    // springField
        }
        // trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped; we
        // render dates ourselves.
        return d;
    }

    private static ushort LeU16(byte[] b, int o) => (ushort)(b[o] | (b[o + 1] << 8));
    private static int LeI32(byte[] b, int o) => b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
    private static long LeI64(byte[] b, int o)
    {
        long v = 0;
        for (int i = 7; i >= 0; i--) v = (v << 8) | b[o + i];
        return v;
    }

    /// <summary>Byte offset of field i: fixed fields directly by offset;
    /// varying fields by walking the even-padded length-prefixed chain (for
    /// them Offset holds the varying INDEX, not bytes).</summary>
    private int FieldPos(byte[] rec, int i)
    {
        if (_fixed[i]) return _offset[i];
        int p = _fixedFieldsSize;
        for (int v = 0; v < _offset[i]; v++)
        {
            int len = LeU16(rec, p);
            // #52: a varying field is at least its 2-byte length; 0 or 1
            // would not advance, and a server-sized index would spin.
            if (len < 2) throw new SmartWireException($"malformed 'Y' dbos tuple: varying length {len} at {p}");
            p += len % 2 == 0 ? len : len + 1;
        }
        return p;
    }

    /// <summary>Decode one 'Y' message body into a row of strings (null = SQL NULL).</summary>
    public string?[] DecodeTuple(byte[] body, int cols)
    {
        int recLen = (body[0] << 24) | (body[1] << 16) | (body[2] << 8) | body[3];
        if (recLen < 0 || recLen > body.Length - 4)
            throw new SmartWireException($"malformed 'Y' dbos tuple: record length {recLen} in {body.Length} bytes");
        var rec = new byte[recLen];
        Array.Copy(body, 4, rec, 0, recLen);
        var row = new string?[cols];
        for (int i = 0; i < Math.Min(cols, _numFields); i++)
        {
            int ph = _phys[i];
            bool isNull = _nullsAllowed != 0 && ((rec[2 + ph / 8] >> (ph % 8)) & 1) != 0;
            if (isNull) { row[i] = null; continue; }
            int pos = FieldPos(rec, i);
            int flen = _size[i];
            row[i] = _type[i] switch
            {
                NZ_INT1 => ((sbyte)rec[pos]).ToString(Inv),
                NZ_INT2 => ((short)LeU16(rec, pos)).ToString(Inv),
                NZ_INT => LeI32(rec, pos).ToString(Inv),
                NZ_INT8 => LeI64(rec, pos).ToString(Inv),
                NZ_DOUBLE => TrimFloat(BitConverter.Int64BitsToDouble(LeI64(rec, pos))
                    .ToString("R", System.Globalization.CultureInfo.InvariantCulture)),
                NZ_FLOAT => TrimFloat(BitConverter.Int32BitsToSingle(LeI32(rec, pos))
                    .ToString("R", System.Globalization.CultureInfo.InvariantCulture)),
                NZ_BOOL => rec[pos] != 0 ? "true" : "false",
                NZ_CHAR => CharVarchar.Decode(_enc, rec.AsSpan(pos, flen), i), // fixed width
                NZ_VARCHAR or NZ_VARFIXEDCHAR => DecodeVarchar(rec, pos, flen, _type[i], i),
                NZ_NCHAR or NZ_NVARCHAR => DecodeNText(rec, pos, flen, _type[i], i),
                // #1063: the server sends these in LATIN9 or in UTF-8, with
                // no marker. Strict UTF-8 failed every LATIN9 value.
                NZ_JSON or NZ_JSONB or NZ_JSONPATH
                    => CharVarchar.DecodeJson(_json, rec.AsSpan(pos + 2, LeU16(rec, pos) - 2), i),
                NZ_BINARY or NZ_VARBINARY or NZ_GEOMETRY => DecodeBinary(rec, pos),
                NZ_DATE => FormatDate(LeI32(rec, pos)),
                NZ_TIME => FmtTime(LeI64(rec, pos)),
                NZ_TIMESTAMP => FormatTimestamp(LeI64(rec, pos)),
                NZ_INTERVAL => FormatInterval(LeI64(rec, pos), LeI32(rec, pos + 8)),
                NZ_TIMETZ => FormatTimeTz(LeI64(rec, pos), LeI32(rec, pos + 8)),
                NZ_NUMERIC => DecodeNumeric(rec, pos, _size[i]),
                _ => DecodeUnknown(rec, pos, i),
            };
        }
        return row;
    }

    private string DecodeVarchar(byte[] rec, int pos, int flen, int type, int column)
    {
        int n = LeU16(rec, pos) - 2; // length includes itself
        var s = CharVarchar.Decode(_enc, rec.AsSpan(pos + 2, n), column);
        if (type == NZ_VARFIXEDCHAR)  // CHAR stored varying: pad to declared width
            s = s.PadRight(flen);
        return s;
    }
    private static string DecodeNText(byte[] rec, int pos, int flen, int type, int column)
    {
        int n = LeU16(rec, pos) - 2;
        // #995: strict UTF-8. Invalid bytes are an error, never U+FFFD.
        var s = CharVarchar.Utf8(rec.AsSpan(pos + 2, n), column, "an NCHAR or NVARCHAR");
        // #528: the size of NCHAR is its width in characters (NCHAR(4) has
        // size 4, measured on NPS 7.2 and 11.2). Dividing it by 4 padded
        // 'ab' to 1 character, so the blanks of NCHAR(4) were lost.
        // #789: String.PadRight counts UTF-16 units, so an emoji (a surrogate
        // pair, one character to the server) removed one blank. Count
        // runes (code points), the unit of the server field size.
        if (type == NZ_NCHAR)
        {
            int chars = 0;
            foreach (var _ in s.EnumerateRunes()) chars++;
            if (chars < flen) s += new string(' ', flen - chars);
        }
        return s;
    }
    private static string DecodeBinary(byte[] rec, int pos)
    {
        // raw bytes preserved 1:1 via the LATIN1 identity mapping
        int n = LeU16(rec, pos) - 2;
        var sb = new StringBuilder(n);
        for (int i = 0; i < n; i++) sb.Append((char)rec[pos + 2 + i]);
        return sb.ToString();
    }
    private static string DecodeUnknown(byte[] rec, int pos, int column)
    {
        int n = Math.Max(LeU16(rec, pos) - 2, 0);
        // #995: strict UTF-8, as for NCHAR and NVARCHAR.
        return CharVarchar.Utf8(rec.AsSpan(pos + 2, n), column, "a text");
    }

    private static string DecodeNumeric(byte[] rec, int pos, int sizeWord)
    {
        // size packs precision/scale; value is 1/2/4 little-endian 32-bit
        // words, MOST significant word first, two's complement.
        int prec = (sizeWord >> 8) & 0x7F;
        int scale = sizeWord & 0xFF;
        int words = prec <= 9 ? 1 : prec <= 18 ? 2 : 4;
        BigInteger acc = 0;
        for (int w = 0; w < words; w++)
        {
            uint word = (uint)LeI32(rec, pos + w * 4);
            acc = w == 0 ? (int)word            // sign-extend the MSW
                         : (acc << 32) | word;
        }
        return FormatDecimal(acc, scale);
    }

    /// <summary>Render an integer scaled by 10^-scale as a plain decimal string.</summary>
    internal static string FormatDecimal(BigInteger v, int scale)
    {
        if (scale == 0) return v.ToString(Inv);
        bool neg = v.Sign < 0;
        string abs = BigInteger.Abs(v).ToString(Inv).PadLeft(scale + 1, '0');
        int split = abs.Length - scale;
        return (neg ? "-" : "") + abs[..split] + "." + abs[split..];
    }

    private static string TrimFloat(string s) => s.EndsWith(".0") ? s[..^2] : s;

    private static string FmtTime(long micros)
    {
        long s = micros / 1_000_000, frac = micros % 1_000_000;
        string t = string.Create(Inv, $"{s / 3600:00}:{s % 3600 / 60:00}:{s % 60:00}");
        return frac != 0 ? t + "." + frac.ToString("000000", Inv).TrimEnd('0') : t;
    }

    private static string FormatDate(int daysSince2000)
    {
        var (y, m, d) = J2Date(daysSince2000 + Date2J(2000, 1, 1));
        return Ymd(y, m, d) + (y <= 0 ? " BC" : "");
    }

    /// <summary>#528: J2Date gives the astronomical year (0 is 1 BC, -43 is
    /// 44 BC). The text was "-0043-03-15"; the server writes "0044-03-15 BC",
    /// and the caller adds the " BC" after the whole value.</summary>
    private static string Ymd(long y, long m, long d)
        => string.Create(Inv, $"{(y <= 0 ? 1 - y : y):0000}-{m:00}-{d:00}");

    private static string FormatTimestamp(long us)
    {
        long days = us / 86_400_000_000, rem = us % 86_400_000_000;
        if (rem < 0) { rem += 86_400_000_000; days--; }
        var (y, m, d) = J2Date(days + Date2J(2000, 1, 1));
        return Ymd(y, m, d) + " " + FmtTime(rem) + (y <= 0 ? " BC" : "");
    }

    private static string FormatInterval(long us, int months)
    {
        var sb = new StringBuilder();
        if (months != 0) sb.Append(string.Create(Inv, $"{months / 12} years {months % 12} mons "));
        long days = us / 86_400_000_000, rem = us % 86_400_000_000;
        if (days != 0) sb.Append(string.Create(Inv, $"{days} days "));
        // #528: Math.Abs dropped the sign: -22 hours read as 22:00:00.
        sb.Append(rem < 0 ? "-" : "").Append(FmtTime(Math.Abs(rem)));
        return sb.ToString();
    }

    private static string FormatTimeTz(long us, int zoneSeconds)
    {
        int zh = Math.Abs(zoneSeconds) / 3600, zm = Math.Abs(zoneSeconds) % 3600 / 60;
        char sign = zoneSeconds <= 0 ? '+' : '-'; // west-positive convention
        return FmtTime(us) + sign + zh.ToString("00") + (zm != 0 ? ":" + zm.ToString("00") : "");
    }

    // Julian day conversions (PostgreSQL's date2j/j2date). Integer division
    // here truncates toward zero — exactly the semantics the algorithm needs
    // (C#'s '/' matches C/Java, unlike floor division).
    internal static long Date2J(long y, long m, long d)
    {
        long m12 = (m - 14) / 12;
        return 1461 * (y + 4800 + m12) / 4 + 367 * (m - 2 - 12 * m12) / 12
             - 3 * ((y + 4900 + m12) / 100) / 4 + d - 32075;
    }
    internal static (long y, long m, long d) J2Date(long jd)
    {
        long l = jd + 68569;
        long n = 4 * l / 146097;
        l -= (146097 * n + 3) / 4;
        long i = 4000 * (l + 1) / 1461001;
        l += 31 - 1461 * i / 4;
        long j = 80 * l / 2447;
        long day = l - 2447 * j / 80;
        l = j / 11;
        long month = j + 2 - 12 * l;
        long year = 100 * (n - 49) + i + l;
        return (year, month, day);
    }

    // dbos field type codes (duplicated privately so the switch reads clearly)
    private const int NZ_DOUBLE = 2, NZ_INT = 3, NZ_FLOAT = 4, NZ_DATE = 6, NZ_NUMERIC = 7,
        NZ_TIME = 8, NZ_TIMESTAMP = 9, NZ_INTERVAL = 10, NZ_TIMETZ = 11, NZ_BOOL = 12,
        NZ_INT1 = 13, NZ_BINARY = 14, NZ_CHAR = 15, NZ_VARCHAR = 16,
        NZ_INT2 = 19, NZ_INT8 = 20, NZ_VARFIXEDCHAR = 21, NZ_GEOMETRY = 22,
        NZ_VARBINARY = 23, NZ_NCHAR = 25, NZ_NVARCHAR = 26, NZ_JSON = 30,
        NZ_JSONB = 31, NZ_JSONPATH = 32;
}
