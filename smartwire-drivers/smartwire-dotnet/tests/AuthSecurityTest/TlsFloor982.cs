using System.Security.Authentication;
using SmartAssociates.SmartWire.Protocol;

// #982 (owner decision #179): TLS 1.2 is the floor on every OS. The client
// options offered SslProtocols.None, so the OS policy chose the versions,
// and an old Windows or macOS policy still offers TLS 1.0 and 1.1.
internal static class TlsFloor982
{
    public static void Run()
    {
        var o = WireProtocol.TlsOptions("nps.example");
        T.Check(o.EnabledSslProtocols == (SslProtocols.Tls12 | SslProtocols.Tls13),
            $"#982 the client offers TLS 1.2 and 1.3 only: {o.EnabledSslProtocols}");
#pragma warning disable SYSLIB0039 // names only: the check is that they are NOT offered
        T.Check((o.EnabledSslProtocols & (SslProtocols.Tls | SslProtocols.Tls11)) == 0,
            "#982 TLS 1.0 and 1.1 are never offered");
#pragma warning restore SYSLIB0039
        T.Check(o.EnabledSslProtocols != SslProtocols.None, "#982 the OS default (None) is not used");
        T.Check(o.TargetHost == "nps.example", $"#982 the target host is kept: {o.TargetHost}");
        if (OperatingSystem.IsLinux())
            T.Check(o.CipherSuitesPolicy is not null, "#180 the Linux suite list is still set");
    }
}
