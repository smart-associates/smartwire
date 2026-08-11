// LATIN9 (ISO 8859-15) decoding.
//
// Netezza stores CHAR/VARCHAR columns in LATIN9 on disk and serves them in
// that encoding inside dbos tuples, regardless of the session's nz_encoding.
// LATIN9 equals LATIN1 (whose code points map 1:1 to Unicode) except for
// EIGHT positions — substituting those and passing the rest through is a
// complete decoder. Same table as our nzpy/nzgo/JDBC/Rust forks, verified
// against live appliances.

using System.Text;

namespace SmartAssociates.SmartWire.Protocol;

internal static class Latin9
{
    public static string Decode(ReadOnlySpan<byte> bytes)
    {
        var sb = new StringBuilder(bytes.Length);
        foreach (byte b in bytes)
        {
            sb.Append(b switch
            {
                0xA4 => '€', // LATIN1 ¤
                0xA6 => 'Š', // LATIN1 ¦
                0xA8 => 'š', // LATIN1 ¨
                0xB4 => 'Ž', // LATIN1 ´
                0xB8 => 'ž', // LATIN1 ¸
                0xBC => 'Œ', // LATIN1 ¼
                0xBD => 'œ', // LATIN1 ½
                0xBE => 'Ÿ', // LATIN1 ¾
                _ => (char)b, // LATIN1 == first 256 Unicode code points
            });
        }
        return sb.ToString();
    }
}
