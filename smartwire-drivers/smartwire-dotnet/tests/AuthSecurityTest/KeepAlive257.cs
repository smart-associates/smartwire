using System.Net;
using System.Net.Sockets;
using System.Reflection;
using SmartAssociates.SmartWire;

// (#257) TCP keepalive is on by default (idle 60 s, interval 15 s, count 4),
// the connection string keys TcpKeepalive, TcpKeepaliveIdle,
// TcpKeepaliveInterval and TcpKeepaliveCount change it, and a bad value
// fails in Open() before any network I/O. The test reads the options back
// from the real client socket while Open() waits for the server.
internal static class KeepAlive257
{
    // Open() against a loopback listener that never answers. Returns the
    // socket options of the client socket as seen while Open() waits.
    private static (int on, int idle, int interval, int count) Probe(string extra)
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        try
        {
            int port = ((IPEndPoint)l.LocalEndpoint).Port;
            using var c = new SmartWireConnection($"Host=127.0.0.1;Port={port};Database=DB;Username=alice;Password=x;{extra}");
            var t = Task.Run(() => { try { c.Open(); } catch (Exception) { } });
            var at = l.AcceptSocketAsync(); // Open() dials; it then waits for the server
            if (!at.Wait(4000)) return (-1, -1, -1, -1);
            using var accepted = at.Result;
            Thread.Sleep(300);
            var wire = c.Wire;
            var tcp = (TcpClient)typeof(SmartAssociates.SmartWire.Protocol.WireProtocol)
                .GetField("_tcp", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(wire)!;
            var s = tcp.Client;
            int on = (int)s.GetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive)!;
            int idle = (int)s.GetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveTime)!;
            int itv = (int)s.GetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveInterval)!;
            int cnt = (int)s.GetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveRetryCount)!;
            accepted.Close();
            t.Wait(5000);
            return (on, idle, itv, cnt);
        }
        finally { l.Stop(); }
    }

    private static string BadOpen(string extra)
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        try
        {
            int port = ((IPEndPoint)l.LocalEndpoint).Port;
            using var c = new SmartWireConnection($"Host=127.0.0.1;Port={port};Database=DB;Username=alice;Password=x;{extra}");
            try { c.Open(); return "(no error)"; }
            catch (Exception e) { return (l.Pending() ? "DIALLED " : "") + e.GetType().Name + ": " + e.Message; }
        }
        finally { l.Stop(); }
    }

    public static void Run()
    {
        if (!(OperatingSystem.IsLinux() || OperatingSystem.IsWindows() || OperatingSystem.IsMacOS()))
        { Console.WriteLine("KeepAlive257: skipped on this platform"); return; }

        var d = Probe("");
        T.Check(d.on != 0 && d.idle == 60 && d.interval == 15 && d.count == 4,
            $"#257 defaults: keepalive on, idle 60, interval 15, count 4: {d}");
        var u = Probe("TcpKeepaliveIdle=30;TcpKeepaliveInterval=7;TcpKeepaliveCount=3");
        T.Check(u.on != 0 && u.idle == 30 && u.interval == 7 && u.count == 3, $"#257 custom values read back: {u}");
        var off = Probe("TcpKeepalive=false");
        T.Check(off.on == 0, $"#257 TcpKeepalive=false turns keepalive off: {off}");

        foreach (var bad in new[] { "TcpKeepalive=maybe", "TcpKeepaliveIdle=0", "TcpKeepaliveIdle=abc",
                                    "TcpKeepaliveInterval=40000", "TcpKeepaliveCount=0", "TcpKeepaliveCount=128" })
        {
            string m = BadOpen(bad);
            string key = bad.Split('=')[0];
            T.Check(m.StartsWith("SmartWireException") && m.Contains(key) && !m.StartsWith("DIALLED"),
                $"#257 '{bad}' fails before any dial and names the key: {m}");
        }
    }
}
