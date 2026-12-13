//! TLS upgrade via the system OpenSSL (`tls` cargo feature).
//!
//! Rust's standard library has no TLS, and this crate is deliberately
//! dependency-free (crates.io may be unreachable in the customer
//! environments we ship to), so the `tls` feature binds the handful of
//! libssl functions we need directly. Every EL/Debian-family host — and the
//! Netezza world runs on them — ships libssl.so.3.
//!
//! Verification policy (GH #3): certificate verification is available via
//! `ConnectOpts::ssl_verify` / `ssl_root_cert` and is **off by default**. That
//! default is compatibility, not preference — appliances ship certificates no
//! trust store contains (and which are, in the field, long expired), so
//! verifying by default would break every working securityLevel 2/3 connection
//! the moment someone upgraded the crate. Unverified TLS gives confidentiality
//! against a passive observer but NO protection against an active
//! man-in-the-middle, so it warns once per process.
//!
//! (#179) Protocol floor TLS 1.2 and OpenSSL security level 1. Measured on
//! NPS 7.2 and 11.2: both refuse TLS 1.0 and 1.1, and neither needs level 0.
//! A stock NPS 7.x certificate (RSA 1024, MD5) connects at level 1 with
//! verification off (with verification on it fails anyway: expired, no
//! subjectAltName). The level governs PARAMETER STRENGTH, not whether the
//! certificate is checked; ssl_verify decides that.

use std::io::{Read, Write};
use std::os::raw::{c_int, c_long, c_ulong, c_void};

use crate::conn::{Error, Result, TlsInfo};

// ---- minimal libssl FFI surface --------------------------------------------

#[allow(non_camel_case_types)]
type SSL_CTX = c_void;
#[allow(non_camel_case_types)]
type SSL = c_void;
#[allow(non_camel_case_types)]
type SSL_METHOD = c_void;

#[link(name = "ssl")]
#[link(name = "crypto")]
extern "C" {
    fn TLS_client_method() -> *const SSL_METHOD;
    fn SSL_CTX_new(method: *const SSL_METHOD) -> *mut SSL_CTX;
    fn SSL_CTX_free(ctx: *mut SSL_CTX);
    fn SSL_CTX_set_verify(ctx: *mut SSL_CTX, mode: c_int, cb: *const c_void);
    fn SSL_CTX_set_security_level(ctx: *mut SSL_CTX, level: c_int);
    fn SSL_new(ctx: *mut SSL_CTX) -> *mut SSL;
    fn SSL_free(ssl: *mut SSL);
    fn SSL_set_fd(ssl: *mut SSL, fd: c_int) -> c_int;
    fn SSL_connect(ssl: *mut SSL) -> c_int;
    fn SSL_read(ssl: *mut SSL, buf: *mut c_void, num: c_int) -> c_int;
    fn SSL_write(ssl: *mut SSL, buf: *const c_void, num: c_int) -> c_int;
    fn SSL_get_error(ssl: *mut SSL, ret: c_int) -> c_int;
    fn SSL_pending(ssl: *const SSL) -> c_int;
    // --- (#179) the reason of a failed handshake ---------------------------
    fn ERR_get_error() -> c_ulong;
    fn ERR_clear_error();
    fn ERR_error_string_n(e: c_ulong, buf: *mut i8, len: usize);
    fn SSL_ctrl(ssl: *mut SSL, cmd: c_int, larg: c_long, parg: *mut c_void) -> c_long;
    fn SSL_CTX_ctrl(ctx: *mut SSL_CTX, cmd: c_int, larg: c_long, parg: *mut c_void) -> c_long;
    fn SSL_CTX_set_cipher_list(ctx: *mut SSL_CTX, list: *const i8) -> c_int;
    // --- certificate verification (GH #3) ---------------------------------
    fn SSL_CTX_load_verify_locations(ctx: *mut SSL_CTX, file: *const i8, path: *const i8) -> c_int;
    fn SSL_CTX_set_default_verify_paths(ctx: *mut SSL_CTX) -> c_int;
    fn SSL_CTX_get0_param(ctx: *mut SSL_CTX) -> *mut c_void;
    fn X509_VERIFY_PARAM_set_flags(param: *mut c_void, flags: c_ulong) -> c_int;
    fn X509_VERIFY_PARAM_set1_host(param: *mut c_void, name: *const i8, len: usize) -> c_int;
    fn X509_VERIFY_PARAM_set1_ip_asc(param: *mut c_void, ip: *const i8) -> c_int;
    fn SSL_get_verify_result(ssl: *mut SSL) -> c_long;
    fn SSL_get1_peer_certificate(ssl: *const SSL) -> *mut c_void;
    fn X509_free(x: *mut c_void);
    fn X509_verify_cert_error_string(n: c_long) -> *const i8;
    // --- negotiated session (#134) -----------------------------------------
    fn SSL_get_version(ssl: *const SSL) -> *const i8;
    fn SSL_get_current_cipher(ssl: *const SSL) -> *const c_void;
    fn SSL_CIPHER_get_name(cipher: *const c_void) -> *const i8;
    fn SSL_CIPHER_get_kx_nid(cipher: *const c_void) -> c_int;
}

// (#134) Key-exchange NIDs from <openssl/obj_mac.h>.
const NID_KX_RSA: c_int = 1037;
const NID_KX_ECDHE: c_int = 1038;
const NID_KX_DHE: c_int = 1039;
const NID_KX_ECDHE_PSK: c_int = 1040;
const NID_KX_DHE_PSK: c_int = 1041;
/// TLS 1.3 suites: the key exchange is always (EC)DHE.
const NID_KX_ANY: c_int = 1063;

/// (#134) Forward secret: an ephemeral (EC)DHE key exchange, or TLS 1.3.
/// RSA, PSK, RSA-PSK, SRP and GOST key exchanges are not.
fn kx_forward_secret(nid: c_int) -> bool {
    match nid {
        NID_KX_ECDHE | NID_KX_DHE | NID_KX_ECDHE_PSK | NID_KX_DHE_PSK | NID_KX_ANY => true,
        NID_KX_RSA => false,   // the NPS 7.2 case: TLS 1.2 AES256-SHA256
        _ => false,
    }
}

unsafe fn c_text(p: *const i8) -> String {
    if p.is_null() { "unknown".into() } else { std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned() }
}

/// (#134) Read the negotiated protocol and cipher of an established session.
unsafe fn session_info(ssl: *mut SSL) -> TlsInfo {
    let c = SSL_get_current_cipher(ssl);
    let (cipher, kx) = if c.is_null() { ("unknown".to_string(), 0) }
                       else { (c_text(SSL_CIPHER_get_name(c)), SSL_CIPHER_get_kx_nid(c)) };
    TlsInfo { protocol: c_text(SSL_get_version(ssl)), cipher, forward_secret: kx_forward_secret(kx) }
}

const SSL_ERROR_WANT_READ: c_int = 2;
const SSL_ERROR_WANT_WRITE: c_int = 3;
const SSL_ERROR_ZERO_RETURN: c_int = 6;
const SSL_VERIFY_NONE: c_int = 0;
const SSL_VERIFY_PEER: c_int = 1;
const SSL_CTRL_SET_TLSEXT_HOSTNAME: c_int = 55; // SSL_set_tlsext_host_name macro
const SSL_CTRL_SET_MIN_PROTO_VERSION: c_int = 123; // SSL_CTX_set_min_proto_version macro
/// (#179) TLS 1.2: both appliances refuse TLS 1.0 and 1.1 (measured).
const TLS1_2_VERSION: c_long = 0x0303;
/// (#179) OpenSSL security level 1 (80-bit): accepts the RSA-1024 key of a
/// stock NPS 7.x certificate; level 0 is not needed (measured).
const SECURITY_LEVEL: c_int = 1;
/// Treat any certificate in the trust store as a trust ANCHOR, not just a
/// self-signed root. Required for pinning: appliance certificates are not
/// necessarily self-signed (one measured is a leaf CN=PSPL issued by CN=NTZA,
/// sent with no intermediate), so without this OpenSSL hunts for an issuer it
/// will never find and pinning the certificate the appliance actually presented
/// fails with "unable to get local issuer certificate".
const X509_V_FLAG_PARTIAL_CHAIN: c_ulong = 0x80000;

/// How much of the certificate to check (GH #3).
///
/// Three-way rather than a boolean because a stock appliance certificate cannot
/// satisfy hostname checking, so a boolean would offer a "secure" mode that is
/// impossible to use — which pushes people back to no verification at all.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SslVerify {
    /// Encrypt, do not verify. The default, for compatibility: appliances ship
    /// certificates no trust store contains, so verifying by default would
    /// break every working securityLevel 2/3 connection on upgrade.
    None,
    /// Validate the chain against `ssl_root_cert` (or the system trust store).
    Ca,
    /// `Ca` plus hostname/IP checking.
    Full,
}

impl SslVerify {
    /// Parse `"none" | "ca" | "full"`; an unrecognised value is an error rather
    /// than silently treated as off.
    pub fn parse(s: &str) -> Result<SslVerify> {
        match s.trim().to_ascii_lowercase().as_str() {
            "none" => Ok(SslVerify::None),
            "ca" => Ok(SslVerify::Ca),
            "full" => Ok(SslVerify::Full),
            other => Err(Error::new(format!(
                "ssl_verify must be none, ca or full (got {other:?}). Use ca with \
                 ssl_root_cert for a self-signed appliance certificate; full also \
                 checks the hostname and cannot pass against a stock appliance \
                 certificate."))),
        }
    }
}

/// Emitted once per PROCESS: a pool opening hundreds of connections must not
/// bury the log, but the operator must still be told the channel is
/// unauthenticated.
static TLS_WARNED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

fn warn_unverified_tls_once() {
    if !TLS_WARNED.swap(true, std::sync::atomic::Ordering::Relaxed) {
        eprintln!(
            "smartwire: WARNING - TLS is encrypting this connection but NOT verifying \
             the server certificate, so it is not protected against an active \
             man-in-the-middle. Fix: ssl_verify=\"ca\" with ssl_root_cert=<pem>, \
             pinning the appliance certificate from <data-dir>/security/server-cert.pem.");
    }
}

/// An established TLS session over an existing TCP socket. Owns both the
/// OpenSSL handles and the original stream (so the fd stays open for the
/// session's lifetime) and implements Read/Write for the protocol layer.
pub struct SslStream {
    ctx: *mut SSL_CTX,
    ssl: *mut SSL,
    /// (#1070) The SSL pointer for the pending probe; 0 after the drop.
    live: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    /// Keeps the underlying TcpStream (and its fd) alive.
    _keep: Box<dyn ReadWriteAny>,
    /// (#134) The negotiated protocol and cipher.
    pub(crate) info: TlsInfo,
    /// (#134) This connection logged the no-forward-secrecy warning (read by
    /// the tests: one warning per connection).
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fs_warned: bool,
}

/// Object-safe Read+Write bound so the stream box can be held generically.
pub trait ReadWriteAny: Read + Write + Send {}
impl<T: Read + Write + Send> ReadWriteAny for T {}

// The raw pointers are used from one thread at a time (the Connection is
// !Sync by design of the protocol — one in-flight statement per connection).
unsafe impl Send for SslStream {}

impl SslStream {
    /// Perform the TLS client handshake on `fd`, verifying the certificate as
    /// `verify` requires (GH #3). (#134) A session without forward secrecy
    /// is refused when `require_fs` is set, and warned about otherwise.
    pub fn connect_verified(fd: c_int, host: &str, keep: Box<dyn ReadWriteAny>,
                            verify: &SslVerify, root_cert: Option<&str>, require_fs: bool)
                            -> Result<SslStream> {
        unsafe {
            let ctx = SSL_CTX_new(TLS_client_method());
            if ctx.is_null() { return Err(Error::new("SSL_CTX_new failed")); }
            // (#179) Level 1 accepts the RSA-1024 key of a stock NPS 7.x
            // certificate. This governs PARAMETER STRENGTH, not whether we
            // verify; ssl_verify below decides that. The cipher list repeats
            // the level, because a distro crypto policy bakes its own level
            // into the DEFAULT list.
            SSL_CTX_set_security_level(ctx, SECURITY_LEVEL);
            // (#179) Never offer TLS 1.0 or 1.1: both appliances refuse them.
            if SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, std::ptr::null_mut()) != 1 {
                SSL_CTX_free(ctx);
                return Err(Error::new("could not set the TLS 1.2 minimum protocol version"));
            }
            // Naming a certificate to trust and then not verifying against it is
            // never intended, so a root cert on its own implies Ca.
            let effective = match (verify, root_cert) {
                (SslVerify::None, Some(_)) => SslVerify::Ca,
                (v, _) => v.clone(),
            };
            let ciphers = std::ffi::CString::new(cipher_list(&effective)).unwrap();
            SSL_CTX_set_cipher_list(ctx, ciphers.as_ptr());
            if effective == SslVerify::None {
                SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, std::ptr::null());
                warn_unverified_tls_once();
            } else {
                SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, std::ptr::null());
                match root_cert {
                    Some(path) => {
                        let cpath = std::ffi::CString::new(path)
                            .map_err(|_| Error::new("ssl_root_cert path contains a NUL byte"))?;
                        if SSL_CTX_load_verify_locations(ctx, cpath.as_ptr(), std::ptr::null()) != 1 {
                            SSL_CTX_free(ctx);
                            return Err(Error::new(format!(
                                "ssl_root_cert={path:?} could not be loaded as a PEM \
                                 certificate (check the path is readable and holds a \
                                 PEM-encoded X.509 certificate)")));
                        }
                        // Pinned certificate becomes a trust anchor in its own right.
                        let p = SSL_CTX_get0_param(ctx);
                        if !p.is_null() {
                            X509_VERIFY_PARAM_set_flags(p, X509_V_FLAG_PARTIAL_CHAIN);
                        }
                    }
                    None => {
                        if SSL_CTX_set_default_verify_paths(ctx) != 1 {
                            SSL_CTX_free(ctx);
                            return Err(Error::new(
                                "ssl_verify was requested with no ssl_root_cert and the \
                                 system trust store could not be loaded"));
                        }
                    }
                }
                if effective == SslVerify::Full {
                    let p = SSL_CTX_get0_param(ctx);
                    if !p.is_null() {
                        if let Ok(chost) = std::ffi::CString::new(host) {
                            // An IP must be matched against the iPAddress SAN, a
                            // DIFFERENT call: set1_host only ever compares DNS
                            // names, so dialling by IP against a certificate that
                            // legitimately carries IP:x.x.x.x would be refused as
                            // a hostname mismatch.
                            if X509_VERIFY_PARAM_set1_ip_asc(p, chost.as_ptr()) != 1
                                && X509_VERIFY_PARAM_set1_host(p, chost.as_ptr(), 0) != 1
                            {
                                // "full" with no expected name set is not
                                // verification: fail rather than silently
                                // skipping the hostname check (the C port
                                // treats this as fatal for the same reason).
                                SSL_CTX_free(ctx);
                                return Err(Error::new(format!(
                                    "could not set the expected certificate hostname {:?}", host)));
                            }
                        }
                    }
                }
            }
            let ssl = SSL_new(ctx);
            if ssl.is_null() { SSL_CTX_free(ctx); return Err(Error::new("SSL_new failed")); }
            // SNI is harmless and helps any middlebox; ignore failure.
            if let Ok(chost) = std::ffi::CString::new(host) {
                SSL_ctrl(ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, 0, chost.as_ptr() as *mut c_void);
            }
            if SSL_set_fd(ssl, fd) != 1 {
                SSL_free(ssl); SSL_CTX_free(ctx);
                return Err(Error::new("SSL_set_fd failed"));
            }
            // (#179) The error queue must hold only this handshake's reasons.
            ERR_clear_error();
            let rc = SSL_connect(ssl);
            if rc != 1 {
                let code = SSL_get_error(ssl, rc);
                let reasons = take_err_reasons();
                // (#179) A protocol-version failure first, in every mode: the
                // server offers only TLS 1.0 or 1.1, below the driver's floor.
                let detail = if is_protocol_version_failure(&reasons) {
                    format!("{TLS_VERSION_FIX} (OpenSSL: {})", reasons.join("; "))
                } else if is_non_tls_reply(&reasons) {
                    format!("{NON_TLS_REPLY} (OpenSSL: {})", reasons.join("; "))
                // Report the VERIFICATION reason when we asked to verify: the bare
                // SSL_get_error code sends people hunting the wrong thing.
                } else if effective != SslVerify::None {
                    let vr = SSL_get_verify_result(ssl);
                    let s = X509_verify_cert_error_string(vr);
                    let reason = if s.is_null() { String::new() }
                                 else { std::ffi::CStr::from_ptr(s).to_string_lossy().into_owned() };
                    format!(
                        "TLS certificate verification failed for {host}: {reason}. \
                         Appliances ship certificates that no system trust store contains \
                         — pass ssl_root_cert pointing at the appliance certificate (copy \
                         it from <data-dir>/security/server-cert.pem). A stock appliance \
                         certificate has no subjectAltName and is long expired, so neither \
                         ca nor full can pass against one until it is rotated.")
                } else {
                    format!("TLS handshake failed (SSL_get_error {code}; OpenSSL: {})", reasons.join("; "))
                };
                SSL_free(ssl); SSL_CTX_free(ctx);
                return Err(Error::new(detail));
            }
            // (#40) Defence in depth: in ca/full modes the peer must have
            // presented a certificate that verified. An anonymous handshake
            // sends none, and SSL_VERIFY_PEER does not reject that.
            if effective != SslVerify::None && !peer_verified(ssl) {
                SSL_free(ssl); SSL_CTX_free(ctx);
                return Err(Error::new(format!(
                    "TLS peer {host} presented no verifiable certificate; refusing an \
                     unauthenticated session")));
            }
            // (#134) Forward secrecy. NPS 7.2 negotiates TLS 1.2 AES256-SHA256
            // (RSA key exchange): whoever records the session and later gets
            // the server's RSA key can decrypt it, passwords included. This
            // runs before the caller sends any authentication message.
            let info = session_info(ssl);
            let mut fs_warned = false;
            if !info.forward_secret {
                if require_fs {
                    SSL_free(ssl); SSL_CTX_free(ctx);
                    return Err(Error::new(format!(
                        "TLS session without forward secrecy ({} {}) refused because \
                         require_forward_secrecy is set: a recorded session could be decrypted \
                         later with the server's RSA key. The connection is closed; no \
                         authentication message was sent.", info.protocol, info.cipher)));
                }
                eprintln!(
                    "smartwire: WARNING - TLS session without forward secrecy ({} {}): a recorded \
                     session can be decrypted later with the server's RSA key; set \
                     require_forward_secrecy to refuse such sessions", info.protocol, info.cipher);
                fs_warned = true;
            }
            let live = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(ssl as usize));
            Ok(SslStream { ctx, ssl, live, _keep: keep, info, fs_warned })
        }
    }
}

/// (#40) A non-NULL peer certificate and a verify result of X509_V_OK (0).
unsafe fn peer_verified(ssl: *mut SSL) -> bool {
    let cert = SSL_get1_peer_certificate(ssl);
    if cert.is_null() { return false; }
    X509_free(cert);
    SSL_get_verify_result(ssl) == 0
}

/// (#179) The error of a protocol-version failure names the fix.
pub(crate) const TLS_VERSION_FIX: &str = "TLS handshake failed: the server offers only TLS 1.0 or 1.1, \
    and the driver requires TLS 1.2 or higher. Fix: set enable_tls_v12 = true in postgresql.conf \
    (NPS 7.x) and restart";

/// (#214 review) The server answered the ClientHello with bytes that are
/// not TLS: no protocol-version advice applies.
pub(crate) const NON_TLS_REPLY: &str = "TLS handshake failed: the server answered with non-TLS bytes \
    (for example a plaintext error frame, a proxy or a wrong port), not with a TLS record";

/// Take the OpenSSL error queue as text, oldest first (it also clears it).
unsafe fn take_err_reasons() -> Vec<String> {
    let mut out = Vec::new();
    loop {
        let e = ERR_get_error();
        if e == 0 { break; }
        let mut buf = [0i8; 256];
        ERR_error_string_n(e, buf.as_mut_ptr(), buf.len());
        out.push(std::ffi::CStr::from_ptr(buf.as_ptr()).to_string_lossy().into_owned());
    }
    out
}

/// (#179) The OpenSSL reasons of a real protocol-version refusal: the
/// client floor ("unsupported protocol", "no protocols available") or the
/// server alert ("tlsv1 alert protocol version"). "wrong version number"
/// is NOT one: OpenSSL gives it for any non-TLS reply.
fn is_protocol_version_failure(reasons: &[String]) -> bool {
    reasons.iter().any(|r| {
        let r = r.to_ascii_lowercase();
        ["unsupported protocol", "alert protocol version", "no protocols available"]
            .iter().any(|k| r.contains(k))
    })
}

/// (#214 review) The OpenSSL reasons of a reply that is not TLS.
fn is_non_tls_reply(reasons: &[String]) -> bool {
    reasons.iter().any(|r| {
        let r = r.to_ascii_lowercase();
        ["wrong version number", "packet length too long", "http request"].iter().any(|k| r.contains(k))
    })
}

/// The cipher list for ca and full modes. `!aNULL:!eNULL` keep
/// authentication and encryption mandatory; (#179) `@SECLEVEL=1`, never 0.
pub(crate) const CIPHER_LIST: &str = "ALL:!aNULL:!eNULL:@SECLEVEL=1";
/// ssl_verify=none asks for encryption without authentication, so it does not
/// exclude anonymous suites; `!eNULL` still applies.
pub(crate) const CIPHER_LIST_NO_VERIFY: &str = "ALL:!eNULL:@SECLEVEL=1";

pub(crate) fn cipher_list(effective: &SslVerify) -> &'static str {
    match effective {
        SslVerify::None => CIPHER_LIST_NO_VERIFY,
        _ => CIPHER_LIST,
    }
}

impl Read for SslStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = unsafe { SSL_read(self.ssl, buf.as_mut_ptr() as *mut c_void, buf.len() as c_int) };
        if n > 0 { return Ok(n as usize); }
        match unsafe { SSL_get_error(self.ssl, n) } {
            // (#188) The socket receive timeout ran out with no record:
            // OpenSSL keeps its state, and the caller may retry the read.
            SSL_ERROR_WANT_READ | SSL_ERROR_WANT_WRITE =>
                Err(std::io::Error::new(std::io::ErrorKind::WouldBlock, "SSL_read: timeout")),
            SSL_ERROR_ZERO_RETURN => Ok(0),
            _ if n == 0 => Ok(0),
            _ => Err(std::io::Error::new(std::io::ErrorKind::Other, "SSL_read failed")),
        }
    }
}
impl Write for SslStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let n = unsafe { SSL_write(self.ssl, buf.as_ptr() as *const c_void, buf.len() as c_int) };
        if n <= 0 {
            return Err(std::io::Error::new(std::io::ErrorKind::Other, "SSL_write failed"));
        }
        Ok(n as usize)
    }
    fn flush(&mut self) -> std::io::Result<()> { Ok(()) } // SSL_write does not buffer
}

impl SslStream {
    /// (#1070) The count of received bytes that OpenSSL holds and has not
    /// given out yet. The probe gives 0 after the stream was dropped.
    pub(crate) fn pending_probe(&self) -> Box<dyn Fn() -> usize + Send> {
        let live = self.live.clone();
        Box::new(move || {
            let p = live.load(std::sync::atomic::Ordering::SeqCst);
            if p == 0 { return 0; }
            // SAFETY: p is the SSL of a live stream (Drop sets 0 before the
            // free), and only the thread that holds the connection calls it.
            unsafe { SSL_pending(p as *const SSL).max(0) as usize }
        })
    }
}

impl Drop for SslStream {
    fn drop(&mut self) {
        self.live.store(0, std::sync::atomic::Ordering::SeqCst);
        unsafe {
            SSL_free(self.ssl);
            SSL_CTX_free(self.ctx);
        }
    }
}

// The TLS layer takes a Unix file descriptor (c_int); on Windows a socket is
// not an int fd, so these handshake tests run on Unix only.
#[cfg(all(test, unix))]
pub(crate) mod tests {
    use super::*;
    use std::os::fd::AsRawFd;

    /// (#40) The cipher list must exclude anonymous and null suites.
    #[test]
    fn cipher_list_excludes_anonymous_and_null() {
        assert!(CIPHER_LIST.contains("!aNULL"));
        assert!(CIPHER_LIST.contains("!eNULL"));
        // ssl_verify=none keeps anonymous suites but never null encryption.
        assert!(!cipher_list(&SslVerify::None).contains("!aNULL"));
        assert!(cipher_list(&SslVerify::None).contains("!eNULL"));
        assert_eq!(cipher_list(&SslVerify::Ca), CIPHER_LIST);
        assert_eq!(cipher_list(&SslVerify::Full), CIPHER_LIST);
    }

    /// (#40) A server that offers only anonymous suites must be refused in
    /// ca and full modes. Needs the `openssl` CLI; skipped loudly if absent.
    #[test]
    fn anonymous_only_server_is_refused_when_verifying() {
        let probe = std::process::Command::new("openssl").arg("version").output();
        if probe.is_err() { eprintln!("SKIP: no openssl CLI"); return; }
        for (mode, label) in [(SslVerify::Ca, "ca"), (SslVerify::Full, "full")] {
            let (mut srv, tcp) = s_server(&["-nocert", "-cipher", "aNULL:@SECLEVEL=0", "-tls1_2", "-www"]);
            let fd = tcp.as_raw_fd();
            let r = SslStream::connect_verified(fd, "127.0.0.1", Box::new(tcp), &mode, None, false);
            let _ = srv.kill();
            let _ = srv.wait();
            assert!(r.is_err(), "{label}: anonymous handshake must be refused");
        }
    }

    // ---- (#134) fixtures ------------------------------------------------

    fn have_openssl() -> bool {
        std::process::Command::new("openssl").arg("version").output().is_ok()
    }

    /// A key and a self-signed certificate made by the openssl CLI in a fresh
    /// directory. `bits` and `md` give the shape (1024/md5 = stock NPS 7.x).
    pub(crate) fn make_cert(tag: &str, bits: u32, md: &str) -> (std::path::PathBuf, String, String) {
        let dir = std::env::temp_dir().join(format!("sw_tls_{tag}_{}_{}", std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir_all(&dir).unwrap();
        let key = dir.join("key.pem").to_string_lossy().into_owned();
        let cert = dir.join("cert.pem").to_string_lossy().into_owned();
        let st = std::process::Command::new("openssl")
            .args(["req", "-x509", "-newkey", &format!("rsa:{bits}"), &format!("-{md}"), "-nodes",
                   "-keyout", &key, "-out", &cert, "-days", "2", "-subj", "/CN=localhost"])
            .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null())
            .status().unwrap();
        assert!(st.success(), "openssl req {bits} {md} failed");
        (dir, key, cert)
    }

    /// What `openssl s_server` wrote on stdout and stderr, read by two
    /// threads so that a full pipe never blocks the child.
    pub(crate) struct ServerLog {
        out: std::thread::JoinHandle<String>,
        err: std::thread::JoinHandle<String>,
    }
    impl ServerLog {
        /// Call after the child has been killed and waited for.
        pub(crate) fn text(self) -> String {
            format!("s_server stdout:\n{}\ns_server stderr:\n{}",
                    self.out.join().unwrap_or_default(), self.err.join().unwrap_or_default())
        }
    }

    /// Start `openssl s_server` with `args` on a free port and return it with
    /// the first TCP connection to it.
    pub(crate) fn s_server(args: &[&str]) -> (std::process::Child, std::net::TcpStream) {
        let (srv, tcp, _log) = s_server_logged(args);
        (srv, tcp)
    }

    /// (#300) As `s_server`, and it also returns the server log. The start is
    /// deterministic: the test connects only after the child printed ACCEPT,
    /// which it does after it bound and listened. The old code probed the
    /// port in a loop, and the probe could reach a listener of ANOTHER test
    /// that had picked the same free port (every test picks its port with a
    /// bind and a drop). That listener allows one connection, so the other
    /// test then saw the peer close the socket (SSL_get_error 5). The picks
    /// are now serialised, and a child that cannot bind is started again on a
    /// new port. The child has no -quiet, because -quiet hides ACCEPT.
    pub(crate) fn s_server_logged(args: &[&str]) -> (std::process::Child, std::net::TcpStream, ServerLog) {
        use std::io::{BufRead, BufReader, Read};
        use std::sync::{mpsc, Mutex};
        static START: Mutex<()> = Mutex::new(());
        let _one_start_at_a_time = START.lock().unwrap_or_else(|e| e.into_inner());
        let mut last = String::new();
        for _attempt in 0..5 {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = l.local_addr().unwrap().port();
            drop(l);
            let mut a = vec!["s_server".to_string(), "-accept".into(), format!("127.0.0.1:{port}"),
                             "-naccept".into(), "1".into()];
            a.extend(args.iter().map(|s| s.to_string()));
            let mut srv = std::process::Command::new("openssl").args(&a)
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped())
                .spawn().unwrap();
            let so = srv.stdout.take().unwrap();
            let se = srv.stderr.take().unwrap();
            let (tx, rx) = mpsc::channel();
            let out = std::thread::spawn(move || {
                let mut all = String::new();
                for line in BufReader::new(so).lines().map_while(|l| l.ok()) {
                    if line.trim() == "ACCEPT" { let _ = tx.send(()); }
                    all.push_str(&line); all.push('\n');
                }
                all
            });
            let err = std::thread::spawn(move || {
                let mut all = String::new();
                let _ = BufReader::new(se).read_to_string(&mut all);
                all
            });
            let log = ServerLog { out, err };
            // The stdout thread ends when the child exits, and then the
            // sender drops: recv_timeout returns an error at once.
            if rx.recv_timeout(std::time::Duration::from_secs(20)).is_ok() {
                match std::net::TcpStream::connect(("127.0.0.1", port)) {
                    Ok(t) => return (srv, t, log),
                    Err(e) => {
                        let _ = srv.kill(); let _ = srv.wait();
                        last = format!("connect to the listening s_server failed: {e}\n{}", log.text());
                        continue;
                    }
                }
            }
            let _ = srv.kill();
            let _ = srv.wait();
            last = format!("{a:?}\n{}", log.text());
        }
        panic!("openssl s_server did not start after 5 tries: {last}");
    }

    fn tls_to(args: &[&str], mode: &SslVerify, root: Option<&str>) -> Result<SslStream> {
        tls_to_fs(args, mode, root, false)
    }
    fn tls_to_fs(args: &[&str], mode: &SslVerify, root: Option<&str>, require_fs: bool) -> Result<SslStream> {
        let (mut srv, tcp, log) = s_server_logged(args);
        let fd = tcp.as_raw_fd();
        let r = SslStream::connect_verified(fd, "localhost", Box::new(tcp), mode, root, require_fs);
        let _ = srv.kill();
        let _ = srv.wait();
        // (#300) A failed handshake shows what the server said.
        let text = log.text();
        if r.is_err() { eprintln!("{args:?}: {text}"); }
        r
    }

    // ---- (#179) protocol floor and security level -----------------------------

    /// Both appliances refuse TLS 1.0 and 1.1 (measured), so the driver must
    /// not offer them: a TLS 1.0-only server is refused.
    #[test]
    fn tls10_only_server_is_refused() {
        if !have_openssl() { eprintln!("SKIP: no openssl CLI"); return; }
        let (dir, key, cert) = make_cert("t10", 2048, "sha256");
        for args in [["-tls1", "-cipher", "AES256-SHA:@SECLEVEL=0"], ["-tls1_1", "-cipher", "AES256-SHA:@SECLEVEL=0"]] {
            let mut a = vec!["-key", &key, "-cert", &cert];
            a.extend(args);
            // (#179 owner decision) The error names the fix, in every mode.
            for mode in [SslVerify::None, SslVerify::Ca] {
                let root = if mode == SslVerify::Ca { Some(cert.as_str()) } else { None };
                let e = tls_to(&a, &mode, root).err().expect("a session below TLS 1.2 must be refused");
                assert!(e.message().contains("set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"),
                        "{args:?} {mode:?}: {}", e.message());
            }
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    /// (#179) Only a protocol-version reason gives the enable_tls_v12 advice.
    #[test]
    fn protocol_version_failure_is_told_apart() {
        let r = |s: &str| vec![s.to_string()];
        assert!(is_protocol_version_failure(&r("error:0A000102:SSL routines::unsupported protocol")));
        assert!(is_protocol_version_failure(&r("error:0A00042E:SSL routines::tlsv1 alert protocol version")));
        assert!(!is_protocol_version_failure(&r("error:0A000086:SSL routines::certificate verify failed")));
        assert!(!is_protocol_version_failure(&r("error:0A00010B:SSL routines::wrong version number")));
        assert!(is_non_tls_reply(&r("error:0A00010B:SSL routines::wrong version number")));
        assert!(!is_protocol_version_failure(&[]));
    }

    /// (#214 review) A non-TLS reply (a plaintext 'E' frame, a proxy, a
    /// wrong port) is not a protocol-version refusal: no enable_tls_v12
    /// advice, and the error says the server answered with non-TLS bytes.
    #[test]
    fn non_tls_reply_gets_no_enable_tls_v12_advice() {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let h = std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut b = [0u8; 512];
            let _ = s.read(&mut b);                      // the ClientHello
            let _ = s.write_all(b"EFATAL:  no pg_hba.conf entry for host\0");
        });
        let tcp = std::net::TcpStream::connect(addr).unwrap();
        let fd = tcp.as_raw_fd();
        let e = SslStream::connect_verified(fd, "localhost", Box::new(tcp), &SslVerify::None, None, false)
            .err().expect("a non-TLS reply must fail the handshake");
        h.join().unwrap();
        assert!(!e.message().contains("enable_tls_v12"), "{}", e.message());
        assert!(e.message().contains("non-TLS"), "{}", e.message());
    }

    /// (#214 review) The context itself carries the TLS 1.2 minimum. (On
    /// OpenSSL 3 security level 1 alone refuses TLS 1.0 and 1.1, so a
    /// handshake test cannot show that the minimum-version call works.)
    #[test]
    fn context_minimum_protocol_is_tls_1_2() {
        if !have_openssl() { eprintln!("SKIP: no openssl CLI"); return; }
        let (dir, key, cert) = make_cert("min", 2048, "sha256");
        let s = tls_to(&["-key", &key, "-cert", &cert, "-tls1_2"], &SslVerify::None, None).expect("TLS 1.2 connects");
        const SSL_CTRL_GET_MIN_PROTO_VERSION: c_int = 130;
        let v = unsafe { SSL_CTX_ctrl(s.ctx, SSL_CTRL_GET_MIN_PROTO_VERSION, 0, std::ptr::null_mut()) };
        assert_eq!(v, 0x0303, "the minimum protocol version of the context must be TLS 1.2");
        drop(s);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// The cipher lists use security level 1, never 0.
    #[test]
    fn cipher_lists_use_security_level_1() {
        for l in [CIPHER_LIST, CIPHER_LIST_NO_VERIFY] {
            assert!(l.ends_with("@SECLEVEL=1"), "{l}");
            assert!(!l.contains("@SECLEVEL=0"), "{l}");
        }
    }

    /// The stock NPS 7.x certificate shape (RSA 1024, MD5) still connects
    /// with verification off at TLS 1.2 (the NPS 7.2 suite AES256-SHA256),
    /// and a pinned modern certificate still verifies (ca and full).
    #[test]
    fn stock_certificate_and_verified_modes_still_connect() {
        if !have_openssl() { eprintln!("SKIP: no openssl CLI"); return; }
        let (d1, key, cert) = make_cert("stock", 1024, "md5");
        let r = tls_to(&["-key", &key, "-cert", &cert, "-tls1_2", "-cipher", "AES256-SHA256:@SECLEVEL=0"],
                       &SslVerify::None, None);
        assert!(r.is_ok(), "stock-shaped certificate, verification off: {:?}", r.err());
        let (d2, key, cert) = make_cert("pin", 2048, "sha256");
        for mode in [SslVerify::Ca, SslVerify::Full] {
            for args in [["-tls1_2", "-cipher", "AES256-SHA256"], ["-tls1_2", "-cipher", "ECDHE-RSA-AES256-GCM-SHA384"]] {
                let mut a = vec!["-key", &key, "-cert", &cert];
                a.extend(args);
                let r = tls_to(&a, &mode, Some(&cert));
                assert!(r.is_ok(), "{mode:?} {args:?}: {:?}", r.err());
            }
        }
        let _ = std::fs::remove_dir_all(d1);
        let _ = std::fs::remove_dir_all(d2);
    }

    /// (#300) Many servers start at once, as the parallel tests do. Each
    /// client must reach ITS OWN server: a handshake that fails with
    /// "SSL_get_error 5" means that the client reached another test's
    /// listener, or a server that was not ready.
    #[test]
    fn parallel_server_starts_each_reach_their_own_server() {
        if !have_openssl() { eprintln!("SKIP: no openssl CLI"); return; }
        let (dir, key, cert) = make_cert("par", 2048, "sha256");
        let hs: Vec<_> = (0..12).map(|i| {
            let (key, cert) = (key.clone(), cert.clone());
            std::thread::spawn(move || {
                for round in 0..3 {
                    let r = tls_to(&["-key", &key, "-cert", &cert, "-tls1_2", "-cipher", "AES256-SHA256"],
                                   &SslVerify::None, None);
                    assert!(r.is_ok(), "thread {i} round {round}: {:?}", r.err());
                }
            })
        }).collect();
        for h in hs { h.join().unwrap(); }
        let _ = std::fs::remove_dir_all(dir);
    }

    // ---- (#134) forward secrecy ------------------------------------------------

    #[test]
    fn key_exchange_classification() {
        assert!(!kx_forward_secret(NID_KX_RSA));
        for nid in [1038, 1039, 1040, 1041, NID_KX_ANY] { assert!(kx_forward_secret(nid), "{nid}"); }
        for nid in [1042, 1043, 1044, 1045, 1218, 0] { assert!(!kx_forward_secret(nid), "{nid}"); }
    }

    /// NPS 7.2 negotiates TLS 1.2 AES256-SHA256 (RSA key exchange): the
    /// session connects with ONE warning; with require_forward_secrecy it is
    /// refused, and the error names the protocol and the cipher.
    #[test]
    fn rsa_key_exchange_warns_or_is_refused() {
        if !have_openssl() { eprintln!("SKIP: no openssl CLI"); return; }
        let (dir, key, cert) = make_cert("fs1", 2048, "sha256");
        let a = ["-key", key.as_str(), "-cert", cert.as_str(), "-tls1_2", "-cipher", "AES256-SHA256"];
        let st = tls_to_fs(&a, &SslVerify::None, None, false).expect("connects by default");
        assert_eq!((st.info.protocol.as_str(), st.info.cipher.as_str(), st.info.forward_secret),
                   ("TLSv1.2", "AES256-SHA256", false));
        assert!(st.fs_warned, "one warning for this connection");
        let e = tls_to_fs(&a, &SslVerify::None, None, true).err().expect("refused with the option");
        assert!(e.message().contains("TLSv1.2") && e.message().contains("AES256-SHA256") && e.message().contains("forward secrecy"), "{}", e.message());
        // a verified (pinned) session follows the same rule
        let e = tls_to_fs(&a, &SslVerify::Ca, Some(&cert), true).err().expect("refused in ca mode too");
        assert!(e.message().contains("AES256-SHA256"), "{}", e.message());
        let _ = std::fs::remove_dir_all(dir);
    }

    /// NPS 11.2 negotiates ECDHE; TLS 1.3 is always forward secret. No
    /// warning, and the option connects.
    #[test]
    fn ecdhe_and_tls13_are_forward_secret() {
        if !have_openssl() { eprintln!("SKIP: no openssl CLI"); return; }
        let (dir, key, cert) = make_cert("fs2", 2048, "sha256");
        for (args, proto) in [(["-tls1_2", "-cipher", "ECDHE-RSA-AES256-GCM-SHA384"], "TLSv1.2"),
                              (["-tls1_3", "-cipher", "ALL"], "TLSv1.3")] {
            let mut a = vec!["-key", key.as_str(), "-cert", cert.as_str()];
            a.extend(args);
            for require in [false, true] {
                let st = tls_to_fs(&a, &SslVerify::None, None, require)
                    .unwrap_or_else(|e| panic!("{args:?} require={require}: {}", e.message()));
                assert_eq!(st.info.protocol, proto);
                assert!(st.info.forward_secret, "{args:?}: {}", st.info.cipher);
                assert!(!st.fs_warned, "{args:?}: no warning");
            }
        }
        let _ = std::fs::remove_dir_all(dir);
    }
}
