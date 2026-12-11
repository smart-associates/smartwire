//! (#1070) Contract 9.10.1: no cancel after the complete answer, and the
//! late 'E' of a cancel that crossed the answer. Each test uses a socket
//! pair as the query channel and a TCP listener as the cancel port.

use super::*;
use std::os::unix::net::UnixStream;
use std::time::Duration;

const CANCELLED: &str = "ERROR:  Query was cancelled.";

fn setup() -> (UnixStream, std::net::TcpListener, Connection) {
    let (srv, cli) = UnixStream::pair().unwrap();
    let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let c = fake_timed(cli, l.local_addr().unwrap());
    (srv, l, c)
}
fn select_head(rows: usize) -> Vec<u8> {
    let mut f = one_int_column();
    f.extend(int_rows(1, rows));
    f
}
fn select_all(rows: usize) -> Vec<u8> {
    let mut f = select_head(rows);
    f.extend(tag("SELECT"));
    f.extend(ready());
    f
}
/// No cancel request came (the listener is checked without a wait).
fn no_cancel(l: &std::net::TcpListener) {
    l.set_nonblocking(true).unwrap();
    assert!(l.accept().is_err(), "no cancel request may be sent");
}
fn begin(srv: &mut UnixStream, c: &mut Connection) {
    srv.write_all(&answer(&["BEGIN"])).unwrap();
    c.begin().unwrap();
    assert_eq!(read_p(srv), "BEGIN");
}

/// A CancelHandle request while the complete answer waits in the socket,
/// not parsed yet: the request is held, and 'Z' makes it void.
#[test]
fn handle_cancel_is_held_while_the_answer_is_buffered() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    srv.write_all(&select_all(3)).unwrap();
    let mut it = c.query_iter("SELECT a FROM t").unwrap();
    let h = it.cancel_handle().unwrap();
    assert_eq!(h.cancel().map_err(|e| e.message().to_string()), Ok(true));
    let rows: Vec<_> = it.by_ref().collect();
    assert_eq!(rows.len(), 3);
    assert!(rows.iter().all(|r| r.is_ok()), "{rows:?}");
    drop(it);
    // The watch has seen the end; give a wrong send the time to arrive.
    std::thread::sleep(Duration::from_millis(50));
    no_cancel(&l);
    assert!(c.in_transaction() && !c.transaction_failed());
}

/// A query timeout that fires while the complete answer waits in the
/// socket sends no cancel: the statement succeeds.
#[test]
fn timeout_is_held_while_the_answer_is_buffered() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    c.set_query_timeout(Some(Duration::from_nanos(1)));
    srv.write_all(&answer(&["INSERT 0 1"])).unwrap();
    assert_eq!(c.execute("INSERT INTO t VALUES (1)").unwrap(), 1);
    std::thread::sleep(Duration::from_millis(50));
    no_cancel(&l);
    assert!(c.in_transaction() && !c.transaction_failed());
}

/// A held timeout goes out when the probe finds no byte: the answer was
/// not complete. One request, the timeout error, the connection stays.
#[test]
fn held_timeout_is_sent_at_the_probe_miss() {
    let (mut srv, l, mut c) = setup();
    c.set_query_timeout(Some(Duration::from_nanos(1)));
    srv.write_all(&select_head(2)).unwrap();
    let h = std::thread::spawn(move || {
        let (cs, req) = accept_cancel(&l);
        drop(cs);
        srv.write_all(&failed_answer(CANCELLED)).unwrap();
        (srv, l, req)
    });
    let e = c.query("SELECT a FROM t").unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"));
    assert!(e.message().contains("query timeout"), "{}", e.message());
    let (_srv, l, req) = h.join().unwrap();
    assert_eq!(req, CANCEL_REQ);
    no_cancel(&l);
    assert!(!c.is_closed());
}

/// The server script of a crossed cancel: it answers the INSERT completely
/// only after the cancel request came, then sends the late 'E' and 'Z'
/// after `late`.
fn crossed(mut srv: UnixStream, l: std::net::TcpListener, late: Duration, then: Vec<Vec<u8>>)
    -> std::thread::JoinHandle<Vec<String>> {
    std::thread::spawn(move || {
        let mut got = vec![read_p(&mut srv)];
        let (cs, _) = accept_cancel(&l);
        drop(cs);
        srv.write_all(&answer(&["INSERT 0 1"])).unwrap();
        std::thread::sleep(late);
        srv.write_all(&failed_answer(CANCELLED)).unwrap();
        for a in then {
            got.push(read_p(&mut srv));
            srv.write_all(&a).unwrap();
        }
        got
    })
}
/// Cancel the running call from another thread once the reader waits.
fn cancel_soon(c: &Connection) -> std::thread::JoinHandle<bool> {
    let h = c.cancel_handle().unwrap();
    std::thread::spawn(move || {
        for _ in 0..500 {
            if h.cancel().unwrap() { return true; }
            std::thread::sleep(Duration::from_millis(2));
        }
        false
    })
}

/// A cancel crossed the complete answer in a transaction. The driver
/// reads the late 'E' with its 'Z', fails the transaction, raises 57014
/// and keeps the connection. The next answers stay aligned.
#[test]
fn late_error_after_a_crossed_cancel_fails_the_transaction() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    let s = crossed(srv, l, Duration::from_millis(50), vec![answer(&["ROLLBACK"]), select_all(2)]);
    let k = cancel_soon(&c);
    let e = c.execute("INSERT INTO t VALUES (1)").unwrap_err();
    assert!(k.join().unwrap());
    assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
    assert!(e.message().contains("after the complete answer"), "{}", e.message());
    assert!(c.in_transaction() && c.transaction_failed() && !c.is_closed());
    // Refused, not sent: the transaction is aborted.
    assert_eq!(c.execute("INSERT INTO t VALUES (2)").unwrap_err().sqlstate(), Some("25P02"));
    c.rollback().unwrap();
    let rows = c.query("SELECT a FROM t").unwrap().unwrap();
    assert_eq!(rows.rows.len(), 2, "the SELECT reads its own answer");
    assert_eq!(s.join().unwrap(), ["INSERT INTO t VALUES (1)", "ROLLBACK", "SELECT a FROM t"]);
}

/// The same with the query timeout as the source of the cancel: the error
/// is the timeout error.
#[test]
fn late_error_after_a_crossed_timeout_is_the_timeout_error() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    c.set_query_timeout(Some(Duration::from_millis(100)));
    let s = crossed(srv, l, Duration::from_millis(50), vec![]);
    let e = c.execute("INSERT INTO t VALUES (1)").unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
    assert!(e.message().contains("query timeout"), "{}", e.message());
    assert!(c.in_transaction() && c.transaction_failed() && !c.is_closed());
    s.join().unwrap();
}

/// The late 'E' comes after the 0.5 s wait. The next statement finds it
/// first: it is not sent, and it fails with 57014.
#[test]
fn next_statement_reads_a_pending_late_error_first() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    let s = crossed(srv, l, Duration::from_millis(700), vec![answer(&["ROLLBACK"])]);
    let k = cancel_soon(&c);
    assert_eq!(c.execute("INSERT INTO t VALUES (1)").unwrap(), 1);
    assert!(k.join().unwrap());
    std::thread::sleep(Duration::from_millis(400));
    let e = c.execute("INSERT INTO t VALUES (2)").unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
    assert!(e.message().contains("nothing was sent"), "{}", e.message());
    assert!(c.transaction_failed() && !c.is_closed());
    c.rollback().unwrap();
    assert_eq!(s.join().unwrap(), ["INSERT INTO t VALUES (1)", "ROLLBACK"]);
}

/// The script of a late 'E' that arrives only after the next statement
/// was sent: the 'E' and its 'Z' come before the answer of that statement.
fn late_after_next(mut srv: UnixStream, l: std::net::TcpListener, next_answer: Vec<u8>, then: Vec<Vec<u8>>)
    -> std::thread::JoinHandle<Vec<String>> {
    std::thread::spawn(move || {
        let mut got = vec![read_p(&mut srv)];
        let (cs, _) = accept_cancel(&l);
        drop(cs);
        srv.write_all(&answer(&["INSERT 0 1"])).unwrap();
        got.push(read_p(&mut srv));
        srv.write_all(&failed_answer(CANCELLED)).unwrap();
        srv.write_all(&next_answer).unwrap();
        for a in then {
            got.push(read_p(&mut srv));
            srv.write_all(&a).unwrap();
        }
        got
    })
}

/// commit() after a late cancel aborted the transaction: 40000, never
/// "committed", whatever tag the server sends. The next answer is aligned.
#[test]
fn commit_after_a_late_abort_is_rolled_back_40000() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    let s = late_after_next(srv, l, answer(&["COMMIT"]), vec![select_all(1)]);
    let k = cancel_soon(&c);
    assert_eq!(c.execute("INSERT INTO t VALUES (1)").unwrap(), 1);
    assert!(k.join().unwrap());
    let e = c.commit().unwrap_err();
    assert_eq!(e.sqlstate(), Some("40000"), "{}", e.message());
    assert!(!c.in_transaction() && !c.is_closed());
    assert_eq!(c.query("SELECT a FROM t").unwrap().unwrap().rows.len(), 1);
    s.join().unwrap();
}

/// A statement that was sent into the aborted transaction never reads as
/// success, also when the server answers it with a tag.
#[test]
fn statement_after_a_late_abort_is_not_a_success() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    let s = late_after_next(srv, l, answer(&["INSERT 0 1"]), vec![answer(&["ROLLBACK"]), select_all(1)]);
    let k = cancel_soon(&c);
    assert_eq!(c.execute("INSERT INTO t VALUES (1)").unwrap(), 1);
    assert!(k.join().unwrap());
    let e = c.execute("INSERT INTO t VALUES (2)").unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
    assert!(c.transaction_failed() && !c.is_closed());
    c.rollback().unwrap();
    assert_eq!(c.query("SELECT a FROM t").unwrap().unwrap().rows.len(), 1);
    s.join().unwrap();
}

/// The caller stopped reading (a paused row iterator), so the reader
/// cannot send a held request. The watch sends it at the wall-clock bound.
#[test]
fn watch_sends_a_held_cancel_while_the_caller_is_paused() {
    crate::cancel::test_hook::HOLD_MAX.with(|h| h.set(Some(Duration::from_millis(200))));
    let (mut srv, l, mut c) = setup();
    srv.write_all(&select_head(1)).unwrap();
    let s = std::thread::spawn(move || {
        let (cs, req) = accept_cancel(&l);
        drop(cs);
        srv.write_all(&failed_answer(CANCELLED)).unwrap();
        (srv, req)
    });
    let mut it = c.query_iter("SELECT a FROM t").unwrap();
    let t = std::time::Instant::now();
    assert!(it.cancel_handle().unwrap().cancel().unwrap(), "held");
    // The iterator is not read: only the watch can send.
    let (_srv, req) = s.join().unwrap();
    assert_eq!(req, CANCEL_REQ);
    assert!(t.elapsed() >= Duration::from_millis(190), "not before the bound: {:?}", t.elapsed());
    assert!(it.next().unwrap().is_ok());
    let e = it.next().unwrap().unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
    drop(it);
    assert!(!c.is_closed());
}

/// The same for a held query timeout: the watch sends ONE request, and the
/// error is the timeout error.
#[test]
fn watch_sends_a_held_timeout_once_and_it_reads_as_a_timeout() {
    crate::cancel::test_hook::HOLD_MAX.with(|h| h.set(Some(Duration::from_millis(200))));
    let (mut srv, l, mut c) = setup();
    c.set_query_timeout(Some(Duration::from_nanos(1)));
    srv.write_all(&select_head(1)).unwrap();
    let s = std::thread::spawn(move || {
        let (cs, _) = accept_cancel(&l);
        drop(cs);
        srv.write_all(&failed_answer(CANCELLED)).unwrap();
        (srv, l)
    });
    let mut it = c.query_iter("SELECT a FROM t").unwrap();
    let (_srv, l) = s.join().unwrap();
    assert!(it.next().unwrap().is_ok());
    let e = it.next().unwrap().unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
    assert!(e.message().contains("query timeout"), "{}", e.message());
    drop(it);
    no_cancel(&l);
    assert!(!c.is_closed());
}

/// A statement fails for its own reason, and the cancel crosses that
/// complete answer. The late 'E' comes while the transaction is already
/// failed: the ROLLBACK reads it first, then its own answer.
#[test]
fn late_error_after_a_failed_statement_does_not_shift_the_answers() {
    let (mut srv, l, mut c) = setup();
    begin(&mut srv, &mut c);
    let s = std::thread::spawn(move || {
        let mut got = vec![read_p(&mut srv)];
        let (cs, _) = accept_cancel(&l);
        drop(cs);
        srv.write_all(&failed_answer("ERROR:  division by zero")).unwrap();
        got.push(read_p(&mut srv));                       // ROLLBACK
        srv.write_all(&failed_answer(CANCELLED)).unwrap();  // the late 'E' first
        srv.write_all(&answer(&["ROLLBACK"])).unwrap();
        got.push(read_p(&mut srv));
        srv.write_all(&select_all(2)).unwrap();
        got
    });
    let k = cancel_soon(&c);
    assert!(c.execute("INSERT INTO t VALUES (1/0)").is_err());
    assert!(k.join().unwrap());
    assert!(c.transaction_failed());
    c.rollback().unwrap();
    assert!(!c.in_transaction() && !c.is_closed());
    assert_eq!(c.query("SELECT a FROM t").unwrap().unwrap().rows.len(), 2, "the SELECT reads its own answer");
    assert_eq!(s.join().unwrap(), ["INSERT INTO t VALUES (1/0)", "ROLLBACK", "SELECT a FROM t"]);
}

/// A protocol error closes the connection in the middle of an answer. A
/// cancel that is still held goes out first (never a close under a query
/// that nobody cancelled).
#[test]
fn held_cancel_is_sent_before_a_close_mid_answer() {
    let (mut srv, l, mut c) = setup();
    let mut input = select_head(1);
    input.extend_from_slice(&[b'D', 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff]);   // a negative length
    srv.write_all(&input).unwrap();
    let mut it = c.query_iter("SELECT a FROM t").unwrap();
    assert!(it.cancel_handle().unwrap().cancel().unwrap(), "held");
    let s = std::thread::spawn(move || { let (cs, req) = accept_cancel(&l); drop(cs); req });
    let items: Vec<_> = it.by_ref().collect();
    assert!(items.last().unwrap().is_err(), "{items:?}");
    drop(it);
    assert!(c.is_closed());
    assert_eq!(s.join().unwrap(), CANCEL_REQ);
}

/// The password is not in the debug print of the options.
#[test]
fn connect_opts_debug_hides_the_password() {
    let o = ConnectOpts::new("h", "d", "u", "s3cret-pw");
    let text = format!("{o:?}");
    assert!(!text.contains("s3cret-pw") && text.contains("<redacted>") && text.contains("host"), "{text}");
}
