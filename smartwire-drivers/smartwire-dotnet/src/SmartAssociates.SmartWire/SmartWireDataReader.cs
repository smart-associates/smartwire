using System.Collections;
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
    public override bool IsClosed => false;
    /// <summary>The sum of the INSERT, UPDATE and DELETE counts of the text;
    /// -1 when no statement has a count (SELECT only).</summary>
    public override int RecordsAffected => _affected;
    public override int Depth => 0;

    public override bool Read()
    {
        if (_row + 1 >= _r.Rows.Count) { _row = _r.Rows.Count; return false; }
        _row++;
        return true;
    }

    /// <summary>Move to the next result set of a multi-statement text.</summary>
    public override bool NextResult()
    {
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
        if (_row < 0 || _row >= _r.Rows.Count)
            throw new SmartWireException("no current row (call Read() first)");
        return _r.Rows[_row][ordinal];
    }
    private string Required(int ordinal) =>
        Cell(ordinal) ?? throw new SmartWireException($"column {ordinal} is NULL — check IsDBNull first");

    public override bool IsDBNull(int ordinal) => Cell(ordinal) is null;
    public override object GetValue(int ordinal) => (object?)Cell(ordinal) ?? DBNull.Value;
    public override int GetValues(object[] values)
    {
        int n = Math.Min(values.Length, FieldCount);
        for (int i = 0; i < n; i++) values[i] = GetValue(i);
        return n;
    }

    public override string GetString(int ordinal) => Required(ordinal);
    public override bool GetBoolean(int ordinal)
    {
        var v = Required(ordinal).Trim();
        return v is "t" or "true" or "1" or "T" or "TRUE";
    }
    public override byte GetByte(int ordinal) => byte.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override short GetInt16(int ordinal) => short.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override int GetInt32(int ordinal) => int.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override long GetInt64(int ordinal) => long.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override float GetFloat(int ordinal) => float.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override double GetDouble(int ordinal) => double.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override decimal GetDecimal(int ordinal) => decimal.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override DateTime GetDateTime(int ordinal)
        => DateTime.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override Guid GetGuid(int ordinal) => Guid.Parse(Required(ordinal));
    public override char GetChar(int ordinal) => Required(ordinal)[0];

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
        _ => "OTHER",
    };
    public override Type GetFieldType(int ordinal) => _r.Columns[ordinal].Oid switch
    {
        16 => typeof(bool),
        21 => typeof(short), 23 => typeof(int), 20 => typeof(long),
        700 => typeof(float), 701 => typeof(double), 1700 => typeof(decimal),
        1082 or 1083 or 1114 => typeof(DateTime),
        _ => typeof(string),
    };

    public override IEnumerator GetEnumerator() => new DbEnumerator(this);

    // Streaming LOB access is out of scope for text-rendered results.
    public override long GetBytes(int ordinal, long dataOffset, byte[]? buffer, int bufferOffset, int length)
        => throw new NotSupportedException("netezza: GetBytes not supported (values are text-rendered)");
    public override long GetChars(int ordinal, long dataOffset, char[]? buffer, int bufferOffset, int length)
        => throw new NotSupportedException("netezza: GetChars not supported (use GetString)");
}
