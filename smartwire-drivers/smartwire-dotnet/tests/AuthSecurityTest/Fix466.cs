using System.Reflection;
using SmartAssociates.SmartWire;

// #466: an unload replaces the file, and a relative name resolves against
// LocalDataDir. #488: SET DATESTYLE is refused before the send. #450:
// TcpKeepalive accepts true/false/1/0/yes/no/on/off in any case.
internal static class Fix466
{
    private const BindingFlags Priv = BindingFlags.NonPublic | BindingFlags.Static;

    private static string Unload(string path, string data, string? dir)
    {
        var frame = (byte[])typeof(Contain51).GetMethod("Unload", Priv)!.Invoke(null, new object[] { path, data })!;
        var r = typeof(Contain51).GetMethod("Q", Priv)!.Invoke(null, new object?[] { frame, dir })!;
        return (string)r.GetType().GetField("Item1")!.GetValue(r)!;
    }

    public static void Run()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"sw466_{Environment.ProcessId}");
        Directory.CreateDirectory(dir);
        try
        {
            foreach (var root in new[] { dir, null })
            {
                string target = Path.Combine(dir, "out.txt");
                File.WriteAllText(target, string.Concat(Enumerable.Repeat("OLD-ROW\n", 5)));
                for (int i = 0; i < 2; i++)
                {
                    string m = Unload(target, "ROW\n", root);
                    T.Check(m == "OK", $"#466 unload {i} root={root ?? "null"}: {m}");
                }
                T.Check(File.ReadAllText(target) == "ROW\n",
                    $"#466 root={root ?? "null"}: two unloads give the rows once: {File.ReadAllText(target).Replace("\n", "|")}");
            }
            string mr = Unload("rel466.txt", "REL\n", dir);
            string rel = Path.Combine(dir, "rel466.txt");
            T.Check(mr == "OK" && File.Exists(rel) && File.ReadAllText(rel) == "REL\n",
                $"#466 a relative name lands in LocalDataDir: {mr}");
            T.Check(!File.Exists("rel466.txt"), "#466 a relative name does not go to the working directory");
            if (File.Exists("rel466.txt")) File.Delete("rel466.txt");
        }
        finally { Directory.Delete(dir, true); }

        foreach (var q in new[] { "SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'", "  /* c */ Set  DateStyle = ISO",
                                  "select 1; SET DATESTYLE TO SQL", "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german" })
            T.Check(SmartWireConnection.SetsDatestyle(q), $"#488 detected: {q}");
        foreach (var q in new[] { "select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1", "SET TIME ZONE 'UTC'",
                                  "select datestyle from t", "select 1 as \"x;set datestyle\"", "SHOW DATESTYLE" })
            T.Check(!SmartWireConnection.SetsDatestyle(q), $"#488 not refused: {q}");
        // The command refuses before it needs a connection, so nothing is sent.
        try
        {
            new SmartWireCommand { CommandText = "SET DATESTYLE TO 'GERMAN'" }.ExecuteNonQuery();
            T.Check(false, "#488 ExecuteNonQuery: SET DATESTYLE not refused");
        }
        catch (SmartWireException e) { T.Check(e.Message.Contains("#488"), $"#488 ExecuteNonQuery: {e.Message}"); }

        if (!(OperatingSystem.IsLinux() || OperatingSystem.IsWindows() || OperatingSystem.IsMacOS())) return;
        var probe = typeof(KeepAlive257).GetMethod("Probe", Priv)!;
        int On(string extra)
        {
            var r = probe.Invoke(null, new object[] { extra })!;
            return (int)r.GetType().GetField("Item1")!.GetValue(r)!;
        }
        foreach (var v in new[] { "no", "NO", "off", "0", "False" })
            T.Check(On("TcpKeepalive=" + v) == 0, $"#450 TcpKeepalive={v} turns keepalive off");
        foreach (var v in new[] { "yes", "On", "1", "TRUE" })
            T.Check(On("TcpKeepalive=" + v) > 0, $"#450 TcpKeepalive={v} turns keepalive on");
        var bad = typeof(KeepAlive257).GetMethod("BadOpen", Priv)!;
        foreach (var v in new[] { "maybe", "2", "nein" })
        {
            string m = (string)bad.Invoke(null, new object[] { "TcpKeepalive=" + v })!;
            T.Check(m.StartsWith("SmartWireException") && m.Contains("TcpKeepalive"), $"#450 TcpKeepalive={v} refused: {m}");
        }
    }
}
