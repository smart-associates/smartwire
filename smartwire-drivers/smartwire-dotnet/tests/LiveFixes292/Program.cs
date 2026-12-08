// Live proof of #292 (a failed local-file load keeps the session), #273 (a
// wrong database shows the server reason) and #257 (TCP keepalive set on the
// real socket), on the appliances in SMARTWIRE_TEST_HOSTS (comma-separated).
// Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
// SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_292_CASES (default
// "missing,refused,tx"; NPS 7.2 runs "missing" only, see issue #292).
// The test makes only the table DN292_T and drops it. Exit 0 = all passed.
using System.Net.Sockets;
using System.Reflection;
using SmartAssociates.SmartWire;

string? hosts = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_HOSTS");
if (string.IsNullOrEmpty(hosts)) { Console.WriteLine("set SMARTWIRE_TEST_HOSTS"); return 2; }
string user = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_USER") ?? "";
string pass = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_PASSWORD") ?? "";
string db = Environment.GetEnvironmentVariable("SMARTWIRE_TEST_DB") ?? "SWTEST";
var cases = (Environment.GetEnvironmentVariable("SMARTWIRE_TEST_292_CASES") ?? "missing,refused,tx").Split(',');
int fails = 0;
void Check(string host, string what, bool ok, string detail = "")
{
    if (!ok) fails++;
    Console.WriteLine($"{(ok ? "ok  " : "FAIL")} host {what}{(ok ? "" : "  [" + detail + "]")}");
}

foreach (var host in hosts.Split(','))
{
    string cs(string extra = "", string? database = null) =>
        $"Host={host};Database={database ?? db};Username={user};Password={pass};{extra}";
    string ErrOf(Action a) { try { a(); return ""; } catch (Exception e) { return e.Message; } }
    long Scalar(SmartWireConnection c, string sql)
    { using var cmd = c.CreateCommand(); cmd.CommandText = sql; return Convert.ToInt64(cmd.ExecuteScalar()); }
    void Exec(SmartWireConnection c, string sql)
    { using var cmd = c.CreateCommand(); cmd.CommandText = sql; cmd.ExecuteNonQuery(); }
    string load(string path) =>
        $"INSERT INTO DN292_T SELECT * FROM EXTERNAL '{path}' (a INTEGER) USING (REMOTESOURCE 'dotnet' DELIMITER '|' LOGDIR '/tmp')";

    // #273: a wrong database shows the server reason.
    string wrong = ErrOf(() => { using var c = new SmartWireConnection(cs(database: "DN292_NO_SUCH_DB")); c.Open(); });
    Check(host, "#273 wrong database shows the server reason", wrong.Contains("does not exist"), wrong);

    using var conn = new SmartWireConnection(cs());
    conn.Open();
    // #257: the options on the real socket.
    var tcp = (TcpClient)typeof(SmartAssociates.SmartWire.Protocol.WireProtocol)
        .GetField("_tcp", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(conn.Wire)!;
    var s = tcp.Client;
    Check(host, "#257 keepalive 60/15/4 on the live socket",
        (int)s.GetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive)! != 0
        && (int)s.GetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveTime)! == 60
        && (int)s.GetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveInterval)! == 15
        && (int)s.GetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveRetryCount)! == 4);

    try { Exec(conn, "DROP TABLE DN292_T"); } catch (Exception) { }
    Exec(conn, "CREATE TABLE DN292_T (a INTEGER)");
    try
    {
        if (cases.Contains("missing"))
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            string e = ErrOf(() => Exec(conn, load("/tmp/dn292_no_such_file.dat")));
            Check(host, "#292 missing file: local reason and server text",
                e.Contains("No such file or directory") && e.Contains("rolled back by client"), e);
            Check(host, $"#292 missing file: answer in {sw.Elapsed.TotalSeconds:0.0} s (< 10 s)", sw.Elapsed.TotalSeconds < 10);
            Check(host, "#292 missing file: the same session runs the next query", conn.State == System.Data.ConnectionState.Open && Scalar(conn, "SELECT 1") == 1);
            Check(host, "#292 missing file: no row stored", Scalar(conn, "SELECT COUNT(*) FROM DN292_T") == 0);
        }
        if (cases.Contains("refused"))
        {
            string allowed = Path.Combine(Path.GetTempPath(), "dn292_allowed");
            Directory.CreateDirectory(allowed);
            string outside = Path.Combine(Path.GetTempPath(), "dn292_outside.dat");
            File.WriteAllText(outside, "1\n2\n");
            try
            {
                using var c2 = new SmartWireConnection(cs($"LocalDataDir={allowed}"));
                c2.Open();
                string e = ErrOf(() => Exec(c2, load(outside)));
                Check(host, "#292 refused path: local reason and server text",
                    e.Contains("refused") && e.Contains("rolled back by client"), e);
                Check(host, "#292 refused path: the same session runs the next query", Scalar(c2, "SELECT 1") == 1);
                Check(host, "#292 refused path: no row stored", Scalar(c2, "SELECT COUNT(*) FROM DN292_T") == 0);
            }
            finally { File.Delete(outside); Directory.Delete(allowed, true); }
        }
        if (cases.Contains("tx"))
        {
            using var tx = conn.BeginTransaction();
            string e = ErrOf(() => Exec(conn, load("/tmp/dn292_no_such_file.dat")));
            Check(host, "#292 failed load in a transaction: error", e.Contains("No such file or directory"), e);
            string after = ErrOf(() => tx.Rollback());
            Check(host, "#292 failed load in a transaction: rollback works, session stays", Scalar(conn, "SELECT 1") == 1, after);
        }
    }
    finally { try { Exec(conn, "DROP TABLE DN292_T"); } catch (Exception) { } }
}
Console.WriteLine(fails == 0 ? "ALL OK" : $"{fails} check(s) failed");
return fails == 0 ? 0 : 1;
