// Kerberos authentication for the AUTH_REQ_KRB5(2) / AUTH_REQ_GSS(7) codes
// the appliance can request (PROTOCOL.md §4). Built entirely on
// System.Net.Security.NegotiateAuthentication (.NET 7+) — the BCL's public,
// fully-managed wrapper over the platform's native GSSAPI (libgssapi_krb5 on
// Linux) / SSPI (Windows). This keeps the driver's "zero NuGet dependencies"
// property intact: no third-party Kerberos library, no raw P/Invoke here.
//
// Mirrors the JDBC driver's KerberosAuth.java structurally. The GSS (7)
// path sends NegotiateAuthentication's tokens as they are; the sendauth (2)
// path strips and re-wraps the public GSS framing (#107, see below).
using System.Net;
using System.Net.Security;

namespace SmartAssociates.SmartWire.Protocol;

internal static class KerberosAuth
{
    /// <summary>Optional caller-supplied unattended credential (keytab-equivalent
    /// on .NET: an explicit NetworkCredential, e.g. built from a principal +
    /// password extracted from a keytab by the caller, or a domain account).
    /// Left null to use the ambient credentials — the OS ticket cache on Linux,
    /// the logged-in user's LSA/SSPI credentials on Windows — which is the
    /// default, zero-configuration path this driver ships with.</summary>
    internal sealed class Options
    {
        public string? Username;
        public string? Password;
        public string? Domain;
        public bool HasExplicitCredential => !string.IsNullOrEmpty(Username);
    }

    /// <summary>What the GSS loop needs from a security context. The real one
    /// wraps NegotiateAuthentication (a sealed class); tests supply a fake.</summary>
    internal interface IGssContext
    {
        byte[]? GetOutgoingBlob(byte[]? incoming, out NegotiateAuthenticationStatusCode status);
        bool IsAuthenticated { get; }
        bool IsMutuallyAuthenticated { get; }
    }

    internal sealed class NegotiateContext : IGssContext
    {
        private readonly NegotiateAuthentication _n;
        public NegotiateContext(NegotiateAuthentication n) { _n = n; }
        public byte[]? GetOutgoingBlob(byte[]? incoming, out NegotiateAuthenticationStatusCode status)
            => _n.GetOutgoingBlob(incoming, out status);
        public bool IsAuthenticated => _n.IsAuthenticated;
        public bool IsMutuallyAuthenticated => _n.IsMutuallyAuthenticated;
    }

    /// <summary>
    /// Build the SPN the appliance expects: "netezza@&lt;fqdn&gt;" in GSS
    /// host-based-service form (NegotiateAuthentication/SSPI derive the
    /// service class + host from this one string; the realm is implied by
    /// the ambient/explicit credential, never asked of the caller — the
    /// brief's "never ask the user for it" rule).
    /// </summary>
    /// On Windows, SSPI takes the target as an SPN, "netezza/&lt;fqdn&gt;"; the
    /// "@" form is read as a user principal there and the request fails
    /// (#107, measured on Windows with the logged-on domain user).
    internal static string BuildSpn(string host) =>
        OperatingSystem.IsWindows() ? $"netezza/{host}" : $"netezza@{host}";

    /// <summary>
    /// Run one AUTH_REQ_GSS(7) exchange end to end against the wire. This is
    /// the path confirmed live by the JDBC work (auth code 7, not the
    /// PROTOCOL.md-documented legacy code 2 — see the class doc on
    /// WireProtocol.DoGssApiAuth for the empirical finding). `sendInitToken`
    /// and `readContinuation` are small delegates so this class stays free
    /// of any direct socket/framing knowledge (that lives in WireProtocol,
    /// matching how every other auth branch in this file is structured).
    /// </summary>
    internal static NegotiateAuthentication BeginGssApi(string host, Options opts)
    {
        var clientOptions = new NegotiateAuthenticationClientOptions
        {
            Package = "Kerberos", // force Kerberos, not SPNEGO/NTLM fallback — the appliance only speaks krb5
            TargetName = BuildSpn(host),
            RequireMutualAuthentication = true, // match PROTOCOL.md's captured AP-REQ (ap-options mutual-required bit set)
        };
        if (opts.HasExplicitCredential)
        {
            // Unattended path: explicit principal (+ password, e.g. a
            // service account) supplied via connection-string properties.
            // NegotiateAuthentication performs its own kinit-equivalent
            // AS-REQ under the hood when given credentials this way — no
            // separate login step needed, mirroring JDBC's keytab branch.
            clientOptions.Credential = new NetworkCredential(opts.Username, opts.Password, opts.Domain ?? "");
        }
        // else: leave Credential unset -> CredentialCache.DefaultNetworkCredentials
        // semantics, i.e. the ambient ticket cache (Linux) / logged-on user's
        // LSA credentials (Windows, via SSPI) — no password prompt, ever.

        try
        {
            return new NegotiateAuthentication(clientOptions);
        }
        catch (Exception e)
        {
            throw TranslateFailure(e, host);
        }
    }

    // ---- legacy KRB5 sendauth (auth code 2), #107 ---------------------------
    // NegotiateAuthentication emits a standard GSS-API InitialContextToken
    // (RFC 2743 3.1): 0x60 <len> 06 09 <krb5 OID> 01 00 <AP-REQ>. The bare
    // AP-REQ that sendauth wants is the payload after that public framing, so
    // no private API or native library is needed: strip the frame on the way
    // out, and wrap the server's bare AP-REP (token id 02 00) on the way back.

    private static readonly byte[] Krb5Oid = { 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02 };

    /// <summary>The bare AP-REQ inside a krb5 InitialContextToken. Every length
    /// is bounds-checked; anything but a krb5 AP-REQ token is refused.</summary>
    internal static byte[] StripGssWrapper(byte[] t)
    {
        static SmartWireException Bad(string why) => new($"Kerberos: cannot parse the GSS token: {why}");
        if (t.Length < 2 || t[0] != 0x60) throw Bad("it does not start with tag 0x60");
        int pos = 1;
        int outer = ReadDerLength(t, ref pos);
        if (outer != t.Length - pos) throw Bad("the outer length does not match the token");
        if (pos + 2 > t.Length || t[pos] != 0x06) throw Bad("no mechanism OID");
        int oidLen = t[pos + 1];
        pos += 2;
        if (pos + oidLen > t.Length || !t.AsSpan(pos, oidLen).SequenceEqual(Krb5Oid))
            throw Bad("the mechanism is not Kerberos v5");
        pos += oidLen;
        if (pos + 2 > t.Length || t[pos] != 0x01 || t[pos + 1] != 0x00) throw Bad("the token id is not AP-REQ (01 00)");
        pos += 2;
        if (pos >= t.Length || t[pos] != 0x6e) throw Bad("the payload is not an AP-REQ (tag 0x6e)");
        return t[pos..];
    }

    /// <summary>Wrap a bare AP-REP (tag 0x6f) as a krb5 GSS token (id 02 00), so
    /// NegotiateAuthentication can verify it.</summary>
    internal static byte[] WrapApRep(byte[] apRep)
    {
        int inner = 2 + Krb5Oid.Length + 2 + apRep.Length;
        var len = EncodeDerLength(inner);
        var r = new byte[1 + len.Length + inner];
        int p = 0;
        r[p++] = 0x60;
        len.CopyTo(r, p); p += len.Length;
        r[p++] = 0x06; r[p++] = (byte)Krb5Oid.Length;
        Krb5Oid.CopyTo(r, p); p += Krb5Oid.Length;
        r[p++] = 0x02; r[p++] = 0x00;
        apRep.CopyTo(r, p);
        return r;
    }

    private static int ReadDerLength(byte[] t, ref int pos)
    {
        if (pos >= t.Length) throw new SmartWireException("Kerberos: cannot parse the GSS token: truncated length");
        int first = t[pos++];
        if ((first & 0x80) == 0) return first;
        int n = first & 0x7f;
        if (n == 0 || n > 3 || pos + n > t.Length)
            throw new SmartWireException("Kerberos: cannot parse the GSS token: bad length");
        int len = 0;
        for (int i = 0; i < n; i++) len = (len << 8) | t[pos++];
        return len;
    }

    private static byte[] EncodeDerLength(int len) =>
        len < 0x80 ? new[] { (byte)len }
        : len < 0x100 ? new[] { (byte)0x81, (byte)len }
        : len < 0x10000 ? new[] { (byte)0x82, (byte)(len >> 8), (byte)len }
        : new[] { (byte)0x83, (byte)(len >> 16), (byte)(len >> 8), (byte)len };

    /// <summary>
    /// (#754) The SPN is built from the host string as given. An IP address
    /// gives "netezza@10.x.y.z", which no KDC holds, so GSS cannot get a
    /// service ticket. MIT GSSAPI reports that as a generic failure, which
    /// the translators below read as "no ticket", and the caller then runs
    /// kinit in vain. This text names the real cause. It changes no auth
    /// flow: it only replaces the error text when the host is an IP literal.
    /// </summary>
    internal static SmartWireException? IpHostFailure(string host, object detail, Exception? inner = null)
    {
        string h = host.Trim('[', ']');
        if (!IPAddress.TryParse(h, out _)) return null;
        string msg =
            $"Kerberos: the host '{host}' is an IP address, so the SPN 'netezza/{host}' is not in the KDC. " +
            "Kerberos needs the appliance FQDN that matches the server's principal (netezza/<fqdn>) " +
            $"as Host. If the connection still fails with the FQDN, check the ticket with klist. [{detail}]";
        return inner is null ? new SmartWireException(msg) : new SmartWireException(msg, inner);
    }

    /// <summary>
    /// Translate a NegotiateAuthenticationStatusCode failure (the path
    /// GetOutgoingBlob uses — it returns a status enum, not an exception,
    /// so there is no exception message to pattern-match here unlike
    /// TranslateFailure below). Empirically (kdestroy'd cache, live test):
    /// "no ticket in the cache" surfaces as GenericFailure with zero extra
    /// detail from the BCL — so GenericFailure is treated as the common
    /// "no/invalid ticket" case, matching what we actually observed.
    /// </summary>
    internal static Exception TranslateStatusFailure(NegotiateAuthenticationStatusCode status, string host) =>
        status == NegotiateAuthenticationStatusCode.CredentialsExpired
            ? new SmartWireException("Kerberos ticket expired — run kinit and retry.")
            : IpHostFailure(host, $"status={status}") ?? status switch
        {
            NegotiateAuthenticationStatusCode.CredentialsExpired =>
                new SmartWireException("Kerberos ticket expired — run kinit and retry."),
            NegotiateAuthenticationStatusCode.InvalidCredentials or
            NegotiateAuthenticationStatusCode.UnknownCredentials or
            NegotiateAuthenticationStatusCode.GenericFailure =>
                new SmartWireException(
                    "No Kerberos ticket found — run kinit and retry (or configure an explicit " +
                    "principal/password via the KerberosUsername/KerberosPassword connection-string " +
                    $"properties for unattended use). [status={status}]"),
            NegotiateAuthenticationStatusCode.TargetUnknown =>
                new SmartWireException(
                    $"Kerberos SPN 'netezza@{host}' not found in the KDC — check that '{host}' is the " +
                    "appliance's FQDN exactly as it appears in the appliance's own keytab."),
            NegotiateAuthenticationStatusCode.InvalidToken =>
                new SmartWireException(
                    "Kerberos: mutual-auth verification failed — the server's AP-REP did not validate " +
                    "against our security context."),
            _ => new SmartWireException($"Kerberos authentication failed: {status}"),
        };

    /// <summary>Translate NegotiateAuthentication/GSSAPI failures into the same
    /// actionable wording as the JDBC driver (run kinit / ticket expired / SPN
    /// not found) instead of a raw framework exception.</summary>
    internal static Exception TranslateFailure(Exception e, string host)
    {
        string m = e.Message ?? "";
        if (IpHostFailure(host, m, e) is { } ip
            && !m.Contains("expired", StringComparison.OrdinalIgnoreCase)
            && !m.Contains("Clock skew", StringComparison.OrdinalIgnoreCase))
            return ip;
        if (m.Contains("No Kerberos credentials available", StringComparison.OrdinalIgnoreCase)
            || m.Contains("credentials cache", StringComparison.OrdinalIgnoreCase)
            || m.Contains("No credentials", StringComparison.OrdinalIgnoreCase))
            return new SmartWireException(
                "No Kerberos ticket found — run kinit and retry (or configure an explicit " +
                "principal/password via the KerberosUsername/KerberosPassword connection-string " +
                "properties for unattended use).", e);
        if (m.Contains("credentials have expired", StringComparison.OrdinalIgnoreCase)
            || m.Contains("Ticket expired", StringComparison.OrdinalIgnoreCase))
            return new SmartWireException("Kerberos ticket expired — run kinit and retry.", e);
        if (m.Contains("Server not found in Kerberos database", StringComparison.OrdinalIgnoreCase)
            || m.Contains("Cannot find KDC", StringComparison.OrdinalIgnoreCase))
            return new SmartWireException(
                $"Kerberos SPN 'netezza@{host}' not found in the KDC — check that '{host}' is the " +
                "appliance's FQDN exactly as it appears in the appliance's own keytab.", e);
        if (m.Contains("Clock skew", StringComparison.OrdinalIgnoreCase))
            return new SmartWireException(
                "Kerberos authentication failed: clock skew too great between this host and the KDC.", e);
        return new SmartWireException($"Kerberos authentication failed: {m}", e);
    }
}
