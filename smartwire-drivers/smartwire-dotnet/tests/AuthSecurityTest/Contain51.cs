using System.Diagnostics;
using System.Text;
using SmartAssociates.SmartWire.Protocol;
using static Malformed52;

// (#51) LocalDataDir: a link at the final component is refused, a hard link
// to a file outside the root is refused, and a plain file or a FIFO inside
// the root still works. Load refusals answer with EXTAB_SOCK_ERROR (never
// DONE); unload refusals write nothing and fail the statement at 'Z'.
internal static class Contain51
{
    private static readonly byte[] Z = Frame('Z', Array.Empty<byte>());

    internal static byte[] Unload(string path, string data) => Cat(
        new[] { (byte)'u', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[26],
        BE(Encoding.UTF8.GetByteCount(path)), Encoding.UTF8.GetBytes(path),
        new[] { (byte)'U', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[4],
        BE(1), BE(data.Length), Encoding.UTF8.GetBytes(data), BE(3), Z);

    private static byte[] Load(string path) => Cat(
        new[] { (byte)'l', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[4],
        Encoding.UTF8.GetBytes(path), new byte[] { 0 }, new byte[4], new byte[4], BE(4096), Z);

    // The #51 and #466 tests reach the link checks and the replace, so they
    // set UnloadOverwrite; the #656 tests call QMode with false.
    private static (string msg, byte[] written) Q(byte[] server, string? dir) => QMode(server, dir, true);

    internal static (string msg, byte[] written) QMode(byte[] server, string? dir, bool overwrite)
        => QModeWp(server, dir, overwrite, false).r;

    internal static ((string msg, byte[] written) r, WireProtocol wp) QModeWp(byte[] server, string? dir, bool overwrite, bool timestamp)
    {
        var wp = new WireProtocol { LocalDataDir = dir, UnloadOverwrite = overwrite, UnloadTimestamp = timestamp };
        return (QRun(wp, server), wp);
    }

    private static (string msg, byte[] written) QRun(WireProtocol wp, byte[] server)
    {
        var ss = new ScriptStream(server);
        wp.UseStream(ss);
        var t = Task.Run(() =>
        {
            try { wp.Query("x"); return "OK"; }
            catch (SmartAssociates.SmartWire.SmartWireException e) { return e.Message; }
            catch (Exception e) { return "BAD " + e.GetType().Name + ": " + e.Message; }
        });
        string m = t.Wait(10000) ? t.Result : "BAD hang";
        return (m, ss.Written.ToArray());
    }

    /// <summary>Client bytes after the 'P' query and the version int32.</summary>
    private static bool SentError(byte[] w) => Contains(w, BE(2)) && !Contains(w, Encoding.UTF8.GetBytes("SECRET"));
    // The server gets the fixed refusal text only, never the reason or the root.
    // #292: the server gets the fixed 12-byte frame only, never the reason or the root.
    private static bool SentFixedRefusal(byte[] w) => SentError(w)
        && Contains(w, new byte[] { 0, 0, 0, 2, 0, 2, (byte)'E', (byte)'R', 0, 2, (byte)'O', (byte)'R' })
        && !Contains(w, Encoding.UTF8.GetBytes("refused")) && !Contains(w, Encoding.UTF8.GetBytes("symbolic link"))
        && !Contains(w, Encoding.UTF8.GetBytes("hard links")) && !Contains(w, Encoding.UTF8.GetBytes("LocalDataDir"));
    private static bool Contains(byte[] h, byte[] n)
    {
        for (int i = 0; i + n.Length <= h.Length; i++)
            if (h.AsSpan(i, n.Length).SequenceEqual(n)) return true;
        return false;
    }

    private static void Sh(string cmd, params string[] args)
    {
        var psi = new ProcessStartInfo(cmd) { UseShellExecute = false };
        foreach (var a in args) psi.ArgumentList.Add(a);
        Process.Start(psi)!.WaitForExit();
    }

    public static void Run()
    {
        if (OperatingSystem.IsWindows()) { Console.WriteLine("Contain51: skipped on Windows (no symlink rights by default)"); return; }
        // Issue #355: the guard must fire. A frame that also carries file data
        // ("SECRET") is not a fixed refusal.
        var frame = new byte[] { 0, 0, 0, 2, 0, 2, (byte)'E', (byte)'R', 0, 2, (byte)'O', (byte)'R' };
        T.Check(SentFixedRefusal(frame) && !SentFixedRefusal(Cat(frame, Encoding.UTF8.GetBytes("SECRET"))),
            "#51 SentFixedRefusal rejects a frame that leaks file data");
        string baseDir = Path.Combine(Path.GetTempPath(), $"sw51_{Environment.ProcessId}");
        string dir = Path.Combine(baseDir, "allowed"), outDir = Path.Combine(baseDir, "outside");
        Directory.CreateDirectory(dir); Directory.CreateDirectory(outDir);
        string secret = Path.Combine(outDir, "secret.dat");
        File.WriteAllText(secret, "SECRET");
        try
        {
            // 1. plain file inside: unload writes, load reads
            string plain = Path.Combine(dir, "plain.dat");
            var (m, w) = Q(Unload(plain, "hello"), dir);
            T.Check(m == "OK" && File.ReadAllText(plain) == "hello", $"#51 unload plain file inside: written, got: {m}");
            (m, w) = Q(Load(plain), dir);
            T.Check(m == "OK" && Contains(w, Encoding.UTF8.GetBytes("hello")), $"#51 load plain file inside: sent, got: {m}");
            // LocalDataDir = "/" allows every absolute path (it used to refuse all).
            (m, w) = Q(Load(plain), "/");
            T.Check(m == "OK" && Contains(w, Encoding.UTF8.GetBytes("hello")), $"LocalDataDir=/ load: sent, got: {m}");

            // 2. symlink at the final component, pointing outside
            string sym = Path.Combine(dir, "sym.dat");
            File.CreateSymbolicLink(sym, secret);
            (m, _) = Q(Unload(sym, "EVIL"), dir);
            T.Check(m.Contains("#51") && m.Contains("symbolic link") && File.ReadAllText(secret) == "SECRET",
                $"#51 unload through final-component symlink refused, outside file untouched, got: {m}");
            (m, w) = Q(Load(sym), dir);
            T.Check(m.Contains("external table load refused") && m.Contains("#51") && SentFixedRefusal(w),
                $"#51 load through final-component symlink: fixed ERROR frame, no data, got: {m}");

            // 2b. a path outside the root (the older #5 refusal): ERROR, never
            // DONE, with the fixed text only.
            (m, w) = Q(Load(secret), dir);
            T.Check(m.Contains("external table load refused") && SentFixedRefusal(w)
                    && !Contains(w, Encoding.UTF8.GetBytes(dir)) || false,
                $"outside-root load: fixed ERROR frame, not DONE, got: {m}");

            // 3. hard link inside to a file outside
            string hard = Path.Combine(dir, "hard.dat");
            Sh("ln", secret, hard);
            // .NET on macOS and Windows cannot read a link count, so a hard
            // link is not detected there: an accepted limit of #51.
            if (!OperatingSystem.IsLinux()) Console.WriteLine("Contain51: hard-link refusal is Linux-only (#51 accepted limit); skipped");
            else if (File.Exists(hard))
            {
                (m, _) = Q(Unload(hard, "EVIL"), dir);
                T.Check(m.Contains("#51") && m.Contains("hard link") && File.ReadAllText(secret) == "SECRET",
                    $"#51 unload through hard link refused, outside file untouched, got: {m}");
                (m, w) = Q(Load(hard), dir);
                T.Check(m.Contains("external table load refused") && m.Contains("hard link") && SentFixedRefusal(w),
                    $"#51 load through hard link: fixed ERROR frame, no data, got: {m}");
            }
            else Console.WriteLine("Contain51: hard links not available here; skipped");

            // 4. FIFO inside root still works for unload
            string fifo = Path.Combine(dir, "pipe");
            Sh("mkfifo", fifo);
            // #656: the reader opens first; an open with no reader is refused.
            string piped;
            using (var reader = Fix656.OpenFifoReader(fifo))
            {
                (m, _) = Q(Unload(fifo, "piped"), dir);
                piped = Fix656.ReadNow(reader);
            }
            T.Check(m == "OK" && piped == "piped", $"#51 unload into FIFO inside root works, got: {m}");

            // 5. control: LocalDataDir unset, overwrite set -> link refused (#656)
            string sym2 = Path.Combine(dir, "sym2.dat");
            string target2 = Path.Combine(outDir, "t2.dat");
            File.CreateSymbolicLink(sym2, target2);
            (m, _) = Q(Unload(sym2, "free"), null);
            // #656 (coordinator decision): even with UnloadOverwrite=true and
            // no LocalDataDir, a final symlink is refused; nothing is created.
            T.Check(m.Contains("#656") && m.Contains("symbolic link") && !File.Exists(target2),
                $"#656 control: LocalDataDir unset, overwrite set: the link is refused, got: {m}");
        }
        finally { Directory.Delete(baseDir, true); }
    }
}
