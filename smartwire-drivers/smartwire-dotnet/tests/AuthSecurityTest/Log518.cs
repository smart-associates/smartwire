using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// (#518) With LocalDataDir set, the server sends the load log for /tmp
// after it has committed the load. The driver refused that path and failed
// the statement, so a retry loaded the rows two times. Now the log goes to
// the same file name inside LocalDataDir; a log that cannot be written is
// skipped with a notice, and the load succeeds.
internal static class Log518
{
    private static Task Serve(TcpListener l, string dir, string name)
    {
        return Task.Run(() =>
        {
            try
            {
                using var client = l.AcceptSocket();
                using var ns = new NetworkStream(client);
                ns.ReadByte(); Read(ns, 4); while (ns.ReadByte() > 0) { }
                // 'e': dir, name, type 1 (.nzlog), one block, terminator
                var d = Encoding.UTF8.GetBytes(dir);
                ns.Write(Cat(new byte[] { (byte)'e', 0, 0, 0, 0 }, BE(d.Length), d, Encoding.UTF8.GetBytes(name + "\0"), BE(1),
                             BE(9), Encoding.UTF8.GetBytes("log text\n"), BE(0)));
                ns.Write(Tag("INSERT 0 3"));
                ns.Write(Z);
                ns.Flush();
                Thread.Sleep(300);
            }
            catch (Exception) { /* the client closed */ }
        });
    }

    private static byte[] Read(Stream s, int n)
    {
        var b = new byte[n];
        for (int o = 0; o < n;) { int r = s.Read(b, o, n - o); if (r <= 0) throw new IOException("eof"); o += r; }
        return b;
    }

    private static (string Result, WireProtocol Wp) Load(string? localDataDir, string dir, string name)
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        var task = Serve(l, dir, name);
        var tcp = new TcpClient();
        tcp.Connect("127.0.0.1", ((IPEndPoint)l.LocalEndpoint).Port);
        var wp = new WireProtocol { LocalDataDir = localDataDir };
        var flags = BindingFlags.NonPublic | BindingFlags.Instance;
        typeof(WireProtocol).GetField("_tcp", flags)!.SetValue(wp, tcp);
        typeof(WireProtocol).GetField("_s", flags)!.SetValue(wp, tcp.GetStream());
        string r;
        try { wp.Query("INSERT INTO T SELECT * FROM EXTERNAL 'x.csv'"); r = "OK"; }
        catch (SmartWireException e) { r = e.Message; }
        task.Wait(5000);
        l.Stop();
        return (r, wp);
    }

    public static void Run()
    {
        if (OperatingSystem.IsWindows()) return; // the symbolic-link case needs a POSIX link
        string root = Path.Combine(Path.GetTempPath(), $"dn518_{Environment.ProcessId}");
        string outside = Path.Combine(Path.GetTempPath(), $"dn518_out_{Environment.ProcessId}");
        Directory.CreateDirectory(root);
        Directory.CreateDirectory(outside);
        try
        {
            // A. The server's /tmp log goes inside LocalDataDir; the load succeeds.
            var (r, wp) = Load(root, "/tmp", "SW518_T.SWTEST");
            string inside = Path.Combine(root, "SW518_T.SWTEST.nzlog");
            T.Check(r == "OK", "#518 A: a load whose log path is outside LocalDataDir succeeds: " + r);
            T.Check(File.Exists(inside) && File.ReadAllText(inside) == "log text\n", "#518 A: the log is written inside LocalDataDir");
            T.Check(!File.Exists("/tmp/SW518_T.SWTEST.nzlog"), "#518 A: nothing is written to the server's directory");
            T.Check(wp.LastNotices.Count == 0, "#518 A: no warning when the log is written: " + string.Join("|", wp.LastNotices));
            wp.Dispose();

            // B. A log that cannot be written (a link out of LocalDataDir) is
            // skipped with a notice; the load still succeeds.
            string target = Path.Combine(outside, "victim");
            File.WriteAllText(target, "keep");
            File.CreateSymbolicLink(Path.Combine(root, "SW518_L.SWTEST.nzlog"), target);
            (r, wp) = Load(root, "/tmp", "SW518_L.SWTEST");
            T.Check(r == "OK", "#518 B: a refused log does not fail the load: " + r);
            T.Check(File.ReadAllText(target) == "keep", "#518 B: the file outside LocalDataDir is not written");
            // #656: the link is not followed; the log goes to a fresh name.
            T.Check(wp.LastNotices.Any(n => n.Contains("WARNING") && n.Contains("SW518_L.SWTEST.nzlog.2"))
                && File.ReadAllText(Path.Combine(root, "SW518_L.SWTEST.nzlog.2")) == "log text\n",
                "#518 B / #656: a notice names the fresh log file: " + string.Join("|", wp.LastNotices));
            string next;
            try { wp.Dispose(); next = "OK"; } catch (Exception e) { next = e.Message; }
            T.Check(next == "OK", "#518 B: the stream stays in step");

            // C. A log name with a directory part stays inside LocalDataDir.
            (r, wp) = Load(root, "/tmp", "../dn518_esc");
            T.Check(r == "OK" && File.Exists(Path.Combine(root, "dn518_esc.nzlog")) && !File.Exists(Path.Combine(Path.GetTempPath(), "dn518_esc.nzlog")),
                "#518 C: '../name' is written as name inside LocalDataDir: " + r);
            wp.Dispose();

            // E. (#656 review) An existing FIFO at a log name counts as taken:
            // the log goes to name.2 and nothing is written into the FIFO.
            if (OperatingSystem.IsLinux())
            {
                string fifo = Path.Combine(root, "SW656_F.SWTEST.nzlog");
                System.Diagnostics.Process.Start("mkfifo", fifo)!.WaitForExit();
                (r, wp) = Load(null, root, "SW656_F.SWTEST");
                T.Check(r == "OK" && File.Exists(fifo + ".2") && File.ReadAllText(fifo + ".2") == "log text\n",
                    $"#656 E: a FIFO log name is taken, the log goes to .2: {r} | {string.Join("|", wp.LastNotices)}");
                wp.Dispose();
            }

            // D. (#656) An existing log file is kept, with and without
            // LocalDataDir; the new log goes to name.2, then name.3.
            foreach (var ldd in new[] { root, null })
            {
                string keep = Path.Combine(root, $"SW656_{(ldd is null ? "N" : "R")}.SWTEST.nzlog");
                File.WriteAllText(keep, "KEEP-ME\n");
                for (int k = 2; k <= 3; k++)
                {
                    (r, wp) = Load(ldd, root, Path.GetFileNameWithoutExtension(keep));
                    string fresh = $"{keep}.{k}";
                    T.Check(r == "OK" && File.ReadAllText(keep) == "KEEP-ME\n"
                        && File.Exists(fresh) && File.ReadAllText(fresh) == "log text\n"
                        && wp.LastNotices.Any(n => n.Contains(fresh)),
                        $"#656 D root={ldd ?? "null"}: the new log goes to .{k}: {r} | {string.Join("|", wp.LastNotices)}");
                    wp.Dispose();
                }
            }
        }
        finally
        {
            Directory.Delete(root, true);
            Directory.Delete(outside, true);
        }
    }
}
