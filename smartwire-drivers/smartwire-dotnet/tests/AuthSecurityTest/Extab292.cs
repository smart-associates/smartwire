using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Malformed52;

// (#292) A failed local-file load. The driver sends the fixed 12-byte
// EXTAB_SOCK_ERROR frame 000000020002455200024f52, reads the answer ('x',
// the log-file exchange 'e', 'E', 'Z') and keeps the connection. A guard
// cancels at half of the deadline and at the full deadline, then closes.
// The fake server treats every byte after the 12 as a stray command, as NPS
// does (live: "Socket command type g unknown").
internal static class Extab292
{
    private static readonly byte[] Frame12 = { 0, 0, 0, 2, 0, 2, (byte)'E', (byte)'R', 0, 2, (byte)'O', (byte)'R' };

    private sealed class Fake : IDisposable
    {
        public readonly TcpListener L = new(IPAddress.Loopback, 0);
        public byte[] Frame = Array.Empty<byte>();
        public readonly List<byte> Stray = new();
        public volatile bool Silent;           // never answer the frame
        public Task Task = Task.CompletedTask;
        public Fake() { L.Start(); }
        public int Port => ((IPEndPoint)L.LocalEndpoint).Port;
        public void Dispose() => L.Stop();
    }

    private static byte[] Rd(Stream ns, int n)
    {
        var b = new byte[n];
        for (int o = 0; o < n;) { int r = ns.Read(b, o, n - o); if (r <= 0) throw new IOException("eof"); o += r; }
        return b;
    }

    private static void ReadQuery(Stream ns) { Rd(ns, 5); while (Rd(ns, 1)[0] != 0) { } }

    private static Task Serve(Fake f, string path, bool answer, bool withLogExchange)
    {
        return Task.Run(() =>
        {
            try
            {
                using var client = f.L.AcceptSocket();
                using var ns = new NetworkStream(client);
                ReadQuery(ns);
                ns.Write(new byte[] { (byte)'l', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 });
                ns.Write(Encoding.UTF8.GetBytes(path + "\0"));
                ns.Write(new byte[] { 0, 0, 0, 1 });
                ns.Flush();
                Rd(ns, 4);
                ns.Write(new byte[] { 0, 0, 0, 1, 0, 1, 0, 0 });
                ns.Flush();
                f.Frame = Rd(ns, 12); // exactly 12 bytes, as NPS reads
                if (!answer)
                {
                    // Silent: wait until the client closes.
                    ns.ReadTimeout = 20000;
                    try { while (ns.Read(new byte[64], 0, 64) > 0) { } } catch (Exception) { }
                    return;
                }
                ns.Write(new byte[] { (byte)'x', 0, 0, 0, 0, 0, 0, 0, 0 });
                if (withLogExchange)
                {
                    // 'e': dir, name, type, one block, terminator
                    ns.Write(new byte[] { (byte)'e', 0, 0, 0, 0 });
                    var dir = Encoding.UTF8.GetBytes(Path.GetTempPath());
                    ns.Write(BE(dir.Length)); ns.Write(dir);
                    ns.Write(Encoding.UTF8.GetBytes($"dn292log_{Environment.ProcessId}\0"));
                    ns.Write(new byte[] { 0, 0, 0, 1 });                       // .nzlog
                    ns.Write(new byte[] { 0, 0, 0, 0 });                       // end
                }
                var eb = Encoding.UTF8.GetBytes("ERROR:  Transaction rolled back by client\n\0");
                ns.Write(Cat(new byte[] { (byte)'E', 0, 0, 0, 0 }, BE(eb.Length), eb));
                ns.Write(Cat(new byte[] { (byte)'Z', 0, 0, 0, 0 }, BE(0)));
                ns.Flush();
                // The session goes on: the next statement is "SELECT 1".
                ReadQuery(ns);
                ns.Write(Cat(new byte[] { (byte)'Z', 0, 0, 0, 0 }, BE(0)));
                ns.Flush();
                // Any more byte is a stray command.
                ns.ReadTimeout = 700;
                try { int b; while ((b = ns.ReadByte()) >= 0) f.Stray.Add((byte)b); } catch (IOException) { }
            }
            catch (Exception) { /* the client closed */ }
        });
    }

    private static WireProtocol Connect(Fake f)
    {
        var tcp = new TcpClient();
        tcp.Connect("127.0.0.1", f.Port);
        var wp = new WireProtocol();
        var flags = BindingFlags.NonPublic | BindingFlags.Instance;
        typeof(WireProtocol).GetField("_tcp", flags)!.SetValue(wp, tcp);
        typeof(WireProtocol).GetField("_s", flags)!.SetValue(wp, tcp.GetStream());
        return wp;
    }

    public static void Run()
    {
        // A. A missing file, with and without the log-file exchange.
        foreach (bool log in new[] { false, true })
        {
            string missing = $"/tmp/dn292_missing_{Environment.ProcessId}.dat";
            using var f = new Fake();
            f.Task = Serve(f, missing, answer: true, withLogExchange: log);
            var wp = Connect(f);
            string msg = "";
            try { wp.Query($"SELECT 1 FROM EXTERNAL '{missing}'"); msg = "OK"; }
            catch (SmartWireException e) { msg = e.Message; }
            string tag = $"#292 A(log={log})";
            T.Check(f.Frame.SequenceEqual(Frame12), $"{tag}: the frame is exactly 000000020002455200024f52: {Convert.ToHexString(f.Frame)}");
            T.Check(msg.Contains("No such file or directory") && msg.Contains(missing), $"{tag}: the error has the local reason and the file: {msg}");
            T.Check(msg.Contains("Transaction rolled back by client"), $"{tag}: the error has the server text: {msg}");
            T.Check(wp.IsOpen, $"{tag}: the connection stays open");
            string next;
            try { wp.Query("SELECT 1"); next = "OK"; } catch (Exception e) { next = e.Message; }
            T.Check(next == "OK", $"{tag}: the next statement runs on the same session: {next}");
            f.Task.Wait(5000);
            T.Check(f.Stray.Count == 0, $"{tag}: the server read no stray byte: {Convert.ToHexString(f.Stray.ToArray())}");
            wp.Dispose();
            File.Delete(Path.Combine(Path.GetTempPath(), $"dn292log_{Environment.ProcessId}.nzlog"));
        }

        // B. The guard: the server never answers the frame.
        {
            var old = WireProtocol.CancelDrainBound;
            WireProtocol.CancelDrainBound = TimeSpan.FromMilliseconds(800);
            try
            {
                string missing = $"/tmp/dn292_silent_{Environment.ProcessId}.dat";
                using var f = new Fake();
                f.Task = Serve(f, missing, answer: false, withLogExchange: false);
                var wp = Connect(f);
                wp.HasBackendKey = true; wp.BackendPid = 1; wp.BackendKey = 2;
                int cancels = 0;
                wp.CancelSender = (h, p, pk) => Interlocked.Increment(ref cancels);
                string msg;
                var sw = System.Diagnostics.Stopwatch.StartNew();
                try { wp.Query($"SELECT 1 FROM EXTERNAL '{missing}'"); msg = "OK"; }
                catch (SmartWireException e) { msg = e.Message; }
                T.Check(msg.Contains("did not answer the failed external-table load") && sw.ElapsedMilliseconds >= 700,
                    $"#292 B: the guard ends the wait at the deadline: {msg} ({sw.ElapsedMilliseconds} ms)");
                T.Check(Volatile.Read(ref cancels) == 2, $"#292 B: one cancel at half and one at the full deadline: {cancels}");
                T.Check(!wp.IsOpen, "#292 B: the connection is closed last");
                wp.Dispose();
            }
            finally { WireProtocol.CancelDrainBound = old; }
        }
    }
}
