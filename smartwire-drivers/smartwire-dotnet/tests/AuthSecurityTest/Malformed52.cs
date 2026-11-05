using System.Net.Security;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#52) A malformed server message must give a SmartWireException: never
// IndexOutOfRange, Overflow, OutOfMemory or a hang. Each case scripts the
// server side of one Query() (or the GSS loop) over an in-memory stream.
internal static class Malformed52
{
    internal sealed class ScriptStream : Stream
    {
        private readonly MemoryStream _in;
        public readonly MemoryStream Written = new();
        public ScriptStream(byte[] server) { _in = new MemoryStream(server); }
        public override int Read(byte[] b, int o, int c) => _in.Read(b, o, c);
        public override void Write(byte[] b, int o, int c) => Written.Write(b, o, c);
        public override void Flush() { }
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => true;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
        public override long Seek(long o, SeekOrigin so) => throw new NotSupportedException();
        public override void SetLength(long v) => throw new NotSupportedException();
    }

    internal static byte[] BE(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };
    internal static byte[] LE(int v) => new[] { (byte)v, (byte)(v >> 8), (byte)(v >> 16), (byte)(v >> 24) };
    internal static byte[] Cat(params byte[][] p) => p.SelectMany(x => x).ToArray();

    /// <summary>Query frame: type, 4-byte marker, int32 length, body.</summary>
    internal static byte[] Frame(char type, byte[] body) => Cat(new[] { (byte)type, (byte)0, (byte)0, (byte)0, (byte)0 }, BE(body.Length), body);
    /// <summary>Frame with a lying length and no body.</summary>
    internal static byte[] RawLen(char type, int len) => Cat(new[] { (byte)type, (byte)0, (byte)0, (byte)0, (byte)0 }, BE(len));

    // 'T' with one column "c", oid 23
    private static readonly byte[] T1 = Frame('T', Cat(new byte[] { 0, 1, (byte)'c', 0 }, BE(23), new byte[] { 0, 4 }, BE(-1), new byte[] { 0 }));

    /// <summary>'X' descriptor: header of 9 int32, then 9 int32 per field.</summary>
    private static byte[] X(int numFields, params int[][] fields)
    {
        var parts = new List<byte[]> { BE(1), BE(1), BE(0), BE(0), BE(0), BE(0), BE(8), BE(0), BE(numFields) };
        foreach (var f in fields) foreach (var v in f) parts.Add(BE(v));
        return Frame('X', Cat(parts.ToArray()));
    }
    // field: type, size, trueSize, offset, phys, logField, nullAllowed, fixed, spring
    private static int[] Fld(int type, int size, int offset, int phys, bool fix) =>
        new[] { type, size, size, offset, phys, 0, 1, fix ? 1 : 0, 0 };

    private static byte[] Y(byte[] rec) => Frame('Y', Cat(BE(rec.Length), rec));

    /// <summary>Run the script; return "OK", the SmartWireException text, or
    /// "BAD &lt;type&gt;" for any other exception. A 5 s budget catches a hang.</summary>
    internal static string Run(byte[] server, WireProtocol? wp = null)
    {
        wp ??= new WireProtocol();
        wp.UseStream(new ScriptStream(server));
        var task = Task.Run(() =>
        {
            try { wp.Query("select 1"); return "OK"; }
            catch (SmartWireException e) { return e.Message; }
            catch (Exception e) { return "BAD " + e.GetType().Name + ": " + e.Message; }
        });
        return task.Wait(5000) ? task.Result : "BAD hang";
    }

    private static void Expect(string name, byte[] server)
    {
        string m = Run(server);
        T.Check(m != "OK" && !m.StartsWith("BAD"), $"#52 {name}: want SmartWireException, got: {m}");
    }

    private static readonly byte[] Z = Frame('Z', Array.Empty<byte>());

    public static void Run()
    {
        // control: a good INT4 tuple decodes
        var good = Cat(T1, X(1, Fld(3, 4, 4, 0, true)), Y(new byte[] { 0, 0, 0, 0, 42, 0, 0, 0 }), Z);
        string ok = Run(good);
        T.Check(ok == "OK", $"#52 control: good dbos tuple decodes, got: {ok}");

        // ReadN sizes
        Expect("negative frame length", RawLen('N', -5));
        Expect("huge frame length (int.MaxValue), then EOF", RawLen('N', int.MaxValue));
        Expect("1 GiB frame length, then EOF", RawLen('N', 1 << 30));

        // 'T'
        Expect("'T' truncated column", Cat(Frame('T', new byte[] { 0, 1, (byte)'c' }), Z));
        Expect("'T' negative column count", Cat(Frame('T', new byte[] { 0x80, 0 }), Z));

        // 'D'
        Expect("'D' missing null bitmap", Cat(T1, Frame('D', Array.Empty<byte>()), Z));
        Expect("'D' value length below 4", Cat(T1, Frame('D', Cat(new byte[] { 0x80 }, BE(1))), Z));
        Expect("'D' value length past body", Cat(T1, Frame('D', Cat(new byte[] { 0x80 }, BE(1000))), Z));

        // 'X'
        Expect("'X' truncated header", Cat(T1, Frame('X', BE(1)), Z));
        Expect("'X' huge field count", Cat(T1, X(int.MaxValue), Z));
        Expect("'X' negative field count", Cat(T1, X(-1), Z));
        // #56: a field size above 64 KiB (it drives the CHAR padding) is refused
        Expect("'X' field size 65537", Cat(T1, X(1, Fld(21, 65537, 4, 0, true)), Z));
        Expect("'X' field size int.MaxValue", Cat(T1, X(1, Fld(25, int.MaxValue, 4, 0, true)), Z));
        Expect("'X' field size negative", Cat(T1, X(1, Fld(21, -1, 4, 0, true)), Z));

        // 'Y'
        var x1 = X(1, Fld(3, 4, 4, 0, true));
        Expect("'Y' body shorter than 4", Cat(T1, x1, Frame('Y', new byte[] { 0 }), Z));
        Expect("'Y' record length past body", Cat(T1, x1, Frame('Y', BE(1000)), Z));
        Expect("'Y' negative record length", Cat(T1, x1, Frame('Y', BE(-1)), Z));
        Expect("'Y' fixed offset past record", Cat(T1, X(1, Fld(3, 4, 4000, 0, true)), Y(new byte[8]), Z));
        Expect("'Y' negative fixed offset", Cat(T1, X(1, Fld(3, 4, -4, 0, true)), Y(new byte[8]), Z));
        Expect("'Y' null-bitmap index past record", Cat(T1, X(1, Fld(3, 4, 4, 800, true)), Y(new byte[8]), Z));
        Expect("'Y' negative physical index", Cat(T1, X(1, Fld(3, 4, 4, -9, true)), Y(new byte[8]), Z));
        // varying: offset holds the varying index; zero-length chain must not spin
        Expect("'Y' zero varying length, huge index (hang)",
            Cat(T1, X(1, Fld(16, 10, int.MaxValue, 0, false)), Y(new byte[16]), Z));
        Expect("'Y' varchar length past record",
            Cat(T1, X(1, Fld(16, 10, 0, 0, false)), Y(new byte[] { 0, 0, 0, 0, 0xFF, 0x7F, 0, 0 }), Z));
        Expect("'Y' varchar length below 2",
            Cat(T1, X(1, Fld(16, 10, 0, 0, false)), Y(new byte[] { 0, 0, 0, 0, 1, 0, 0, 0 }), Z));
        Expect("'Y' NCHAR negative width",
            Cat(T1, X(1, Fld(25, -8, 0, 0, false)), Y(new byte[] { 0, 0, 0, 0, 2, 0, 0, 0 }), Z));
        Expect("'Y' binary length past record",
            Cat(T1, X(1, Fld(23, 10, 0, 0, false)), Y(new byte[] { 0, 0, 0, 0, 0xFF, 0x7F, 0, 0 }), Z));
        Expect("'Y' TIMETZ zone int.MinValue",
            Cat(T1, X(1, Fld(11, 12, 4, 0, true)), Y(Cat(new byte[12], LE(int.MinValue))), Z));

        // external-table load: server-chosen block size
        // the file exists, so the block buffer is really allocated
        string lf = Path.GetTempFileName();
        File.WriteAllText(lf, "1|a\n");
        byte[] lName = Cat(System.Text.Encoding.UTF8.GetBytes(lf), new byte[] { 0 });
        Expect("'l' negative block size",
            Cat(new byte[] { (byte)'l', 0, 0, 0, 0 }, new byte[4], lName, new byte[4], new byte[4], BE(-1), Z));
        Expect("'l' huge block size",
            Cat(new byte[] { (byte)'l', 0, 0, 0, 0 }, new byte[4], lName, new byte[4], new byte[4], BE(int.MaxValue), Z));
        File.Delete(lf);
        // unload / log: lying lengths
        Expect("'u' negative path length", Cat(new byte[] { (byte)'u', 0, 0, 0, 0 }, new byte[26], BE(-1)));
        Expect("'e' negative dir length", Cat(new byte[] { (byte)'e', 0, 0, 0, 0 }, BE(-7)));

        // GSS: token lengths and endless rounds
        string g1 = Gss(Cat(new byte[] { (byte)'R' }, BE(8), BE(-1)));
        T.Check(!g1.StartsWith("BAD") && g1 != "OK", $"#52 GSS negative token length: want SmartWireException, got: {g1}");

        // version negotiation: a server that answers 'M' + a non-lower
        // version for ever must be refused, not looped on.
        var l = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
        l.Start();
        int port = ((System.Net.IPEndPoint)l.LocalEndpoint).Port;
        _ = Task.Run(() =>
        {
            try
            {
                using var c = l.AcceptSocket();
                var junk = new byte[64];
                for (int i = 0; i < 100000; i++) { c.Send(new[] { (byte)'M', (byte)'7' }); c.Receive(junk); }
            }
            catch (Exception) { /* client gave up */ }
        });
        var vt = Task.Run(() =>
        {
            try { new WireProtocol().Connect("127.0.0.1", port, "DB", "u", "p"); return "OK"; }
            catch (SmartWireException e) { return e.Message; }
            catch (Exception e) { return "BAD " + e.GetType().Name + ": " + e.Message; }
        });
        string vm = vt.Wait(5000) ? vt.Result : "BAD hang";
        l.Stop();
        T.Check(vm.Contains("invalid version"), $"#52 endless 'M' version offers refused, got: {vm}");
        string g2 = Gss(Cat(new byte[] { (byte)'R' }, BE(8), BE(int.MaxValue)));
        T.Check(!g2.StartsWith("BAD") && g2 != "OK", $"#52 GSS huge token length: want SmartWireException, got: {g2}");
        var rounds = new List<byte[]>();
        for (int i = 0; i < 50; i++) rounds.Add(Cat(new byte[] { (byte)'R' }, BE(8), BE(1), new byte[] { 7 }));
        rounds.Add(Cat(new byte[] { (byte)'R' }, BE(0)));
        string g3 = Gss(Cat(rounds.ToArray()));
        T.Check(g3.Contains("continuation rounds"), $"#52 GSS 50 CONTINUE rounds refused, got: {g3}");
        string g4 = Gss(Cat(new byte[] { (byte)'R' }, BE(8), BE(1), new byte[] { 7 }, new byte[] { (byte)'R' }, BE(0)),
                        NegotiateAuthenticationStatusCode.OutOfSequence);
        T.Check(g4.Contains("OutOfSequence"), $"#52 GSS OutOfSequence status reported as such, got: {g4}");
    }

    private sealed class Ctx : KerberosAuth.IGssContext
    {
        public NegotiateAuthenticationStatusCode Second = NegotiateAuthenticationStatusCode.Completed;
        private int _calls;
        public byte[]? GetOutgoingBlob(byte[]? incoming, out NegotiateAuthenticationStatusCode status)
        {
            status = _calls++ == 0 ? NegotiateAuthenticationStatusCode.ContinueNeeded : Second;
            return null;
        }
        public bool IsAuthenticated => true;
        public bool IsMutuallyAuthenticated => true;
    }

    private static string Gss(byte[] server, NegotiateAuthenticationStatusCode second = NegotiateAuthenticationStatusCode.Completed)
    {
        var wp = new WireProtocol();
        wp.UseStream(new ScriptStream(server));
        var task = Task.Run(() =>
        {
            try { wp.RunGssExchange(new Ctx { Second = second }); return "OK"; }
            catch (SmartWireException e) { return e.Message; }
            catch (Exception e) { return "BAD " + e.GetType().Name + ": " + e.Message; }
        });
        return task.Wait(5000) ? task.Result : "BAD hang";
    }
}
