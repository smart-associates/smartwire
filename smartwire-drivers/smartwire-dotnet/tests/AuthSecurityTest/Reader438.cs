using System.Data;
using System.Globalization;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#438) The reader returned text for every column while GetFieldType said
// Int32 or DateTime; GetSchemaTable threw; IsClosed stayed false after
// Close(); ExecuteScalar gave null for a SQL NULL and text for a value;
// GetChar('') threw IndexOutOfRange; GetDateTime of a TIME added today's
// date; GetBoolean read any text as false. The OIDs are the ones NPS 7.2
// and 11.2 send (measured live): BYTEINT 2500, TIMESTAMP 1184.
internal static class Reader438
{
    private static SmartWireDataReader Reader(params (string Name, int Oid, string? Text)[] cols)
    {
        var r = new NpsResult();
        foreach (var c in cols) r.Columns.Add(new NpsColumn(c.Name, c.Oid));
        r.Rows.Add(cols.Select(c => c.Text).ToArray());
        return new SmartWireDataReader(new List<NpsResult> { r }, -1, Array.Empty<string>());
    }

    private static string Err(Func<object?> f)
    {
        try { return "OK " + Convert.ToString(f(), CultureInfo.InvariantCulture); }
        catch (Exception e) { return e.GetType().Name + ": " + e.Message; }
    }

    public static void Run()
    {
        var r = Reader(("I", 23, "1"), ("TS", 1184, "2026-07-22 13:45:06.5"), ("BT", 2500, "-5"), ("S", 1043, ""),
                       ("N", 1700, "3.125"), ("B", 16, "t"), ("D", 1082, "2026-07-22"), ("T", 1083, "13:45:06"),
                       ("L", 20, "-8"), ("F", 701, "2.5"), ("BIG", 1700, "12345678901234567890123456789012.5"),
                       ("BAD", 16, "o'brien"), ("IV", 1186, "1 day"));
        T.Check(r.Read(), "#438 one row");
        for (int i = 0; i < r.FieldCount; i++)
        {
            if (r.GetName(i) == "BIG") continue;
            if (r.GetName(i) == "BAD") continue;
            var v = r.GetValue(i);
            T.Check(v.GetType() == r.GetFieldType(i), $"#438 column {r.GetName(i)}: GetValue type {v.GetType().Name} matches GetFieldType {r.GetFieldType(i).Name}");
        }
        T.Check(Err(() => r.GetFieldValue<int>(0)) == "OK 1", "#438 GetFieldValue<int>: " + Err(() => r.GetFieldValue<int>(0)));
        T.Check(r.GetFieldType(1) == typeof(DateTime) && r.GetDataTypeName(1) == "TIMESTAMP", $"#438 TIMESTAMP (1184) is DateTime: {r.GetFieldType(1)} {r.GetDataTypeName(1)}");
        T.Check(r.GetFieldValue<DateTime>(1) == new DateTime(2026, 7, 22, 13, 45, 6, 500), "#438 TIMESTAMP value with its fraction");
        T.Check(r.GetFieldType(2) == typeof(short) && r.GetDataTypeName(2) == "BYTEINT" && (short)r.GetValue(2) == -5, $"#438 BYTEINT (2500) is Int16: {r.GetFieldType(2)}");
        T.Check(r.GetFieldValue<decimal>(4) == 3.125m, "#438 NUMERIC is decimal");
        T.Check(r.GetFieldValue<bool>(5), "#438 BOOL is bool");
        T.Check(r.GetFieldValue<TimeSpan>(7) == new TimeSpan(13, 45, 6) && r.GetTimeSpan(7) == new TimeSpan(13, 45, 6), "#438 TIME is TimeSpan");
        string dt = Err(() => r.GetDateTime(7));
        T.Check(dt.StartsWith("InvalidCastException"), "#438 GetDateTime of a TIME is refused, got " + dt);
        T.Check(r.GetDateTime(6) == new DateTime(2026, 7, 22), "#438 GetDateTime of a DATE");
        string ch = Err(() => r.GetChar(3));
        T.Check(ch.StartsWith("InvalidCastException") && ch.Contains("empty"), "#438 GetChar of '' is a clear error, got " + ch);
        string bad = Err(() => r.GetBoolean(11));
        T.Check(bad.StartsWith("InvalidCastException"), "#438 GetBoolean of 'o''brien' is refused, got " + bad);
        string big = Err(() => r.GetValue(10));
        T.Check(big.StartsWith("SmartWireException") && big.Contains("GetString"), "#438 a NUMERIC beyond decimal says so, got " + big);
        T.Check(r.GetString(10) == "12345678901234567890123456789012.5", "#438 GetString still reads a big NUMERIC");
        T.Check((string)r.GetValue(12) == "1 day", "#438 INTERVAL stays text");

        string st = Err(() => r.GetSchemaTable());
        T.Check(st.StartsWith("OK"), "#438 GetSchemaTable works, got " + st);
        var sch = r.GetSchemaTable()!;
        T.Check(sch.Rows.Count == r.FieldCount && (string)sch.Rows[0]["ColumnName"] == "I" && (Type)sch.Rows[1]["DataType"] == typeof(DateTime),
            "#438 schema table has one row per column with name and type");
        var table = new DataTable();
        string load = Err(() => { table.Load(Reader(("I", 23, "7"), ("S", 1043, "x"))); return table.Rows.Count; });
        T.Check(load == "OK 1" && table.Columns[0].DataType == typeof(int) && (int)table.Rows[0][0] == 7, "#438 DataTable.Load works, got " + load);

        r.Close();
        T.Check(r.IsClosed, "#438 IsClosed is true after Close()");
        string rd = Err(() => r.Read());
        T.Check(rd.StartsWith("InvalidOperationException"), "#438 Read() after Close() throws, got " + rd);

        // ExecuteScalar through the fake server.
        using var f = new Wire155.Nps();
        using var c = Wire155.Open(f);
        object? Scalar(string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }
        object? n = Scalar("NULLROW");
        T.Check(n is DBNull, $"#438 ExecuteScalar of a SQL NULL is DBNull.Value, got {(n is null ? "null" : n.GetType().Name)}");
        object? none = Scalar("NOROW");
        T.Check(none is null, "#438 ExecuteScalar with no row is null");
        object? one = Scalar("SELECT 5");
        T.Check(one is int i5 && i5 == 5, $"#438 ExecuteScalar of an INT4 is Int32, got {one?.GetType().Name}");
    }
}
