using System.Net.Security;
using SmartAssociates.SmartWire.Protocol;

// (#754) Kerberos with an IP address as Host must name the host as the
// cause, not "No Kerberos ticket found". A name host keeps the old text.
internal static class Kerberos754
{
    public static void Run()
    {
        var g = NegotiateAuthenticationStatusCode.GenericFailure;
        string ip4 = KerberosAuth.TranslateStatusFailure(g, "192.0.2.10").Message;
        T.Check(ip4.Contains("is an IP address") && ip4.Contains("FQDN"), "#754 IPv4 host names the host" + ": " + ip4);
        T.Check(!ip4.Contains("No Kerberos ticket"), "#754 IPv4 host does not say no ticket" + ": " + ip4);
        string ip6 = KerberosAuth.TranslateStatusFailure(g, "[2001:db8::1]").Message;
        T.Check(ip6.Contains("is an IP address"), "#754 IPv6 host names the host" + ": " + ip6);
        string ex = KerberosAuth.TranslateFailure(new Exception("No credentials were supplied"), "192.0.2.10").Message;
        T.Check(ex.Contains("is an IP address"), "#754 exception path names the host" + ": " + ex);
        string name = KerberosAuth.TranslateStatusFailure(g, "nps.example.com").Message;
        T.Check(name.Contains("No Kerberos ticket found"), "#754 name host keeps the no-ticket text" + ": " + name);
        string exp = KerberosAuth.TranslateStatusFailure(NegotiateAuthenticationStatusCode.CredentialsExpired, "192.0.2.10").Message;
        T.Check(exp.Contains("expired"), "#754 expired ticket keeps its text" + ": " + exp);
    }
}
