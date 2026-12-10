using System.Diagnostics;
using SmartAssociates.SmartWire.Protocol;

// #859 review: the Windows write open (CreateFileW with
// FILE_FLAG_OPEN_REPARSE_POINT, GetFileInformationByHandleEx class 9 on a
// GENERIC_WRITE handle, FileStream over the SafeFileHandle). Windows only;
// run it on the Windows build host with --only Win859.
internal static class Win859
{
    public static void Run()
    {
        if (!OperatingSystem.IsWindows()) { Console.WriteLine("Win859: Windows only, skipped"); return; }
        string dir = Path.Combine(Path.GetTempPath(), $"sw859w_{Environment.ProcessId}");
        Directory.CreateDirectory(dir);
        try
        {
            foreach (var root in new[] { (string?)null, dir })
            {
                string tag = root is null ? "null" : "dir";
                // 1. A new file: the unload succeeds, with and without overwrite.
                foreach (bool ow in new[] { false, true })
                {
                    string f = Path.Combine(dir, $"new_{tag}_{ow}.dat");
                    var (m, _) = Contain51.QMode(Contain51.Unload(f, "ROW\n"), root, ow);
                    T.Check(m == "OK" && File.ReadAllText(f) == "ROW\n", $"#859 win root={tag} overwrite={ow}: new file written: {m}");
                }
                // 2. A pre-existing junction and a file symlink are refused.
                string victimDir = Path.Combine(dir, $"vdir_{tag}");
                Directory.CreateDirectory(victimDir);
                string junction = Path.Combine(dir, $"junc_{tag}.dat");
                var p = Process.Start(new ProcessStartInfo("cmd.exe", $"/c mklink /J \"{junction}\" \"{victimDir}\"") { UseShellExecute = false, RedirectStandardOutput = true });
                p!.WaitForExit();
                T.Check(Directory.Exists(junction), $"#859 win root={tag}: junction made");
                var (mj, _) = Contain51.QMode(Contain51.Unload(junction, "EVIL\n"), root, true);
                T.Check(mj != "OK" && Directory.GetFileSystemEntries(victimDir).Length == 0, $"#859 win root={tag}: pre-existing junction refused: {mj}");

                string victim = Path.Combine(dir, $"victim_{tag}.dat");
                File.WriteAllText(victim, "KEEP\n");
                string link = Path.Combine(dir, $"link_{tag}.dat");
                bool made = true;
                try { File.CreateSymbolicLink(link, victim); }
                catch (Exception e) { made = false; Console.WriteLine($"Win859: no symlink privilege ({e.Message}); symlink case not run"); }
                if (made)
                {
                    var (ms, _) = Contain51.QMode(Contain51.Unload(link, "EVIL\n"), root, true);
                    T.Check(ms != "OK" && File.ReadAllText(victim) == "KEEP\n", $"#859 win root={tag}: pre-existing symlink refused: {ms}");
                    // 3. The race: the name is free at the check, a symlink at the open.
                    string race = Path.Combine(dir, $"race_{tag}.dat");
                    WireProtocol.ExtTestBeforeOpen = q => { if (q == race && !File.Exists(race)) File.CreateSymbolicLink(race, victim); };
                    var (mr, _) = Contain51.QMode(Contain51.Unload(race, "EVIL\n"), root, true);
                    WireProtocol.ExtTestBeforeOpen = null;
                    T.Check(mr != "OK" && File.ReadAllText(victim) == "KEEP\n", $"#859 win root={tag}: symlink made in the race refused: {mr}");
                    // The race to a target that does not exist: a followed
                    // link would create an empty file there.
                    string race2 = Path.Combine(dir, $"race2_{tag}.dat"), ghost = Path.Combine(dir, $"ghost_{tag}.dat");
                    WireProtocol.ExtTestBeforeOpen = q => { if (q == race2 && !File.Exists(race2)) File.CreateSymbolicLink(race2, ghost); };
                    var (mg, _) = Contain51.QMode(Contain51.Unload(race2, "EVIL\n"), root, true);
                    WireProtocol.ExtTestBeforeOpen = null;
                    T.Check(mg != "OK" && !File.Exists(ghost), $"#859 win root={tag}: a race link to a missing target creates nothing there: {mg}");
                }
                // 4. A device name is refused.
                var (md, _) = Contain51.QMode(Contain51.Unload(@"\\.\NUL", "ROW\n"), null, true);
                if (root is null) T.Check(md != "OK", $"#859 win: device NUL refused: {md}");
            }
        }
        finally
        {
            WireProtocol.ExtTestBeforeOpen = null;
            foreach (var e in Directory.GetFileSystemEntries(dir))
                if ((File.GetAttributes(e) & FileAttributes.ReparsePoint) != 0) { if (Directory.Exists(e)) Directory.Delete(e); else File.Delete(e); }
            Directory.Delete(dir, true);
        }
    }
}
