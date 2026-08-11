// Live TLS: SecurityLevel 2 (prefer) and 3 (require) on both generations.
using SmartAssociates.SmartWire;

// Hosts come from the environment so no lab address is committed.
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" dotnet run
string hostsEnv = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS") ?? "";
if (string.IsNullOrEmpty(hostsEnv))
{
    Console.WriteLine("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances");
    return 2;
}
bool fail = false;
foreach (var host in hostsEnv.Split(','))
foreach (var lvl in new[] { 2, 3 })
{
    try
    {
        using var conn = new SmartWireConnection(
            $"Host={host};Database=DEVELOPMENT;Username=admin;Password=password;SecurityLevel={lvl}");
        conn.Open();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT 1";
        Console.WriteLine($"[{host}] SecurityLevel={lvl} -> SELECT 1 = {cmd.ExecuteScalar()}");
    }
    catch (Exception e) { Console.WriteLine($"[{host}] SecurityLevel={lvl} -> [FAIL] {e.Message}"); fail = true; }
}
return fail ? 1 : 0;
