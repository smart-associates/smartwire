using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// #1043: ExecuteNonQuery gives -1 when no statement has a count, and the
// SslVerify=full error for a host-name mismatch names the real cause.
internal static class Fix1043
{
    public static void Run()
    {
        NoCount();
        NameMismatch();
    }

    static void NoCount()
    {
        using var f = new Nps();
        using var c = Open(f);
        // ADO.NET: -1 for a text with no INSERT, UPDATE or DELETE count. A 0
        // says "no row changed", which is a different fact.
        T.Check(NonQuery(c, "SELECT 1") == "-1", $"#1043 SELECT gives -1: {NonQuery(c, "SELECT 1")}");
        T.Check(NonQuery(c, "BEGIN") == "-1", "#1043 BEGIN gives -1");
        T.Check(NonQuery(c, "ROLLBACK") == "-1", "#1043 ROLLBACK gives -1");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT 2";
            int n = cmd.ExecuteNonQueryAsync().GetAwaiter().GetResult();
            T.Check(n == -1, $"#1043 async SELECT gives -1: {n}");
        }
        // A real count stays the count, also a count of 0.
        string ins = NonQuery(c, "INSERT INTO T VALUES (1)");
        T.Check(ins == "1", $"#1043 INSERT gives its count: {ins}");
    }

    static X509Certificate2 Cert(string cn, string? san, DateTimeOffset from, DateTimeOffset to)
    {
        using var key = RSA.Create(2048);
        var req = new CertificateRequest("CN=" + cn, key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        if (san is not null)
        {
            var b = new SubjectAlternativeNameBuilder();
            b.AddDnsName(san);
            b.AddIpAddress(System.Net.IPAddress.Parse("10.9.8.7"));
            req.CertificateExtensions.Add(b.Build());
        }
        return req.CreateSelfSigned(from, to);
    }

    static void NameMismatch()
    {
        // End to end: a real TLS handshake with SslVerify=full. The pinned
        // certificate is current and names only db.example.test; the driver
        // checks 127.0.0.1.
        using (var f = new Tls180.TlsNps(Tls180.Mode.Ecdhe, san: "db.example.test"))
        {
            string pem = Path.Combine(Path.GetTempPath(), $"sw1043-{Guid.NewGuid():N}.pem");
            File.WriteAllText(pem, f.Certificate.ExportCertificatePem());
            try
            {
                string e = Tls180.Open(f, $";SslVerify=full;SslRootCert={pem}");
                T.Check(e.Contains("DNS:db.example.test") && e.Contains("\"127.0.0.1\""), $"#1043 full verify names the certificate names and the checked host: {e}");
                T.Check(!e.Contains("long expired") && !e.Contains("no subjectAltName"), $"#1043 full verify gives no stock-certificate hint for a current SAN certificate: {e}");
            }
            finally { File.Delete(pem); }
        }

        var now = DateTimeOffset.UtcNow;
        // A current certificate with a subjectAltName, used with another name.
        using (var good = Cert("db.example.test", "db.example.test", now.AddDays(-1), now.AddYears(1)))
        {
            string m = WireProtocol.CertRejectDetail("other.example.test", "full", good, SslPolicyErrors.RemoteCertificateNameMismatch);
            T.Check(m.Contains("other.example.test"), $"#1043 the error names the checked host: {m}");
            T.Check(m.Contains("DNS:db.example.test") && m.Contains("IP:10.9.8.7"), $"#1043 the error names the certificate names: {m}");
            T.Check(!m.Contains("no subjectAltName") && !m.Contains("expired"), $"#1043 no stock-certificate hint for a current certificate with a subjectAltName: {m}");
        }
        // A stock-like certificate: no subjectAltName and expired. The hint applies.
        using (var stock = Cert("NTZA", null, now.AddYears(-12), now.AddYears(-2)))
        {
            string m = WireProtocol.CertRejectDetail("nps.example.test", "full", stock, SslPolicyErrors.RemoteCertificateNameMismatch);
            T.Check(m.Contains("no subjectAltName") && m.Contains("CN=NTZA") && m.Contains("nps.example.test"), $"#1043 a certificate with no subjectAltName gets the hint: {m}");
            T.Check(m.Contains("expired"), $"#1043 an expired certificate is called expired: {m}");
        }
        // A chain failure is not called a name mismatch.
        using (var good = Cert("db.example.test", "db.example.test", now.AddDays(-1), now.AddYears(1)))
        {
            string m = WireProtocol.CertRejectDetail("db.example.test", "ca", good, SslPolicyErrors.RemoteCertificateChainErrors);
            T.Check(!m.Contains("does not match"), $"#1043 a chain failure is not a name mismatch: {m}");
        }
    }
}
