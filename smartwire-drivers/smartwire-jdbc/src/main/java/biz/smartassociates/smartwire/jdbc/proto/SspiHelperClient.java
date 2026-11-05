package biz.smartassociates.smartwire.jdbc.proto;

import java.io.*;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.security.CodeSource;
import java.util.Base64;
import java.util.Locale;

/**
 * Spawns and speaks to the optional Windows SSPI helper executable
 * (smartwire-sso-helper.exe) that performs the Kerberos handshake INSIDE the
 * LSA via SSPI, for the one case pure-Java Kerberos (JGSS) cannot handle at
 * all: a machine running Windows Defender Credential Guard, where the LSA
 * moves into a virtualization-based-security enclave and never exports the
 * Kerberos TGT session key to user-mode memory (see KerberosAuth.java's and
 * setup-kerberos.ps1's docs for the full mechanism). SSPI does not have this
 * problem because the LSA does the cryptography itself and only ever
 * returns opaque tokens — exactly how {@code klist} already works on such a
 * machine.
 *
 * <p>THIS CLASS IS THE ENTIRE BOUNDARY between the pure-Java, zero-dependency
 * driver and that external process. No JNI, no JNA, no native library is
 * loaded into this JVM — everything happens in a separate OS process talked
 * to over plain stdin/stdout, exactly like invoking any other external
 * command. A driver installed WITHOUT the helper executable behaves
 * IDENTICALLY to today: {@link #tryLocate} returns {@code null}, and every
 * caller in {@link KerberosAuth} falls through to the ordinary
 * "no ticket found" error unchanged. See smartwire-sso-helper.c's top-of-file
 * comment for the full line protocol this class speaks.
 */
final class SspiHelperClient implements Closeable {
    private final Process proc;
    private final BufferedReader stdout;
    private final OutputStream stdin;
    private boolean complete;
    private boolean mutual; // set with 'complete' from the DONE line's MUTUAL/NOMUTUAL marker
    private byte[] pendingToken; // token to send next (may be empty/zero-length), or null

    private SspiHelperClient(Process proc) throws IOException {
        this.proc = proc;
        this.stdout = new BufferedReader(new InputStreamReader(proc.getInputStream(), "UTF-8"));
        this.stdin = proc.getOutputStream();
        readNextLine(); // the helper always writes exactly one line before reading any input
    }

    /**
     * Locates the helper next to the running jar, or via SMARTWIRE_HOME, or
     * at an explicit override path — NEVER a hardcoded absolute path (the
     * "no hardcoded paths" project rule applies here too, since a fixed
     * install path would break on a customer's chosen install directory).
     *
     * @param explicitPath operator-configured path (winSsoHelperPath
     *                      connection property); if set and the file does
     *                      NOT exist, this throws rather than silently
     *                      falling through to the search below — a
     *                      misconfigured explicit path must fail loudly,
     *                      per the project's "fail loud on bad config" rule.
     * @return the resolved, existing helper path, or {@code null} if none of
     *         the implicit search locations has it (this is the normal,
     *         non-fatal case for every non-Windows install and every
     *         Windows install that simply didn't opt into shipping it).
     */
    /**
     * The explicit path is passed to ProcessBuilder, so it must name a local
     * file the operator can see: reject UNC paths (a network share would run
     * code from another host) and relative paths (they resolve against the
     * working directory, which an application does not control) (#47).
     * Package-private for the unit test.
     */
    static Path validateExplicitPath(String explicitPath) throws IOException {
        // (1) Before any filesystem access: after mapping '/' to '\\', two
        // leading separators mean a UNC path or a device form. Mixed
        // separators are covered by the mapping.
        rejectNetworkOrDevice(explicitPath, explicitPath);
        Path p;
        try {
            p = Paths.get(explicitPath);
        } catch (java.nio.file.InvalidPathException e) {
            throw new IOException("winSsoHelperPath '" + explicitPath + "' is not a valid path: " + e.getMessage(), e);
        }
        // (2) Absolute local path. On Windows the root must be exactly a
        // drive letter, a colon and one backslash (a drive-relative path
        // such as "C:x.exe" has root "C:").
        requireLocalAbsolute(p, explicitPath);
        // (3) Resolve symlinks and junctions, then apply (1) and (2) again.
        Path real;
        try {
            real = p.toRealPath();
        } catch (java.nio.file.NoSuchFileException e) {
            throw new IOException("winSsoHelperPath is set to '" + explicitPath
                + "' but no file exists there — refusing to silently ignore a misconfigured path.", e);
        }
        rejectNetworkOrDevice(real.toString(), explicitPath);
        requireLocalAbsolute(real, explicitPath);
        return real;
    }

    private static void rejectNetworkOrDevice(String s, String shown) throws IOException {
        if (s.replace('/', '\\').startsWith("\\\\")) {
            throw new IOException("winSsoHelperPath '" + shown
                + "' is a UNC/network or device path; only an absolute local path is accepted.");
        }
    }

    private static void requireLocalAbsolute(Path p, String shown) throws IOException {
        boolean windows = System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("windows");
        boolean ok;
        if (windows) {
            Path root = p.getRoot();
            ok = root != null && root.toString().matches("^[A-Za-z]:\\\\$");
        } else {
            ok = p.isAbsolute();
        }
        if (!ok) {
            throw new IOException("winSsoHelperPath '" + shown
                + "' is not an absolute local path; only an absolute local path is accepted.");
        }
    }

    static Path tryLocate(String explicitPath) throws IOException {
        if (explicitPath != null && !explicitPath.isEmpty()) {
            Path p = validateExplicitPath(explicitPath);   // (4) then require a regular file
            if (!Files.isRegularFile(p)) {
                throw new IOException("winSsoHelperPath is set to '" + explicitPath
                    + "' but no file exists there — refusing to silently ignore a misconfigured path.");
            }
            return p;
        }
        if (!System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("windows")) {
            return null; // the helper is a Windows-only .exe; never attempted elsewhere
        }
        final String exeName = "smartwire-sso-helper.exe";

        // 1. next to the jar this class was loaded from — the common case
        // for a standalone/portable install where the jar and its Windows
        // payload sit in the same folder.
        try {
            CodeSource src = SspiHelperClient.class.getProtectionDomain().getCodeSource();
            if (src != null && src.getLocation() != null) {
                Path jar = Paths.get(src.getLocation().toURI());
                Path sibling = jar.getParent() == null ? null : jar.getParent().resolve(exeName);
                if (sibling != null && Files.isRegularFile(sibling)) return sibling;
            }
        } catch (Exception ignore) {
            // A running jar's own location is not always resolvable (e.g. a
            // custom classloader) — fall through to the next search step
            // rather than treat this as fatal.
        }

        // 2. SMARTWIRE_HOME/java/<exe> — the MSI's own install layout
        // (packaging/manifest.yaml ships the helper next to the jar under
        // this same install root).
        String home = System.getenv("SMARTWIRE_HOME");
        if (home != null && !home.isEmpty()) {
            Path candidate = Paths.get(home, "java", exeName);
            if (Files.isRegularFile(candidate)) return candidate;
        }

        return null; // not found anywhere searched -- non-fatal, caller falls through
    }

    /**
     * Starts the helper for the given SSPI target name (e.g.
     * "netezza/host.example.com" — protocol payload, kept verbatim; see
     * KerberosAuth.java) and performs the FIRST leg of the handshake.
     */
    static SspiHelperClient start(Path exePath, String targetSpn) throws IOException {
        ProcessBuilder pb = new ProcessBuilder(exePath.toString(), targetSpn);
        pb.redirectErrorStream(false);
        Process proc = pb.start();
        return new SspiHelperClient(proc);
    }

    /** The token produced by the most recent leg (initial call or the last
     *  {@link #continueWith}) — never null, may be zero-length. */
    byte[] currentToken() {
        return pendingToken == null ? new byte[0] : pendingToken;
    }

    /** True once the security context is fully established (SSPI returned
     *  SEC_E_OK, i.e. the helper printed a DONE line) — mirrors
     *  GSSContext.isEstablished() for the JGSS-backed path. */
    boolean isEstablished() {
        return complete;
    }

    /** True when the helper reported ISC_RET_MUTUAL_AUTH on completion: the
     *  server proved its identity. Mirrors GSSContext.getMutualAuthState(). */
    boolean isMutual() {
        return complete && mutual;
    }

    /**
     * Feeds the server's next token (e.g. the AP-REP, base64'd by us here)
     * into the SAME SSPI security context and returns the helper's next
     * output token (possibly empty if the context is now complete with
     * nothing further to send). Mirrors GSSContext.initSecContext's role in
     * the JGSS-backed path in KerberosAuth.java.
     */
    byte[] continueWith(byte[] serverToken) throws IOException {
        if (complete) {
            throw new IOException("smartwire-sso-helper: continueWith() called after the context was already established — protocol/caller bug.");
        }
        String line = "TOKEN " + Base64.getEncoder().encodeToString(serverToken) + "\n";
        stdin.write(line.getBytes("US-ASCII"));
        stdin.flush();
        readNextLine();
        return currentToken();
    }

    /** Reads and parses one line of the helper's TOKEN/DONE/ERROR protocol
     *  (see smartwire-sso-helper.c's top-of-file doc comment). */
    private void readNextLine() throws IOException {
        String line = stdout.readLine();
        if (line == null) {
            throw new IOException("smartwire-sso-helper: process closed its output before completing the security context "
                + "(check stderr / the process exit code — this usually means a crash, not a normal protocol outcome).");
        }
        if (line.startsWith("ERROR ")) {
            throw new IOException("smartwire-sso-helper: " + line.substring(6));
        } else if (line.startsWith("TOKEN ")) {
            pendingToken = Base64.getDecoder().decode(line.substring(6).trim());
            complete = false;
        } else if (line.equals("DONE") || line.startsWith("DONE ")) {
            // "DONE MUTUAL [<b64>]" / "DONE NOMUTUAL [<b64>]". A legacy line
            // with no marker leaves mutual=false: unknown is never trusted.
            String rest = line.length() > 4 ? line.substring(5).trim() : "";
            mutual = false;
            if (rest.equals("MUTUAL") || rest.startsWith("MUTUAL ")) {
                mutual = true;
                rest = rest.substring("MUTUAL".length()).trim();
            } else if (rest.equals("NOMUTUAL") || rest.startsWith("NOMUTUAL ")) {
                rest = rest.substring("NOMUTUAL".length()).trim();
            }
            pendingToken = rest.isEmpty() ? new byte[0] : Base64.getDecoder().decode(rest);
            complete = true;
        } else {
            throw new IOException("smartwire-sso-helper: unrecognised protocol line: " + line);
        }
    }

    @Override
    public void close() {
        // Best-effort: the helper always exits on its own after DONE/ERROR,
        // this is just a safety net for an early-abandoned handshake (e.g.
        // an exception thrown elsewhere mid-exchange) so we never leak a
        // lingering child process.
        if (proc.isAlive()) proc.destroy();
    }
}
