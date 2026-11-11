using System.Net.Security;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#107) The driver announces client type 2 (ODBC), so NPS offers the
// legacy KRB5 sendauth exchange (code 2). The driver strips the GSS framing
// from the AP-REQ, re-wraps the server's AP-REP, and accepts the session only
// when the context is complete and mutually authenticated.
internal static class Sendauth107
{
    private static readonly byte[] Oid = { 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02 };
    private static readonly byte[] ApReq = { 0x6e, 0x03, 0x02, 0x01, 0x05 };
    private static readonly byte[] ApRep = { 0x6f, 0x03, 0x02, 0x01, 0x05 };

    private static byte[] InitToken(byte[]? oid = null, byte id0 = 0x01)
    {
        oid ??= Oid;
        var inner = new List<byte> { 0x06, (byte)oid.Length };
        inner.AddRange(oid);
        inner.Add(id0); inner.Add(0x00);
        inner.AddRange(ApReq);
        var t = new List<byte> { 0x60, (byte)inner.Count };
        t.AddRange(inner);
        return t.ToArray();
    }

    private sealed class Ctx : KerberosAuth.IGssContext
    {
        public byte[] Init = InitToken();
        public NegotiateAuthenticationStatusCode First = NegotiateAuthenticationStatusCode.ContinueNeeded;
        public NegotiateAuthenticationStatusCode Second = NegotiateAuthenticationStatusCode.Completed;
        public bool Authenticated = true, Mutual = true;
        public byte[]? GotFromServer;
        private int _calls;
        public byte[]? GetOutgoingBlob(byte[]? incoming, out NegotiateAuthenticationStatusCode status)
        {
            if (_calls++ == 0) { status = First; return Init; }
            GotFromServer = incoming;
            status = Second;
            return null;
        }
        public bool IsAuthenticated => Authenticated;
        public bool IsMutuallyAuthenticated => Mutual;
    }

    private sealed class Script : Stream
    {
        private readonly MemoryStream _in;
        public readonly MemoryStream Written = new();
        public Script(byte[] server) { _in = new MemoryStream(server); }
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

    private static byte[] Server(byte ack = 0) =>
        new byte[] { ack, 0, 0, 0, 0, 0, 0, 0, (byte)ApRep.Length }.Concat(ApRep).ToArray();

    private static (string result, Script s) Run(Ctx ctx, byte[] server)
    {
        var wp = new WireProtocol();
        var s = new Script(server);
        wp.UseStream(s);
        try { wp.RunKrb5Sendauth(ctx); return ("OK", s); }
        catch (SmartWireException e) { return (e.Message, s); }
    }

    private static bool Contains(byte[] hay, byte[] needle)
    {
        for (int i = 0; i + needle.Length <= hay.Length; i++)
            if (hay.AsSpan(i, needle.Length).SequenceEqual(needle)) return true;
        return false;
    }

    public static void Run()
    {
        T.Check(WireProtocol.AnnouncedClientType == 2, "#107 the driver announces client type 2 (ODBC)");

        // Strip and wrap.
        T.Check(KerberosAuth.StripGssWrapper(InitToken()).SequenceEqual(ApReq), "#107 strip gives the bare AP-REQ");
        var w = KerberosAuth.WrapApRep(ApRep);
        T.Check(w[0] == 0x60 && Contains(w, Oid) && Contains(w, new byte[] { 0x02, 0x00, 0x6f }),
            "#107 wrap gives a krb5 GSS token with id 02 00 around the AP-REP");
        foreach (var (name, tok) in new[] {
            ("SPNEGO OID", InitToken(new byte[] { 0x2b, 0x06, 0x01, 0x05, 0x05, 0x02 })),
            ("token id 02 00", InitToken(id0: 0x02)),
            ("truncated", InitToken()[..6]),
            ("not 0x60", new byte[] { 0x6e, 0x00 }) })
        {
            string r;
            try { KerberosAuth.StripGssWrapper(tok); r = "accepted"; }
            catch (SmartWireException e) { r = e.Message; }
            T.Check(r.StartsWith("Kerberos: cannot parse the GSS token"), $"#107 strip refuses {name}: {r}");
        }

        // Happy path: wire steps and AP-REP verification.
        var ok = new Ctx();
        var (res, s) = Run(ok, Server());
        var sent = s.Written.ToArray();
        T.Check(res == "OK", "#107 complete and mutual context passes: " + res);
        T.Check(Contains(sent, System.Text.Encoding.ASCII.GetBytes("KRB5_SENDAUTH_V1.0\0"))
                && Contains(sent, System.Text.Encoding.ASCII.GetBytes("netezza\0")), "#107 the version strings are sent");
        T.Check(Contains(sent, new byte[] { 0, 0, 0, (byte)ApReq.Length }.Concat(ApReq).ToArray()),
            "#107 the bare AP-REQ is sent with its length");
        T.Check(!Contains(sent, new byte[] { 0x60 }), "#107 no GSS framing goes on the wire");
        T.Check(ok.GotFromServer != null && ok.GotFromServer.SequenceEqual(KerberosAuth.WrapApRep(ApRep)),
            "#107 the wrapped AP-REP goes back into the context");

        // Refusals: each guard fires.
        var (r1, _) = Run(new Ctx { Mutual = false }, Server());
        T.Check(r1.Contains("not mutually authenticated"), "#107 a context without mutual auth is refused: " + r1);
        var (r2, _) = Run(new Ctx { Authenticated = false }, Server());
        T.Check(r2.Contains("not complete"), "#107 an incomplete context is refused: " + r2);
        var (r3, _) = Run(new Ctx { Second = NegotiateAuthenticationStatusCode.MessageAltered }, Server());
        T.Check(r3.Contains("AP-REP verification failed"), "#107 a failed AP-REP check is refused: " + r3);
        var (r4, s4) = Run(new Ctx(), Server(ack: 1));
        T.Check(r4.Contains("ack byte 1"), "#107 a non-zero ack is refused: " + r4);
        T.Check(!Contains(s4.Written.ToArray(), ApReq), "#107 after a refused ack the AP-REQ is not sent");
        var (r6, s6) = Run(new Ctx { First = NegotiateAuthenticationStatusCode.Completed }, Server());
        T.Check(r6.Contains("completed before the AP-REP"), "#107 a context complete before the AP-REP is refused: " + r6);
        T.Check(s6.Written.Length == 0, "#107 nothing is sent when the context completes early");

        // The hook in QueryCore: rewrite by default, SQL as written with the opt-out.
        const string sql = "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE 'jdbc') AS SELECT 1";
        foreach (var on in new[] { true, false })
        {
            var wp = new WireProtocol { RemoteSourceRewrite = on };
            var st = new Script(Array.Empty<byte>());
            wp.UseStream(st);
            try { wp.Query(sql); } catch (Exception) { /* EOF after the send is expected */ }
            var wire = System.Text.Encoding.UTF8.GetString(st.Written.ToArray());
            var want = on ? "REMOTESOURCE 'odbc'" : "REMOTESOURCE 'jdbc'";
            T.Check(wire.Contains(want), $"#107 Query with RemoteSourceRewrite={on} sends {want}");
        }
        string bad;
        try { new SmartWireConnection("Host=h;RemoteSourceRewrite=maybe").Open(); bad = "opened"; }
        catch (SmartWireException e) { bad = e.Message; }
        T.Check(bad.Contains("RemoteSourceRewrite must be true or false"), "#107 a bad RemoteSourceRewrite value is refused: " + bad);

        var (r5, _) = Run(new Ctx { Init = InitToken(new byte[] { 0x2b, 0x06, 0x01, 0x05, 0x05, 0x02 }) }, Server());
        T.Check(r5.StartsWith("Kerberos: cannot parse the GSS token"), "#107 a non-krb5 token is refused before the wire: " + r5);
    }
}
