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

// #859 review B1/S1: after the portable open the descriptor must be in
// blocking mode, so a FIFO write larger than the pipe buffer waits for a
// slow reader and does not fail with EAGAIN.
internal static class Fix859Block
{
    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "fcntl", SetLastError = true)]
    private static extern int Fcntl(int fd, int cmd, int arg);   // F_GETFL only: no variadic argument
    // fcntl(F_SETFL) is variadic; on Apple arm64 a P/Invoke passes garbage.
    [System.Runtime.InteropServices.DllImport("libSystem.Native", EntryPoint = "SystemNative_FcntlSetIsNonBlocking")]
    private static extern int SetNonBlocking(IntPtr fd, int isNonBlocking);

    public static void Run()
    {
        if (OperatingSystem.IsWindows()) { Console.WriteLine("Fix859Block: skipped on Windows"); return; }
        bool mac = OperatingSystem.IsMacOS();
        int nb = mac ? 0x4 : 0x800;
        T.Check(WireProtocol.PlatformNonBlock == nb, $"#859 B1: O_NONBLOCK value for this platform is 0x{WireProtocol.PlatformNonBlock:x}, want 0x{nb:x}");
        string dir = Path.Combine(Path.GetTempPath(), $"sw859b_{Environment.ProcessId}");
        Directory.CreateDirectory(dir);
        WireProtocol.ForcePortableOpen = !mac;
        try
        {
            // S1: a regular file through the portable open: blocking, S_IFREG.
            string f = Path.Combine(dir, "reg.dat");
            using (var fs = WireProtocol.PortableOpenWrite(f, true, out string? why))
            {
                T.Check(fs is not null, $"#859 B1: portable open of a new file: {why}");
                if (fs is not null)
                {
                    int fl = Fcntl((int)fs.SafeFileHandle.DangerousGetHandle(), 3, 0);
                    T.Check(fl >= 0 && (fl & nb) == 0, $"#859 B1: F_GETFL after the open has no O_NONBLOCK: 0x{fl:x}");
                }
            }
            T.Check(File.Exists(f) && new FileInfo(f).LinkTarget is null, "#859 S1: the opened file is a regular file");
            // The create mode is 0666 less the umask: never an execute bit, and
            // the owner can read and write (a garbage mode argument fails this).
            var um = File.GetUnixFileMode(f);
            T.Check((um & (UnixFileMode.UserExecute | UnixFileMode.GroupExecute | UnixFileMode.OtherExecute)) == 0
                    && (um & (UnixFileMode.UserRead | UnixFileMode.UserWrite)) == (UnixFileMode.UserRead | UnixFileMode.UserWrite)
                    && (um & (UnixFileMode.SetUser | UnixFileMode.SetGroup | UnixFileMode.StickyBit)) == 0,
                $"#859 S1: the created file has mode 0666 less the umask: {um}");
            // B1: a FIFO unload of 256 KiB with a reader that starts 1 s late.
            string fifo = Path.Combine(dir, "big");
            Process.Start("mkfifo", fifo)!.WaitForExit();
            string data = new string('x', 256 * 1024 - 1) + "\n";
            using var reader = Fix656.OpenFifoReader(fifo);
            int rfd = (int)reader.SafeFileHandle.DangerousGetHandle();
            SetNonBlocking((IntPtr)rfd, 0);   // the reader blocks
            var got = Task.Run(() => { Thread.Sleep(1000); using var ms = new MemoryStream(); reader.CopyTo(ms); return ms.Length; });
            var (m, _) = Contain51.QMode(Contain51.Unload(fifo, data), null, true);
            bool done = got.Wait(20000);
            T.Check(m == "OK" && done && got.Result == data.Length,
                $"#859 B1: 256 KiB FIFO unload with a slow reader is complete: {m}, read {(done ? got.Result : -1)} of {data.Length}");
        }
        finally
        {
            WireProtocol.ForcePortableOpen = false;
            Directory.Delete(dir, true);
        }
    }
}
