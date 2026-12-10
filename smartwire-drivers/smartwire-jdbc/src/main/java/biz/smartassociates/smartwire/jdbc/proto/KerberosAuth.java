package biz.smartassociates.smartwire.jdbc.proto;

import org.ietf.jgss.*;
import javax.security.auth.Subject;
import javax.security.auth.login.LoginContext;
import javax.security.auth.login.Configuration;
import javax.security.auth.login.AppConfigurationEntry;
import java.security.PrivilegedExceptionAction;
import java.util.*;

/**
 * Builds the bare Kerberos AP-REQ that NPS's legacy krb5_sendauth() protocol
 * expects (PROTOCOL.md §4, "KRB5 (auth code 2)"), and decodes the server's
 * AP-REP reply — using ONLY public JDK API (JAAS + JGSS), never the internal
 * sun.security.krb5.* classes.
 *
 * WHY this is needed at all: Java's GSSContext.initSecContext() cannot emit a
 * bare AP-REQ directly — the JGSS spec only produces GSS-API "InitialContext"
 * tokens, which wrap the AP-REQ in a generic-token envelope
 * (0x60 <len> <mech OID> <2-byte token-id 01 00> <AP-REQ>). NPS's sendauth
 * protocol is pre-GSS-API (MIT krb5's krb5_sendauth() call, predating SPNEGO)
 * and wants the AP-REQ bytes with NO wrapper at all.
 *
 * Rather than reach for JDK-internal classes (sun.security.krb5.KrbApReq —
 * unstable across JDK versions, needs --add-exports) or a third-party
 * Kerberos library (adds a dependency, breaking this driver's zero-dependency
 * pure-Java property), we take the GSS token JGSS DOES produce and strip its
 * deterministic ASN.1 wrapper, verified empirically against a real capture:
 * the bytes starting at the wrapper's end are byte-for-byte the same AP-REQ
 * PROTOCOL.md documents (leading tag 0x6e = ASN.1 [APPLICATION 14]).
 */
final class KerberosAuth {
    private KerberosAuth() {}

    /** GSS mechanism OID for Kerberos V5 (RFC 4121 / RFC 1964). */
    private static final Oid KRB5_MECH_OID;
    static {
        try { KRB5_MECH_OID = new Oid("1.2.840.113554.1.2.2"); }
        catch (GSSException e) { throw new ExceptionInInitializerError(e); }
    }

    /** Options the caller supplies via JDBC connection properties. */
    static final class Options {
        String principal;   // optional: explicit client principal (else default from cache/keytab)
        String keytabPath;  // optional: path to a keytab for unattended (non-interactive) logins
        boolean useKeytab() { return keytabPath != null && !keytabPath.isEmpty(); }
        // Windows SSPI helper opt-in/opt-out (see SspiHelperClient's doc
        // comment for WHY this exists — Credential Guard blocks JGSS
        // entirely, and this is the only route that still works there).
        // null/absent = try opportunistically if present; "false" = never
        // try; "true" = require it to succeed (surface a clear error
        // instead of silently falling through) — useful when diagnosing why
        // SSO didn't kick in.
        String winSsoHelper;
        String winSsoHelperPath;
        boolean helperDisabled() { return "false".equalsIgnoreCase(winSsoHelper); }
        boolean helperRequired() { return "true".equalsIgnoreCase(winSsoHelper); }
    }

    /** Result of a completed round: the bare AP-REQ to send, plus the live
     *  GSSContext (needed after the round to verify the AP-REP / mutual auth).
     *  Exactly one of (context+subject) or sspi is non-null — see
     *  {@link #buildApReq} for which path populated this. */
    static final class ApReqResult {
        final byte[] apReq;
        final GSSContext context;
        final Subject subject;
        final SspiHelperClient sspi;
        ApReqResult(byte[] apReq, GSSContext context, Subject subject) {
            this.apReq = apReq; this.context = context; this.subject = subject; this.sspi = null;
        }
        ApReqResult(byte[] apReq, SspiHelperClient sspi) {
            this.apReq = apReq; this.context = null; this.subject = null; this.sspi = sspi;
        }
    }

    /**
     * Build the bare AP-REQ for SPN "netezza/<host>@<realm-implied-by-name>".
     * host must be the appliance's FQDN as it appears in its own keytab
     * (PROTOCOL.md: SPN host component = appliance FQDN, service = "netezza",
     * the same literal already sent as the sendauth service-name string).
     *
     * Failure modes are translated into actionable messages here (not left as
     * raw GSSException/LoginException stack traces) per the "no super complex
     * tuning" requirement — an operator with no ticket should see "run kinit",
     * not a JGSS internals dump.
     */
    static ApReqResult buildApReq(String host, Options opts) throws java.io.IOException {
        javax.security.auth.login.LoginException loginFailure;
        try {
            Subject subject = login(opts);
            final String spn = "netezza@" + host; // GSS host-based-service form: service@host
            return Subject.doAs(subject, (PrivilegedExceptionAction<ApReqResult>) () -> {
                GSSManager mgr = GSSManager.getInstance();
                GSSName serverName = mgr.createName(spn, GSSName.NT_HOSTBASED_SERVICE, KRB5_MECH_OID);
                GSSContext ctx = mgr.createContext(serverName, KRB5_MECH_OID, null, GSSContext.DEFAULT_LIFETIME);
                // PROTOCOL.md's capture shows ap-options bit 2 (mutual-required)
                // set on the wire; match that so the server's AP-REP path (which
                // this driver also verifies) is exercised the same way.
                ctx.requestMutualAuth(true);
                ctx.requestCredDeleg(false);
                byte[] gssToken = ctx.initSecContext(new byte[0], 0, 0);
                byte[] bareApReq = stripGssWrapper(gssToken);
                return new ApReqResult(bareApReq, ctx, subject);
            });
        } catch (javax.security.auth.login.LoginException e) {
            // No usable Java credential (no ticket cache, no keytab) — try
            // the Windows SSPI helper next, if one is reachable and not
            // disabled. This is the ONLY situation the helper is ever
            // attempted in: existing Java credentials always win first, so
            // an operator who already has a working kinit/keytab setup sees
            // ZERO behaviour change.
            loginFailure = e;
        } catch (java.security.PrivilegedActionException e) {
            throw translateGssFailure(e.getCause());
        }
        ApReqResult viaSspi = tryBuildApReqViaSspi(host, opts);
        if (viaSspi != null) return viaSspi;
        throw noTicketError(loginFailure, opts);
    }

    /**
     * Legacy krb5_sendauth (auth code 2) path via the Windows SSPI helper.
     * The helper's first output token is, empirically (see the proof
     * transcript at packaging/proof/transcripts/windows-sspi-sso.log),
     * ALREADY a GSS-wrapped InitialContextToken — SSPI's "Kerberos" package
     * emits the same RFC 2743/1964 envelope JGSS does — so we reuse
     * stripGssWrapper() unchanged rather than duplicating that ASN.1 parsing
     * in the C helper (per the operator's explicit instruction).
     */
    private static ApReqResult tryBuildApReqViaSspi(String host, Options opts) throws java.io.IOException {
        if (opts.helperDisabled()) return null;
        java.nio.file.Path exe;
        try {
            exe = SspiHelperClient.tryLocate(opts.winSsoHelperPath);
        } catch (java.io.IOException badPath) {
            // A CONFIGURED path that doesn't exist must fail loudly, not
            // silently fall through to "no ticket found" (which would hide
            // an operator's typo behind an unrelated-looking error).
            throw badPath;
        }
        if (exe == null) {
            if (opts.helperRequired())
                throw new java.io.IOException("winSsoHelper=true but no smartwire-sso-helper.exe was found next to the jar, "
                    + "via SMARTWIRE_HOME, or at winSsoHelperPath.");
            return null; // normal, non-fatal: helper not shipped/not on Windows
        }
        String spn = "netezza/" + host; // literal protocol payload -- see PROTOCOL.md
        SspiHelperClient sspi = SspiHelperClient.start(exe, spn);
        byte[] initial = sspi.currentToken();
        byte[] bareApReq;
        try {
            bareApReq = (initial.length > 0 && (initial[0] & 0xFF) == 0x60)
                ? stripGssWrapper(initial)
                : initial; // already bare (tag 0x6e) -- see smartwire-sso-helper.c's doc comment
        } catch (GSSException e) {
            sspi.close();
            throw new java.io.IOException("smartwire-sso-helper produced a token this driver could not parse: " + e.getMessage(), e);
        }
        return new ApReqResult(bareApReq, sspi);
    }

    /**
     * Feed the server's bare AP-REP back into the context to complete mutual
     * authentication. NPS's AP-REP is also unwrapped (PROTOCOL.md confirms the
     * leading tag is 0x6f = [APPLICATION 15], not a GSS token) so we re-wrap it
     * in a minimal GSS envelope before handing it to JGSS — JGSS only accepts
     * its own token format on the accept side of initSecContext.
     *
     * If this step fails, the server did not prove its identity. The caller
     * treats that as fatal (#42).
     */
    static void verifyApRep(ApReqResult r, byte[] bareApRep) throws GSSException {
        if (r.sspi != null) {
            // SSPI-backed path: feed the server's bare AP-REP back into the
            // SAME security context via the helper's line protocol, wrapped
            // into GSS format first (tokenId 0x02 0x00 = AP-REP, RFC 1964
            // §3.2.1) because that's the shape SSPI's InitializeSecurityContext
            // expects as its input token — mirrors what the JGSS-backed path
            // below does for exactly the same reason.
            byte[] wrapped = wrapAsGssToken(bareApRep, AP_REP_TOKEN_ID);
            try {
                r.sspi.continueWith(wrapped);
            } catch (java.io.IOException e) {
                throw new GSSException(GSSException.FAILURE, -1, "SSPI helper AP-REP verification warning: " + e.getMessage());
            }
            return;
        }
        byte[] wrapped = wrapAsGssToken(bareApRep, AP_REP_TOKEN_ID);
        try {
            Subject.doAs(r.subject, (PrivilegedExceptionAction<Void>) () -> {
                r.context.initSecContext(wrapped, 0, wrapped.length);
                return null;
            });
        } catch (java.security.PrivilegedActionException e) {
            if (e.getCause() instanceof GSSException) throw (GSSException) e.getCause();
            throw new GSSException(GSSException.FAILURE, -1, String.valueOf(e.getCause()));
        }
    }

    /** Fail unless the sendauth context is complete and mutually
     *  authenticated (#42). The SSPI helper reports ISC_RET_MUTUAL_AUTH in
     *  its DONE line; both "established" and "mutual" are required. */
    static void requireMutual(ApReqResult r) throws java.io.IOException {
        if (r.sspi != null) {
            if (!r.sspi.isEstablished()) throw new java.io.IOException(
                "Kerberos: SSPI context is not complete after the AP-REP; server not authenticated");
            if (!r.sspi.isMutual()) throw new java.io.IOException(
                "Kerberos: SSPI did not report mutual authentication; the server did not prove its identity");
            return;
        }
        requireMutual(r.context);
    }

    /** Same check for the GSS (code 7) path. */
    static void requireMutual(GssApiResult r) throws java.io.IOException {
        if (r.sspi != null) {
            if (!r.sspi.isEstablished()) throw new java.io.IOException(
                "GSS auth: SSPI context is not complete; refusing AUTH_OK from an unauthenticated server");
            if (!r.sspi.isMutual()) throw new java.io.IOException(
                "GSS auth: SSPI did not report mutual authentication; the server did not prove its identity");
            return;
        }
        requireMutual(r.context);
    }

    private static void requireMutual(GSSContext ctx) throws java.io.IOException {
        if (ctx == null || !ctx.isEstablished()) throw new java.io.IOException(
            "Kerberos: security context is not complete; refusing to treat the server as authenticated");
        if (!ctx.getMutualAuthState()) throw new java.io.IOException(
            "Kerberos: the context is not mutually authenticated; the server did not prove its identity");
    }

    /**
     * Result of the GSSAPI (auth code 7) path: the standard GSS-wrapped init
     * token, ready to send as-is (NOT stripped — unlike the legacy sendauth
     * path, this appliance's GSSAPI branch speaks plain GSS-API wire format,
     * confirmed by live probe: server sends AUTH_REQ_GSS(7), we send the
     * JGSS-produced wrapped token verbatim, server answers AUTH_REQ_GSS_CONTINUE(8)
     * + [int32 len][wrapped AP-REP], we feed that back into the SAME context
     * via initSecContext, then the server sends AUTH_REQ_OK(0)).
     */
    static final class GssApiResult {
        final byte[] initToken;
        final GSSContext context;
        final Subject subject;
        final SspiHelperClient sspi; // non-null <=> context/subject are null (SSPI-backed path)
        GssApiResult(byte[] initToken, GSSContext context, Subject subject) {
            this.initToken = initToken; this.context = context; this.subject = subject; this.sspi = null;
        }
        GssApiResult(byte[] initToken, SspiHelperClient sspi) {
            this.initToken = initToken; this.context = null; this.subject = null; this.sspi = sspi;
        }
    }

    /**
     * #141: the client principal of the Java Kerberos credential (ticket cache
     * or keytab), for example "adam@EXAMPLE.ORG". The login reads the cache or
     * the keytab only; it does not contact the KDC or the appliance.
     */
    static String defaultPrincipal(Options opts) throws java.io.IOException {
        try {
            Subject s = login(opts);
            for (javax.security.auth.kerberos.KerberosPrincipal kp
                    : s.getPrincipals(javax.security.auth.kerberos.KerberosPrincipal.class))
                return kp.getName();
            throw new java.io.IOException("the Kerberos login gave no principal");
        } catch (javax.security.auth.login.LoginException e) {
            throw noTicketError(e, opts);
        }
    }

    /** Build the standard GSS-API init token for SPN netezza@<host> — used
     *  by the AUTH_REQ_GSS(7) branch, which this appliance actually sends
     *  live (see WireConnection.doGssApiAuth's doc comment for why this
     *  differs from PROTOCOL.md's documented legacy-sendauth capture). */
    static GssApiResult buildGssApiToken(String host, Options opts) throws java.io.IOException {
        javax.security.auth.login.LoginException loginFailure;
        try {
            Subject subject = login(opts);
            final String spn = "netezza@" + host;
            return Subject.doAs(subject, (PrivilegedExceptionAction<GssApiResult>) () -> {
                GSSManager mgr = GSSManager.getInstance();
                GSSName serverName = mgr.createName(spn, GSSName.NT_HOSTBASED_SERVICE, KRB5_MECH_OID);
                GSSContext ctx = mgr.createContext(serverName, KRB5_MECH_OID, null, GSSContext.DEFAULT_LIFETIME);
                ctx.requestMutualAuth(true);
                ctx.requestCredDeleg(false);
                byte[] token = ctx.initSecContext(new byte[0], 0, 0);
                return new GssApiResult(token, ctx, subject);
            });
        } catch (javax.security.auth.login.LoginException e) {
            // Same fallback order as buildApReq: no Java credential -> try
            // the Windows SSPI helper (Credential Guard's only working
            // route for Java) -> only then the actionable "run kinit" error.
            loginFailure = e;
        } catch (java.security.PrivilegedActionException e) {
            throw translateGssFailure(e.getCause());
        }
        GssApiResult viaSspi = tryBuildGssApiTokenViaSspi(host, opts);
        if (viaSspi != null) return viaSspi;
        throw noTicketError(loginFailure, opts);
    }

    /**
     * GSS-API (auth code 7) path via the Windows SSPI helper: unlike the
     * legacy path, the appliance's AUTH_REQ_GSS branch wants the GSS-wrapped
     * token AS-IS — which is exactly what the helper's raw output already
     * is (see tryBuildApReqViaSspi's doc comment on the empirical finding),
     * so no unwrap/rewrap is needed here at all.
     */
    private static GssApiResult tryBuildGssApiTokenViaSspi(String host, Options opts) throws java.io.IOException {
        if (opts.helperDisabled()) return null;
        java.nio.file.Path exe = SspiHelperClient.tryLocate(opts.winSsoHelperPath);
        if (exe == null) {
            if (opts.helperRequired())
                throw new java.io.IOException("winSsoHelper=true but no smartwire-sso-helper.exe was found next to the jar, "
                    + "via SMARTWIRE_HOME, or at winSsoHelperPath.");
            return null;
        }
        String spn = "netezza/" + host;
        SspiHelperClient sspi = SspiHelperClient.start(exe, spn);
        return new GssApiResult(sspi.currentToken(), sspi);
    }

    /** Feed one AUTH_REQ_GSS_CONTINUE token into the context; returns the
     *  next token to send, or null if the context is already established
     *  (nothing more to send — the server's next message is AUTH_REQ_OK). */
    static byte[] continueGssApi(GssApiResult r, byte[] serverToken) throws java.io.IOException {
        if (r.sspi != null) {
            byte[] next = r.sspi.continueWith(serverToken);
            return (next.length == 0 && r.sspi.isEstablished()) ? null : next;
        }
        try {
            return Subject.doAs(r.subject, (PrivilegedExceptionAction<byte[]>) () ->
                r.context.initSecContext(serverToken, 0, serverToken.length));
        } catch (java.security.PrivilegedActionException e) {
            throw translateGssFailure(e.getCause());
        }
    }

    // ---- JAAS login -------------------------------------------------------

    /**
     * Authenticate via Krb5LoginModule with useTicketCache + doNotPrompt so
     * the ambient ticket (kinit'd cache) is used silently — this is the
     * out-of-the-box path DBeaver users get with zero configuration. A
     * keytab path (opts.keytabPath) switches to unattended keytab login for
     * service-account / scheduled-job use, still with no password prompt.
     */
    private static Subject login(Options opts) throws javax.security.auth.login.LoginException {
        Map<String,String> options = new HashMap<>();
        options.put("doNotPrompt", "true");
        if (opts.useKeytab()) {
            options.put("useKeyTab", "true");
            options.put("keyTab", opts.keytabPath);
            options.put("storeKey", "true");
            if (opts.principal != null) options.put("principal", opts.principal);
        } else {
            options.put("useTicketCache", "true");
            // Do NOT set ticketCache explicitly: honor KRB5CCNAME / the
            // platform default so this "just works" against whatever cache
            // kinit already populated, matching nzsql's own behavior.
            if (opts.principal != null) options.put("principal", opts.principal);
        }
        AppConfigurationEntry entry = new AppConfigurationEntry(
            "com.sun.security.auth.module.Krb5LoginModule",
            AppConfigurationEntry.LoginModuleControlFlag.REQUIRED,
            options);
        Configuration cfg = new Configuration() {
            @Override public AppConfigurationEntry[] getAppConfigurationEntry(String name) {
                return new AppConfigurationEntry[]{ entry };
            }
        };
        LoginContext lc = new LoginContext("smartwire-jdbc-krb5", null, null, cfg);
        lc.login();
        return lc.getSubject();
    }

    // ---- GSS wrapper strip/wrap --------------------------------------------
    // A GSS-API "InitialContextToken" (RFC 2743 §3.1) is:
    //   0x60 <ASN.1 length> 06 <oidLen> <mech OID bytes> <2-byte token-id>
    //   <mechanism-specific token — the bare AP-REQ, for Kerberos>
    // We parse the outer SEQUENCE length and the OID's own length generically
    // (not "scan for the first 0x6e") so this never misparses a token whose
    // AP-REQ payload happens to contain the byte 0x6e deeper inside.

    private static byte[] stripGssWrapper(byte[] token) throws GSSException {
        if (token.length < 2 || (token[0] & 0xFF) != 0x60)
            throw new GSSException(GSSException.DEFECTIVE_TOKEN, -1,
                "Kerberos: unexpected GSS token tag 0x" + Integer.toHexString(token[0] & 0xFF)
                + " — expected 0x60 (InitialContextToken)");
        int[] pos = new int[]{1};
        readAsn1Length(token, pos);           // outer SEQUENCE length (not needed, just skip it)
        if ((token[pos[0]] & 0xFF) != 0x06)
            throw new GSSException(GSSException.DEFECTIVE_TOKEN, -1, "Kerberos: expected mech OID tag");
        pos[0]++;
        int oidLen = readAsn1Length(token, pos);
        pos[0] += oidLen;                     // skip the mech OID bytes
        pos[0] += 2;                          // skip the 2-byte token-id (0x01 0x00 = AP-REQ)
        byte[] apReq = Arrays.copyOfRange(token, pos[0], token.length);
        if (apReq.length == 0 || (apReq[0] & 0xFF) != 0x6e)
            throw new GSSException(GSSException.DEFECTIVE_TOKEN, -1,
                "Kerberos: stripped token does not start with AP-REQ tag 0x6e — GSS wrapper parse is wrong");
        return apReq;
    }

    /** RFC 1964 §3.2.1 token-ids -- which bare Kerberos message a GSS
     *  InitialContextToken envelope wraps. Named here (not inline) because
     *  wrapAsGssToken is now shared by both the AP-REP (JGSS mutual-auth
     *  completion) and AP-REQ (SSPI helper's legacy-path re-wrap, not
     *  currently needed but kept symmetric) directions. */
    private static final byte[] AP_REQ_TOKEN_ID = { 0x01, 0x00 };
    private static final byte[] AP_REP_TOKEN_ID = { 0x02, 0x00 };

    /** Reverse of stripGssWrapper: wrap a bare Kerberos message (AP-REQ or
     *  AP-REP, selected by tokenId) back into a minimal GSS InitialContextToken
     *  envelope so a GSS-only consumer -- JGSS's initSecContext(reply), or an
     *  SSPI security context fed a token via the helper -- accepts it. Generalised
     *  from a single AP-REP-only version so the SSPI-backed verifyApRep path
     *  above can reuse the exact same ASN.1 construction instead of a second
     *  copy in C (per the operator's explicit instruction to keep this parsing
     *  logic in one place, on the Java side). */
    private static byte[] wrapAsGssToken(byte[] barePayload, byte[] tokenId) {
        byte[] oid = { 0x06, 0x09, 0x2a, (byte)0x86, 0x48, (byte)0x86, (byte)0xf7, 0x12, 0x01, 0x02, 0x02 };
        int innerLen = oid.length + tokenId.length + barePayload.length;
        byte[] lenBytes = encodeAsn1Length(innerLen);
        byte[] out = new byte[1 + lenBytes.length + innerLen];
        int p = 0;
        out[p++] = 0x60;
        System.arraycopy(lenBytes, 0, out, p, lenBytes.length); p += lenBytes.length;
        System.arraycopy(oid, 0, out, p, oid.length); p += oid.length;
        System.arraycopy(tokenId, 0, out, p, tokenId.length); p += tokenId.length;
        System.arraycopy(barePayload, 0, out, p, barePayload.length);
        return out;
    }

    /** Minimal BER definite-length decoder (short + long form), advancing pos[0]. */
    private static int readAsn1Length(byte[] b, int[] pos) {
        int first = b[pos[0]++] & 0xFF;
        if ((first & 0x80) == 0) return first;
        int n = first & 0x7F;
        int len = 0;
        for (int i = 0; i < n; i++) len = (len << 8) | (b[pos[0]++] & 0xFF);
        return len;
    }

    private static byte[] encodeAsn1Length(int len) {
        if (len < 0x80) return new byte[]{ (byte) len };
        // Long-form, minimal byte count — sufficient for AP-REP sizes (never near 2^24).
        int n = len <= 0xFF ? 1 : len <= 0xFFFF ? 2 : len <= 0xFFFFFF ? 3 : 4;
        byte[] r = new byte[1 + n];
        r[0] = (byte) (0x80 | n);
        for (int i = 0; i < n; i++) r[1 + i] = (byte) (len >>> (8 * (n - 1 - i)));
        return r;
    }

    // ---- Actionable error translation --------------------------------------

    /** #867: name the real cause. A keytab that cannot be read, or a principal that is
     *  not in the ticket cache, must not read as "run kinit": the user has a ticket.
     *  The login exception stays as the cause, and the login is still refused. */
    static java.io.IOException noTicketError(javax.security.auth.login.LoginException e, Options opts) {
        String m = String.valueOf(e.getMessage());
        if (opts != null && opts.useKeytab())
            return new java.io.IOException("Kerberos login with the keytab '" + opts.keytabPath
                + "' failed: " + m + ". Check that the file exists, can be read, and holds a key"
                + (opts.principal != null ? " for '" + opts.principal + "'" : "") + ".", e);
        if (opts != null && opts.principal != null && !opts.principal.isEmpty())
            return new java.io.IOException("Kerberos login failed: the ticket cache has no usable ticket for the"
                + " principal '" + opts.principal + "' (" + m + "). Check krb5Principal, or run kinit for that principal.", e);
        if (m.contains("Ticket expired") || m.contains("expired"))
            return new java.io.IOException("Kerberos ticket expired — run kinit and retry.", e);
        return new java.io.IOException(
            "No Kerberos ticket found — run kinit and retry (or configure a keytab via "
            + "connection properties krb5Keytab / krb5Principal).", e);
    }

    private static java.io.IOException translateGssFailure(Throwable cause) {
        String m = cause == null ? "" : String.valueOf(cause.getMessage());
        if (m.contains("Server not found in Kerberos database") || m.contains("(7)"))
            return new java.io.IOException(
                "SPN not found in the KDC for this host — check the host is the FQDN as it "
                + "appears in the appliance's keytab. " + m, cause);
        if (m.contains("Clock skew") || m.contains("(37)"))
            return new java.io.IOException(
                "Kerberos authentication failed: clock skew too great between this host and the KDC.", cause);
        if (m.contains("Ticket expired") || m.contains("(32)"))
            return new java.io.IOException("Kerberos ticket expired — run kinit and retry.", cause);
        return new java.io.IOException("Kerberos authentication failed: " + m, cause);
    }
}
