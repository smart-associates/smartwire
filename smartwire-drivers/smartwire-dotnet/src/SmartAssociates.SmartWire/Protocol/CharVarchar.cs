// #949: the encoding of CHAR, VARCHAR and VARFIXEDCHAR bytes.
//
// The appliance sends CHAR and VARCHAR values of a table scan in the stored
// encoding of the database, not in the session encoding. LATIN9 is the
// default of the appliance, so it stays the default here. A database that
// stores UTF-8 (or LATIN1) bytes needs the connection string key
// char_varchar_encoding, or every non-ASCII character reads wrong.
// NCHAR and NVARCHAR are always UTF-8 and do not use this option.
// JSON, JSONB and JSONPATH have their own rule (#1063, see JsonEncoding).

using System.Text;

namespace SmartAssociates.SmartWire.Protocol;

/// <summary>#949: the value of the connection string key char_varchar_encoding.</summary>
internal enum CharVarcharEncoding { Latin9, Latin1, Utf8 }

/// <summary>#1063: the value of the connection string key json_encoding.
/// NPS 11.2 has no fixed wire encoding for JSON, JSONB and JSONPATH: a
/// value whose characters all exist in LATIN9 comes in LATIN9, and any
/// other value comes in UTF-8 (measured, docs/session-settings.md 9.11).
/// Auto decodes UTF-8 and, when the bytes are not valid UTF-8, LATIN9.</summary>
internal enum JsonEncoding { Auto, Utf8, Latin9 }

/// <summary>#949: a CHAR or VARCHAR value is not valid in the selected
/// encoding. The answer reader catches it, reads the rest of the answer and
/// then fails the statement, so the connection stays in step. It is not an
/// ArgumentException, so the "malformed server message" wrapper (which
/// closes the connection) does not take it.</summary>
internal sealed class CharDecodeException : Exception
{
    public int Column { get; }
    public CharDecodeException(int column, string message) : base(message) => Column = column;
}

internal static class CharVarchar
{
    // Strict: an invalid byte sequence throws. The default UTF8 encoding puts
    // U+FFFD in its place, and a wrong value would then read as data.
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);

    /// <summary>The option value. Null (no key) is the default, latin9. The
    /// spellings are those of smartwire-python, in any case. Any other value,
    /// an empty value too, fails before any network I/O: a silent fallback to
    /// latin9 would decode a UTF-8 database wrong with no error.</summary>
    internal static CharVarcharEncoding Parse(string? value) => value?.Trim().ToLowerInvariant() switch
    {
        null => CharVarcharEncoding.Latin9,
        "latin9" or "latin-9" or "iso-8859-15" => CharVarcharEncoding.Latin9,
        "latin1" or "latin" or "iso-8859-1" => CharVarcharEncoding.Latin1,
        "utf8" or "utf-8" => CharVarcharEncoding.Utf8,
        // The value is not in the text: an unquoted password with ';' can
        // put its tail here (#227 rule).
        _ => throw new SmartWireException(
            "connection string: char_varchar_encoding must be latin9, latin1 or utf8 "
          + "(also latin-9, iso-8859-15, latin, iso-8859-1, utf-8); no connection was opened"),
    };

    /// <summary>Decode the bytes of column <paramref name="column"/>.
    /// LATIN9 and LATIN1 map every byte; only UTF-8 can fail.</summary>
    internal static string Decode(CharVarcharEncoding enc, ReadOnlySpan<byte> bytes, int column)
    {
        switch (enc)
        {
            case CharVarcharEncoding.Latin1:
                return Encoding.Latin1.GetString(bytes);
            case CharVarcharEncoding.Utf8:
                try { return StrictUtf8.GetString(bytes); }
                catch (DecoderFallbackException)
                {
                    throw new CharDecodeException(column,
                        "the bytes of a CHAR or VARCHAR value are not valid UTF-8; "
                      + "set char_varchar_encoding to the encoding of the database (latin9 or latin1)");
                }
            default:
                return Latin9.Decode(bytes);
        }
    }

    /// <summary>#1063: the option value of json_encoding. Null (no key) is
    /// auto. Any other value fails before any network I/O.</summary>
    internal static JsonEncoding ParseJson(string? value) => value?.Trim().ToLowerInvariant() switch
    {
        null or "auto" => JsonEncoding.Auto,
        "utf8" or "utf-8" => JsonEncoding.Utf8,
        "latin9" or "latin-9" or "iso-8859-15" => JsonEncoding.Latin9,
        // The value is not in the text (#227 rule).
        _ => throw new SmartWireException(
            "connection string: json_encoding must be auto, utf8 or latin9 "
          + "(also utf-8, latin-9, iso-8859-15); no connection was opened"),
    };

    /// <summary>#1063: decode a JSON, JSONB or JSONPATH value. Auto never
    /// fails: LATIN9 maps every byte. Only the forced utf8 can fail, and
    /// then with the decode error of #995 (SQLSTATE 22021).</summary>
    internal static string DecodeJson(JsonEncoding enc, ReadOnlySpan<byte> bytes, int column)
    {
        if (enc == JsonEncoding.Latin9) return Latin9.Decode(bytes);
        try { return StrictUtf8.GetString(bytes); }
        catch (DecoderFallbackException)
        {
            if (enc == JsonEncoding.Auto) return Latin9.Decode(bytes);
            throw new CharDecodeException(column,
                "the bytes of a JSON, JSONB or JSONPATH value are not valid UTF-8; "
              + "json_encoding=utf8 forces UTF-8 (the default auto also reads LATIN9 bytes)");
        }
    }

    /// <summary>#995: decode a value that is always UTF-8 (NCHAR, NVARCHAR,
    /// a text-format row). Encoding.UTF8 put U+FFFD in place of an
    /// invalid byte with no error, so a wrong value read as data. An invalid
    /// byte sequence now throws <see cref="CharDecodeException"/>; the
    /// answer reader then reads the answer to its end and fails the
    /// statement with SQLSTATE 22021, as for CHAR and VARCHAR (#949).</summary>
    internal static string Utf8(ReadOnlySpan<byte> bytes, int column, string what)
    {
        try { return StrictUtf8.GetString(bytes); }
        catch (DecoderFallbackException)
        {
            throw new CharDecodeException(column, $"the bytes of {what} value are not valid UTF-8");
        }
    }
}
