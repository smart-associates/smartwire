using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#39) A cleartext 'N' reply to SSL_NEGOTIATE must be fatal when the caller
// asked for certificate verification (SslVerify ca/full or SslRootCert), as
// it already was for securityLevel 3. Nothing may follow the refused TLS: no
// USER frame, so no password frame.
internal static class Tls39
{
    private static string Connect(FakeNps f, int level, string? verify, string? root)
    {
        var wp = new WireProtocol();
        try
        {
            wp.Connect("127.0.0.1", f.Port, "DB", "user", "pw", level, sslVerify: verify, sslRootCert: root);
            return "";
        }
        catch (Exception e) { return e.Message; }
    }

    public static void Run()
    {
        foreach (var (verify, root, label) in new[]
                 { ("ca", (string?)null, "ca"), ("full", null, "full"), (null, "/tmp/pin.pem", "root cert") })
        {
            using var f = new FakeNps(3);
            string msg = Connect(f, 0, verify, root);
            T.Check(msg.Contains("TLS is required"), $"{label}: 'N' must be fatal, got: {msg}");
            var ops = f.Seen();
            T.Check(!ops.Contains(3) && !ops.Contains(1000),
                $"{label}: no USER or CLIENT_DONE frame may follow the refused TLS, saw [{string.Join(",", ops)}]");
        }
        using (var f = new FakeNps(3))
        {
            string msg = Connect(f, 3, null, null);
            T.Check(msg.Contains("TLS is required"), $"securityLevel=3: 'N' must be fatal, got: {msg}");
        }
        using (var f = new FakeNps(3))   // control: no verification asked
        {
            string msg = Connect(f, 0, null, null);
            T.Check(!msg.Contains("TLS is required"), $"control: 'N' without verify is not refused for TLS: {msg}");
            T.Check(f.Seen().Contains(3), "control: the handshake reaches the USER frame");
        }
    }
}
