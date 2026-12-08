//! (#257) TCP keepalive for the query socket, on by default.
//!
//! NPS sends no signal when a connection dies. An idle connection (a pool, a
//! long gap, a firewall or NAT that drops idle flows) learns of the loss at
//! the next statement, and a blocking read can wait for hours: the Linux
//! default is 7200 s of idle time before the first probe. Keepalive finds a
//! dead peer at almost no cost, with no monitor thread and no heartbeat
//! query. The defaults (idle 60 s, interval 15 s, count 4) find a dead peer
//! in about 2 minutes. A read that fails this way is a lost connection like
//! any other: the statement reports an I/O error, the driver closes the
//! connection, and a COMMIT in flight reports "commit outcome unknown".
//!
//! The crate has no dependencies, so the calls to `setsockopt` and
//! `getsockopt` are declared here. Platform support:
//! - Linux: SO_KEEPALIVE, TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT.
//! - macOS: SO_KEEPALIVE, TCP_KEEPALIVE (the idle time), TCP_KEEPINTVL,
//!   TCP_KEEPCNT.
//! - Windows 10 1709 and later: SO_KEEPALIVE, TCP_KEEPIDLE, TCP_KEEPINTVL,
//!   TCP_KEEPCNT. An older Windows rejects the three tuning options: the
//!   driver keeps SO_KEEPALIVE and returns a warning, and the OS default
//!   timers apply (2 h idle).
//! - Another Unix: SO_KEEPALIVE only, with a warning.

use std::os::raw::{c_int, c_void};

/// Largest value that Linux accepts for the idle time and the interval.
pub(crate) const MAX_SECONDS: u32 = 32767;
/// Largest value that Linux accepts for the probe count.
pub(crate) const MAX_COUNT: u32 = 127;

/// Check the three tuning values. The error names the option. It is
/// raised before any socket opens.
pub(crate) fn validate(idle: u32, interval: u32, count: u32) -> Result<(), String> {
    for (name, v, max) in [("tcp_keepalive_idle", idle, MAX_SECONDS),
                           ("tcp_keepalive_interval", interval, MAX_SECONDS),
                           ("tcp_keepalive_count", count, MAX_COUNT)] {
        if v < 1 || v > max {
            return Err(format!("{name} {v} is not valid: use 1 to {max}; no connection was opened"));
        }
    }
    Ok(())
}

#[cfg(unix)]
type RawSock = c_int;
#[cfg(windows)]
type RawSock = usize;

#[cfg(unix)]
extern "C" {
    fn setsockopt(s: c_int, level: c_int, name: c_int, val: *const c_void, len: u32) -> c_int;
    #[cfg(test)]
    fn getsockopt(s: c_int, level: c_int, name: c_int, val: *mut c_void, len: *mut u32) -> c_int;
}
#[cfg(windows)]
extern "system" {
    fn setsockopt(s: usize, level: c_int, name: c_int, val: *const c_void, len: c_int) -> c_int;
    #[cfg(test)]
    fn getsockopt(s: usize, level: c_int, name: c_int, val: *mut c_void, len: *mut c_int) -> c_int;
}

#[cfg(any(target_os = "linux", target_os = "android"))]
mod k { use super::c_int;
    pub const SOL_SOCKET: c_int = 1; pub const SO_KEEPALIVE: c_int = 9; pub const IPPROTO_TCP: c_int = 6;
    pub const IDLE: Option<c_int> = Some(4); pub const INTVL: Option<c_int> = Some(5); pub const CNT: Option<c_int> = Some(6); }
#[cfg(target_os = "macos")]
mod k { use super::c_int;
    pub const SOL_SOCKET: c_int = 0xffff; pub const SO_KEEPALIVE: c_int = 8; pub const IPPROTO_TCP: c_int = 6;
    pub const IDLE: Option<c_int> = Some(0x10); pub const INTVL: Option<c_int> = Some(0x101); pub const CNT: Option<c_int> = Some(0x102); }
#[cfg(windows)]
mod k { use super::c_int;
    pub const SOL_SOCKET: c_int = 0xffff; pub const SO_KEEPALIVE: c_int = 8; pub const IPPROTO_TCP: c_int = 6;
    pub const IDLE: Option<c_int> = Some(3); pub const INTVL: Option<c_int> = Some(17); pub const CNT: Option<c_int> = Some(16); }
#[cfg(all(unix, not(any(target_os = "linux", target_os = "android", target_os = "macos"))))]
mod k { use super::c_int;
    pub const SOL_SOCKET: c_int = 0xffff; pub const SO_KEEPALIVE: c_int = 8; pub const IPPROTO_TCP: c_int = 6;
    pub const IDLE: Option<c_int> = None; pub const INTVL: Option<c_int> = None; pub const CNT: Option<c_int> = None; }

fn set_int(s: RawSock, level: c_int, name: c_int, v: i32) -> std::io::Result<()> {
    let r = unsafe { setsockopt(s, level, name, &v as *const i32 as *const c_void, std::mem::size_of::<i32>() as _) };
    if r == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
}

/// Turn keepalive on, with the three timers. Returns one warning for each
/// setting that the platform or the kernel did not accept. A failure of
/// SO_KEEPALIVE itself is also a warning: the connection still works, but
/// the caller must see that the dead-peer detection is off.
#[cfg(any(unix, windows))]
pub(crate) fn enable(s: RawSock, idle: u32, interval: u32, count: u32) -> Vec<String> {
    let mut warnings = Vec::new();
    if let Err(e) = set_int(s, k::SOL_SOCKET, k::SO_KEEPALIVE, 1) {
        warnings.push(format!("TCP keepalive could not be turned on ({e}); a dead peer is found only by the next statement"));
        return warnings;
    }
    for (name, opt, v) in [("tcp_keepalive_idle", k::IDLE, idle), ("tcp_keepalive_interval", k::INTVL, interval),
                           ("tcp_keepalive_count", k::CNT, count)] {
        match opt {
            None => warnings.push(format!("{name} is not supported on this platform; the OS default applies")),
            Some(o) => if let Err(e) = set_int(s, k::IPPROTO_TCP, o, v as i32) {
                warnings.push(format!("{name} {v} could not be set ({e}); the OS default applies"));
            },
        }
    }
    warnings
}

#[cfg(not(any(unix, windows)))]
pub(crate) fn enable(_s: i64, _idle: u32, _interval: u32, _count: u32) -> Vec<String> {
    vec!["TCP keepalive is not supported on this platform; a dead peer is found only by the next statement".into()]
}

/// The socket options as the kernel holds them: (SO_KEEPALIVE, idle, interval, count).
#[cfg(all(test, any(unix, windows)))]
pub(crate) fn read_back(s: RawSock) -> (i32, i32, i32, i32) {
    let get = |level: c_int, name: Option<c_int>| -> i32 {
        let Some(name) = name else { return -1 };
        let mut v: i32 = -1;
        let mut len = std::mem::size_of::<i32>() as _;
        let r = unsafe { getsockopt(s, level, name, &mut v as *mut i32 as *mut c_void, &mut len) };
        assert_eq!(r, 0, "getsockopt {name}: {}", std::io::Error::last_os_error());
        v
    };
    (get(k::SOL_SOCKET, Some(k::SO_KEEPALIVE)), get(k::IPPROTO_TCP, k::IDLE),
     get(k::IPPROTO_TCP, k::INTVL), get(k::IPPROTO_TCP, k::CNT))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn values_are_checked_before_any_socket_opens() {
        assert!(validate(60, 15, 4).is_ok());
        for (i, n, c, name) in [(0, 15, 4, "tcp_keepalive_idle"), (60, 0, 4, "tcp_keepalive_interval"),
                                (60, 15, 0, "tcp_keepalive_count"), (40000, 15, 4, "tcp_keepalive_idle"),
                                (60, 15, 128, "tcp_keepalive_count")] {
            let e = validate(i, n, c).unwrap_err();
            assert!(e.contains(name) && e.contains("no connection was opened"), "{e}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn enable_sets_the_options_and_the_kernel_reports_them() {
        use std::os::fd::AsRawFd;
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let t = std::net::TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let before = read_back(t.as_raw_fd());
        assert_eq!(before.0, 0, "keepalive is off on a new socket");
        let w = enable(t.as_raw_fd(), 61, 16, 5);
        assert!(w.is_empty(), "{w:?}");
        assert_eq!(read_back(t.as_raw_fd()), (1, 61, 16, 5));
    }
}
