package smartwire

import (
	"errors"
	"net"
	"time"
)

// PR #1034 review M1: no cancel after the full answer.
//
// A context (the caller context or the session setting query_timeout) can
// end while the caller still reads rows. Then the server may already have
// sent the whole answer, 'Z' included, and the session is idle (in a
// transaction or not). On NPS a cancel request to an idle-in-transaction
// session aborts the transaction and puts an 'E' after the 'Z' (Python
// issue #1025, seen live on NPS 11.2). The caller sees success, and the next
// statement or COMMIT fails.
//
// The rule: the driver sends the cancel only when it must wait for the
// server. When the context ends, the watchCancel goroutine sends the cancel
// at once only if the reader waits in a socket read. Otherwise it sets
// cancelWake and waits. The next socket read of the statement first takes
// the bytes that are already there without a wait (cancelProbeWait). Only
// when no byte is there does it wake the goroutine, which then sends the
// cancel. When the reader reads the 'Z' first, setRespOpen clears
// cancelWake and no cancel goes out.
//
// A small race stays, as in every PostgreSQL client: the server can send
// its 'Z' in the same instant that the cancel goes out.

// cancelProbeWait is the longest time that a read waits for bytes that may
// already be on the way before the driver decides that it must wait for
// the server. A past deadline is not usable: Go then fails the read before
// it looks at the socket.
var cancelProbeWait = 5 * time.Millisecond

// readSock reads the answer of a statement from the socket. All reads of
// the NPS response reader go through it, so that the watchCancel goroutine
// knows when the reader waits for the server.
func (cn *conn) readSock(p []byte) (int, error) {
	cn.cancelMu.Lock()
	pending := cn.cancelWake != nil
	cn.cancelMu.Unlock()
	if pending {
		// A context ended and no cancel went out yet. Take the bytes that
		// are already here: they can hold the rest of the answer up to 'Z'.
		// No other read deadline is active now: the drain deadline is set
		// only after a cancel is sent.
		_ = cn.c.SetReadDeadline(time.Now().Add(cancelProbeWait))
		n, err := cn.c.Read(p)
		_ = cn.c.SetReadDeadline(time.Time{})
		if n > 0 {
			if isTimeout(err) {
				err = nil
			}
			return n, err
		}
		if err != nil && !isTimeout(err) {
			return n, err
		}
	}
	cn.cancelMu.Lock()
	cn.sockWaiting = true
	if w := cn.cancelWake; w != nil {
		// No byte is here: the statement still runs on the server. Let
		// the watchCancel goroutine send the cancel now.
		cn.cancelWake = nil
		close(w)
	}
	cn.cancelMu.Unlock()
	n, err := cn.c.Read(p)
	cn.cancelMu.Lock()
	cn.sockWaiting = false
	cn.cancelMu.Unlock()
	return n, err
}

// cancelNowOrWait is the decision of the watchCancel goroutine when its
// context ends. It returns run=false when no statement runs. Otherwise it
// returns a nil wake when the reader waits in a socket read now (send the
// cancel at once), or a wake channel that readSock closes when the reader
// must wait for the server.
func (cn *conn) cancelNowOrWait() (run bool, wake chan struct{}) {
	cn.cancelMu.Lock()
	defer cn.cancelMu.Unlock()
	if !cn.stmtRunning.Load() {
		return false, nil
	}
	if cn.sockWaiting {
		return true, nil
	}
	wake = make(chan struct{})
	cn.cancelWake = wake
	return true, wake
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

func isTimeout(err error) bool {
	var ne net.Error
	return err != nil && errors.As(err, &ne) && ne.Timeout()
}
