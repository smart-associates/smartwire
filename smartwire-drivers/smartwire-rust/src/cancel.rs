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
//! The deadlines work through `SO_RCVTIMEO` slices of at most 250 ms on the
//! socket. A read that times out returned NO bytes, so the wrapper retries
//! it and the stream position is never lost, also in the middle of a
//! message and under TLS (SSL_read reports WANT_READ, see tls.rs).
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
        self.lock().running = 0;
        #[cfg(test)]
        test_hook::fire();
    }

    /// End call `id`: no new request can start, then wait (at most 5 s) for
    /// the requests in flight to finish their EOF read. Returns whether a
    /// CancelHandle request hit this call.
    pub(crate) fn end(&self, id: u64) -> bool {
        let mut g = self.lock();
        g.running = 0;
        let (g, w) = self.cv.wait_timeout_while(g, CANCEL_DEADLINE, |g| g.inflight > 0)
            .unwrap_or_else(|p| p.into_inner());
        if w.timed_out() {
            eprintln!("WARNING: smartwire: a cancel request was still in flight {CANCEL_DEADLINE:?} \
                       after the statement ended; it can stop the next statement");
        }
        g.hit == id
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
    /// Send the cancel request and wait (at most 5 s) for the server to
    /// confirm it. Returns `Ok(true)` when a request was sent and
    /// confirmed, and `Ok(false)` when no statement ran (nothing was sent).
    pub fn cancel(&self) -> Result<bool> {
        let id = {
            let mut g = self.run.lock();
            if g.running == 0 { return Ok(false); }
            g.inflight += 1;
            g.running
        };
        let r = send_cancel(&self.target, CANCEL_DEADLINE);
        {
            let mut g = self.run.lock();
            g.inflight -= 1;
            // Only a request that was really sent counts.
            if r.is_ok() { g.hit = id; }
        }
        self.run.cv.notify_all();
        r.map(|_| true)
            .map_err(|e| Error::new(format!("cancel request to {} failed: {e}", self.target.addr)))
    }
}

/// Sets the receive timeout of the query socket (a clone of it).
pub(crate) trait SockCtl: Send {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()>;
    /// (#1014) The pool health check of an idle session: `Ok(true)` when
    /// the socket has nothing to read (the session waits for a statement).
    /// EOF or any byte (the server ended the session or sent an error)
    /// gives `Ok(false)`. The check never blocks.
    fn idle_ok(&self) -> std::io::Result<bool>;
}

/// Run one non-blocking look at the socket, then restore blocking mode.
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

impl SockCtl for TcpStream {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()> { TcpStream::set_read_timeout(self, d) }
    fn idle_ok(&self) -> std::io::Result<bool> {
        idle_look(|nb| self.set_nonblocking(nb), |b| self.peek(b))
    }
}
#[cfg(unix)]
impl SockCtl for std::os::unix::net::UnixStream {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()> {
        std::os::unix::net::UnixStream::set_read_timeout(self, d)
    }
    /// Tests only. UnixStream has no stable peek, so this reads the byte:
    /// a session that fails the check is discarded, so the byte is not needed.
    fn idle_ok(&self) -> std::io::Result<bool> {
        idle_look(|nb| self.set_nonblocking(nb), |b| (&*self).read(b))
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
}

impl TimerState {
    pub(crate) fn new(target: Option<CancelTarget>, ctl: Option<Box<dyn SockCtl>>) -> TimerState {
        TimerState { phase: Phase::Off, target, ctl, cur: None, drain: DRAIN_DEADLINE,
                     timed_out: false, cancel_error: None, cancel_sent: false, resend_at: None,
                     drain_end: None, next_cap: None, cap: None, load_guard: false,
                     drain_idle: DEFAULT_DRAIN_TIMEOUT, idle_end: None, paused_at: None }
    }

    fn set_timeout(&mut self, d: Option<Duration>) {
        if self.cur == d { return; }
        if let Some(ctl) = &self.ctl {
            // A failure leaves the old timeout: the deadline check before
            // every read still holds, so this is not fatal.
            if ctl.set_read_timeout(d).is_ok() { self.cur = d; }
        }
    }

    /// (#1014) See [`SockCtl::idle_ok`]. `None` when there is no socket handle.
    pub(crate) fn idle_ok(&self) -> Option<std::io::Result<bool>> { self.ctl.as_ref().map(|c| c.idle_ok()) }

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
    fn before_read(&mut self) -> std::io::Result<()> {
        let now = Instant::now();
        // (#816) The drain after an early end got no data within the limit.
        // The read fails, and the call closes the connection (the stream is
        // not at 'Z'). No cancel goes out here.
        if let Some(idle) = self.idle_end {
            if now >= idle {
                return Err(std::io::Error::new(ErrorKind::TimedOut, format!(
                    "the server sent no data for {:?} (drain_timeout) while the driver read the rest \
                     of the answer after an early end of the stream, so the driver closed the \
                     connection; the server may still run the statement, and it rolls back an open \
                     transaction", self.drain_idle)));
            }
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
                self.send_one(budget);
                let start = Instant::now();
                let mut end = start + self.drain;
                if let Some(cap) = self.cap { end = end.min(cap); }
                self.phase = Phase::Drain(end);
                self.drain_end = Some(end);
                self.resend_at = Some(start + end.saturating_duration_since(start) / 2);
                end
            }
            Phase::Drain(end) if now >= end => {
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
        let slice = end.saturating_duration_since(Instant::now()).min(SLICE).max(Duration::from_millis(1));
        self.set_timeout(Some(slice));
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
            Ok(()) => { self.cancel_sent = true; self.cancel_error = None; }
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

/// The query stream with deadlines: it retries a read that timed out (it
/// returned no bytes, so nothing is lost) until the deadline of the phase.
pub(crate) struct Timed {
    pub(crate) inner: Box<dyn ReadWrite>,
    pub(crate) st: SharedTimer,
}

/// Read + Write, object safe.
pub(crate) trait ReadWrite: Read + Write + Send {}
impl<T: Read + Write + Send> ReadWrite for T {}

impl Read for Timed {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        loop {
            self.st.borrow_mut().before_read()?;
            match self.inner.read(buf) {
                Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut)
                    && self.st.borrow().deadline_runs() => continue,
                r => return r,
            }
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
    pub fn fire() { AFTER_READY.with(|h| if let Some(f) = h.borrow_mut().take() { f() }); }
}
