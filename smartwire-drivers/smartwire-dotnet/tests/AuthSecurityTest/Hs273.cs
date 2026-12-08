using System.Net;
using System.Net.Sockets;
using System.Text;
using SmartAssociates.SmartWire.Protocol;
using static Malformed52;

// (#273) The text after a handshake 'E' comes in three forms: bare (text up
// to a NUL), framed (a zero or 0xFF marker, an int32 length, the text) and
// length-only (an int32 length, the text). NPS answers a wrong database name
// with the framed form and a bad password with the bare form. The reader
// must show the reason for each, never read past the frame and never block
// (one deadline).
internal static class Hs273
{
    private sealed class TimeoutStream : Malformed52.ScriptStream
    {
        private int _t;
        public int Sets;
        public TimeoutStream(byte[] b, int t) : base(b) { _t = t; }
        public override bool CanTimeout => true;
        public override int ReadTimeout { get => _t; set { _t = value; Sets++; } }
    }

    private static byte[] Text(string s) => Encoding.UTF8.GetBytes(s);

    // A loopback fake appliance. Every handshake frame gets 'N', except frame
    // `errorAt` (1-based), which gets `payload`. With `afterDone`, the frame
    // CLIENT_DONE (op 1000) gets 'R' + int32 0 (auth OK), then the payload.
    // `hold`: keep the socket open and silent after the payload.
    private static string Connect(int errorAt, byte[] payload, bool afterDone = false, bool hold = false)
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        try
        {
            int port = ((IPEndPoint)l.LocalEndpoint).Port;
            var srv = Task.Run(() =>
            {
                try
                {
                    using var client = l.AcceptSocket();
                    using var ns = new NetworkStream(client);
                    for (int n = 1; ; n++)
                    {
                        var hdr = Rd(ns, 4);
                        int len = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
                        var body = Rd(ns, len - 4);
                        int op = (body[0] << 8) | body[1];
                        if (afterDone && op == 1000)
                        {
                            ns.Write(new byte[] { (byte)'R', 0, 0, 0, 0 });
                            ns.Write(payload);
                            ns.Flush();
                            break;
                        }
                        if (!afterDone && n == errorAt) { ns.Write(payload); ns.Flush(); break; }
                        ns.WriteByte((byte)'N'); ns.Flush();
                    }
                    if (hold) { try { client.ReceiveTimeout = 5000; client.Receive(new byte[8]); } catch (Exception) { } }
                }
                catch (Exception) { /* the client closed */ }
            });
            var wp = new WireProtocol();
            string msg;
            try { wp.Connect("127.0.0.1", port, "DB", "alice", "x", 1); msg = "OK"; }
            catch (Exception e) { msg = e.GetType().Name + ": " + e.Message; }
            wp.Dispose();
            return msg;
        }
        finally { l.Stop(); }
    }

    private static byte[] Rd(Stream s, int n)
    {
        var b = new byte[n];
        for (int o = 0; o < n;) { int r = s.Read(b, o, n - o); if (r <= 0) throw new EndOfStreamException(); o += r; }
        return b;
    }

    private static byte[] E(params byte[][] rest) => Cat(new[] { new byte[] { (byte)'E' } }.Concat(rest).ToArray());

    public static void Run()
    {
        const string reason = "FATAL 1:  Database 'NOPE' does not exist";
        var cases = new (string name, byte[] payload)[]
        {
            ("bare", E(Text(reason + "\0"))),
            ("framed zero marker", E(BE(0), BE(Text(reason).Length + 1), Text(reason + "\0"))),
            ("framed FF marker", E(BE(-1), BE(Text(reason).Length), Text(reason))),
            ("length-only", E(BE(Text(reason).Length + 1), Text(reason + "\0"))),
            ("bare, more bytes after the NUL", E(Text(reason + "\0"), Text("ZZZZ"))),
        };
        foreach (var (name, payload) in cases)
        {
            // frame 2 is the database frame (the step "send_database")
            string m = Connect(2, payload);
            T.Check(m.Contains($"send_database: authentication failed: {reason} (frame 'E')"),
                $"#273 step reader, {name}: shows the reason: {m}");
            // after AUTH_OK: the post-login loop
            m = Connect(0, payload, afterDone: true);
            T.Check(m.Contains($"authentication failed: {reason}") && !m.Contains("the server gave no reason"),
                $"#273 post-login reader, {name}: shows the reason: {m}");
        }

        // Issue #355: the error read must put the stream ReadTimeout back.
        var ts = new TimeoutStream(Text("FATAL 1:  x\0"), 12345);
        var w2 = new WireProtocol();
        w2.UseStream(ts);
        typeof(WireProtocol).GetMethod("ReadErrorBody", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!
            .Invoke(w2, null);
        T.Check(ts.Sets > 0 && ts.ReadTimeout == 12345, $"#355 the error read restores the stream ReadTimeout: {ts.ReadTimeout} after {ts.Sets} sets");

        // A close right after 'E' gives an honest "no reason", not a hang.
        string c = Connect(2, E());
        T.Check(c.Contains("the server gave no reason"), $"#273 'E' then close: says the server gave no reason: {c}");

        // A silent server cannot block the reader: one deadline.
        var old = WireProtocol.HandshakeErrorBound;
        WireProtocol.HandshakeErrorBound = TimeSpan.FromMilliseconds(600);
        try
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            string s1 = Connect(2, E(BE(0), BE(500)), hold: true); // framed, 500 bytes promised, none sent
            T.Check(s1.Contains("the server sent no more within 600 ms") && sw.ElapsedMilliseconds < 3000,
                $"#273 a silent server ends at the deadline ({sw.ElapsedMilliseconds} ms): {s1}");
            sw.Restart();
            string s2 = Connect(2, E(Text("part")), hold: true); // bare text with no NUL, then silence
            T.Check(s2.Contains("part") && s2.Contains("no more within 600 ms") && sw.ElapsedMilliseconds < 3000,
                $"#273 bare text with no NUL, then silence: keeps the text, ends at the deadline ({sw.ElapsedMilliseconds} ms): {s2}");
        }
        finally { WireProtocol.HandshakeErrorBound = old; }

        // A length above the cap is corrupt: refused, not allocated.
        string big = Connect(2, E(BE(0), BE(1 << 28)));
        T.Check(big.Contains("length is out of range"), $"#273 a huge length is refused: {big}");
    }
}
