using System.Data;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// #880: ExecuteReader(CommandBehavior.CloseConnection) left the connection
// open after the reader closed, and GetFieldValue<int?> on a NULL threw
// InvalidCastException.
internal static class Reader880
{
    private static string Err(Func<object?> f)
    {
        try { var v = f(); return "OK " + (v is null ? "null" : v.ToString()); }
        catch (Exception e) { return e.GetType().Name + ": " + e.Message; }
    }

    public static void Run()
    {
        // 1. CloseConnection: Dispose and Close of the reader close the connection.
        foreach (bool viaClose in new[] { false, true })
        {
            using var f = new Nps();
            var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 3";
            var r = cmd.ExecuteReader(CommandBehavior.CloseConnection);
            r.Read();   // the reader stops before its end; its own drain reads the rest
            if (viaClose) r.Close(); else r.Dispose();
            T.Check(c.State == ConnectionState.Closed, $"#880 CloseConnection, reader {(viaClose ? "Close" : "Dispose")}: connection {c.State}");
            c.Dispose();
        }
        // Without the flag the connection stays open and usable.
        {
            using var f = new Nps();
            using var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANY 3";
            using (var r = cmd.ExecuteReader()) r.Read();
            cmd.CommandText = "MANY 2";
            int n = 0;
            using (var r = cmd.ExecuteReader()) while (r.Read()) n++;
            T.Check(c.State == ConnectionState.Open && n == 2, $"#880 default behaviour: connection stays open ({c.State}, {n} rows)");
        }
        // A server error in the rest: Close throws it and still closes the connection.
        {
            using var f = new Nps();
            var c = Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "MANYFAIL 3";
            var r = cmd.ExecuteReader(CommandBehavior.CloseConnection);
            r.Read();
            string e = Err(() => { r.Close(); return null; });
            T.Check(e.Contains("Divide by 0") && c.State == ConnectionState.Closed, $"#880 CloseConnection after a late error: {e}, connection {c.State}");
            c.Dispose();
        }

        // 2. GetFieldValue<T> of a Nullable<T> gives null on a NULL.
        var set = new NpsResult();
        set.Columns.Add(new NpsColumn("I", 23));
        set.Columns.Add(new NpsColumn("N", 23));
        set.Rows.Add(new string?[] { "5", null });
        var rd = new SmartWireDataReader(new List<NpsResult> { set }, -1, Array.Empty<string>());
        rd.Read();
        T.Check(Err(() => rd.GetFieldValue<int?>(1)) == "OK null", "#880 GetFieldValue<int?> of NULL: " + Err(() => rd.GetFieldValue<int?>(1)));
        T.Check(Err(() => rd.GetFieldValue<int?>(0)) == "OK 5", "#880 GetFieldValue<int?> of 5: " + Err(() => rd.GetFieldValue<int?>(0)));
        T.Check(Err(() => rd.GetFieldValueAsync<int?>(1).GetAwaiter().GetResult()) == "OK null", "#880 GetFieldValueAsync<int?> of NULL");
        string nn = Err(() => rd.GetFieldValue<int>(1));
        T.Check(nn.StartsWith("InvalidCastException"), "#880 GetFieldValue<int> of NULL keeps its error: " + nn);
    }
}
