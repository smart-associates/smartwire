using System.Collections;
using System.Data;
using System.Data.Common;
using System.Globalization;
using SmartAssociates.SmartWire.Protocol;

namespace SmartAssociates.SmartWire;

/// <summary>
/// Forward-only, read-only reader over the decoded result sets of one SQL
/// text, in server order (#155: <see cref="NextResult"/> moves to the next
/// one). The wire layer already produced every value as a correctly-decoded
/// string (or null for SQL NULL); the typed getters parse on demand using the
/// invariant culture, so results do not change with the host's locale.
/// </summary>
public sealed class SmartWireDataReader : DbDataReader
{
    private static readonly NpsResult NoSet = new();
    private readonly List<NpsResult> _sets;
    private int _set;
    private NpsResult _r;
    private int _row = -1;
    private readonly int _affected;

    internal SmartWireDataReader(List<NpsResult> sets, int recordsAffected, IReadOnlyList<string> notices)
    {
        _sets = sets;
        _r = sets.Count > 0 ? sets[0] : NoSet;
        _affected = recordsAffected;
        Notices = notices;
    }

    /// <summary>The NOTICE texts of the statement (#155): the EXPLAIN plan,
    /// a SHOW answer. A text with only notices gives FieldCount 0.</summary>
    public IReadOnlyList<string> Notices { get; }

    public override int FieldCount => _r.Columns.Count;
    public override bool HasRows => _r.Rows.Count > 0;
    private bool _closed;
    // #438: IsClosed was always false, and Read() after Close() returned
    // false with no error. A closed reader now says so and refuses use.
    public override bool IsClosed => _closed;
    public override void Close() => _closed = true;
    private void Open()
    {
        if (_closed) throw new InvalidOperationException("the data reader is closed");
    }
    /// <summary>The sum of the INSERT, UPDATE and DELETE counts of the text;
    /// -1 when no statement has a count (SELECT only).</summary>
    public override int RecordsAffected => _affected;
    public override int Depth => 0;

    public override bool Read()
    {
        Open();
        if (_row + 1 >= _r.Rows.Count) { _row = _r.Rows.Count; return false; }
        _row++;
        return true;
    }

    /// <summary>Move to the next result set of a multi-statement text.</summary>
    public override bool NextResult()
    {
        Open();
        if (_set + 1 >= _sets.Count)
        {
            _set = _sets.Count;
            _r = NoSet;
            _row = -1;
            return false;
        }
        _r = _sets[++_set];
        _row = -1;
        return true;
    }

    private string? Cell(int ordinal)
    {
        Open();
        if (_row < 0 || _row >= _r.Rows.Count)
            throw new SmartWireException("no current row (call Read() first)");
        return _r.Rows[_row][ordinal];
    }
    private string Required(int ordinal) =>
        Cell(ordinal) ?? throw new SmartWireException($"column {ordinal} is NULL — check IsDBNull first");

    public override bool IsDBNull(int ordinal) => Cell(ordinal) is null;
    // #438: GetValue returned the text of every column, while GetFieldType
    // said Int32 or DateTime, so GetFieldValue<int> threw InvalidCastException.
    // The value now has the CLR type that GetFieldType gives.
    public override object GetValue(int ordinal)
        => Cell(ordinal) is { } text ? Typed(text, _r.Columns[ordinal].Oid) : DBNull.Value;

    /// <summary>The CLR value of one decoded text for a column OID; the type
    /// is always <see cref="FieldType"/> of the OID.</summary>
    internal static object Typed(string text, int oid)
    {
        var inv = CultureInfo.InvariantCulture;
        try
        {
            return oid switch
            {
                16 => ParseBool(text),
                2500 or 21 => short.Parse(text, NumberStyles.Integer, inv),
                23 => int.Parse(text, NumberStyles.Integer, inv),
                20 => long.Parse(text, NumberStyles.Integer, inv),
                700 => float.Parse(text, NumberStyles.Float, inv),
                701 => double.Parse(text, NumberStyles.Float, inv),
                1700 => ParseDecimalExact(text),
                1082 => ParseDate(text),
                1114 or 1184 => ParseTimestamp(text),
                1083 => ParseTime(text),
                2568 or 2552 => Bytes(text),
                _ => text,
            };
        }
        catch (OverflowException)
        {
            // A NUMERIC(38) can hold more digits than System.Decimal (28-29).
            throw new SmartWireException($"the value '{text}' does not fit in {FieldType(oid).Name}; read it with GetString");
        }
        catch (FormatException) when (text.EndsWith(" BC", StringComparison.Ordinal))
        {
            // #528: System.DateTime has no year before 1 AD.
            throw new SmartWireException($"the value '{text}' is a BC date, which System.DateTime cannot hold; read it with GetString");
        }
        catch (FormatException)
        {
            throw new SmartWireException($"the server text '{text}' is not a valid {FieldType(oid).Name} value");
        }
    }

    /// <summary>#528: the decoder keeps each binary byte as one char
    /// (U+0000..U+00FF), so the bytes come back 1:1. Before, GetValue of a
    /// VARBINARY gave that text, not a byte[].</summary>
    private static byte[] Bytes(string text)
    {
        var b = new byte[text.Length];
        for (int i = 0; i < text.Length; i++)
            b[i] = text[i] <= 0xFF ? (byte)text[i] : throw new FormatException();
        return b;
    }

    private static readonly string[] DateFormats = { "yyyy-MM-dd" };
    private static readonly string[] TimestampFormats = { "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss.FFFFFF" };
    private static readonly string[] TimeFormats = { @"hh\:mm\:ss", @"hh\:mm\:ss\.FFFFFF" };
    private static DateTime ParseDate(string t)
        => DateTime.ParseExact(t, DateFormats, CultureInfo.InvariantCulture, DateTimeStyles.None);
    private static DateTime ParseTimestamp(string t)
        => DateTime.ParseExact(t, TimestampFormats, CultureInfo.InvariantCulture, DateTimeStyles.None);
    private static TimeSpan ParseTime(string t)
        => TimeSpan.ParseExact(t, TimeFormats, CultureInfo.InvariantCulture);
    // #438: any text that was not t/true/1 read as false (also 'o''brien').
    private static bool ParseBool(string t) => t.Trim().ToLowerInvariant() switch
    {
        "t" or "true" or "1" or "y" or "yes" or "on" => true,
        "f" or "false" or "0" or "n" or "no" or "off" => false,
        _ => throw new FormatException(),
    };
    public override int GetValues(object[] values)
    {
        int n = Math.Min(values.Length, FieldCount);
        for (int i = 0; i < n; i++) values[i] = GetValue(i);
        return n;
    }

    public override string GetString(int ordinal) => Required(ordinal);
    public override bool GetBoolean(int ordinal)
    {
        var v = Required(ordinal);
        try { return ParseBool(v); }
        catch (FormatException) { throw new InvalidCastException($"column {ordinal}: the value '{v}' is not a boolean"); }
    }
    public override byte GetByte(int ordinal) => byte.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override short GetInt16(int ordinal) => short.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override int GetInt32(int ordinal) => int.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override long GetInt64(int ordinal) => long.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override float GetFloat(int ordinal) => float.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override double GetDouble(int ordinal) => double.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override decimal GetDecimal(int ordinal)
    {
        string text = Required(ordinal);
        try { return ParseDecimalExact(text); }
        catch (OverflowException)
        {
            throw new SmartWireException($"the value '{text}' does not fit in Decimal; read it with GetString");
        }
    }

    /// <summary>Parses a NUMERIC text into a decimal and throws
    /// <see cref="OverflowException"/> when the decimal is not exact.</summary>
    // #675: decimal.Parse rounds in silence when the text has more than
    // 28-29 significant digits, so a NUMERIC(38,10) came back with fewer
    // digits and no error. We compare the digits of the result with the
    // digits of the text and refuse a rounded value.
    internal static decimal ParseDecimalExact(string text)
    {
        decimal d = decimal.Parse(text, NumberStyles.Number, CultureInfo.InvariantCulture);
        if (Digits(text) != Digits(d.ToString(CultureInfo.InvariantCulture)))
            throw new OverflowException($"the value '{text}' has more digits than Decimal holds");
        return d;
    }

    // The significant digits and the sign of a plain decimal text, with the
    // position of the point: "-001.2300" and "-1.23" give the same key.
    private static string Digits(string s)
    {
        s = s.Trim();
        bool neg = s.StartsWith('-');
        s = s.TrimStart('+', '-');
        int dot = s.IndexOf('.');
        string ip = (dot < 0 ? s : s[..dot]).TrimStart('0');
        string fp = (dot < 0 ? "" : s[(dot + 1)..]).TrimEnd('0');
        if (ip.Length == 0 && fp.Length == 0) return "0";
        return (neg ? "-" : "") + ip + "." + fp;
    }
    public override DateTime GetDateTime(int ordinal)
    {
        // #438: a TIME has no date. DateTime.Parse added the date of today.
        if (_r.Columns[ordinal].Oid == 1083)
            throw new InvalidCastException($"column {ordinal} is a TIME, which has no date; use GetTimeSpan or GetFieldValue<TimeSpan>");
        int oid = _r.Columns[ordinal].Oid;
        return oid is 1082 or 1114 or 1184 ? (DateTime)Typed(Required(ordinal), oid)
             : DateTime.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    }
    /// <summary>The value of a TIME column (#438).</summary>
    public TimeSpan GetTimeSpan(int ordinal)
        => _r.Columns[ordinal].Oid == 1083 ? ParseTime(Required(ordinal))
         : TimeSpan.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override Guid GetGuid(int ordinal) => Guid.Parse(Required(ordinal));
    // #438: an empty string threw IndexOutOfRangeException.
    public override char GetChar(int ordinal)
    {
        var v = Required(ordinal);
        return v.Length > 0 ? v[0] : throw new InvalidCastException($"column {ordinal} is an empty string and has no character");
    }

    public override string GetName(int ordinal) => _r.Columns[ordinal].Name;
    public override int GetOrdinal(string name)
    {
        for (int i = 0; i < _r.Columns.Count; i++)
            if (_r.Columns[i].Name.Equals(name, StringComparison.OrdinalIgnoreCase)) return i;
        throw new SmartWireException($"no such column: {name}");
    }
    public override object this[int ordinal] => GetValue(ordinal);
    public override object this[string name] => GetValue(GetOrdinal(name));

    /// <summary>NPS type name from the PG-style OID in the row descriptor.</summary>
    public override string GetDataTypeName(int ordinal) => _r.Columns[ordinal].Oid switch
    {
        16 => "BOOL", 21 => "INT2", 23 => "INT4", 20 => "INT8",
        700 => "FLOAT4", 701 => "FLOAT8", 1700 => "NUMERIC",
        1082 => "DATE", 1083 => "TIME", 1114 => "TIMESTAMP",
        18 => "CHAR", 1042 => "BPCHAR", 1043 => "VARCHAR",
        2522 => "NCHAR", 2530 => "NVARCHAR", 25 => "TEXT",
        // #438: OIDs that NPS 7.2 and 11.2 send (measured live).
        2500 => "BYTEINT", 1184 => "TIMESTAMP", 1186 => "INTERVAL", 1266 => "TIMETZ",
        2568 => "VARBINARY", 2552 => "ST_GEOMETRY",
        _ => "OTHER",
    };
    public override Type GetFieldType(int ordinal) => FieldType(_r.Columns[ordinal].Oid);
    /// <summary>The CLR type of a column OID. <see cref="Typed"/> must agree.
    /// NPS sends TIMESTAMP as 1184 and BYTEINT as 2500 (#438). TIME is a
    /// TimeSpan: it has no date. INTERVAL and TIMETZ stay text.</summary>
    internal static Type FieldType(int oid) => oid switch
    {
        16 => typeof(bool),
        2500 or 21 => typeof(short), 23 => typeof(int), 20 => typeof(long),
        700 => typeof(float), 701 => typeof(double), 1700 => typeof(decimal),
        1082 or 1114 or 1184 => typeof(DateTime),
        1083 => typeof(TimeSpan),
        2568 or 2552 => typeof(byte[]),
        _ => typeof(string),
    };

    /// <summary>#438: the schema table that DataTable.Load, DbDataAdapter
    /// and ORMs read. The row description gives name and type only, so
    /// size, precision and nullability are unknown (DBNull / true).</summary>
    public override DataTable GetSchemaTable()
    {
        Open();
        var t = new DataTable("SchemaTable");
        t.Columns.Add(SchemaTableColumn.ColumnName, typeof(string));
        t.Columns.Add(SchemaTableColumn.ColumnOrdinal, typeof(int));
        t.Columns.Add(SchemaTableColumn.ColumnSize, typeof(int));
        t.Columns.Add(SchemaTableColumn.NumericPrecision, typeof(short));
        t.Columns.Add(SchemaTableColumn.NumericScale, typeof(short));
        t.Columns.Add(SchemaTableColumn.DataType, typeof(Type));
        t.Columns.Add("DataTypeName", typeof(string));
        t.Columns.Add(SchemaTableColumn.ProviderType, typeof(int));
        t.Columns.Add(SchemaTableColumn.AllowDBNull, typeof(bool));
        t.Columns.Add(SchemaTableColumn.IsLong, typeof(bool));
        t.Columns.Add(SchemaTableOptionalColumn.IsReadOnly, typeof(bool));
        t.Columns.Add(SchemaTableColumn.IsUnique, typeof(bool));
        t.Columns.Add(SchemaTableColumn.IsKey, typeof(bool));
        t.Columns.Add(SchemaTableColumn.BaseColumnName, typeof(string));
        t.Columns.Add(SchemaTableColumn.BaseTableName, typeof(string));
        t.Columns.Add(SchemaTableColumn.BaseSchemaName, typeof(string));
        t.Columns.Add(SchemaTableOptionalColumn.IsAutoIncrement, typeof(bool));
        for (int i = 0; i < FieldCount; i++)
        {
            var r = t.NewRow();
            r[SchemaTableColumn.ColumnName] = GetName(i);
            r[SchemaTableColumn.ColumnOrdinal] = i;
            r[SchemaTableColumn.ColumnSize] = -1;
            r[SchemaTableColumn.NumericPrecision] = DBNull.Value;
            r[SchemaTableColumn.NumericScale] = DBNull.Value;
            r[SchemaTableColumn.DataType] = GetFieldType(i);
            r["DataTypeName"] = GetDataTypeName(i);
            r[SchemaTableColumn.ProviderType] = _r.Columns[i].Oid;
            r[SchemaTableColumn.AllowDBNull] = true;
            r[SchemaTableColumn.IsLong] = false;
            r[SchemaTableOptionalColumn.IsReadOnly] = true;
            r[SchemaTableColumn.IsUnique] = false;
            r[SchemaTableColumn.IsKey] = false;
            r[SchemaTableColumn.BaseColumnName] = GetName(i);
            r[SchemaTableColumn.BaseTableName] = DBNull.Value;
            r[SchemaTableColumn.BaseSchemaName] = DBNull.Value;
            r[SchemaTableOptionalColumn.IsAutoIncrement] = false;
            t.Rows.Add(r);
        }
        return t;
    }

    public override IEnumerator GetEnumerator() => new DbEnumerator(this);

    // Streaming LOB access is out of scope for text-rendered results.
    /// <summary>#528: the bytes of a VARBINARY or ST_GEOMETRY column, by
    /// the ADO.NET contract (a null buffer gives the length).</summary>
    public override long GetBytes(int ordinal, long dataOffset, byte[]? buffer, int bufferOffset, int length)
    {
        if (_r.Columns[ordinal].Oid is not (2568 or 2552))
            throw new InvalidCastException($"column {ordinal} is not binary; GetBytes reads VARBINARY and ST_GEOMETRY only");
        var b = Bytes(Required(ordinal));
        if (buffer is null) return b.Length;
        if (dataOffset < 0 || dataOffset > b.Length) throw new ArgumentOutOfRangeException(nameof(dataOffset));
        int n = (int)Math.Min(length, b.Length - dataOffset);
        Array.Copy(b, dataOffset, buffer, bufferOffset, n);
        return n;
    }
    public override long GetChars(int ordinal, long dataOffset, char[]? buffer, int bufferOffset, int length)
        => throw new NotSupportedException("netezza: GetChars not supported (use GetString)");
}
