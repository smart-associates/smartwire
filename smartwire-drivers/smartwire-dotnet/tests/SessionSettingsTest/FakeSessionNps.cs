using System.Net;
using System.Net.Sockets;
using System.Text;

// Loopback fake appliance for #102: completes the handshake with AUTH_OK,
// sends 'K' (pid, key) and 'Z', then answers simple queries by a script.
// A second connection to the same port is read as a 16-byte CancelRequest.
internal sealed class FakeSessionNps : IDisposable
{
    public const int Pid = 0x01020304, Key = unchecked((int)0xA1B2C3D4);
    private readonly TcpListener _listener;
    private readonly CancellationTokenSource _stop = new();
    public readonly List<string> Sql = new();
    public readonly List<byte[]> Cancels = new();
    public readonly ManualResetEventSlim CancelSeen = new(false);
    public readonly ManualResetEventSlim SessionClosed = new(false);
    private bool _sessionTaken;

    /// <summary>Reply for one SQL text: null = OK, "E:text" = error,
    /// "N:text" = notice then OK, "HANG" = wait for a cancel (10 s max).</summary>
    public Func<string, string?> Script = _ => null;

    public int Port => ((IPEndPoint)_listener.LocalEndpoint).Port;
    public bool SendKey = true;

    public FakeSessionNps()
    {
        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start();
        Task.Run(AcceptLoop);
    }

    private async Task AcceptLoop()
    {
        while (!_stop.IsCancellationRequested)
        {
            Socket s;
            try { s = await _listener.AcceptSocketAsync(_stop.Token); }
            catch { return; }
            bool first;
            lock (this) { first = !_sessionTaken; _sessionTaken = true; }
            if (first) _ = Task.Run(() => Session(s));
            else _ = Task.Run(() => Cancel(s));
        }
    }

    private void Cancel(Socket s)
    {
        try
        {
            using var ns = new NetworkStream(s, true);
            var b = ReadExact(ns, 16);
            lock (Cancels) Cancels.Add(b);
            CancelSeen.Set();
        }
        catch { }
    }

    private void Session(Socket s)
    {
        try
        {
            using var ns = new NetworkStream(s, true);
            while (true)
            {
                var hdr = ReadExact(ns, 4);
                int len = BE(hdr);
                var body = ReadExact(ns, len - 4);
                int op = (body[0] << 8) | body[1];
                if (op == 1000) break;
                ns.WriteByte((byte)'N');
            }
            ns.Write(Cat(new[] { (byte)'R' }, I32(0)));
            if (SendKey) ns.Write(Cat(new[] { (byte)'K' }, new byte[8], I32(Pid), I32(Key)));
            ns.Write(Cat(new[] { (byte)'Z' }, new byte[8]));
            ns.Flush();
            while (true)
            {
                int t = ns.ReadByte();
                if (t < 0) break;
                ReadExact(ns, 4);
                var sql = new List<byte>();
                int c;
                while ((c = ns.ReadByte()) > 0) sql.Add((byte)c);
                if (c < 0) break;
                string text = Encoding.UTF8.GetString(sql.ToArray());
                lock (Sql) Sql.Add(text);
                string? reply = Script(text);
                if (reply == "HANG")
                {
                    CancelSeen.Wait(10000);
                    reply = "E:ERROR:  Query was cancelled.";
                }
                if (reply == "HANGABORT")
                {
                    // NPS 7.2 answers a cancelled CALL with this error.
                    CancelSeen.Wait(10000);
                    reply = "E:ERROR:  Current transaction block is aborted.  Must issue ROLLBACK to continue.";
                }
                if (reply is not null && reply.StartsWith("NN:"))
                {
                    int count = int.Parse(reply[3..]);
                    for (int i = 1; i <= count; i++)
                        ns.Write(Frame('N', Encoding.UTF8.GetBytes($"NOTICE:  n{i}\0")));
                    reply = null;
                }
                if (reply is not null && reply.StartsWith("N:"))
                {
                    ns.Write(Frame('N', Encoding.UTF8.GetBytes(reply[2..] + "\0")));
                    reply = null;
                }
                if (reply is not null && reply.StartsWith("E:"))
                    ns.Write(Frame('E', Encoding.UTF8.GetBytes(reply[2..] + "\0")));
                else
                    ns.Write(Frame('C', Encoding.UTF8.GetBytes("SET VARIABLE\0")));
                ns.Write(Frame('Z', Array.Empty<byte>()));
                ns.Flush();
            }
        }
        catch { }
        finally { SessionClosed.Set(); }
    }

    public List<string> SqlSeen() { lock (Sql) return new List<string>(Sql); }

    internal static byte[] Frame(char type, byte[] body) => Cat(new[] { (byte)type, (byte)0, (byte)0, (byte)0, (byte)0 }, I32(body.Length), body);
    internal static byte[] I32(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };
    internal static int BE(byte[] b, int o = 0) => (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
    internal static byte[] Cat(params byte[][] p) => p.SelectMany(x => x).ToArray();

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

    public void Dispose() { _stop.Cancel(); _listener.Stop(); }
}
