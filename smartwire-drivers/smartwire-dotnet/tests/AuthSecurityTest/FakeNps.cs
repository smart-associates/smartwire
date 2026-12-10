using System.Net;
using System.Net.Sockets;

// Loopback fake appliance. Answers 'N' to every handshake frame (including
// SSL_NEGOTIATE), records every opcode, and after CLIENT_DONE (1000) sends
// 'R' + int32(authCode) and closes, so a client that goes on fails with EOF
// instead of hanging.
internal sealed class FakeNps : IDisposable
{
    private readonly TcpListener _listener;
    private readonly Task _task;
    public readonly List<int> Opcodes = new();
    // #752: the security level that the client sent in SSL_NEGOTIATE (-1 = none seen)
    public volatile int NegotiatedLevel = -1;
    public int Port => ((IPEndPoint)_listener.LocalEndpoint).Port;
    // capture: after the auth code (plus a 2-byte salt for codes 5/6), read
    // what the client sends for up to 1 s into AfterAuth, then close (#54).
    public readonly MemoryStream AfterAuth = new();

    public FakeNps(int authCode, bool capture = false)
    {
        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start();
        _task = Task.Run(() =>
        {
            try
            {
                using var client = _listener.AcceptSocket();
                using var ns = new NetworkStream(client);
                while (true)
                {
                    var hdr = ReadExact(ns, 4);
                    int len = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
                    var body = ReadExact(ns, len - 4);
                    int op = (body[0] << 8) | body[1];
                    lock (Opcodes) Opcodes.Add(op);
                    if (op == 11 && body.Length >= 6)
                        NegotiatedLevel = (body[2] << 24) | (body[3] << 16) | (body[4] << 8) | body[5];
                    if (op == 1000)
                    {
                        ns.Write(new byte[] { (byte)'R', (byte)(authCode >> 24), (byte)(authCode >> 16),
                                              (byte)(authCode >> 8), (byte)authCode });
                        if (capture && (authCode == 5 || authCode == 6)) ns.Write(new byte[] { 7, 7 });
                        ns.Flush();
                        if (capture)
                        {
                            client.ReceiveTimeout = 1000;
                            var buf = new byte[4096];
                            try { int r; while ((r = ns.Read(buf, 0, buf.Length)) > 0) lock (AfterAuth) AfterAuth.Write(buf, 0, r); }
                            catch (Exception) { /* timeout or close */ }
                        }
                        return;
                    }
                    ns.WriteByte((byte)'N');
                    ns.Flush();
                }
            }
            catch (Exception) { /* client closed */ }
        });
    }

    private static byte[] ReadExact(Stream s, int n)
    {
        var b = new byte[n];
        int off = 0;
        while (off < n)
        {
            int r = s.Read(b, off, n - off);
            if (r <= 0) throw new EndOfStreamException();
            off += r;
        }
        return b;
    }

    public List<int> Seen()
    {
        Thread.Sleep(200);
        lock (Opcodes) return new List<int>(Opcodes);
    }

    public byte[] Captured()
    {
        _task.Wait(3000);
        lock (AfterAuth) return AfterAuth.ToArray();
    }

    public void Dispose() => _listener.Stop();
}
