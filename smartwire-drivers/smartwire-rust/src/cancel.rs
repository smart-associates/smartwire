//! (#188) Query timeout and cancel: cancel and drain first, close last.
//!
//! Measured on the NPS 7.2 lab appliance: when a client closes its socket
//! while a query runs, the backend aborts (SIGABRT) and the WHOLE SYSTEM
//! restarts for about 5 minutes. So on a timeout or a cancel the driver
//! never closes the socket first. It does these steps in this order:
//!
//! 1. It sends the 16-byte CancelRequest (int32 16, int32 80877102, pid, key
//!    from BackendKeyData 'K') in plaintext on a NEW socket, then reads that
//!    socket to EOF: the server closes it after it applied the cancel. Dial,
//!    write and read share one 5 s deadline. Waiting for EOF keeps a late
//!    cancel from hitting the caller's NEXT statement.
//! 2. It reads the query channel on to ReadyForQuery 'Z' with ONE absolute
//!    deadline (10 s) for the whole drain. Each read gets the time left.
//!    A cancel can be LOST (it reached the backend before the query
//!    started, or the server ignored it). So when 'Z' has not come at half
//!    the drain deadline, the driver sends the CancelRequest once more.
//! 3. Only when the drain does not reach 'Z' by the full deadline does the
//!    read fail, and the connection then closes (the caller sees the error).
//!
//! The cancel dials the connected peer address of the query socket, never
//! a new DNS lookup: a lookup has no time limit, and round-robin DNS can
//! give another server.
//!
//! A close or drop cannot happen while a query runs: a call holds
//! `&mut Connection`, so the borrow checker refuses a drop until the call
//! returned. (#1014) `Connection` is `Send`, so a pool can move it between
//! threads between two calls, but not `Sync` (a test enforces both). So no
//! close can cut a running query; the only close under a query is the
//! drain deadline of step 3.
//!
//! The deadlines work through read slices of at most 250 ms. A slice that
//! ends gave NO bytes, so the wrapper retries it and the stream position is
//! never lost, also in the middle of a message. How a slice ends depends on
//! the platform (see [`Timed`]):
//!
//! - Unix: `SO_RCVTIMEO` on the socket. A recv that times out returns
//!   EAGAIN and takes no byte (POSIX). Under TLS, SSL_read reports
//!   WANT_READ (see tls.rs).
//! - Windows: the driver never sets `SO_RCVTIMEO` on the query socket and
//!   never lets a recv time out. After such a timeout Windows leaves the
//!   socket state indeterminate, with a potential for data loss (Microsoft,
//!   setsockopt). The read waits for readability with `WSAPoll` for the
//!   slice, and calls recv only when a byte, EOF or an error is there.
//!
//! The crate is synchronous: a running call blocks its thread and cannot be
//! dropped half-way like a future. Cancel from another thread with a
//! [`CancelHandle`]; the blocked call then gets the server error, after the
//! normal drain to 'Z'.

use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use crate::conn::{Error, Result};

/// Dial, write and read-to-EOF of one cancel request share this deadline.
pub(crate) const CANCEL_DEADLINE: Duration = Duration::from_secs(5);
/// One absolute deadline for the whole drain to 'Z' after a cancel.
pub(crate) const DRAIN_DEADLINE: Duration = Duration::from_secs(10);
/// (#816) The default no-data limit of the drain after an early end of a
/// stream (owner decision 2026-12-09: a connection option, default 60 s).
pub const DEFAULT_DRAIN_TIMEOUT: Duration = Duration::from_secs(60);
/// (#1070, 9.10.1) The probe wait: no byte within it means that the
/// reader waits on the server, so a cancel cannot cross the answer.
pub(crate) const PROBE: Duration = Duration::from_millis(5);
/// (#1070, 9.10.1) A held cancel goes out after this much read data, this
/// much reading time, or this much wall-clock time with no 'Z'.
const HOLD_BYTES: u64 = 8 << 20;
const HOLD_READ: Duration = Duration::from_secs(1);
pub(crate) const HOLD_MAX: Duration = Duration::from_secs(30);
/// (#1070) After a cancel that crossed a complete answer in a transaction,
/// the wait for the late 'E' and its 'Z'.
pub(crate) const LATE_WAIT: Duration = Duration::from_millis(500);
/// The longest single blocking read while a deadline runs.
const SLICE: Duration = Duration::from_millis(250);
/// The PostgreSQL CancelRequest code, which NPS uses too.
const CANCEL_REQUEST_CODE: i32 = 80877102;

/// Where and how to cancel the running query of one connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CancelTarget {
    /// The address of the query channel (same host and port).
    pub addr: SocketAddr,
    /// BackendKeyData: process id.
    pub pid: i32,
    /// BackendKeyData: secret key.
    pub key: i32,
}

fn left(end: Instant) -> Duration {
    end.saturating_duration_since(Instant::now()).max(Duration::from_millis(1))
}

/// Send one CancelRequest and wait until the server closes the socket.
/// The dial, the write and the read to EOF share ONE deadline: `end` is
/// fixed before the dial, and each later step gets only the time left.
pub(crate) fn send_cancel(t: &CancelTarget, deadline: Duration) -> std::io::Result<()> {
    let end = Instant::now() + deadline;
    let mut s = TcpStream::connect_timeout(&t.addr, deadline)?;
    s.set_write_timeout(Some(left(end)))?;
    let mut msg = Vec::with_capacity(16);
    for v in [16i32, CANCEL_REQUEST_CODE, t.pid, t.key] { msg.extend_from_slice(&v.to_be_bytes()); }
    s.write_all(&msg)?;
    let mut b = [0u8; 64];
    loop {
        if Instant::now() >= end {
            return Err(std::io::Error::new(ErrorKind::TimedOut,
                "the server did not close the cancel connection within the deadline"));
        }
        // Windows: wait for readability, never a recv timeout (see SharedTcp).
        // The data of this socket does not matter, but no recv is cut off.
        #[cfg(windows)]
        if !sock_ready(&s, left(end))? { continue; }
        #[cfg(not(windows))]
        s.set_read_timeout(Some(left(end)))?;
        match s.read(&mut b) {
            Ok(0) => return Ok(()),
            Ok(_) => {}
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut | ErrorKind::Interrupted) => {}
            // A reset is the server closing the socket too.
            Err(e) if e.kind() == ErrorKind::ConnectionReset => return Ok(()),
            Err(e) => return Err(e),
        }
    }
}

#[derive(Debug, Default)]
struct RunInner {
    /// The number of the running statement call; 0 when idle.
    running: u64,
    /// The last number given out.
    last: u64,
    /// CancelHandle requests now in flight (sent, EOF not yet read).
    inflight: u32,
    /// The call number that the last CancelHandle request was for.
    hit: u64,
    /// (#1070, contract 9.10.1) The call whose cancel request is held: the
    /// complete answer may already be in the client's buffers. 0 when none.
    held: u64,
    /// (#1070) The held request is the query timeout of the call, not a
    /// `CancelHandle::cancel`.
    held_timeout: bool,
    /// The call for which a cancel request already went out (any source).
    sent: u64,
    /// (#1070) The call whose held timeout cancel was really sent.
    hit_timeout: u64,
    /// (#1070) The reader waits on the server since this instant: it is in
    /// a socket read that has not returned yet.
    reader_wait: Option<Instant>,
    /// (#1070) An external-table load sends its file now.
    load_sending: bool,
}

/// (#199 review) Which statement call runs, shared by a connection and its
/// [`CancelHandle`]s. A handle sends only while a call runs, and the end of
/// each call waits for the requests in flight. So a cancel cannot reach the
/// server after the call ended and stop the NEXT statement.
#[derive(Debug, Default)]
pub(crate) struct RunState {
    m: Mutex<RunInner>,
    cv: Condvar,
}

impl RunState {
    fn lock(&self) -> std::sync::MutexGuard<'_, RunInner> {
        // A panic in another thread cannot leave RunInner half-written.
        self.m.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Start a statement call; returns its number.
    pub(crate) fn begin(&self) -> u64 {
        let mut g = self.lock();
        g.last += 1;
        g.running = g.last;
        g.last
    }

    /// (#1014, #1025 class) The answer of the running call is complete:
    /// the driver read its ReadyForQuery 'Z'. From here no new
    /// [`CancelHandle`] request may start. A cancel that reaches the
    /// server now finds an idle session, and NPS then aborts an open
    /// transaction and sends an error after the 'Z' (measured on NPS 11.2
    /// in #1025). A request already in flight is waited for by `end`.
    pub(crate) fn answer_complete(&self) {
        {
            let mut g = self.lock();
            g.running = 0;
            // (#1070, 9.10.1 step 3) A held cancel is void at 'Z'.
            g.held = 0;
        }
        self.cv.notify_all();
        #[cfg(test)]
        test_hook::fire();
    }

    /// (#1070) The reader starts (true) or ends (false) a socket read. A
    /// read that is retried after a timeout slice keeps its start.
    pub(crate) fn reader_waiting(&self, on: bool) {
        let mut g = self.lock();
        if !on { g.reader_wait = None; } else if g.reader_wait.is_none() { g.reader_wait = Some(Instant::now()); }
    }
    /// (#1070) An external-table load starts or ends the send of its file.
    pub(crate) fn set_load_sending(&self, on: bool) { self.lock().load_sending = on; }
    pub(crate) fn load_sending(&self) -> bool { self.lock().load_sending }
    /// (#1070) A timer cancel of the running call went out.
    pub(crate) fn mark_sent(&self) { let mut g = self.lock(); g.sent = g.running; }
    /// (#1070) A cancel of the running call already went out.
    pub(crate) fn sent_this_call(&self) -> bool { let g = self.lock(); g.running != 0 && g.sent == g.running }
    /// (#1070) The id of the running call when its cancel is held, else 0.
    pub(crate) fn held_call(&self) -> u64 { let g = self.lock(); if g.held != 0 && g.held == g.running { g.held } else { 0 } }
    /// (#1070) Take the held cancel of call `id` for a send: only one send
    /// runs. False when it is gone (void at 'Z', or another sender took it).
    /// `Some(true)` when the held request is the query timeout.
    fn take_held(&self, id: u64) -> Option<bool> {
        let mut g = self.lock();
        if g.held != id || g.running != id { return None; }
        g.held = 0;
        g.inflight += 1;
        Some(g.held_timeout)
    }
    /// The end of one send (see `CancelHandle::cancel`). `timeout`: the
    /// request was the held query timeout.
    fn finish_send(&self, id: u64, ok: bool, timeout: bool) {
        {
            let mut g = self.lock();
            g.inflight -= 1;
            // Only a request that was really sent counts.
            if ok {
                g.sent = id;
                if timeout { g.hit_timeout = id; } else { g.hit = id; }
            }
        }
        self.cv.notify_all();
    }
    /// (#1070) The query timeout of the running call is held. Gives the
    /// call id when this starts a new hold (the caller starts its watch).
    fn hold_for_timeout(&self) -> Option<u64> {
        let mut g = self.lock();
        if g.running == 0 || g.held == g.running { return None; }
        g.held = g.running;
        g.held_timeout = true;
        Some(g.running)
    }
    /// (#1070, 9.10.1 rule 5) The reader sends the timeout cancel itself
    /// now: the held request is void, and a send in flight is waited for
    /// (at most 5 s). True when a cancel of this call already went out, so
    /// the reader sends no second one at this moment.
    fn claim_send(&self) -> bool {
        let mut g = self.lock();
        if g.running != 0 && g.held == g.running { g.held = 0; }
        let (g, _) = self.cv.wait_timeout_while(g, CANCEL_DEADLINE, |g| g.inflight > 0)
            .unwrap_or_else(|p| p.into_inner());
        let sent = g.running != 0 && g.sent == g.running;
        drop(g);
        self.cv.notify_all();
        sent
    }

    /// End call `id`: no new request can start, then wait (at most 5 s) for
    /// the requests in flight to finish their EOF read. Returns whether a
    /// CancelHandle request hit this call, and (#1070) whether the held
    /// timeout cancel of this call was sent by the watch.
    pub(crate) fn end(&self, id: u64) -> (bool, bool) {
        let mut g = self.lock();
        g.running = 0;
        g.held = 0;
        g.reader_wait = None;
        g.load_sending = false;
        let (g, w) = self.cv.wait_timeout_while(g, CANCEL_DEADLINE, |g| g.inflight > 0)
            .unwrap_or_else(|p| p.into_inner());
        if w.timed_out() {
            eprintln!("WARNING: smartwire: a cancel request was still in flight {CANCEL_DEADLINE:?} \
                       after the statement ended; it can stop the next statement");
        }
        (g.hit == id, g.hit_timeout == id)
    }
}

/// Cancels the running query of a [`crate::Connection`] from any thread.
///
/// [`CancelHandle::cancel`] sends the CancelRequest on a new socket and
/// returns when the server confirmed it (closed that socket), within 5 s.
/// The blocked call then fails with the server error ("Query was
/// cancelled." or "Current transaction block is aborted. ..."), after the
/// driver read its answer to the end. The connection stays usable.
///
/// When no statement runs, `cancel` sends nothing and returns `Ok(false)`.
/// The end of each call waits for a request in flight, so a cancel never
/// stops the next statement.
#[derive(Debug, Clone)]
pub struct CancelHandle {
    pub(crate) target: CancelTarget,
    pub(crate) run: Arc<RunState>,
}

impl CancelHandle {
    /// Cancel the running statement. Returns `Ok(false)` when no statement
    /// runs (nothing is sent), else `Ok(true)`.
    ///
    /// (#1070, contract 9.10.1) A cancel that reaches NPS after the
    /// complete answer, while the session is idle in a transaction, aborts
    /// that transaction. So the request goes out at once only when the
    /// reader waits on the server (a socket read that has run 5 ms), when
    /// a load sends its file, or when a cancel of this statement already
    /// went out; then `cancel` waits (at most 5 s) for the server to
    /// confirm it. Otherwise the answer may be complete in the client's
    /// buffers: the request is HELD and `cancel` returns. The reader sends
    /// a held request when a 5 ms probe finds no byte, after 8 MiB or 1 s
    /// of reading, or a timer after 30 s; at 'Z' the held request is void
    /// and nothing is sent. A held request that fails is a WARNING.
    pub fn cancel(&self) -> Result<bool> {
        let start = Instant::now();
        let id = loop {
            {
                let mut g = self.run.lock();
                if g.running == 0 { return Ok(false); }
                let id = g.running;
                let blocked = g.reader_wait.is_some_and(|t| t.elapsed() >= PROBE);
                if blocked || g.load_sending || g.sent == id {
                    g.held = 0;
                    g.inflight += 1;
                    break id;
                }
                if start.elapsed() >= PROBE {
                    if g.held != id {
                        g.held = id;
                        g.held_timeout = false;
                        drop(g);
                        self.hold_timer(id);
                    }
                    return Ok(true);
                }
            }
            std::thread::sleep(Duration::from_millis(1));
        };
        let r = send_cancel(&self.target, CANCEL_DEADLINE);
        self.run.finish_send(id, r.is_ok(), false);
        r.map(|_| true)
            .map_err(|e| Error::new(format!("cancel request to {} failed: {e}", self.target.addr)))
    }

    /// (#1070, 9.10.1 step 2) The watch of a held request. It sends the
    /// request when the reader has waited 5 ms in one socket read (no answer
    /// byte was there), when a load sends its file, or after 30 s. The 30 s
    /// bound also holds when the caller stopped reading (a paused row
    /// iterator): the reader cannot send then. The watch ends at once when
    /// the request is void ('Z') or taken by the reader.
    pub(crate) fn hold_timer(&self, id: u64) {
        let h = self.clone();
        let end = Instant::now() + hold_max();
        let spawned = std::thread::Builder::new().name("smartwire-held-cancel".into()).spawn(move || {
            let mut g = h.run.lock();
            loop {
                if g.held != id || g.running != id { return; }
                let blocked = g.reader_wait.is_some_and(|t| t.elapsed() >= PROBE);
                let now = Instant::now();
                if blocked || g.load_sending || now >= end { break; }
                g = h.run.cv.wait_timeout(g, PROBE.min(end - now)).unwrap_or_else(|p| p.into_inner()).0;
            }
            drop(g);
            h.send_held(id);
        });
        // No thread: the request must not stay held for ever. Send it now.
        if spawned.is_err() { self.send_held(id); }
    }

    /// Send the held request of call `id`, if it is still held.
    pub(crate) fn send_held(&self, id: u64) {
        let Some(timeout) = self.run.take_held(id) else { return; };
        let r = send_cancel(&self.target, CANCEL_DEADLINE);
        if let Err(e) = &r {
            eprintln!("WARNING: smartwire: the held cancel request to {} failed: {e}; the statement runs on", self.target.addr);
        }
        self.run.finish_send(id, r.is_ok(), timeout);
    }
}

/// The longest single read wait; the stress test makes it short, so that
/// many bursts fall near a slice boundary in a short run.
fn slice() -> Duration {
    #[cfg(test)]
    { if let Some(d) = test_hook::SLICE.with(|h| h.get()) { return d; } }
    SLICE
}

/// (#1070) The wall-clock bound of a held cancel; a test makes it short.
fn hold_max() -> Duration {
    #[cfg(test)]
    { if let Some(d) = test_hook::HOLD_MAX.with(|h| h.get()) { return d; } }
    HOLD_MAX
}

/// Sets the receive timeout of the query socket (a clone of it).
pub(crate) trait SockCtl: Send {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()>;
    /// (#1014) The pool health check of an idle session: `Ok(true)` when
    /// the socket has nothing to read (the session waits for a statement).
    /// EOF or any byte (the server ended the session or sent an error)
    /// gives `Ok(false)`. The check never blocks.
    fn idle_ok(&self) -> std::io::Result<bool> { self.ready(Duration::ZERO).map(|r| !r) }
    /// (#1070) True when the socket has a byte (or EOF) to read within
    /// `wait`. It never reads a byte and never changes the read timeout.
    fn ready(&self, wait: Duration) -> std::io::Result<bool>;
}

/// (#1070) poll(2) on one socket for input.
#[cfg(unix)]
fn poll_in(fd: std::os::raw::c_int, wait: Duration) -> std::io::Result<bool> {
    #[repr(C)]
    struct PollFd { fd: std::os::raw::c_int, events: i16, revents: i16 }
    #[cfg(target_os = "linux")]
    type Nfds = std::os::raw::c_ulong;
    #[cfg(not(target_os = "linux"))]
    type Nfds = std::os::raw::c_uint;
    extern "C" { fn poll(fds: *mut PollFd, nfds: Nfds, timeout: std::os::raw::c_int) -> std::os::raw::c_int; }
    const POLLIN: i16 = 1;
    let mut p = PollFd { fd, events: POLLIN, revents: 0 };
    let ms = wait.as_millis().min(i32::MAX as u128) as std::os::raw::c_int;
    loop {
        // SAFETY: one valid pollfd on the stack; poll writes only revents.
        let n = unsafe { poll(&mut p, 1, ms) };
        if n >= 0 { return Ok(n > 0); }
        let e = std::io::Error::last_os_error();
        if e.kind() != ErrorKind::Interrupted { return Err(e); }
    }
}

/// (review of PR #1127, S1) WSAPoll on one socket for input. True when a
/// byte, EOF or an error waits within `wait`. It never reads a byte and
/// never sets a socket option.
#[cfg(windows)]
fn wsa_poll_in(sock: usize, wait: Duration) -> std::io::Result<bool> {
    #[repr(C)]
    struct WsaPollFd { fd: usize, events: i16, revents: i16 }
    #[link(name = "ws2_32")]
    extern "system" { fn WSAPoll(fds: *mut WsaPollFd, nfds: u32, timeout: i32) -> i32; }
    // POLLRDNORM: normal data, and also EOF or a reset (POLLHUP, POLLERR
    // come in revents without a request).
    const POLLRDNORM: i16 = 0x0100;
    // Round up: a wait under 1 ms must wait, never spin with 0 ms.
    let ms = wait.as_nanos().div_ceil(1_000_000).min(i32::MAX as u128) as i32;
    let mut p = WsaPollFd { fd: sock, events: POLLRDNORM, revents: 0 };
    // SAFETY: one valid WSAPOLLFD on the stack; WSAPoll writes only revents.
    let n = unsafe { WSAPoll(&mut p, 1, ms) };
    if n < 0 { return Err(std::io::Error::last_os_error()); }
    Ok(n > 0)
}

/// True when the socket has a byte, EOF or an error to read within `wait`.
#[cfg(windows)]
fn sock_ready(s: &TcpStream, wait: Duration) -> std::io::Result<bool> {
    wsa_poll_in(std::os::windows::io::AsRawSocket::as_raw_socket(s) as usize, wait)
}
#[cfg(all(unix, test))]
fn sock_ready(s: &TcpStream, wait: Duration) -> std::io::Result<bool> {
    poll_in(std::os::unix::io::AsRawFd::as_raw_fd(s), wait)
}

/// Run one non-blocking look at the socket, then restore blocking mode.
#[cfg(not(any(unix, windows)))]
fn idle_look(set_nb: impl Fn(bool) -> std::io::Result<()>, look: impl Fn(&mut [u8]) -> std::io::Result<usize>)
    -> std::io::Result<bool> {
    set_nb(true)?;
    let mut b = [0u8; 1];
    let r = look(&mut b);
    set_nb(false)?;
    match r {
        Ok(_) => Ok(false),   // EOF (0) or a byte the session did not ask for
        Err(e) if e.kind() == ErrorKind::WouldBlock => Ok(true),
        Err(e) => Err(e),
    }
}

/// A plain `TcpStream` control sets `SO_RCVTIMEO`. Not on Windows: there
/// the control is [`SharedTcp`], so this impl does not exist and a Windows
/// build cannot use a socket timeout for a slice by mistake.
#[cfg(not(windows))]
impl SockCtl for TcpStream {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()> { TcpStream::set_read_timeout(self, d) }
    #[cfg(unix)]
    fn ready(&self, wait: Duration) -> std::io::Result<bool> {
        poll_in(std::os::unix::io::AsRawFd::as_raw_fd(self), wait)
    }
    /// Other platforms: a peek with a short read timeout, then the old timeout.
    #[cfg(not(unix))]
    fn ready(&self, wait: Duration) -> std::io::Result<bool> {
        if wait.is_zero() { return idle_look(|nb| self.set_nonblocking(nb), |b| self.peek(b)).map(|ok| !ok); }
        let old = self.read_timeout()?;
        self.set_read_timeout(Some(wait))?;
        let mut b = [0u8; 1];
        let r = self.peek(&mut b);
        self.set_read_timeout(old)?;
        match r {
            Ok(_) => Ok(true),
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => Ok(false),
            Err(e) => Err(e),
        }
    }
}
/// Windows: the query socket and its timeout control are ONE handle.
/// `TcpStream::try_clone` on Windows duplicates the socket handle
/// (WSADuplicateSocket), and a receive timeout that is set on the duplicate
/// does not reach reads on the original handle (measured on Windows 11: the
/// read ran to the end of the server's silence). So a clone cannot enforce
/// the query timeout, the cancel drain or the handshake error deadline there.
/// Both the reader and the control hold the same `Arc` instead. The reads
/// and the wait calls come from the one thread of the call.
///
/// (review of PR #1127, S1) No recv on this socket is ever cut off by a
/// timeout. Microsoft documents for `SO_RCVTIMEO`: after a timeout "the
/// socket state is indeterminate, and should not be used; TCP sockets in
/// this state have a potential for data loss". So the control never sets
/// `SO_RCVTIMEO`: it stores the wait of the next read. The read waits for
/// readability (`WSAPoll`) for at most that wait. When the wait ends with no
/// input, the read returns `TimedOut` and calls no recv. Else it calls recv,
/// which returns at once (a byte, EOF or an error is there).
///
/// The Unix test build has this type too, over poll(2), so the Linux tests
/// run the same design. The Unix product keeps the `try_clone` control:
/// a Unix recv that times out takes no byte (POSIX), so it has no such risk.
#[cfg(any(windows, all(unix, test)))]
pub(crate) struct SharedTcp(Arc<SharedInner>);

#[cfg(any(windows, all(unix, test)))]
struct SharedInner {
    tcp: TcpStream,
    /// The wait of each read; `None`: block until input (no wait limit).
    wait: Mutex<Option<Duration>>,
}

#[cfg(any(windows, all(unix, test)))]
impl SharedTcp {
    /// The reader and the control of one socket.
    pub(crate) fn pair(tcp: TcpStream) -> (SharedTcp, SharedTcp) {
        let a = Arc::new(SharedInner { tcp, wait: Mutex::new(None) });
        (SharedTcp(a.clone()), SharedTcp(a))
    }
    /// Another control of the same handle (not a duplicate handle).
    #[cfg_attr(unix, allow(dead_code))]
    pub(crate) fn try_clone(&self) -> std::io::Result<SharedTcp> { Ok(SharedTcp(self.0.clone())) }
    fn wait(&self) -> Option<Duration> { *self.0.wait.lock().unwrap_or_else(|p| p.into_inner()) }
    /// The socket itself, for a test that reads its options.
    #[cfg(test)]
    pub(crate) fn socket(&self) -> &TcpStream { &self.0.tcp }
}
#[cfg(any(windows, all(unix, test)))]
impl Read for SharedTcp {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if let Some(w) = self.wait() {
            // No input within the wait: end the slice here, before any recv.
            if !sock_ready(&self.0.tcp, w)? {
                return Err(std::io::Error::new(ErrorKind::TimedOut, "no input within the read wait"));
            }
        }
        (&self.0.tcp).read(buf)
    }
}
#[cfg(any(windows, all(unix, test)))]
impl Write for SharedTcp {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> { (&self.0.tcp).write(buf) }
    fn flush(&mut self) -> std::io::Result<()> { (&self.0.tcp).flush() }
}
#[cfg(any(windows, all(unix, test)))]
impl SockCtl for SharedTcp {
    /// Stores the wait of the next reads. It never sets `SO_RCVTIMEO`.
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()> {
        // The same contract as TcpStream::set_read_timeout: zero is refused.
        if d == Some(Duration::ZERO) {
            return Err(std::io::Error::new(ErrorKind::InvalidInput, "a read wait of zero"));
        }
        *self.0.wait.lock().unwrap_or_else(|p| p.into_inner()) = d;
        Ok(())
    }
    fn ready(&self, wait: Duration) -> std::io::Result<bool> { sock_ready(&self.0.tcp, wait) }
}

#[cfg(unix)]
impl SockCtl for std::os::unix::net::UnixStream {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()> {
        std::os::unix::net::UnixStream::set_read_timeout(self, d)
    }
    fn ready(&self, wait: Duration) -> std::io::Result<bool> {
        poll_in(std::os::unix::io::AsRawFd::as_raw_fd(self), wait)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Phase {
    /// No deadline: reads block as long as the server needs.
    Off,
    /// The query timeout runs until this instant; then the driver cancels.
    Query(Instant),
    /// After the cancel: the drain must reach 'Z' before this instant.
    Drain(Instant),
}

/// The deadline state of one connection, shared by the connection (which
/// starts and ends each call) and the [`Timed`] stream (which reads).
pub(crate) struct TimerState {
    pub(crate) phase: Phase,
    target: Option<CancelTarget>,
    ctl: Option<Box<dyn SockCtl>>,
    /// The receive timeout now set on the socket.
    cur: Option<Duration>,
    /// The deadline of the drain after a cancel (10 s; shorter in tests).
    pub(crate) drain: Duration,
    /// The running call reached its timeout and sent a cancel request.
    pub(crate) timed_out: bool,
    /// The cancel request failed (the drain still ran).
    pub(crate) cancel_error: Option<String>,
    /// A cancel request of this call was really sent (the server closed
    /// the cancel socket). Only such a cancel counts.
    pub(crate) cancel_sent: bool,
    /// Half of the drain: send the cancel once more when 'Z' has not come.
    resend_at: Option<Instant>,
    /// (#199 review) The end of the drain of the last call, when it had one.
    pub(crate) drain_end: Option<Instant>,
    /// The next call must end by this instant, its cancel and drain
    /// included (the ROLLBACK after a cancel). Taken by `start`.
    pub(crate) next_cap: Option<Instant>,
    /// The cap of the running call.
    cap: Option<Instant>,
    /// (#292) The drain is the answer to a failed local load, not to a
    /// cancel. At the full deadline the guard cancels once more, then fails.
    load_guard: bool,
    /// (#816) The no-data limit of the drain after an early end of a stream.
    pub(crate) drain_idle: Duration,
    /// (#816) While such a drain runs: the read fails at this instant. The
    /// driver moves it forward at each message from the server.
    idle_end: Option<Instant>,
    /// (#822) The caller holds control (a row iterator gave it a row): the
    /// deadlines stand still from this instant until `resume`.
    paused_at: Option<Instant>,
    /// (#1070) The run state of the connection: held handle cancels, the
    /// cancel already sent, the reader state.
    pub(crate) run: Option<Arc<RunState>>,
    /// (#1070) The bytes that the TLS layer has received and not given out
    /// yet (OpenSSL SSL_pending); `None` without TLS.
    pub(crate) pending: Option<Box<dyn Fn() -> usize + Send>>,
    /// (#1070) The bytes read by this connection, for the 8 MiB bound.
    pub(crate) bytes: u64,
    /// (#1070) A cancel of the running call is held (9.10.1 step 2).
    hold: Option<Hold>,
}

/// (#1070) A held cancel: since when, the bytes read then, and the time
/// spent in reads since then.
#[derive(Debug, Clone, Copy)]
struct Hold { since: Instant, bytes0: u64, read: Duration }

impl TimerState {
    pub(crate) fn new(target: Option<CancelTarget>, ctl: Option<Box<dyn SockCtl>>) -> TimerState {
        TimerState { phase: Phase::Off, target, ctl, cur: None, drain: DRAIN_DEADLINE,
                     timed_out: false, cancel_error: None, cancel_sent: false, resend_at: None,
                     drain_end: None, next_cap: None, cap: None, load_guard: false,
                     drain_idle: DEFAULT_DRAIN_TIMEOUT, idle_end: None, paused_at: None,
                     run: None, pending: None, bytes: 0, hold: None }
    }

    fn set_timeout(&mut self, d: Option<Duration>) {
        if self.cur == d { return; }
        if let Some(ctl) = &self.ctl {
            // A failure leaves the old timeout: the deadline check before
            // every read still holds, so this is not fatal.
            if ctl.set_read_timeout(d).is_ok() { self.cur = d; }
        }
    }

    /// (#1070) True when a byte waits within `wait`: in the TLS layer or
    /// on the socket. False without a socket handle or on an error.
    pub(crate) fn input_ready(&self, wait: Duration) -> bool {
        if self.pending.as_ref().is_some_and(|p| p() > 0) { return true; }
        self.ctl.as_ref().is_some_and(|c| matches!(c.ready(wait), Ok(true)))
    }

    /// (#1014) See [`SockCtl::idle_ok`]. `None` when there is no socket handle.
    /// (#1143) Bytes in the TLS layer or the read buffer are input that the
    /// socket probe cannot see: the session is not idle.
    pub(crate) fn idle_ok(&self) -> Option<std::io::Result<bool>> {
        if self.pending.as_ref().is_some_and(|p| p() > 0) { return self.ctl.as_ref().map(|_| Ok(false)); }
        self.ctl.as_ref().map(|c| c.idle_ok())
    }

    /// (#1014) The next call (a ROLLBACK at a pool checkin) must end within
    /// the drain deadline, its cancel and drain included.
    pub(crate) fn cap_next_call(&mut self) { self.next_cap = Some(Instant::now() + self.drain); }

    /// Start a call: a query timeout, or none. With a `next_cap`, the call
    /// ignores the timeout: it cancels at half of the time left, and the
    /// cancel and the drain also end by the cap.
    pub(crate) fn start(&mut self, timeout: Option<Duration>) {
        self.timed_out = false;
        self.cancel_error = None;
        self.cancel_sent = false;
        self.resend_at = None;
        self.drain_end = None;
        self.load_guard = false;
        self.paused_at = None;
        self.hold = None;
        self.cap = self.next_cap.take();
        let now = Instant::now();
        self.phase = match (self.cap, timeout) {
            (Some(cap), _) => Phase::Query(now + cap.saturating_duration_since(now) / 2),
            (None, Some(t)) => Phase::Query(now + t),
            (None, None) => Phase::Off,
        };
        if self.phase == Phase::Off { self.set_timeout(None); }
    }

    /// End a call: no deadline, blocking reads. Returns whether the call
    /// timed out, whether a cancel request was really sent, and the cancel
    /// error when no request was sent.
    pub(crate) fn finish(&mut self) -> (bool, bool, Option<String>) {
        self.paused_at = None;
        self.hold = None;
        self.phase = Phase::Off;
        self.idle_end = None;
        self.load_guard = false;
        self.resend_at = None;
        self.set_timeout(None);
        (std::mem::take(&mut self.timed_out), std::mem::take(&mut self.cancel_sent), self.cancel_error.take())
    }

    /// (#292) The client sent the EXTAB_ERROR frame of a failed load. The
    /// server must now answer on to 'Z'. Start the drain deadline at once:
    /// the driver cancels at half of it and at the full time (a cancel alone
    /// does not end every wait, measured), then the read fails and the
    /// connection closes. The cancel acts on this statement only, and the
    /// guard stops with the call (`finish`).
    pub(crate) fn guard_failed_load(&mut self) {
        let now = Instant::now();
        let mut end = now + self.drain;
        if let Some(cap) = self.cap { end = end.min(cap); }
        self.phase = Phase::Drain(end);
        self.drain_end = Some(end);
        self.resend_at = Some(now + end.saturating_duration_since(now) / 2);
        self.load_guard = true;
    }

    /// (#816) The caller ended the stream early, and the driver reads the
    /// next message of the rest. The no-data limit starts again here, so a
    /// slow server that still sends does not fail. This sends NO cancel:
    /// a cancel is only for an explicit cancel and for the query timeout.
    pub(crate) fn idle_restart(&mut self) {
        self.idle_end = Some(Instant::now() + self.drain_idle);
    }

    /// Before each read: fire the cancel when the query deadline passed,
    /// fail when the drain deadline passed, and set the read slice.
    /// (#1070, contract 9.10.1) True when a cancel must go out now; false
    /// while the complete answer may sit in the client's buffers (hold it).
    fn must_send_now(&mut self, now: Instant) -> bool {
        if self.cancel_sent { return true; }
        if let Some(run) = &self.run {
            if run.sent_this_call() || run.load_sending() { return true; }
        }
        let Some(ctl) = &self.ctl else { return true; };   // no read deadline possible
        let h = *self.hold.get_or_insert(Hold { since: now, bytes0: self.bytes, read: Duration::ZERO });
        if self.bytes.saturating_sub(h.bytes0) >= HOLD_BYTES || h.read >= HOLD_READ
            || now.saturating_duration_since(h.since) >= hold_max() { return true; }
        if self.pending.as_ref().is_some_and(|p| p() > 0) { return false; }
        // A probe that finds no byte within 5 ms: the reader waits on the
        // server, so the answer is not complete. An error sends too.
        !matches!(ctl.ready(PROBE), Ok(true))
    }

    /// (#1070) A held CancelHandle request of the running call goes out now
    /// when 9.10.1 says so (`force`: a drain that must end before its 'Z').
    fn send_held_handle(&mut self, now: Instant, force: bool) {
        let Some(run) = self.run.clone() else { return; };
        let id = run.held_call();
        if id == 0 { return; }
        if !force && !self.must_send_now(now) { return; }
        if let Some(target) = self.target {
            CancelHandle { target, run }.send_held(id);
        }
    }

    fn before_read(&mut self) -> std::io::Result<()> {
        let now = Instant::now();
        self.send_held_handle(now, false);
        // (#816) The drain after an early end got no data within the limit.
        // The read fails, and the call closes the connection (the stream is
        // not at 'Z'). No cancel goes out here.
        if let Some(idle) = self.idle_end {
            if now >= idle {
                self.send_held_handle(now, true);   // 9.10 step 4
                return Err(std::io::Error::new(ErrorKind::TimedOut, format!(
                    "the server sent no data for {:?} (drain_timeout) while the driver read the rest \
                     of the answer after an early end of the stream, so the driver closed the \
                     connection; the server may still run the statement, and it rolls back an open \
                     transaction", self.drain_idle)));
            }
        }
        // (#1070) A timeout that fired while the answer may be complete in
        // the client's buffers: hold the cancel and read on (9.10.1).
        if matches!(self.phase, Phase::Query(end) if now >= end) && !self.must_send_now(now) {
            // The watch gives the 30 s bound when the caller stops reading.
            if let (Some(run), Some(target)) = (self.run.clone(), self.target) {
                if let Some(id) = run.hold_for_timeout() { CancelHandle { target, run }.hold_timer(id); }
            }
            self.set_timeout(Some(slice()));
            return Ok(());
        }
        let end = match self.phase {
            Phase::Off => match self.idle_end {
                None => { self.set_timeout(None); return Ok(()); }
                Some(idle) => idle,
            },
            Phase::Query(end) if now >= end => {
                let budget = match self.cap {
                    Some(cap) => CANCEL_DEADLINE.min(left(cap)),
                    None => CANCEL_DEADLINE,
                };
                self.timed_out = true;
                // (#1070) Only one send runs for a statement: when the
                // watch already sent the held timeout cancel, send no other.
                if self.run.as_ref().is_some_and(|r| r.claim_send()) {
                    self.cancel_sent = true;
                    self.cancel_error = None;
                } else {
                    self.send_one(budget);
                }
                let start = Instant::now();
                let mut end = start + self.drain;
                if let Some(cap) = self.cap { end = end.min(cap); }
                self.phase = Phase::Drain(end);
                self.drain_end = Some(end);
                self.resend_at = Some(start + end.saturating_duration_since(start) / 2);
                end
            }
            Phase::Drain(end) if now >= end => {
                self.send_held_handle(now, true);   // 9.10 step 4
                if std::mem::take(&mut self.load_guard) {
                    // (#292) The last cancel before the close.
                    self.send_one(CANCEL_DEADLINE);
                    return Err(std::io::Error::new(ErrorKind::TimedOut, format!(
                        "the server did not answer the failed load within {:?} (cancel sent: {})",
                        self.drain, self.cancel_sent)));
                }
                return Err(std::io::Error::new(ErrorKind::TimedOut, format!(
                    "the drain after the cancel did not reach ReadyForQuery within {:?}", self.drain)));
            }
            // A lost cancel: send it once more, within the drain deadline.
            Phase::Drain(end) if self.resend_at.is_some_and(|m| now >= m) => {
                self.resend_at = None;
                self.send_one(CANCEL_DEADLINE.min(left(end)));
                end
            }
            Phase::Query(end) | Phase::Drain(end) => end,
        };
        let end = match self.idle_end { Some(i) => end.min(i), None => end };
        let wait = end.saturating_duration_since(Instant::now()).min(slice()).max(Duration::from_millis(1));
        self.set_timeout(Some(wait));
        Ok(())
    }

    /// Send one cancel request. A success marks the call cancelled; the
    /// error is kept only while no request of the call was sent.
    fn send_one(&mut self, budget: Duration) {
        let r = match &self.target {
            Some(t) => send_cancel(t, budget).map_err(|e| e.to_string()),
            None => Err("the server sent no BackendKeyData ('K'), so no cancel request is possible".into()),
        };
        match r {
            Ok(()) => {
                self.cancel_sent = true;
                self.cancel_error = None;
                if let Some(run) = &self.run { run.mark_sent(); }
            }
            Err(e) if !self.cancel_sent => self.cancel_error = Some(e),
            Err(_) => {}
        }
    }

    fn deadline_runs(&self) -> bool { self.phase != Phase::Off || self.idle_end.is_some() }

    /// (#822) The caller now holds control. The timeout counts only the time
    /// that the driver waits for the server, so the clock stops here. No
    /// read happens while paused.
    pub(crate) fn pause(&mut self) {
        if self.phase != Phase::Off && self.paused_at.is_none() {
            self.paused_at = Some(Instant::now());
        }
    }

    /// (#822) The driver waits for the server again: move every deadline
    /// of this call later by the time the caller held control.
    pub(crate) fn resume(&mut self) {
        let Some(at) = self.paused_at.take() else { return; };
        let d = at.elapsed();
        self.phase = match self.phase {
            Phase::Query(e) => Phase::Query(e + d),
            Phase::Drain(e) => Phase::Drain(e + d),
            Phase::Off => Phase::Off,
        };
        for t in [&mut self.resend_at, &mut self.drain_end, &mut self.cap] {
            if let Some(i) = t.as_mut() { *i += d; }
        }
    }
}

/// (#1014) The deadline state, shared by the connection and the [`Timed`]
/// stream of the same connection. A mutex (not a RefCell) so that the
/// connection is `Send` and a pool can move it between threads. Only the
/// thread that holds `&mut Connection` locks it, so the lock never waits;
/// the call sites lock it for one short step and never across a read.
pub(crate) struct SharedTimer(Arc<Mutex<TimerState>>);
impl Clone for SharedTimer {
    fn clone(&self) -> Self { SharedTimer(self.0.clone()) }
}
impl SharedTimer {
    pub(crate) fn new(st: TimerState) -> SharedTimer { SharedTimer(Arc::new(Mutex::new(st))) }
    pub(crate) fn borrow_mut(&self) -> std::sync::MutexGuard<'_, TimerState> {
        // A panic in a test thread cannot leave TimerState half-written.
        self.0.lock().unwrap_or_else(|p| p.into_inner())
    }
    pub(crate) fn borrow(&self) -> std::sync::MutexGuard<'_, TimerState> { self.borrow_mut() }
}

/// The query stream with deadlines. Before each read it sets the wait of
/// the read slice (at most 250 ms, never past the deadline of the phase).
/// A slice that ends with no input returns `WouldBlock` or `TimedOut`, and
/// the stream retries the read until the deadline of the phase.
///
/// The guarantee: a slice that ends took NO byte from the stream, so the
/// retry continues at the same position, also in the middle of a message.
/// - Unix: the slice is `SO_RCVTIMEO`. A recv that times out returns
///   EAGAIN and takes no byte (POSIX `recv`).
/// - Windows: the inner stream is [`SharedTcp`]. The slice is a readability
///   wait (`WSAPoll`); recv runs only when input is there, with no timeout,
///   so no recv is ever cut off. `SO_RCVTIMEO` stays unset on the socket.
/// - TLS (Unix only): SSL_read reports WANT_READ, and the TLS layer keeps
///   a partial record (see tls.rs).
pub(crate) struct Timed {
    pub(crate) inner: Box<dyn ReadWrite>,
    pub(crate) st: SharedTimer,
}

/// Read + Write, object safe.
pub(crate) trait ReadWrite: Read + Write + Send {}
impl<T: Read + Write + Send> ReadWrite for T {}

impl Read for Timed {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let run = self.st.borrow().run.clone();
        loop {
            self.st.borrow_mut().before_read()?;
            // (#1070) A CancelHandle sends at once only while the reader
            // has waited 5 ms in this read: then no answer byte was there.
            if let Some(r) = &run { r.reader_waiting(true); }
            let t0 = Instant::now();
            let res = self.inner.read(buf);
            let waiting = matches!(&res, Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut))
                && self.st.borrow().deadline_runs();
            {
                let mut st = self.st.borrow_mut();
                if let Ok(n) = &res { st.bytes += *n as u64; }
                if let Some(h) = st.hold.as_mut() { h.read += t0.elapsed(); }
            }
            if waiting { continue; }
            if let Some(r) = &run { r.reader_waiting(false); }
            return res;
        }
    }
}

impl Write for Timed {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> { self.inner.write(buf) }
    fn flush(&mut self) -> std::io::Result<()> { self.inner.flush() }
}

/// (#1014) A test runs code at the moment the driver read 'Z' and before
/// the call ended: the window of a late cancel.
#[cfg(test)]
pub(crate) mod test_hook {
    use std::cell::RefCell;
    thread_local! { pub static AFTER_READY: RefCell<Option<Box<dyn FnOnce()>>> = RefCell::new(None); }
    // (#1070) A short wall-clock bound of a held cancel, for one test.
    // It is per thread: the thread that starts the hold reads it.
    thread_local! { pub static HOLD_MAX: std::cell::Cell<Option<std::time::Duration>> = const { std::cell::Cell::new(None) }; }
    // (review of PR #1127, S2) A short read slice, for the stress test. It is
    // per thread: the thread that reads the connection reads it.
    thread_local! { pub static SLICE: std::cell::Cell<Option<std::time::Duration>> = const { std::cell::Cell::new(None) }; }
    pub fn fire() { AFTER_READY.with(|h| if let Some(f) = h.borrow_mut().take() { f() }); }
}

/// (review of PR #1127, S1) The shared reader and control of one socket:
/// the wait of the control reaches the reads of the reader, and the socket
/// never gets a receive timeout. The tests run on Windows and on Unix.
#[cfg(all(test, any(unix, windows)))]
mod shared_tcp_tests {
    use super::*;

    fn loopback() -> (TcpStream, SharedTcp, SharedTcp) {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let cli = TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let (srv, _) = l.accept().unwrap();
        let (reader, ctl) = SharedTcp::pair(cli);
        (srv, reader, ctl)
    }

    /// The wait ends the read before any recv. A recv with no timeout would
    /// block for the 3 s of silence, so the time proves that no recv ran.
    /// SO_RCVTIMEO stays unset: no recv on the socket can time out.
    #[test]
    fn control_wait_reaches_the_reader_without_a_recv_timeout() {
        let (srv, mut reader, ctl) = loopback();
        let h = std::thread::spawn(move || { std::thread::sleep(Duration::from_secs(3)); drop(srv); });
        ctl.set_read_timeout(Some(Duration::from_millis(300))).unwrap();
        let t = Instant::now();
        let e = reader.read(&mut [0u8; 1]).unwrap_err();
        assert_eq!(e.kind(), ErrorKind::TimedOut, "{e:?}");
        assert!(t.elapsed() < Duration::from_secs(2), "the wait did not reach the read: {:?}", t.elapsed());
        assert!(t.elapsed() >= Duration::from_millis(250), "the read ended before the wait: {:?}", t.elapsed());
        assert_eq!(reader.socket().read_timeout().unwrap(), None, "SO_RCVTIMEO must stay unset");
        assert!(ctl.set_read_timeout(Some(Duration::ZERO)).is_err(), "zero is refused, as TcpStream does");
        h.join().unwrap();
    }

    /// After waits that ended with no input, the next bytes arrive whole and
    /// in order; a wait of None blocks until the input comes.
    #[test]
    fn bytes_after_ended_waits_are_intact() {
        let (mut srv, mut reader, ctl) = loopback();
        let h = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(120));
            srv.write_all(b"abc").unwrap();
            std::thread::sleep(Duration::from_millis(120));
            srv.write_all(b"def").unwrap();
            srv
        });
        ctl.set_read_timeout(Some(Duration::from_millis(10))).unwrap();
        let (mut got, mut ended) = (Vec::new(), 0);
        while got.len() < 3 {
            let mut b = [0u8; 16];
            match reader.read(&mut b) {
                Ok(n) => got.extend_from_slice(&b[..n]),
                Err(e) if e.kind() == ErrorKind::TimedOut => ended += 1,
                Err(e) => panic!("{e:?}"),
            }
        }
        assert!(ended > 0, "the test must see waits that ended");
        ctl.set_read_timeout(None).unwrap();
        while got.len() < 6 {
            let mut b = [0u8; 16];
            let n = reader.read(&mut b).unwrap();
            assert!(n > 0, "EOF before the end of the data");
            got.extend_from_slice(&b[..n]);
        }
        assert_eq!(got, b"abcdef");
        let _srv = h.join().unwrap();
        assert!(ctl.ready(Duration::ZERO).is_ok_and(|r| !r), "nothing more to read");
    }
}
