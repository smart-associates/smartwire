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

// Implement the "QueryerContext" interface
func (cn *conn) QueryContext(ctx context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	list := make([]driver.Value, len(args))
	for i, nv := range args {
		list[i] = nv.Value
	}
	finish := cn.watchCancel(ctx)
	r, err := cn.query(query, list)
	err = withCtxErr(ctx, err)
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

	if finish := cn.watchCancel(ctx); finish != nil {
		defer finish()
	}

	res, err := cn.Exec(query, list)
	return res, withCtxErr(ctx, err)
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
				if !cn.stmtRunning.Load() {
					finished <- struct{}{}
					return
				}
				_ = cn.c.SetDeadline(time.Now().Add(cancelDrainTimeout))
				cn.sendCancel()
				// F2 addendum 4: a cancel can be lost (sent before the
				// backend starts the query, or ignored). If 'Z' has not
				// come at half the drain deadline, send it once more.
				// The connection closes only at the full deadline.
				retry := time.NewTimer(cancelDrainTimeout / 2)
				defer retry.Stop()
				select {
				case finished <- struct{}{}:
					return
				case <-retry.C:
				}
				if cn.stmtRunning.Load() {
					elog.Infoln(chopPath(funName()), "no answer at half the drain deadline: sending the cancel request again")
					cn.sendCancel()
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
					_ = cn.c.SetDeadline(time.Time{})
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
