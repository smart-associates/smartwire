using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// (#119) A password auth code with no password is a clear error, never a
// silent empty password or a null exception, and nothing is sent after the
// server's request.
internal static class Password119
{
    public static void Run()
    {
        foreach (var code in new[] { 3, 5, 6 })
        {
            using var f = new FakeNps(code, capture: true);
            var wp = new WireProtocol();
            string msg;
            try { wp.Connect("127.0.0.1", f.Port, "DB", "alice", null, 0); msg = ""; }
            catch (Exception e) { msg = e.Message; }
            T.Check(msg.Contains("requires a password for user alice") && msg.Contains($"auth code {code}"),
                $"#119 code {code} with no password gives a clear error: {msg}");
            T.Check(f.Captured().Length == 0, $"#119 code {code}: nothing is sent after the request");
        }
    }
}
