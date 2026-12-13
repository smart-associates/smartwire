#![allow(dead_code)]
//! (#1014) A fake NPS server for the offline tests of the async client and
//! the pool adapters. It speaks the login (with BackendKeyData 'K'), the
//! session bootstrap, simple queries and the cancel request, on one TCP
//! port, for any number of connections.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

/// How the fake server answers one query.
pub(crate) enum Reply {
    /// Write these bytes at once.
    Now(Vec<u8>),
    /// Wait, then write these bytes.
    After(Duration, Vec<u8>),
    /// Wait (at most 10 s) until a cancel request for this session came,
    /// then answer "Query was cancelled." and 'Z'.
    UntilCancel,
    /// One VARCHAR column and `n` rows of `size` bytes each, each row
    /// written as the socket takes it; then the tag and 'Z'.
    Rows { n: usize, size: usize },
    /// Talk on the socket: an exchange that depends on what the client
    /// sends (the external-table file of the bulk load). False ends the
    /// session.
    Script(Box<dyn FnOnce(&mut TcpStream) -> bool + Send>),
}

pub(crate) struct FakeNps {
    pub port: u16,
    /// Every query after the bootstrap, in order, from all connections.
    pub queries: Arc<Mutex<Vec<String>>>,
    /// Cancel requests received.
    pub cancels: Arc<AtomicUsize>,
    /// Logins done.
    pub logins: Arc<AtomicUsize>,
    /// Bytes of 'Rows' answers written so far.
    pub row_bytes: Arc<AtomicUsize>,
}

impl FakeNps {
    pub fn sent(&self) -> Vec<String> { self.queries.lock().unwrap().clone() }
    pub fn opts(&self) -> crate::ConnectOpts { crate::ConnectOpts::new("127.0.0.1", "d", "u", "p").with_port(self.port) }
}

impl crate::ConnectOpts {
    fn with_port(mut self, port: u16) -> Self { self.port = port; self }
}

pub(crate) fn frame(tag: u8, body: &[u8]) -> Vec<u8> {
    let mut f = vec![tag, 0, 0, 0, 0];
    f.extend_from_slice(&(body.len() as i32).to_be_bytes());
    f.extend_from_slice(body);
    f
}
pub(crate) fn ready() -> Vec<u8> { frame(b'Z', &[]) }
pub(crate) fn tag(t: &str) -> Vec<u8> { frame(b'C', format!("{t}\0").as_bytes()) }
pub(crate) fn error(t: &str) -> Vec<u8> { frame(b'E', format!("{t}\0").as_bytes()) }
/// Tags, then 'Z'.
pub(crate) fn answer(tags: &[&str]) -> Vec<u8> {
    let mut f: Vec<u8> = tags.iter().flat_map(|t| tag(t)).collect();
    f.extend(ready());
    f
}
pub(crate) fn failed(msg: &str) -> Vec<u8> { [error(msg), ready()].concat() }
fn varchar_column() -> Vec<u8> {
    let mut b = 1i16.to_be_bytes().to_vec();
    b.extend_from_slice(b"V\0");
    b.extend_from_slice(&1043i32.to_be_bytes());
    b.extend_from_slice(&(-1i16).to_be_bytes());
    b.extend_from_slice(&(-1i32).to_be_bytes());
    b.push(0);
    frame(b'T', &b)
}
/// The answer of a SELECT with VARCHAR columns `names`; `None` is NULL.
pub(crate) fn table(names: &[&str], rows: &[Vec<Option<String>>]) -> Vec<u8> {
    let mut t = (names.len() as i16).to_be_bytes().to_vec();
    for n in names {
        t.extend_from_slice(n.as_bytes());
        t.push(0);
        t.extend_from_slice(&1043i32.to_be_bytes());
        t.extend_from_slice(&(-1i16).to_be_bytes());
        t.extend_from_slice(&(-1i32).to_be_bytes());
        t.push(0);
    }
    let mut f = frame(b'T', &t);
    for r in rows {
        let mut bm = vec![0u8; names.len().div_ceil(8)];
        let mut vals = Vec::new();
        for (i, v) in r.iter().enumerate() {
            if let Some(v) = v {
                bm[i / 8] |= 1 << (7 - (i % 8));
                vals.extend_from_slice(&((v.len() + 4) as i32).to_be_bytes());
                vals.extend_from_slice(v.as_bytes());
            }
        }
        bm.extend(vals);
        f.extend(frame(b'D', &bm));
    }
    f.extend(tag("SELECT"));
    f.extend(ready());
    f
}
fn row(v: &[u8]) -> Vec<u8> {
    let mut body = vec![0x80];
    body.extend_from_slice(&((v.len() + 4) as i32).to_be_bytes());
    body.extend_from_slice(v);
    frame(b'D', &body)
}
/// The answer of a one-column SELECT with these text values.
pub(crate) fn rows(vals: &[&str]) -> Vec<u8> {
    let mut f = varchar_column();
    for v in vals { f.extend(row(v.as_bytes())); }
    f.extend(tag("SELECT"));
    f.extend(ready());
    f
}

const BOOTSTRAP: usize = 3;

fn read_frame_rest(s: &mut TcpStream, len: usize) -> Option<Vec<u8>> {
    let mut b = vec![0u8; len.checked_sub(4)?];
    s.read_exact(&mut b).ok()?;
    Some(b)
}
fn read_query(s: &mut TcpStream) -> Option<String> {
    let mut head = [0u8; 5];
    s.read_exact(&mut head).ok()?;
    let (mut b, mut q) = ([0u8; 1], Vec::new());
    loop { s.read_exact(&mut b).ok()?; if b[0] == 0 { break; } q.push(b[0]); }
    Some(String::from_utf8_lossy(&q).into_owned())
}

type Handler = dyn Fn(&str) -> Reply + Send + Sync;

/// Start the fake server. `handler` answers each query after the bootstrap.
pub(crate) fn fake_nps(handler: impl Fn(&str) -> Reply + Send + Sync + 'static) -> FakeNps {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    let srv = FakeNps { port, queries: Default::default(), cancels: Default::default(), logins: Default::default(),
                        row_bytes: Default::default() };
    let handler: Arc<Handler> = Arc::new(handler);
    // pid -> cancelled, shared by the sessions and the cancel sockets.
    let cancelled: Arc<(Mutex<Vec<i32>>, Condvar)> = Default::default();
    let (q, c, lg, rb) = (srv.queries.clone(), srv.cancels.clone(), srv.logins.clone(), srv.row_bytes.clone());
    std::thread::spawn(move || {
        let next_pid = AtomicUsize::new(100);
        for s in l.incoming() {
            let Ok(mut s) = s else { return; };
            let (handler, cancelled, q, c, lg, rb) = (handler.clone(), cancelled.clone(), q.clone(), c.clone(), lg.clone(), rb.clone());
            let pid = next_pid.fetch_add(1, Ordering::SeqCst) as i32;
            std::thread::spawn(move || {
                let mut l4 = [0u8; 4];
                if s.read_exact(&mut l4).is_err() { return; }
                let len = u32::from_be_bytes(l4) as usize;
                let Some(first) = read_frame_rest(&mut s, len) else { return; };
                if len == 16 && first[..4] == 80877102i32.to_be_bytes() {
                    // A CancelRequest: mark the pid, then close (the client waits for EOF).
                    let p = i32::from_be_bytes(first[4..8].try_into().unwrap());
                    c.fetch_add(1, Ordering::SeqCst);
                    cancelled.0.lock().unwrap().push(p);
                    cancelled.1.notify_all();
                    return;
                }
                // The handshake: the first frame came; 6 more, each answered 'N'.
                s.write_all(b"N").unwrap();
                for _ in 0..6 {
                    if s.read_exact(&mut l4).is_err() { return; }
                    if read_frame_rest(&mut s, u32::from_be_bytes(l4) as usize).is_none() { return; }
                    s.write_all(b"N").unwrap();
                }
                if s.read_exact(&mut l4).is_err() { return; }                    // CLIENT_DONE
                if read_frame_rest(&mut s, u32::from_be_bytes(l4) as usize).is_none() { return; }
                let mut t = vec![b'R'];
                t.extend_from_slice(&0i32.to_be_bytes());
                t.extend_from_slice(&[b'K', 0, 0, 0, 0]);
                t.extend_from_slice(&8i32.to_be_bytes());
                t.extend_from_slice(&pid.to_be_bytes());
                t.extend_from_slice(&4242i32.to_be_bytes());
                t.extend_from_slice(&[b'Z', 0, 0, 0, 0]);
                t.extend_from_slice(&0i32.to_be_bytes());
                s.write_all(&t).unwrap();
                for i in 0..BOOTSTRAP {
                    if read_query(&mut s).is_none() { return; }
                    // Count the login before the last answer goes out. The
                    // client returns from connect() when it reads that
                    // answer, so a test that reads the count then never
                    // sees the count of the login before.
                    if i + 1 == BOOTSTRAP { lg.fetch_add(1, Ordering::SeqCst); }
                    s.write_all(&answer(&["SET VARIABLE"])).unwrap();
                }
                while let Some(query) = read_query(&mut s) {
                    q.lock().unwrap().push(query.clone());
                    let ok = match handler(&query) {
                        Reply::Now(b) => s.write_all(&b).is_ok(),
                        Reply::After(d, b) => { std::thread::sleep(d); s.write_all(&b).is_ok() }
                        Reply::UntilCancel => {
                            let (m, cv) = &*cancelled;
                            let g = m.lock().unwrap();
                            let (mut g, _) = cv.wait_timeout_while(g, Duration::from_secs(10), |v| !v.contains(&pid)).unwrap();
                            g.retain(|p| *p != pid);
                            drop(g);
                            s.write_all(&failed("ERROR:  Query was cancelled.")).is_ok()
                        }
                        Reply::Script(f) => f(&mut s),
                        Reply::Rows { n, size } => {
                            let mut ok = s.write_all(&varchar_column()).is_ok();
                            let r = row(&vec![b'x'; size]);
                            for _ in 0..n {
                                if !ok { break; }
                                ok = s.write_all(&r).is_ok();
                                rb.fetch_add(r.len(), Ordering::SeqCst);
                            }
                            ok && s.write_all(&answer(&["SELECT"])).is_ok()
                        }
                    };
                    if !ok { return; }
                }
            });
        }
    });
    srv
}
