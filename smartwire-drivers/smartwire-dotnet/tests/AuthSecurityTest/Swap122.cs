using System.Text;
using SmartAssociates.SmartWire.Protocol;
using static Malformed52;

// (#122) LocalDataDir: a directory on an unload path that a co-user swaps for
// a symlink to outside the root, after the containment check, must not make
// the driver create or write a file outside the root. Linux walks from a
// root descriptor with openat; elsewhere a write below a subdirectory is
// refused. Real WireProtocol.Query against a scripted server.
internal static class Swap122
{
    private static readonly byte[] Z = Frame('Z', Array.Empty<byte>());

    private static byte[] Unload(string path, string data) => Cat(
        new[] { (byte)'u', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[26],
        BE(Encoding.UTF8.GetByteCount(path)), Encoding.UTF8.GetBytes(path),
        new[] { (byte)'U', (byte)0, (byte)0, (byte)0, (byte)0 }, new byte[4],
        BE(1), BE(data.Length), Encoding.UTF8.GetBytes(data), BE(3), Z);

    private static string Q(byte[] server, string dir)
    {
        var wp = new WireProtocol { LocalDataDir = dir };
        wp.UseStream(new ScriptStream(server));
        var t = Task.Run(() =>
        {
            try { wp.Query("x"); return "OK"; }
            catch (SmartAssociates.SmartWire.SmartWireException e) { return e.Message; }
            catch (Exception e) { return "BAD " + e.GetType().Name + ": " + e.Message; }
        });
        return t.Wait(10000) ? t.Result : "BAD hang";
    }

    public static void Run()
    {
        if (OperatingSystem.IsWindows()) { Console.WriteLine("Swap122: skipped on Windows (no symlink rights by default)"); return; }
        string baseDir = Path.Combine(Path.GetTempPath(), $"sw122_{Environment.ProcessId}");
        string root = Path.Combine(baseDir, "root"), sub = Path.Combine(root, "sub"), outDir = Path.Combine(baseDir, "outside");
        Directory.CreateDirectory(sub); Directory.CreateDirectory(outDir);
        string leaked = Path.Combine(outDir, "unload.dat");
        bool swapped = false;
        void Swap() { swapped = true; Directory.Move(sub, sub + ".old"); Directory.CreateSymbolicLink(sub, outDir); }
        // Without a descriptor walk the refusal comes before the in-window
        // hook, so no swap ran.
        void Unswap() { if (!swapped) return; swapped = false; Directory.Delete(sub); Directory.Move(sub + ".old", sub); }
        try
        {
            // 1. swap inside the race window (after the walk opened the root)
            WireProtocol.ExtTestAfterRoot = () => { WireProtocol.ExtTestAfterRoot = null; Swap(); };
            string m = Q(Unload(Path.Combine(sub, "unload.dat"), "SERVER-DATA"), root);
            WireProtocol.ExtTestAfterRoot = null;
            T.Check(m.Contains("#122") && !File.Exists(leaked),
                $"#122 unload, parent swapped in the walk window: refused, no file outside, got: {m}");
            Unswap();

            // 2. controls: directly in the root, and below a subdirectory with no swap
            string top = Path.Combine(root, "top.dat");
            m = Q(Unload(top, "hello"), root);
            T.Check(m == "OK" && File.ReadAllText(top) == "hello", $"#122 control: write in the root, got: {m}");
            string inSub = Path.Combine(sub, "ok.dat");
            m = Q(Unload(inSub, "sub"), root);
            if (OperatingSystem.IsLinux())
                T.Check(m == "OK" && File.ReadAllText(inSub) == "sub", $"#122 control: walked write below a subdirectory, got: {m}");
            else
                T.Check(m.Contains("#122") && !File.Exists(inSub), $"#122 control: subdirectory write refused without a walk, got: {m}");
        }
        finally { WireProtocol.ExtTestAfterRoot = null; Directory.Delete(baseDir, true); }
    }
}
