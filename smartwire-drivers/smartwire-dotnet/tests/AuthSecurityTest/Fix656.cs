using System.Diagnostics;
using SmartAssociates.SmartWire;

// #656: an unload never replaces a client file that exists, unless the
// connection string sets UnloadOverwrite=true. An existing FIFO still opens.
internal static class Fix656
{
    public static void Run()
    {
        if (OperatingSystem.IsWindows()) { Console.WriteLine("Fix656: skipped on Windows"); return; }
        string dir = Path.Combine(Path.GetTempPath(), $"sw656_{Environment.ProcessId}");
        Directory.CreateDirectory(dir);
        try
        {
            foreach (var root in new[] { dir, null })
            {
                string target = Path.Combine(dir, "t656.dat");
                File.WriteAllText(target, "KEEP-ME\n");
                var (m, _) = Contain51.QMode(Contain51.Unload(target, "NEW-ROW\n"), root, false);
                T.Check(m.Contains(target) && m.Contains("UnloadOverwrite") && File.ReadAllText(target) == "KEEP-ME\n",
                    $"#656 root={root ?? "null"}: an existing file is refused and kept: {m}");
                (m, _) = Contain51.QMode(Contain51.Unload(target, "ROW2\n"), root, true);
                T.Check(m == "OK" && File.ReadAllText(target) == "ROW2\n",
                    $"#656 root={root ?? "null"}: UnloadOverwrite=true replaces the file: {m}");
                string fresh = Path.Combine(dir, $"new_{root is null}.dat");
                (m, _) = Contain51.QMode(Contain51.Unload(fresh, "ROW\n"), root, false);
                T.Check(m == "OK" && File.ReadAllText(fresh) == "ROW\n", $"#656 root={root ?? "null"}: a new file is written: {m}");
            }
            // A symlink (even a dangling one) is an existing name: refused, nothing created.
            string link = Path.Combine(dir, "link.dat"), victim = Path.Combine(dir, "victim.dat");
            File.CreateSymbolicLink(link, victim);
            var (ml, _) = Contain51.QMode(Contain51.Unload(link, "EVIL\n"), null, false);
            T.Check(ml.Contains("#656") && !File.Exists(victim), $"#656 an existing symlink is refused: {ml}");
            if (OperatingSystem.IsLinux())
            {
                string fifo = Path.Combine(dir, "pipe");
                Process.Start("mkfifo", fifo)!.WaitForExit();
                var reader = Task.Run(() => File.ReadAllText(fifo));
                var (mf, _) = Contain51.QMode(Contain51.Unload(fifo, "piped"), null, false);
                T.Check(mf == "OK" && reader.Wait(10000) && reader.Result == "piped", $"#656 an existing FIFO still works: {mf}");
            }
            if (OperatingSystem.IsLinux())
            {
                // #656 review: with UnloadOverwrite=true a device is refused.
                var (md, _) = Contain51.QMode(Contain51.Unload("/dev/zero", "ROW\n"), null, true);
                T.Check(md.Contains("not a regular file"), $"#656 overwrite to a device is refused: {md}");
            }
        }
        finally { Directory.Delete(dir, true); }

        T.Check(!SmartWireConnection.ParseUnloadOverwrite(null) && SmartWireConnection.ParseUnloadOverwrite(" Yes")
            && !SmartWireConnection.ParseUnloadOverwrite("off"), "#656 UnloadOverwrite parses true/false words, default false");
        try { SmartWireConnection.ParseUnloadOverwrite("maybe"); T.Check(false, "#656 a bad UnloadOverwrite value is refused"); }
        catch (SmartWireException e) { T.Check(e.Message.Contains("UnloadOverwrite"), $"#656 bad value: {e.Message}"); }
    }
}
