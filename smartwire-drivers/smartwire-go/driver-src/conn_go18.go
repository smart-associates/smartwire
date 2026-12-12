package smartwire

import (
	"context"
	"crypto/tls"
	"database/sql"
	"database/sql/driver"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"time"
)

// errQueryTimeout is the cause of a context that the session setting
// query_timeout made (#979).
var errQueryTimeout = errors.New("query_timeout expired")

// withQueryTimeout applies the session setting query_timeout (#979, docs
// section 7 and 9.6.1): a statement gets a deadline, and the cancel of
// #182 and #188 stops it on the server. A context with an earlier deadline
// keeps it. When the server sent no cancel key, the statement fails before
// it is sent: a timeout is never left unenforced in silence.
//
// The timer covers the statement and the fetch of its rows: it runs until
// rows.Close. When it expires, the driver sends the cancel only while it
// must wait for the server (late_cancel.go, PR #1034 review M1). When the
// whole answer up to 'Z' already came, no cancel goes out, and the caller
// reads the rest of the rows with no error.
func (cn *conn) withQueryTimeout(ctx context.Context) (context.Context, context.CancelFunc, error) {
	if cn.queryTimeout <= 0 {
		return ctx, func() {}, nil
	}
	if !cn.haveCancelKey {
		return nil, nil, fmterrorf("query_timeout is set but the server sent no cancel key, so the driver cannot enforce it")
	}
	if dl, ok := ctx.Deadline(); ok && time.Until(dl) <= cn.queryTimeout {
		return ctx, func() {}, nil
	}
	c, cancel := context.WithTimeoutCause(ctx, cn.queryTimeout, errQueryTimeout)
	return c, cancel, nil
}

// timeoutErr names the query timeout when it ended the statement.
func (cn *conn) timeoutErr(ctx context.Context, err error) error {
	if err == nil || err == io.EOF || ctx == nil || !errors.Is(context.Cause(ctx), errQueryTimeout) {
		return err
	}
	return fmt.Errorf("pq: the query timeout of %v (session setting query_timeout) expired, and the driver cancelled the statement: %w", cn.queryTimeout, err)
}

// Implement the "QueryerContext" interface
func (cn *conn) QueryContext(ctx context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	list := make([]driver.Value, len(args))
	for i, nv := range args {
		list[i] = nv.Value
	}
	ctx, stopTimeout, terr := cn.withQueryTimeout(ctx)
	if terr != nil {
		return nil, terr
	}
	finish := cn.watchCancel(ctx)
	if finish == nil {
		finish = func() {}
	}
	inner := finish
	finish = func() { inner(); stopTimeout() }
	r, err := cn.query(query, list)
	err = cn.timeoutErr(ctx, withCtxErr(ctx, err))
	if err == nil && r == nil {
		// GH #152: never hand database/sql a nil Rows (it panicked here).
		err = fmterrorf("no result for the query")
	}
	if err != nil {
		if finish != nil {
			finish()
		}
		return nil, err
	}
	r.finish = finish
	r.ctx = ctx
	return r, nil
}

// Implement the "ExecerContext" interface
func (cn *conn) ExecContext(ctx context.Context, query string, args []driver.NamedValue) (driver.Result, error) {
	list := make([]driver.Value, len(args))
	for i, nv := range args {
		list[i] = nv.Value
	}

	ctx, stopTimeout, terr := cn.withQueryTimeout(ctx)
	if terr != nil {
		return nil, terr
	}
	defer stopTimeout()
	if finish := cn.watchCancel(ctx); finish != nil {
		defer finish()
	}

	res, err := cn.Exec(query, list)
	return res, cn.timeoutErr(ctx, withCtxErr(ctx, err))
}

// stmtQuery interpolates the arguments of a prepared statement into its
// text, with the same safe literal boundary as stmt.execQuery.
func (st *stmt) stmtQuery(args []driver.NamedValue) (string, error) {
	if len(args) != len(st.paramTyps) {
		return "", elog.Fatalf(chopPath(funName()), "got %d parameters but the statement requires %d", len(args), len(st.paramTyps))
	}
	list := make([]driver.Value, len(args))
	for i, nv := range args {
		list[i] = nv.Value
	}
	query, err := nzInterpolate(st.query, list)
	if err != nil {
		return "", elog.Fatalf(chopPath(funName()), "%s", err.Error())
	}
	return query, nil
}

// QueryContext and ExecContext of a prepared statement (#979). Without them
// database/sql checks the context only before the call, so a prepared
// statement ignored a cancel and the session setting query_timeout in
// silence. They run the interpolated text through the connection, which
// applies the timeout and the cancel of #182 and #188.
func (st *stmt) QueryContext(ctx context.Context, args []driver.NamedValue) (driver.Rows, error) {
	if st.cn.bad {
		return nil, driver.ErrBadConn
	}
	query, err := st.stmtQuery(args)
	if err != nil {
		return nil, err
	}
	return st.cn.QueryContext(ctx, query, nil)
}

func (st *stmt) ExecContext(ctx context.Context, args []driver.NamedValue) (driver.Result, error) {
	if st.cn.bad {
		return nil, driver.ErrBadConn
	}
	query, err := st.stmtQuery(args)
	if err != nil {
		return nil, err
	}
	return st.cn.ExecContext(ctx, query, nil)
}

// Implement the "ConnBeginTx" interface
//
// Isolation: NPS runs every transaction as SERIALIZABLE and has no
// ISOLATION LEVEL clause (BEGIN ISOLATION LEVEL ... is a syntax error). The
// driver accepts the four ANSI levels and the default, and the server gives
// SERIALIZABLE, the strictest level, for each of them. Other levels are an
// error.
//
// ReadOnly: NPS has no BEGIN READ ONLY either, but it accepts SET
// TRANSACTION READ ONLY inside the transaction and then refuses writes
// (GH #429). The driver sends it after BEGIN. Before #429 the driver built
// the mode and then dropped it, so a "read-only" transaction could write.
func (cn *conn) BeginTx(ctx context.Context, opts driver.TxOptions) (driver.Tx, error) {
	switch sql.IsolationLevel(opts.Isolation) {
	case sql.LevelDefault, sql.LevelReadUncommitted, sql.LevelReadCommitted,
		sql.LevelRepeatableRead, sql.LevelSerializable:
	default:
		return nil, fmt.Errorf("pq: isolation level not supported: %d", opts.Isolation)
	}

	tx, err := cn.begin(opts.ReadOnly)
	if err != nil {
		return nil, err
	}
	cn.txnFinish = cn.watchCancel(ctx)
	return tx, nil
}

func (cn *conn) Ping(ctx context.Context) error {
	if finish := cn.watchCancel(ctx); finish != nil {
		defer finish()
	}
	// GH #152: in a failed transaction the driver refuses every statement
	// but ROLLBACK. The connection is alive, so do not report it as bad.
	if cn.txnStatus == txnStatusInFailedTransaction {
		return nil
	}
	rows, err := cn.simpleQuery("SELECT 'smartwire ping test';")
	if err != nil {
		return driver.ErrBadConn // https://golang.org/pkg/database/sql/driver/#Pinger
	}
	if err := rows.Close(); err != nil {
		return driver.ErrBadConn
	}
	return nil
}

// cancelDrainTimeout is the time that an interrupted statement may take to
// read its answer to 'Z' before the connection is closed (rule F2).
var cancelDrainTimeout = 10 * time.Second

// withCtxErr makes an error of a statement whose context ended wrap the
// context error too, so that errors.Is(err, context.Canceled) and
// errors.Is(err, context.DeadlineExceeded) are true (GH #152 review).
func withCtxErr(ctx context.Context, err error) error {
	if err == nil || err == io.EOF || ctx == nil {
		return err
	}
	cerr := ctx.Err()
	if cerr == nil || errors.Is(err, cerr) {
		return err
	}
	return fmt.Errorf("%w: %w", cerr, err)
}

func (cn *conn) watchCancel(ctx context.Context) func() {
	if done := ctx.Done(); done != nil {
		finished := make(chan struct{})
		go func() {
			select {
			case <-done:
				// #188 and rule F2, in this order: (1) ask the server to
				// cancel the running statement, (2) let the read in progress
				// (or the drain in rows.Close) run to 'Z' for at most
				// cancelDrainTimeout, (3) only then, in finish, close the
				// connection if the answer did not reach 'Z'. NPS 7.2
				// restarts when a client closes its socket while a query
				// runs. Nothing is sent when no statement runs (a
				// transaction context that ends between statements), so a
				// cancel never reaches a later statement on purpose.
				run, wake := cn.cancelNowOrWait()
				if !run {
					finished <- struct{}{}
					return
				}
				if wake != nil {
					// PR #1034 review M1 (late_cancel.go): the reader does
					// not wait for the server now. The whole answer can be
					// here already, and a late cancel aborts an idle
					// transaction on NPS. Send the cancel only when the
					// reader must wait for the server. Review 3: or at the
					// latest lateCancelHardCap after the context ended. A
					// caller that takes long with each row, or stops to
					// read and does not close the rows, never makes the
					// reader wait, so only this timer ends the statement.
					hardCap := time.NewTimer(lateCancelHardCap)
					select {
					case <-wake:
					case <-hardCap.C:
						elog.Infoln(chopPath(funName()), "the answer did not reach 'Z' within", lateCancelHardCap, "after the context ended: sending the cancel request")
					case <-finished:
						// The answer reached 'Z', or the rows were closed,
						// with no wait for the server: no cancel, no
						// deadline, the connection stays in step.
						hardCap.Stop()
						cn.dropCancelWake(wake)
						return
					}
					hardCap.Stop()
				}
				gen, claimed := cn.claimCancel()
				if !claimed {
					// The statement ended, or the other watcher of this
					// statement (transaction and statement context) sent
					// the cancel: no second cancel (review 2 S1).
					finished <- struct{}{}
					return
				}
				// claimCancel started the drain deadline, or the next
				// socket read of the reader starts it (review 3).
				cn.sendCancel()
				cn.cancelDone()
				// F2 addendum 4: a cancel can be lost (sent before the
				// backend starts the query, or ignored). If 'Z' has not
				// come at half the drain deadline, send it once more.
				// The connection closes only at the full deadline.
				retry := time.NewTimer(cancelDrainTimeout / 2)
				defer retry.Stop()
				for {
					select {
					case finished <- struct{}{}:
						return
					case <-retry.C:
					}
					wait, again := cn.cancelRetryDue(gen)
					if wait > 0 {
						retry.Reset(wait)
						continue
					}
					if again {
						elog.Infoln(chopPath(funName()), "no answer at half the drain deadline: sending the cancel request again")
						cn.sendCancel()
						cn.cancelDone()
					}
					break
				}
				finished <- struct{}{}
			case <-finished:
			}
		}()
		return func() {
			select {
			case <-finished:
				// The context ended while the statement ran. If its answer
				// was read to 'Z', the connection is in step: remove the
				// deadline. Otherwise close the connection and forget its
				// transaction state.
				if cn.bad || cn.respOpen {
					cn.bad = true
					cn.setRespOpen(false)
					cn.txnStatus = txnStatusIdle
					_ = cn.c.Close()
				} else {
					cn.setSockDeadline(time.Time{})
				}
			case finished <- struct{}{}:
			}
		}
	}
	return nil
}

// cancelDialTimeout limits the connect of the cancel socket.
var cancelDialTimeout = 5 * time.Second

// cancelRequest is the 16-byte NPS (PostgreSQL) CancelRequest: int32 16,
// int32 80877102, int32 pid, int32 key, big-endian.
func cancelRequest(pid, key int) []byte {
	b := make([]byte, 16)
	binary.BigEndian.PutUint32(b[0:], 16)
	binary.BigEndian.PutUint32(b[4:], 80877102)
	binary.BigEndian.PutUint32(b[8:], uint32(int32(pid)))
	binary.BigEndian.PutUint32(b[12:], uint32(int32(key)))
	return b
}

// cancel asks the server to stop the running statement of this connection
// (#182). It opens a new TCP connection to the same host and port, sends the
// CancelRequest with the key of the 'K' message, and closes it; the server
// sends no reply. The request goes in plaintext also on a TLS session: NPS
// sets up TLS only inside its own handshake, and a TLS-first cancel socket
// hangs (docs/session-settings.md, section 7). Before, the driver started
// TLS on the cancel socket and sent zero keys.
func (cn *conn) cancel() error {
	if !cn.haveCancelKey {
		return fmterrorf("the server sent no cancel key (BackendKeyData), so the statement cannot be cancelled")
	}
	if _, isTLS := cn.c.(*tls.Conn); isTLS && cn.tlsCancelWarned.CompareAndSwap(false, true) {
		elog.Fatalf(chopPath(funName()), "this TLS session sends its cancel request in plaintext (NPS has no TLS cancel); "+
			"an observer on the network can learn the cancel key and cancel statements of this session, but cannot read data")
	}
	nw, addr := cn.cancelAddr()
	// F2 addendum 3: ONE deadline covers the dial, the write and the EOF
	// read, so the cancel cannot use up the drain deadline.
	deadline := time.Now().Add(cancelDialTimeout)
	var c net.Conn
	var err error
	if cn.dialer == nil {
		c, err = net.DialTimeout(nw, addr, time.Until(deadline))
	} else if d, ok := cn.dialer.(DialerContext); ok {
		ctx, stop := context.WithDeadline(context.Background(), deadline)
		defer stop()
		c, err = d.DialContext(ctx, nw, addr)
	} else {
		c, err = cn.dialer.DialTimeout(nw, addr, time.Until(deadline))
	}
	if err != nil {
		return err
	}
	defer c.Close()
	_ = c.SetDeadline(deadline)
	if _, err = c.Write(cancelRequest(cn.processID, cn.secretKey)); err != nil {
		return err
	}
	// F2 addendum 2: the server closes the cancel socket after it has
	// applied the cancel. Wait for that close (as libpq does) before the
	// caller may send its next statement, or a late cancel can stop the
	// NEXT statement. The same deadline bounds the wait.
	if _, err = io.Copy(io.Discard, c); err != nil {
		return fmterrorf("the server did not close the cancel socket within %v: %v", cancelDialTimeout, err)
	}
	return nil
}
