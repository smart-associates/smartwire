// Regression test for the "auth error swallowed to a frame letter" defect:
// every "unexpected frame" check in WireProtocol's handshake/auth path used
// to print only the wire frame letter (e.g. "GSS auth: expected 'R'
// continuation, got 0x45") and threw away the server's ErrorResponse body.
// Live case: an appliance refusing GSS auth for a user pinned to AUTH LOCAL
// said exactly why, and the driver discarded it, costing four rounds of
// guessing before the real cause was found by hand.
//
// Drives the real Connect() handshake against a loopback TcpListener that
// plays a minimal fake server: version-negotiation 'N', then an
// ErrorResponse ('E' + length-prefixed body) at the send_database step
// (ExpectN) instead of the expected 'N' ack. No appliance required.
//
// Follows this project's existing plain-Program.cs E2E test convention
// (LiveE2E/KrbE2E/TlsE2E) rather than pulling in a test framework.

using System.Net;
using System.Net.Sockets;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
// The CI loop reads this line to prove which runtime ran the test (SW_TEST_TFM).
Console.WriteLine("runtime: " + System.Runtime.InteropServices.RuntimeInformation.FrameworkDescription);

int failures = 0;

void Check(bool cond, string msg)
{
    if (!cond)
    {
        failures++;
        Console.Error.WriteLine($"FAILED: {msg}");
    }
}

byte[] I32(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };

void RunFakeServer(TcpListener listener, string serverMsg, System.Threading.ManualResetEventSlim done)
{
    using var client = listener.AcceptSocket();
    using var ns = new NetworkStream(client);
    // 1. version negotiation: any HSV2_CLIENT_BEGIN from the client gets 'N'.
    ns.WriteByte((byte)'N');
    // 2. send_database's ExpectN: instead of 'N', send an ErrorResponse —
    //    this is the exact condition that used to collapse to "got 0x45".
    ns.WriteByte((byte)'E');
    var body = Encoding.UTF8.GetBytes(serverMsg);
    ns.Write(I32(body.Length));
    ns.Write(body);
    ns.Flush();
    // Keep the socket open until the client (main thread) has finished
    // reading and thrown — disposing early races the client's read and
    // manifests as an unrelated "Broken pipe" on ITS prior write, not the
    // condition this test is trying to exercise.
    done.Wait(System.TimeSpan.FromSeconds(5));
}

// ---- Test 1: ExpectN surfaces the server's own wording -------------------
{
    string serverMsg = "authentication method 'GSSAPI' not permitted for user; " +
                        "account is pinned to AUTH LOCAL";
    var listener = new TcpListener(IPAddress.Loopback, 0);
    listener.Start();
    int port = ((IPEndPoint)listener.LocalEndpoint).Port;
    var done = new System.Threading.ManualResetEventSlim(false);
    var serverTask = System.Threading.Tasks.Task.Run(() => RunFakeServer(listener, serverMsg, done));

    var wp = new WireProtocol();
    try
    {
        wp.Connect("127.0.0.1", port, "SYSTEM", "test", "test");
        Check(false, "Connect should have thrown on the send_database ErrorResponse");
    }
    catch (SmartWireException e)
    {
        Check(e.Message.Contains("AUTH LOCAL"), $"message must contain the server's own wording: {e.Message}");
        Check(e.Message.Contains("authentication failed"), $"message must say authentication failed: {e.Message}");
        Check(e.Message.Contains("'E'"), $"frame letter kept as secondary context: {e.Message}");
        Console.WriteLine($"ok test1_expectn_surfaces_server_message: {e.Message}");
    }
    finally
    {
        done.Set();
        listener.Stop();
        serverTask.Wait();
    }
}

// ---- Test 2: a genuinely different unexpected byte still reports the
//      frame letter (this fix must not swallow that case). -----------------
{
    var listener = new TcpListener(IPAddress.Loopback, 0);
    listener.Start();
    int port = ((IPEndPoint)listener.LocalEndpoint).Port;
    var done = new System.Threading.ManualResetEventSlim(false);
    var serverTask = System.Threading.Tasks.Task.Run(() =>
    {
        using var client = listener.AcceptSocket();
        using var ns = new NetworkStream(client);
        ns.WriteByte((byte)'N');   // version negotiation ok
        ns.WriteByte((byte)'Z');  // send_database: neither 'N' nor 'E'
        ns.Flush();
        done.Wait(System.TimeSpan.FromSeconds(5));
    });

    var wp = new WireProtocol();
    try
    {
        wp.Connect("127.0.0.1", port, "SYSTEM", "test", "test");
        Check(false, "Connect should have thrown on the unexpected 'Z' byte");
    }
    catch (SmartWireException e)
    {
        Check(e.Message.Contains("expected 'N'"), $"non-error frame must keep the old frame-letter report: {e.Message}");
        Console.WriteLine($"ok test2_non_error_frame_falls_back_to_letter_report: {e.Message}");
    }
    finally
    {
        done.Set();
        listener.Stop();
        serverTask.Wait();
    }
}

// ---- Test 3 (#29): a client-side load of a file that does not exist must
//      answer the server with the fixed 12-byte EXTAB_SOCK_ERROR frame (not
//      DONE, not silence), report the file error with the server text, and keep
//      the connection (#292). The fake server sends the 'l' message, reads
//      the frame the driver writes, then answers 'x', 'E' and 'Z' as NPS does. Connect() is bypassed: _tcp and _s are set by
//      reflection, so the real Query/ExtLoadFile code reads real socket bytes.
{
    string missing = $"/tmp/sw29_missing_{Environment.ProcessId}.dat";
    var listener = new TcpListener(IPAddress.Loopback, 0);
    listener.Start();
    int port = ((IPEndPoint)listener.LocalEndpoint).Port;
    var got = new List<byte>();
    var serverTask = System.Threading.Tasks.Task.Run(() =>
    {
        using var client = listener.AcceptSocket();
        using var ns = new NetworkStream(client);
        byte[] ReadExact(int n)
        {
            var b = new byte[n];
            for (int o = 0; o < n;) { int r = ns.Read(b, o, n - o); if (r <= 0) throw new IOException("eof"); o += r; }
            return b;
        }
        ReadExact(5);                                  // 'P' + marker
        while (ReadExact(1)[0] != 0) { }               // query text, NUL
        ns.Write(new byte[] { (byte)'l', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 });
        ns.Write(Encoding.UTF8.GetBytes(missing + "\0"));
        ns.Write(new byte[] { 0, 0, 0, 1 });           // host version
        ns.Flush();
        ReadExact(4);                                  // client version
        ns.Write(new byte[] { 0, 0, 0, 1, 0, 1, 0, 0 }); // format, block size 65536
        ns.Flush();
        got.AddRange(ReadExact(12));                   // exactly 12 bytes, as NPS reads
        ns.Write(new byte[] { (byte)'x', 0, 0, 0, 0, 0, 0, 0, 0 });
        var eb = Encoding.UTF8.GetBytes("ERROR:  Transaction rolled back by client\n\0");
        ns.Write(new byte[] { (byte)'E', 0, 0, 0, 0, 0, 0, 0, (byte)eb.Length }); ns.Write(eb);
        ns.Write(new byte[] { (byte)'Z', 0, 0, 0, 0, 0, 0, 0, 0 });
        ns.Flush();
        // The session goes on: the next statement is answered.
        int q = ReadExact(1)[0]; ReadExact(4); while (ReadExact(1)[0] != 0) { }
        ns.Write(new byte[] { (byte)'Z', 0, 0, 0, 0, 0, 0, 0, 0 });
        ns.Flush();
    });

    var tcp = new TcpClient();
    tcp.Connect("127.0.0.1", port);
    var wp = new WireProtocol();
    var t = typeof(WireProtocol);
    var flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance;
    t.GetField("_tcp", flags)!.SetValue(wp, tcp);
    t.GetField("_s", flags)!.SetValue(wp, tcp.GetStream());
    Check(wp.IsOpen, "test3: connection starts open");
    try
    {
        wp.Query($"SELECT 1 FROM EXTERNAL '{missing}'");
        Check(false, "test3: Query must throw the file error");
    }
    catch (SmartWireException e)
    {
        Check(e.Message.Contains("No such file or directory"), $"test3: error must carry the OS error text: {e.Message}");
        Check(e.Message.Contains(missing), $"test3: error must name the file: {e.Message}");
        Check(e.Message.Contains("Transaction rolled back by client"), $"test3: error must carry the server text: {e.Message}");
        Console.WriteLine($"ok test3_load_error: {e.Message}");
    }
    var f = got.ToArray();
    Check(f.SequenceEqual(new byte[] { 0, 0, 0, 2, 0, 2, (byte)'E', (byte)'R', 0, 2, (byte)'O', (byte)'R' }),
        $"test3: the frame is exactly 000000020002455200024f52: {Convert.ToHexString(f)}");
    Check(wp.IsOpen, "test3: the connection stays open");
    try
    {
        wp.Query("SELECT 1");
        Console.WriteLine("ok test3_next_call: the next query runs on the same session");
    }
    catch (SmartWireException e)
    {
        Check(false, $"test3: the next query must run: {e.Message}");
    }
    serverTask.Wait();
    listener.Stop();
}

if (failures > 0)
{
    Console.Error.WriteLine($"{failures} check(s) failed");
    Environment.Exit(1);
}
Console.WriteLine("ALL OK");
