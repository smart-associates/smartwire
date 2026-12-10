using System.Diagnostics;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// #859: the off-Linux write open (macOS and Windows). A Linux host runs the
// same code path with WireProtocol.ForcePortableOpen set.
// 1. A link that appears just before the open must not be followed.
// 2. A device (here /dev/zero) must be refused, also with UnloadOverwrite.
// 3. A FIFO with no reader must be refused at once, with no thread that
//    stays blocked.
internal static class Fix859
{
    public static void Run()
    {
        if (!OperatingSystem.IsLinux()) { Console.WriteLine("Fix859: runs on Linux (forced portable path)"); return; }
        string dir = Path.Combine(Path.GetTempPath(), $"sw859_{Environment.ProcessId}");
        Directory.CreateDirectory(dir);
        WireProtocol.ForcePortableOpen = true;
        try
        {
            foreach (var root in new[] { (string?)null, dir })
            {
                string tag = root is null ? "null" : "dir";
                // 1. The race: the name is free at the check, a link at the open.
                string target = Path.Combine(dir, $"race_{tag}.dat"), victim = Path.Combine(dir, $"victim_{tag}.dat");
                WireProtocol.ExtTestBeforeOpen = p => { if (p == target && !File.Exists(target)) File.CreateSymbolicLink(target, victim); };
                var (m, _) = Contain51.QMode(Contain51.Unload(target, "EVIL\n"), root, true);
                WireProtocol.ExtTestBeforeOpen = null;
                T.Check(!File.Exists(victim) && m != "OK", $"#859 root={tag}: a link made in the race is not followed: {m}");

                // 3. A FIFO with no reader: refused fast, no blocked thread left.
                string fifo = Path.Combine(dir, $"pipe_{tag}");
                Process.Start("mkfifo", fifo)!.WaitForExit();
                var sw = Stopwatch.StartNew();
                (m, _) = Contain51.QMode(Contain51.Unload(fifo, "lost"), root, true);
                T.Check(m.Contains("no reader") && sw.ElapsedMilliseconds < 3000,
                    $"#859 root={tag}: FIFO with no reader refused at once ({sw.ElapsedMilliseconds} ms): {m}");
                // A FIFO with a reader still works.
                using (var reader = Fix656.OpenFifoReader(fifo))
                {
                    (m, _) = Contain51.QMode(Contain51.Unload(fifo, "piped"), root, true);
                    T.Check(m == "OK" && Fix656.ReadNow(reader) == "piped", $"#859 root={tag}: FIFO with a reader works: {m}");
                }
                // A regular file is still replaced.
                string plain = Path.Combine(dir, $"plain_{tag}.dat");
                File.WriteAllText(plain, "OLD-CONTENT\n");
                (m, _) = Contain51.QMode(Contain51.Unload(plain, "NEW\n"), root, true);
                T.Check(m == "OK" && File.ReadAllText(plain) == "NEW\n", $"#859 root={tag}: overwrite of a file works: {m}");
            }
            // 2. A device, no LocalDataDir, UnloadOverwrite=true.
            var (md, _) = Contain51.QMode(Contain51.Unload("/dev/zero", "ROW\n"), null, true);
            T.Check(md.Contains("not a regular file"), $"#859 overwrite to a device is refused: {md}");
        }
        finally
        {
            WireProtocol.ForcePortableOpen = false;
            WireProtocol.ExtTestBeforeOpen = null;
            Directory.Delete(dir, true);
        }
    }
}
