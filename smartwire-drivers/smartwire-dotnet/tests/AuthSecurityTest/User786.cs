using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;

// #786: NPS answers a user name that does not exist with authentication
// code 2, the same code as a Kerberos user. With a password and no Kerberos
// request, the driver said only "No Kerberos ticket found - run kinit". The
// text must also tell the caller to check the user name.
internal static class User786
{
    private static string Connect(FakeNps f, bool requireKrb)
    {
        var wp = new WireProtocol { RequireKerberos = requireKrb };
        try
        {
            wp.Connect("127.0.0.1", f.Port, "DB", "NOUSER786", "pw", 0);
            return "OK";
        }
        catch (Exception e) { return e.Message; }
    }

    public static void Run()
    {
        foreach (int code in new[] { 2, 7 })
        {
            using (var f = new FakeNps(code))
            {
                string m = Connect(f, requireKrb: false);
                T.Check(m.Contains("user name does not exist") && m.Contains("check the user name")
                        && m.Contains("connect with Kerberos") && m.Contains($"code {code}") && m.Contains("NOUSER786"),
                    $"#786 code {code}, password login: the text names the user name: {m}");
            }
            using (var f = new FakeNps(code))
            {
                // Kerberos=true: the caller asked for Kerberos; no user-name hint.
                string m = Connect(f, requireKrb: true);
                T.Check(m != "OK" && !m.Contains("check the user name"), $"#786 code {code}, Kerberos=true: no hint: {m}");
            }
        }
    }
}
