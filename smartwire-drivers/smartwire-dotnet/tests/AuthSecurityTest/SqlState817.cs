using System.Data.Common;
using SmartAssociates.SmartWire;

// (#817) NPS sends no SQLSTATE in its error frame: only the text. The sync
// Python driver and JDBC map the text to a SQLSTATE; the .NET driver gave
// SqlState null for every server error, so a caller had to parse English.
internal static class SqlState817
{
    public static void Run()
    {
        // A server error through the public API carries the mapped SQLSTATE.
        {
            using var f = new Wire155.Nps();
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT 1/0";
            string? state = "not thrown";
            try { cmd.ExecuteNonQuery(); }
            catch (DbException e) { state = e.SqlState; }
            T.Check(state == "22012", $"#817 'Divide by 0' gives SqlState 22012 through DbException.SqlState: {state}");
            // The same through a reader.
            cmd.CommandText = "SELECT 1/0";
            state = "not thrown";
            try { using var r = cmd.ExecuteReader(); while (r.Read()) { } }
            catch (SmartWireException e) { state = e.SqlState; }
            T.Check(state == "22012", $"#817 a reader error gives SqlState 22012: {state}");
        }
        // The rules: first active match in rule_order wins; no match is null.
        T.Check(ErrorRules.SqlStateFor("ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ") == "42P01",
            "#817 a missing table maps to 42P01");
        T.Check(ErrorRules.SqlStateFor("ERROR:  value too large for column") == "22001", "#817 too long maps to 22001");
        T.Check(ErrorRules.SqlStateFor("ERROR:  Query was cancelled.") == "57014", "#817 a cancel maps to 57014");
        T.Check(ErrorRules.SqlStateFor("ERROR:  something new") is null, "#817 an unknown text gives null, not a guess");
        // The rules are data: one changed row changes the mapping.
        var rules = ErrorRules.Parse("""{"rules":[{"rule_order":2,"is_active":true,"match":"boom","sqlstate":"XX002"},{"rule_order":1,"is_active":true,"match":"boom","sqlstate":"XX001"},{"rule_order":0,"is_active":false,"match":"boom","sqlstate":"XX000"}]}""");
        T.Check(ErrorRules.SqlStateFor("big BOOM", rules) == "XX001", "#817 the lowest active rule_order wins; an inactive row is skipped");
        // Drift guard: the embedded table is the same file as the Python
        // driver's error-rules.json, so one row changes both drivers.
        var py = FindUp("smartwire-drivers/smartwire-python/driver-src/smartwire/error-rules.json");
        T.Check(py is not null && File.ReadAllBytes(py).AsSpan().SequenceEqual(ErrorRules.ShippedBytes()),
            "#817 the embedded error-rules.json is byte-equal to the Python driver's copy");
    }

    private static string? FindUp(string rel)
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            var p = Path.Combine(d.FullName, rel);
            if (File.Exists(p)) return p;
        }
        return null;
    }
}
