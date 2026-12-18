// Offline regression test for the certificate-pinning bypass found in the
// 2026-09 security review: the old logic skipped UntrustedRoot whenever a pin
// was configured, so ANY attacker self-signed certificate passed SslVerify=ca
// against a pinned appliance certificate. No network, no appliance: builds
// real X509Chains from generated certificates and drives the internal
// decision (WireProtocol.ChainAcceptable) directly.
using System;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using SmartAssociates.SmartWire.Protocol;
// The CI loop reads this line to prove which runtime ran the test (SW_TEST_TFM).
Console.WriteLine("runtime: " + System.Runtime.InteropServices.RuntimeInformation.FrameworkDescription);

static X509Certificate2 SelfSigned(string cn)
{
    using var key = RSA.Create(2048);
    var req = new CertificateRequest($"CN={cn}", key,
        HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
    return req.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1),
                                DateTimeOffset.UtcNow.AddYears(1));
}

int failures = 0;
void Check(bool cond, string what)
{
    Console.WriteLine((cond ? "ok   " : "FAIL ") + what);
    if (!cond) failures++;
}

// The victim's pinned appliance certificate, and an attacker's own cert.
using var pinned = SelfSigned("dashDB");        // stock-appliance-shaped
using var attacker = SelfSigned("dashDB");      // same CN — CN is not the pin

X509Chain BuildChain(X509Certificate2 leaf, X509Certificate2 pin)
{
    var chain = new X509Chain();
    chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
    chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
    chain.ChainPolicy.CustomTrustStore.Add(pin);
    chain.Build(leaf);
    return chain;
}

// 1. The legitimate case: server presents exactly the pinned certificate.
using (var chain = BuildChain(pinned, pinned))
    Check(WireProtocol.ChainAcceptable(chain, pinned),
          "pinned certificate itself is ACCEPTED");

// 2. THE BYPASS: attacker self-signed cert against the victim's pin. The old
//    code returned true here (UntrustedRoot skipped unconditionally).
using (var chain = BuildChain(attacker, pinned))
    Check(!WireProtocol.ChainAcceptable(chain, pinned),
          "attacker self-signed certificate is REJECTED against the pin");

// 3. No pin configured: an untrusted self-signed certificate must fail.
using (var chain = new X509Chain())
{
    chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
    chain.Build(attacker);
    Check(!WireProtocol.ChainAcceptable(chain, null),
          "self-signed certificate is REJECTED with no pin configured");
}

// 4. A chain issued BY the pinned certificate is accepted (anchor pinning).
using (var caKey = RSA.Create(2048))
{
    var caReq = new CertificateRequest("CN=NTZA", caKey,
        HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
    caReq.CertificateExtensions.Add(new X509BasicConstraintsExtension(true, false, 0, true));
    using var ca = caReq.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1),
                                          DateTimeOffset.UtcNow.AddYears(2));
    using var leafKey = RSA.Create(2048);
    var leafReq = new CertificateRequest("CN=PSPL", leafKey,
        HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
    using var leaf = leafReq.Create(ca, DateTimeOffset.UtcNow.AddDays(-1),
                                    DateTimeOffset.UtcNow.AddYears(1),
                                    Guid.NewGuid().ToByteArray());
    using (var chain = BuildChain(new X509Certificate2(leaf), ca))
        Check(WireProtocol.ChainAcceptable(chain, ca),
              "leaf issued by the pinned anchor is ACCEPTED");
    // 5. ...but the same leaf against a DIFFERENT pin is rejected.
    using (var chain = BuildChain(new X509Certificate2(leaf), pinned))
        Check(!WireProtocol.ChainAcceptable(chain, pinned),
              "leaf issued by an unrelated CA is REJECTED against the pin");
}

Console.WriteLine(failures == 0 ? "ALL OK" : $"{failures} FAILURES");
return failures == 0 ? 0 : 1;
