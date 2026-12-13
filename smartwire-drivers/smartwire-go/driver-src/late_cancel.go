package smartwire

import (
	"database/sql/driver"
	"errors"
	"fmt"
	"net"
	"sync"
	"time"
)

// PR #1034 review M1: no cancel after the full answer, and a bounded wait.
//
// A context (the caller context or the session setting query_timeout) can
// end while the caller still reads rows. Then the server may already have
// sent the whole answer, 'Z' included, and the session is idle (in a
// transaction or not). On NPS a cancel request to an idle-in-transaction
// session aborts the transaction and puts an 'E' after the 'Z' (Python
// issue #1025, seen live on NPS 11.2). The caller sees success, and the next
// statement or COMMIT fails.
//
// The rule. When the context ends, the watchCancel goroutine sends the
// cancel at once if the reader waits in a socket read, if a cancel already
// went out for this statement, or if an external-table load sends a file
// (the reader does not read then). Otherwise the cancel waits, and the
// reader takes the bytes that are already there. The cancel goes out at
// the first of these events:
//
//   - a read finds no byte within cancelProbeWait (5 ms): the reader must
//     wait for the server, so the statement still runs;
//   - the reader got lateCancelMaxBytes (8 MiB) since the context ended
//     and no 'Z': more than the socket buffers can hold, so the server
//     still sends (review 2 M1: a server that streams faster than the
//     caller reads never let a read find no byte);
//   - the reader was busy for lateCancelMaxRead (1 s) since the context
//     ended and no 'Z' came: a server that keeps sending (rows, or NOTICE
//     messages of a loop) does not extend the timeout. Busy time is the
//     time inside the reads plus each gap between two reads that is
//     shorter than lateCancelCallerGap (10 ms). A longer gap is the
//     caller's own work with a row and does not count, so a caller that
//     holds the rows of a complete answer gets no cancel.
//   - a read deadline cannot be set (a connection without deadlines, such
//     as an SSH tunnel): the reader cannot take bytes without a wait;
//   - review 3: lateCancelHardCap (30 s) passed since the context ended.
//     A timer of the watchCancel goroutine sends the cancel, whether the
//     reader reads or not. The rules above cannot see a caller that takes
//     long with each row (its time is a gap of more than 10 ms, and the
//     server keeps the socket buffer full, so each probe finds bytes),
//     nor a caller that stops to call Next and does not close the rows.
//
// When the reader reads the 'Z' first, setRespOpen makes the waiting
// cancel void. A small race stays, as in every PostgreSQL client: the
// server can send its 'Z' in the same instant that the cancel goes out.
//
// After the cancel went out, the next Next reads the rest of the answer to
// 'Z' at the speed of the driver and ends the rows with an error (57014,
// or the server error). The drain deadline (cancelDrainTimeout) starts at
// the next socket read of the reader, so a caller that comes back late
// keeps its connection. A second cancel goes out only to a reader that
// drains and has no 'Z' at half its drain deadline.
//
// A cancel at the hard cap (or in the race above) can reach the server
// after a complete answer. In a transaction, NPS then aborts the
// transaction and sends an unsolicited 'E' ("Query was cancelled") and
// 'Z'; outside a transaction it sends nothing (both measured live on NPS
// 11.2). The driver counts such cancels (noteLateAnswers). Before the
// next statement goes out, readLateAnswers reads the 'E' and 'Z': the
// transaction is marked failed, the statement fails with SQLSTATE 57014
// and is not sent. COMMIT sends ROLLBACK and fails with SQLSTATE 40000
// (rolled back, never committed); its text names the late cancel. The
// connection is never closed for it. It is never silent.

// cancelProbeWait is the longest time that a read waits for bytes that may
// already be on the way before the driver decides that it must wait for
// the server. A past deadline is not usable: Go then fails the read before
// it looks at the socket.
var cancelProbeWait = 5 * time.Millisecond

// lateCancelHardCap, lateCancelMaxBytes and lateCancelMaxRead bound the
// wait of a cancel (see the rule above). 8 MiB is more than the receive buffer of Linux (6 MiB
// at most by default), macOS and Windows.
var (
	lateCancelHardCap         = 30 * time.Second
	lateCancelMaxBytes  int64 = 8 << 20
	lateCancelMaxRead         = time.Second
	lateCancelCallerGap       = 10 * time.Millisecond
)

// readSock reads the answer of a statement from the socket. All reads of
// the NPS response reader go through it, so that the watchCancel goroutine
// knows when the reader waits for the server.
func (cn *conn) readSock(p []byte) (int, error) {
	if cn.lateProbeAllowed() {
		n, err, done := cn.probeRead(p)
		if done {
			return n, err
		}
	}
	cn.cancelMu.Lock()
	if cn.drainPending {
		// Review 3: a cancel went out while the caller did not read. The
		// drain deadline starts now, so a caller that comes back late
		// still reads the answer to 'Z'.
		cn.startDrainLocked(time.Now())
	}
	cn.sockWaiting = true
	cn.releaseCancelLocked()
	cn.cancelMu.Unlock()
	n, err := cn.c.Read(p)
	cn.cancelMu.Lock()
	cn.sockWaiting = false
	cn.cancelMu.Unlock()
	return n, err
}

// lateProbeAllowed tells whether a cancel waits and is still inside its
// bounds. Out of the bounds, the caller goes to the blocking read, which
// releases the cancel.
func (cn *conn) lateProbeAllowed() bool {
	cn.cancelMu.Lock()
	defer cn.cancelMu.Unlock()
	if cn.cancelWake == nil {
		return false
	}
	if cn.lateBytes >= lateCancelMaxBytes || cn.lateRead >= lateCancelMaxRead {
		elog.Infoln(chopPath(funName()), "the deadline passed and the answer did not reach 'Z' within the read bounds: sending the cancel request")
		return false
	}
	return true
}

// probeRead reads the bytes that are already here, with a short read
// deadline. done is false when no byte came: the reader must then wait
// for the server.
func (cn *conn) probeRead(p []byte) (n int, err error, done bool) {
	cn.cancelMu.Lock()
	start := time.Now()
	if !cn.lateLast.IsZero() {
		if gap := start.Sub(cn.lateLast); gap < lateCancelCallerGap {
			cn.lateRead += gap
		}
	}
	derr := cn.c.SetReadDeadline(start.Add(cancelProbeWait))
	cn.cancelMu.Unlock()
	if derr != nil {
		// Review 2 M3: without a read deadline the probe can block for
		// ever, and the cancel never goes out. Send it at once.
		elog.Infoln(chopPath(funName()), "the connection has no read deadline (", derr.Error(), "): sending the cancel request at once")
		return 0, nil, false
	}
	n, err = cn.c.Read(p)
	cn.cancelMu.Lock()
	cn.lateLast = time.Now()
	took := cn.lateLast.Sub(start)
	// Review 2 S1: put back the deadline in force (a drain deadline of a
	// cancel that another watcher sent, or the deadline of rollbackWithin).
	_ = cn.c.SetReadDeadline(cn.sockDeadline)
	cn.lateBytes += int64(n)
	cn.lateRead += took
	cn.cancelMu.Unlock()
	if n > 0 {
		if isTimeout(err) {
			err = nil
		}
		return n, err, true
	}
	if err != nil && !isTimeout(err) {
		return n, err, true
	}
	return 0, nil, false
}

// releaseCancelLocked lets a waiting cancel go out. cancelMu is held.
func (cn *conn) releaseCancelLocked() {
	if w := cn.cancelWake; w != nil {
		cn.cancelWake = nil
		close(w)
	}
}

// cancelNowOrWait is the decision of the watchCancel goroutine when its
// context ends. It returns run=false when no statement runs. Otherwise it
// returns a nil wake when the cancel must go out at once, or a wake
// channel that closes when the cancel must go out. Two watchers (the
// transaction context and the statement context) share one wake.
func (cn *conn) cancelNowOrWait() (run bool, wake chan struct{}) {
	cn.cancelMu.Lock()
	defer cn.cancelMu.Unlock()
	if !cn.stmtRunning.Load() || cn.rollingBack.Load() {
		return false, nil
	}
	if cn.sockWaiting || cn.cancelSent || cn.extLoading {
		return true, nil
	}
	if cn.cancelWake == nil {
		cn.cancelWake = make(chan struct{})
		cn.lateBytes, cn.lateRead, cn.lateLast = 0, 0, time.Time{}
	}
	return true, cn.cancelWake
}

// claimCancel tells the watcher whether it sends the cancel request: only
// while the statement runs, and only the first watcher of the statement.
// Review 2 S1: one cancel per statement, so a second watcher never sends a
// cancel that can arrive after the 'Z'.
//
// Review 3: claimCancel also starts the drain deadline. When the reader
// waits in a socket read, or an external-table load sends a file, the
// deadline starts at once. When the caller does its own work (a slow
// caller, or a caller that stopped to call Next), the deadline starts at
// the next socket read of the reader: a caller that comes back after
// cancelDrainTimeout still reads the answer, and the connection stays in
// step. gen identifies the statement for the retry (cancelRetryDue).
func (cn *conn) claimCancel() (gen uint64, ok bool) {
	cn.cancelMu.Lock()
	defer cn.cancelMu.Unlock()
	if !cn.stmtRunning.Load() || cn.cancelSent || cn.rollingBack.Load() {
		return 0, false
	}
	cn.cancelSent = true
	cn.cancelsSent++
	cn.cancelInFlight++
	cn.releaseCancelLocked()
	if cn.sockWaiting || cn.extLoading {
		cn.startDrainLocked(time.Now())
	} else {
		cn.drainPending = true
	}
	return cn.cancelGen, true
}

// startDrainLocked starts the drain deadline of a cancel. cancelMu is held.
func (cn *conn) startDrainLocked(now time.Time) {
	cn.drainPending = false
	cn.drainFrom = now
	cn.sockDeadline = now.Add(cancelDrainTimeout)
	_ = cn.c.SetDeadline(cn.sockDeadline)
}

// cancelRetryDue tells the watcher of statement gen what to do at half the
// drain deadline (F2 addendum 4: a cancel can be lost). Review 3: only a
// reader that drains gets the second cancel, at half of ITS drain
// deadline. A caller that does not read gets no second cancel: the server
// may have finished, and each cancel to an idle transaction adds one more
// late answer. wait > 0 means: ask again after wait.
func (cn *conn) cancelRetryDue(gen uint64) (wait time.Duration, send bool) {
	cn.cancelMu.Lock()
	defer cn.cancelMu.Unlock()
	if !cn.stmtRunning.Load() || gen != cn.cancelGen {
		return 0, false
	}
	half := cancelDrainTimeout / 2
	if cn.drainPending {
		return half, false
	}
	if since := time.Since(cn.drainFrom); since < half {
		return half - since, false
	}
	cn.cancelsSent++
	cn.cancelInFlight++
	return 0, true
}

// cancelDone records that one cancel request of cancelInFlight ended.
func (cn *conn) cancelDone() {
	cn.cancelMu.Lock()
	if cn.cancelInFlight > 0 {
		cn.cancelInFlight--
	}
	if cn.cancelInFlight == 0 && cn.cancelIdle != nil {
		cn.cancelIdle.Broadcast()
	}
	cn.cancelMu.Unlock()
}

// cancelWentOut tells whether a cancel went out for the running statement.
func (cn *conn) cancelWentOut() bool {
	cn.cancelMu.Lock()
	defer cn.cancelMu.Unlock()
	return cn.stmtRunning.Load() && cn.cancelSent
}

// errCancelledRows is the error of Next after a cancel went out for the
// statement (review 3). The driver reads the rest of the answer to 'Z' at
// once and discards its rows: a slow caller that took each row would need
// longer than the drain deadline. A server error in the rest wins.
func errCancelledRows() error {
	return &Error{Severity: "ERROR", Code: "57014",
		Message: "the statement was cancelled because its context or query_timeout ended; the driver discarded the rest of its rows"}
}

// lateAnswerWait is the longest time that the next statement waits for the
// answer of a late cancel request (readLateAnswers): 0.5 s, as section
// 9.10.1 of docs/session-settings.md gives. The server applied the cancel
// before the driver continued (the cancel socket closed), so the answer is
// normally already there.
var lateAnswerWait = 500 * time.Millisecond

// noteLateAnswers runs at the 'Z' of a statement. sent is the number of
// cancel requests of the statement. In a transaction, each cancel that the
// answer did not use (no "Query was cancelled" error in it) reaches an
// idle session: NPS then aborts the transaction and sends an unsolicited
// 'E' and 'Z' (measured live on NPS 11.2). Outside a transaction NPS sends
// nothing.
func (cn *conn) noteLateAnswers(sent int, stmtErr error) {
	if sent == 0 || !cn.isInTransaction() {
		return
	}
	if isQueryCancelled(stmtErr) {
		sent--
	}
	cn.lateAnswers += sent
}

func isQueryCancelled(err error) bool {
	var e *Error
	return errors.As(err, &e) && e.Code == "57014"
}

// readLateAnswers runs before the next statement is sent (startStatement).
// It reads the unsolicited answers of late cancels (noteLateAnswers), so
// that the next statement reads its own answer. The 'E' of such an answer
// marks the transaction failed (nextRespMsg1). The result is that error:
// the transaction is lost, and the caller must see it. The connection
// stays open and in step.
func (cn *conn) readLateAnswers() error {
	want := cn.lateAnswers
	cn.lateAnswers = 0
	if want == 0 || !cn.isInTransaction() {
		return nil
	}
	// A retry decided before the 'Z' can still be on the way.
	cn.cancelMu.Lock()
	for cn.cancelInFlight > 0 {
		if cn.cancelIdle == nil {
			cn.cancelIdle = sync.NewCond(&cn.cancelMu)
		}
		cn.cancelIdle.Wait()
	}
	cn.cancelMu.Unlock()
	var first error
	for i := 0; i < want; i++ {
		got, err := cn.peekAnswer(lateAnswerWait)
		if err != nil {
			return err
		}
		if !got {
			break
		}
		// respOpen, not setRespOpen: stmtRunning stays false, so no watcher
		// sends a cancel to this answer.
		cn.respOpen = true
		cn.setSockDeadline(time.Now().Add(cancelDrainTimeout))
		derr := cn.drainResponse()
		cn.setSockDeadline(time.Time{})
		if cn.bad {
			return driver.ErrBadConn
		}
		if derr == nil {
			continue
		}
		elog.Fatalf(chopPath(funName()), "a late cancel request reached the server after the answer of the statement and aborted the transaction: %v", derr)
		if first == nil {
			first = fmt.Errorf("pq: a cancel request of an earlier statement (its context or query_timeout ended) reached the server after the answer and aborted the transaction; roll back: %w", derr)
		}
	}
	return first
}

// peekAnswer reads the first byte of an unsolicited answer, with a read
// deadline of wait. got is false when no byte came.
func (cn *conn) peekAnswer(wait time.Duration) (got bool, err error) {
	cn.cancelMu.Lock()
	derr := cn.c.SetReadDeadline(time.Now().Add(wait))
	cn.cancelMu.Unlock()
	if derr != nil {
		// A connection without deadlines (M3) cannot look without a wait
		// that has no end. The check is not possible there.
		elog.Fatalf(chopPath(funName()), "the connection has no read deadline (%v): the driver cannot check for the answer of a late cancel request", derr)
		return false, nil
	}
	var b [1]byte
	n, rerr := cn.c.Read(b[:])
	cn.cancelMu.Lock()
	_ = cn.c.SetReadDeadline(cn.sockDeadline)
	cn.cancelMu.Unlock()
	if n == 1 {
		cn.peeked, cn.peekByte = true, b[0]
		return true, nil
	}
	if rerr == nil || isTimeout(rerr) {
		return false, nil
	}
	cn.markDeadOnReadError(rerr)
	cn.bad = true
	return false, driver.ErrBadConn
}

// dropCancelWake removes wake when the statement ended without a wait for
// the server, so that a later statement never sends a stale cancel.
func (cn *conn) dropCancelWake(wake chan struct{}) {
	cn.cancelMu.Lock()
	if cn.cancelWake == wake {
		cn.cancelWake = nil
	}
	cn.cancelMu.Unlock()
}

// setSockDeadline sets the read and write deadline of the socket and
// records it, so that a probe read can put it back.
func (cn *conn) setSockDeadline(t time.Time) {
	cn.cancelMu.Lock()
	cn.sockDeadline = t
	_ = cn.c.SetDeadline(t)
	cn.cancelMu.Unlock()
}

// setExtLoading marks the time in which an external-table load sends a
// file. Review 2 M2: the reader does not read then, so a waiting cancel
// would wait for the whole file. It goes out at once.
func (cn *conn) setExtLoading(on bool) {
	cn.cancelMu.Lock()
	cn.extLoading = on
	if on {
		cn.releaseCancelLocked()
	}
	cn.cancelMu.Unlock()
}

func isTimeout(err error) bool {
	var ne net.Error
	return err != nil && errors.As(err, &ne) && ne.Timeout()
}
