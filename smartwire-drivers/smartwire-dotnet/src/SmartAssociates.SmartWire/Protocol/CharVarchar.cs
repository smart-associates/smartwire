// #949: the encoding of CHAR, VARCHAR and VARFIXEDCHAR bytes.
//
// The appliance sends CHAR and VARCHAR values of a table scan in the stored
// encoding of the database, not in the session encoding. LATIN9 is the
// default of the appliance, so it stays the default here. A database that
// stores UTF-8 (or LATIN1) bytes needs the connection string key
// char_varchar_encoding, or every non-ASCII character reads wrong.
// NCHAR, NVARCHAR and JSON are always UTF-8 and do not use this option.

using System.Text;

namespace SmartAssociates.SmartWire.Protocol;

/// <summary>#949: the value of the connection string key char_varchar_encoding.</summary>
internal enum CharVarcharEncoding { Latin9, Latin1, Utf8 }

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

    /// <summary>#995: decode a value that is always UTF-8 (NCHAR, NVARCHAR,
    /// JSON, a text-format row). Encoding.UTF8 put U+FFFD in place of an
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
