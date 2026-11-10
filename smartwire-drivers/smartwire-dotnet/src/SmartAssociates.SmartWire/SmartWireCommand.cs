using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Text;

namespace SmartAssociates.SmartWire;

/// <summary>
/// A SQL command. Parameters use <c>@name</c> placeholders bound by safe
/// client-side interpolation — NPS's simple-query channel has no server-side
/// bind protocol. Rendering rules are the security boundary:
/// strings are single-quoted with every embedded quote doubled (on NPS a
/// backslash is a literal character, so quote-doubling is the complete
/// injection defence); numbers/booleans go in bare; null becomes NULL;
/// dates/times become typed literals matching the ISO DateStyle set at
/// connect. Placeholders inside string literals, double-quoted identifiers
/// and -- or block comments in the SQL are untouched (GH #80).
/// </summary>
public sealed class SmartWireCommand : DbCommand
{
    private SmartWireConnection? _conn;
    private readonly SmartWireParameterCollection _params = new();

    public SmartWireCommand() { }
    public SmartWireCommand(SmartWireConnection conn) => _conn = conn;
    public SmartWireCommand(string commandText, SmartWireConnection conn)
    { CommandText = commandText; _conn = conn; }

    [System.Diagnostics.CodeAnalysis.AllowNull]
    public override string CommandText { get; set; } = "";
    public override int CommandTimeout { get; set; }
    public override CommandType CommandType { get; set; } = CommandType.Text;
    public override bool DesignTimeVisible { get; set; }
    public override UpdateRowSource UpdatedRowSource { get; set; }
    protected override DbConnection? DbConnection
    {
        get => _conn;
        set => _conn = (SmartWireConnection?)value;
    }
    protected override DbParameterCollection DbParameterCollection => _params;
    protected override DbTransaction? DbTransaction { get; set; }

    private SmartWireConnection Conn =>
        _conn ?? throw new SmartWireException("command has no connection");

    public override int ExecuteNonQuery()
    {
        Conn.Wire.Query(Render());
        return (int)Math.Max(Conn.Wire.LastUpdateCount, 0);
    }

    public override object? ExecuteScalar()
    {
        var r = Conn.Wire.Query(Render());
        return r is { Rows.Count: > 0 } ? r.Rows[0][0] : null;
    }

    protected override DbDataReader ExecuteDbDataReader(CommandBehavior behavior)
    {
        var r = Conn.Wire.Query(Render())
            ?? throw new SmartWireException($"statement returned no result set: {CommandText}");
        return new SmartWireDataReader(r);
    }

    public override void Cancel() { /* one statement in flight; nothing to cancel */ }
    public override void Prepare() { /* client-side binding: nothing to prepare */ }
    protected override DbParameter CreateDbParameter() => new SmartWireParameter();

    /// <summary>Substitute @name parameters for their SQL literals (GH #80).
    /// The scanner skips '...' literals and "..." identifiers (a doubled
    /// quote is an escape), -- comments to end of line and block
    /// comments, so an @name counts only outside all of them. An
    /// unterminated literal, identifier or block comment throws, because a
    /// guess there lets a bound value become SQL.</summary>
    internal string Render()
    {
        if (_params.Count == 0) return CommandText;
        var sql = CommandText;
        var outp = new StringBuilder(sql.Length + 32);
        int n = sql.Length;
        int i = 0;
        while (i < n)
        {
            char ch = sql[i];
            int start = i;
            if (ch == '\'' || ch == '"')
            {
                i++;
                while (true)
                {
                    if (i >= n)
                        throw new SmartWireException(ch == '\''
                            ? "unterminated string literal in SQL text"
                            : "unterminated quoted identifier in SQL text");
                    if (sql[i] == ch)
                    {
                        i++;
                        if (i < n && sql[i] == ch) { i++; continue; }
                        break;
                    }
                    i++;
                }
                outp.Append(sql, start, i - start);
            }
            else if (ch == '-' && i + 1 < n && sql[i + 1] == '-')
            {
                while (i < n && sql[i] != '\n') i++;
                outp.Append(sql, start, i - start);
            }
            else if (ch == '/' && i + 1 < n && sql[i + 1] == '*')
            {
                int depth = 0;
                while (true)
                {
                    if (i >= n) throw new SmartWireException("unterminated block comment in SQL text");
                    if (sql[i] == '/' && i + 1 < n && sql[i + 1] == '*')
                    {
                        if (depth > 0) throw new SmartWireException("nested block comment in SQL text (refused: the server's nesting rule is not assumed)");
                        depth++; i += 2;
                    }
                    else if (sql[i] == '*' && i + 1 < n && sql[i + 1] == '/')
                    {
                        depth--; i += 2;
                        if (depth == 0) break;
                    }
                    else i++;
                }
                outp.Append(sql, start, i - start);
            }
            else if (ch == '@')
            {
                int j = i + 1;
                while (j < n && (char.IsLetterOrDigit(sql[j]) || sql[j] == '_')) j++;
                var p = _params.Find(sql[i..j]);
                if (p is not null)
                {
                    outp.Append(Literal(p.Value));
                    i = j;
                }
                else
                {
                    outp.Append(ch);
                    i++;
                }
            }
            else
            {
                outp.Append(ch);
                i++;
            }
        }
        return outp.ToString();
    }

    /// <summary>One bound value → one SQL literal (the security boundary).</summary>
    internal static string Literal(object? v) => v switch
    {
        null or DBNull => "NULL",
        bool b => b ? "true" : "false",
        // Numbers get a leading space so a sign cannot join the template
        // text: "100-@x" with -1 must not render "100--1", where "--" starts a
        // line comment and drops the rest of the statement (#46).
        sbyte or byte or short or ushort or int or uint or long or ulong
            => " " + Convert.ToString(v, CultureInfo.InvariantCulture),
        // #93: NaN and infinity have no SQL literal; "NaN" / "Infinity" would
        // reach the server as a bare identifier. Refuse them.
        float f when !float.IsFinite(f) => throw new SmartWireException($"NaN and infinity have no SQL literal: {f}"),
        double d when !double.IsFinite(d) => throw new SmartWireException($"NaN and infinity have no SQL literal: {d}"),
        float f => " " + f.ToString("R", CultureInfo.InvariantCulture),
        double d => " " + d.ToString("R", CultureInfo.InvariantCulture),
        decimal m => " " + m.ToString(CultureInfo.InvariantCulture),
        DateOnly d => $"DATE '{d:yyyy-MM-dd}'",
        TimeOnly t => $"TIME '{t:HH:mm:ss}'",
        DateTime dt => $"TIMESTAMP '{dt:yyyy-MM-dd HH:mm:ss.ffffff}'",
        // everything else is text: quote and double every embedded quote
        _ => TextLiteral(v.ToString()!),
    };

    /// <summary>
    /// Quote a text value, doubling every embedded quote — and refuse an
    /// embedded NUL (GH #4).
    /// </summary>
    /// <remarks>
    /// The simple-query wire message is the SQL text followed by a single
    /// trailing NUL, so the appliance reads the statement as a C string. A NUL
    /// inside a parameter therefore TRUNCATES the query at that point: the
    /// server executes a prefix of what we built and silently drops the rest,
    /// including any trailing predicate (<c>... WHERE name = '&lt;param&gt;' AND
    /// deleted = false</c>). That is a NUL-truncation injection, not a display
    /// bug, so it is refused rather than escaped — a NUL has no representation
    /// in a Netezza string literal to escape it into.
    /// </remarks>
    internal static string TextLiteral(string s)
    {
        if (s.IndexOf('\0') >= 0)
        {
            throw new ArgumentException(
                "parameter value contains a NUL byte, which would truncate the query on the wire");
        }
        return "'" + s.Replace("'", "''") + "'";
    }
}
