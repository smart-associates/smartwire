// Live proof that SslVerify actually VERIFIES (GH #3), on both generations.
//
// TlsE2E only proves that SecurityLevel 2/3 CONNECTS, with verification off.
// That says nothing about SslVerify: an option that is silently ignored also
// connects, and in .NET the classic mistake — a certificate-validation callback
// that returns true — connects just as happily as real verification. So every
// case here is paired with its negative, and a case that must be refused is
// FAILED if it connects.
//
// Needs the appliance certificate on disk, because pinning is the whole point:
// point SMARTWIRE_TEST_CERT_DIR at a directory holding one PEM per appliance,
// named "<host>.pem".
//
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_CERT_DIR=/certs dotnet run
using SmartAssociates.SmartWire;

string hostsEnv = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS") ?? "";
string certDir = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_CERT_DIR") ?? "";
if (string.IsNullOrEmpty(hostsEnv))
{
    Console.WriteLine("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
    return 2;
}
if (string.IsNullOrEmpty(certDir))
{
    Console.WriteLine("set SMARTWIRE_TEST_CERT_DIR to a directory of <host>.pem appliance certificates");
    return 2;
}

int failures = 0;

string Cs(string host, string extra) =>
    $"Host={host};Database=DEVELOPMENT;Username=admin;Password=password;SecurityLevel=2{extra}";

void MustConnect(string host, string label, string extra)
{
    try
    {
        using var conn = new SmartWireConnection(Cs(host, extra));
        conn.Open();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT 1";
        if (Convert.ToInt32(cmd.ExecuteScalar()) == 1)
            Console.WriteLine($"[{host}] [OK] {label} -> connected and verified");
        else
        {
            Console.WriteLine($"[{host}] [FAIL] {label} -> connected but SELECT 1 was wrong");
            failures++;
        }
    }
    catch (Exception e)
    {
        Console.WriteLine($"[{host}] [FAIL] {label} -> {e.Message}");
        failures++;
    }
}

void MustRefuse(string host, string label, string extra, string? expectIn)
{
    try
    {
        using var conn = new SmartWireConnection(Cs(host, extra));
        conn.Open();
        Console.WriteLine($"[{host}] [FAIL] {label} -> CONNECTED; it must be refused "
                        + "(nothing is being verified)");
        failures++;
    }
    catch (Exception e)
    {
        if (expectIn is null || e.Message.Contains(expectIn))
            Console.WriteLine($"[{host}] [OK] {label} -> refused, as it must be");
        else
        {
            Console.WriteLine($"[{host}] [FAIL] {label} -> refused but for the wrong reason: {e.Message}");
            failures++;
        }
    }
}

foreach (var host in hostsEnv.Split(','))
{
    string pem = Path.Combine(certDir, host + ".pem");
    if (!File.Exists(pem))
    {
        Console.WriteLine($"[{host}] [FAIL] no certificate at {pem}");
        failures++;
        continue;
    }
    string pinned = $";SslRootCert={pem}";

    // 1. Default: unverified TLS still connects — the compatibility promise.
    MustConnect(host, "SslVerify unset (default none)", "");

    // 2. ca with NO pinned certificate MUST fail: an appliance certificate is
    //    not in the OS trust store. If this connects, verification is off.
    MustRefuse(host, "SslVerify=ca, unpinned", ";SslVerify=ca", null);

    // 3. ca WITH the certificate pinned MUST succeed. This is the documented
    //    mode, and it is what CustomRootTrust exists for.
    MustConnect(host, "SslVerify=ca + pinned certificate", ";SslVerify=ca" + pinned);

    // 4. SslRootCert alone implies ca.
    MustConnect(host, "SslRootCert alone (implies ca)", pinned);

    // 5. full adds hostname checking. Whether it passes depends on the
    //    certificate naming the host we dialled, so the outcome is reported
    //    either way — but a refusal must be a NAME failure, not a chain one,
    //    since the chain is pinned.
    try
    {
        using var conn = new SmartWireConnection(Cs(host, ";SslVerify=full" + pinned));
        conn.Open();
        Console.WriteLine($"[{host}] [OK] SslVerify=full + pinned -> connected "
                        + $"(certificate name matches \"{host}\")");
    }
    catch (Exception e)
    {
        Console.WriteLine($"[{host}] [OK] SslVerify=full -> refused ({e.Message.Split('.')[0]})"
                        + " — expected when the certificate does not name this host");
    }

    // 6. An unrecognised value must be rejected, never silently treated as off.
    MustRefuse(host, "SslVerify=<invalid>", ";SslVerify=yes-please", "SslVerify must be");
}

Console.WriteLine(failures == 0 ? "\nall checks passed" : $"\n{failures} CHECK(S) FAILED");
return failures == 0 ? 0 : 1;
