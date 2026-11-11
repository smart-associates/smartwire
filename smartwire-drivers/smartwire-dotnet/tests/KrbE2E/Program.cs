// Kerberos E2E: ambient ticket cache (kinit'd), no password, against the
// Kerberos-enabled test appliance. Also records which auth code the server
// actually offers this driver (2 vs 7) — a key finding for the rollout.
using SmartAssociates.SmartWire;

// Kerberos needs a hostname (never an IP) for SPN resolution, so this uses a
// separate env var from the generic appliance host list; no lab FQDN is
// baked in — fail loudly instead of defaulting to one.
string? host = args.Length > 0 ? args[0] : Environment.GetEnvironmentVariable("SMARTWIRE_TEST_KRB_HOST");
if (string.IsNullOrEmpty(host))
{
    Console.Error.WriteLine("set SMARTWIRE_TEST_KRB_HOST to the Kerberos-enabled appliance FQDN");
    Environment.Exit(2);
}
string krbUser = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_KRB_USER") ?? "TEST";
using var conn = new SmartWireConnection($"Host={host};Port=5480;Database=SYSTEM;Username={krbUser};Kerberos=true");  // #107: strict, the server must prove its identity
conn.Open();
using var cmd = conn.CreateCommand();
cmd.CommandText = "SELECT CURRENT_USER";
using var r = cmd.ExecuteReader();
r.Read();
Console.WriteLine("auth_code_offered=" + conn.LastKerberosAuthCode);
Console.WriteLine("CURRENT_USER=" + r.GetString(0));
