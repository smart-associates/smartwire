package biz.smartassociates.smartwire.jdbc.proto;

import java.io.*;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Base64;

/**
 * Live NPS connection: HSV2 handshake + auth (MD5/SHA256) to ReadyForQuery,
 * announcing as ODBC (client type 2, the universal client type; #107). Implemented from the program's
 * PROTOCOL.md, wire-verified against IBM's published nzgo driver; TESTED live against NPS 7.2.1.11 (CP_VERSION 3, MD5) and
 * NPS 11.2.1.10 (CP_VERSION 5, SHA256). Query decode (T/D/C) is the next
 * increment. Original prover doc:
 * Increment-1a: NPS handshake + auth (MD5/SHA256) in pure Java, to
 * ReadyForQuery. Wire behaviour verified against nzgo.
 * Usage: java NzConnectProbe host db user password
 */
public final class WireConnection {
    // opcodes / consts (from proto.Wire)
    static final int HSV2_CLIENT_BEGIN=1, HSV2_DB=2, HSV2_USER=3, HSV2_PROTOCOL=9,
        HSV2_REMOTE_PID=6, HSV2_CLIENT_TYPE=8, HSV2_64BIT=17, HSV2_CLIENT_DONE=1000,
        HSV2_SSL_NEGOTIATE=11, HSV2_SSL_CONNECT=12;
    static final int CP_VERSION_5=5;
    /** (#107) Announce ODBC (2), as every other SmartWire driver does. With
     *  client type 3 (JDBC/.NET) a Kerberos user gets the GSS exchange (code
     *  7), and NPS 7.2 and 11.2 end it with AUTH_OK and no AP-REP, so the
     *  server never proves its identity. Any other type gets KRB5 sendauth
     *  (code 2), whose AP-REP the driver verifies. An ODBC session refuses
     *  REMOTESOURCE 'jdbc' (measured 2026-11-11 on 7.2 and 11.2), so query()
     *  rewrites it (see RemoteSource). */
    static final int ANNOUNCED_CLIENT_TYPE=Wire.CLIENT_TYPE_ODBC;
    static final int PG_PROTOCOL_3=3, PG_PROTOCOL_5=5;
    static final int AUTH_REQ_OK=0, AUTH_REQ_KRB5=2, AUTH_REQ_PASSWORD=3, AUTH_REQ_MD5=5, AUTH_REQ_SHA256=6,
        AUTH_REQ_GSS=7, AUTH_REQ_GSS_CONTINUE=8;

    Socket sock; InputStream in; OutputStream out;
    public String host, database, user;
    int hsVersion, protocol1, protocol2;
    /** #102: target port and the BackendKeyData ('K') pid and secret key,
     *  kept for the CancelRequest of docs/session-settings.md section 7. */
    int port;
    volatile int backendPid, backendKey;
    volatile boolean haveBackendKey;
    /** #188: true from the send of a query until its 'Z' is read. Guarded by
     *  abortLock, so the drain deadline closes only a session that still
     *  waits for its 'Z', never a healthy one that has read it. */
    private final Object abortLock = new Object();
    private boolean reading;
    /** #188 (security review): the number of the current query; a close is bound to it. */
    private long queryGen;
    /** #188 (F2 addendum 4): the connected peer of the session socket. The
     *  cancel dials it, never a new DNS lookup of the host name. */
    private volatile java.net.InetAddress peerAddr;
    private volatile int peerPort;
    /** #188 (F2 addendum 3): ONE deadline for the cancel dial, write and EOF read. */
    public static volatile int cancelDeadlineMs = 5000;
    /** #102: the NOTICE bodies of the last query() call, in arrival order.
     *  NPS answers SHOW with a NOTICE "X is Y". */
    public final java.util.List<String> lastNotices = new java.util.ArrayList<>();

    // Kerberos connection properties (set by the JDBC Driver from URL/Properties
    // before connect() runs; both optional — default is the ambient ticket
    // cache, no configuration required, per the "no super complex tuning" rule).
    public String krb5Keytab, krb5Principal;
    // Windows SSPI helper opt-in/opt-out + explicit path (see
    // KerberosAuth.Options and SspiHelperClient for the full mechanism —
    // this is the fallback that still works on a Credential Guard machine,
    // where pure-Java Kerberos cannot authenticate at all).
    public String winSsoHelper, winSsoHelperPath;
    /** #107: see RemoteSource. Default true; the connection property
     *  remoteSourceRewrite=false turns it off. */
    public boolean remoteSourceRewrite = true;
    /** The caller set kerberos=true: Kerberos is required, so a bare AUTH_OK
     *  with no completed mutual exchange is fatal (#42). */
    public boolean kerberos;
    /** #257: TCP keepalive of the session socket (see applyKeepAlive). */
    public boolean tcpKeepAlive = true;
    public int tcpKeepAliveIdle = 60, tcpKeepAliveInterval = 15, tcpKeepAliveCount = 4;

    void send(byte[] payload) throws IOException {
        // wire = [int32 totalLen][payload]; totalLen counts the 4 len bytes
        int total = 4 + payload.length;
        byte[] msg = new byte[total];
        msg[0]=(byte)(total>>>24); msg[1]=(byte)(total>>>16); msg[2]=(byte)(total>>>8); msg[3]=(byte)total;
        System.arraycopy(payload,0,msg,4,payload.length);
        out.write(msg); out.flush();
    }
    static byte[] i16(int n){ return new byte[]{(byte)(n>>>8),(byte)n}; }
    static byte[] i32(int n){ return new byte[]{(byte)(n>>>24),(byte)(n>>>16),(byte)(n>>>8),(byte)n}; }
    static byte[] str(String s){ byte[] b=s.getBytes(StandardCharsets.UTF_8); byte[] r=new byte[b.length+1]; System.arraycopy(b,0,r,0,b.length); return r; }
    static byte[] cat(byte[]... parts){ int n=0; for(byte[] p:parts)n+=p.length; byte[] r=new byte[n]; int i=0; for(byte[] p:parts){System.arraycopy(p,0,r,i,p.length); i+=p.length;} return r; }
    int readByte() throws IOException { armDrain(); int b=in.read(); if(b<0) throw new EOFException("closed"); return b; }
    /** #67: upper bounds on server-chosen lengths (the .NET driver uses the
     *  same 1 GiB message cap; external-table blocks and names are smaller). */
    static final int MAX_MESSAGE_BYTES=1<<30, MAX_EXT_BLOCK=64<<20, MAX_LOAD_BLOCK=16<<20, MAX_EXT_NAME=65536;
    /** A malformed server length: close the socket (every later call fails
     *  at once) and throw. Always throws. */
    IOException malformed(String what) {
        try { if(sock!=null) sock.close(); } catch (IOException ignore) { }
        return new IOException("malformed server message: "+what+"; the connection is closed");
    }
    /** Read n bytes. The buffer grows only as bytes arrive (at most 1 MiB
     *  ahead), so a lying length cannot force a large allocation (#67). */
    byte[] readN(int n) throws IOException {
        if(n<0 || n>MAX_MESSAGE_BYTES) throw malformed("wire length "+n+" out of range 0.."+MAX_MESSAGE_BYTES);
        int off=0;
        try {
            java.util.function.IntConsumer hook=readNHookForTests;
            if(hook!=null) hook.accept(n);
            byte[] b=new byte[Math.min(n, 1<<20)];
            while(off<n){
                armDrain();
                if(off==b.length) b=java.util.Arrays.copyOf(b, (int)Math.min((long)n, (long)b.length*2));
                int r=in.read(b,off,b.length-off); if(r<0) throw new EOFException(); off+=r;
            }
            return b;
        } catch(OutOfMemoryError e){
            // #473: where the reader stands. A read of 4 bytes or less is a
            // header field (marker, length) or too small to tell from one, so
            // the position is unknown and the caller must close. A longer
            // read is a body: the drain skips its unread rest, plus the rest
            // of a chunked notice (oomExtra).
            if(oomState==OOM_NONE){
                if(n<=4) oomState=OOM_UNKNOWN;
                else { oomState=OOM_BODY; oomSkip=(long)(n-off)+oomExtra; }
            }
            throw e;
        }
    }

    /** #473: no OutOfMemoryError in readN (the reader is at a message boundary). */
    static final int OOM_NONE=0;
    /** #473: an OutOfMemoryError in a body read; oomSkip bytes of the answer are unread. */
    static final int OOM_BODY=1;
    /** #473: an OutOfMemoryError in a header read: the position in the stream is unknown. */
    static final int OOM_UNKNOWN=2;
    private int oomState=OOM_NONE;
    /** #473: bytes of a chunked notice after the chunk that readN reads now. */
    private long oomExtra;
    /** #473: the command tags that the drain read after the error ("COMMIT", "ROLLBACK", ...). */
    public final java.util.List<String> drainTags=new java.util.ArrayList<>();

    /** Tests (#473): runs at the start of readN with the length; it can throw OutOfMemoryError. */
    public static volatile java.util.function.IntConsumer readNHookForTests;

    /** #473: bytes of a message body that an OutOfMemoryError left unread. */
    private long oomSkip;
    /** #473: an OutOfMemoryError ended a query before its 'Z'. */
    private boolean oomPending;

    /**
     * #473: an OutOfMemoryError while a result arrives. Before, the driver
     * closed the socket at once, while the server still sent rows: on NPS
     * 7.2 a client close under a running query restarts the appliance
     * (#188). Now the driver sends a cancel request and reads the rest of
     * the answer up to 'Z' without keeping it (skips, no allocation), within
     * deadlineMs. True when the session is in step again (the caller keeps
     * it); false when the drain failed, and the caller closes as the last
     * step. The reader is at a message boundary, or inside a body whose
     * unread length readN recorded.
     */
    public boolean drainAfterOom(long deadlineMs){
        long skip=oomSkip; oomSkip=0;
        int state=oomState; oomState=OOM_NONE; oomExtra=0;
        drainTags.clear();
        if(!oomPending) return true;   // the 'Z' was read: the session is in step
        oomPending=false;
        if(state==OOM_UNKNOWN){
            // A header read failed: a drain could misframe and read a false 'Z'.
            LOG.warning("the OutOfMemoryError hit a message header; the read position is unknown, so the driver closes");
            return false;
        }
        int oldTimeout=0;
        try { oldTimeout=sock.getSoTimeout(); } catch(IOException | RuntimeException e){ return false; }
        // #1064 (9.10.1): the rest of the answer can be here already ('Z'
        // included). The cancel waits until a read must wait for the server;
        // the reader then sends it itself (watchedRead).
        boolean held=false;
        if(haveBackendKey){
            if(watched){
                synchronized(holdLock){
                    Hold old=hold;
                    if(old!=null) old.settle(Hold.VOID);   // this drain sends the one cancel of the query
                    hold=new Hold(-1,true,true); holdBytes=0; holdReadNanos=0;
                }
                held=true;
            }
            else {
                try { sendCancel(); }
                catch(IOException | RuntimeException e){ LOG.warning("cancel after the OutOfMemoryError failed: "+e); }
            }
        }
        boolean ok=false;
        long until=System.nanoTime()+deadlineMs*1_000_000L;
        try {
            skipBytes(skip, until);
            while(true){
                int t=timedRead(until);
                if("ZITDCENPLXYxelUu".indexOf(t)<0) return false;   // an unknown message: give up
                skipBytes(4, until);
                if(t=='x' || t=='e' || t=='l' || t=='u' || t=='U'){
                    // 7.5 rules 14, 16, 19: the external-table frames have their
                    // own layouts, as in drainToReady. Read as [len][body] they
                    // misframe, and a close in a query restarts NPS 7.2 (#188).
                    drainUntil=until;
                    try {
                        if(t=='x') skipBytes(4, until);
                        else if(t=='e') skipLogFile();
                        else if(t=='l') refuseLateLoadRequest();
                        else if(t=='u') skipUnloadInit();
                        else skipUnloadData();
                    } finally { drainUntil=0; }
                    continue;
                }
                byte[] lb=new byte[4];
                for(int i=0;i<4;i++) lb[i]=(byte)timedRead(until);
                int len=((lb[0]&0xFF)<<24)|((lb[1]&0xFF)<<16)|((lb[2]&0xFF)<<8)|(lb[3]&0xFF);
                if(len<0 || len>MAX_MESSAGE_BYTES) return false;
                if(t=='C' && len<=4096){
                    // A command tag after the error: COMMIT, ROLLBACK and BEGIN
                    // change the transaction state, so read it as query() does.
                    java.util.function.IntConsumer hook=readNHookForTests;
                    if(hook!=null) hook.accept(len);   // tests: an OutOfMemoryError in the drain
                    byte[] body=new byte[len];
                    for(int i=0;i<len;i++) body[i]=(byte)timedRead(until);
                    String tag=new String(body,StandardCharsets.UTF_8).trim();
                    int z=tag.indexOf('\0'); if(z>=0) tag=tag.substring(0,z);
                    parseCommandTag(tag);
                    drainTags.add(tag);
                    continue;
                }
                skipBytes(len, until);
                if(t=='Z'){ ok=true; return true; }
            }
        } catch(IOException | RuntimeException | OutOfMemoryError e){
            // Any failure of the drain (also a second OutOfMemoryError): the caller closes.
            LOG.warning("the drain after the OutOfMemoryError failed: "+e);
            return false;
        } finally {
            // #1064: the 'Z' voids the held cancel; a failed drain sends it before the caller closes.
            if(held){ if(ok) voidHold(true); else sendHeldBeforeClose(); }
            try { if(sock!=null && !sock.isClosed()) sock.setSoTimeout(oldTimeout); } catch(IOException ignore){ }
        }
    }

    private int timedRead(long until) throws IOException {
        long left=(until-System.nanoTime())/1_000_000L;
        if(left<=0) throw new IOException("the drain deadline passed");
        sock.setSoTimeout((int)Math.min(Integer.MAX_VALUE, left));
        return readByte();
    }

    private void skipBytes(long n, long until) throws IOException {
        byte[] buf=new byte[8192];
        while(n>0){
            long left=(until-System.nanoTime())/1_000_000L;
            if(left<=0) throw new IOException("the drain deadline passed");
            sock.setSoTimeout((int)Math.min(Integer.MAX_VALUE, left));
            int r=in.read(buf,0,(int)Math.min(buf.length,n));
            if(r<0) throw new EOFException();
            n-=r;
        }
    }
    /** Read an int32 length and require lo <= n <= hi. */
    int readLen(int lo, int hi, String what) throws IOException {
        int n=readI32(); if(n<lo || n>hi) throw malformed(what+" "+n+" out of range "+lo+".."+hi); return n;
    }
    /** Auth tokens are small; a hostile server must not drive a 2 GB
     *  allocation from a length word (the C/Rust/Python ports cap at 1 MB). */
    byte[] readAuthToken() throws IOException { int n=readI32(); if(n<0||n>(1<<20)) throw new IOException("auth token length "+n+" out of range"); return readN(n); }
    int readI32() throws IOException { byte[] b=readN(4); return ((b[0]&0xFF)<<24)|((b[1]&0xFF)<<16)|((b[2]&0xFF)<<8)|(b[3]&0xFF); }

    /**
     * An 'E' seen where the handshake/auth code expected a specific frame
     * IS the server explaining exactly why — read and return that text
     * instead of reporting only the frame letter. Live case: GSS auth
     * against a user pinned to AUTH LOCAL surfaced only "expected 'R'
     * continuation, got 'E'", hiding the appliance's own explanation and
     * costing four rounds of guessing before the real cause was found by
     * hand. Reused at every handshake/auth "unexpected frame" site below
     * (version negotiation, secure_session, expectN, GSS continuation) so
     * none of them repeat the same mistake.
     */
    /**
     * #686: the server refused the login and gave its reason (wrong password,
     * missing database). The connection layer maps the text to a SQLSTATE.
     */
    public static final class LoginRejectedException extends IOException {
        public LoginRejectedException(String serverText){ super(serverText); }
    }

    /**
     * #1038: the login failed at authentication with no server error frame:
     * NPS asked for Kerberos (code 2 or 7), which it also does for a user
     * name that does not exist, and the caller did not ask for Kerberos.
     * The SQLSTATE is 28000 (class 28: a pool must not retry), not 08001.
     */
    public static final class AuthenticationFailedException extends IOException {
        public AuthenticationFailedException(String text, Throwable cause){ super(text, cause); }
    }

    /**
     * #871: a local-file refusal or error of an external-table load or unload.
     * stepsBefore is the count of statements of the SQL text that were
     * complete when the refused frame came: the tag of the refused statement
     * itself arrives later and must not count as a statement that ran before.
     */
    public static final class ExtLocalFailure extends IOException {
        public final int stepsBefore;
        public ExtLocalFailure(String text, int stepsBefore){ super(text); this.stepsBefore=stepsBefore; }
    }

    /**
     * #956: the connection property char_varchar_encoding. It sets how the
     * driver turns the bytes of a CHAR or VARCHAR value of a table row (a
     * dbos tuple) into text. NPS sends these bytes as they are stored, also
     * on the UTF-8 session (measured live on NPS 7.2 and 11.2: '\u20ac' comes
     * as the one byte 0xA4). A row with no table (a 'D' text row) is UTF-8
     * on the UTF-8 session for every value: the server converts it.
     * LATIN9 (the default) is the NPS storage encoding. LATIN1 gives the
     * ISO 8859-1 meaning of each byte. UTF8 reads UTF-8 bytes that a loader
     * stored, and refuses bytes that are not UTF-8.
     */
    public enum CharEncoding { LATIN9, LATIN1, UTF8 }

    /**
     * #956: CHAR or VARCHAR bytes of a table row that are not valid in the
     * char_varchar_encoding (only UTF8 can refuse a byte). The driver read
     * the answer to its 'Z', so the connection stays open and in step.
     */
    public static final class CharDecodeFailure extends IOException {
        final int column;
        /** #996: the UTF-8 type of the value (NVARCHAR, JSON, ...); null for CHAR or VARCHAR. */
        final String utf8Type;
        public CharDecodeFailure(String text){ super(text); this.column=-1; this.utf8Type=null; }
        CharDecodeFailure(int column){ this(column, null); }
        CharDecodeFailure(int column, String utf8Type){ super("column "+(column+1)); this.column=column; this.utf8Type=utf8Type; }
    }

    /**
     * #686: the text of a handshake ERROR frame. NPS sends a rejected login as
     * a bare NUL-terminated string after the 'E' (NPS 7.2 and 11.2); other
     * versions send a 4-byte pad and a length. Decide on ONE byte, then read
     * byte-wise: a fixed-size read blocks for a shorter text until the server
     * closes the socket, and the text is lost. Same rule as the Python driver.
     */
    String readHandshakeError() throws IOException {
        int first=in.read();
        if(first>=32 && first<127){
            java.io.ByteArrayOutputStream buf=new java.io.ByteArrayOutputStream();
            buf.write(first);
            while(buf.size()<65536){
                int b;
                try { b=in.read(); } catch(IOException e){ break; }   // the server closed after the text
                if(b<=0) break;
                buf.write(b);
            }
            return new String(buf.toByteArray(), StandardCharsets.UTF_8).trim();
        }
        if(first<0) throw new EOFException("the server closed the connection after an error frame with no text");
        readN(3);   // rest of the pad
        return new String(readN(readI32()), StandardCharsets.UTF_8).trim();
    }

    private String readErrorBody() throws IOException {
        return new String(readN(readI32()), StandardCharsets.UTF_8).trim();
    }

    /** GH #3: "none" (default), "ca" (chain only) or "full" (chain + hostname).
     *
     *  The three-way split is forced by what appliances actually ship, not by
     *  taste. A stock appliance certificate looks like this:
     *
     *      subject= ... CN=dashDB          (no subjectAltName at all)
     *
     *  so HTTPS-style hostname checking can NEVER pass against it: the name
     *  does not match the host being dialled and there are no SANs to match.
     *  A single boolean would therefore offer a "verified" mode that is
     *  impossible to use on an unmodified appliance -- which is worse than no
     *  option, because it pushes people straight back to no verification.
     *
     *  "ca" is the mode intended for use, and still defeats an active
     *  man-in-the-middle: pin the appliance's own certificate with
     *  sslRootCert and validate the chain against it. Pinning the leaf makes
     *  the hostname check largely redundant anyway. "full" is for customers
     *  who have replaced the certificate with one carrying a correct SAN.
     *
     *  IMPORTANT, measured live on both lab generations (2026-07-31): "ca"
     *  CANNOT SUCCEED against an appliance still carrying its FACTORY
     *  certificate, and the missing SAN is not the reason -- that certificate
     *  EXPIRED ON 7 JUNE 2008, and PKIX checks validity. An earlier version of
     *  this comment called "ca" simply "the mode that works", which is wrong
     *  for any appliance whose certificate was never rotated. Rotating the
     *  appliance certificate is a PREREQUISITE for verified TLS, not a detail,
     *  and it belongs in the IT-admin handoff.
     *
     *  Also note the appliance certificate is NOT self-signed (leaf CN=PSPL
     *  issued by CN=NTZA, sent without its intermediate). Pinning the leaf only
     *  works because a KeyStore trust entry is treated as a trust ANCHOR; the C
     *  port needed X509_V_FLAG_PARTIAL_CHAIN to get the same behaviour. Any
     *  further port of this feature needs that equivalent, or leaf pinning
     *  silently cannot build a chain. */
    public String sslVerify = "none";
    /** Path to a PEM certificate (appliance cert or its CA). Implies sslVerify. */
    public String sslRootCert = null;

    /** Emitted once per JVM, not per connection: a pool opening hundreds of
     *  connections must not bury the rest of the log, but the operator must
     *  still be told that the channel is unauthenticated. */
    static final java.util.concurrent.atomic.AtomicBoolean TLS_WARNED =
        new java.util.concurrent.atomic.AtomicBoolean(false);

    static void warnUnverifiedTlsOnce() {
        if (TLS_WARNED.compareAndSet(false, true)) {
            // #352: a library must not write to System.err; the application
            // routes or silences java.util.logging.
            LOG.warning("smartwire: WARNING - TLS is encrypting this "
                + "connection but NOT verifying the server certificate, so it "
                + "is not protected against an active man-in-the-middle. Fix: "
                + "sslVerify=ca&sslRootCert=<pem>, pinning the appliance "
                + "certificate from <data-dir>/security/server-cert.pem.");
        }
    }

    /** Chain validation + hostname verification, trusting either a supplied
     *  PEM or the JVM default truststore. */
    private void upgradeToVerifiedTls(javax.net.ssl.SSLContext ctx)
            throws IOException, java.security.GeneralSecurityException {
        javax.net.ssl.TrustManager[] tms = null;   // null => JVM default truststore
        if (sslRootCert != null) {
            java.security.KeyStore ks = java.security.KeyStore.getInstance(
                java.security.KeyStore.getDefaultType());
            ks.load(null, null);
            try (java.io.InputStream cin = new java.io.FileInputStream(sslRootCert)) {
                java.security.cert.CertificateFactory cf =
                    java.security.cert.CertificateFactory.getInstance("X.509");
                int i = 0;
                for (java.security.cert.Certificate c : cf.generateCertificates(cin)) {
                    ks.setCertificateEntry("smartwire-root-" + (i++), c);
                }
                if (i == 0) {
                    throw new IOException("sslRootCert=" + sslRootCert
                        + " contained no X.509 certificate");
                }
            } catch (java.security.cert.CertificateException e) {
                throw new IOException("sslRootCert=" + sslRootCert
                    + " is not a readable PEM/DER certificate: " + e.getMessage(), e);
            }
            javax.net.ssl.TrustManagerFactory tmf =
                javax.net.ssl.TrustManagerFactory.getInstance(
                    javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm());
            tmf.init(ks);
            tms = tmf.getTrustManagers();
        }
        ctx.init(null, tms, new java.security.SecureRandom());
        javax.net.ssl.SSLSocket ssl = (javax.net.ssl.SSLSocket)
            ctx.getSocketFactory().createSocket(sock, host, sock.getPort(), true);
        ssl.setUseClientMode(true);
        // Chain validation alone accepts a certificate issued for a DIFFERENT
        // host, so "full" adds the name check. It is NOT the default because a
        // stock appliance certificate (CN=dashDB, no SAN) can never satisfy it.
        if ("full".equals(sslVerify)) {
            javax.net.ssl.SSLParameters params = ssl.getSSLParameters();
            params.setEndpointIdentificationAlgorithm("HTTPS");
            ssl.setSSLParameters(params);
        }
        enableTls12Floor(ssl);   // #179
        offerOnlyForwardSecret(ssl);   // #134
        try {
            ssl.startHandshake();
        } catch (javax.net.ssl.SSLHandshakeException e) {
            belowTls12Floor(e);   // #179
            noCommonForwardSecretSuite(e);   // #134
            staticRsaDisabled(e);   // #216
            // The default message ("PKIX path building failed") sends people
            // hunting the wrong thing on a self-signed appliance.
            throw new IOException("TLS certificate verification failed for "
                + host + " (sslVerify=" + sslVerify + "): " + e.getMessage()
                + ". Appliances ship SELF-SIGNED certificates that the JVM "
                + "truststore will never contain -- pass sslRootCert=<pem> "
                + "pointing at the appliance certificate (copy it from "
                + "<data-dir>/security/server-cert.pem). If this says the name "
                + "does not match, note that stock appliance certificates use "
                + "CN=dashDB with no subjectAltName, so sslVerify=full cannot "
                + "pass against one: use sslVerify=ca with the certificate "
                + "pinned, which still defeats an active man-in-the-middle.", e);
        }
        in = watchedStream(ssl.getInputStream(), sock.getInputStream());   // #1064
        sock = ssl;
        out = new BufferedOutputStream(ssl.getOutputStream());
    }

    /**
     * Upgrade the plain socket to TLS in place (after the server's 'S' +
     * our HSV2_SSL_CONNECT).
     *
     * Verification is OPT-IN via sslRootCert / sslVerify (GH #3), and the
     * reason it is not the default is compatibility, not preference:
     * appliances ship SELF-SIGNED certificates, so verifying by default would
     * break every existing securityLevel 2/3 connection on upgrade. Without
     * verification TLS gives confidentiality against a passive observer but NO
     * protection against an active man-in-the-middle -- an attacker who can
     * redirect the connection presents any certificate and is accepted. That
     * is stated plainly in the docs rather than implied by silence, and a
     * one-time warning is emitted per JVM so an operator running unverified
     * TLS finds out from the driver and not from an audit.
     *
     * sslVerify=true enables BOTH chain validation and hostname checking
     * (endpoint identification), because chain validation alone still accepts
     * a valid certificate issued for a different host. sslRootCert=<pem>
     * points at the appliance's own certificate or issuing CA and implies
     * sslVerify=true, which is the workable path for a self-signed appliance:
     * pin its certificate instead of trusting the JDK's public CA set, which
     * would never contain it.
     */
    private void upgradeToTls() throws IOException {
        try {
            javax.net.ssl.SSLContext ctx=javax.net.ssl.SSLContext.getInstance("TLS");
            if (!"none".equals(sslVerify) || sslRootCert != null) {
                upgradeToVerifiedTls(ctx);
                return;
            }
            warnUnverifiedTlsOnce();
            // Must be an X509ExtendedTrustManager: the JDK wraps a plain
            // X509TrustManager with its own algorithm-constraint checks,
            // which reject the weak self-signed certificates older NPS 7
            // appliances ship ("Certificates do not conform to algorithm
            // constraints"). The extended form is trusted as-is.
            javax.net.ssl.TrustManager trustAll=new javax.net.ssl.X509ExtendedTrustManager(){
                public void checkClientTrusted(java.security.cert.X509Certificate[] c,String a){}
                public void checkServerTrusted(java.security.cert.X509Certificate[] c,String a){}
                public void checkClientTrusted(java.security.cert.X509Certificate[] c,String a,java.net.Socket s){}
                public void checkServerTrusted(java.security.cert.X509Certificate[] c,String a,java.net.Socket s){}
                public void checkClientTrusted(java.security.cert.X509Certificate[] c,String a,javax.net.ssl.SSLEngine e){}
                public void checkServerTrusted(java.security.cert.X509Certificate[] c,String a,javax.net.ssl.SSLEngine e){}
                public java.security.cert.X509Certificate[] getAcceptedIssuers(){ return new java.security.cert.X509Certificate[0]; }
            };
            ctx.init(null,new javax.net.ssl.TrustManager[]{trustAll},new java.security.SecureRandom());
            javax.net.ssl.SSLSocket ssl=(javax.net.ssl.SSLSocket)
                ctx.getSocketFactory().createSocket(sock,host,sock.getPort(),true);
            ssl.setUseClientMode(true);
            enableTls12Floor(ssl);   // #179
            offerOnlyForwardSecret(ssl);   // #134
            try { ssl.startHandshake(); }
            catch (javax.net.ssl.SSLHandshakeException e) { belowTls12Floor(e); noCommonForwardSecretSuite(e); staticRsaDisabled(e); throw e; }
            in=watchedStream(ssl.getInputStream(), sock.getInputStream());   // #1064
            sock=ssl;
            out=new BufferedOutputStream(ssl.getOutputStream());
        } catch(java.security.GeneralSecurityException e){
            throw new IOException("TLS upgrade failed: "+e.getMessage(),e);
        }
    }

    /**
     * KRB5 sendauth exchange (PROTOCOL.md §4 "KRB5 (auth code 2)"). This is
     * the legacy pre-GSS-API krb5_sendauth() wire format: each length prefix
     * here counts ONLY the bytes that follow it — the OPPOSITE convention
     * from send()'s HSV2 framing (which includes its own 4 length bytes).
     * Using send() here would silently corrupt every length on the wire, so
     * this method writes directly to `out` instead.
     */
    private void doKrb5Auth() throws IOException {
        KerberosAuth.Options opts=new KerberosAuth.Options();
        opts.keytabPath=krb5Keytab; opts.principal=krb5Principal; opts.winSsoHelper=winSsoHelper; opts.winSsoHelperPath=winSsoHelperPath;
        // Build the bare AP-REQ before sending anything — PROTOCOL.md is
        // explicit that a driver must fail before writing to the wire rather
        // than send a malformed/partial token on any Kerberos error.
        KerberosAuth.ApReqResult apReq=KerberosAuth.buildApReq(host, opts);

        writeLenPrefixed(str("KRB5_SENDAUTH_V1.0"));
        writeLenPrefixed(str("netezza"));
        out.flush();
        // ONE ack byte arrives after the two strings, BEFORE the AP-REQ may
        // be sent -- PROTOCOL.md's 2026-07-28 correction, verified live by
        // the C driver: a client that skips it is one byte out of phase and
        // then blocks forever on the AP-REP read.
        int krbAck=readByte();
        if(krbAck!=0) throw new IOException("KRB5 sendauth: strings refused (ack byte "+krbAck+")");
        writeLenPrefixed(apReq.apReq);
        out.flush();

        readI32();                         // status word ahead of the AP-REP (observed 0 on success)
        byte[] apRep=readAuthToken();
        finishKrb5(apReq, apRep);
        // apReq.context is null on the SSPI-backed path (see KerberosAuth.
        // ApReqResult) -- SSPI never hands the driver a GSSName object, only
        // opaque tokens, so there is no getSrcName() to call there; report
        // which path authenticated instead of a principal we cannot read.
        String principalName;
        if (apReq.context != null) {
            try { principalName=apReq.context.getSrcName().toString(); }
            catch (org.ietf.jgss.GSSException e) { principalName="(unknown)"; }
        } else {
            principalName="(via Windows SSPI helper)";
        }
        // #352: not System.out (it corrupts the data of an application that
        // writes to stdout). FINE keeps the principal out of the default log.
        LOG.fine("auth=KRB5 (principal="+principalName+")");
    }

    /**
     * Verify the server's AP-REP. The AP-REP is the ONLY proof that the
     * server holds the service key. A failed verification, or a context that
     * is not complete and mutual, is fatal (#42): a rogue server can send any
     * blob tagged 0x6f, so "the server sent an AP-REP at all" proves nothing.
     * Split out so a test can drive it with a fake context.
     */
    void finishKrb5(KerberosAuth.ApReqResult apReq, byte[] apRep) throws IOException {
        try {
            KerberosAuth.verifyApRep(apReq, apRep);
        } catch (org.ietf.jgss.GSSException e) {
            throw new IOException("Kerberos: AP-REP mutual-auth verification failed ("+e.getMessage()
                +"); the server is not authenticated, refusing to continue",e);
        }
        KerberosAuth.requireMutual(apReq);
        krbCompleted=true;
    }

    /**
     * AUTH_REQ_GSS (auth code 7) — standard GSS-API, NOT the legacy sendauth
     * path in PROTOCOL.md §4. Verified live against &lt;appliance-ip&gt;/nzhost.smart.lab:
     * this appliance's Kerberos hba entry actually negotiates the modern
     * GSSAPI protocol (PostgreSQL's AuthenticationGSS/AuthenticationGSSContinue
     * codes 7/8), not AUTH_REQ_KRB5(2) — PROTOCOL.md's capture documents a
     * real exchange, but evidently not the one this particular hba rule
     * picks today. Wire framing here (probed live, not in PROTOCOL.md):
     *   C->S  send(initToken)                          -- normal HSV2 send() framing (len incl. self)
     *   S->C  'R' + int32(8)                            -- AUTH_REQ_GSS_CONTINUE
     *   S->C  int32 len + <wrapped AP-REP token>         -- NOT 'R'-prefixed, len excludes itself like send()'s payload-only convention below
     *   S->C  'R' + int32(0)                             -- AUTH_REQ_OK, once the context completes
     * Unlike the legacy path, JGSS's tokens are used AS-IS here (no GSS
     * wrapper to strip) — this appliance speaks the real GSS-API wire
     * format for this auth code, so the driver just plays JGSS's native
     * token exchange straight onto the wire.
     */
    private void doGssApiAuth() throws IOException {
        KerberosAuth.Options opts=new KerberosAuth.Options();
        opts.keytabPath=krb5Keytab; opts.principal=krb5Principal; opts.winSsoHelper=winSsoHelper; opts.winSsoHelperPath=winSsoHelperPath;
        KerberosAuth.GssApiResult r=KerberosAuth.buildGssApiToken(host, opts);
        gssLoop(r);
    }

    /** The GSS continuation loop, split from the token build so a test can
     *  drive it with a fake context. AUTH_OK is accepted only after the
     *  context is complete AND mutually authenticated (#42). */
    void gssLoop(KerberosAuth.GssApiResult r) throws IOException {
        authTrace("client initial token ("+(r.sspi!=null?"SSPI helper":"JGSS")+")", r.initToken);
        send(r.initToken);
        boolean serverSentToken=false;
        // Loop through AUTH_REQ_GSS_CONTINUE rounds until the server signals
        // AUTH_REQ_OK. A bad AP-REQ/expired ticket surfaces here as a
        // GSSException from initSecContext, translated to an actionable
        // message by KerberosAuth — never a raw stack trace to the caller.
        while(true){
            int t=readByte();
            if(t=='E') throw new IOException("GSS auth: authentication failed: "+readErrorBody()+" (frame 'E')");
            if(t!='R') throw new IOException("GSS auth: expected 'R' continuation, got '"+(char)t+"'");
            int code=readI32();
            authTrace("server auth code "+code, null);
            if(code==AUTH_REQ_OK){                // let the caller's normal post-auth loop pick up from here
                if(serverSentToken){
                    // The server sent its AP-REP: it must verify (#42).
                    KerberosAuth.requireMutual(r);
                }else if(kerberos){
                    // Measured live: NPS 11.2 (and NPS 7.2 for some client
                    // types) ends the GSS exchange with AUTH_OK and no AP-REP,
                    // so the server never proves its identity. kerberos=true
                    // asks for that proof, so refuse.
                    throw new IOException("GSS auth: the server sent AUTH_OK without an AP-REP, so it did not "
                        +"prove its identity; kerberos=true requires mutual authentication, refusing the connection");
                }else{
                    LOG.warning("smartwire: WARNING - the server ended the Kerberos exchange without an AP-REP, "
                        +"so its identity is not verified (set kerberos=true to refuse such a server)");
                }
                krbCompleted=true;
                return;
            }
            if(code!=AUTH_REQ_GSS_CONTINUE)
                throw new IOException("GSS auth: unexpected code "+code+" (expected GSS_CONTINUE=8 or OK=0)");
            serverSentToken=true;
            byte[] serverToken=readAuthToken();
            authTrace("server token", serverToken);
            byte[] next=KerberosAuth.continueGssApi(r, serverToken);
            authTrace("client next token", next);
            if(next!=null && next.length>0) send(next);
        }
    }

    /** (#107) Opt-in diagnosis with -Dsmartwire.authTrace=true: prints the
     *  framing of each GSS token (outer tag, mechanism OID, token id, inner
     *  tag, AP-REQ ap-options) to stderr. It never prints the ticket or the
     *  authenticator, which are the secret parts. */
    static void authTrace(String what, byte[] t){
        if(!Boolean.getBoolean("smartwire.authTrace")) return;
        LOG.info("smartwire authTrace: "+what+(t==null?"":": "+tokenShape(t)));
    }

    static String tokenShape(byte[] t){
        if(t==null) return "none";
        if(t.length==0) return "empty";
        StringBuilder b=new StringBuilder();
        b.append(t.length).append(" bytes, outer tag 0x").append(String.format(java.util.Locale.ROOT, "%02x", t[0]&0xFF));
        int i=1;
        if(i<t.length){ int l=t[i]&0xFF; i+= (l&0x80)!=0 ? 1+(l&0x7F) : 1; }
        if((t[0]&0xFF)==0x60 && i+1<t.length && t[i]==0x06){
            int ol=t[i+1]&0xFF; StringBuilder oid=new StringBuilder();
            for(int k=0;k<ol && i+2+k<t.length;k++) oid.append(String.format(java.util.Locale.ROOT, "%02x", t[i+2+k]&0xFF));
            b.append(", mech OID ").append(oid);
            i+=2+ol;
            if(i+1<t.length){ b.append(", token id ").append(String.format(java.util.Locale.ROOT, "%02x%02x", t[i]&0xFF, t[i+1]&0xFF)); i+=2; }
            if(i<t.length) b.append(", inner tag 0x").append(String.format(java.util.Locale.ROOT, "%02x", t[i]&0xFF));
        }
        // AP-REQ ap-options: the BIT STRING after [2] (a2 07 03 05 00).
        for(int k=0;k+8<t.length && k<64;k++)
            if((t[k]&0xFF)==0xa2 && t[k+1]==0x07 && t[k+2]==0x03 && t[k+3]==0x05 && t[k+4]==0x00){
                b.append(String.format(java.util.Locale.ROOT, ", ap-options %02x%02x%02x%02x", t[k+5]&0xFF, t[k+6]&0xFF, t[k+7]&0xFF, t[k+8]&0xFF));
                break;
            }
        return b.toString();
    }

    /** Write [int32 len][payload] where len counts only the payload bytes —
     *  the KRB5 sendauth framing convention, distinct from send()'s HSV2 framing. */
    private void writeLenPrefixed(byte[] payload) throws IOException {
        out.write(i32(payload.length));
        out.write(payload);
    }

    /** True when the caller asked for TLS in any way that a cleartext 'N'
     *  reply would void: securityLevel 3, a certificate check, or a pinned
     *  root certificate (#39). */
    /** #134 phase 2: refuse a session without forward secrecy, and a cleartext
     *  session, before the first login byte. Off by default. */
    public boolean requireForwardSecrecy;
    /** #134: the protocol and cipher suite of the TLS session, or null in cleartext. */
    public volatile String tlsProtocol, tlsCipher;

    static final java.util.logging.Logger LOG = java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc");

    /**
     * #134: null when the session is forward secret, else the reason. TLS 1.3
     * always is. Below it, only an ephemeral key exchange is: the JSSE (IANA)
     * suite names start with TLS_ECDHE_ or TLS_DHE_. TLS_RSA_* (NPS 7.2
     * negotiates TLS_RSA_WITH_AES_256_CBC_SHA256) and static TLS_ECDH_* are not.
     */
    public static String forwardSecrecyGap(String protocol, String cipher) {
        if ("TLSv1.3".equals(protocol)) return null;
        if (cipher != null && (cipher.startsWith("TLS_ECDHE_") || cipher.startsWith("TLS_DHE_")
                || cipher.startsWith("SSL_DHE_"))) return null;
        return "protocol " + protocol + ", cipher " + cipher;
    }

    /**
     * #134 (review of PR #209): with requireForwardSecrecy, offer only
     * forward-secret suites (TLS 1.3, ECDHE, DHE), so a server that prefers
     * TLS_RSA but also supports ECDHE still connects. The check after the
     * handshake stays.
     */
    private void offerOnlyForwardSecret(javax.net.ssl.SSLSocket ssl) throws IOException {
        if (!requireForwardSecrecy) return;
        java.util.List<String> keep = new java.util.ArrayList<>();
        boolean any = false;
        for (String c : ssl.getEnabledCipherSuites()) {
            boolean fs = c.startsWith("TLS_ECDHE_") || c.startsWith("TLS_DHE_")
                || c.startsWith("TLS_AES_") || c.startsWith("TLS_CHACHA20_");   // TLS 1.3 suites
            if (fs) any = true;
            if (fs || c.equals("TLS_EMPTY_RENEGOTIATION_INFO_SCSV")) keep.add(c);
        }
        if (!any) {
            closeQuietly();
            throw new IOException("requireForwardSecrecy: this JVM enables no forward-secret cipher suite;"
                + " the connection was closed before authentication.");
        }
        ssl.setEnabledCipherSuites(keep.toArray(new String[0]));
    }

    /** #216: true when a jdk.tls.disabledAlgorithms value disables the static-RSA suites. */
    public static boolean disablesStaticRsa(String disabledAlgorithms) {
        if (disabledAlgorithms == null) return false;
        for (String e : disabledAlgorithms.split(",")) {
            String t = e.trim();
            if (t.equals("TLS_RSA_*") || t.startsWith("TLS_RSA_WITH_")) return true;
        }
        return false;
    }

    /** #216: the server answered the ClientHello with handshake_failure (no
     *  common cipher suite) and this JVM disables TLS_RSA_*. NPS 7.x offers only
     *  static-RSA key exchange, so name the JVM setting and the fix. The driver
     *  does not change jdk.tls.disabledAlgorithms: it applies to the whole JVM. */
    private void staticRsaDisabled(javax.net.ssl.SSLHandshakeException e) throws IOException {
        String m = e.getMessage();
        if (m == null || !m.contains("handshake_failure")) return;
        if (!disablesStaticRsa(java.security.Security.getProperty("jdk.tls.disabledAlgorithms"))) return;
        closeQuietly();
        throw new IOException("TLS handshake failed: the server accepts none of the cipher suites this JVM offers,"
            + " and this JVM disables TLS_RSA_* (jdk.tls.disabledAlgorithms). NPS 7.x offers only static-RSA key"
            + " exchange (TLS_RSA_*), so this JVM cannot connect to it over TLS. Fix: start the JVM with"
            + " -Djava.security.properties=<file>, where the file sets jdk.tls.disabledAlgorithms to the JDK list"
            + " without TLS_RSA_*, or connect to NPS 11.x (ECDHE). The connection was closed before"
            + " authentication (" + m + ")", e);
    }

    /** #179: the driver offers only these protocols, whatever java.security enables. */
    static final String[] TLS_FLOOR = {"TLSv1.3", "TLSv1.2"};

    /** #179 (owner decision: keep the TLS 1.2 floor): a customer java.security
     *  can re-enable TLS 1.0 and 1.1; the driver never offers them. */
    private void enableTls12Floor(javax.net.ssl.SSLSocket ssl) throws IOException {
        java.util.List<String> supported = java.util.Arrays.asList(ssl.getSupportedProtocols());
        java.util.List<String> keep = new java.util.ArrayList<>();
        for (String p : TLS_FLOOR) if (supported.contains(p)) keep.add(p);
        if (keep.isEmpty()) {
            closeQuietly();
            throw new IOException("this JVM supports neither TLS 1.3 nor TLS 1.2; the driver refuses TLS 1.0 and 1.1 (#179)"
                + " and closed the connection before authentication.");
        }
        ssl.setEnabledProtocols(keep.toArray(new String[0]));
    }

    /** #179: a server that speaks only TLS 1.0 or 1.1 fails the handshake with a
     *  protocol-version error; name the server-side fix, and close before authentication. */
    private void belowTls12Floor(javax.net.ssl.SSLHandshakeException e) throws IOException {
        String m = e.getMessage();
        if (m == null) return;
        String l = m.toLowerCase(java.util.Locale.ROOT);
        if (!(l.contains("protocol_version") || l.contains("protocol version") || l.contains("no appropriate protocol"))) return;
        closeQuietly();
        throw new IOException("TLS handshake failed: the server offers only TLS 1.0 or 1.1, and the driver refuses"
            + " TLS 1.0 and 1.1 (#179). Fix on the server: set enable_tls_v12 = true in postgresql.conf (NPS 7.x)"
            + " and restart. The connection was closed before authentication (" + m + ")", e);
    }

    /** #134: a server with no forward-secret suite answers the restricted offer
     *  with the handshake_failure alert; say why, and close before authentication. */
    private void noCommonForwardSecretSuite(javax.net.ssl.SSLHandshakeException e) throws IOException {
        if (!requireForwardSecrecy || e.getMessage() == null || !e.getMessage().contains("handshake_failure")) return;
        closeQuietly();
        throw new IOException("TLS session has no forward secrecy: the server accepts none of the forward-secret"
            + " cipher suites (TLS 1.3, ECDHE, DHE) that requireForwardSecrecy offers, so the connection was closed"
            + " before authentication (" + e.getMessage() + ")", e);
    }

    /** #134: the refusal for a cleartext session when requireForwardSecrecy is set. */
    static final String FS_NEEDS_TLS = "requireForwardSecrecy needs a TLS session, but the server declined TLS"
        + " (or the security level allows cleartext); the connection was closed before authentication.";

    /** #134: after the TLS handshake, before the USER frame. Warn once per
     *  connection, or refuse and close when requireForwardSecrecy is set. */
    private void checkForwardSecrecy() throws IOException {
        javax.net.ssl.SSLSession ses = ((javax.net.ssl.SSLSocket) sock).getSession();
        tlsProtocol = ses.getProtocol();
        tlsCipher = ses.getCipherSuite();
        String gap = forwardSecrecyGap(tlsProtocol, tlsCipher);
        if (gap == null) return;
        if (requireForwardSecrecy) {
            closeQuietly();
            throw new IOException("TLS session has no forward secrecy (" + gap + "); requireForwardSecrecy refuses it,"
                + " so the connection was closed before authentication.");
        }
        LOG.warning("TLS session without forward secrecy (" + tlsProtocol + " " + tlsCipher + "): a recorded session"
            + " can be decrypted later with the server's RSA key; set requireForwardSecrecy=true to refuse such sessions");
    }

    boolean requiresTls(int securityLevel){
        return securityLevel>=3
            || "ca".equals(sslVerify) || "full".equals(sslVerify)
            || (sslRootCert!=null && !sslRootCert.isEmpty());
    }

    /** True when the caller asked for Kerberos: kerberos=true, a keytab, an
     *  explicit principal, or winSsoHelper=true (#42). Once a code 2 or code 7
     *  exchange has started, AUTH_OK is accepted only inside that exchange,
     *  after the mutual check, whatever this method returns. */
    boolean kerberosRequested(){
        return kerberos
            || (krb5Keytab!=null && !krb5Keytab.isEmpty())
            || (krb5Principal!=null && !krb5Principal.isEmpty())
            || "true".equalsIgnoreCase(winSsoHelper);
    }

    /** #141: the principal of the Java Kerberos credential (cache or keytab), for a
     *  connection with no user. No network I/O. */
    public static String kerberosPrincipal(String keytab, String principal) throws IOException {
        KerberosAuth.Options o=new KerberosAuth.Options();
        o.keytabPath=keytab; o.principal=principal;
        return KerberosAuth.defaultPrincipal(o);
    }

    /** Set once a Kerberos exchange (sendauth or GSS) completed with a
     *  verified, mutually authenticated context. */
    boolean krbCompleted=false;

    void expectN(String step) throws IOException {
        int r=readByte();
        if(r=='N') return;
        if(r=='E'){ throw new IOException(step+": authentication failed: "+readErrorBody()+" (frame 'E')"); }
        throw new IOException(step+": expected 'N' got '"+(char)r+"' ("+r+")");
    }

    /** Convenience overload: default port 5480, prefer-unsecured. */
    public void connect(String host, String db, String user, String pw) throws Exception {
        connect(host, 5480, db, user, pw, 0);
    }

    public void connect(String host, int port, String db, String user, String pw, int securityLevel) throws Exception {
        this.host=host; this.database=db; this.user=user; this.port=port;
        // #134 (amendment 2): with requireForwardSecrecy, "only unsecured" is
        // refused before any network I/O, and "prefer unsecured" asks for TLS
        // as "prefer secured" does (else the server answers 'N' although it offers TLS).
        if(requireForwardSecrecy){
            if(securityLevel==Wire.SEC_ONLY_UNSECURED) throw new IOException("requireForwardSecrecy needs a TLS session,"
                +" but securityLevel=1 (only unsecured) never asks for TLS; nothing was sent to the server.");
            if(securityLevel==Wire.SEC_PREFER_UNSECURED) securityLevel=Wire.SEC_PREFER_SECURED;
        }
        // #463: a certificate check (sslVerify=ca/full or sslRootCert) needs
        // a TLS session. Before, the driver sent the caller's level 0 or 1,
        // the server correctly answered 'N', and the error blamed an on-path
        // attacker. Now level 1 is refused before any network I/O, and level 0
        // asks for TLS. An empty sslRootCert (a tool template) is "not set",
        // and a missing or unreadable file is named before the dial.
        if(sslRootCert!=null && sslRootCert.isEmpty()) sslRootCert=null;
        boolean certCheck="ca".equals(sslVerify) || "full".equals(sslVerify) || sslRootCert!=null;
        if(certCheck){
            if(securityLevel==Wire.SEC_ONLY_UNSECURED) throw new IOException("sslVerify="+sslVerify
                +(sslRootCert!=null?" with sslRootCert":"")+" needs a TLS session, but securityLevel=1 (only unsecured)"
                +" never asks for TLS; use securityLevel=3 or leave it unset. Nothing was sent to the server.");
            if(securityLevel==Wire.SEC_PREFER_UNSECURED) securityLevel=Wire.SEC_PREFER_SECURED;
            if(sslRootCert!=null && !java.nio.file.Files.isReadable(java.nio.file.Paths.get(sslRootCert)))
                throw new IOException("sslRootCert="+sslRootCert+": the file does not exist or is not readable;"
                    +" nothing was sent to the server.");
        }
        // #381: loginTimeout bounds the TCP connect and each read of the
        // login. A timeout here closes the socket before any query runs.
        if(loginTimeoutMs>0){
            sock=new Socket();
            sock.connect(new java.net.InetSocketAddress(host,port), loginTimeoutMs);
            sock.setSoTimeout(loginTimeoutMs);
        } else sock=new Socket(host,port);
        sock.setTcpNoDelay(true);
        applyKeepAlive(sock);   // #257: before the first byte, so the whole session has it
        peerAddr=sock.getInetAddress(); peerPort=sock.getPort();   // #188: the cancel dials this peer
        in=watchedStream(sock.getInputStream(), null); out=new BufferedOutputStream(sock.getOutputStream());   // #1064

        // 1. version negotiation
        int version=6;
        send(cat(i16(HSV2_CLIENT_BEGIN), i16(version)));
        while(true){
            int r=readByte();
            if(r=='N'){ hsVersion=version; protocol2=0; break; }
            else if(r=='M'){ int d=readByte(); version=d-'0'; send(cat(i16(HSV2_CLIENT_BEGIN), i16(version))); }
            else if(r=='E') throw new IOException("version negotiation: authentication failed: "+readErrorBody()+" (frame 'E')");
            else throw new IOException("version negotiation: bad byte "+r);
        }
        LOG.fine("negotiated CP_VERSION="+hsVersion);   // #352: log, not stdout

        // 2. send database
        send(cat(i16(HSV2_DB), str(db))); expectN("send_database");

        // 3. set next data protocol (local): protocol2 was 0 -> 3,5
        protocol1=PG_PROTOCOL_3; protocol2=PG_PROTOCOL_5;

        // 4. secure session. securityLevel: 0=prefer unsecured, 1=only
        // unsecured, 2=prefer secured, 3=only secured. The server answers
        // 'S' when a TLS session will be used (client asked for it, or the
        // appliance only accepts secured sessions) — then the client sends
        // HSV2_SSL_CONNECT and immediately performs the TLS handshake on the
        // same socket. 'N' proceeds in the clear.
        send(cat(i16(HSV2_SSL_NEGOTIATE), i32(securityLevel)));
        int s=readByte();
        if(s=='N'){
            // The answer byte is CLEARTEXT: an on-path attacker can flip 'S'
            // to 'N' and strip the TLS the caller demanded. Level 3 means
            // "only secured session". A certificate check (sslVerify=ca/full
            // or sslRootCert) is a demand for TLS too: it runs only after
            // an 'S', so accepting 'N' would void it silently (#39). Fail
            // closed.
            if(requiresTls(securityLevel)){ closeQuietly(); throw new IOException(
                "server (or an on-path attacker) refused TLS ('N') but "
                +"TLS is required (securityLevel=3, sslVerify=ca/full or "
                +"sslRootCert is set); refusing to continue in cleartext"); }
            // #134 (amendment): cleartext is worse than a TLS session without forward secrecy.
            if(requireForwardSecrecy){ closeQuietly(); throw new IOException(FS_NEEDS_TLS); }
            /* unsecured session */
        }
        else if(s=='S'){
            send(cat(i16(HSV2_SSL_CONNECT), i32(0)));
            upgradeToTls();
            checkForwardSecrecy();   // #134: before the USER frame, so no login byte leaves on a refusal
        }
        else if(s=='E') throw new IOException("secure_session: authentication failed: "+readErrorBody()+" (frame 'E', securityLevel "+securityLevel+")");
        else throw new IOException("secure_session: bad byte "+s);

        // 5. handshake version2 (hsVersion 3 or 5 both route here)
        send(cat(i16(HSV2_USER), str(user))); expectN("USER");
        send(cat(i16(HSV2_PROTOCOL), i16(protocol1), i16(protocol2))); expectN("PROTOCOL");
        send(cat(i16(HSV2_REMOTE_PID), i32((int)ProcessHandle.current().pid()))); expectN("REMOTE_PID");
        send(cat(i16(HSV2_CLIENT_TYPE), i16(ANNOUNCED_CLIENT_TYPE))); expectN("CLIENT_TYPE");
        if(hsVersion==CP_VERSION_5){ send(cat(i16(HSV2_64BIT), i16(1))); expectN("64BIT_VARLENA"); }
        send(cat(i16(HSV2_CLIENT_DONE), str(""))); // no read after CLIENT_DONE

        // 6. authenticate
        int t=readByte(); if(t=='N') t=readByte();
        // #686: read the whole error text. readN(200) waited for 200 bytes; the
        // NPS text is shorter, the server closed the socket, and the reason
        // ("Password authentication failed ...") was lost in an EOFException.
        if(t=='E') throw new LoginRejectedException(readHandshakeError());
        if(t!='R') throw new IOException("auth: the server sent '"+(char)t+"' where it must send 'R'");
        int code=readI32();
        // With Kerberos requested, a password code is a downgrade: refuse it
        // before the password or its salted hash is written (#57).
        if((code==AUTH_REQ_PASSWORD || code==AUTH_REQ_MD5 || code==AUTH_REQ_SHA256) && kerberosRequested())
            throw new IOException("server requested password authentication (code "+code
                +") although Kerberos was requested; refusing to send the password");
        if(code==AUTH_REQ_OK){
            // AUTH_OK is a cleartext server claim. With Kerberos requested,
            // it counts only after a completed mutual exchange (#42).
            if(kerberosRequested() && !krbCompleted) throw new IOException(
                "server sent AUTH_OK without a Kerberos exchange although Kerberos was "
                +"requested; the server is not authenticated, refusing to continue");
        }
        else if(code==AUTH_REQ_KRB5 || code==AUTH_REQ_GSS){
            // #786: NPS sends this code also when the user name does not
            // exist. A caller who did not ask for Kerberos must not read a
            // bare "no ticket" error for a mistyped name.
            try { if(code==AUTH_REQ_KRB5) doKrb5Auth(); else doGssApiAuth(); }
            catch(LoginRejectedException e){ throw e; }
            catch(IOException e){
                if(kerberosRequested()) throw e;
                throw new AuthenticationFailedException("the server asks for Kerberos login for user '"+user+"'"
                    +" (authentication code "+code+"). NPS sends this code also when the user name"
                    +" does not exist: check the user name, or connect with kerberos=true to use"
                    +" Kerberos. The Kerberos step failed: "+e.getMessage(), e);
            }
        }
        else if((code==AUTH_REQ_PASSWORD || code==AUTH_REQ_MD5 || code==AUTH_REQ_SHA256) && pw==null)
            // #119: the server asked for a password and the connection has none.
            throw new IOException("the server requires a password for user "+user
                +" (auth code "+code+"), and the connection has none; set the password property");
        else if(code==AUTH_REQ_PASSWORD){ send(str(pw)); }
        else if(code==AUTH_REQ_MD5 || code==AUTH_REQ_SHA256){
            byte[] salt=readN(2);
            MessageDigest md=MessageDigest.getInstance(code==AUTH_REQ_MD5?"MD5":"SHA-256");
            md.update(salt); md.update(pw.getBytes(StandardCharsets.UTF_8));
            String enc=Base64.getEncoder().encodeToString(md.digest());
            while(enc.endsWith("=")) enc=enc.substring(0,enc.length()-1);
            send(str(enc));
            LOG.fine("auth="+(code==AUTH_REQ_MD5?"MD5":"SHA256"));   // #352: log, not stdout
        } else throw new IOException("unsupported auth code "+code);

        // process auth response until 'Z' (ReadyForQuery)
        while(true){
            int r=readByte();
            if(r!='R'&&r!='N'&&r!='E') readN(8); // ignore 8
            if(r=='R'){ readN(4); }
            else if(r=='K'){ byte[] k=readN(8);   // #102: int32 pid, int32 key
                backendPid=((k[0]&0xFF)<<24)|((k[1]&0xFF)<<16)|((k[2]&0xFF)<<8)|(k[3]&0xFF);
                backendKey=((k[4]&0xFF)<<24)|((k[5]&0xFF)<<16)|((k[6]&0xFF)<<8)|(k[7]&0xFF);
                haveBackendKey=true; }
            else if(r=='Z'){ break; }
            else if(r=='E'){ throw new LoginRejectedException(readHandshakeError()); }   // #686: was readN(500)
            else if(r=='N'){ /* notice */ }
        }
        // Session bootstrap. Setting nz_encoding to 'utf8' makes the server
        // send a row with no table ('D' text rows: a query with no FROM,
        // catalog views) as UTF-8 for every text type. #956 (measured live
        // on NPS 7.2 and 11.2): a table row (dbos tuple) still carries the
        // CHAR/VARCHAR bytes as they are stored (LATIN9 by default), so
        // decodeDbosTuple0 decodes them with char_varchar_encoding, and
        // NCHAR/NVARCHAR as UTF-8. The setting is per session (no
        // nzstop/nzstart, no effect on other clients). If a server ever
        // refused it, the query below throws and the login fails.
        // #381: the login is over. Clear the read timeout BEFORE the first
        // query: a read timeout mid-query closes the socket, and that can
        // restart NPS 7.2 (#188). Query time limits use cancel and drain.
        if(loginTimeoutMs>0) sock.setSoTimeout(0);
        // #1024 (owner decision): the first session statement names the client
        // release. NPS 11.2 compares it and sends JSON (from 11.0.10), JSONB
        // (from 11.1) and JSONPATH (from 11.2) only to a client of that
        // release or later. With no CLIENT_VERSION, a read of such a column
        // failed with "Client does not support JSON datatype". NPS 7.2 accepts
        // the statement too (live, #1024). A refusal fails the login.
        query("SET CLIENT_VERSION = '" + Wire.CLIENT_VERSION + "'");
        query("set nz_encoding to 'utf8'");
        utf8Session = true;
        setDateStyleAndProbeTypmod();
    }

    /**
     * Session setup, last step: SET DateStyle and (#281) the typmod probe.
     */
    void setDateStyleAndProbeTypmod() throws IOException {
        // Stable, unambiguous date parsing. #281: the same round trip also
        // measures the typmod header. NPS adds a header to the length of
        // CHAR/VARCHAR and to the precision and scale of NUMERIC in the row
        // descriptor: 16 on NPS 11.2, 12 on NPS 7.2 (raw-wire probe,
        // 2026-12-08; IBM nzgo assumes 16, so it is wrong on 7.2). A
        // VARCHAR(1) column gives the header of THIS server, with no guess
        // from a version number.
        Result probe=null;
        try { probe=query("set DateStyle to 'ISO'; SELECT CAST('' AS VARCHAR(1)) AS SW_TYPMOD_PROBE"); }
        catch(IOException e){
            // The server refused the text (it answered, the session is in
            // step): the probe must not cost the connection. SET DateStyle
            // alone, as before #281; a broken link fails here as before.
            if(!isOpen() || !String.valueOf(e.getMessage()).startsWith("query error:")) throw e;
            LOG.warning("the typmod probe failed: "+e.getMessage());
            query("set DateStyle to 'ISO'");
        }
        typmodHeader=typmodHeaderOf(probe);
        if(typmodHeader<0) LOG.warning("the typmod probe gave no header; ResultSetMetaData reports precision 0 (not known) for this session");
    }
    public boolean isOpen(){ return sock!=null && !sock.isClosed(); }

    /**
     * #828: the read timeout of the socket, in ms (0 = none). Returns the old
     * value, or -1 when the socket is not open. The timeout of a socket read
     * restarts at each read, so it is a no-data deadline: a server that keeps
     * sending never hits it, and a dead peer ends the read with a timeout.
     */
    public int setIdleReadTimeout(int ms){
        try {
            if(sock==null || sock.isClosed()) return -1;
            int old=sock.getSoTimeout();
            sock.setSoTimeout(ms);
            return old;
        } catch(IOException e){
            LOG.warning("the driver cannot set the socket read timeout: "+e.getMessage());
            return -1;
        }
    }

    /** #281: the typmod header of this session, or -1 when not measured. */
    int typmodHeader = -1;

    /**
     * #281: the header from the session probe, a VARCHAR(1) column: typmod - 1.
     * -1 when the probe gave no usable modifier: the metadata then reports
     * precision 0 ("not known"), never a guess.
     */
    public static int typmodHeaderOf(Result r){
        if(r==null || r.typmods==null || r.typmods.length!=1) return -1;
        int h=r.typmods[0]-1;
        return h>=0 && h<=64 ? h : -1;
    }

    /** CancelRequest magic (docs/session-settings.md section 7). */
    static final int CANCEL_REQUEST_CODE=80877102;

    /** The 16-byte CancelRequest: int32 16, int32 80877102, int32 pid, int32 key. */
    static byte[] cancelRequest(int pid, int key){
        return cat(i32(16), i32(CANCEL_REQUEST_CODE), i32(pid), i32(key));
    }

    /** #102: send a CancelRequest for THIS session on a new socket to the same
     *  host and port, then close it. The server sends no reply. The caller
     *  must make sure a statement of this connection runs (the guard is in
     *  SmartWireConnection). Without a 'K' message there is nothing to send. */
    /** True when this session runs over TLS. */
    public boolean hasBackendKey(){ return haveBackendKey; }

    /** 9.7: at most this many NOTICE messages per statement; older ones drop. */
    static final int MAX_NOTICES=100;
    /** Rule F (#151): at most this many bytes of NOTICE text per statement. */
    public static final int MAX_NOTICE_BYTES=1<<20;

    public boolean isTls(){ return sock instanceof javax.net.ssl.SSLSocket; }

    /** #257: the options that the last applyKeepAlive could not set; logged once per JVM. */
    private static final java.util.Set<String> keepAliveWarned = java.util.concurrent.ConcurrentHashMap.newKeySet();

    /**
     * #257: NPS sends no signal when a connection dies. A pool or a long
     * pause between statements (or a firewall that drops idle flows) then
     * finds the loss only at the next statement, and a blocking read can wait
     * for hours (Linux default idle: 7200 s). TCP keepalive finds a dead peer
     * at almost no cost: with idle 60 s, interval 15 s and count 4, in about
     * 2 minutes. A heartbeat query is not used: it adds server load.
     * The options go on the plain socket; a TLS layer later uses the same one.
     * The JDK sets TCP_KEEPIDLE, TCP_KEEPINTERVAL and TCP_KEEPCOUNT only where
     * the platform supports them (jdk.net.ExtendedSocketOptions: Linux and
     * macOS on JDK 11+, Windows from JDK 22). Where an option is missing, the
     * OS default applies, and the driver logs it once at WARNING.
     */
    /**
     * #599: the cause and the remedy when jdk.net cannot be loaded. On the
     * module path the runtime has jdk.net, but this jar is an automatic
     * module, so the module system does not resolve jdk.net. The old text
     * said the runtime had no jdk.net, which was false there.
     */
    static String jdkNetMessage(boolean runtimeHasJdkNet){
        String what="the driver cannot set the TCP keepalive idle, interval and count;"
            +" TCP keepalive is on, with the OS defaults";
        return runtimeHasJdkNet
            ? "the jdk.net module is not resolved (the driver runs on the module path); "+what
              +". Add --add-modules jdk.net to the java command to use the keepalive properties"
            : "this Java runtime has no jdk.net module (a trimmed jlink image); "+what
              +". Add jdk.net to the image to use the keepalive properties";
    }

    void applyKeepAlive(Socket s) throws IOException {
        if(!tcpKeepAlive){ s.setKeepAlive(false); return; }
        s.setKeepAlive(true);
        java.util.Set<java.net.SocketOption<?>> have=s.supportedOptions();
        try {
            setKeepAliveOption(s, have, jdk.net.ExtendedSocketOptions.TCP_KEEPIDLE, tcpKeepAliveIdle);
            setKeepAliveOption(s, have, jdk.net.ExtendedSocketOptions.TCP_KEEPINTERVAL, tcpKeepAliveInterval);
            setKeepAliveOption(s, have, jdk.net.ExtendedSocketOptions.TCP_KEEPCOUNT, tcpKeepAliveCount);
        } catch(LinkageError noJdkNet){
            // A trimmed runtime (jlink) without the jdk.net module: keepalive
            // stays on with the OS values; the connection must not fail.
            if(keepAliveWarned.add("jdk.net"))
                LOG.warning(jdkNetMessage(java.lang.module.ModuleFinder.ofSystem().find("jdk.net").isPresent())+" ("+noJdkNet+")");
        }
    }

    private static void setKeepAliveOption(Socket s, java.util.Set<java.net.SocketOption<?>> have,
                                           java.net.SocketOption<Integer> o, int v) {
        if(!have.contains(o)){
            if(keepAliveWarned.add(o.name()))
                LOG.warning(o.name()+" cannot be set on this JDK or platform ("+System.getProperty("os.name")+", Java "
                    +System.getProperty("java.version")+"); TCP keepalive is on, with the OS default for this value");
            return;
        }
        try { s.setOption(o, v); }
        catch(IOException | RuntimeException e){
            // Keepalive stays on with the OS value; the connection works.
            if(keepAliveWarned.add(o.name()+"!"))
                LOG.warning("could not set "+o.name()+"="+v+" on the session socket: "+e+"; the OS default applies");
        }
    }

    public void sendCancel() throws IOException {
        if(!haveBackendKey) throw new IOException("cancel: the server sent no BackendKeyData ('K') in the handshake");
        // #188 (F2 addenda 2 and 3): one deadline for the dial, the write and
        // the read to EOF. The server closes the cancel socket after it has
        // applied the cancel (as libpq waits for it); before that, a cancel
        // can still hit the NEXT statement of this session.
        final int total=cancelDeadlineMs;
        final long deadline=System.nanoTime()+total*1_000_000L;
        java.net.InetAddress peer=peerAddr;
        if(peer==null) throw new IOException("cancel: the session has no connected peer address");
        try(Socket c=new Socket()){
            // #188 (F2 addendum 4): the connected peer, not a new lookup of the host name.
            c.connect(new java.net.InetSocketAddress(peer,peerPort), total);   // 9.6.3
            c.setTcpNoDelay(true);
            OutputStream o=c.getOutputStream();
            o.write(cancelRequest(backendPid, backendKey)); o.flush();
            InputStream ci=c.getInputStream();
            byte[] skip=new byte[64];
            while(true){
                long left=(deadline-System.nanoTime())/1_000_000L;
                if(left<=0) throw new java.net.SocketTimeoutException("cancel: the server did not close the cancel socket within "
                    +total+" ms, so it is not certain that the cancel was applied");
                c.setSoTimeout((int)Math.min(Integer.MAX_VALUE,left));
                try { if(ci.read(skip)<0){ noteCancelSent(); return; } }
                catch(java.net.SocketTimeoutException e){ /* the loop reports the deadline */ }
            }
        }
    }

    // ---- #1064: no cancel after the complete answer (session-settings 9.10.1) ----
    // A CancelRequest that reaches NPS after the 'Z' of a statement, while
    // the session is idle in a transaction, aborts that transaction. NPS 11.2
    // then sends an extra 'E' ("Query was cancelled.") and 'Z' (#1025). If the
    // driver read them as the answer of the next statement, every later
    // statement read the answer of the statement before it: wrong data that
    // looks like success. So a cancel goes out at once only while the reader
    // waits on the server; else it is held while the reader takes the bytes
    // that are already here, and the 'Z' voids it.

    /** 9.10.1: a probe read that finds no byte within this time sends the held cancel. Tests change it. */
    public static volatile long lateCancelProbeMs = 5;
    /** 9.10.1: bytes read after the cancel moment with no 'Z' that send the held cancel. */
    public static volatile long lateCancelMaxBytes = 8L << 20;
    /** 9.10.1: time spent in reads after the cancel moment with no 'Z' that sends the held cancel. */
    public static volatile long lateCancelMaxReadMs = 1000;
    /** 9.10.1: the wall-clock bound of a held cancel; it applies also when nobody reads. Tests shorten it. */
    public static volatile long lateCancelCapMs = 30_000;
    /** 9.10.1: the longest wait for the late 'E' after a statement whose cancel went out (in a transaction). */
    public static volatile long lateCancelErrorWaitMs = 500;

    /** Tests: runs on the query thread after the query went out, before the driver reads its answer. */
    public static volatile java.util.function.Consumer<String> afterSendForTests;

    private final Object holdLock = new Object();
    /** The held cancel of the running query, or null. Guarded by holdLock. */
    private Hold hold;
    /** The reader waits in a socket read with no byte here. Guarded by holdLock. */
    private boolean sockWaiting;
    /** An external-table load sends its file (the reader does not read). Guarded by holdLock. */
    private boolean extSending;
    /** The reader is inside a socket read call, and the number of that call. Guarded by holdLock. */
    private boolean inRead;
    private long readSeq;
    /** Bytes and read time since the cancel moment of the held cancel. Guarded by holdLock. */
    private long holdBytes, holdReadNanos;
    /** The query number that a cancel went out for (-1: none). Guarded by holdLock. */
    private long sentGen = -1;
    /** A cancel went out, and its late answer ('E' and 'Z') can still come. Guarded by holdLock. */
    private boolean lateArmed;
    /** The socket reads go through WatchedIn (false for a test stream: a cancel then goes out at once). */
    private volatile boolean watched;
    /** TLS: the plain socket stream under the TLS layer (bytes there are not yet decrypted). */
    private volatile InputStream plainIn;

    /**
     * #1064: a cancel that waits for the reader. await() returns true when
     * the cancel must go out (a probe miss, a read bound, or the wall-clock
     * cap), false when the 'Z' voided it. Only one thread sends it (claim).
     */
    public final class Hold {
        static final int WAIT=0, SEND=1, VOID=2;
        private int state;
        private boolean claimed;
        /** The query number that the cancel is for. */
        public final long gen;
        /** true: a pause of a streamed set does not void it (Statement.cancel between two batches). */
        final boolean untilZ;
        /** The reader sends this cancel itself at the release (the drain of an OutOfMemoryError). */
        final boolean inline;
        private final long start=System.nanoTime();
        /** The read call that was in progress at the last look (-1: none). */
        private long seenRead=-1;
        /** True when the reader is still inside the read call of the last look. */
        private boolean readerStuck(){
            synchronized(holdLock){
                if(hold!=this) return false;
                boolean stuck=inRead && readSeq==seenRead;
                seenRead=inRead ? readSeq : -1;
                return stuck;
            }
        }
        Hold(long gen, boolean untilZ, boolean inline){ this.gen=gen; this.untilZ=untilZ; this.inline=inline; }

        /** Wait for the release or the void; at the cap the cancel goes out. */
        public boolean await() throws InterruptedException {
            while(true){
                synchronized(this){
                    if(state!=WAIT) break;
                    long left=lateCancelCapMs-(System.nanoTime()-start)/1_000_000L;
                    if(left<=0){
                        // 9.10.1: the cap also applies when nobody reads (a paused set).
                        LOG.info("a held cancel request reached the bound of "+lateCancelCapMs+" ms; the driver sends it");
                        state=SEND;
                        break;
                    }
                    wait(Math.max(1,Math.min(left,lateCancelProbeMs)));
                    if(state!=WAIT) break;
                }
                // A reader that is blocked inside one socket read (a TLS
                // record that is only partly here) takes no probe. Look at it
                // each probe time: a read call that did not return since the
                // last look is a wait on the server. The look takes holdLock,
                // so it runs outside the monitor of this hold (the reader
                // settles a hold while it has holdLock).
                if(readerStuck() && settle(SEND))
                    LOG.fine("the reader waits on the server inside one read; the driver sends the held cancel");
            }
            boolean send;
            synchronized(this){ send=state==SEND; }
            if(send) unhold(this);
            return send;
        }
        /** True for the one thread that may send this cancel. */
        public synchronized boolean claim(){ if(state!=SEND || claimed) return false; claimed=true; return true; }
        /** True when the 'Z' (or the end of the read) voided the cancel. */
        public synchronized boolean voided(){ return state==VOID; }
        synchronized boolean settle(int s){ if(state!=WAIT) return false; state=s; notifyAll(); return true; }
    }

    /** A hold that the 'Z' voided before it started: the answer is complete, send nothing. */
    private Hold voidedHold(){ Hold h=new Hold(-1,false,false); h.settle(Hold.VOID); return h; }

    private void unhold(Hold h){ synchronized(holdLock){ if(hold==h) hold=null; } }

    /**
     * #1064 (9.10.1): may a cancel for the running query go out now? null:
     * yes, send at once (the reader waits on the server, an external-table
     * load sends its file, a cancel for this query already went out, or the
     * reads are not watched). Else a Hold: call await(), and send only when
     * it returns true and claim() gives true. A hold that is voided at once
     * means that the answer is complete (the 'Z' was read): send nothing.
     * untilZ: a pause of a streamed set does not void the hold.
     */
    public Hold holdCancel(boolean untilZ){
        long gen=busyGeneration();
        synchronized(holdLock){
            if(gen<0) return voidedHold();
            if(!watched || sockWaiting || extSending || sentGen==gen) return null;
            if(hold!=null && hold.gen==gen) return hold;   // 9.10.1 rule 5: one cancel send per statement
            hold=new Hold(gen,untilZ,false);
            holdBytes=0; holdReadNanos=0;
            return hold;
        }
    }

    /** Release the held cancel (caller holds holdLock); returns it when the reader must send it itself. */
    private Hold releaseLocked(){
        Hold h=hold;
        if(h==null) return null;
        hold=null;
        h.settle(Hold.SEND);
        return h.inline && h.claim() ? h : null;
    }

    /** Void the held cancel at the 'Z' (all), or at the end of a read call (only the holds of that read). */
    private void voidHold(boolean atZ){
        synchronized(holdLock){
            Hold h=hold;
            if(h==null || (!atZ && h.untilZ)) return;
            hold=null;
            h.settle(Hold.VOID);
        }
    }

    /**
     * #1064 (9.10.1, 9.10 step 4): a drain that ends before its 'Z' closes
     * the socket. A held cancel goes out first, in this thread, so the
     * server stops the query before the close (a close under a running
     * query restarts NPS 7.2).
     */
    private void sendHeldBeforeClose(){
        Hold h;
        synchronized(holdLock){
            h=hold;
            if(h==null) return;
            hold=null;
            h.settle(Hold.SEND);
            if(!h.claim()) return;
        }
        try { sendCancel(); }
        catch(IOException | RuntimeException e){ LOG.warning("the held cancel request before the close failed: "+e.getMessage()); }
    }

    /** A cancel request went out (the server closed its socket). */
    private void noteCancelSent(){
        long gen=busyGeneration();
        synchronized(holdLock){ if(gen>=0) sentGen=gen; lateArmed=true; }
    }

    /** #1064: the bytes that are here and wait for a read (TLS: also the bytes that are not yet decrypted). */
    private int bytesHere(InputStream raw) throws IOException {
        InputStream p=plainIn;
        return raw.available()+(p!=null ? p.available() : 0);
    }

    /**
     * #1064: every socket read of the session goes through here (under the
     * BufferedInputStream). While a cancel is held, a read takes the bytes
     * that are here (probe); a probe miss or a read bound sends the cancel.
     * Else it marks the wait on the server, so a cancel goes out at once.
     * A probe looks with available() only: it never loses or reorders a
     * byte, and it does not touch the read deadline of the socket.
     */
    private int watchedRead(InputStream raw, byte[] b, int off, int len) throws IOException {
        Hold inline=null;
        boolean probe;
        synchronized(holdLock){
            Hold h=hold;
            probe=h!=null && holdBytes<lateCancelMaxBytes && holdReadNanos<lateCancelMaxReadMs*1_000_000L;
            if(h!=null && !probe){
                LOG.info("the answer did not reach its 'Z' within the read bounds after the cancel moment; the driver sends the held cancel");
                inline=releaseLocked();
            }
        }
        if(probe){
            long t0=System.nanoTime();
            int n=-2;
            try {
                long until=t0+lateCancelProbeMs*1_000_000L;
                while(true){
                    if(bytesHere(raw)>0){
                        synchronized(holdLock){ inRead=true; readSeq++; }
                        try { n=raw.read(b,off,len); }
                        finally { synchronized(holdLock){ inRead=false; } }
                        break;
                    }
                    if(System.nanoTime()-until>=0) break;
                    java.util.concurrent.locks.LockSupport.parkNanos(250_000L);
                }
            } finally {
                synchronized(holdLock){ holdReadNanos+=System.nanoTime()-t0; if(n>0) holdBytes+=n; }
            }
            if(n!=-2) return n;
            synchronized(holdLock){
                inline=releaseLocked();   // 9.10.1: no byte within the probe time: the query still runs
            }
        }
        // The reader waits on the server only when no byte is here: with
        // bytes here, the read returns at once, and the 'Z' can be in them.
        boolean none=bytesHere(raw)<=0;
        synchronized(holdLock){ sockWaiting=none; inRead=true; readSeq++; }
        try {
            if(inline!=null){
                try { sendCancel(); }
                catch(IOException | RuntimeException e){ LOG.warning("the held cancel request failed: "+e.getMessage()); }
            }
            return raw.read(b,off,len);
        } finally {
            synchronized(holdLock){ sockWaiting=false; inRead=false; }
        }
    }

    /** #1064: the session socket stream; every read goes through watchedRead. */
    private final class WatchedIn extends InputStream {
        private final InputStream raw;
        WatchedIn(InputStream raw){ this.raw=raw; }
        @Override public int read() throws IOException {
            byte[] one=new byte[1];
            int n;
            do { n=read(one,0,1); } while(n==0);
            return n<0 ? -1 : one[0]&0xFF;
        }
        @Override public int read(byte[] b, int off, int len) throws IOException {
            if(len==0) return 0;
            return watchedRead(raw,b,off,len);
        }
        @Override public int available() throws IOException { return raw.available(); }
        @Override public void close() throws IOException { raw.close(); }
    }

    /** #1064: the buffered session stream over the watched socket stream. plain: TLS only, the stream under it. */
    private InputStream watchedStream(InputStream raw, InputStream plain){
        plainIn=plain;
        watched=true;
        return new BufferedInputStream(new WatchedIn(raw));
    }

    /** #1064: an external-table load sends its file: the reader does not read, so a cancel goes out at once. */
    private void setExtSending(boolean v){
        Hold inline=null;
        synchronized(holdLock){
            extSending=v;
            if(v) inline=releaseLocked();
        }
        if(inline!=null){
            try { sendCancel(); }
            catch(IOException | RuntimeException e){ LOG.warning("the held cancel request failed: "+e.getMessage()); }
        }
    }

    /** #1064: this query went out while the late answer of an earlier cancel could still be on the way. Guarded by holdLock. */
    private boolean lateCarry;
    /** #1064: the count of messages of the current answer (the late answer can only be the first). */
    private int answerMsgs;

    /** #1064: an 'E' as the first message is the late answer of an earlier cancel (no cancel went out for this query). */
    private boolean lateCarryFor(String emsg){
        long gen;
        synchronized(abortLock){ gen=queryGen; }
        synchronized(holdLock){
            if(!lateCarry || sentGen==gen || !emsg.contains("Query was cancelled")) return false;
            lateCarry=false; lateArmed=false;
            return true;
        }
    }

    private void endLateCarry(){
        long gen;
        synchronized(abortLock){ gen=queryGen; }
        synchronized(holdLock){
            if(!lateCarry) return;
            lateCarry=false;
            if(sentGen!=gen) lateArmed=false;   // a cancel of this query keeps its own window
        }
    }

    /** #1064: wait at most ms for a byte of the server; true when one is here. */
    private boolean awaitBytes(long ms) throws IOException {
        long until=System.nanoTime()+ms*1_000_000L;
        while(in.available()<=0 && (plainIn==null || plainIn.available()<=0)){
            if(System.nanoTime()-until>=0) return false;
            java.util.concurrent.locks.LockSupport.parkNanos(1_000_000L);
        }
        return true;
    }

    /** #1064: a cancel went out, and its late answer can still come. */
    public boolean lateCancelPossible(){ synchronized(holdLock){ return lateArmed; } }

    /** #1064: the next byte without a read, or -1 when none is here or the stream cannot look ahead. */
    private int peekHere() throws IOException {
        if(!in.markSupported() || in.available()<=0) return -1;
        in.mark(1);
        int b=in.read();
        in.reset();
        return b;
    }

    /**
     * #1064: the late answer of a cancel that crossed the 'Z': 'E' and 'Z'
     * after the answer. Wait at most waitMs for it, read it, and return the
     * server text; null when none came. Bytes that are not a late 'E' mean
     * that the protocol position is unknown: the socket closes (#740).
     */
    public synchronized String takeLateCancel(long waitMs) throws IOException {
        synchronized(holdLock){ if(!lateArmed) return null; }
        if(open!=null || !isOpen()) return null;   // a paused set reads the rest first
        if(!awaitBytes(waitMs)) return null;
        // Only an 'E' is the late answer. Another byte (a NOTICE that the
        // server sends by itself) stays for the next answer, as before #1064.
        int first=peekHere();
        if(first>=0 && first!='E') return null;
        String text=null;
        for(int i=0;i<2;i++){   // a cancel and its resend can both cross the 'Z'
            int t=readByte();
            if(t!='E') throw malformed("0x"+Integer.toHexString(t)+" after the 'Z', where only the late answer of a cancel can come; the protocol position is unknown");
            readN(4);
            String m=new String(readN(readLen(0, MAX_MESSAGE_BYTES, "late error length")),StandardCharsets.UTF_8).trim();
            int z=m.indexOf('\0'); if(z>=0) m=m.substring(0,z).trim();
            if(text==null) text=m;
            if(readByte()!='Z') throw malformed("the late error of a cancel came without its 'Z'");
            readN(4); readN(readI32());
            if(peekHere()!='E') break;
        }
        if(in.available()>0) throw malformed(in.available()+" unread bytes after the late answer of a cancel; the protocol position is unknown");
        synchronized(holdLock){ lateArmed=false; }
        LOG.warning("a cancel request reached the server after the statement had ended; server: "+text);
        return text;
    }

    /**
     * #1064: the late answer of an earlier cancel was waiting before this
     * query. The driver read it and did not send the query. The message
     * starts with "query error:" (the server answered).
     */
    public static final class LateCancelAbort extends IOException {
        public final String serverText;
        public LateCancelAbort(String serverText){ this(serverText, false); }
        /** sent: the statement went out before the late answer came; the server ignored it in the aborted transaction. */
        public LateCancelAbort(String serverText, boolean sent){
            super("query error: "+serverText+" (the cancel request of an earlier statement reached the server after"
                +" that statement had ended, and the server aborted the open transaction; "
                +(sent ? "the server did not run this statement)" : "the driver did not send this statement)"));
            this.serverText=serverText;
        }
    }

    /**
     * #188: the last step of a cancel. Close the session socket only while
     * the query with number gen (from busyGeneration) still waits for its
     * 'Z'. A later query has another number, so a late drain deadline never
     * closes it (security review of PR #208). Takes no query lock. Returns
     * true when it closed.
     */
    public boolean abortIfBusy(long gen){
        synchronized(abortLock){
            if(!reading || queryGen!=gen) return false;
            closeQuietly();
            return true;
        }
    }

    /** #188: the number of the query that waits for its 'Z' now, or -1 when none does. */
    public long busyGeneration(){ synchronized(abortLock){ return reading ? queryGen : -1; } }

    private void setReading(boolean v){
        synchronized(abortLock){ if(v) queryGen++; reading=v; }
        // #1064 (9.10.1): the 'Z' (or the end of the answer) voids a held
        // cancel: a cancel now would reach an idle session.
        if(!v) voidHold(true);
    }

    /** #188: true while a query waits for its 'Z'. */
    public boolean isBusy(){ synchronized(abortLock){ return reading; } }
    public void close() throws IOException {
        // #1064 (9.10 step 4): a close while a query still waits for its 'Z'
        // sends a held cancel first, so the server stops the query.
        if(isBusy()) sendHeldBeforeClose();
        if(sock!=null) sock.close();
    }

    // ---- Query + result decoding (increment 1b) --------------------------
    // Minimal result: column names, type OIDs, rows as decoded Strings. NPS
    // sends values as text; CHAR/VARCHAR are LATIN9, others UTF-8.
    public static final class Result {
        public final String[] colNames; public final int[] oids;
        public final java.util.List<String[]> rows = new java.util.ArrayList<>();
        /** #150 review M2: rows of this set that maxRows read and dropped, and the cap then. */
        public long droppedRows; public int cap;
        /** #281: the type modifier of each column as the row descriptor
         *  ('T') sent it, or null when not known. -1 means "no modifier". */
        public final int[] typmods;
        /** #281: the server header inside a typmod (16 on NPS 11.2, 12 on
         *  NPS 7.2, measured once per session), or -1 when not known. */
        public final int typmodHeader;
        public Result(String[] n, int[] o){ this(n,o,null,-1); }
        public Result(String[] n, int[] o, int[] m, int header){ colNames=n; oids=o; typmods=m; typmodHeader=header; }
        /** The column shape without the rows (names, types, modifiers). */
        public Result shape(){ return new Result(colNames,oids,typmods,typmodHeader); }
        public int cols(){ return colNames.length; }
        /** #816: true while rows of this set wait on the socket (a streamed set). */
        public volatile boolean more;
        /** #816: the rows of this set that earlier batches gave and dropped from {@link #rows}. */
        public long consumed;
        /** #816: the results of the statements after a streamed set, known when the answer ends; else null. */
        public java.util.List<Step> tail;
        /** #816: the error that ended the answer of a streamed set after it left the caller's hands, or null. */
        public IOException failure;
        /** #816: the driver sent a cancel request for this set (Statement.cancel or the query timeout; #828: never a close). */
        public volatile boolean cancelSent;
    }

    /**
     * #150: one result of a query, in the order of the statements in the SQL
     * text. A statement that returns rows ('T' ... 'C') gives a row set; any
     * other statement gives the row count of its command tag (0 when the tag
     * has no count, for example CREATE TABLE or SET).
     */
    public static final class Step {
        /** The rows, or null for a statement with no row set. */
        public final Result rows;
        /** -1 for a row set; else the row count of the tag (0 when it has none). */
        public final long updateCount;   // #598: a count above Integer.MAX_VALUE is real
        /** The command tag, for example "INSERT 0 1" or "SELECT". */
        public final String tag;
        public Step(Result rows, long updateCount, String tag){ this.rows=rows; this.updateCount=updateCount; this.tag=tag; }
    }

    /** #150: the results of the last query() call, one per completed statement.
     *  When a statement fails, the steps of the statements before it stay here. */
    public final java.util.List<Step> lastSteps = new java.util.ArrayList<>();

    /** #150 (security review): at most this many results are stored per query.
     *  A longer script still runs to its end; the driver reads the rest of the
     *  answer to 'Z', stores nothing more, and counts what it dropped. */
    public static final int MAX_STEPS = 10_000;
    /** #150: the number of results of the last query past MAX_STEPS (not stored). */
    public int lastDroppedSteps;

    /** #161: Statement.setMaxRows for the running query; rows past it are read and dropped. 0 = no limit. */
    public int maxRows = 0;

    /** Affected-row count parsed from the last command tag ('C' message),
     *  e.g. "INSERT 0 5" or "UPDATE 3"; -1 when the tag carried no count. */
    public long lastUpdateCount = -1;
    /** The last command tags of the last query, for diagnostics (at most MAX_NOTICES). */
    public final java.util.List<String> lastCommandTags = new java.util.ArrayList<>();
    /** #140: the last transaction tag of the last query (BEGIN, COMMIT or ROLLBACK), or null.
     *  Kept apart from lastCommandTags, so a long script cannot push it out. */
    public String lastTxTag;
    /** #140: the number of tags after lastTxTag in the last query (statements that ran after it). */
    public int tagsAfterTxTag;
    /** #140: the server ignored a statement of the last query (tag *ABORT STATE*). */
    public boolean sawAbortState;

    // True once the session is switched to UTF-8 (see connect() bootstrap).
    // Governs how text column bytes are turned into Java Strings.
    private boolean utf8Session = false;

    /** #956: the decode of a CHAR or VARCHAR value of a table row (see CharEncoding). */
    public CharEncoding charVarcharEncoding = CharEncoding.LATIN9;
    /** #956: REPORT, not REPLACE: a byte that is not UTF-8 must never become U+FFFD in silence. */
    private final java.nio.charset.CharsetDecoder utf8Strict = StandardCharsets.UTF_8.newDecoder()
        .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
        .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT);
    /** #956: the first CHAR or VARCHAR decode error of this answer, reported at its 'Z'. */
    private String charFailure;

    /**
     * #1063 (session-settings 9.11): the decode of a JSON, JSONB or JSONPATH
     * value. NPS 11.2 has no fixed wire encoding for these types: it sends
     * LATIN9 bytes when every character of the value exists in LATIN9, and
     * the UTF-8 bytes of the whole value otherwise. The wire has no marker.
     * AUTO reads UTF-8 and, when the bytes are not valid UTF-8, LATIN9; it
     * never fails. UTF8 and LATIN9 force one decode (UTF8 can refuse a byte).
     */
    public enum JsonEncoding { AUTO, UTF8, LATIN9 }
    /** #1063: the connection option json_encoding. */
    public JsonEncoding jsonEncoding = JsonEncoding.AUTO;

    /** #1063: the text of a JSON, JSONB or JSONPATH value by the rule of mode. */
    public static String decodeJson(byte[] v, JsonEncoding mode) throws java.nio.charset.CharacterCodingException {
        if(mode==JsonEncoding.LATIN9) return Latin9.decode(v);
        if(mode==JsonEncoding.UTF8) return Latin9.utf8(v);
        // Strict UTF-8 first: a lossy decode would never reach the LATIN9 branch.
        try { return Latin9.utf8(v); }
        catch(java.nio.charset.CharacterCodingException e){ return Latin9.decode(v); }
    }

    /** #1063: the row-descriptor type of a text row is JSON, JSONB or JSONPATH. */
    static boolean isJsonOid(int oid){ return oid==Wire.OID_JSON || oid==Wire.OID_JSONB || oid==Wire.OID_JSONPATH; }

    /** #956: the text of the stored bytes of a CHAR or VARCHAR field (column index col). */
    private String decodeChar(byte[] v, int col) throws CharDecodeFailure {
        switch(charVarcharEncoding){
        case LATIN1: return new String(v, StandardCharsets.ISO_8859_1);
        case UTF8:
            try { return utf8Strict.decode(java.nio.ByteBuffer.wrap(v)).toString(); }
            catch(java.nio.charset.CharacterCodingException e){ throw new CharDecodeFailure(col); }
        default: return Latin9.decode(v);
        }
    }

    private byte[] rbuf; private int rpos;
    private int gI16(){ int v=((rbuf[rpos]&0xFF)<<8)|(rbuf[rpos+1]&0xFF); rpos+=2; return v; }
    private long gI32(){ long v=((rbuf[rpos]&0xFFL)<<24)|((rbuf[rpos+1]&0xFFL)<<16)|((rbuf[rpos+2]&0xFFL)<<8)|(rbuf[rpos+3]&0xFFL); rpos+=4; return v; }
    private int gByte(){ return rbuf[rpos++]&0xFF; }
    private String gStr(){ int st=rpos; while(rbuf[rpos]!=0) rpos++; String r=new String(rbuf,st,rpos-st,StandardCharsets.UTF_8); rpos++; return r; }
    /** The row-descriptor type OID of VARBINARY (measured on NPS 7.2 and 11.2). */
    public static final int OID_VARBINARY=2568;
    /** #354: the row-descriptor type OID of ST_GEOMETRY (measured on NPS 11.2 and 7.2, 2026-12-08). */
    public static final int OID_GEOMETRY=2552;
    /** #354: a column of raw bytes (VARBINARY, ST_GEOMETRY): the cell holds one char per byte. */
    public static boolean isBinaryOid(int oid){ return oid==OID_VARBINARY || oid==OID_GEOMETRY; }
    private static boolean isCharType(int oid){ return oid==18||oid==1042||oid==1043; } // char/bpchar/varchar

    /**
     * Turn a text column's raw bytes into a Java String using the correct
     * charset. On a UTF-8 session (our default) all text is UTF-8. Under the
     * server's default encoding, CHAR/VARCHAR arrive as LATIN9 (ISO 8859-15)
     * while NCHAR/NVARCHAR/TEXT arrive as UTF-8 — so only the char family
     * needs the LATIN9 decoder.
     */
    private String decodeText(int oid, byte[] v) throws java.nio.charset.CharacterCodingException {
        // #1063: the JSON types follow their own rule on the text-row path too.
        if(isJsonOid(oid)) return decodeJson(v, jsonEncoding);
        return decodeCell(oid, v, utf8Session);
    }

    /** The same decode as a static, so a test can run it without a socket.
     *  #996: a value that must be UTF-8 and is not throws, never gives U+FFFD. */
    public static String decodeCell(int oid, byte[] v, boolean utf8Session) throws java.nio.charset.CharacterCodingException {
        // #331: VARBINARY is raw bytes, not text. Decoding it as text turned
        // byte 0xFF into '?' with no error. ISO-8859-1 maps each byte to one
        // char and back, so the String cell holds the bytes without loss. The
        // DBOS path (NZ_BINARY) already did the same. The result set turns the
        // cell into byte[] (getBytes) or hex (getString).
        // #674: a text row (a query with no FROM) carries VARBINARY as the
        // literal X'00FF' (measured on NPS 7.2 and 11.2), so getBytes gave the
        // 7 bytes of the text. Decode X'hex' as for ST_GEOMETRY; any other
        // form keeps its bytes.
        if(oid==OID_VARBINARY) return geometryCell(v);
        // #674: a text row carries BOOLEAN as t/f; the DBOS tuple path gives
        // true/false. getString must give the same text on both paths.
        if(oid==16 && v.length==1){
            if(v[0]=='t') return "true";
            if(v[0]=='f') return "false";
        }
        // #354: a computed ST_GEOMETRY value comes in a text row as the
        // literal X'01FF80' (measured), a table column comes as raw bytes in
        // a dbos tuple. Before, the text was decoded as UTF-8, and getBytes
        // gave the UTF-8 re-encoding (0xFF became C3 BF). Keep the bytes.
        if(oid==OID_GEOMETRY) return geometryCell(v);
        if(utf8Session) return Latin9.utf8(v);
        return isCharType(oid) ? Latin9.decode(v) : Latin9.utf8(v);
    }

    /** #354: X'hex' gives the bytes it spells; any other form keeps its bytes one char per byte. */
    static String geometryCell(byte[] v){
        int n=v.length;
        if(n>=3 && (v[0]=='X'||v[0]=='x') && v[1]=='\'' && v[n-1]=='\'' && (n-3)%2==0){
            char[] out=new char[(n-3)/2];
            for(int i=0;i<out.length;i++){
                int hi=Character.digit(v[2+2*i],16), lo=Character.digit(v[3+2*i],16);
                if(hi<0||lo<0) return new String(v, StandardCharsets.ISO_8859_1);
                out[i]=(char)(hi*16+lo);
            }
            return new String(out);
        }
        return new String(v, StandardCharsets.ISO_8859_1);
    }

    // ---- dbos tuple decoding ----------------------------------------------
    // DBOS is the appliance's storage/execution engine. Its tuples are
    // little-endian (unlike the big-endian message envelope): fixed-size
    // fields sit at byte offsets from the start of the record, variable-size
    // fields are appended after fixedFieldsSize, each prefixed with a
    // little-endian uint16 that INCLUDES its own two bytes, padded to even
    // length. A leading null bitmap (bit k = physical field k, LSB-first
    // within each byte) starts at record offset 2.
    //
    // Field type codes (the DBOS enum, not PG OIDs):
    static final int NZ_RECADDR=1, NZ_DOUBLE=2, NZ_INT=3, NZ_FLOAT=4, NZ_MONEY=5,
        NZ_DATE=6, NZ_NUMERIC=7, NZ_TIME=8, NZ_TIMESTAMP=9, NZ_INTERVAL=10,
        NZ_TIMETZ=11, NZ_BOOL=12, NZ_INT1=13, NZ_BINARY=14, NZ_CHAR=15,
        NZ_VARCHAR=16, NZ_UNKNOWN=18, NZ_INT2=19, NZ_INT8=20, NZ_VARFIXEDCHAR=21,
        NZ_GEOMETRY=22, NZ_VARBINARY=23, NZ_NCHAR=25, NZ_NVARCHAR=26,
        NZ_JSON=30, NZ_JSONB=31, NZ_JSONPATH=32;

    /** Per-statement dbos tuple descriptor from the 'X' message. */
    static final class DbosDesc {
        int nullsAllowed, fixedFieldsSize, numFields;
        int[] type, size, trueSize, offset, physField, fixedSize;
    }
    private DbosDesc dbos;
    static final int MAX_DBOS_FIELD_SIZE=65536;

    private DbosDesc parseDbosDescriptor() throws IOException {
        DbosDesc d=new DbosDesc();
        gI32();                       // version
        d.nullsAllowed=(int)gI32();
        gI32(); gI32();               // sizeWord, sizeWordSize
        gI32(); gI32();               // numFixedFields, numVaryingFields
        d.fixedFieldsSize=(int)gI32();
        gI32();                       // maxRecordSize
        d.numFields=(int)gI32();
        // #56/#59: the count and the sizes come from the server. A count the
        // body cannot hold is malformed (it would size the arrays below).
        if(d.numFields<0 || d.numFields>(rbuf.length-rpos)/36)
            throw new IOException("malformed 'X' dbos descriptor: "+d.numFields+" fields in "+rbuf.length+" bytes");
        d.type=new int[d.numFields]; d.size=new int[d.numFields];
        d.trueSize=new int[d.numFields]; d.offset=new int[d.numFields];
        d.physField=new int[d.numFields]; d.fixedSize=new int[d.numFields];
        for(int i=0;i<d.numFields;i++){
            d.type[i]=(int)gI32(); d.size[i]=(int)gI32(); d.trueSize[i]=(int)gI32();
            // A Netezza row holds at most 64 KiB; the size drives the CHAR padding.
            if(d.size[i]<0 || d.size[i]>MAX_DBOS_FIELD_SIZE)
                throw new IOException("malformed row descriptor: field size "+d.size[i]+" out of range");
            d.offset[i]=(int)gI32(); d.physField[i]=(int)gI32();
            gI32();                   // logField (unused)
            gI32();                   // nullAllowed (per-field; record-level flag governs)
            d.fixedSize[i]=(int)gI32();
            gI32();                   // springField (unused)
        }
        // Trailing DateStyle/EuroDates (+ DBcharset/EnableTime24 on newer
        // protocols) — we render dates ourselves, so skip whatever remains.
        rpos=rbuf.length;
        return d;
    }

    // Little-endian primitive reads from the current tuple record.
    private static int leU16(byte[] b,int o){ return (b[o]&0xFF)|((b[o+1]&0xFF)<<8); }
    private static int leI32(byte[] b,int o){ return (b[o]&0xFF)|((b[o+1]&0xFF)<<8)|((b[o+2]&0xFF)<<16)|((b[o+3]&0xFF)<<24); }
    private static long leI64(byte[] b,int o){ long v=0; for(int i=7;i>=0;i--) v=(v<<8)|(b[o+i]&0xFF); return v; }

    /** Byte offset of field i inside the record: fixed fields by offset,
     *  varying fields by walking the length-prefixed chain (offset = index). */
    static int fieldPos(DbosDesc d, byte[] rec, int i) throws IOException {
        if(d.fixedSize[i]!=0) return d.offset[i];
        // #72: the varying index comes from the server. Bound it by the field
        // count and require each length word (it includes itself) to be >= 2
        // inside the record, so the walk always moves forward and stops at
        // the record end (as Perl Client.pm and Go/.NET do).
        if(d.offset[i]<0 || d.offset[i]>d.numFields)
            throw new IOException("malformed dbos tuple: varying index "+d.offset[i]+" out of range 0.."+d.numFields);
        int p=d.fixedFieldsSize;
        for(int v=0; v<d.offset[i]; v++){
            if(p<0 || p+2>rec.length) throw new IOException("malformed dbos tuple: varying field past record end");
            int len=leU16(rec,p);
            if(len<2) throw new IOException("malformed dbos tuple: varying field length "+len);
            p += (len%2==0) ? len : len+1;   // records pad varying fields to even length
        }
        return p;
    }

    /** #81: payload length of the varying field at p. The uint16 word counts
     *  itself, so it must be >= 2 and the payload must end inside the record. */
    private IOException badVar(String why) { return malformed("dbos tuple varying field "+why); }
    private int varLen(byte[] rec, int p) throws IOException {
        if(p<0 || p+2>rec.length) throw badVar("past record end");
        int w=leU16(rec,p);
        if(w<2 || p+w>rec.length) throw badVar("length "+w+" at offset "+p+" outside a "+rec.length+"-byte record");
        return w-2;
    }

    /** Decode one 'Y' message body (already in rbuf) into a row of Strings. */
    private String[] decodeDbosTuple(int cols) throws IOException {
        if(dbos==null) throw new IOException("dbos tuple ('Y') before descriptor ('X')");
        // #81: every length below comes from the server. Bound it by the bytes
        // the body actually holds BEFORE the allocation, and turn any other
        // out-of-record index into a protocol error that closes the socket,
        // never an unchecked exception that escapes the JDBC API.
        try {
            return decodeDbosTuple0(cols);
        } catch (IndexOutOfBoundsException | NegativeArraySizeException e) {
            throw malformed("dbos tuple field outside the record ("+e.getClass().getSimpleName()+")");
        }
    }

    private String[] decodeDbosTuple0(int cols) throws IOException {
        if(rbuf.length-rpos<4) throw malformed("dbos tuple shorter than its length word");
        long recLen0=gI32();
        if(recLen0>rbuf.length-rpos)
            throw malformed("dbos tuple length "+recLen0+" exceeds the "+(rbuf.length-rpos)+" bytes in the message");
        int recLen=(int)recLen0;
        byte[] rec=new byte[recLen];
        System.arraycopy(rbuf,rpos,rec,0,recLen);
        DbosDesc d=dbos;
        String[] row=new String[cols];
        for(int i=0;i<cols && i<d.numFields;i++){
            // null bitmap starts at record offset 2; bit index = physical field
            int ph=d.physField[i];
            boolean isNull = d.nullsAllowed!=0 && ((rec[2+ph/8]>>(ph%8))&1)!=0;
            if(isNull){ row[i]=null; continue; }
            int p=fieldPos(d,rec,i);
            int flen=d.size[i];
            switch(d.type[i]){
            case NZ_INT1: row[i]=String.valueOf(rec[p]); break;
            case NZ_INT2: row[i]=String.valueOf((short)leU16(rec,p)); break;
            case NZ_INT:  row[i]=String.valueOf(leI32(rec,p)); break;
            case NZ_INT8: row[i]=String.valueOf(leI64(rec,p)); break;
            case NZ_DOUBLE: row[i]=trimFloat(Double.toString(Double.longBitsToDouble(leI64(rec,p)))); break;
            case NZ_FLOAT:  row[i]=trimFloat(Float.toString(Float.intBitsToFloat(leI32(rec,p)))); break;
            case NZ_BOOL: row[i]= rec[p]!=0 ? "true" : "false"; break;
            case NZ_CHAR: {              // fixed-width CHAR: stored bytes (#956), exactly size bytes
                byte[] v=new byte[flen]; System.arraycopy(rec,p,v,0,flen);
                row[i]=decodeChar(v,i);
                break;
            }
            case NZ_VARCHAR: case NZ_VARFIXEDCHAR: {  // stored bytes (#956), uint16 length incl. itself
                int n=varLen(rec,p);
                // CHAR stored varying: pad to the declared width. #956: the
                // width counts bytes, so pad the bytes before the decode. A
                // pad of the decoded text added one space too many for each
                // extra byte of a UTF-8 character.
                int w=(d.type[i]==NZ_VARFIXEDCHAR && n<flen) ? flen : n;
                // Speed: with no pad and the default decode, read the value in place (no copy of its bytes).
                if(w==n && charVarcharEncoding==CharEncoding.LATIN9){ row[i]=Latin9.decode(rec,p+2,n); break; }
                byte[] v=new byte[w]; System.arraycopy(rec,p+2,v,0,n);
                for(int k=n;k<w;k++) v[k]=' ';
                row[i]=decodeChar(v,i);
                break;
            }
            case NZ_JSON: case NZ_JSONB: case NZ_JSONPATH: {
                int n=varLen(rec,p);                  // #1063: UTF-8 or LATIN9 on the wire, no marker
                byte[] v=new byte[n]; System.arraycopy(rec,p+2,v,0,n);
                try { row[i]=decodeJson(v, jsonEncoding); }
                // Only json_encoding=utf8 can refuse a byte (22021, reported at 'Z').
                catch(java.nio.charset.CharacterCodingException e){ throw new CharDecodeFailure(i, utf8TypeName(d.type[i])); }
                break;
            }
            case NZ_NCHAR: case NZ_NVARCHAR: {
                int n=varLen(rec,p);                  // UTF-8 on the wire
                // #996: strict. A lossy decode gave U+FFFD for a damaged
                // value with no error; the 'Y' handler reports the failure at 'Z'.
                // Speed: the value is decoded in place (no copy of its bytes).
                String s;
                try { s=Latin9.utf8(rec,p+2,n); }
                catch(java.nio.charset.CharacterCodingException e){ throw new CharDecodeFailure(i, utf8TypeName(d.type[i])); }
                if(d.type[i]==NZ_NCHAR) s=padNchar(s,flen);
                row[i]=s;
                break;
            }
            case NZ_BINARY: case NZ_VARBINARY: case NZ_GEOMETRY: {
                int n=varLen(rec,p);                  // raw bytes; ISO-8859-1 preserves them 1:1
                row[i]=new String(rec,p+2,n,StandardCharsets.ISO_8859_1);
                break;
            }
            case NZ_DATE: {              // int32 days since 2000-01-01 → civil date
                row[i]=fmtDate(leI32(rec,p));
                break;
            }
            case NZ_TIME: {              // int64 microseconds since midnight
                row[i]=fmtTime(leI64(rec,p));
                break;
            }
            case NZ_TIMESTAMP: {         // int64 microseconds since 2000-01-01 00:00
                row[i]=fmtTimestamp(leI64(rec,p));
                break;
            }
            case NZ_INTERVAL: {          // int64 microseconds + int32 months
                row[i]=fmtInterval(leI64(rec,p),leI32(rec,p+8));
                break;
            }
            case NZ_TIMETZ: {            // int64 microseconds + int32 zone seconds (west positive)
                long us=leI64(rec,p); int zone=leI32(rec,p+8);
                int zh=Math.abs(zone)/3600, zm=(Math.abs(zone)%3600)/60;
                row[i]=fmtTime(us)+(zone<=0?"+":"-")+String.format(java.util.Locale.ROOT, "%02d",zh)+(zm!=0?String.format(java.util.Locale.ROOT, ":%02d",zm):"");
                break;
            }
            case NZ_NUMERIC: {
                // size packs precision/scale; value is 1/2/4 little-endian
                // 32-bit words, most-significant word first, two's complement.
                row[i]=numericText(rec,p,d.size[i]);
                break;
            }
            case NZ_UNKNOWN: default: {  // untyped literal / unhandled: try varying-text decode
                int n=leU16(rec,p)-2;
                row[i]=new String(rec,p+2,Math.max(n,0),StandardCharsets.UTF_8);
                break;
            }
            }
        }
        return row;
    }

    /** The text of a NUMERIC field at rec[p]: size packs precision and scale; the value is 1, 2 or 4
     *  little-endian 32-bit words, most significant word first, two's complement.
     *  Speed: up to 18 digits (one or two words) the value fits a long, so no BigInteger is built. */
    static String numericText(byte[] rec,int p,int size){
        int prec=(size>>8)&0x7F, scale=size&0xFF;
        int words = prec<=9 ? 1 : prec<=18 ? 2 : 4;
        if(words<=2){
            long u = words==1 ? (long)leI32(rec,p)
                              : (((long)leI32(rec,p))<<32) | (leI32(rec,p+4)&0xFFFFFFFFL);
            return java.math.BigDecimal.valueOf(u,scale).toPlainString();
        }
        byte[] be=new byte[words*4];
        for(int w=0;w<words;w++){
            int v=leI32(rec,p+w*4);
            be[w*4]=(byte)(v>>>24); be[w*4+1]=(byte)(v>>>16); be[w*4+2]=(byte)(v>>>8); be[w*4+3]=(byte)v;
        }
        return new java.math.BigDecimal(new java.math.BigInteger(be),scale).toPlainString();
    }

    /** #996: the SQL name of a UTF-8 DBOS type, for the decode error text. */
    static String utf8TypeName(int t){
        switch(t){
        case NZ_NCHAR: return "NCHAR";
        case NZ_NVARCHAR: return "NVARCHAR";
        case NZ_JSON: return "JSON";
        case NZ_JSONB: return "JSONB";
        case NZ_JSONPATH: return "JSONPATH";
        default: return "text-format";
        }
    }

    /** #956/#996: the decode error text, reported at the 'Z' of the answer. */
    static String charFailureText(int c, String name, String utf8Type){
        String tail=". The server completed the SQL text, and the driver read the rest of the answer; the connection stays open";
        if(utf8Type==null)
            return "column "+(c+1)+" ("+name+"): the bytes of a CHAR or VARCHAR value"
                +" are not valid UTF-8 (char_varchar_encoding=utf8). Set char_varchar_encoding to the encoding of the stored"
                +" data: latin9 is the NPS storage encoding"+tail;
        // #996: NPS sends this type as UTF-8, so no driver option applies: the
        // stored value or the answer is damaged.
        return "column "+(c+1)+" ("+name+"): the bytes of a "+utf8Type+" value are not valid UTF-8"+tail;
    }

    /** Drop a trailing ".0" so whole floats render like the PG text format. */
    private static String trimFloat(String s){ return s.endsWith(".0") ? s.substring(0,s.length()-2) : s; }

    /** #357: NCHAR(n) pads to n characters. The descriptor size of an
     *  NCHAR column is the declared width in characters (measured on NPS 7.2
     *  and 11.2: NCHAR(10) gives 10; see also #376). The old flen/4 padded
     *  NCHAR(10) to 2 characters. The count is in code points, not UTF-16
     *  units, so an emoji (a surrogate pair) counts as one character. */
    static String padNchar(String s,int width){
        int n=s.codePointCount(0,s.length());
        return n<width ? s+" ".repeat(width-n) : s;
    }

    /** #357: the civil date as NPS prints it. j2date gives the astronomical
     *  year (0 = 1 BC, -43 = 44 BC). The old "%04d" printed "0000" and "-043"
     *  with no era, so getDate read year 0 as the AD date 0001-01-01. Now a
     *  year at or below 0 prints as "yyyy-mm-dd BC", as the server does, and
     *  the " BC" guards of getDate and getTimestamp fire. */
    static String fmtDate(long daysSince2000){
        int[] ymd=j2date(daysSince2000+date2j(2000,1,1));
        StringBuilder sb=new StringBuilder(16);
        appendDate(sb, ymd);
        return sb.toString();
    }

    /** The date text of {year, month, day}: "yyyy-mm-dd", or "yyyy-mm-dd BC" for a year at or below 0.
     *  Speed (the SELECT * decode): String.format cost more than the rest of the row. The text is
     *  the same as "%04d-%02d-%02d"; RowDecodeFmtTest compares both over a wide range. */
    private static void appendDate(StringBuilder sb, int[] ymd){
        int y=ymd[0];
        appendPadded(sb, y>0 ? y : 1-(long)y, 4);
        sb.append('-'); appendPadded(sb, ymd[1], 2);
        sb.append('-'); appendPadded(sb, ymd[2], 2);
        if(y<=0) sb.append(" BC");
    }

    /** v (not negative) in decimal with at least width digits, zero padded: the text of "%0{width}d". */
    private static void appendPadded(StringBuilder sb, long v, int width){
        if(v<0){ sb.append(String.format(java.util.Locale.ROOT, "%0"+width+"d", v)); return; }   // never for a valid value
        int len=1; for(long t=v; t>=10; t/=10) len++;
        for(int i=len; i<width; i++) sb.append('0');
        sb.append(v);
    }

    /** #357: a timestamp; the era goes after the time ("... 10:00:00 BC"). */
    static String fmtTimestamp(long us){
        long days=us/86_400_000_000L, rem=us%86_400_000_000L;
        if(rem<0){ rem+=86_400_000_000L; days--; }
        int[] ymd=j2date(days+date2j(2000,1,1));
        boolean bc=ymd[0]<=0;
        StringBuilder sb=new StringBuilder(32);
        // The date without its " BC": the era goes after the time.
        appendPadded(sb, bc ? 1-(long)ymd[0] : ymd[0], 4);
        sb.append('-'); appendPadded(sb, ymd[1], 2);
        sb.append('-'); appendPadded(sb, ymd[2], 2);
        sb.append(' ');
        appendTime(sb, rem);
        if(bc) sb.append(" BC");
        return sb.toString();
    }

    /** #357: an interval as NPS prints it ("-1 day -02:00:00", "-04:05:06").
     *  The old code printed fmtTime(Math.abs(rem)), so the sign of the time
     *  part was lost, and with no day part the whole value turned positive. */
    static String fmtInterval(long us,int months){
        StringBuilder sb=new StringBuilder();
        if(months!=0){
            int y=months/12, m=months%12;
            if(y!=0) sb.append(y).append(Math.abs(y)==1?" year ":" years ");
            if(m!=0) sb.append(m).append(Math.abs(m)==1?" mon ":" mons ");
        }
        long days=us/86_400_000_000L, rem=us%86_400_000_000L;
        if(days!=0) sb.append(days).append(Math.abs(days)==1?" day ":" days ");
        if(rem!=0 || sb.length()==0) sb.append(rem<0?"-":"").append(fmtTime(Math.abs(rem)));
        return sb.toString().trim();
    }

    static String fmtTime(long micros){
        StringBuilder sb=new StringBuilder(16);
        appendTime(sb, micros);
        return sb.toString();
    }

    /** hh:mm:ss, then the fraction with no trailing zeros (the text of "%02d:%02d:%02d" and ".%06d" less "0+$"). */
    private static void appendTime(StringBuilder sb, long micros){
        if(micros<0){   // never for a valid time; keeps the old text for any input
            long s=micros/1_000_000L, frac=micros%1_000_000L;
            sb.append(String.format(java.util.Locale.ROOT, "%02d:%02d:%02d",s/3600,(s%3600)/60,s%60));
            if(frac!=0) sb.append(String.format(java.util.Locale.ROOT, ".%06d",frac).replaceAll("0+$",""));
            return;
        }
        long s=micros/1_000_000L, frac=micros%1_000_000L;
        appendPadded(sb, s/3600, 2); sb.append(':');
        appendPadded(sb, (s%3600)/60, 2); sb.append(':');
        appendPadded(sb, s%60, 2);
        if(frac!=0){
            sb.append('.');
            int start=sb.length();
            appendPadded(sb, frac, 6);
            int end=sb.length();
            while(sb.charAt(end-1)=='0') end--;
            sb.setLength(end);
        }
    }

    /** Gregorian calendar → Julian day number (PostgreSQL's date2j). */
    private static long date2j(int y,int m,int d){
        int m12=(m-14)/12;
        return (1461L*(y+4800+m12))/4 + (367L*(m-2-12*m12))/12 - (3L*((y+4900+m12)/100))/4 + d - 32075;
    }
    /** Julian day number → {year, month, day} (PostgreSQL's j2date). */
    private static int[] j2date(long jd){
        long l=jd+68569, n=(4*l)/146097; l-=(146097*n+3)/4;
        long i=(4000*(l+1))/1461001; l+=31-(1461*i)/4;
        long j=(80*l)/2447, day=l-(2447*j)/80; l=j/11;
        long month=(j+2)-12*l, year=100*(n-49)+i+l;
        return new int[]{(int)year,(int)month,(int)day};
    }

    /** #816: the rows per batch of a streamed row set; 0 reads the whole answer
     *  before query() returns. A Statement sets it for its own run only, so
     *  metadata and session queries always read whole answers. */
    public int fetchSize = 0;

    /** #816: the state of one answer between two reads of it. */
    static final class Pending {
        Result res, cur;
        int stored, maxRows, fetch;
        java.io.OutputStream unloadFile;
        /** Where the 'C' of each statement adds its Step. */
        java.util.List<Step> steps;
        /** The set that streams; its Step is already in the list. */
        Result streamed;
        /** No pause: read the whole rest of the answer. */
        boolean noPause;
        /** Read rows but do not keep them (an early close). */
        boolean discard;
        boolean paused;
    }
    /** #816: the answer that has rows on the socket, or null. While it is set,
     *  the session is mid-answer: no other query may go out before it ends. */
    private volatile Pending open;

    /** #816: true while a streamed row set has unread rows on the socket. */
    // No lock: Connection.close() reads these while another thread can block
    // in query() under the wire lock (a stalled probe, #349). close() must
    // never wait for that lock (#188).
    public boolean hasOpenStream(){ return open!=null; }
    /** #816: the streamed set that has unread rows, or null. */
    public Result openResult(){ Pending p=open; return p==null ? null : p.cur; }

    /** #816 resume modes: the next batch; the whole rest kept in memory; the rest read and dropped. */
    public static final int RESUME_NEXT=0, RESUME_BUFFER=1, RESUME_DISCARD=2;

    /**
     * #816: read more of the streamed set r. keepFrom: the rows of the buffer
     * before this index are done and go. RESUME_NEXT reads up to the next
     * batch (fetch rows) or the end of the set. RESUME_BUFFER keeps every
     * remaining row (a second query needs the socket, and the caller can
     * still read the set). RESUME_DISCARD reads the rest and keeps no row
     * (the caller closed the set before its end). The driver never closes
     * the socket in the middle of an answer for this: a client close under a
     * running query restarts NPS 7.2 (#188). Each mode reads to the 'Z' once
     * the set ends, so the results of later statements land in r.tail.
     */
    public synchronized void resume(Result r, int mode, int fetch, int keepFrom) throws IOException {
        Pending p=open;
        if(p==null || p.cur!=r) return;   // the set already ended
        if(mode!=RESUME_BUFFER){
            int k=Math.max(0, Math.min(keepFrom, r.rows.size()));
            if(mode==RESUME_DISCARD) k=r.rows.size();
            if(k==r.rows.size()) r.rows.clear(); else r.rows.subList(0,k).clear();
            r.consumed+=k;
        }
        if(mode!=RESUME_NEXT) p.noPause=true;
        p.discard = mode==RESUME_DISCARD;
        if(fetch>0) p.fetch=fetch;
        if(r.tail==null){ r.tail=new java.util.ArrayList<>(); p.steps=r.tail; }
        open=null; p.paused=false;
        readAnswer(p);
    }

    /**
     * #816: a new query needs the socket while a streamed set is open. JDBC
     * applications expect the open ResultSet to stay readable (for example
     * a loop that runs an UPDATE for each row), so the driver reads the rest
     * of the set into memory first. An error in that rest is kept on the set
     * and thrown when the caller reads to it; this query goes on. Only a
     * broken link reaches this caller.
     */
    private void bufferOpen() throws IOException {
        Pending p=open;
        if(p==null) return;
        Result r=p.cur;
        LOG.fine("a new query on the session while a streamed result set is open: the driver reads the rest of it into memory first");
        try { resume(r, RESUME_BUFFER, 0, 0); }
        catch(IOException e){
            r.failure=e;
            if(!isOpen()) throw e;
        }
    }

    /**
     * Run a text query and decode the response stream into a {@link Result}
     * (or null for statements that return no rows).
     *
     * Message framing, verified live by raw wire capture on NPS 7.2 + 11.2:
     * every message starts [control byte][4-byte marker]; most row-channel
     * messages (P/T/D/C/E/N/L, and Z with length 0) then carry
     * [int32 length][body], but the external-table messages (u/U/l/x/e) have
     * their own layouts and interactive sub-protocols — see the handlers
     * below, with wire behaviour verified against IBM's published nzgo driver.
     */
    public synchronized Result query(String sql) throws IOException {
        // Rule F: synchronized, so two threads on one session never mix a
        // send with the read of another query. A cancel uses its own socket
        // and close() takes no lock, so neither waits for a running query.
        if(!isOpen()) throw new IOException("connection is closed");   // rule F: a broken link closed it
        bufferOpen();   // #816: never send while a streamed answer is still on the socket
        // #1064 (9.10.1): the late answer of a cancel that crossed the 'Z' of
        // an earlier answer. Read it here, never as the answer of this query,
        // and do not send this query: the server aborted the transaction.
        boolean carry=false;
        if(lateCancelPossible()){
            String late=takeLateCancel(0);
            // Not here yet: it can still be on the way. Then it comes as the
            // first message of the answer of this query (see the 'E' handler).
            carry=late==null;
            if(late!=null){
                synchronized(holdLock){ lateArmed=false; }
                // This query has no tags and no results of its own.
                lastTxTag=null; tagsAfterTxTag=0; sawAbortState=false;
                lastUpdateCount=-1; lastSteps.clear(); lastDroppedSteps=0; lastNotices.clear();
                throw new LateCancelAbort(late);
            }
        }
        if(remoteSourceRewrite && ANNOUNCED_CLIENT_TYPE==Wire.CLIENT_TYPE_ODBC) sql=RemoteSource.rewrite(sql);   // #107
        byte[] qb=sql.getBytes(StandardCharsets.UTF_8);
        byte[] msg=new byte[6+qb.length];
        msg[0]='P'; msg[1]=(byte)0xFF; msg[2]=(byte)0xFF; msg[3]=(byte)0xFF; msg[4]=(byte)0xFF;
        System.arraycopy(qb,0,msg,5,qb.length); msg[msg.length-1]=0;
        setReading(true);   // #188: from the send until the 'Z'
        try { out.write(msg); out.flush(); }
        catch (IOException e) { setReading(false); closeQuietly(); throw e; }   // rule F: a part-sent query desyncs the session
        synchronized(holdLock){ lateCarry=carry; }
        answerMsgs=0;
        java.util.function.Consumer<String> sentHook=afterSendForTests;
        if(sentHook!=null) sentHook.accept(sql);
        lastUpdateCount=-1;
        lastSteps.clear();
        lastDroppedSteps=0;
        lastCommandTags.clear();
        oomState=OOM_NONE; oomSkip=0; oomExtra=0;   // #473
        lastTxTag=null; tagsAfterTxTag=0; sawAbortState=false;
        extAborted=false;
        // #292: a failed load records its reason for the call that had it.
        // The connection now stays open after a failed load, so a reason
        // that an earlier call left must never fail this healthy call.
        extRefused=null; extStepMark=-1;
        charFailure=null;          // #956: no decode error of an older call
        unlCreated=null;           // #862: no file of an older call
        loadWatchdog=null;
        lastNotices.clear();
        dbos=null;                 // descriptor is per-statement
        Pending p=new Pending();
        p.steps=lastSteps; p.maxRows=maxRows; p.fetch=fetchSize;
        return readAnswer(p);
    }

    /** Read the answer of the query in p up to its 'Z', or (#816) up to a
     *  pause of a streamed set. resume() calls it again for the rest. */
    private Result readAnswer(Pending p) throws IOException {
        // #150 (security review): maxRows (p.maxRows) counts the rows stored for the WHOLE
        // query, over all its row sets, so a script of many SELECTs cannot
        // store maxRows rows per statement. JDBC defines the limit per
        // ResultSet; for one statement the two rules are the same, and for a
        // script this rule keeps the #161 memory bound.
        // Unload target file: opened when the server announces it ('u'),
        // written by the data blocks ('U'), closed on EXTAB_SOCK_DONE.
        java.io.OutputStream unloadFile=p.unloadFile;
        Result res=p.res, cur=p.cur;
        int stored=p.stored;
        // Rule F: true once the answer is read up to its 'Z' (or an 'E' was
        // drained to 'Z'). An IOException before that leaves the read
        // position unknown, so the socket is closed and every later call
        // fails at once, never with the answer of another query.
        boolean synced=false;
        try {
        while(true){
            int r=readByte();
            readN(4);                 // 4-byte marker follows every control byte
            answerMsgs++;
            switch(r){
            case 'Z': {               // ReadyForQuery: len (always 0) + empty body
                readN(readI32());
                // #740: the server sends nothing after its 'Z' until the next
                // query. Bytes that wait here (for example a duplicate 'Z')
                // mean the read position is unknown. Without this check each
                // later query read the answer of the query before it, as a
                // success. A comment-only query gets a lone 'Z' (#149), so the
                // next answer cannot show a stray 'Z'; only this check can.
                // #1064: the one exception is the late answer ('E', 'Z') of a
                // cancel that went out for this answer and crossed its 'Z'.
                // The caller reads it (takeLateCancel), before any other query.
                if(in.available()>0 && !(lateCancelPossible() && peekHere()=='E'))
                    throw malformed(in.available()+" unread bytes after the 'Z' (for example a duplicate 'Z'); the protocol position is unknown");
                setReading(false);    // #188: in step; the drain deadline no longer applies
                synced=true;
                // #320 (choice): a load that the driver refused locally and that
                // reaches 'Z' with no 'E' throws WITHOUT the "query error:" prefix.
                // The server never sent an error, so it never confirmed a rollback.
                // #249/#282 (serverAnswered) must read this as outcome unknown.
                // Do not add the prefix here. LoadOutcome320Test guards this.
                if(extRefused!=null){ String m=extRefused; extRefused=null;
                    throw new ExtLocalFailure(m, extStepMark>=0 ? extStepMark : p.steps.size()); }
                // #956: a CHAR or VARCHAR value that the encoding refused.
                if(charFailure!=null){ String m=charFailure; charFailure=null; throw new CharDecodeFailure(m); }
                // #184: an abort with no ERROR after it must not read as success.
                if(extAborted) throw new IOException("external table: the server aborted the load (parser abort) and sent no error text");
                if(p.streamed!=null) p.streamed.more=false;   // #816
                return res;
            }
            case 'I': {                // EmptyQueryResponse
                // #149: NPS 7.2 and 11.2 send 'I' with a length (1) and a NUL
                // body, and then 'Z' (raw-wire capture, 2026-12-07). A return
                // here left the length and the 'Z' unread, and every later
                // query read the answer of the query before it.
                readN(readI32());
                break;
            }
            case 'T': {                // row descriptor: col count, then per-col name/oid/len/mod/fmt
                rbuf=readN(readI32()); rpos=0;
                // #740: a statement ends with its 'C'. A second descriptor
                // before that 'C' replaced the first row set, and its rows
                // were lost with no error.
                if(cur!=null) throw malformed("second 'T' row descriptor before the 'C' of the first result");
                int n=gI16(); String[] nm=new String[n]; int[] oids=new int[n]; int[] mods=new int[n];
                // #281: keep the type modifier: it holds the length of
                // CHAR/VARCHAR and the precision and scale of NUMERIC.
                for(int i=0;i<n;i++){ nm[i]=gStr(); oids[i]=(int)gI32(); gI16(); mods[i]=(int)gI32(); gByte(); }
                res=cur=new Result(nm,oids,mods,typmodHeader);
                break;
            }
            case 'D': {                // data row: null bitmap (MSB first), then length-prefixed values
                rbuf=readN(readI32()); rpos=0;
                if(cur==null) throw malformed("'D' data row before any row descriptor");   // #160: never an NPE
                if(p.maxRows>0 && stored>=p.maxRows){ cur.droppedRows++; cur.cap=p.maxRows; break; }   // #161: read past, never store
                if(p.steps.size()>=MAX_STEPS) break;    // #150: a result past the cap is not stored
                int n=cur.cols(); int bmBytes=(n+7)/8;
                // #81: bitmap and every inclLen are bounded by the body bytes
                // before any allocation; otherwise close and fail.
                if(bmBytes>rbuf.length) throw malformed("'D' row null bitmap of "+bmBytes+" bytes in a "+rbuf.length+"-byte body");
                byte[] bm=new byte[bmBytes]; System.arraycopy(rbuf,rpos,bm,0,bmBytes); rpos+=bmBytes;
                String[] row=new String[n];
                // #996: the first value that is not valid UTF-8. After a decode
                // error no row is stored, so the decode stops; the length
                // checks still walk the whole row.
                int badCol=-1;
                boolean decode = charFailure==null && !(p.discard && cur==p.streamed);
                for(int i=0;i<n;i++){
                    boolean present=((bm[i/8]>>(7-(i%8)))&1)!=0;
                    if(!present){ row[i]=null; continue; }
                    if(rbuf.length-rpos<4) throw malformed("'D' row value "+i+" has no length word");
                    long inclLen=gI32(); // length includes its own 4 bytes
                    if(inclLen<4 || inclLen-4>rbuf.length-rpos)
                        throw malformed("'D' row value length "+inclLen+" with "+(rbuf.length-rpos)+" bytes left in the body");
                    int vlen=(int)(inclLen-4);
                    byte[] v=new byte[vlen]; System.arraycopy(rbuf,rpos,v,0,vlen); rpos+=vlen;
                    if(!decode || badCol>=0) continue;
                    try { row[i]= decodeText(cur.oids[i], v); }
                    catch(java.nio.charset.CharacterCodingException e){ badCol=i; }
                }
                // #740: bytes after the last value are values the descriptor
                // does not have. A silent drop gives a wrong row as a success.
                if(rpos!=rbuf.length) throw malformed("'D' row has "+(rbuf.length-rpos)+" bytes after its "+n+" values");
                if(p.discard && cur==p.streamed) break;   // #816: an early close keeps no row (the checks above still ran)
                // #996: as the 'Y' case (#956): no row after a decode error;
                // read on to the 'Z', which reports the first error.
                if(charFailure!=null) break;
                if(badCol>=0){ charFailure=charFailureText(badCol, cur.colNames[badCol], "text-format"); break; }
                cur.rows.add(row); stored++;
                if(pause(p,cur)){ p.res=res; p.stored=stored; p.unloadFile=unloadFile; return cur; }
                break;
            }
            case 'C': {                // CommandComplete: tag like "INSERT 0 5" / "UPDATE 3" / "SELECT"
                rbuf=readN(readI32());
                String tag=new String(rbuf,StandardCharsets.UTF_8).trim();
                long count=parseCommandTag(tag);
                unlCreated=null;   // #862: this statement is complete; its file is a result, not a partial file
                // #150: the tag ends one statement. Keep its result in order;
                // the next 'T' starts the row set of the next statement.
                if(cur!=null && cur==p.streamed){
                    // #816: the streamed set ends. Its Step went out at the
                    // pause; read the rest of the answer whole (later results
                    // go to the tail of the set).
                    p.noPause=true; p.discard=false;
                }
                else if(p.steps.size()<MAX_STEPS)
                    p.steps.add(cur!=null ? new Step(cur,-1,tag) : new Step(null,Math.max(count,0),tag));
                else lastDroppedSteps++;   // read on to 'Z'; the Statement raises the loss
                cur=null;
                break;
            }
            case 'E': {                // server error, body is the message text
                rbuf=readN(readI32());
                String emsg=new String(rbuf,StandardCharsets.UTF_8).trim();
                // The server still finishes the round with ReadyForQuery —
                // consume up to 'Z' BEFORE throwing, or every later statement
                // on this connection reads the previous one's leftovers and
                // the whole session desyncs (found live: a failed DROP TABLE
                // made every subsequent query return the wrong response).
                drainToReady();
                // #1064 (9.10.1): the late answer of a cancel of an EARLIER
                // statement that was still on the way when this query went
                // out. The server applied that cancel before this query (the
                // cancel socket was at EOF), so this 'E' is not the answer of
                // this query: the answer follows. Read it too, or every later
                // statement reads the answer of the statement before it.
                if(answerMsgs==1 && lateCarryFor(emsg)){
                    boolean more=awaitBytes(lateCancelErrorWaitMs*4);
                    if(more) drainToReady();
                    else LOG.warning("after the late answer of a cancel request the server sent no answer for this statement within "
                        +lateCancelErrorWaitMs*4+" ms");
                    setReading(false);
                    synced=true;
                    if(p.streamed!=null) p.streamed.more=false;
                    LOG.warning("a cancel request reached the server after its statement had ended; server: "+emsg);
                    throw new LateCancelAbort(emsg, true);
                }
                setReading(false);    // #188
                synced=true;
                if(p.streamed!=null) p.streamed.more=false;   // #816
                // #292: after a failed local-file load the server answers
                // 'E' "Transaction rolled back by client". That text alone
                // does not say why, so the local reason comes first. The
                // prefix stays "query error:": the server answered, and
                // committed nothing of this statement (#249 rules).
                if(extRefused!=null){ String why=extRefused; extRefused=null;
                    throw new ExtLocalFailure("query error: "+why+"; the server answered: "+emsg, extStepMark>=0 ? extStepMark : p.steps.size()); }
                throw new IOException("query error: "+emsg);
            }
            case 'N': {                // notice: keep the text (#102: SHOW answers with a NOTICE)
                addNotice(readNotice(readI32()));
                break;
            }
            case 'P': case 'L': {      // portal name / log — informational, skip body
                readN(readI32());
                break;
            }
            // ---- dbos tuples: how NPS returns rows that come off the disk --
            // Frontend-computed rows (literals, version(), catalog views) use
            // the PG-style 'D' format above, but real table scans stream DBOS
            // engine tuples: one 'X' descriptor for the statement, then one
            // 'Y' per row. Layouts verified live against NPS 7.2 and 11.2 and
            // cross-checked against IBM's published nzgo driver.
            case 'X': {
                rbuf=readN(readI32()); rpos=0;
                dbos=parseDbosDescriptor();
                break;
            }
            case 'Y': {
                rbuf=readN(readI32()); rpos=0;
                if(cur==null || dbos==null) throw malformed("'Y' tuple before its row descriptor");   // #160: never an NPE
                if(p.maxRows>0 && stored>=p.maxRows){ cur.droppedRows++; cur.cap=p.maxRows; break; }   // #161: read past, never store
                if(p.steps.size()>=MAX_STEPS) break;    // #150: a result past the cap is not stored
                // #956: after a decode error no row is stored. The answer is
                // read on to its 'Z' (tags and transaction state as usual),
                // and the 'Z' reports the error, so the session stays in step.
                if(charFailure!=null) break;
                String[] tuple;
                try { tuple=decodeDbosTuple(cur.cols()); }
                catch(CharDecodeFailure e){
                    // #956 review: the drain of an early close (#816) reads
                    // rows that the caller never asked for. A value that the
                    // caller never reads cannot fail its read.
                    if(p.discard && cur==p.streamed) break;
                    int c=e.column;
                    String name=(c>=0 && c<cur.colNames.length) ? cur.colNames[c] : "?";
                    charFailure=charFailureText(c, name, e.utf8Type);
                    break;
                }
                if(p.discard && cur==p.streamed) break;   // #816: an early close keeps no row
                cur.rows.add(tuple); stored++;
                if(pause(p,cur)){ p.res=res; p.stored=stored; p.unloadFile=unloadFile; return cur; }
                break;
            }
            // ---- external-table data channel (REMOTESOURCE 'jdbc') --------
            case 'u': {                // unload init: server names the client-side file to create
                if(extRefused==null) extStepMark=p.steps.size();   // #871
                unloadFile=extUnloadInit();
                break;
            }
            case 'U': {                // unload data blocks into the file opened by 'u'
                extUnloadData(unloadFile);
                unloadFile=null;       // closed by the handler on DONE
                break;
            }
            case 'l': {                // load: server asks us to stream a client-side file up
                if(extRefused==null) extStepMark=p.steps.size();   // #871
                setExtSending(true);   // #1064: the reader does not read while the file goes up
                try { extLoadFile(); } finally { setExtSending(false); }
                break;
            }
            case 'x': {                // external-table parser abort
                readN(4);
                // #184: NPS sends 'x', then the log files ('e'), then the
                // ERROR and 'Z' (raw-wire trace, NPS 7.2 and 11.2). A throw
                // here closed the socket while the server was still in the
                // query, and a close at that point can restart NPS 7.2. So
                // record the abort and read on to 'Z'.
                extAborted=true;
                break;
            }
            case 'e': {                // server streams a log file (.nzlog/.nzbad/.nzstats) to us
                extReceiveLogFile();
                break;
            }
            default:
                throw new IOException("unexpected message type 0x"+Integer.toHexString(r)+" in query response");
            }
        }
        } catch (IOException e) {
            e=unlCleanup(e);   // #862: the statement failed; remove the unload file that it created
            if(!synced){ sendHeldBeforeClose(); closeQuietly(); }   // #1064: 9.10 step 4
            if(p.streamed!=null) p.streamed.more=false;   // #816: no more rows come
            // #292: the link broke after a failed load (or the load watchdog
            // closed it). Report the local reason with the I/O error, and
            // clear it, so that no later call can report it.
            if(extRefused!=null){
                String why=extRefused; extRefused=null;
                LoadWatchdog g=loadWatchdog;
                String wd = g!=null && g.expired
                    ? "; the server did not end the failed load within "+g.ms+" ms after two cancel requests, so the driver closed the connection"
                    : "";
                // #320 (choice): no "query error:" prefix, for the same reason as
                // the 'Z' case above. The link broke, so the server did not answer
                // and the outcome of the load is unknown.
                throw new IOException(why+wd+"; "+e.getMessage(), e);
            }
            throw e;
        } catch(OutOfMemoryError e){
            oomPending=!synced;   // #473: the answer is not read to its 'Z'; drainAfterOom reads the rest
            if(p.streamed!=null) p.streamed.more=false;   // #816
            throw e;
        } finally {
            // #816: a paused answer is still on the socket; the session stays busy (#188).
            if(!p.paused) setReading(false);
            else voidHold(false);   // #1064: a timer or cancel of this read call ends with it
            endLateCarry();         // #1064: the window of a late answer ends with the first answer after it
            // #292: stop the watchdog of a failed load. This waits for a
            // cancel send in progress to end (EOF of its socket), so a late
            // cancel cannot reach the next statement (#188 F2 addendum 3).
            LoadWatchdog g=loadWatchdog;
            if(g!=null){ loadWatchdog=null; g.finish(); }
            // Never leak the unload file handle on an error path.
            if(unloadFile!=null && !p.paused){ try{ unloadFile.close(); }catch(IOException ignore){} }
        }
    }

    /**
     * #816: pause after a full batch of the set that runs now. Only the first
     * read of the answer can start a stream, and only one set per answer
     * streams; any set after it is read whole. The Step of the set goes to
     * the results now (the 'C' comes later), so the caller gets the
     * ResultSet at once.
     */
    private boolean pause(Pending p, Result cur){
        if(p.noPause || p.fetch<=0 || cur.rows.size()<p.fetch) return false;
        if(p.streamed==null){
            if(p.steps.size()>=MAX_STEPS) return false;
            p.streamed=cur;
            p.steps.add(new Step(cur,-1,"SELECT"));
        } else if(p.streamed!=cur) return false;
        cur.more=true;
        p.cur=cur;
        p.paused=true;
        open=p;
        return true;
    }

    private void closeQuietly(){
        try { if(sock!=null) sock.close(); } catch (IOException ignore) { }
    }

    /** Rule F (#151): read a NOTICE body of n bytes; keep at most
     *  MAX_NOTICE_BYTES of it and skip the rest, so a huge notice costs no
     *  memory. A cut text says so. */
    private String readNotice(int n) throws IOException {
        if(n<0 || n>MAX_MESSAGE_BYTES) throw malformed("notice length "+n+" out of range 0.."+MAX_MESSAGE_BYTES);
        String marker=" [notice cut by the driver: "+n+" bytes]";
        if(n<=MAX_NOTICE_BYTES) return new String(readN(n),StandardCharsets.UTF_8).trim();
        int keep=MAX_NOTICE_BYTES-marker.length()-8;
        int rest=n-keep;
        try {
            oomExtra=rest;   // #473: an OutOfMemoryError in a chunk must skip the whole rest
            String head=new String(readN(keep),StandardCharsets.UTF_8);
            while(rest>0){
                int chunk=Math.min(rest, 1<<20);
                oomExtra=rest-chunk;
                rest-=readN(chunk).length;
            }
            return head+marker;
        } catch(OutOfMemoryError e){
            // #473: an error outside readN (the decode of the head) leaves the rest unread.
            if(oomState==OOM_NONE){ oomState=OOM_BODY; oomSkip=rest; }
            throw e;
        } finally { oomExtra=0; }
    }

    /** Keep at most MAX_NOTICES notices and MAX_NOTICE_BYTES characters; the oldest drop. */
    private int noticeChars;
    private void addNotice(String n){
        if(lastNotices.isEmpty()) noticeChars=0;   // query() cleared the list
        lastNotices.add(n); noticeChars+=n.length();
        while(lastNotices.size()>1 && (lastNotices.size()>MAX_NOTICES || noticeChars>MAX_NOTICE_BYTES))
            noticeChars-=lastNotices.remove(0).length();
    }

    /** After an error, consume the rest of the response stream up to
     *  ReadyForQuery so the connection stays usable for the next statement.
     *  Only length-framed messages can follow an error, so the simple
     *  [ctrl][marker][len][body] walk is safe here. */
    private void drainToReady() throws IOException {
        while(true){
            int r=readByte();
            readN(4);                          // marker
            // 7.5 rules 14, 16, 19: the external-table frames have their own
            // layouts. Read as [len][body] they misframe: the 'x' field is no
            // length, and the 'e' body starts with a directory length. A
            // misframed drain ends in a close, and a close in a query restarts
            // NPS 7.2 (#188). So each type is read by its own layout, to 'Z'.
            if(r=='x'){ readN(4); continue; }                // parser abort: one 4-byte field, any value
            if(r=='e'){ skipLogFile(); continue; }           // server log file: read to a null sink
            if(r=='l'){ refuseLateLoadRequest(); continue; } // late file request: the error frame, no file
            if(r=='u'){ skipUnloadInit(); continue; }        // late unload init: read it, ack, write no file
            if(r=='U'){ skipUnloadData(); continue; }        // late unload data: read the blocks to nowhere
            readN(readI32());                  // skip body ('I' too has a length: #149)
            if(r=='Z') return;
        }
    }

    /** Reads one 'e' log file frame (after its marker) and keeps nothing. */
    private void skipLogFile() throws IOException {
        readN(readLen(0, MAX_EXT_NAME, "log directory length"));
        readExtName(new StringBuilder(), "log file name");
        readI32();                             // log type
        while(true){
            int n=readLen(0, MAX_EXT_BLOCK, "log block length");
            if(n==0) return;
            skipN(n);
        }
    }

    /** Deadline (System.nanoTime) of a drain that has one; 0 when none. */
    private long drainUntil=0;

    /** In a drain with a deadline: the socket timeout is the time left, or the drain fails. */
    private void armDrain() throws IOException {
        long until=drainUntil;
        if(until==0) return;
        long left=(until-System.nanoTime())/1_000_000L;
        if(left<=0) throw new IOException("the drain deadline passed");
        sock.setSoTimeout((int)Math.min(Integer.MAX_VALUE, left));
    }

    /** Reads and drops n bytes with a small buffer (no allocation of n). */
    private void skipN(long n) throws IOException {
        byte[] buf=new byte[8192];
        while(n>0){
            armDrain();
            int r=in.read(buf,0,(int)Math.min(buf.length,n));
            if(r<0) throw new EOFException();
            n-=r;
        }
    }

    /**
     * A late 'u' (unload init) in a drain: the statement is over, so the
     * driver reads the frame by its layout (see extUnloadInit), creates no
     * file, and sends the 4-byte ack so the server goes on to its 'U' blocks.
     */
    private void skipUnloadInit() throws IOException {
        readN(10);                       // version / format / buffer size
        readN(16);                       // reserved
        skipN(readLen(0, MAX_EXT_NAME, "unload file name length"));
        out.write(new byte[]{0,0,0,0});
        out.flush();
    }

    /** A late 'U' (unload data) in a drain: the layout of extUnloadData, kept nowhere. */
    private void skipUnloadData() throws IOException {
        readN(4);                        // leading pad
        while(true){
            int status=readI32();
            if(status==EXTAB_SOCK_DATA) skipN(readLen(0, MAX_EXT_BLOCK, "unload block length"));
            else if(status==EXTAB_SOCK_ERROR){ skipN(readI16s()); skipN(readI16s()); return; }
            else return;                 // DONE or an unknown status ends the stream
        }
    }

    /**
     * A late 'l' (file request) in a drain, after a cancel, a timeout or an
     * error: the statement is over, so the driver sends the error frame and
     * never a file, and reads on to 'Z'. The connection stays open.
     */
    private void refuseLateLoadRequest() throws IOException {
        readN(4);                        // message length field
        readExtName(new StringBuilder(), "load file name");
        readN(4);                        // host version
        out.write(new byte[]{0,0,0,1}); out.flush();   // client version = 1
        readN(4);                        // format
        readI32();                       // block size
        out.write(EXT_LOAD_ERROR_FRAME);
        out.flush();
    }

    /** Extract the affected-row count from a command tag. Tags look like
     *  "INSERT <oid> <rows>", "UPDATE <rows>", "DELETE <rows>", "SELECT".
     *  Returns the count of this tag, or -1 when it has none. */
    private long parseCommandTag(String tag){
        lastCommandTags.add(tag);
        if(lastCommandTags.size()>MAX_NOTICES) lastCommandTags.remove(0);
        String head=tag.split("\\s+",2)[0].toUpperCase(java.util.Locale.ROOT);
        if(head.equals("BEGIN")||head.equals("COMMIT")||head.equals("ROLLBACK")){ lastTxTag=head; tagsAfterTxTag=0; }
        else { tagsAfterTxTag++; if(tag.equals("*ABORT STATE*")) sawAbortState=true; }
        String[] parts=tag.split("\\s+");
        // #598: a long. Integer.parseInt failed above 2147483647 rows, and the
        // ignored exception made the statement report 0 rows.
        long count=-1;
        try {
            if(parts.length>=3 && parts[0].equals("INSERT")) count=Long.parseLong(parts[2]);
            else if(parts.length>=2 && (parts[0].equals("UPDATE")||parts[0].equals("DELETE")))
                count=Long.parseLong(parts[1]);
        } catch(NumberFormatException ignore){ /* tag without a count — leave -1 */ }
        if(count>=0) lastUpdateCount=count;
        return count;
    }

    // ---- External tables (increment 3) ------------------------------------
    // NPS's high-speed bulk path. With REMOTESOURCE 'jdbc' the appliance
    // streams table data over THIS socket and the client reads/writes the
    // local file named in the SQL's DATAOBJECT clause. Block protocol status
    // codes (int32): 1=DATA, 2=ERROR, 3=DONE, 4=FLUSH.
    static final int EXTAB_SOCK_DATA=1, EXTAB_SOCK_ERROR=2, EXTAB_SOCK_DONE=3;

    /**
     * 'u' — unload initialisation. The server sends its version/format/buffer
     * preamble (ignored, as in the reference drivers), 16 reserved bytes, then
     * the client-side file path from the SQL. We create/append that file and
     * ack with 4 zero bytes so the data writer starts streaming.
     */
    private java.io.OutputStream extUnloadInit() throws IOException {
        readN(10);                       // client version / format / buf size — not needed
        readN(16);                       // reserved
        int fnLen=readLen(0, MAX_EXT_NAME, "unload file name length");
        String fname=new String(readN(fnLen),StandardCharsets.UTF_8).trim();
        int nul=fname.indexOf('\0'); if(nul>=0) fname=fname.substring(0,nul); // strip NUL terminator if counted
        // GH #5: the unload path WRITES the server-named file — the most
        // dangerous direction — and was the one external-table path this
        // check did not cover. A refusal (or open failure) is RECORDED, not
        // thrown: the server is already mid-conversation, so we ack, drain
        // the data blocks to nowhere, and fail the statement at 'Z' — the
        // same record-and-continue discipline as the C/Go/Rust/.NET ports.
        java.io.OutputStream f=null;
        if(fileLoad!=null){
            // Section 7: a load of the helper's own file writes no client
            // file. An unload request in that statement gets nothing written.
            if(extRefused==null) extRefused="external table: unload refused: the server asked to write '"+fname
                +"' during a load from the driver's own temporary file; that statement writes no client file";
        } else if(memLoad!=null){
            // #184: a fast-path load never writes a file.
            if(extRefused==null) extRefused="external table: the server asked to unload to '"+fname+"' during an in-memory batch load; refused";
        } else try {
            java.io.File checked=checkedExtTabFile(new java.io.File(fname));
            // #466: an unload REPLACES the file, as the Python driver does. Append
            // made a repeated export double the rows of the file.
            // #656: the server names this file, so a replace by default let a
            // server destroy any client file. Now the unload creates a NEW file
            // and refuses an existing one, unless the caller sets
            // unloadOverwrite=true. The refused file is never opened for write.
            // #656 review (same rule as the other drivers): an existing FIFO
            // is accepted. It is opened without create or truncate.
            int outMode=isFifo(checked.toPath()) ? OUT_FIFO : unloadOverwrite ? OUT_TRUNCATE : OUT_CREATE_NEW;
            f=openExtOut(checked, outMode);
            if(outMode==OUT_CREATE_NEW) unlRecord(checked.toPath());   // #862
            if(extTestUnloadOut!=null) f=extTestUnloadOut.apply(f);
        } catch (java.nio.file.FileAlreadyExistsException exists) {
            // #656 owner decision: with unloadTimestamp=true, a taken name sends
            // the rows to NAME.YYYYMMDD-HHMMSS (local time), then .2, .3. Each
            // open is exclusive with no link follow, so no file is changed.
            if(unloadTimestamp){
                try { f=openTimestampedUnload(fname); }
                catch(IOException e){ if(extRefused==null) extRefused=e.getMessage(); }
            } else if(extRefused==null) extRefused="external table unload refused: the file '"+fname
                +"' exists; set the connection property unloadOverwrite=true to replace it,"
                +" or unloadTimestamp=true to write a new file with a time stamp (GH #656)";
        } catch (IOException refuse) {
            if(extRefused==null) extRefused=refuse.getMessage();
        }
        out.write(new byte[]{0,0,0,0});  // ack: start sending (blocks are drained if refused)
        out.flush();
        return f;
    }

    /**
     * 'U' — unload data. Read status-framed blocks and append them to the
     * file until EXTAB_SOCK_DONE; EXTAB_SOCK_ERROR carries two length-prefixed
     * strings (message + object) which we surface verbatim to the operator.
     */
    private void extUnloadData(java.io.OutputStream f) throws IOException {
        if(f==null && extRefused==null) throw new IOException("external table: data before unload init ('U' before 'u')");
        readN(4);                        // leading pad, per reference implementation
        try {
            while(true){
                int status=readI32();
                if(status==EXTAB_SOCK_DATA){
                    byte[] block=readN(readLen(0, MAX_EXT_BLOCK, "unload block length"));
                    if(f!=null){                  // refused: drain to nowhere, fail at 'Z'
                        // #351: a local write error (disk full, quota, I/O)
                        // must not leave this loop. A throw here closed the
                        // socket mid-query, and that can restart NPS 7.2
                        // (#188). Record it, stop the writes, drain to 'Z'.
                        try { f.write(block); }
                        catch (IOException we) {
                            if(extRefused==null) extRefused="external table unload: local write failed: "+we.getMessage();
                            try{ f.close(); }catch(IOException ignore){}
                            f=null;
                        }
                    }
                } else if(status==EXTAB_SOCK_DONE){
                    return;
                } else if(status==EXTAB_SOCK_ERROR){
                    String emsg=new String(readN(readI16s()),StandardCharsets.UTF_8);
                    String eobj=new String(readN(readI16s()),StandardCharsets.UTF_8);
                    // #351: the error frame ends the block stream, but the
                    // server still sends its answer and 'Z'. Record the error
                    // and read on to 'Z' (#188: never close mid-query).
                    if(extRefused==null) extRefused="external table unload failed: "+emsg+" ("+eobj+")";
                    return;
                } else {
                    return;              // unknown status ends the stream (reference behaviour)
                }
            }
        } finally {
            if(f!=null){ try{ f.close(); }catch(IOException ignore){} }
        }
    }

    /** #656: open NAME.YYYYMMDD-HHMMSS, or .2, .3 ... when that is taken too. */
    private java.io.OutputStream openTimestampedUnload(String fname) throws IOException {
        java.time.Clock c=unloadClock!=null?unloadClock:java.time.Clock.systemDefaultZone();
        String base=fname+"."+java.time.LocalDateTime.now(c).format(
            java.time.format.DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss",java.util.Locale.ROOT));
        for(int i=1;i<=MAX_LOG_SUFFIX;i++){
            java.io.File f=checkedExtTabFile(new java.io.File(i==1?base:base+"."+i));
            // A taken name (a link or a FIFO too) is skipped; CREATE_NEW refuses
            // a name that appears after this check.
            if(java.nio.file.Files.exists(f.toPath(),java.nio.file.LinkOption.NOFOLLOW_LINKS)) continue;
            try {
                java.io.OutputStream o=openExtOut(f, OUT_CREATE_NEW);
                unlRecord(f.toPath());   // #862
                addNotice("WARNING: external table: the unload file '"+fname+"' exists; the driver"
                    +" wrote the rows to '"+f.getPath()+"' and did not change the existing file (GH #656).");
                return o;
            } catch(java.nio.file.FileAlreadyExistsException race){ /* next name */ }
        }
        throw new IOException("external table unload refused: the file '"+fname+"' exists, and the names '"
            +base+"' to '"+base+"."+MAX_LOG_SUFFIX+"' are all taken (GH #656)");
    }

    // ---- #862: remove the file that a failed unload created ------------------
    /** The unload file that the statement being read created by an exclusive
     *  create: its real path and its identity (the file key; where a file
     *  system has none, as on Windows, nothing is removed and a WARNING says so). It belongs to ONE
     *  statement: the CommandComplete tag clears it, so an error of a LATER
     *  statement of the same SQL text never removes it. */
    private java.nio.file.Path unlPath;
    private Object unlKey;
    private Object unlCreated;

    private void unlRecord(java.nio.file.Path p){
        try {
            java.nio.file.attribute.BasicFileAttributes a=java.nio.file.Files.readAttributes(
                p,java.nio.file.attribute.BasicFileAttributes.class,java.nio.file.LinkOption.NOFOLLOW_LINKS);
            if(!a.isRegularFile()) return;
            unlPath=p.toRealPath(java.nio.file.LinkOption.NOFOLLOW_LINKS);
            unlKey=a.fileKey();
            unlCreated=Boolean.TRUE;
        } catch(IOException|RuntimeException e){ unlCreated=null; }
    }

    /**
     * The statement failed. Remove the file that it created, so that the
     * caller can run the same unload again: a partial file must not stay
     * behind as if it were a good result. The name is removed only when it
     * still points at the created file (the file key, no link followed). The
     * original error stays the error; a failed removal is a WARNING and a
     * note at the end of the text. Java has no directory handle for a delete,
     * so a swap of a parent directory between the check and the delete is a
     * limit of this driver: the check and the delete both name the real path
     * that the open gave, and the file key must match first.
     */
    private IOException unlCleanup(IOException e){
        if(unlCreated==null) return e;
        unlCreated=null;
        java.nio.file.Path p=unlPath;
        String note=null;
        if(unlKey==null){
            // No file key (Windows): the creation time is not an identity (NTFS keeps it for
            // a re-created file of the same name), so the driver cannot prove that the name
            // still holds the file that it created. It removes nothing and says so.
            note="the driver cannot remove the partial unload file '"+p+"' on this platform; remove it before you run the unload again";
            LOG.warning("smartwire: "+note);
            if(e.getClass()==IOException.class) return new IOException(e.getMessage()+" ("+note+")", e);
            return e;
        }
        try {
            java.nio.file.attribute.BasicFileAttributes a=java.nio.file.Files.readAttributes(
                p,java.nio.file.attribute.BasicFileAttributes.class,java.nio.file.LinkOption.NOFOLLOW_LINKS);
            boolean same=a.isRegularFile() && !a.isSymbolicLink()
                && unlKey.equals(a.fileKey());
            if(same) java.nio.file.Files.deleteIfExists(p);
        } catch(java.nio.file.NoSuchFileException gone){
            /* already gone */
        } catch(IOException|RuntimeException x){
            note="the driver could not remove the partial unload file '"+p+"': "+x;
            LOG.warning("smartwire: "+note);
        }
        if(note==null) return e;
        if(e.getClass()==IOException.class) return new IOException(e.getMessage()+" ("+note+")", e);
        return e;   // a subclass keeps its type; the WARNING above carries the note
    }

    /** int16 read straight from the stream (not from rbuf). */
    private int readI16s() throws IOException { byte[] b=readN(2); return ((b[0]&0xFF)<<8)|(b[1]&0xFF); }

    /** GH #5: optional allowlist for external-table local file paths.
     *
     *  Threat model, stated honestly: the path arrives in the server's exttab
     *  handshake, echoed from the caller's OWN DATAOBJECT clause, so under the
     *  normal trust model it is not attacker-controlled and this is NOT a live
     *  vulnerability. It is defence-in-depth against a COMPROMISED OR SPOOFED
     *  appliance -- which is a real scenario precisely because TLS verification
     *  is off by default (GH #3), so a man-in-the-middle can choose these
     *  paths. Unset, behaviour is unchanged; set, the driver reads and writes
     *  only inside this directory. */
    public String localDataDir = null;
    /** #656: true lets an unload replace an existing local file. Default
     *  false: the unload refuses an existing file and leaves it unchanged. */
    public boolean unloadOverwrite = false;
    /** #656 owner decision: true writes an unload with a taken name to
     *  NAME.YYYYMMDD-HHMMSS (then .2, .3). Default false. unloadOverwrite wins. */
    public boolean unloadTimestamp = false;
    /** Tests: the clock for the unloadTimestamp name; null is the system clock. */
    public static volatile java.time.Clock unloadClock;
    /** Output modes. OUT_FIFO (#656 review): open an existing FIFO, no create, no truncate. */
    static final int OUT_APPEND=0, OUT_TRUNCATE=1, OUT_CREATE_NEW=2, OUT_FIFO=3;
    /** #656: the highest NAME.n the driver tries for a server log file. */
    static final int MAX_LOG_SUFFIX=1000;
    /** #381: milliseconds for the TCP connect and each login read (0 = no limit). */
    public int loginTimeoutMs = 0;

    /** Resolve a server-supplied exttab path and confirm it stays inside
     *  localDataDir. Uses canonical paths so "..", symlinks and absolute-path
     *  escapes are all collapsed BEFORE the comparison -- a prefix test on the
     *  raw string would pass "/allowed/../etc/passwd" and be worthless. */
    /** First containment refusal recorded mid-statement; surfaced at 'Z'
     *  (throwing where it happens would leave the connection mid-protocol
     *  and desync every later statement — same discipline as the other
     *  ports' ext_refuse). */
    private String extRefused;
    /** #871: steps complete when the first external-table frame of the call came; -1 = none. */
    private int extStepMark=-1;
    /** #184: the server sent the 'x' parser abort in the current query. */
    private boolean extAborted;

    /**
     * #184: the rows of one batch fast-path load, held in memory. The 'l'
     * request is answered from {@code data} only when the server names
     * exactly {@code token}, a random name that the driver made for this
     * load. While a MemLoad is registered, the driver never opens a file for
     * a load, an unload or a log: any other name is refused, and the log
     * text stays in memory. So the fast path never touches the file system,
     * also when a file with the token's name exists.
     */
    public static final class MemLoad {
        final String token;
        final byte[] data;
        private boolean served;
        private final ByteArrayOutputStream log = new ByteArrayOutputStream();
        /** The .nzlog text is kept up to this size; the rest is read and dropped. */
        static final int MAX_LOG_BYTES = 64 << 10;
        public MemLoad(String token, byte[] data) { this.token = token; this.data = data; }
        public String token() { return token; }
        /** True once the server asked for the rows and the driver sent them. */
        public synchronized boolean served() { return served; }
        /** The .nzlog text the server sent for this load (UTF-8, capped). */
        public synchronized String log() { return new String(log.toByteArray(), StandardCharsets.UTF_8); }
        synchronized void markServed() { served = true; }
        synchronized void appendLog(byte[] b) {
            int room = MAX_LOG_BYTES - log.size();
            if (room > 0) log.write(b, 0, Math.min(room, b.length));
        }
    }
    private MemLoad memLoad;
    /** #184: register (or with null, remove) the in-memory load of the next queries. */
    public synchronized void setMemLoad(MemLoad m) { memLoad = m; }

    /**
     * CATALOG-AND-LOAD.md section 7 (the bulk load of the driver): the one
     * client file of a load statement, and its private work directory.
     * While a FileLoad is registered, the server may read only that file,
     * once, and may write its log files only directly into the work
     * directory. Any other file, a second read, an unload, or a log file
     * in another directory is refused: the refusal is recorded, the answer
     * is read to 'Z' (#188: never close mid-query), and the statement fails
     * there, so the load rolls back. Without this guard a hostile or
     * spoofed server could read any client file through the load statement
     * (also with localDataDir unset), or write a file anywhere.
     */
    public static final class FileLoad {
        final java.nio.file.Path file, dir;
        private boolean served;
        /** file must exist; both paths are made real (no link, no ".."). */
        public FileLoad(java.nio.file.Path file) throws IOException {
            this.file = realStripped(file);
            java.nio.file.Path d = this.file.getParent();
            if (d == null) throw new IOException("the load file '" + file + "' has no directory");
            this.dir = d;
        }
        /** True once the server read the whole file and the driver sent DONE. */
        public synchronized boolean served() { return served; }
        synchronized void markServed() { served = true; }
        private final java.util.List<String> asked = new java.util.ArrayList<>();
        /** Each file name that the server asked for in this statement, as the server sent it. */
        public synchronized java.util.List<String> asked() { return new java.util.ArrayList<>(asked); }
        synchronized void ask(String name) { asked.add(name); }
    }
    private FileLoad fileLoad;
    /** Section 7: register (or with null, remove) the file guard of the next load statement. */
    public synchronized void setFileLoad(FileLoad f) { fileLoad = f; }
    /** Tests: the file guard that is registered now, or null. */
    public synchronized FileLoad fileLoad() { return fileLoad; }

    /** Section 7: true when the server-named path p is the registered load file. */
    /**
     * WINDOWS CONTAINMENT: a path without its Windows verbatim prefix
     * (\\?\C:\x gives C:\x, \\?\UNC\srv\s gives \\srv\s). In the
     * verbatim form Windows does not normalise '..', so every containment
     * check strips the prefix BEFORE it resolves a path and again after it,
     * and compares only the normalised form. The load SQL uses the same text.
     */
    public static String stripVerbatim(String p) {
        if (p == null) return null;
        if (p.startsWith("\\\\?\\UNC\\")) return "\\\\" + p.substring(8);
        if (p.startsWith("\\\\?\\")) return p.substring(4);
        return p;
    }

    private static java.nio.file.Path realStripped(java.nio.file.Path p) throws IOException {
        return java.nio.file.Paths.get(stripVerbatim(p.toRealPath().toString()));
    }

    private static boolean sameFile(FileLoad fl, String p) {
        try {
            return realStripped(java.nio.file.Paths.get(stripVerbatim(p))).equals(fl.file);
        } catch (IOException | RuntimeException e) {
            return false;   // a name that does not resolve (missing, NUL, bad characters) is not the file
        }
    }

    /** Section 7: true when the log file dir/name lies directly in the work directory of fl. */
    private static boolean inWorkDir(FileLoad fl, String dir, String name) {
        try {
            // The platform path join (Windows separators too), never a '/' join.
            java.nio.file.Path full = java.nio.file.Paths.get(stripVerbatim(dir)).resolve(name);
            java.nio.file.Path base = full.getFileName(), parent = full.getParent();
            if (base == null || parent == null) return false;
            String b = base.toString();
            if (b.isEmpty() || b.equals(".") || b.equals("..")) return false;
            return realStripped(parent).equals(fl.dir);
        } catch (IOException | RuntimeException e) {
            return false;
        }
    }

    private java.io.File checkedExtTabFile(java.io.File candidate) throws IOException {
        if (localDataDir == null) {
            return candidate;
        }
        java.io.File root = new java.io.File(stripVerbatim(new java.io.File(stripVerbatim(localDataDir)).getCanonicalPath()));
        // WINDOWS CONTAINMENT: strip a \\?\ prefix before the resolve (a '..'
        // in a verbatim path is not normalised) and again after it.
        candidate = new java.io.File(stripVerbatim(candidate.getPath()));
        // #466: a relative name resolves against localDataDir, not the JVM
        // working directory (the same rule as the other drivers). Without
        // localDataDir it still resolves against the working directory.
        if (!candidate.isAbsolute()) candidate = new java.io.File(root, candidate.getPath());
        // GH #51: canonicalise the PARENT and re-attach the final component, so
        // that a symlink AT the final component survives to the no-follow open
        // (getCanonicalFile() on the whole path would silently follow it).
        java.io.File abs = candidate.getAbsoluteFile();
        String base = abs.getName();
        if (base.isEmpty() || base.equals(".") || base.equals("..") || abs.getParentFile() == null) {
            throw new IOException("external-table path refused: the server asked for '"
                + candidate.getPath() + "', whose final component is not a file name");
        }
        java.io.File resolved = new java.io.File(stripVerbatim(new java.io.File(abs.getParentFile().getCanonicalFile(), base).getPath()));
        // Compare against root + separator so /data-evil does not pass as a
        // child of /data.
        String rootPath = root.getPath();
        String rootPrefix = rootPath.endsWith(java.io.File.separator)
            ? rootPath : rootPath + java.io.File.separator;
        if (!resolved.getPath().equals(rootPath)
                && !resolved.getPath().startsWith(rootPrefix)) {
            throw new IOException("external-table path refused: the server asked "
                + "for '" + candidate.getPath() + "' which resolves to '"
                + resolved.getPath() + "', outside the configured localDataDir '"
                + rootPath + "'. This is the GH #5 containment check; it fires "
                + "when an appliance (or something impersonating one) names a "
                + "path outside the allowlist.");
        }
        return resolved;
    }

    /** (#51) A policy refusal at open time, as against an ordinary I/O error. */
    private static final class ExtRefusedException extends IOException {
        ExtRefusedException(String m) { super(m); }
    }

    /**
     * (#51) With localDataDir set, validate the file that was just opened by
     * NOFOLLOW_LINKS: not a symlink, a FIFO or a regular file with link count 1
     * (the "unix" attribute view; where it is absent, as on Windows, the link
     * count cannot be read and a hard link is NOT detected), still the same
     * file (fileKey) as before the open, and for a load inside the root.
     * Java has no fstat on a stream, so the checks run on the path right after
     * the no-follow open; the fileKey comparison closes most of the race.
     */
    private void extCheckOpened(java.nio.file.Path p, Object keyBefore, boolean load) throws IOException {
        java.nio.file.LinkOption nf=java.nio.file.LinkOption.NOFOLLOW_LINKS;
        java.nio.file.attribute.BasicFileAttributes a=java.nio.file.Files.readAttributes(
            p, java.nio.file.attribute.BasicFileAttributes.class, nf);
        if(a.isSymbolicLink())
            throw new ExtRefusedException("external-table path refused: '"+p+"' is a symbolic link (GH #51)");
        if(keyBefore!=null && a.fileKey()!=null && !keyBefore.equals(a.fileKey()))
            throw new ExtRefusedException("external-table path refused: '"+p+"' changed between the check and the open (GH #51)");
        if(a.isRegularFile()){
            Object n=null;
            try { n=java.nio.file.Files.getAttribute(p,"unix:nlink",nf); }
            catch(UnsupportedOperationException|IllegalArgumentException noUnixView){ /* link count unavailable */ }
            if(n instanceof Integer && ((Integer)n).intValue()!=1)
                throw new ExtRefusedException("external-table path refused: the opened file '"+p
                    +"' is a regular file with "+n+" hard links (GH #51)");
        } else if(a.isOther()){
            boolean fifo=false;
            try {
                Object mode=java.nio.file.Files.getAttribute(p,"unix:mode",nf);
                fifo=mode instanceof Integer && (((Integer)mode).intValue() & 0170000)==0010000;
            } catch(UnsupportedOperationException|IllegalArgumentException noUnixView){ }
            if(!fifo) throw new ExtRefusedException("external-table path refused: the opened file '"+p
                +"' is not a regular file or a FIFO (GH #51)");
        } else {
            throw new ExtRefusedException("external-table path refused: '"+p+"' is not a regular file or a FIFO (GH #51)");
        }
        // (#122) Also for a write: a directory swapped for a symlink after
        // checkedExtTabFile shows here as a real path outside the root.
        if(localDataDir!=null){   // #656: the open without localDataDir checks the file too
            java.nio.file.Path root=new java.io.File(localDataDir).toPath().toRealPath();
            java.nio.file.Path real=p.toRealPath();
            if(!real.startsWith(root))
                throw new ExtRefusedException("external-table path refused: '"+p+"' resolves to '"+real
                    +"', outside the configured localDataDir '"+root+"' (GH #51)");
        }
    }

    private static Object extFileKey(java.nio.file.Path p) {
        try {
            return java.nio.file.Files.readAttributes(p,java.nio.file.attribute.BasicFileAttributes.class,
                java.nio.file.LinkOption.NOFOLLOW_LINKS).fileKey();
        } catch(IOException absent){ return null; }
    }

    /** (#51) Open for append/create; unset localDataDir keeps the old open.
     *  #466: with truncate, the file is emptied, but only AFTER the checks of
     *  the opened file pass, so a refused file is never changed. */
    private java.io.OutputStream openExtOut(java.io.File f, int mode) throws IOException {
        boolean truncate=mode==OUT_TRUNCATE;
        java.nio.file.Path p=f.toPath();
        // #656 review: every write open, also without localDataDir and also
        // with unloadOverwrite=true, uses NOFOLLOW_LINKS and checks the opened
        // file before a truncate. FileOutputStream followed a link and emptied
        // its target. CREATE_NEW skips the early link check: it fails on any
        // existing name (a link too) with FileAlreadyExistsException, so a
        // caller can take the next name.
        if(mode!=OUT_CREATE_NEW && java.nio.file.Files.isSymbolicLink(p))
            throw new ExtRefusedException("external-table path refused: '"+p+"' is a symbolic link (GH #51)");
        Object key=extFileKey(p);
        java.nio.channels.SeekableByteChannel o;
        try {
            ExtOpen opener=()->{
                if(localDataDir==null) return java.nio.file.Files.newByteChannel(p,extOpenOptions(mode));
                java.nio.file.Path root=new java.io.File(localDataDir).getCanonicalFile().toPath();
                java.nio.file.Path dir=p.toAbsolutePath().getParent();
                if(dir!=null && !dir.equals(root)) return openExtOutBeneath(root,p,mode);
                return java.nio.file.Files.newByteChannel(p,extOpenOptions(mode));
            };
            o = mode==OUT_FIFO ? openFifoWithDeadline(p,opener) : opener.open();
        } catch(ExtRefusedException|java.nio.file.FileAlreadyExistsException e){
            throw e;
        } catch(IOException e){
            if(java.nio.file.Files.isSymbolicLink(p))
                throw new ExtRefusedException("external-table path refused: '"+p+"' is a symbolic link (GH #51)");
            throw e;
        }
        try {
            extCheckOpened(p,key,false);
            // #656 review: OUT_FIFO writes only to a FIFO; every other mode
            // only to a regular file (a FIFO must never be truncated).
            // #859: this check is by PATH, because Java has no fstat on a channel.
            // The path can change between the open and this call. extCheckOpened
            // above narrows the window: it compares the file key of the name
            // with the key that was read before the open (no link followed).
            // A swap in the remaining window is a limit of this driver.
            boolean regular=java.nio.file.Files.isRegularFile(p,java.nio.file.LinkOption.NOFOLLOW_LINKS);
            if(mode==OUT_FIFO ? regular : !regular)
                throw new ExtRefusedException("external-table path refused: the opened file '"+p+"' is "
                    +(mode==OUT_FIFO?"no longer a FIFO":"not a regular file")+" (GH #656)");
            if(truncate) o.truncate(0);
        }
        catch(IOException e){ try{ o.close(); }catch(IOException ignore){} throw e; }
        return java.nio.channels.Channels.newOutputStream(o);
    }

    /** Tests: runs after the walk opened the root, so a test can swap a
     *  directory in the race window (#122). */
    static Runnable extTestAfterRoot;
    /** Tests: act as a platform with no SecureDirectoryStream (Windows, macOS), as on Linux. */
    public static volatile boolean extTestNoSecureWalk;
    /** Tests (#656 review): runs before each log open, so a test can put a link in the window. */
    public static java.util.function.Consumer<java.io.File> extTestBeforeLogOpen;

    private interface ExtOpen { java.nio.channels.SeekableByteChannel open() throws IOException; }

    /** #656 review: the longest time an unload waits for a reader on a FIFO. Tests shorten it. */
    public static volatile long fifoOpenTimeoutMs = 5_000;

    /**
     * #656 review: a write open of a FIFO blocks until a reader opens it, and
     * Java has no O_NONBLOCK. A FIFO with no reader hung the connection. The
     * open runs on a helper thread with a deadline. At the deadline the driver
     * refuses the unload (the caller drains to 'Z', so the session stays
     * usable), and it opens and closes the FIFO for reading once: that
     * releases the blocked helper, which then closes its channel.
     */
    private static java.nio.channels.SeekableByteChannel openFifoWithDeadline(java.nio.file.Path p, ExtOpen opener) throws IOException {
        java.util.concurrent.CompletableFuture<java.nio.channels.SeekableByteChannel> fut=new java.util.concurrent.CompletableFuture<>();
        Thread t=new Thread(()->{
            try { fut.complete(opener.open()); } catch(Throwable e){ fut.completeExceptionally(e); }
        },"smartwire-fifo-open");
        t.setDaemon(true);
        t.start();
        try {
            return fut.get(fifoOpenTimeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS);
        } catch(java.util.concurrent.ExecutionException e){
            if(e.getCause() instanceof IOException) throw (IOException)e.getCause();
            throw new IOException(e.getCause());
        } catch(InterruptedException e){
            Thread.currentThread().interrupt();
            releaseFifo(p,fut);
            throw new IOException("external table unload: interrupted while the FIFO '"+p+"' was opened");
        } catch(java.util.concurrent.TimeoutException e){
            releaseFifo(p,fut);
            throw new ExtRefusedException("external table unload refused: the FIFO '"+p+"' has no reader after "
                +fifoOpenTimeoutMs+" ms; start the reader before the unload (GH #656)");
        }
    }

    /** Release a helper blocked in the FIFO open, and close what it opened. */
    private static void releaseFifo(java.nio.file.Path p, java.util.concurrent.CompletableFuture<java.nio.channels.SeekableByteChannel> fut) {
        fut.whenComplete((ch,err)->{ if(ch!=null) try{ ch.close(); }catch(IOException ignore){} });
        Thread r=new Thread(()->{
            // The helper is a waiting writer, so this read open returns at once.
            try(java.io.InputStream in=java.nio.file.Files.newInputStream(p,java.nio.file.LinkOption.NOFOLLOW_LINKS)){ }
            catch(IOException ignore){ /* the FIFO is gone: the helper failed too */ }
        },"smartwire-fifo-release");
        r.setDaemon(true);
        r.start();
    }

    /** #656 review: true when p itself (no link follow) is a FIFO. */
    private static boolean isFifo(java.nio.file.Path p) {
        try {
            Object m=java.nio.file.Files.getAttribute(p,"unix:mode",java.nio.file.LinkOption.NOFOLLOW_LINKS);
            return m instanceof Integer && (((Integer)m).intValue() & 0170000)==0010000;
        } catch(IOException|UnsupportedOperationException|IllegalArgumentException e){ return false; }
    }
    /** Tests (#292): wraps the opened load file, so a test can make a read fail after one block. */
    static java.util.function.UnaryOperator<java.io.InputStream> extTestLoadIn;
    /** Tests (#351, #656 review): wraps the opened unload file, so a test can make a write fail.
     *  /dev/full served before, but #656 now refuses a device file. */
    public static java.util.function.UnaryOperator<java.io.OutputStream> extTestUnloadOut;

    /** #292: after the EXTAB_SOCK_ERROR frame, the server must end the load
     *  within this time. At half of it the driver sends a cancel, at the full
     *  time a second cancel, and then it closes the session (#188 order).
     *  The same value as the #188 drain deadline. Tests shorten it. */
    public static volatile long loadDrainDeadlineMs = 10_000;

    /**
     * (#122) Open p, which lies below a subdirectory of the canonical root, by
     * a walk from a directory stream of the root: each directory is opened
     * relative to its parent without following links (SecureDirectoryStream,
     * openat on Linux), then the leaf the same way. A directory swapped for a
     * symlink after checkedExtTabFile fails here, before anything is created
     * outside the root. Where the JDK gives no SecureDirectoryStream (macOS,
     * Windows) the write is refused: a name-based open would follow the
     * swapped directory.
     */
    /** #656: the open options for each output mode. */
    private static java.util.Set<java.nio.file.OpenOption> extOpenOptions(int mode) {
        java.util.Set<java.nio.file.OpenOption> o=new java.util.HashSet<>();
        o.add(java.nio.file.StandardOpenOption.WRITE);
        o.add(java.nio.file.LinkOption.NOFOLLOW_LINKS);
        if(mode==OUT_CREATE_NEW) o.add(java.nio.file.StandardOpenOption.CREATE_NEW);
        else if(mode==OUT_FIFO) { /* WRITE only: the FIFO must exist */ }
        else { o.add(java.nio.file.StandardOpenOption.CREATE); o.add(java.nio.file.StandardOpenOption.APPEND); }
        return o;
    }

    private java.nio.channels.SeekableByteChannel openExtOutBeneath(java.nio.file.Path root, java.nio.file.Path p, int mode) throws IOException {
        java.nio.file.LinkOption nf=java.nio.file.LinkOption.NOFOLLOW_LINKS;
        java.nio.file.Path rel;
        try { rel=root.relativize(p.toAbsolutePath()); }
        catch(IllegalArgumentException e){ rel=null; }
        if(rel==null || rel.getNameCount()<2 || rel.startsWith(".."))
            throw new ExtRefusedException("external-table path refused: '"+p+"' does not lie below localDataDir '"+root+"' (GH #122)");
        java.nio.file.DirectoryStream<java.nio.file.Path> top=java.nio.file.Files.newDirectoryStream(root);
        if(extTestNoSecureWalk || !(top instanceof java.nio.file.SecureDirectoryStream)){
            top.close();
            throw new ExtRefusedException("external-table path refused: '"+p+"' is below a subdirectory of "
                +"localDataDir, and this platform has no safe descriptor walk for a write there; "
                +"write the file directly in localDataDir (GH #122)");
        }
        @SuppressWarnings("unchecked")
        java.nio.file.SecureDirectoryStream<java.nio.file.Path> d=(java.nio.file.SecureDirectoryStream<java.nio.file.Path>)top;
        java.util.List<java.io.Closeable> open=new java.util.ArrayList<>();
        open.add(d);
        try {
            if(extTestAfterRoot!=null) extTestAfterRoot.run();
            for(int i=0;i<rel.getNameCount()-1;i++){
                try { d=d.newDirectoryStream(rel.getName(i),nf); }
                catch(IOException e){
                    throw new ExtRefusedException("external-table path refused: a directory on the path '"+p
                        +"' is a symbolic link or no longer lies inside localDataDir (GH #122): "+e.getMessage());
                }
                open.add(d);
            }
            return d.newByteChannel(rel.getFileName(),extOpenOptions(mode));
        } finally {
            for(java.io.Closeable c:open) try{ c.close(); }catch(IOException ignore){}
        }
    }

    /** (#51) Open for reading; unset localDataDir keeps the old open. */
    private java.io.InputStream openExtIn(java.io.File f) throws IOException {
        if(localDataDir==null) return new FileInputStream(f);
        java.nio.file.Path p=f.toPath();
        java.nio.file.LinkOption nf=java.nio.file.LinkOption.NOFOLLOW_LINKS;
        if(java.nio.file.Files.isSymbolicLink(p))
            throw new ExtRefusedException("external-table path refused: '"+p+"' is a symbolic link (GH #51)");
        Object key=extFileKey(p);
        java.io.InputStream in2;
        try { in2=java.nio.file.Files.newInputStream(p,nf); }
        catch(IOException e){
            if(java.nio.file.Files.isSymbolicLink(p))
                throw new ExtRefusedException("external-table path refused: '"+p+"' is a symbolic link (GH #51)");
            throw e;
        }
        try { extCheckOpened(p,key,true); }
        catch(IOException e){ try{ in2.close(); }catch(IOException ignore){} throw e; }
        return in2;
    }

    /**
     * 'l' — load. The server names the client-side file to stream up, then
     * tells us its block size; we send the file in DATA-framed blocks and
     * finish with DONE. The version exchange mirrors the reference drivers.
     */
    /**
     * #95: read a NUL-terminated server-chosen name with a MAX_EXT_NAME cap.
     * Without the cap a peer that never sends the NUL grows the heap until
     * OutOfMemoryError.
     */
    void readExtName(StringBuilder fn, String what) throws IOException {
        // #351: the server sends the name as UTF-8 bytes (the unload path in
        // extUnloadInit decodes UTF-8 too). A per-byte (char) cast decoded it
        // as ISO-8859-1, so a non-ASCII path named a file that did not exist.
        java.io.ByteArrayOutputStream raw=new java.io.ByteArrayOutputStream();
        int b; while((b=readByte())!=0) {
            if(raw.size()>=MAX_EXT_NAME) throw malformed(what+" longer than "+MAX_EXT_NAME+" bytes");
            raw.write(b);
        }
        fn.append(new String(raw.toByteArray(),StandardCharsets.UTF_8));
    }

    private void extLoadFile() throws IOException {
        readN(4);                        // message length field — layout is fixed, skip
        StringBuilder fn=new StringBuilder();
        readExtName(fn, "load file name");   // null-terminated path, capped (#95)
        readN(4);                        // host version
        out.write(new byte[]{0,0,0,1}); out.flush();          // client version = 1
        readN(4);                        // format (unused)
        int blockSize=readI32();
        // #67: a block size outside 1..16 MiB (as the C and Rust drivers) is
        // refused with the ERROR frame before any allocation; a negative value
        // used to raise NegativeArraySizeException, 0 an empty DONE load.
        if(blockSize<1 || blockSize>MAX_LOAD_BLOCK)
            { extLoadSend(fn.toString(), "server block size "+blockSize+" out of range 1.."+MAX_LOAD_BLOCK); return; }
        FileLoad fl=fileLoad;
        if(fl!=null){
            fl.ask(fn.toString());   // the helper logs the name (a Windows path must have no \\?\ prefix)
            // Section 7: the load helper wrote exactly one file for this
            // statement. The server may read it once. Any other file is
            // refused, also with localDataDir unset: the server must not read
            // other client files through the helper's statement.
            if(fl.served() || !sameFile(fl, fn.toString()))
                { extLoadSend(fn.toString(), "the load helper sent the file '"+fl.file+"', and the server asked for '"+fn
                    +"'"+(fl.served()?" a second time":"")); return; }
        }
        MemLoad m=memLoad;
        if(m!=null){
            // #184: a fast-path load. Only its own token gets its rows, and
            // only once; any other name is refused, never opened as a file.
            if(!m.token.equals(fn.toString()) || m.served())
                { extLoadSend(fn.toString(), "the server asked for '"+fn+"', which is not the in-memory load of this batch"); return; }
            m.markServed();
            byte[] hdr=new byte[8];
            hdr[3]=EXTAB_SOCK_DATA;
            for(int o=0;o<m.data.length;o+=blockSize){
                int n=Math.min(blockSize, m.data.length-o);
                hdr[4]=(byte)(n>>>24); hdr[5]=(byte)(n>>>16); hdr[6]=(byte)(n>>>8); hdr[7]=(byte)n;
                out.write(hdr); out.write(m.data,o,n);
            }
            out.write(new byte[]{0,0,0,EXTAB_SOCK_DONE});
            out.flush();
            return;
        }
        // A refusal (GH #5, #51) answers with EXTAB_SOCK_ERROR, never DONE:
        // DONE reads as an empty file and an autocommit load would commit 0
        // rows. extLoadSend records the detailed reason and returns; the
        // query loop reads the server's answer to 'Z' (#292).
        java.io.File file;
        try {
            file=checkedExtTabFile(new java.io.File(fn.toString()));
        } catch (IOException refuse) {
            extLoadSend(fn.toString(), refuse.getMessage()); return;
        }
        // A file that cannot be opened or read (#29) is answered with
        // EXTAB_SOCK_ERROR, never DONE (DONE reads as an empty file).
        java.io.InputStream in2;
        try { in2=openExtIn(file); if(extTestLoadIn!=null) in2=extTestLoadIn.apply(in2); }
        catch (ExtRefusedException e) { extLoadSend(fn.toString(), e.getMessage()); return; }
        catch (IOException e) { extLoadFailed(fn.toString(), e); return; }
        try {
            byte[] buf=new byte[blockSize];
            int read;
            while(true){
                try { read=readFully(in2,buf); }
                catch (IOException e) { extLoadFailed(fn.toString(), e); return; }
                if(read<=0) break;
                // frame: int32 status DATA + int32 length + payload
                byte[] hdr=new byte[8];
                hdr[3]=EXTAB_SOCK_DATA;
                hdr[4]=(byte)(read>>>24); hdr[5]=(byte)(read>>>16); hdr[6]=(byte)(read>>>8); hdr[7]=(byte)read;
                out.write(hdr); out.write(buf,0,read);
                if(read<blockSize) break;   // short read = EOF
            }
        } finally {
            try { in2.close(); } catch (IOException ignore) { }
        }
        out.write(new byte[]{0,0,0,EXTAB_SOCK_DONE});
        out.flush();
        if(fl!=null) fl.markServed();   // section 7: the helper checks that the server read its file
    }

    /** (#29) The client file cannot be opened or read. See extLoadSend. */
    private void extLoadFailed(String file, IOException cause) throws IOException {
        String why=cause.getMessage()!=null ? cause.getMessage() : cause.toString();
        extLoadSend(file, why);
    }

    /**
     * #292: the EXTAB_SOCK_ERROR answer to a load request. Exactly 12 bytes:
     * the int32 status and two strings of 2 bytes ("ER", "OR"), each with an
     * int16 length. Live NPS 7.2 and 11.2 read exactly 8 bytes after the
     * status. The old frame (status + message + file name) was longer: the
     * server answered the load and then read byte 13 as a new command
     * ("FATAL 1: Socket command type g unknown") and ended the session.
     * With these 12 bytes the server sends 'x', the log file 'e', 'E'
     * "Transaction rolled back by client" and 'Z', and the session runs the
     * next query. 12 zero bytes and a 10-byte frame made the server wait.
     * Raw-wire probes: GH #292. The frame carries no path and no OS error
     * text (#51): a hostile server must not probe the client's files.
     */
    static final byte[] EXT_LOAD_ERROR_FRAME={0,0,0,EXTAB_SOCK_ERROR, 0,2,'E','R', 0,2,'O','R'};

    /**
     * #292: answer a failed load with EXT_LOAD_ERROR_FRAME, record the local
     * reason `why` and return. The query loop then reads the rest of the
     * answer with its normal framing ('x', 'e', 'E', 'Z'), so the connection
     * stays in step and open. The 'E' (or a broken link) reports the local
     * reason with the server text. No close here: the server still runs the
     * statement, and a close then restarts NPS 7.2 (#188). A watchdog covers
     * a server that does not end the load (see LoadWatchdog).
     */
    private void extLoadSend(String file, String why) throws IOException {
        if(extRefused==null) extRefused="external table load failed: "+why+" (file '"+file+"')";
        out.write(EXT_LOAD_ERROR_FRAME);
        out.flush();
        long gen=busyGeneration();
        if(gen>=0 && loadWatchdog==null) loadWatchdog=new LoadWatchdog(gen);
    }

    private LoadWatchdog loadWatchdog;

    /**
     * #292: after the error frame the server must end the statement itself.
     * When it does not, escalate as the #188 cancel does: a cancel request
     * at half of loadDrainDeadlineMs, another at the full deadline, and only
     * then the close. Live NPS 11.2: a cancel alone did not end a load that
     * waited for more frame bytes, so the close stays the last step. Every
     * step is for query `gen` only: when that query has read its 'Z', the
     * watchdog sends nothing and closes nothing. It takes no query lock.
     */
    private final class LoadWatchdog implements Runnable {
        final long gen, ms;
        private boolean stop;
        volatile boolean expired;
        private final Thread thread;

        LoadWatchdog(long gen){
            this.gen=gen; this.ms=loadDrainDeadlineMs;
            thread=new Thread(this, "smartwire-load-watchdog");
            thread.setDaemon(true);
            thread.start();
        }

        @Override public void run(){
            if(!pause(ms/2)) return;
            LOG.warning("the server has not ended the failed external-table load after "+ms/2
                +" ms; the driver sends a cancel request");
            cancelOnce();
            if(!pause(ms-ms/2)) return;
            cancelOnce();
            expired=true;   // before the close: the reader sees it after its read fails
            if(abortIfBusy(gen))
                LOG.warning("the server did not end the failed external-table load within "+ms
                    +" ms after two cancel requests; the driver closed the connection");
            else expired=false;
        }

        /** Wait t ms; true when the query still waits for its 'Z' then. */
        private synchronized boolean pause(long t){
            long until=System.nanoTime()+t*1_000_000L;
            while(!stop){
                long left=(until-System.nanoTime())/1_000_000L;
                if(left<=0) return busyGeneration()==gen;
                try { wait(left); } catch(InterruptedException e){ return false; }
            }
            return false;
        }

        private void cancelOnce(){
            synchronized(this){ if(stop) return; }
            if(busyGeneration()!=gen) return;
            try { sendCancel(); }
            catch(IOException | RuntimeException e){
                LOG.warning("the cancel request after the failed external-table load failed: "+e.getMessage());
            }
        }

        /** Stop, and wait for a cancel send in progress to end. */
        void finish(){
            synchronized(this){ stop=true; notifyAll(); }
            if(thread==Thread.currentThread()) return;
            try { thread.join(cancelDeadlineMs+1000L); }
            catch(InterruptedException e){ Thread.currentThread().interrupt(); }
        }
    }

    /** Fill buf as far as possible from the stream; returns bytes read (0 at EOF). */
    private static int readFully(java.io.InputStream in2, byte[] buf) throws IOException {
        int off=0;
        while(off<buf.length){
            int r=in2.read(buf,off,buf.length-off);
            if(r<0) break;
            off+=r;
        }
        return off;
    }

    /**
     * 'e' — the server sends an external-table log file (.nzlog on success,
     * .nzbad for rejected rows, .nzstats for statistics) as length-prefixed
     * blocks terminated by a zero length. Written into the directory the
     * server names (the SQL's LOGDIR, defaulting to /tmp) so the operator can
     * inspect load diagnostics — same behaviour as nzload and the reference
     * drivers.
     */
    private void extReceiveLogFile() throws IOException {
        int dirLen=readLen(0, MAX_EXT_NAME, "log directory length");
        // The directory string arrives NUL-terminated and the terminator is
        // counted in the length — strip it, or java.io rejects the path
        // ("Invalid file path" = embedded NUL).
        String logDir=new String(readN(dirLen),StandardCharsets.UTF_8);
        int nul=logDir.indexOf('\0'); if(nul>=0) logDir=logDir.substring(0,nul);
        StringBuilder fn=new StringBuilder();
        readExtName(fn, "log file name");   // capped (#95)
        int logType=readI32();
        String suffix = logType==1 ? ".nzlog" : logType==2 ? ".nzbad" : logType==3 ? ".nzstats" : ".log";
        // Refusal must not throw mid-stream (see extLoadFile): record it,
        // drain the blocks to nowhere, fail at 'Z'.
        MemLoad m=memLoad;
        if(m!=null){
            // #184: a fast-path load keeps its .nzlog in memory for the error
            // text; the .nzbad (it holds row data) and the rest are dropped.
            while(true){
                int n=readLen(0, MAX_EXT_BLOCK, "log block length");
                if(n==0) return;
                byte[] blk=readN(n);
                if(logType==1) m.appendLog(blk);
            }
        }
        java.io.OutputStream sink=null;
        FileLoad fl=fileLoad;
        if(fl!=null && !inWorkDir(fl, logDir, fn.toString()+suffix)){
            // Section 7: during a load of the helper's own file the server
            // writes its log files only directly into the private work
            // directory of the load (its LOGDIR). Another path is refused: the
            // blocks are read to nowhere (no file, no OS null device) and the
            // statement fails at 'Z', so the load rolls back.
            if(extRefused==null) extRefused="external table: the server asked to write the log file '"+fn+suffix
                +"' in '"+logDir+"', outside the work directory '"+fl.dir+"' of the load; the driver refuses it";
            while(true){
                int n=readLen(0, MAX_EXT_BLOCK, "log block length");
                if(n==0) return;
                readN(n);
            }
        }
        try {
            // #656 (owner decision): the server names the log and bad file. An
            // append wrote into an existing file or followed a link to any
            // client file. Now each open is exclusive (CREATE_NEW, no link
            // follow). When the name exists, the log goes to the first free
            // name NAME.2, NAME.3, ... so no log is lost and no file is changed.
            String base=fn.toString()+suffix;
            java.io.File used=null;
            // LOCAL_DATA_DIR LOGS OFF LINUX (review of #1117, S1): during a load
            // the log goes into the private work directory that the driver just
            // made (inWorkDir above checked the server path). The general open
            // below needs a SecureDirectoryStream for a directory below
            // localDataDir, and Windows and macOS have none, so the log was
            // discarded and the bad rows of the load were lost. The work
            // directory is a real path with no link (FileLoad), so the log is
            // created directly in it: CREATE_NEW, no link follow.
            java.nio.file.Path leaf=fl==null ? null
                : java.nio.file.Paths.get(stripVerbatim(logDir)).resolve(base).getFileName();
            for(int i=1;i<=MAX_LOG_SUFFIX && sink==null;i++){
                if(fl!=null){
                    java.nio.file.Path wp=fl.dir.resolve(i==1?leaf.toString():leaf+"."+i);
                    if(java.nio.file.Files.exists(wp,java.nio.file.LinkOption.NOFOLLOW_LINKS)) continue;
                    if(extTestBeforeLogOpen!=null) extTestBeforeLogOpen.accept(wp.toFile());
                    try {
                        sink=java.nio.channels.Channels.newOutputStream(java.nio.file.Files.newByteChannel(wp,extOpenOptions(OUT_CREATE_NEW)));
                        used=wp.toFile();
                        java.util.function.UnaryOperator<java.io.OutputStream> wrap=extTestLogStream;
                        if(wrap!=null) sink=wrap.apply(sink);
                    }
                    catch(java.nio.file.FileAlreadyExistsException race){ /* taken meanwhile: next name */ }
                    continue;
                }
                java.io.File f=checkedExtTabFile(new java.io.File(logDir, i==1?base:base+"."+i));
                // Skip a taken name (a link too) without an open. CREATE_NEW below
                // still refuses a name that appears after this check.
                // A FIFO counts as taken too.
                if(java.nio.file.Files.exists(f.toPath(),java.nio.file.LinkOption.NOFOLLOW_LINKS)) continue;
                if(extTestBeforeLogOpen!=null) extTestBeforeLogOpen.accept(f);
                // A file or link that appears after the check makes CREATE_NEW
                // fail with FileAlreadyExistsException: take the next name.
                try {
                    sink=openExtOut(f, OUT_CREATE_NEW); used=f;
                    java.util.function.UnaryOperator<java.io.OutputStream> wrap=extTestLogStream;
                    if(wrap!=null) sink=wrap.apply(sink);
                }
                catch(java.nio.file.FileAlreadyExistsException race){ /* taken meanwhile: next name */ }
            }
            if(sink==null)
                throw new IOException("the names '"+base+"' to '"+base+"."+MAX_LOG_SUFFIX
                    +"' all exist (GH #656). Remove old log files or set another LOGDIR.");
            if(!used.getName().equals(leaf==null ? base : leaf.toString()))
                addNotice("WARNING: external table: the server log file '"+base+"' exists; the driver"
                    +" wrote the log to '"+used.getPath()+"' and did not change the existing file (GH #656).");
        } catch (IOException | RuntimeException refuse) {
            // #350: the server sends the log AFTER the load, so the rows are
            // already in (and, with autocommit, committed). A failure here
            // made a committed load throw, and a retry loaded the rows twice.
            // The log is diagnostics only: discard it and warn. The data file
            // checks in extLoadFile and extUnloadInit still refuse and fail.
            // A RuntimeException (a path that the OS refuses) is the same case:
            // it must not stop the read before 'Z' (#513, cancel cleanup rule).
            logDiscarded(fn+suffix, String.valueOf(refuse.getMessage()), fl!=null);
        }
        // Cancel cleanup rule (#513): a log problem is never an error. After a
        // cancel the server still sends its log, and the directory or the disk
        // can fail. A failed write or close discards the rest of the log with a
        // WARNING, and the loop reads every block to the end of the stream, so
        // the connection stays in step and the statement reaches its 'Z'.
        java.io.OutputStream fo=sink;
        try {
            while(true){
                int n=readLen(0, MAX_EXT_BLOCK, "log block length");
                if(n==0) break;          // zero length = end of file stream
                byte[] blk=readN(n);
                if(fo==null) continue;
                try { fo.write(blk); }
                catch(IOException | RuntimeException w){
                    logDiscarded(fn+suffix, "the write failed: "+w.getMessage(), fl!=null);
                    closeQuietly(fo);
                    fo=null;
                }
            }
        } finally {
            if(fo!=null){
                try { fo.close(); }
                catch(IOException | RuntimeException c){ logDiscarded(fn+suffix, "the close failed: "+c.getMessage(), fl!=null); }
            }
        }
    }

    /** A server log that the driver could not keep: a WARNING, never an error. */
    private void logDiscarded(String name, String why, boolean load){
        // A load writes its log into its own work directory, so the LOGDIR
        // hint is wrong there (review of #1117, S1): only the cause is given.
        String m="external table: the driver discarded the server log file '"+name+"': "+why
            +(load ? "" : " Set LOGDIR inside localDataDir to keep the log.");
        LOG.warning(m);
        addNotice("WARNING: "+m);
    }

    private static void closeQuietly(java.io.OutputStream o){
        try { o.close(); } catch(IOException | RuntimeException ignore){ /* the write failure is already reported */ }
    }

    /** Tests: wraps the stream of each server log file that the driver opens. */
    public static volatile java.util.function.UnaryOperator<java.io.OutputStream> extTestLogStream;
}
