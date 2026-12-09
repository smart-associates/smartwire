using SmartAssociates.SmartWire.Protocol;

// (#752) A certificate check (SslVerify ca/full or SslRootCert) needs TLS.
// SecurityLevel 1 is refused before any network I/O, with a configuration
// error (no "on-path attacker" text). SecurityLevel 0 asks for TLS (level 2
// on the wire); before, it sent 0 and the server answered 'N'.
internal static class Tls752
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
                 { ("ca", (string?)null, "ca"), ("full", null, "full"), (null, "/tmp/pin752.pem", "root cert") })
        {
            using (var f = new FakeNps(3))
            {
                string msg = Connect(f, 1, verify, root);
                T.Check(msg.Contains("needs TLS, but SecurityLevel=1 allows only cleartext") && !msg.Contains("on-path"),
                    $"{label} at level 1: configuration error, got: {msg}");
                T.Check(f.Seen().Count == 0, $"{label} at level 1: nothing reached the server");
            }
            using (var f = new FakeNps(3))
            {
                Connect(f, 0, verify, root);
                f.Seen();
                T.Check(f.NegotiatedLevel == 2, $"{label} at level 0 asks for TLS, sent level {f.NegotiatedLevel}");
            }
        }
        using (var f = new FakeNps(3))   // control: no certificate check keeps level 0
        {
            Connect(f, 0, null, null);
            f.Seen();
            T.Check(f.NegotiatedLevel == 0, $"control: level 0 stays 0, sent {f.NegotiatedLevel}");
        }
    }
}
