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
//! 3. Only when the drain does not reach 'Z' in time does the read fail,
//!    and the connection then closes (the caller sees the error).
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

use std::cell::RefCell;
use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::conn::{Error, Result};

/// Dial, write and read-to-EOF of one cancel request share this deadline.
pub(crate) const CANCEL_DEADLINE: Duration = Duration::from_secs(5);
/// One absolute deadline for the whole drain to 'Z' after a cancel.
pub(crate) const DRAIN_DEADLINE: Duration = Duration::from_secs(10);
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

/// Cancels the running query of a [`crate::Connection`] from any thread.
///
/// [`CancelHandle::cancel`] sends the CancelRequest on a new socket and
/// returns when the server confirmed it (closed that socket), within 5 s.
/// The blocked call then fails with the server error ("Query was
/// cancelled." or "Current transaction block is aborted. ..."), after the
/// driver read its answer to the end. The connection stays usable.
///
/// A cancel that arrives when no query runs can hit the next statement of
/// the connection, as in libpq. A query timeout
/// ([`crate::Connection::set_query_timeout`]) has no such race.
#[derive(Debug, Clone)]
pub struct CancelHandle {
    pub(crate) target: CancelTarget,
    pub(crate) flag: Arc<AtomicBool>,
}

impl CancelHandle {
    /// Send the cancel request and wait (at most 5 s) for the server to
    /// confirm it.
    pub fn cancel(&self) -> Result<()> {
        self.flag.store(true, Ordering::SeqCst);
        send_cancel(&self.target, CANCEL_DEADLINE)
            .map_err(|e| Error(format!("cancel request to {} failed: {e}", self.target.addr)))
    }
}

/// Sets the receive timeout of the query socket (a clone of it).
pub(crate) trait SockCtl {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()>;
}
impl SockCtl for TcpStream {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()> { TcpStream::set_read_timeout(self, d) }
}
#[cfg(unix)]
impl SockCtl for std::os::unix::net::UnixStream {
    fn set_read_timeout(&self, d: Option<Duration>) -> std::io::Result<()> {
        std::os::unix::net::UnixStream::set_read_timeout(self, d)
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
}

impl TimerState {
    pub(crate) fn new(target: Option<CancelTarget>, ctl: Option<Box<dyn SockCtl>>) -> TimerState {
        TimerState { phase: Phase::Off, target, ctl, cur: None, drain: DRAIN_DEADLINE,
                     timed_out: false, cancel_error: None }
    }

    fn set_timeout(&mut self, d: Option<Duration>) {
        if self.cur == d { return; }
        if let Some(ctl) = &self.ctl {
            // A failure leaves the old timeout: the deadline check before
            // every read still holds, so this is not fatal.
            if ctl.set_read_timeout(d).is_ok() { self.cur = d; }
        }
    }

    /// Start a call: a query timeout, or none.
    pub(crate) fn start(&mut self, timeout: Option<Duration>) {
        self.timed_out = false;
        self.cancel_error = None;
        self.phase = match timeout { Some(t) => Phase::Query(Instant::now() + t), None => Phase::Off };
        if self.phase == Phase::Off { self.set_timeout(None); }
    }

    /// End a call: no deadline, blocking reads. Returns whether the call
    /// timed out, and the cancel error if the cancel request failed.
    pub(crate) fn finish(&mut self) -> (bool, Option<String>) {
        self.phase = Phase::Off;
        self.set_timeout(None);
        (std::mem::take(&mut self.timed_out), self.cancel_error.take())
    }

    /// Before each read: fire the cancel when the query deadline passed,
    /// fail when the drain deadline passed, and set the read slice.
    fn before_read(&mut self) -> std::io::Result<()> {
        let now = Instant::now();
        let end = match self.phase {
            Phase::Off => { self.set_timeout(None); return Ok(()); }
            Phase::Query(end) if now >= end => {
                self.fire_cancel();
                let end = Instant::now() + self.drain;
                self.phase = Phase::Drain(end);
                end
            }
            Phase::Drain(end) if now >= end => {
                return Err(std::io::Error::new(ErrorKind::TimedOut, format!(
                    "the drain after the cancel did not reach ReadyForQuery within {:?}", self.drain)));
            }
            Phase::Query(end) | Phase::Drain(end) => end,
        };
        let slice = end.saturating_duration_since(Instant::now()).min(SLICE).max(Duration::from_millis(1));
        self.set_timeout(Some(slice));
        Ok(())
    }

    fn fire_cancel(&mut self) {
        self.timed_out = true;
        self.cancel_error = match &self.target {
            Some(t) => send_cancel(t, CANCEL_DEADLINE).err().map(|e| e.to_string()),
            None => Some("the server sent no BackendKeyData ('K'), so no cancel request is possible".into()),
        };
    }

    fn deadline_runs(&self) -> bool { self.phase != Phase::Off }
}

/// The query stream with deadlines: it retries a read that timed out (it
/// returned no bytes, so nothing is lost) until the deadline of the phase.
pub(crate) struct Timed {
    pub(crate) inner: Box<dyn ReadWrite>,
    pub(crate) st: Rc<RefCell<TimerState>>,
}

/// Read + Write, object safe.
pub(crate) trait ReadWrite: Read + Write {}
impl<T: Read + Write> ReadWrite for T {}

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
