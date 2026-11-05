// Kerberos authentication for the AUTH_REQ_KRB5(2) / AUTH_REQ_GSS(7) codes
// the appliance can request (PROTOCOL.md §4). Built entirely on
// System.Net.Security.NegotiateAuthentication (.NET 7+) — the BCL's public,
// fully-managed wrapper over the platform's native GSSAPI (libgssapi_krb5 on
// Linux) / SSPI (Windows). This keeps the driver's "zero NuGet dependencies"
// property intact: no third-party Kerberos library, no raw P/Invoke here.
//
// Mirrors the JDBC driver's KerberosAuth.java (commit 5706ff0) structurally,
// but .NET's NegotiateAuthentication already speaks the standard GSS-API
// wire format for its outgoing/incoming blobs — there is no JGSS-style
// "InitialContextToken wrapper to strip" step here, because we never need
// the bare (unwrapped) AP-REQ that the legacy KRB5_SENDAUTH path wants.
// .NET has no public API to emit that bare form, so the KRB5(2) path below
// is intentionally NOT implemented — see the comment on DoKrb5AuthUnsupported.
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
    internal static string BuildSpn(string host) => $"netezza@{host}";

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

    /// <summary>
    /// The legacy KRB5_SENDAUTH path (PROTOCOL.md §4, auth code 2) needs a
    /// BARE Kerberos AP-REQ with no GSS-API envelope. .NET's
    /// NegotiateAuthentication only ever emits standard GSS-API
    /// InitialContextTokens (RFC 2743 §3.1) — there's no public API to ask
    /// for the unwrapped mechanism token underneath (unlike Java's JGSS,
    /// where the wrapper's ASN.1 framing is at least documented and strip-
    /// able by hand). Reaching the bare AP-REQ from .NET would require
    /// either a private/undocumented SSPI buffer type or a raw P/Invoke
    /// Kerberos implementation (krb5_mk_req) — both ruled out by this
    /// driver's zero-dependency, public-API-only mandate.
    ///
    /// This is moot in practice: the live appliance this driver was tested
    /// against negotiates AUTH_REQ_GSS(7), never AUTH_REQ_KRB5(2) (same
    /// empirical finding as the JDBC driver — see dotnet-kerberos-report.md
    /// and jdbc-kerberos-report.md). If a future appliance/hba combination
    /// really does send code 2, this throws a clear, actionable exception
    /// rather than silently mis-building a token.
    /// </summary>
    internal static Exception Krb5SendauthNotSupported() =>
        new SmartWireException(
            "Kerberos: server requested the legacy AUTH_REQ_KRB5 (code 2) sendauth handshake, " +
            "which requires a bare (unwrapped) AP-REQ token. The .NET driver's Kerberos support " +
            "is built on System.Net.Security.NegotiateAuthentication, which only produces standard " +
            "GSS-API tokens and cannot emit this legacy format without a native Kerberos library " +
            "dependency this driver deliberately avoids. Every appliance tested against this driver " +
            "negotiates the modern AUTH_REQ_GSS (code 7) path instead, which IS fully supported. " +
            "If you are hitting this, please report the appliance/NPS version — it is an unverified " +
            "code path.");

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
        status switch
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
