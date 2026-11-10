using System.Net.Security;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#42) Kerberos must fail unless the server proved its identity: a GSS
// context that is incomplete or not mutually authenticated at AUTH_OK is
// refused, and a bare AUTH_OK with no exchange is refused when Kerberos was
// requested. NegotiateAuthentication is sealed and needs a KDC, so the GSS
// loop runs against a fake KerberosAuth.IGssContext.
internal static class Kerberos42
{
    private sealed class FakeCtx : KerberosAuth.IGssContext
    {
        public bool Authenticated, Mutual;
        public byte[]? GetOutgoingBlob(byte[]? incoming, out NegotiateAuthenticationStatusCode status)
        {
            status = NegotiateAuthenticationStatusCode.Completed;
            return null;
        }
        public bool IsAuthenticated => Authenticated;
        public bool IsMutuallyAuthenticated => Mutual;
    }

    /// <summary>Reads from a fixed byte array, discards writes.</summary>
    private sealed class ScriptStream : Stream
    {
        private readonly MemoryStream _in;
        public ScriptStream(byte[] server) { _in = new MemoryStream(server); }
        public override int Read(byte[] b, int o, int c) => _in.Read(b, o, c);
        public override void Write(byte[] b, int o, int c) { }
        public override void Flush() { }
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => true;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
        public override long Seek(long o, SeekOrigin so) => throw new NotSupportedException();
        public override void SetLength(long v) => throw new NotSupportedException();
    }

    private static readonly byte[] ROk = { (byte)'R', 0, 0, 0, 0 };
    // one CONTINUE round (2-byte token) before AUTH_OK
    private static readonly byte[] WithRound = { (byte)'R', 0, 0, 0, 8, 0, 0, 0, 2, 9, 9, (byte)'R', 0, 0, 0, 0 };

    private static string Gss(bool authenticated, bool mutual, byte[] server, bool requireKrb = false)
    {
        var wp = new WireProtocol { RequireKerberos = requireKrb };
        wp.UseStream(new ScriptStream(server));
        try
        {
            wp.RunGssExchange(new FakeCtx { Authenticated = authenticated, Mutual = mutual });
            return "OK";
        }
        catch (SmartWireException e) { return e.Message; }
    }

    private static (string, string) GssExplicit(bool requireKrb)
    {
        var wp = new WireProtocol { RequireKerberos = requireKrb };
        typeof(WireProtocol).GetField("_krb5Opts", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!
            .SetValue(wp, new KerberosAuth.Options { Username = "user@REALM", Password = "x" });
        wp.UseStream(new ScriptStream(ROk));
        var oldErr = Console.Error;
        var sw = new StringWriter();
        Console.SetError(sw);
        try
        {
            wp.RunGssExchange(new FakeCtx { Authenticated = false, Mutual = true });
            return ("OK", sw.ToString());
        }
        catch (SmartWireException e) { return (e.Message, sw.ToString()); }
        finally { Console.SetError(oldErr); }
    }

    private static string Connect(FakeNps f, string? krbUser, bool requireKrb = false)
    {
        var wp = new WireProtocol { RequireKerberos = requireKrb };
        try
        {
            wp.Connect("127.0.0.1", f.Port, "DB", "user", "pw", 0, krb5Username: krbUser);
            return "";
        }
        catch (Exception e) { return e.Message; }
    }

    public static void Run()
    {
        // No AP-REP from the server (measured on NPS 7.2 and 11.2 for .NET):
        // the server cannot be verified. Default: warn and continue.
        // Kerberos=true: refuse.
        T.Check(Gss(false, true, ROk) == "OK", "AUTH_OK without AP-REP, default: warn and continue");
        string m = Gss(false, true, ROk, requireKrb: true);
        T.Check(m.Contains("without an AP-REP"), $"AUTH_OK without AP-REP, Kerberos=true: refused, got: {m}");
        // #96: KerberosUsername alone (no Kerberos=true) and no AP-REP:
        // accepted with a stderr warning (NPS 7.2/11.2 never send one to
        // .NET). Kerberos=true with the same username: refused.
        var (r96, err96) = GssExplicit(requireKrb: false);
        T.Check(r96 == "OK", $"#96 KerberosUsername set, no AP-REP: accepted, got: {r96}");
        T.Check(err96.Contains("WARNING") && err96.Contains("without an AP-REP"), $"#96 KerberosUsername set, no AP-REP: warning on stderr, got: {err96}");
        (r96, _) = GssExplicit(requireKrb: true);
        T.Check(r96.Contains("without an AP-REP"), $"#96 KerberosUsername + Kerberos=true, no AP-REP: refused, got: {r96}");
        // The server sent its AP-REP: it must verify and be mutual.
        T.Check(Gss(true, true, WithRound) == "OK", "continue round then AUTH_OK accepted");
        m = Gss(false, true, WithRound);
        T.Check(m.Contains("not complete"), $"continue round, incomplete context: refused, got: {m}");
        m = Gss(true, false, WithRound);
        T.Check(m.Contains("not mutually authenticated"), $"continue round, non-mutual: refused, got: {m}");

        using (var f = new FakeNps(0))
        {
            m = Connect(f, "user@REALM");
            T.Check(m.Contains("without a Kerberos exchange"), $"bare AUTH_OK refused when Kerberos requested, got: {m}");
        }
        using (var f = new FakeNps(0))   // ticket-cache-only caller with Kerberos=true
        {
            m = Connect(f, null, requireKrb: true);
            T.Check(m.Contains("without a Kerberos exchange"), $"bare AUTH_OK refused with RequireKerberos and no username, got: {m}");
        }
        // #54: with Kerberos requested, a password auth code is refused and
        // neither the password nor its salted hash is sent.
        foreach (int code in new[] { 3, 5, 6 })
            foreach (var (user, req) in new (string?, bool)[] { ("user@REALM", false), (null, true) })
            {
                using var f = new FakeNps(code, capture: true);
                m = Connect(f, user, requireKrb: req);
                var sent = f.Captured();
                T.Check(m.Contains("refusing to send the password"), $"#54 code {code} user={user} req={req}: refused, got: {m}");
                T.Check(sent.Length == 0, $"#54 code {code} user={user} req={req}: client sent {sent.Length} bytes after the auth code");
            }
        using (var f = new FakeNps(3, capture: true))   // control: no Kerberos, password is sent
        {
            m = Connect(f, null);
            var sent = System.Text.Encoding.ASCII.GetString(f.Captured());
            T.Check(sent.Contains("pw"), $"#54 control: password sent without Kerberos, got {sent.Length} bytes, msg: {m}");
        }
        using (var f = new FakeNps(0))   // control: Kerberos not requested
        {
            m = Connect(f, null);
            T.Check(!m.Contains("without a Kerberos exchange"), $"control: plain AUTH_OK is not refused: {m}");
        }
    }
}
