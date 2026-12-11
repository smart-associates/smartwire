// Live proof of the PR #1036 review fixes (#982, #1024) on each host of
// SMARTWIRE_TEST_HOSTS:
// 1. #1024: the session sends SET CLIENT_VERSION first; on NPS 11 the
//    JSON, JSONB and JSONPATH columns read as text; on NPS 7.2 login works.
// 2. Review S2: a procedure that runs EXECUTE IMMEDIATE 'CREATE TEMP TABLE'
//    and is called with CALL does not leak the temp table to the next
//    pooled borrower. SELECT proc() is the documented limit, and
//    MarkSessionDirty closes such a session.
// 3. Review S3: TLS (SecurityLevel=3 and 2) with the TLS 1.2 floor, and
//    SslVerify=ca/full against the certificate that the server sent (full
//    connects to the name in the certificate).
// Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and
// SMARTWIRE_TEST_DB (required). Makes only I1036_* objects and drops them.
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "";
if (db.Length == 0) { Console.WriteLine("set SMARTWIRE_TEST_DB"); return 2; }
int fails = 0, hostNo = 0;
Console.WriteLine($"client OS: {RuntimeInformation.OSDescription} ({RuntimeInformation.OSArchitecture}), .NET {Environment.Version}");
void Check(bool ok, string what) { if (!ok) fails++; Console.WriteLine($"host {hostNo}: {(ok ? "ok  " : "FAIL")} {what}"); }
void Info(string what) => Console.WriteLine($"host {hostNo}: info {what}");
static string Err(Action a) { try { a(); return "OK"; } catch (SmartWireException e) { return $"[{e.SqlState}] {e.Message.Split('\n')[0]}"; } catch (Exception e) { return $"{e.GetType().Name}: {e.Message.Split('\n')[0]}"; } }
static void Exec(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
static object? Scalar(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }
static object? Internal(object o, string name) =>
    o.GetType().GetProperty(name, BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance)?.GetValue(o)
    ?? o.GetType().GetField(name, BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance)?.GetValue(o);
static object Wire(SmartWireConnection c) => Internal(c, "Wire")!;

foreach (var host in hosts.Split(','))
{
    hostNo++;
    string cs = $"Host={host};Database={db};Username={user};Password={pass}";
    using var c = new SmartWireConnection(cs);
    c.Open();
    string ver = c.ServerVersion;
    bool nps11 = !ver.Contains("Release 7.");
    Console.WriteLine($"host {hostNo}: {ver}");
    void DropAll()
    {
        foreach (var sql in new[] { "DROP TABLE I1036_J", "DROP PROCEDURE I1036_P()" })
            try { Exec(c, sql); Console.WriteLine($"host {hostNo}: {sql}: dropped"); } catch (SmartWireException) { }
    }
    DropAll();
    try
    {
        // 1. #1024: the client version and the JSON types.
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SHOW CLIENT_VERSION";
            string e = Err(() => cmd.ExecuteNonQuery());
            string n = string.Join(" | ", cmd.Notices);
            Check(e == "OK" && n.Contains("12.0.5.0"), $"#1024 SHOW CLIENT_VERSION: {e}, notice [{n}]");
        }
        Check(Convert.ToInt32(Scalar(c, "SELECT 1")) == 1, "#1024 login and a query work");
        if (nps11)
        {
            var values = new (string Type, string Lit, string Want)[]
            {
                ("JSON", "'{\"a\":1}'", "{\"a\":1}"),
                ("JSONB", "'{\"a\":1}'", "{\"a\": 1}"),
                ("JSONPATH", "'$.a'", "$.\"a\""),
            };
            foreach (var (type, lit, want) in values)
            {
                Exec(c, $"CREATE TABLE I1036_J (ID INT, V {type}) DISTRIBUTE ON RANDOM");
                try
                {
                    Exec(c, $"INSERT INTO I1036_J VALUES (1, {lit})");
                    Exec(c, "INSERT INTO I1036_J VALUES (2, NULL)");
                    using var cmd = c.CreateCommand();
                    cmd.CommandText = "SELECT ID, V FROM I1036_J ORDER BY ID";
                    var got = new List<string>();
                    string typeName = "";
                    string e = Err(() =>
                    {
                        using var r = cmd.ExecuteReader();
                        typeName = r.GetDataTypeName(1);
                        while (r.Read()) got.Add(r.IsDBNull(1) ? "NULL" : r.GetString(1));
                    });
                    Check(e == "OK" && got.Count == 2 && got[0] == want && got[1] == "NULL",
                        $"#1024 {type} column reads: {e}, type {typeName}, values [{string.Join(", ", got)}]");
                    string cast = Err(() => Scalar(c, $"SELECT {lit}::{type}"));
                    Check(cast == "OK", $"#1024 SELECT {lit}::{type}: {cast}");
                }
                finally { Exec(c, "DROP TABLE I1036_J"); }
            }
        }
        else Info("#1024 NPS 7.2 has no JSON type; only the login is checked");

        // 2. Review S2: the pool and a procedure that makes a temp table.
        Exec(c, "CREATE OR REPLACE PROCEDURE I1036_P() RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC "
              + "BEGIN EXECUTE IMMEDIATE 'CREATE TEMP TABLE I1036_TMP (A INT)'; RETURN 1; END; END_PROC");
        string pcs = cs + ";Pooling=true;MaxPoolSize=2";
        long Sid(SmartWireConnection p) => Convert.ToInt64(Scalar(p, "SELECT CURRENT_SID"));
        string TmpRead(SmartWireConnection p) => Err(() => Scalar(p, "SELECT COUNT(*) FROM I1036_TMP"));
        foreach (var call in new[] { "CALL I1036_P()", "EXEC I1036_P()", "EXECUTE I1036_P()", "EXECUTE PROCEDURE I1036_P()" })
        {
            long sid1, sid2;
            using (var p1 = new SmartWireConnection(pcs))
            {
                p1.Open(); sid1 = Sid(p1);
                string e = Err(() => Exec(p1, call));
                string tmp = TmpRead(p1);
                p1.Close();
                Check(e == "OK" && tmp == "OK" && p1.LastPoolOutcome == "closed: a statement changed the session",
                    $"S2 '{call}' made the temp table ({e}, read {tmp}) and closes the session: {p1.LastPoolOutcome}");
            }
            using (var p2 = new SmartWireConnection(pcs))
            {
                p2.Open(); sid2 = Sid(p2);
                string tmp = TmpRead(p2);
                Check(sid2 != sid1 && tmp != "OK", $"S2 after '{call}' the next borrower has a new session ({sid1} -> {sid2}) and no temp table: {tmp}");
            }
        }
        // The documented limit: SELECT proc() is not seen; MarkSessionDirty closes it.
        {
            long sid1, sid2;
            using (var p1 = new SmartWireConnection(pcs))
            {
                p1.Open(); sid1 = Sid(p1);
                string e = Err(() => Scalar(p1, "SELECT I1036_P()"));
                p1.MarkSessionDirty();
                p1.Close();
                Check(e == "OK" && p1.LastPoolOutcome == "closed: a statement changed the session",
                    $"S2 SELECT I1036_P() + MarkSessionDirty closes the session: {e}, {p1.LastPoolOutcome}");
            }
            using (var p2 = new SmartWireConnection(pcs))
            {
                p2.Open(); sid2 = Sid(p2);
                Check(sid2 != sid1 && TmpRead(p2) != "OK", $"S2 after MarkSessionDirty the next borrower has a new session ({sid1} -> {sid2})");
            }
            using (var p3 = new SmartWireConnection(pcs))
            {
                p3.Open(); long s3 = Sid(p3);
                string e = Err(() => Scalar(p3, "SELECT I1036_P()"));
                p3.Close();
                using var p4 = new SmartWireConnection(pcs);
                p4.Open();
                Info($"S2 limit: SELECT I1036_P() without MarkSessionDirty: {e}, {p3.LastPoolOutcome}; next borrower sid {s3} -> {Sid(p4)}, temp table read: {TmpRead(p4)}");
                p4.MarkSessionDirty();
            }
            // SELECT ... INTO TEMP: does NPS accept it? (a SELECT that makes a session object)
            using (var p5 = new SmartWireConnection(pcs))
            {
                p5.Open();
                long s5 = Sid(p5);
                string e = Err(() => Exec(p5, "SELECT 1 AS A INTO TEMP TABLE I1036_X"));
                p5.Close();
                Check(e == "OK" && p5.LastPoolOutcome == "closed: a statement changed the session",
                    $"S2 SELECT INTO TEMP TABLE makes a temp table and closes the session: {e}, {p5.LastPoolOutcome}");
                using var p6 = new SmartWireConnection(pcs);
                p6.Open();
                string x = Err(() => Scalar(p6, "SELECT COUNT(*) FROM I1036_X"));
                Check(Sid(p6) != s5 && x != "OK", $"S2 after SELECT INTO TEMP the next borrower has no temp table: {x}");
            }
            SmartWireConnection.ClearAllPools();
        }

        // 3. Review S3: TLS with the TLS 1.2 floor.
        string? pem = null, certName = null;
        double certDays = 0;
        foreach (var lvl in new[] { 3, 2 })
        {
            using var t = new SmartWireConnection(cs + $";SecurityLevel={lvl}");
            string e = Err(t.Open);
            string proto = e == "OK" ? (string?)Internal(Wire(t), "TlsProtocol") ?? "none" : "-";
            string q = e == "OK" ? Convert.ToString(Scalar(t, "SELECT 1")) ?? "null" : "-";
            Check(e == "OK" && proto is "TLSv1.2" or "TLSv1.3" && q == "1", $"S3 TLS SecurityLevel={lvl}: {e}, {proto}, SELECT 1 -> {q}");
            if (e == "OK" && pem is null && Internal(Wire(t), "_s") is System.Net.Security.SslStream ssl && ssl.RemoteCertificate is { } rc)
            {
                using var x = new X509Certificate2(rc);
                pem = Path.Combine(Path.GetTempPath(), $"i1036_host{hostNo}.pem");
                File.WriteAllText(pem, x.ExportCertificatePem());
                certName = x.GetNameInfo(X509NameType.DnsName, false);
                certDays = (x.NotAfter - x.NotBefore).TotalDays;
                bool san = x.Extensions.Any(ext => ext.Oid?.Value == "2.5.29.17");
                Info($"S3 server certificate: self-signed {x.Subject == x.Issuer}, subjectAltName {san}, CN equals Host {certName == host}, valid {x.NotBefore:yyyy-MM-dd} to {x.NotAfter:yyyy-MM-dd}, cipher {ssl.NegotiatedCipherSuite}");
            }
        }
        if (pem is not null)
        {
            // full: the Host must be a name of the certificate. The lab
            // certificates hold the short name, the FQDN of another domain
            // and the IP address; the IP address works from every client.
            string fullHost = System.Net.Dns.GetHostAddresses(host).First(a => a.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork).ToString();
            foreach (var (mode, h) in new[] { ("ca", host), ("full", host), ("full", fullHost) })
            {
                using var t = new SmartWireConnection($"Host={h};Database={db};Username={user};Password={pass};SecurityLevel=3;SslVerify={mode};SslRootCert={pem}");
                string e = Err(t.Open);
                string proto = e == "OK" ? (string?)Internal(Wire(t), "TlsProtocol") ?? "none" : "-";
                string q = e == "OK" ? Convert.ToString(Scalar(t, "SELECT 1")) ?? "null" : "-";
                string label = h == host ? "Host as configured" : "Host = the IP address (in the certificate)";
                // macOS applies the Apple TLS server policy to the name check:
                // a certificate valid for more than 825 days fails it
                // ("security verify-cert -p ssl" gives CSSMERR_TP_CERT_SUSPENDED
                // for the lab certificates, valid 3650 days). The lab cannot
                // prove full on macOS then.
                if (mode == "full" && h != host && OperatingSystem.IsMacOS() && certDays > 825)
                    Info($"S3 SslVerify=full on macOS, {label}: the certificate is valid {certDays:0} days (> 825, Apple TLS policy), refusal expected: {e.Replace(h, "<host>")}");
                else if (mode == "full" && h == host) Info($"S3 SslVerify=full, {label} (name differs from the certificate, refusal expected): {e.Replace(host, "<host>")}");
                else Check(e == "OK" && q == "1", $"S3 SslVerify={mode}, {label}, server certificate pinned: {e.Replace(h, "<host>")}, {proto}, SELECT 1 -> {q}");
            }
            if (Environment.GetEnvironmentVariable("I1036_KEEP_PEM") is null) File.Delete(pem);
        }
    }
    finally { DropAll(); }
}
Console.WriteLine(fails == 0 ? "LiveFixes1036: all checks passed" : $"LiveFixes1036: {fails} failures");
return fails == 0 ? 0 : 1;
