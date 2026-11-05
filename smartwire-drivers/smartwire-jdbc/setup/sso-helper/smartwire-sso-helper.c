/*
 * smartwire-sso-helper.exe -- a tiny, long-lived Windows helper that performs
 * a Kerberos handshake via SSPI (Security Support Provider Interface) and
 * exchanges base64 tokens with the SmartWire JDBC driver over stdin/stdout.
 *
 * WHY THIS EXISTS AT ALL (see setup-kerberos.ps1's Get-CredentialGuardFinding
 * for the full story): on a machine with Windows Defender Credential Guard
 * running, the LSA moves into a virtualization-based-security (VBS) enclave
 * and never exports the Kerberos TGT session key to user-mode memory. Java's
 * own Kerberos implementation (JGSS) does its cryptography in user-mode
 * process memory and NEEDS that session key -- so it can never authenticate
 * on such a machine, no matter what registry value is set. SSPI does not
 * have this problem: AcquireCredentialsHandle/InitializeSecurityContext ask
 * the LSA to do the cryptography *inside* the enclave and hand back only
 * opaque tokens -- exactly how `klist` itself already works. This helper is
 * the bridge that lets the (zero-dependency, pure-Java) JDBC driver reach
 * that same LSA-side path without adding a JNI/JNA dependency to the jar
 * itself: the driver spawns this as a separate process and talks to it over
 * plain stdin/stdout, which needs nothing more from Java than
 * ProcessBuilder.
 *
 * WHY A SEPARATE PROCESS, NOT A JNI CALL: the driver's defining property is
 * zero dependencies -- it has none today, and Kerberos support was added
 * without introducing any (see KerberosAuth.java's doc comment: JAAS + JGSS
 * only, no third-party library, no sun.security.krb5 internals). Adding
 * JNA/JNI would break that. A standalone .exe, spawned only on Windows and
 * only when no usable Java credential exists, keeps the jar exactly as
 * dependency-free as it is today; a driver installed WITHOUT this helper
 * must behave exactly as it does now (see SspiHelperClient.java on the Java
 * side).
 *
 * ==========================================================================
 * LINE PROTOCOL (stdin/stdout, ASCII, LF-terminated, one exchange per line)
 * ==========================================================================
 *
 * Invocation:
 *   smartwire-sso-helper.exe <target-spn>
 *
 *   <target-spn> is the literal SSPI target name, e.g. "netezza/host.example.com"
 *   -- this is protocol payload sent to the server (the literal service name
 *   "netezza" and this SPN form are NOT identifiers we author; they are the
 *   appliance's own wire protocol requirement and are kept verbatim).
 *
 * The process then runs a request/response loop until the context is
 * established or an error occurs. Our protocol needs at least two legs
 * (client sends an AP-REQ, server replies with an AP-REP for mutual
 * authentication), so this is intentionally a loop, not a single call --
 * InitializeSecurityContext is genuinely stateful across those legs (the
 * SAME CtxtHandle must be reused on every call), which is the whole reason
 * this is a long-lived process instead of a one-shot CLI tool.
 *
 * First line the helper WRITES to stdout (always, before reading any
 * input): the initial security token from InitializeSecurityContext(NULL):
 *
 *   TOKEN <base64>          -- more legs expected; caller must feed the
 *                              server's reply back as the next input line.
 *   DONE MUTUAL <base64>    -- context is complete AND SSPI reports
 *   DONE NOMUTUAL <base64>     ISC_RET_MUTUAL_AUTH (MUTUAL) or not (NOMUTUAL).
 *                              The Java side requires MUTUAL before it
 *                              trusts the server (#42). Send <base64> to the
 *                              server, then no further input is expected.
 *                              <base64> is omitted when SSPI produced no
 *                              output token ("DONE MUTUAL"). A legacy
 *                              "DONE [<base64>]" line without the marker is
 *                              treated by Java as NOT mutual.
 *   ERROR <message>         -- could not even start (no credentials handle,
 *                              bad target name, etc). Process exits after
 *                              printing this -- never silently exits with no
 *                              explanation.
 *
 * For every subsequent leg, the CALLER writes one line to stdin:
 *
 *   TOKEN <base64>          -- the server's reply token (e.g. the AP-REP),
 *                              base64-encoded. The helper feeds this into
 *                              InitializeSecurityContext as the input token
 *                              on the SAME context and responds with one of
 *                              the same three line shapes above.
 *
 * The helper exits (rc=0) after writing a DONE line, or (rc=1) after writing
 * an ERROR line. It never exits silently -- every termination path prints
 * exactly one line first, so the caller (and any operator reading a captured
 * transcript) can always tell what happened.
 *
 * ==========================================================================
 * TWO OUTPUT SHAPES THE JAVA SIDE NEEDS (documented here, handled in Java)
 * ==========================================================================
 * This helper does NOT try to guess which of the two auth codes (7=GSS,
 * 2=legacy krb5_sendauth) the caller will use it for -- it always emits
 * whatever SSPI's Kerberos package hands back verbatim (base64 of the raw
 * bytes), and the JAVA side (SspiHelperClient.java) decides, byte-for-byte,
 * whether that needs GSS-unwrapping (bare AP-REQ, tag 0x6e, for auth code 2)
 * or GSS-wrapping (InitialContextToken envelope, tag 0x60, for auth code 7)
 * before sending it to the appliance -- reusing the SAME ASN.1 definite-form
 * length parser KerberosAuth.java already has for exactly this purpose,
 * rather than duplicating that logic here in C. Empirically (see the proof
 * transcript), the Kerberos SSP's own InitializeSecurityContext output for a
 * bare "Kerberos" package request is the UNWRAPPED AP-REQ (tag 0x6e) -- the
 * GSS wrapper is something JGSS's Kerberos v5 mechanism module adds on the
 * Java side, not something SSPI adds for the raw "Kerberos" package. The
 * Java side must therefore be ready to WRAP this helper's output for the
 * GSS(7) path, and pass it through unchanged for the legacy(2) path.
 */

/* SECURITY_WIN32 selects the user-mode SSPI prototypes from sspi.h/security.h
 * (as opposed to SECURITY_KERNEL) -- required before including security.h,
 * mingw's headers hard-error without it. */
#define SECURITY_WIN32
#include <windows.h>
#include <security.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Base64 alphabet -- a tiny self-contained encoder/decoder so this helper
 * links against NOTHING beyond secur32/advapi32 (no CRT base64, no external
 * library) per the "zero dependencies beyond core Win32" requirement. */
static const char B64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static char *b64_encode(const unsigned char *data, DWORD len, DWORD *out_len) {
    DWORD enc_len = 4 * ((len + 2) / 3);
    char *out = (char *)malloc(enc_len + 1);
    DWORD i, j;
    for (i = 0, j = 0; i < len; i += 3, j += 4) {
        unsigned int v = data[i] << 16;
        if (i + 1 < len) v |= data[i + 1] << 8;
        if (i + 2 < len) v |= data[i + 2];
        out[j]     = B64[(v >> 18) & 0x3F];
        out[j + 1] = B64[(v >> 12) & 0x3F];
        out[j + 2] = (i + 1 < len) ? B64[(v >> 6) & 0x3F] : '=';
        out[j + 3] = (i + 2 < len) ? B64[v & 0x3F] : '=';
    }
    out[enc_len] = '\0';
    *out_len = enc_len;
    return out;
}

static int b64_val(char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

/* Decodes in place; returns decoded length. Tolerates a trailing newline the
 * caller's fgets left on the line (stops at the first non-base64 char). */
static DWORD b64_decode(const char *in, unsigned char *out) {
    DWORD out_len = 0;
    int vals[4], nvals = 0;
    for (const char *p = in; *p; p++) {
        if (*p == '=' || *p == '\r' || *p == '\n') break;
        int v = b64_val(*p);
        if (v < 0) break; /* stop cleanly at whitespace/unexpected char */
        vals[nvals++] = v;
        if (nvals == 4) {
            out[out_len++] = (unsigned char)((vals[0] << 2) | (vals[1] >> 4));
            out[out_len++] = (unsigned char)((vals[1] << 4) | (vals[2] >> 2));
            out[out_len++] = (unsigned char)((vals[2] << 6) | vals[3]);
            nvals = 0;
        }
    }
    if (nvals >= 2) {
        out[out_len++] = (unsigned char)((vals[0] << 2) | (vals[1] >> 4));
        if (nvals >= 3) out[out_len++] = (unsigned char)((vals[1] << 4) | (vals[2] >> 2));
    }
    return out_len;
}

/* Every exit path goes through here so the caller ALWAYS gets exactly one
 * line explaining what happened -- never a silent process death, which
 * would otherwise look identical to "helper not installed" on the Java
 * side and make a real failure undiagnosable from the driver's own logs. */
static void fail(const char *msg) {
    printf("ERROR %s\n", msg);
    fflush(stdout);
    exit(1);
}

static void fail_sec(const char *step, SECURITY_STATUS st) {
    char buf[256];
    /* SECURITY_STATUS values are documented HRESULT-shaped codes; printing
     * the raw hex is more useful to us than FormatMessage's often-generic
     * text, and needs no extra Win32 call that could itself fail. */
    _snprintf(buf, sizeof(buf), "%s failed: 0x%08lX", step, (unsigned long)st);
    fail(buf);
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fail("usage: smartwire-sso-helper.exe <target-spn>");
    }
    /* argv[1] is the literal SSPI target name, e.g. "netezza/host.example.com"
     * -- passed straight through to InitializeSecurityContextA's pszTargetName,
     * never parsed or altered here. Widen to wide-char for the A/W-agnostic
     * build below: SSPI has both InitializeSecurityContextA/W; we use the
     * ANSI (UTF-8-as-ANSI is fine here -- SPNs are hostnames, ASCII in
     * practice) entry points to keep this file simple. */
    char *target = argv[1];

    /* ------------------------------------------------------------------
     * 1. AcquireCredentialsHandle for the CURRENT user (NULL principal),
     *    "Kerberos" package specifically (not "Negotiate"/SPNEGO -- the
     *    appliance speaks Kerberos directly, per PROTOCOL.md and the
     *    operator's instruction to use the Kerberos package, not
     *    Negotiate, unless Negotiate can be justified; it can't be here).
     *    SECPKG_CRED_OUTBOUND = we are the client (initiator) side only.
     *    This is the step that runs INSIDE the LSA -- on a Credential
     *    Guard machine this succeeds using the ambient logon session's
     *    ticket exactly the way `klist`/the OS itself already can, even
     *    though pure-Java JGSS cannot reach it at all.
     * ------------------------------------------------------------------ */
    CredHandle cred;
    TimeStamp credExpiry;
    SECURITY_STATUS st = AcquireCredentialsHandleA(
        NULL,                 /* NULL = use the current logon session's identity */
        (SEC_CHAR *)"Kerberos",
        SECPKG_CRED_OUTBOUND,
        NULL, NULL, NULL, NULL,
        &cred, &credExpiry);
    if (st != SEC_E_OK) {
        fail_sec("AcquireCredentialsHandle", st);
    }

    CtxtHandle ctx;
    BOOL haveCtx = FALSE;   /* becomes TRUE after the first successful call --
                                every call after the first MUST pass &ctx as
                                the phContext (existing context), not NULL,
                                which is what makes this exchange genuinely
                                stateful across legs. */
    char line[65536];
    unsigned char inbuf[49152];
    unsigned char *curInput = NULL;
    DWORD curInputLen = 0;

    for (;;) {
        SecBufferDesc *inDesc = NULL;
        SecBufferDesc inDescStorage;
        SecBuffer inBufStorage;
        if (curInput != NULL) {
            inBufStorage.BufferType = SECBUFFER_TOKEN;
            inBufStorage.cbBuffer = curInputLen;
            inBufStorage.pvBuffer = curInput;
            inDescStorage.ulVersion = SECBUFFER_VERSION;
            inDescStorage.cBuffers = 1;
            inDescStorage.pBuffers = &inBufStorage;
            inDesc = &inDescStorage;
        }

        SecBuffer outBuf;
        outBuf.BufferType = SECBUFFER_TOKEN;
        outBuf.cbBuffer = 0;
        outBuf.pvBuffer = NULL;
        SecBufferDesc outDesc;
        outDesc.ulVersion = SECBUFFER_VERSION;
        outDesc.cBuffers = 1;
        outDesc.pBuffers = &outBuf;

        ULONG ctxAttr = 0;
        TimeStamp ctxExpiry;
        /* ISC_REQ_MUTUAL_AUTH: PROTOCOL.md's own capture shows ap-options
         * bit 2 (mutual-required) set on the wire for this exchange, so we
         * match that -- the server's AP-REP leg only makes sense if we
         * actually asked for mutual authentication. ISC_REQ_ALLOCATE_MEMORY
         * lets SSPI allocate outBuf.pvBuffer for us (freed via
         * FreeContextBuffer below) rather than us guessing a buffer size. */
        ULONG reqFlags = ISC_REQ_MUTUAL_AUTH | ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_CONNECTION;

        st = InitializeSecurityContextA(
            &cred,
            haveCtx ? &ctx : NULL,
            (SEC_CHAR *)target,
            reqFlags,
            0, SECURITY_NATIVE_DREP,
            inDesc,
            0,
            &ctx,
            &outDesc,
            &ctxAttr,
            &ctxExpiry);

        if (st != SEC_E_OK && st != SEC_I_CONTINUE_NEEDED) {
            fail_sec("InitializeSecurityContext", st);
        }
        haveCtx = TRUE;

        BOOL complete = (st == SEC_E_OK);
        /* ctxAttr holds the ISC_RET_* flags SSPI actually granted. Report
         * whether mutual authentication happened: ISC_REQ_MUTUAL_AUTH only
         * ASKS for it. */
        BOOL mutual = (ctxAttr & ISC_RET_MUTUAL_AUTH) != 0;

        if (outBuf.cbBuffer > 0 && outBuf.pvBuffer != NULL) {
            DWORD encLen;
            char *enc = b64_encode((unsigned char *)outBuf.pvBuffer, outBuf.cbBuffer, &encLen);
            if (complete)
                printf("DONE %s %s\n", mutual ? "MUTUAL" : "NOMUTUAL", enc);
            else
                printf("TOKEN %s\n", enc);
            fflush(stdout);
            free(enc);
            FreeContextBuffer(outBuf.pvBuffer);
        } else if (complete) {
            /* Context established with nothing further to send -- still a
             * clearly-marked line, never a silent nothing. */
            printf("DONE %s\n", mutual ? "MUTUAL" : "NOMUTUAL");
            fflush(stdout);
        }

        if (complete) {
            DeleteSecurityContext(&ctx);
            FreeCredentialsHandle(&cred);
            return 0;
        }

        /* SEC_I_CONTINUE_NEEDED: read the next server token from stdin and
         * loop -- this is the "at least two legs" behaviour the appliance's
         * protocol requires (client AP-REQ, then the server's AP-REP fed
         * back in for mutual-auth completion). */
        if (!fgets(line, sizeof(line), stdin)) {
            fail("stdin closed before the security context completed");
        }
        if (strncmp(line, "TOKEN ", 6) != 0) {
            fail("protocol violation: expected a line starting with 'TOKEN '");
        }
        curInputLen = b64_decode(line + 6, inbuf);
        curInput = inbuf;
    }
}
