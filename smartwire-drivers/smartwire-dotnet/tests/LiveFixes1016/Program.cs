// Live proof of #1043 and #1016 on each host of SMARTWIRE_TEST_HOSTS:
// 1. #1043: ExecuteNonQuery gives -1 when no statement has a count; a
//    count stays the count. SslVerify=full with a host name that the
//    certificate does not hold names the checked host and the names in the
//    certificate, and gives no stock-certificate hint for a certificate
//    with a subjectAltName.
// 2. #1016: the async methods with real async socket I/O: OpenAsync,
//    ExecuteScalarAsync, ExecuteNonQueryAsync, ExecuteReaderAsync,
//    ReadAsync, NextResultAsync, GetFieldValueAsync, IsDBNullAsync,
//    CloseAsync, DisposeAsync, BeginTransactionAsync, CommitAsync,
//    RollbackAsync, the batch, TLS and the pool. NPS 11 only: a token
//    cancel of a running statement (cancel and drain, the connection stays
//    usable, also in a transaction). No cancel test runs on NPS 7.2.
// Uses SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and
// SMARTWIRE_TEST_DB (required). Makes only I1016_* objects and drops them.
using System.Data;
using System.Data.Common;
using System.Diagnostics;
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
static async Task<string> ErrA(Func<Task> a) { try { await a(); return "OK"; } catch (SmartWireException e) { return $"[{e.SqlState}] {e.Message.Split('\n')[0]}"; } catch (Exception e) { return $"{e.GetType().Name}: {e.Message.Split('\n')[0]}"; } }
static int NonQuery(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteNonQuery(); }
static object? Scalar(SmartWireConnection c, string sql) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return cmd.ExecuteScalar(); }
static async Task<object?> ScalarA(SmartWireConnection c, string sql, CancellationToken ct = default) { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return await cmd.ExecuteScalarAsync(ct); }
static object? Internal(object o, string name) =>
    o.GetType().GetProperty(name, BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance)?.GetValue(o)
    ?? o.GetType().GetField(name, BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance)?.GetValue(o);

foreach (var host in hosts.Split(','))
{
    hostNo++;
    string cs = $"Host={host};Database={db};Username={user};Password={pass}";
    await using var c = new SmartWireConnection(cs);
    await c.OpenAsync();
    string ver = c.ServerVersion;
    bool nps11 = !ver.Contains("Release 7.");
    Console.WriteLine($"host {hostNo}: {ver}");
    void DropAll()
    {
        foreach (var t in new[] { "I1016_T", "I1016_C" })
            try { NonQuery(c, "DROP TABLE " + t); Console.WriteLine($"host {hostNo}: DROP TABLE {t}: dropped"); } catch (SmartWireException) { }
    }
    DropAll();
    try
    {
        // ---- 1. #1043 -------------------------------------------------------
        Check(NonQuery(c, "SELECT 1") == -1, "#1043 ExecuteNonQuery of a SELECT gives -1");
        Check(NonQuery(c, "CREATE TABLE I1016_T (ID INT, V VARCHAR(20)) DISTRIBUTE ON RANDOM") == -1, "#1043 ExecuteNonQuery of a CREATE TABLE gives -1");
        Check(NonQuery(c, "INSERT INTO I1016_T SELECT 1,'a' UNION ALL SELECT 2,NULL UNION ALL SELECT 3,'c'") == 3, "#1043 ExecuteNonQuery of an INSERT of 3 rows gives 3");
        Check(NonQuery(c, "UPDATE I1016_T SET V = 'x' WHERE ID = 99") == 0, "#1043 an UPDATE of no row gives 0, not -1");
        using (var cmd = c.CreateCommand()) { cmd.CommandText = "SELECT 2"; Check(await cmd.ExecuteNonQueryAsync() == -1, "#1043 ExecuteNonQueryAsync of a SELECT gives -1"); }

        string? pem = null; bool san = false; bool expired = false;
        await using (var t = new SmartWireConnection(cs + ";SecurityLevel=3"))
        {
            string e = await ErrA(() => t.OpenAsync());
            if (e == "OK" && Internal(Internal(t, "Wire")!, "_s") is System.Net.Security.SslStream ssl && ssl.RemoteCertificate is { } rc)
            {
                using var x = new X509Certificate2(rc);
                pem = Path.Combine(Path.GetTempPath(), $"i1016_host{hostNo}.pem");
                File.WriteAllText(pem, x.ExportCertificatePem());
                san = x.Extensions.Any(ext => ext.Oid?.Value == "2.5.29.17");
                expired = x.NotAfter < DateTime.Now;
                // #1016: TLS under async: a reader over the TLS session.
                using var cmd = t.CreateCommand();
                cmd.CommandText = "SELECT ID FROM I1016_T ORDER BY ID";
                var ids = new List<int>();
                await using (var r = await cmd.ExecuteReaderAsync()) while (await r.ReadAsync()) ids.Add(await r.GetFieldValueAsync<int>(0));
                Check(string.Join(",", ids) == "1,2,3", $"#1016 TLS ({Internal(Internal(t, "Wire")!, "TlsProtocol")}): ExecuteReaderAsync and ReadAsync over TLS: {string.Join(",", ids)}");
            }
            else Check(false, $"TLS session for the certificate: {e.Replace(host, "<host>")}");
        }
        if (pem is not null)
        {
            await using var t = new SmartWireConnection(cs + $";SecurityLevel=3;SslVerify=full;SslRootCert={pem}");
            string e = await ErrA(() => t.OpenAsync());
            bool namesHost = e.Contains($"\"{host}\"");
            bool namesCert = e.Contains("DNS:") || e.Contains("IP:");
            bool stockHint = e.Contains("no subjectAltName") || e.Contains("long expired");
            Info($"#1043 certificate: subjectAltName {san}, expired {expired}");
            Check(namesHost && (namesCert || !san) && (san ? !stockHint : true) && (!expired || e.Contains("expired")),
                $"#1043 SslVerify=full, Host not in the certificate: the error names the checked host {namesHost}, the certificate names {namesCert}, stock hint {stockHint}");
            Info("#1043 error text (names redacted): " + System.Text.RegularExpressions.Regex.Replace(e.Replace(host, "<host>"), @"(DNS|IP):[^,)\s]+", "$1:<name>"));
            File.Delete(pem);
        }

        // ---- 2. #1016 -------------------------------------------------------
        Check(Convert.ToInt32(await ScalarA(c, "SELECT 42")) == 42, "#1016 ExecuteScalarAsync");
        using (var cmd = c.CreateCommand())
        {
            cmd.CommandText = "SELECT ID, V FROM I1016_T ORDER BY ID; SELECT COUNT(*) FROM I1016_T";
            var log = new List<string>();
            await using (var r = await cmd.ExecuteReaderAsync())
            {
                while (await r.ReadAsync())
                    log.Add(await r.IsDBNullAsync(1) ? $"{r.GetInt32(0)}:null" : $"{r.GetInt32(0)}:{await r.GetFieldValueAsync<string>(1)}");
                log.Add("next=" + await r.NextResultAsync());
                while (await r.ReadAsync()) log.Add("count=" + r.GetInt64(0));
                log.Add("next=" + await r.NextResultAsync());
            }
            Check(string.Join(",", log) == "1:a,2:null,3:c,next=True,count=3,next=False", $"#1016 ReadAsync, IsDBNullAsync, GetFieldValueAsync, NextResultAsync: {string.Join(",", log)}");
            cmd.CommandText = "SELECT ID FROM I1016_T";
            var r2 = await cmd.ExecuteReaderAsync();
            await r2.ReadAsync();
            await r2.CloseAsync();
            Check(r2.IsClosed && Convert.ToInt32(await ScalarA(c, "SELECT 5")) == 5, "#1016 CloseAsync after one row; the connection works");
        }
        var tx = await c.BeginTransactionAsync();
        using (var cmd = c.CreateCommand()) { cmd.CommandText = "INSERT INTO I1016_T VALUES (4,'d')"; await cmd.ExecuteNonQueryAsync(); }
        await tx.RollbackAsync();
        Check(Convert.ToInt64(Scalar(c, "SELECT COUNT(*) FROM I1016_T")) == 3 && !c.InTransaction, "#1016 BeginTransactionAsync and RollbackAsync roll back");
        tx = await c.BeginTransactionAsync();
        using (var cmd = c.CreateCommand()) { cmd.CommandText = "INSERT INTO I1016_T VALUES (4,'d')"; await cmd.ExecuteNonQueryAsync(); }
        await tx.CommitAsync();
        Check(Convert.ToInt64(Scalar(c, "SELECT COUNT(*) FROM I1016_T")) == 4 && !c.InTransaction, "#1016 CommitAsync commits");
        tx = await c.BeginTransactionAsync();
        using (var cmd = c.CreateCommand()) { cmd.CommandText = "INSERT INTO I1016_T VALUES (5,'e')"; await cmd.ExecuteNonQueryAsync(); }
        await tx.DisposeAsync();
        Check(Convert.ToInt64(Scalar(c, "SELECT COUNT(*) FROM I1016_T")) == 4 && !c.InTransaction, "#1016 DisposeAsync of an open transaction rolls back");
        using (var b = c.CreateBatch())
        {
            b.BatchCommands.Add(new SmartWireBatchCommand("INSERT INTO I1016_T VALUES (6,'f')"));
            b.BatchCommands.Add(new SmartWireBatchCommand("INSERT INTO I1016_T VALUES (7,'g')"));
            Check(await b.ExecuteNonQueryAsync() == 2, "#1016 batch ExecuteNonQueryAsync gives 2");
        }
        // The pool under async: the second OpenAsync gets the same session.
        string pcs = cs + ";Pooling=true;MaxPoolSize=2";
        object? s1, s2;
        await using (var p1 = new SmartWireConnection(pcs)) { await p1.OpenAsync(); s1 = Internal(p1, "Wire"); Check(Convert.ToInt32(await ScalarA(p1, "SELECT 1")) == 1, "#1016 pooled OpenAsync and ExecuteScalarAsync"); await p1.CloseAsync(); }
        await using (var p2 = new SmartWireConnection(pcs)) { await p2.OpenAsync(); s2 = Internal(p2, "Wire"); Check(Convert.ToInt32(await ScalarA(p2, "SELECT 2")) == 2, "#1016 pooled second OpenAsync works"); }
        Check(ReferenceEquals(s1, s2), "#1016 the pool lends the same session to the second async open");
        SmartWireConnection.ClearAllPools();
        // OpenAsync with a cancelled token opens nothing.
        await using (var x = new SmartWireConnection(cs))
        {
            string e = await ErrA(() => x.OpenAsync(new CancellationToken(true)));
            Check(e.StartsWith("OperationCanceledException") || e.StartsWith("TaskCanceledException"), $"#1016 OpenAsync with a cancelled token: {e}");
        }
        // Kerberos login through OpenAsync (the GSS exchange runs inside the
        // async login). Set SMARTWIRE_TEST_KRB_USER and KRB5CCNAME to run it.
        if (Environment.GetEnvironmentVariable("SMARTWIRE_TEST_KRB_USER") is { Length: > 0 } ku)
        {
            await using var k = new SmartWireConnection($"Host={host};Database={db};Username={ku};Kerberos=true");
            string e = await ErrA(() => k.OpenAsync());
            string q = e == "OK" ? Convert.ToString(await ScalarA(k, "SELECT CURRENT_USER")) ?? "null" : "-";
            Check(e == "OK" && q.Length > 0, $"#1016 Kerberos OpenAsync: {e}, auth code {k.LastKerberosAuthCode}, CURRENT_USER is set {q.Length > 0}");
        }
        else Info("Kerberos OpenAsync: skipped (SMARTWIRE_TEST_KRB_USER not set)");
        // Concurrent async statements on 8 connections.
        var conns = new List<SmartWireConnection>();
        for (int i = 0; i < 8; i++) { var x = new SmartWireConnection(cs); await x.OpenAsync(); conns.Add(x); }
        var all = await Task.WhenAll(conns.Select((x, i) => ScalarA(x, $"SELECT {i} + COUNT(*) FROM I1016_T")));
        Check(all.Select(Convert.ToInt64).SequenceEqual(Enumerable.Range(0, 8).Select(i => (long)i + 6)), $"#1016 8 concurrent async statements: {string.Join(",", all)}");
        foreach (var x in conns) await x.DisposeAsync();

        if (nps11)
        {
            // Token cancel of a running statement (NPS 11 only). A 2-row
            // table in a 30-way cross join runs for minutes; the token
            // fires after 1.5 s, the driver sends the cancel and reads on
            // to 'Z', and the connection stays usable.
            NonQuery(c, "CREATE TABLE I1016_C (K INT) DISTRIBUTE ON RANDOM");
            NonQuery(c, "INSERT INTO I1016_C SELECT 1 UNION ALL SELECT 2");
            string slow = "SELECT COUNT(*) FROM " + string.Join(" CROSS JOIN ", Enumerable.Range(1, 30).Select(i => "I1016_C AS x" + i));
            foreach (bool inTx in new[] { false, true })
            {
                DbTransaction? ctx = inTx ? await c.BeginTransactionAsync() : null;
                using var cts = new CancellationTokenSource(1500);
                var sw = Stopwatch.StartNew();
                string how = await ErrA(() => ScalarA(c, slow, cts.Token));
                long ms = sw.ElapsedMilliseconds;
                Check(how.StartsWith("OperationCanceledException") || how.StartsWith("TaskCanceledException"), $"#1016 token cancel{(inTx ? " in a transaction" : "")}: {how} after {ms} ms");
                Check(ms < 12000, $"#1016 token cancel ends within the drain bound ({ms} ms)");
                if (ctx is not null)
                {
                    string rb = await ErrA(() => ctx.RollbackAsync());
                    Check(rb == "OK" && !c.InTransaction, $"#1016 RollbackAsync after the cancel: {rb}");
                }
                Check(c.State == ConnectionState.Open && Convert.ToInt32(await ScalarA(c, "SELECT 43")) == 43, "#1016 the connection stays usable after the token cancel");
            }
            // A reader: the token of ExecuteReaderAsync covers the wait for the first result set.
            using (var cts = new CancellationTokenSource(1500))
            using (var cmd = c.CreateCommand())
            {
                cmd.CommandText = slow;
                string how = await ErrA(async () => { await using var r = await cmd.ExecuteReaderAsync(cts.Token); });
                Check(how.StartsWith("OperationCanceledException") || how.StartsWith("TaskCanceledException"), $"#1016 ExecuteReaderAsync token cancel: {how}");
                Check(Convert.ToInt32(await ScalarA(c, "SELECT 44")) == 44, "#1016 the connection stays usable after the reader cancel");
            }
        }
        else Info("NPS 7.2: no cancel test (brief rule 11, issue #1045)");
    }
    finally { DropAll(); }
}
Console.WriteLine(fails == 0 ? "LiveFixes1016: all checks passed" : $"LiveFixes1016: {fails} failures");
return fails == 0 ? 0 : 1;
