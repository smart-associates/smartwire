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

if (failures > 0)
{
    Console.Error.WriteLine($"{failures} check(s) failed");
    Environment.Exit(1);
}
Console.WriteLine("ALL OK");
