using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// Batch B2, PARSER ABORT (found live by the rust load, 2026-12-13): when the
// bad rows of a load reach MAXERRORS, NPS sends 'x' (parser abort), then the
// log-file exchange 'e', the error 'E' and 'Z'. A driver that stops at 'x'
// leaves the rest of the answer in the socket; a close then can restart
// NPS 7.2. The driver must read on to 'Z', raise the server error from 'E'
// and keep the connection usable.
internal static class ParserAbortB2
{
    private const string MaxErrorsText = "ERROR:  External Table : count of bad input rows reached maxerrors limit";

    private static byte[] Rd(Stream ns, int n)
    {
        var b = new byte[n];
        for (int o = 0; o < n;) { int r = ns.Read(b, o, n - o); if (r <= 0) throw new IOException("eof"); o += r; }
        return b;
    }

    private static string ReadQuery(Stream ns)
    {
        Rd(ns, 5);
        var q = new List<byte>();
        for (byte c; (c = Rd(ns, 1)[0]) != 0;) q.Add(c);
        return Encoding.UTF8.GetString(q.ToArray());
    }

    /// <summary>The 'e' exchange of one log file with one block.</summary>
    internal static byte[] LogFrames(string dir, string name, int type, string text)
    {
        var d = Encoding.UTF8.GetBytes(dir);
        var t = Encoding.UTF8.GetBytes(text);
        return Cat(new byte[] { (byte)'e', 0, 0, 0, 0 }, BE(d.Length), d, Encoding.UTF8.GetBytes(name + "\0"),
            BE(type), BE(t.Length), t, BE(0));
    }

    internal static readonly byte[] ParserAbort = { (byte)'x', 0, 0, 0, 0, 0, 0, 0, 0 };

    public static void Run()
    {
        using var tmp = new PrivateTemp("ParserAbortB2");
        string dir = Directory.CreateTempSubdirectory("dnb2x-").FullName;
        try
        {
            foreach (bool withError in new[] { true, false })
            {
                var l = new TcpListener(IPAddress.Loopback, 0);
                l.Start();
                var stray = new List<byte>();
                string second = "";
                var task = Task.Run(() =>
                {
                    try
                    {
                        using var client = l.AcceptSocket();
                        using var ns = new NetworkStream(client);
                        ReadQuery(ns);
                        ns.Write(ParserAbort);
                        ns.Write(LogFrames(dir, $"b2x_{withError}", 1, "bad rows\n"));
                        if (withError) ns.Write(Frame('E', Encoding.UTF8.GetBytes(MaxErrorsText + "\n\0")));
                        ns.Write(Z);
                        ns.Flush();
                        second = ReadQuery(ns);
                        ns.Write(Cat(Tag("SELECT"), Z));
                        ns.Flush();
                        ns.ReadTimeout = 700;
                        try { int b; while ((b = ns.ReadByte()) >= 0) stray.Add((byte)b); } catch (IOException) { }
                    }
                    catch (Exception) { /* the client closed */ }
                });
                var tcp = new TcpClient();
                tcp.Connect("127.0.0.1", ((IPEndPoint)l.LocalEndpoint).Port);
                var wp = new WireProtocol();
                var flags = BindingFlags.NonPublic | BindingFlags.Instance;
                typeof(WireProtocol).GetField("_tcp", flags)!.SetValue(wp, tcp);
                typeof(WireProtocol).GetField("_s", flags)!.SetValue(wp, tcp.GetStream());
                string msg;
                try { wp.Query("INSERT INTO T SELECT * FROM EXTERNAL 'f' USING (MAXERRORS 1)"); msg = "OK"; }
                catch (SmartWireException e) { msg = e.Message; }
                string tag = $"parser abort (server error {withError})";
                T.Check(withError ? msg.Contains("reached maxerrors limit") : msg.Contains("parser abort"),
                    $"{tag}: the error is the server text, read after 'x', 'e' and 'E': {msg}");
                T.Check(wp.IsOpen, $"{tag}: the connection stays open");
                string next;
                try { wp.Query("SELECT 1"); next = "OK"; } catch (Exception e) { next = e.Message; }
                T.Check(next == "OK" && second == "SELECT 1", $"{tag}: the next statement runs on the same session in step: {next} ({second})");
                task.Wait(5000);
                T.Check(stray.Count == 0, $"{tag}: no stray byte: {Convert.ToHexString(stray.ToArray())}");
                wp.Dispose();
                l.Stop();
            }
        }
        finally { Directory.Delete(dir, true); }
    }
}
