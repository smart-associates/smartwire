package smartwire

import (
	"errors"
	"net"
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
//     as an SSH tunnel): the reader cannot take bytes without a wait.
//
// When the reader reads the 'Z' first, setRespOpen makes the waiting
// cancel void. A small race stays, as in every PostgreSQL client: the
// server can send its 'Z' in the same instant that the cancel goes out.

// cancelProbeWait is the longest time that a read waits for bytes that may
// already be on the way before the driver decides that it must wait for
// the server. A past deadline is not usable: Go then fails the read before
// it looks at the socket.
var cancelProbeWait = 5 * time.Millisecond

// lateCancelMaxBytes and lateCancelMaxRead bound the wait of a cancel (see
// the rule above). 8 MiB is more than the receive buffer of Linux (6 MiB
// at most by default), macOS and Windows.
var (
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
	if !cn.stmtRunning.Load() {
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
func (cn *conn) claimCancel() bool {
	cn.cancelMu.Lock()
	defer cn.cancelMu.Unlock()
	if !cn.stmtRunning.Load() || cn.cancelSent {
		return false
	}
	cn.cancelSent = true
	cn.releaseCancelLocked()
	return true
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
