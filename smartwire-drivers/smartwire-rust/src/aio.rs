//! (#1014) The async client: [`AsyncConnection`] and [`RowStream`], behind
//! the cargo feature `tokio`.
//!
//! # Design
//!
//! Each `AsyncConnection` owns one OS thread (named `smartwire-conn`). That
//! thread holds the [`Connection`] and runs the calls one after the other,
//! with the SAME protocol, encoding, TLS, Kerberos, external-table, cancel
//! and transaction code as the sync client: there is no second copy of the
//! protocol. The async side only sends a call to that thread and awaits the
//! answer on a channel, so no executor thread ever blocks on the network.
//! The crate uses only the channels of tokio (no runtime), so it works
//! under any executor. The cost is one thread per open connection.
//!
//! # Cancel, timeout and drop
//!
//! - [`AsyncConnection::set_query_timeout`] is the timeout of the sync
//!   client: on expiry the driver sends a cancel request, reads the answer
//!   to its 'Z' within one drain deadline, and the call fails with 57014.
//!   It never closes the socket under a running query (NPS 7.2 restarts).
//! - [`AsyncConnection::cancel_handle`] gives a [`CancelHandle`];
//!   [`CancelHandle::cancel_async`] sends the cancel request without
//!   blocking the executor.
//! - A call future that is dropped while its call runs (for example by
//!   `tokio::time::timeout` or `select!`) cancels that call: the driver
//!   sends a cancel request, and the connection thread reads the answer to
//!   its 'Z', so the connection stays usable. The cancel goes only to the
//!   call of that future, and never after the answer is complete ('Z'
//!   read), so it cannot reach the next call or an idle session in a
//!   transaction (#1025 class). A future dropped before its call started
//!   makes the call never run.
//! - A [`RowStream`] that is dropped before its last row reads the rest
//!   of the answer and drops it (#816), with no cancel, as the sync
//!   [`crate::QueryIter`] does. Cancel it first with
//!   [`RowStream::cancel_handle`] to stop a long answer fast.

use std::marker::PhantomData;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc as smpsc, Arc, Mutex};
use std::task::{Context, Poll};

use tokio::sync::{mpsc, oneshot};

use crate::{CancelHandle, Column, ConnectOpts, Connection, CsvFormat, Error, LoadOptions, LoadResult, Result, Rows,
            StatementResult, TlsInfo, Value};

/// The rows that a [`RowStream`] keeps between the connection thread and
/// the consumer. When the consumer is slower, the connection thread stops
/// reading the socket, and the server waits: memory stays bounded.
pub const STREAM_BUFFER_ROWS: usize = 64;

/// A call: it runs on the connection, then gives the reply thunk. The
/// connection thread updates the shared state BEFORE it runs the thunk, so
/// a caller that has the reply (and a pool checkin after it) never sees
/// the state of the call before.
type Reply = Box<dyn FnOnce() + Send>;
type Job = Box<dyn FnOnce(&mut Connection) -> Reply + Send>;
fn no_reply() -> Reply { Box::new(|| {}) }

/// One call on its way to the connection thread.
struct Call {
    id: u64,
    /// The future of this call was dropped: when the call has not started
    /// yet, it must not run.
    abandoned: Arc<AtomicBool>,
    job: Job,
}

/// What the connection thread shares with the async side.
#[derive(Default)]
struct Shared {
    /// The id of the call that runs on the connection thread; 0 when none.
    /// A drop-cancel holds this lock while it sends, and the thread takes
    /// it at the start and the end of each call: so a cancel can only
    /// reach the call of the dropped future.
    running: Mutex<u64>,
    /// The state after the last call, for the sync `has_broken` of bb8.
    closed: AtomicBool,
    dirty: AtomicBool,
    in_tx: AtomicBool,
    /// Calls sent and not yet finished (a dropped call can still run).
    busy: std::sync::atomic::AtomicUsize,
}

impl Shared {
    fn running(&self) -> std::sync::MutexGuard<'_, u64> { self.running.lock().unwrap_or_else(|p| p.into_inner()) }
}

/// The connection thread: run each call in order, then close the
/// connection when the async side is gone. The last call has read its
/// answer to 'Z' before the drop, so the close never cuts a query.
fn serve(mut conn: Connection, rx: smpsc::Receiver<Call>, shared: Arc<Shared>) {
    while let Ok(call) = rx.recv() {
        {
            let mut r = shared.running();
            if call.abandoned.load(Ordering::SeqCst) {
                shared.busy.fetch_sub(1, Ordering::SeqCst);
                continue;
            }
            *r = call.id;
        }
        let job = call.job;
        let reply = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| job(&mut conn)));
        let ok = reply.is_ok();
        // Waits for a drop-cancel that is being sent for this call.
        *shared.running() = 0;
        shared.closed.store(conn.is_closed() || !ok, Ordering::SeqCst);
        shared.dirty.store(conn.session_changed(), Ordering::SeqCst);
        shared.in_tx.store(conn.in_transaction(), Ordering::SeqCst);
        shared.busy.fetch_sub(1, Ordering::SeqCst);
        if let Ok(reply) = reply { reply(); }
        // A panic in a call leaves the state of the connection unknown.
        if !ok { break; }
    }
}

/// Cancels the call of a dropped future: see the module notes.
struct CancelOnDrop {
    shared: Arc<Shared>,
    cancel: Option<CancelHandle>,
    abandoned: Arc<AtomicBool>,
    id: u64,
    armed: bool,
}

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        if !self.armed { return; }
        self.abandoned.store(true, Ordering::SeqCst);
        let (shared, cancel, id) = (self.shared.clone(), self.cancel.clone(), self.id);
        // The cancel request connects and waits for EOF (at most 5 s): it
        // runs on its own thread, never on an executor thread.
        let _ = std::thread::Builder::new().name("smartwire-cancel".into()).spawn(move || {
            let r = shared.running();
            if *r == id {
                if let Some(h) = cancel {
                    // CancelHandle sends only while a statement of this
                    // call runs and its answer is not complete.
                    if let Err(e) = h.cancel() {
                        eprintln!("WARNING: smartwire: the cancel of a dropped call failed: {}", e.message());
                    }
                }
            }
            drop(r);
        });
    }
}

/// An async connection to an NPS appliance; see the module notes.
///
/// ```no_run
/// # async fn f() -> smartwire_rs::Result<()> {
/// use smartwire_rs::{AsyncConnection, ConnectOpts};
/// let mut conn = AsyncConnection::connect(&ConnectOpts::new("nps-host", "DEV", "admin", "pw")).await?;
/// let rows = conn.query("SELECT 1").await?;
/// let mut stream = conn.query_stream("SELECT id FROM big_table").await?;
/// while let Some(row) = stream.next().await {
///     println!("{:?}", row?[0]);
/// }
/// # Ok(()) }
/// ```
pub struct AsyncConnection {
    tx: Option<smpsc::Sender<Call>>,
    next_id: u64,
    shared: Arc<Shared>,
    cancel: Option<CancelHandle>,
    done: Option<oneshot::Receiver<()>>,
}

fn thread_gone() -> Error { Error::new("connection closed: the connection thread has ended") }

impl AsyncConnection {
    /// Connect; see [`Connection::connect`]. The connect runs on the new
    /// connection thread. A dropped connect future lets that thread close
    /// the new session after its login (no statement runs then).
    pub async fn connect(opts: &ConnectOpts) -> Result<AsyncConnection> {
        let opts = opts.clone();
        let (ready_tx, ready_rx) = oneshot::channel::<Result<Option<CancelHandle>>>();
        let (tx, rx) = smpsc::channel::<Call>();
        let (done_tx, done_rx) = oneshot::channel::<()>();
        let shared = Arc::new(Shared::default());
        let sh = shared.clone();
        std::thread::Builder::new().name("smartwire-conn".into()).spawn(move || {
            match Connection::connect(&opts) {
                Ok(conn) => {
                    if ready_tx.send(Ok(conn.cancel_handle())).is_ok() { serve(conn, rx, sh); }
                }
                Err(e) => { let _ = ready_tx.send(Err(e)); }
            }
            let _ = done_tx.send(());
        }).map_err(|e| Error::new(format!("cannot start the connection thread: {e}")))?;
        let cancel = ready_rx.await.map_err(|_| thread_gone())??;
        Ok(AsyncConnection { tx: Some(tx), next_id: 0, shared, cancel, done: Some(done_rx) })
    }

    /// Run `f` on the connection thread with the sync [`Connection`], and
    /// give its result. Every sync capability is available this way, for
    /// example `conn.interact(|c| c.tls_info().cloned()).await`. Do not
    /// block in `f` on something else: the connection runs one call at a
    /// time. A dropped future cancels the running statement of `f`.
    pub async fn interact<R, F>(&mut self, f: F) -> Result<R>
    where R: Send + 'static, F: FnOnce(&mut Connection) -> R + Send + 'static {
        let tx = self.tx.as_ref().ok_or_else(thread_gone)?;
        self.next_id += 1;
        let id = self.next_id;
        let (rtx, rrx) = oneshot::channel();
        let abandoned = Arc::new(AtomicBool::new(false));
        self.shared.busy.fetch_add(1, Ordering::SeqCst);
        let call = Call { id, abandoned: abandoned.clone(), job: Box::new(move |c| {
            let r = f(c);
            Box::new(move || { let _ = rtx.send(r); }) as Reply
        }) };
        if tx.send(call).is_err() {
            self.shared.busy.fetch_sub(1, Ordering::SeqCst);
            return Err(thread_gone());
        }
        let mut guard = CancelOnDrop { shared: self.shared.clone(), cancel: self.cancel.clone(), abandoned, id, armed: true };
        let r = rrx.await;
        guard.armed = false;
        r.map_err(|_| Error::new("the connection thread ended during the call; the connection is closed"))
    }

    /// See [`Connection::query`].
    pub async fn query(&mut self, sql: &str) -> Result<Option<Rows>> {
        let sql = sql.to_string();
        self.interact(move |c| c.query(&sql)).await?
    }
    /// See [`Connection::query_all`].
    pub async fn query_all(&mut self, sql: &str) -> Result<Vec<StatementResult>> {
        let sql = sql.to_string();
        self.interact(move |c| c.query_all(&sql)).await?
    }
    /// See [`Connection::execute`].
    pub async fn execute(&mut self, sql: &str) -> Result<i64> {
        let sql = sql.to_string();
        self.interact(move |c| c.execute(&sql)).await?
    }
    /// See [`Connection::query_params`].
    pub async fn query_params(&mut self, sql: &str, params: &[Value]) -> Result<Option<Rows>> {
        let (sql, p) = (sql.to_string(), params.to_vec());
        self.interact(move |c| c.query_params(&sql, &p)).await?
    }
    /// See [`Connection::execute_params`].
    pub async fn execute_params(&mut self, sql: &str, params: &[Value]) -> Result<i64> {
        let (sql, p) = (sql.to_string(), params.to_vec());
        self.interact(move |c| c.execute_params(&sql, &p)).await?
    }
    /// See [`Connection::execute_batch`].
    pub async fn execute_batch<P: AsRef<[Value]>>(&mut self, sql: &str, param_sets: &[P]) -> Result<Vec<i64>> {
        let sql = sql.to_string();
        let sets: Vec<Vec<Value>> = param_sets.iter().map(|p| p.as_ref().to_vec()).collect();
        self.interact(move |c| c.execute_batch(&sql, &sets)).await?
    }
    /// (CATALOG-AND-LOAD.md 7) See [`Connection::load_rows`]. The rows are
    /// copied to the connection thread, which runs the same load code as
    /// the sync client.
    pub async fn load_rows<R: AsRef<[Value]>>(&mut self, table: &str, rows: &[R], opts: &LoadOptions)
        -> Result<LoadResult> {
        let (table, opts) = (table.to_string(), opts.clone());
        let rows: Vec<Vec<Value>> = rows.iter().map(|r| r.as_ref().to_vec()).collect();
        self.interact(move |c| c.load_rows(&table, &rows, &opts)).await?
    }
    /// See [`Connection::load_maps`].
    pub async fn load_maps<K: AsRef<str>, R: AsRef<[(K, Value)]>>(&mut self, table: &str, rows: &[R], opts: &LoadOptions)
        -> Result<LoadResult> {
        let (table, opts) = (table.to_string(), opts.clone());
        let rows: Vec<Vec<(String, Value)>> = rows.iter()
            .map(|r| r.as_ref().iter().map(|(k, v)| (k.as_ref().to_string(), v.clone())).collect()).collect();
        self.interact(move |c| c.load_maps(&table, &rows, &opts)).await?
    }
    /// See [`Connection::load_csv`].
    pub async fn load_csv(&mut self, table: &str, path: impl AsRef<std::path::Path>, format: &CsvFormat,
                          opts: &LoadOptions) -> Result<LoadResult> {
        let (table, path, format, opts) = (table.to_string(), path.as_ref().to_path_buf(), format.clone(), opts.clone());
        self.interact(move |c| c.load_csv(&table, &path, &format, &opts)).await?
    }
    /// See [`Connection::begin`].
    pub async fn begin(&mut self) -> Result<()> { self.interact(|c| c.begin()).await? }
    /// See [`Connection::commit`].
    pub async fn commit(&mut self) -> Result<()> { self.interact(|c| c.commit()).await? }
    /// See [`Connection::rollback`].
    pub async fn rollback(&mut self) -> Result<()> { self.interact(|c| c.rollback()).await? }
    /// See [`Connection::in_transaction`].
    pub async fn in_transaction(&mut self) -> Result<bool> { self.interact(|c| c.in_transaction()).await }
    /// See [`Connection::transaction_failed`].
    pub async fn transaction_failed(&mut self) -> Result<bool> { self.interact(|c| c.transaction_failed()).await }
    /// See [`Connection::notices`].
    pub async fn notices(&mut self) -> Result<Vec<String>> { self.interact(|c| c.notices().to_vec()).await }
    /// See [`Connection::take_partial_results`].
    pub async fn take_partial_results(&mut self) -> Result<Vec<StatementResult>> {
        self.interact(|c| c.take_partial_results()).await
    }
    /// See [`Connection::last_update_count`].
    pub async fn last_update_count(&mut self) -> Result<i64> { self.interact(|c| c.last_update_count).await }
    /// See [`Connection::tls_info`].
    pub async fn tls_info(&mut self) -> Result<Option<TlsInfo>> { self.interact(|c| c.tls_info().cloned()).await }
    /// See [`Connection::set_query_timeout`]: the timeout of every later call.
    pub async fn set_query_timeout(&mut self, timeout: Option<std::time::Duration>) -> Result<()> {
        self.interact(move |c| c.set_query_timeout(timeout)).await
    }
    /// See [`Connection::query_timeout`].
    pub async fn query_timeout(&mut self) -> Result<Option<std::time::Duration>> {
        self.interact(|c| c.query_timeout()).await
    }
    /// See [`Connection::set_drain_timeout`].
    pub async fn set_drain_timeout(&mut self, d: std::time::Duration) -> Result<()> {
        self.interact(move |c| c.set_drain_timeout(d)).await?
    }
    /// See [`Connection::mark_session_dirty`].
    pub async fn mark_session_dirty(&mut self) -> Result<()> { self.interact(|c| c.mark_session_dirty()).await }
    /// See [`Connection::recycle`]: the checkin rules of a pool.
    pub async fn recycle(&mut self) -> Result<()> { self.interact(|c| c.recycle()).await? }
    /// See [`Connection::ping`]: the health check of a pool checkout.
    pub async fn ping(&mut self) -> Result<()> { self.interact(|c| c.ping()).await? }

    /// (#1014) Queue [`Connection::recycle`] on the connection thread and
    /// return at once (for a pool checkin hook that cannot await). It runs
    /// before any later call. When it fails, it closes the connection, so
    /// the next call or health check fails. False when the thread is gone.
    pub fn recycle_in_order(&mut self) -> bool {
        let Some(tx) = self.tx.as_ref() else { return false; };
        self.next_id += 1;
        self.shared.busy.fetch_add(1, Ordering::SeqCst);
        let job: Job = Box::new(|c| {
            if let Err(e) = c.recycle() {
                if !c.is_closed() && !c.session_changed() {
                    eprintln!("WARNING: smartwire: the checkin reset failed: {}", e.message());
                }
                // Discard: a closed connection fails the next health check.
                if !c.is_closed() { c.close_for_pool(); }
            }
            no_reply()
        });
        let call = Call { id: self.next_id, abandoned: Arc::new(AtomicBool::new(false)), job };
        if tx.send(call).is_err() { self.shared.busy.fetch_sub(1, Ordering::SeqCst); return false; }
        true
    }

    /// A handle that cancels the running statement of this connection from
    /// any task or thread. `None` when the server sent no BackendKeyData.
    pub fn cancel_handle(&self) -> Option<CancelHandle> { self.cancel.clone() }

    /// True when the connection is closed, as known after the last call
    /// that ended (it does not wait for a call that runs).
    pub fn is_closed(&self) -> bool { self.tx.is_none() || self.shared.closed.load(Ordering::SeqCst) }
    /// True when a statement changed the session, as known after the last
    /// call that ended; see [`Connection::session_changed`].
    pub fn session_changed(&self) -> bool { self.shared.dirty.load(Ordering::SeqCst) }
    /// True while a call that was sent has not ended (also the call of a
    /// dropped future).
    pub fn is_busy(&self) -> bool { self.shared.busy.load(Ordering::SeqCst) > 0 }

    /// (#816) Run a query and stream its rows, as [`Connection::query_iter`]
    /// does. At most [`STREAM_BUFFER_ROWS`] rows wait between the socket and
    /// you; then the driver stops reading and the server waits. A drop
    /// before the last row reads the rest and drops it (no cancel, no
    /// close). The stream borrows the connection, so no other call can
    /// start while it lives.
    pub async fn query_stream(&mut self, sql: &str) -> Result<RowStream<'_>> {
        let sql = sql.to_string();
        let (head_tx, head_rx) = oneshot::channel::<Result<Vec<Column>>>();
        let (row_tx, row_rx) = mpsc::channel::<Result<Vec<Option<String>>>>(STREAM_BUFFER_ROWS);
        // The rows come on the channel; the future of interact() ends when
        // the whole answer was read. A stream must not cancel on drop, so it
        // does not await that future in a guard: it sends the call itself.
        let tx = self.tx.as_ref().ok_or_else(thread_gone)?;
        self.next_id += 1;
        self.shared.busy.fetch_add(1, Ordering::SeqCst);
        let job: Job = Box::new(move |c| {
            let mut it = match c.query_iter(&sql) {
                Ok(it) => it,
                Err(e) => { let _ = head_tx.send(Err(e)); return no_reply(); }
            };
            let _ = head_tx.send(Ok(it.columns().to_vec()));
            for item in it.by_ref() {
                // blocking_send waits while the buffer is full: this is the
                // bound on memory. It fails when the stream was dropped: the
                // drop of `it` below then drains the rest (#816).
                if row_tx.blocking_send(item).is_err() { break; }
            }
            drop(it);
            no_reply()
        });
        let call = Call { id: self.next_id, abandoned: Arc::new(AtomicBool::new(false)), job };
        if tx.send(call).is_err() {
            self.shared.busy.fetch_sub(1, Ordering::SeqCst);
            return Err(thread_gone());
        }
        let columns = head_rx.await.map_err(|_| Error::new("the connection thread ended during the call"))??;
        Ok(RowStream { rx: row_rx, columns, cancel: self.cancel.clone(), _conn: PhantomData })
    }

    /// Close the connection and wait until its thread has ended. A call
    /// that still runs (of a dropped future) reads its answer to 'Z'
    /// first. A plain drop does the same without the wait.
    pub async fn close(mut self) {
        self.tx = None;
        if let Some(d) = self.done.take() { let _ = d.await; }
    }
}

/// The rows of one query, read as you consume them; see
/// [`AsyncConnection::query_stream`]. Each item is one row in the text
/// form of [`Rows::rows`]. It implements `futures_core::Stream`.
pub struct RowStream<'a> {
    rx: mpsc::Receiver<Result<Vec<Option<String>>>>,
    columns: Vec<Column>,
    cancel: Option<CancelHandle>,
    _conn: PhantomData<&'a mut AsyncConnection>,
}

impl RowStream<'_> {
    /// The columns of the result set; empty for a statement with no rows.
    pub fn columns(&self) -> &[Column] { &self.columns }
    /// The next row; `None` after the last row or after an error item.
    pub async fn next(&mut self) -> Option<Result<Vec<Option<String>>>> { self.rx.recv().await }
    /// A handle that cancels this query. Cancel, then drop the stream, to
    /// stop a long answer without a read of all its rows.
    pub fn cancel_handle(&self) -> Option<CancelHandle> { self.cancel.clone() }
    /// Read the rest of the answer, drop its rows, and give the outcome:
    /// the error of the statement, if the rest had one.
    pub async fn finish(mut self) -> Result<()> {
        let mut last = Ok(());
        while let Some(item) = self.rx.recv().await {
            if let Err(e) = item { last = Err(e); }
        }
        last
    }
}

impl futures_core::Stream for RowStream<'_> {
    type Item = Result<Vec<Option<String>>>;
    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.rx.poll_recv(cx)
    }
}

impl CancelHandle {
    /// [`CancelHandle::cancel`] without a block of the executor: the
    /// request runs on its own thread, and this awaits its outcome.
    pub async fn cancel_async(&self) -> Result<bool> {
        let h = self.clone();
        let (tx, rx) = oneshot::channel();
        std::thread::Builder::new().name("smartwire-cancel".into())
            .spawn(move || { let _ = tx.send(h.cancel()); })
            .map_err(|e| Error::new(format!("cannot start the cancel thread: {e}")))?;
        rx.await.map_err(|_| Error::new("the cancel thread ended without an answer"))?
    }
}

#[cfg(test)]
mod tests;
