//! (#1014) Offline tests of the async client against the fake server.

use super::*;
use crate::testsrv::{fake_nps, rows, FakeNps, Reply};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

fn server() -> FakeNps {
    fake_nps(|q| match q {
        "SLOW" => Reply::UntilCancel,
        "SELECT late" => Reply::After(Duration::from_millis(400), rows(&["late"])),
        "BIG" => Reply::Rows { n: 2000, size: 32 * 1024 },
        q => Reply::Now(rows(&[q.trim_start_matches("SELECT ")])),
    })
}

/// (#1014) A call waits on a channel, never on the socket: on a runtime
/// with ONE thread, another task runs while the server delays its answer.
#[tokio::test(flavor = "current_thread")]
async fn a_call_does_not_block_the_executor_1014() {
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    let ticks = Arc::new(AtomicUsize::new(0));
    let t2 = ticks.clone();
    let ticker = tokio::spawn(async move {
        loop { tokio::time::sleep(Duration::from_millis(10)).await; t2.fetch_add(1, Ordering::SeqCst); }
    });
    let r = c.query("SELECT late").await.unwrap().unwrap();
    assert_eq!(r.rows[0][0].as_deref(), Some("late"));
    ticker.abort();
    assert!(ticks.load(Ordering::SeqCst) >= 20, "the executor was blocked: {} ticks", ticks.load(Ordering::SeqCst));
}

/// (#1014) A call future dropped while its statement runs cancels that
/// statement; the connection thread reads the answer to 'Z', and the next
/// call works.
#[tokio::test]
async fn a_dropped_call_cancels_its_statement_1014() {
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(200), c.query("SLOW")).await.is_err());
    let r = tokio::time::timeout(Duration::from_secs(5), c.query("SELECT 2")).await
        .expect("the next call must not wait for the dropped statement").unwrap().unwrap();
    assert_eq!(r.rows[0][0].as_deref(), Some("2"));
    assert_eq!(srv.cancels.load(Ordering::SeqCst), 1);
    assert_eq!(srv.sent(), ["SLOW", "SELECT 2"]);
}

/// (#1014) A future dropped before its call started: the call never runs.
/// The drop of a call with no statement running sends no cancel.
#[tokio::test]
async fn a_call_dropped_before_its_start_never_runs_1014() {
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    // A holds the connection thread for 300 ms; its future is dropped.
    let a = c.interact(|_| std::thread::sleep(Duration::from_millis(300)));
    assert!(tokio::time::timeout(Duration::from_millis(50), a).await.is_err());
    // B is sent behind A, then dropped before A ends.
    assert!(tokio::time::timeout(Duration::from_millis(1), c.query("SELECT b")).await.is_err());
    let r = c.query("SELECT c").await.unwrap().unwrap();
    assert_eq!(r.rows[0][0].as_deref(), Some("c"));
    assert_eq!(srv.sent(), ["SELECT c"], "the abandoned call must not run");
    assert_eq!(srv.cancels.load(Ordering::SeqCst), 0, "no statement ran, so no cancel");
}

/// (#1014) The query timeout of the async client is the one of the sync
/// client: cancel, drain to 'Z', 57014, the connection stays usable.
#[tokio::test]
async fn the_query_timeout_cancels_and_keeps_the_connection_1014() {
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    c.set_query_timeout(Some(Duration::from_millis(300))).await.unwrap();
    let e = c.query("SLOW").await.unwrap_err();
    assert_eq!(e.sqlstate(), Some("57014"), "{}", e.message());
    assert_eq!(srv.cancels.load(Ordering::SeqCst), 1);
    assert_eq!(c.query("SELECT 3").await.unwrap().unwrap().rows[0][0].as_deref(), Some("3"));
}

/// (#1014) cancel_async stops a running statement without a block of the
/// executor; the call fails as cancelled, and the connection stays usable.
#[tokio::test]
async fn cancel_async_stops_a_statement_1014() {
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    let h = c.cancel_handle().expect("the server sent BackendKeyData");
    let canceller = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(200)).await;
        h.cancel_async().await
    });
    let e = c.query_stream("SLOW").await.err().expect("the cancelled stream must fail");
    assert!(e.message().contains("cancelled"), "{}", e.message());
    assert!(canceller.await.unwrap().unwrap(), "the request was sent");
    assert_eq!(c.query("SELECT 4").await.unwrap().unwrap().rows[0][0].as_deref(), Some("4"));
}

/// (#1014, #816) The stream keeps memory bounded: while the consumer
/// waits, the driver stops reading, so the server cannot write the whole
/// answer. A drop before the last row drains with no cancel, and the next
/// call works.
#[tokio::test]
async fn a_stream_is_bounded_and_its_drop_drains_1014() {
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    let total = 2000 * (32 * 1024 + 9 + 5);
    {
        let mut s = c.query_stream("BIG").await.unwrap();
        assert_eq!(s.columns()[0].name, "V");
        assert_eq!(s.next().await.unwrap().unwrap()[0].as_ref().map(String::len), Some(32 * 1024));
        tokio::time::sleep(Duration::from_millis(400)).await;
        let written = srv.row_bytes.load(Ordering::SeqCst);
        assert!(written < total / 3, "the driver read ahead {written} of {total} bytes: no bound");
    }
    let r = tokio::time::timeout(Duration::from_secs(20), c.query("SELECT 5")).await.unwrap().unwrap().unwrap();
    assert_eq!(r.rows[0][0].as_deref(), Some("5"));
    assert_eq!(srv.row_bytes.load(Ordering::SeqCst), total, "the drop read the rest of the answer");
    assert_eq!(srv.cancels.load(Ordering::SeqCst), 0, "a stream drop never cancels");
}

/// (#1014) The Stream trait and finish().
#[tokio::test]
async fn row_stream_is_a_futures_stream_1014() {
    use futures_core::Stream;
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    let mut s = c.query_stream("SELECT x").await.unwrap();
    let first = std::future::poll_fn(|cx| Pin::new(&mut s).poll_next(cx)).await;
    assert_eq!(first.unwrap().unwrap()[0].as_deref(), Some("x"));
    s.finish().await.unwrap();
    c.close().await;
}

/// (#1014) A drop-cancel reaches only the call of its own future: B is
/// dropped while the statement of A still runs, and sends no cancel.
#[tokio::test]
async fn a_drop_cancel_never_reaches_another_call_1014() {
    let srv = server();
    let mut c = AsyncConnection::connect(&srv.opts()).await.unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(100), c.query("SELECT late")).await.is_err());
    assert!(tokio::time::timeout(Duration::from_millis(1), c.query("SELECT b")).await.is_err());
    tokio::time::sleep(Duration::from_millis(100)).await;   // the drop threads ran
    assert_eq!(srv.cancels.load(Ordering::SeqCst), 1, "only A may be cancelled");
    let r = c.query("SELECT c").await.unwrap().unwrap();
    assert_eq!(r.rows[0][0].as_deref(), Some("c"));
    assert_eq!(srv.sent(), ["SELECT late", "SELECT c"]);
}
