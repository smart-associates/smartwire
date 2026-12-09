//! Kerberos (GSSAPI) authentication.
//!
//! Two wire flavours exist for auth code 2 (legacy `krb5_sendauth`) and code
//! 7 (PostgreSQL-style GSS token exchange) — see PROTOCOL.md §4 and
//! `conn.rs`'s `krb_auth_sendauth` / `krb_auth_gss`. This module owns only
//! the GSSAPI side: obtaining a token from the ambient ticket cache and the
//! ASN.1 surgery needed to convert between a GSS-API `InitialContextToken`
//! and the bare AP-REQ/AP-REP the legacy sendauth exchange expects.
//!
//! ## Why dlopen, not a linked/crates.io dependency
//!
//! This crate is deliberately dependency-free (see lib.rs) so it builds in
//! offline/vendored environments and produces a package whose declared
//! dependencies never change. Adding `gssapi`/`libgssapi-sys`/`cross-krb5`
//! would both pull in crates.io and — because those crates link
//! `libgssapi_krb5.so` at build time — turn krb5-devel into a *build-time*
//! requirement for every consumer of this crate, even ones who never use
//! Kerberos. Instead we `dlopen()` the GSSAPI runtime lazily, the first time
//! a caller actually asks for a Kerberos connection, and restate the tiny
//! slice of the GSSAPI v2 C ABI we call (RFC 2744 — ABI-stable across MIT
//! krb5 and Heimdal, unchanged in decades). A host with no Kerberos runtime
//! at all still compiles and links this crate; it only fails, with a clear
//! message, if `ConnectOpts::kerberos` is actually set to `true`.
//!
//! `dlopen`/`dlsym`/`dlclose`/`dlerror` themselves need no extra crate or
//! link flag: they live in libc (glibc has folded `libdl` into `libc.so`
//! since 2.34, and every libc before that exports them too), which every
//! Rust binary already links.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::sync::OnceLock;

use crate::conn::{Error, Result};

// DER-encoded OID body for the Kerberos 5 mechanism (1.2.840.113554.1.2.2),
// spelled out rather than dlsym'd: GSSAPI *data* exports are the least
// portable part of its ABI. Defined outside the platform gate because the
// token-surgery helpers below use it on every target.
static OID_KRB5_MECH: [u8; 9] =
    [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02];

// GSSAPI is reached through dlopen/dlsym, which are POSIX interfaces that do
// not exist on Windows — declaring them unconditionally broke the
// x86_64-pc-windows-gnu cross-compile at link time (undefined reference to
// `dlerror'). Windows Kerberos means SSPI, which is a different API and a
// separate piece of work; until it is implemented this driver reports the
// gap honestly on Windows rather than failing to build or pretending to
// support it. The .NET driver already does Windows Kerberos via SSPI.
#[cfg(unix)]
mod platform {
use super::*;

// ---- minimal libc surface for dlopen (no extra crate — see module docs) ----

extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlerror() -> *mut c_char;
}

const RTLD_LAZY: c_int = 1;

// ---- minimal, ABI-compatible restatement of the GSSAPI v2 C bindings ------
// We deliberately do NOT bind against a gssapi.h-derived crate: these layouts
// are RFC 2744 and have been stable across MIT krb5 and Heimdal for decades,
// so restating them here costs nothing and keeps the crate dependency-free.

type OmUint32 = u32;

#[repr(C)]
struct GssBufferDesc {
    length: usize,
    value: *mut c_void,
}
type GssBufferT = *mut GssBufferDesc;

// (#99) Apple's GSS.framework and Homebrew MIT krb5 headers use
// #pragma pack(2) on Intel macOS: `elements` sits at offset 4 there.
#[cfg_attr(all(target_os = "macos", target_arch = "x86_64"), repr(C, packed(2)))]
#[cfg_attr(not(all(target_os = "macos", target_arch = "x86_64")), repr(C))]
struct GssOidDesc {
    length: OmUint32,
    elements: *mut c_void,
}
type GssOid = *mut GssOidDesc;

type GssName = *mut c_void;
type GssCtx = *mut c_void;

// (OID_KRB5_MECH is defined above the platform gate — the ASN.1 helpers need
// it on every target, including Windows where there is no GSSAPI to load.)
static OID_HOSTBASED_SERVICE: [u8; 10] = // 1.2.840.113554.1.2.1.4
    [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x01, 0x04];

const GSS_MUTUAL_FLAG: OmUint32 = 2; // ap-options mutual-required, matches the live capture
const GSS_S_CONTINUE_NEEDED: OmUint32 = 1; // bit 0 of the major status
const GSS_ERROR_MASK: OmUint32 = 0xFFFF_0000; // routine + calling error fields
const GSS_C_GSS_CODE: c_int = 1; // status_type for gss_display_status
const GSS_C_MECH_CODE: c_int = 2;

type FnImportName =
    unsafe extern "C" fn(*mut OmUint32, GssBufferT, GssOid, *mut GssName) -> OmUint32;
#[allow(clippy::type_complexity)]
type FnInitSecContext = unsafe extern "C" fn(
    *mut OmUint32,
    *mut c_void, // claimant_cred_handle (GSS_C_NO_CREDENTIAL)
    *mut GssCtx,
    GssName,
    GssOid,
    OmUint32,
    OmUint32,
    *mut c_void, // channel bindings (unused)
    GssBufferT,
    *mut GssOid,
    GssBufferT,
    *mut OmUint32,
    *mut OmUint32,
) -> OmUint32;
type FnDeleteSecContext = unsafe extern "C" fn(*mut OmUint32, *mut GssCtx, GssBufferT) -> OmUint32;
type FnReleaseName = unsafe extern "C" fn(*mut OmUint32, *mut GssName) -> OmUint32;
type FnReleaseBuffer = unsafe extern "C" fn(*mut OmUint32, GssBufferT) -> OmUint32;
type FnDisplayStatus = unsafe extern "C" fn(
    *mut OmUint32,
    OmUint32,
    c_int,
    GssOid,
    *mut OmUint32,
    GssBufferT,
) -> OmUint32;

struct GssApi {
    import_name: FnImportName,
    init_sec_context: FnInitSecContext,
    delete_sec_context: FnDeleteSecContext,
    release_name: FnReleaseName,
    release_buffer: FnReleaseBuffer,
    display_status: FnDisplayStatus,
}
// Safety: every field is an immutable function pointer resolved once at
// process start and never mutated afterwards — sharing it across threads is
// as safe as sharing any other 'static fn pointer.
unsafe impl Send for GssApi {}
unsafe impl Sync for GssApi {}

/// Resolved once per process: dlopen/dlsym are not free, and a connection
/// pool would otherwise pay for them on every single connect.
static GSSAPI: OnceLock<std::result::Result<GssApi, String>> = OnceLock::new();

unsafe fn dlsym_required(h: *mut c_void, name: &str) -> std::result::Result<*mut c_void, String> {
    let cname = CString::new(name).unwrap();
    let sym = dlsym(h, cname.as_ptr());
    if sym.is_null() {
        Err(format!("missing symbol {name}"))
    } else {
        Ok(sym)
    }
}

/// (#99) GSSAPI library candidates in load order. On macOS dyld searches
/// the current directory for a bare leaf name, so only absolute paths are
/// tried there. glibc never searches the current directory, so Linux tries
/// the absolute distribution paths first and then the versioned sonames.
#[cfg(target_os = "macos")]
pub(crate) const GSS_CANDIDATES: &[&CStr] = &[
    c"/System/Library/Frameworks/GSS.framework/GSS",
    c"/opt/homebrew/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
    c"/usr/local/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
];
#[cfg(not(target_os = "macos"))]
pub(crate) const GSS_CANDIDATES: &[&CStr] = &[
    c"/usr/lib64/libgssapi_krb5.so.2",                  // RHEL family
    c"/usr/lib/x86_64-linux-gnu/libgssapi_krb5.so.2",   // Debian family
    c"/usr/lib/aarch64-linux-gnu/libgssapi_krb5.so.2",
    c"/usr/lib/libgssapi_krb5.so.2",
    // Versioned soname next: what every distribution ships, and it survives
    // a host with the runtime but not the -devel symlink.
    c"libgssapi_krb5.so.2",
    c"libgssapi_krb5.so",
    c"libgssapi.so.3", // Heimdal
];

fn load() -> Result<&'static GssApi> {
    let loaded = GSSAPI.get_or_init(|| unsafe {
        let mut handle = std::ptr::null_mut();
        for name in GSS_CANDIDATES {
            handle = dlopen(name.as_ptr(), RTLD_LAZY);
            if !handle.is_null() {
                break;
            }
        }
        if handle.is_null() {
            // dlerror() CLEARS the error on read, so call it exactly once —
            // calling it twice (e.g. inside a ternary/format! with two
            // reads) always reports "(null)" on the second read and throws
            // away the real reason.
            let why = dlerror();
            let why = if why.is_null() {
                "dlopen failed".to_string()
            } else {
                CStr::from_ptr(why).to_string_lossy().into_owned()
            };
            return Err(format!(
                "Kerberos requested but the system GSSAPI runtime could not be \
                 loaded ({why}) — install it (RHEL/CentOS: krb5-libs; \
                 Debian/Ubuntu: libgssapi-krb5-2), or connect with a password instead"
            ));
        }
        macro_rules! sym {
            ($name:literal) => {
                match dlsym_required(handle, $name) {
                    Ok(p) => p,
                    Err(_) => {
                        return Err(format!(
                            "loaded a GSSAPI library but it is missing the standard \
                             gss_* entry points — check that the runtime on this host \
                             is the MIT/Heimdal GSSAPI library"
                        ))
                    }
                }
            };
        }
        Ok(GssApi {
            import_name: std::mem::transmute::<*mut c_void, FnImportName>(sym!("gss_import_name")),
            init_sec_context: std::mem::transmute::<*mut c_void, FnInitSecContext>(sym!(
                "gss_init_sec_context"
            )),
            delete_sec_context: std::mem::transmute::<*mut c_void, FnDeleteSecContext>(sym!(
                "gss_delete_sec_context"
            )),
            release_name: std::mem::transmute::<*mut c_void, FnReleaseName>(sym!("gss_release_name")),
            release_buffer: std::mem::transmute::<*mut c_void, FnReleaseBuffer>(sym!(
                "gss_release_buffer"
            )),
            display_status: std::mem::transmute::<*mut c_void, FnDisplayStatus>(sym!(
                "gss_display_status"
            )),
        })
    });
    loaded.as_ref().map_err(|e| Error::new(e.clone()))
}

/// Collect one GSSAPI status chain into a string (the mech-specific chain
/// carries the krb5 text an operator can actually act on).
fn status_text(gssapi: &GssApi, code: OmUint32, status_type: c_int) -> String {
    let mut msg_ctx: OmUint32 = 0;
    let mut minor: OmUint32 = 0;
    let mut out = String::new();
    loop {
        let mut buf = GssBufferDesc { length: 0, value: std::ptr::null_mut() };
        let major = unsafe {
            (gssapi.display_status)(
                &mut minor,
                code,
                status_type,
                std::ptr::null_mut(),
                &mut msg_ctx,
                &mut buf,
            )
        };
        if major & GSS_ERROR_MASK != 0 {
            return out;
        }
        if !buf.value.is_null() && buf.length > 0 {
            if !out.is_empty() {
                out.push_str("; ");
            }
            let bytes = unsafe { std::slice::from_raw_parts(buf.value as *const u8, buf.length) };
            out.push_str(&String::from_utf8_lossy(bytes));
        }
        let mut ignore: OmUint32 = 0;
        unsafe { (gssapi.release_buffer)(&mut ignore, &mut buf) };
        if msg_ctx == 0 {
            return out;
        }
    }
}

/// Turn a GSSAPI failure into the message an operator needs. The single most
/// common cause by far is "no ticket / expired ticket", and the raw GSSAPI
/// text for it ("No Kerberos credentials available", "No credentials cache
/// found") tells a DBA nothing about what to do — so those two cases get an
/// explicit "run kinit" instruction. Everything else is reported verbatim,
/// both status chains, so nothing is ever swallowed.
fn gss_fail(gssapi: &GssApi, what: &str, major: OmUint32, minor: OmUint32) -> Error {
    let gtext = status_text(gssapi, major, GSS_C_GSS_CODE);
    let mtext = status_text(gssapi, minor, GSS_C_MECH_CODE);
    if mtext.contains("credentials cache")
        || mtext.contains("No credentials")
        || gtext.contains("No credentials")
        || mtext.contains("not found in cache")
    {
        Error::new(format!("no Kerberos ticket — run kinit and retry ({what}: {mtext})"))
    } else if mtext.contains("expired") || gtext.contains("expired") {
        Error::new(format!("Kerberos ticket expired — run kinit and retry ({what}: {mtext})"))
    } else if mtext.contains("Server not found") {
        Error::new(format!(
            "Kerberos: SPN netezza/<host> is not in the KDC — the host must be the \
             appliance FQDN exactly as it appears in the appliance's own keytab ({what}: {mtext})"
        ))
    } else if mtext.contains("Clock skew") {
        Error::new(format!("Kerberos: clock skew between this host and the KDC is too great ({what}: {mtext})"))
    } else {
        Error::new(format!("Kerberos {what} failed: {gtext} / {mtext}"))
    }
}

/// One GSSAPI security context, spanning the (usually single) legs of
/// `gss_init_sec_context` needed to authenticate to the appliance's SPN.
pub struct GssContext {
    gssapi: &'static GssApi,
    ctx: GssCtx,
    target: GssName,
    /// (#42) The ret_flags of the last step held GSS_C_MUTUAL_FLAG.
    mutual: bool,
}

impl GssContext {
    /// Import the target name for SPN `netezza/<host>` (GSS host-based-service
    /// form `netezza@<host>`). The service component is the literal
    /// "netezza" — the same constant sent in plaintext as the sendauth
    /// service name, and the sole entry in the appliance's keytab.
    pub fn begin(host: &str) -> Result<Self> {
        let gssapi = load()?;
        let spn = format!("netezza@{host}");
        let mut buf = GssBufferDesc {
            length: spn.len(),
            value: spn.as_bytes().as_ptr() as *mut c_void,
        };
        let mut hostsvc = GssOidDesc {
            length: OID_HOSTBASED_SERVICE.len() as OmUint32,
            elements: OID_HOSTBASED_SERVICE.as_ptr() as *mut c_void,
        };
        let mut target: GssName = std::ptr::null_mut();
        let mut minor: OmUint32 = 0;
        let major =
            unsafe { (gssapi.import_name)(&mut minor, &mut buf, &mut hostsvc, &mut target) };
        if major & GSS_ERROR_MASK != 0 {
            return Err(gss_fail(gssapi, "SPN import", major, minor));
        }
        Ok(GssContext { gssapi, ctx: std::ptr::null_mut(), target, mutual: false })
    }

    /// One `gss_init_sec_context` leg. Returns the output token (empty if
    /// none was produced) and whether the context is now fully established.
    pub fn step(&mut self, input: &[u8]) -> Result<(Vec<u8>, bool)> {
        let mut inbuf = GssBufferDesc {
            length: input.len(),
            value: input.as_ptr() as *mut c_void,
        };
        let mut outbuf = GssBufferDesc { length: 0, value: std::ptr::null_mut() };
        let mut krb5 = GssOidDesc {
            length: OID_KRB5_MECH.len() as OmUint32,
            elements: OID_KRB5_MECH.as_ptr() as *mut c_void,
        };
        let mut minor: OmUint32 = 0;
        let mut flags: OmUint32 = 0;
        let major = unsafe {
            (self.gssapi.init_sec_context)(
                &mut minor,
                std::ptr::null_mut(), // GSS_C_NO_CREDENTIAL: use the ambient ticket cache
                &mut self.ctx,
                self.target,
                &mut krb5,
                GSS_MUTUAL_FLAG,
                0, // default lifetime
                std::ptr::null_mut(),
                if input.is_empty() { std::ptr::null_mut() } else { &mut inbuf },
                std::ptr::null_mut(),
                &mut outbuf,
                &mut flags,
                std::ptr::null_mut(),
            )
        };
        if major & GSS_ERROR_MASK != 0 {
            let mut ignore: OmUint32 = 0;
            if !outbuf.value.is_null() {
                unsafe { (self.gssapi.release_buffer)(&mut ignore, &mut outbuf) };
            }
            return Err(gss_fail(self.gssapi, "context initialisation", major, minor));
        }
        let out = if outbuf.value.is_null() || outbuf.length == 0 {
            Vec::new()
        } else {
            let bytes =
                unsafe { std::slice::from_raw_parts(outbuf.value as *const u8, outbuf.length) }
                    .to_vec();
            let mut ignore: OmUint32 = 0;
            unsafe { (self.gssapi.release_buffer)(&mut ignore, &mut outbuf) };
            bytes
        };
        let complete = major & GSS_S_CONTINUE_NEEDED == 0;
        self.mutual = flags & GSS_MUTUAL_FLAG != 0;
        Ok((out, complete))
    }

    /// (#42) True when the last step finished the context and the returned
    /// flags show mutual authentication: the acceptor proved its identity.
    pub fn mutual_authenticated(&self, complete: bool) -> bool {
        complete && self.mutual
    }
}

impl Drop for GssContext {
    fn drop(&mut self) {
        let mut ignore: OmUint32 = 0;
        unsafe {
            if !self.ctx.is_null() {
                (self.gssapi.delete_sec_context)(&mut ignore, &mut self.ctx, std::ptr::null_mut());
            }
            if !self.target.is_null() {
                (self.gssapi.release_name)(&mut ignore, &mut self.target);
            }
        }
    }
}


}  // mod platform (unix)

#[cfg(unix)]
pub use platform::GssContext;

/// Windows stand-in for the Unix GSSAPI context.
///
/// Exists so the crate BUILDS for Windows targets with the Kerberos API
/// present but honest: every entry point returns a clear, actionable error
/// instead of a link failure or a silent fallback to password auth.
#[cfg(windows)]
pub struct GssContext;

#[cfg(windows)]
const WINDOWS_UNSUPPORTED: &str =
    "Kerberos is not implemented on Windows in this driver: Windows Kerberos \
     goes through SSPI, not the POSIX GSSAPI this build uses. Use password \
     authentication here, or use the .NET driver, which does support Windows \
     Kerberos.";

#[cfg(windows)]
impl GssContext {
    pub fn begin(_host: &str) -> Result<Self> {
        Err(Error::new(WINDOWS_UNSUPPORTED.to_string()))
    }

    /// Unreachable in practice — `begin` always fails first — but present so the
    /// Windows build type-checks against the same call sites as the Unix one,
    /// which is what stops the two drifting apart unnoticed.
    pub fn step(&mut self, _input: &[u8]) -> Result<(Vec<u8>, bool)> {
        Err(Error::new(WINDOWS_UNSUPPORTED.to_string()))
    }

    pub fn mutual_authenticated(&self, _complete: bool) -> bool { false }
}

// ---- ASN.1 / GSS-token surgery for the legacy sendauth path ----------------
// `gss_init_sec_context()` can only emit a GSS-API InitialContextToken:
//     0x60 <BER len> 06 <oid len> <mech OID> <2-byte token id> <AP-REQ>
// `krb5_sendauth()` wants the *bare* AP-REQ with no envelope at all. We parse
// the BER lengths properly (definite short AND long form) instead of skipping
// a fixed offset: a hardcoded "byte 18 onward" happens to be right for the
// 9-byte krb5 mech OID with a 2-byte long-form length, and silently wrong the
// moment either changes. The AP-REQ tag check at the end is the tripwire
// that proves the parse landed where we think it did.

/// Read one BER definite length, advancing `*pos`. Returns `None` on a
/// truncated or indefinite-form length (neither can appear in a valid GSS
/// token).
fn asn1_len(b: &[u8], pos: &mut usize) -> Option<usize> {
    if *pos >= b.len() {
        return None;
    }
    let first = b[*pos];
    *pos += 1;
    if first & 0x80 == 0 {
        return Some(first as usize);
    }
    let cnt = (first & 0x7F) as usize;
    if cnt == 0 || cnt > 4 || *pos + cnt > b.len() {
        return None;
    }
    let mut len = 0usize;
    for _ in 0..cnt {
        len = (len << 8) | b[*pos] as usize;
        *pos += 1;
    }
    Some(len)
}

/// Return the bare AP-REQ slice inside a GSS `InitialContextToken`.
pub fn strip_gss_wrapper(tok: &[u8]) -> Result<&[u8]> {
    let mut p = 1usize;
    if tok.len() < 2 || tok[0] != 0x60 {
        return Err(Error::new(format!(
            "Kerberos: GSS token starts with 0x{:02x}, expected 0x60 (InitialContextToken)",
            tok.first().copied().unwrap_or(0)
        )));
    }
    if asn1_len(tok, &mut p).is_none() {
        return Err(Error::new("Kerberos: bad GSS token length"));
    }
    if p >= tok.len() || tok[p] != 0x06 {
        return Err(Error::new("Kerberos: GSS token has no mech OID"));
    }
    p += 1;
    let oidlen = match asn1_len(tok, &mut p) {
        Some(n) if p + n + 2 <= tok.len() => n,
        _ => return Err(Error::new("Kerberos: truncated GSS token")),
    };
    p += oidlen + 2; // mech OID, then the 2-byte token id
    if tok[p] != 0x6e {
        return Err(Error::new(format!(
            "Kerberos: stripped token starts with 0x{:02x}, not the AP-REQ tag 0x6e — \
             the GSS wrapper parse is wrong",
            tok[p]
        )));
    }
    Ok(&tok[p..])
}

/// Re-wrap the server's bare AP-REP as a GSS token so `init_sec_context()` —
/// which only understands its own format — can complete mutual auth with it.
pub fn wrap_gss_aprep(ap: &[u8]) -> Vec<u8> {
    const TOKID: [u8; 2] = [0x02, 0x00]; // AP-REP, RFC 1964
    let inner = 2 + OID_KRB5_MECH.len() + TOKID.len() + ap.len(); // 06 <len> OID id AP-REP
    let mut len_bytes = Vec::new();
    if inner < 0x80 {
        len_bytes.push(inner as u8);
    } else if inner <= 0xFF {
        len_bytes.push(0x81);
        len_bytes.push(inner as u8);
    } else {
        len_bytes.push(0x82);
        len_bytes.push((inner >> 8) as u8);
        len_bytes.push(inner as u8);
    }
    let mut out = Vec::with_capacity(1 + len_bytes.len() + inner);
    out.push(0x60);
    out.extend_from_slice(&len_bytes);
    out.push(0x06);
    out.push(OID_KRB5_MECH.len() as u8);
    out.extend_from_slice(&OID_KRB5_MECH);
    out.extend_from_slice(&TOKID);
    out.extend_from_slice(ap);
    out
}

#[cfg(test)]
mod tests {
    /// (#99) No bare leaf name on macOS; absolute paths first everywhere.
    #[cfg(unix)]
    #[test]
    fn gss_candidates_have_no_bare_name_on_macos() {
        let all: Vec<_> = crate::kerberos::platform::GSS_CANDIDATES.iter().map(|c| c.to_str().unwrap()).collect();
        assert!(all[0].starts_with('/'), "first candidate must be absolute: {all:?}");
        if cfg!(target_os = "macos") {
            assert!(all.iter().all(|n| n.starts_with('/')), "bare name on macOS: {all:?}");
        }
        let first_bare = all.iter().position(|n| !n.starts_with('/')).unwrap_or(all.len());
        assert!(all[first_bare..].iter().all(|n| !n.starts_with('/')),
                "absolute paths must come before sonames: {all:?}");
    }
    use super::*;

    #[test]
    fn strip_gss_wrapper_rejects_bad_tag() {
        let err = strip_gss_wrapper(&[0x30, 0x00]).unwrap_err();
        assert!(err.message().contains("expected 0x60"));
    }

    #[test]
    fn strip_gss_wrapper_roundtrips_wrap() {
        // Build a fake InitialContextToken wrapping a 3-byte "AP-REQ" and
        // confirm the stripper recovers exactly those 3 bytes.
        let fake_ap_req: [u8; 3] = [0x6e, 0x01, 0x02];
        let inner = 2 + OID_KRB5_MECH.len() + 2 + fake_ap_req.len();
        let mut tok = vec![0x60, inner as u8, 0x06, OID_KRB5_MECH.len() as u8];
        tok.extend_from_slice(&OID_KRB5_MECH);
        tok.extend_from_slice(&[0x01, 0x00]); // arbitrary token id
        tok.extend_from_slice(&fake_ap_req);
        let stripped = strip_gss_wrapper(&tok).unwrap();
        assert_eq!(stripped, &fake_ap_req);
    }

    #[test]
    fn wrap_gss_aprep_starts_with_gss_tag() {
        let wrapped = wrap_gss_aprep(&[0x6f, 0x01, 0x02]);
        assert_eq!(wrapped[0], 0x60);
        // Round-trip through the stripper should recover the original AP-REP.
        // strip_gss_wrapper asserts tag 0x6e (AP-REQ); wrap() above produced
        // an AP-REP (0x6f), so patch the last 3 bytes to exercise the same
        // envelope math without tripping that assertion.
        let mut alt = wrapped;
        let last3 = alt.len() - 3;
        alt[last3] = 0x6e;
        let stripped = strip_gss_wrapper(&alt).unwrap();
        assert_eq!(stripped, &[0x6e, 0x01, 0x02]);
    }
}
