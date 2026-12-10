using System.Diagnostics;
using SmartAssociates.SmartWire;

// #656: an unload never replaces a client file that exists, unless the
// connection string sets UnloadOverwrite=true. An existing FIFO still opens.
internal static class Fix656
{
    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "open", SetLastError = true)]
    private static extern int COpen(string path, int flags, int mode);

    /// <summary>#656: open the read end of a FIFO first and without a wait
    /// (O_RDONLY | O_NONBLOCK), so the driver's write open finds a reader.
    /// The rows stay in the pipe until the test reads them.</summary>
    internal static FileStream OpenFifoReader(string fifo)
    {
        int fd = COpen(fifo, 0x800 /* O_NONBLOCK */, 0);
        if (fd < 0) throw new IOException("cannot open the FIFO reader");
        return new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle((IntPtr)fd, true), FileAccess.Read, 1);
    }

    internal static string ReadNow(FileStream r)
    {
        var b = new byte[256];
        int n = r.Read(b, 0, b.Length);
        return System.Text.Encoding.UTF8.GetString(b, 0, Math.Max(n, 0));
    }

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
                using (var reader = OpenFifoReader(fifo))
                {
                    var (mf, _) = Contain51.QMode(Contain51.Unload(fifo, "piped"), null, false);
                    T.Check(mf == "OK" && ReadNow(reader) == "piped", $"#656 an existing FIFO still works: {mf}");
                }
                // #656 review: a FIFO with no reader is refused at once (no
                // hang), the statement fails, and nothing waits.
                foreach (var (ldd, ow) in new[] { ((string?)null, false), (null, true), (dir, false), (dir, true) })
                {
                    var t = Task.Run(() => Contain51.QMode(Contain51.Unload(fifo, "lost"), ldd, ow).msg);
                    bool done = t.Wait(15000);
                    T.Check(done && t.Result.Contains("no reader"),
                        $"#656 FIFO with no reader refused, root={ldd ?? "null"} overwrite={ow}: {(done ? t.Result : "HANG")}");
                }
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
