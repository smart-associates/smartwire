using System.Text;
using SmartAssociates.SmartWire.Protocol;
using static Malformed52;

// #862: a failed unload left the file that the driver created, often with
// 0 bytes, and the #656 no-overwrite rule then refused the retry. When the
// driver created the file in this statement (an exclusive create), a failed
// unload removes it, but only while the name still points at that file.
// Overwrite mode and a FIFO keep their behaviour. The error text stays.
internal static class Fix862
{
    private static byte[] Head(string path) => Cat(
        new[] { (byte)'u', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[26],
        BE(Encoding.UTF8.GetByteCount(path)), Encoding.UTF8.GetBytes(path),
        new[] { (byte)'U', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[4],
        BE(1), BE(4), Encoding.UTF8.GetBytes("ROW\n"));

    private static byte[] P16(string s) => Cat(new[] { (byte)(s.Length >> 8), (byte)s.Length }, Encoding.UTF8.GetBytes(s));

    /// <summary>The server ends the data with DONE, then fails the statement.</summary>
    internal static byte[] ServerError(string path) => Cat(Head(path), BE(3),
        Frame('E', Encoding.UTF8.GetBytes("ERROR:  T862 bad row\0")), Frame('Z', Array.Empty<byte>()));

    /// <summary>The server sends EXTAB_SOCK_ERROR in the data stream.</summary>
    internal static byte[] SockError(string path) => Cat(Head(path), BE(2), P16("T862 sock error"), P16("obj"));

    public static void Run()
    {
        if (OperatingSystem.IsWindows()) { Console.WriteLine("Fix862: skipped on Windows"); return; }
        string dir = Path.Combine(Path.GetTempPath(), $"sw862_{Environment.ProcessId}");
        Directory.CreateDirectory(dir);
        try
        {
            foreach (var root in new[] { (string?)null, dir })
            {
                string tag = root is null ? "null" : "dir";
                foreach (var (kind, build, mark) in new (string, Func<string, byte[]>, string)[]
                         { ("E", ServerError, "T862 bad row"), ("sock", SockError, "T862 sock error") })
                {
                    string f = Path.Combine(dir, $"new_{tag}_{kind}.dat");
                    var ((m, _), _) = Contain51.QModeWp(build(f), root, false, false);
                    T.Check(m.Contains(mark) && !File.Exists(f), $"#862 root={tag} {kind}: the created file is removed, the error stays: {m}");
                    (m, _) = Contain51.QMode(Contain51.Unload(f, "OK-ROW\n"), root, false);
                    T.Check(m == "OK" && File.ReadAllText(f) == "OK-ROW\n", $"#862 root={tag} {kind}: the retry works: {m}");
                }
                // Overwrite mode: the file was not created by this statement; it stays.
                string ow = Path.Combine(dir, $"ow_{tag}.dat");
                File.WriteAllText(ow, "OLD\n");
                var (mo, _) = Contain51.QMode(ServerError(ow), root, true);
                T.Check(mo.Contains("T862 bad row") && File.Exists(ow), $"#862 root={tag}: UnloadOverwrite keeps the file: {mo}");
                // UnloadTimestamp: the stamped file is removed, the taken name stays.
                string taken = Path.Combine(dir, $"ts_{tag}.dat");
                File.WriteAllText(taken, "KEEP\n");
                var ((mt, _), _) = Contain51.QModeWp(ServerError(taken), root, false, true);
                // .NET's "*" pattern also matches the bare name; compare by prefix.
                bool stampLeft = Directory.GetFiles(dir).Any(x => x.StartsWith(taken + ".", StringComparison.Ordinal));
                T.Check(mt.Contains("T862 bad row") && !stampLeft && File.ReadAllText(taken) == "KEEP\n",
                    $"#862 root={tag}: UnloadTimestamp removes the stamped file only: {mt}");
                // Swapped name: another file at the name is never removed.
                string sw = Path.Combine(dir, $"swap_{tag}.dat");
                WireProtocol.ExtTestBeforeCleanup = p =>
                {
                    File.Move(p, p + ".moved");
                    File.WriteAllText(p, "OTHER\n");
                };
                var ((ms, _), _) = Contain51.QModeWp(ServerError(sw), root, false, false);
                WireProtocol.ExtTestBeforeCleanup = null;
                T.Check(ms.Contains("T862 bad row") && File.Exists(sw) && File.ReadAllText(sw) == "OTHER\n"
                        && ms.Contains("WARNING") && ms.Contains("not removed"),
                    $"#862 root={tag}: a swapped name is not removed, a warning is added: {ms}");
                // Two statements: the first unload completes ('C'), the
                // second statement fails. The first file is a good result.
                string first = Path.Combine(dir, $"first_{tag}.dat");
                var two = Cat(Head(first), BE(3), Frame('C', Encoding.UTF8.GetBytes("CREATE EXTERNAL TABLE\0")),
                    Frame('E', Encoding.UTF8.GetBytes("ERROR:  T862 second statement\0")), Frame('Z', Array.Empty<byte>()));
                var ((m2, _), _) = Contain51.QModeWp(two, root, false, false);
                T.Check(m2.Contains("T862 second statement") && File.Exists(first) && File.ReadAllText(first) == "ROW\n",
                    $"#862 root={tag}: a later statement's error keeps the earlier unload file: {m2}");
                // Success: the file stays.
                string ok = Path.Combine(dir, $"ok_{tag}.dat");
                var (mk, _) = Contain51.QMode(Contain51.Unload(ok, "ROW\n"), root, false);
                T.Check(mk == "OK" && File.Exists(ok), $"#862 root={tag}: a good unload keeps the file: {mk}");
            }
            if (OperatingSystem.IsLinux())
            {
                // A FIFO is not created by the driver; it is never removed.
                string fifo = Path.Combine(dir, "pipe");
                System.Diagnostics.Process.Start("mkfifo", fifo)!.WaitForExit();
                using var reader = Fix656.OpenFifoReader(fifo);
                var (mf, _) = Contain51.QMode(ServerError(fifo), null, false);
                T.Check(mf.Contains("T862 bad row") && File.Exists(fifo), $"#862: a FIFO stays after a failed unload: {mf}");
            }
        }
        finally
        {
            WireProtocol.ExtTestBeforeCleanup = null;
            Directory.Delete(dir, true);
        }
    }
}
