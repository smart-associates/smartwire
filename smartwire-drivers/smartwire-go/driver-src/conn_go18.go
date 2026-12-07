package smartwire

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"io/ioutil"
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
func (cn *conn) BeginTx(ctx context.Context, opts driver.TxOptions) (driver.Tx, error) {
	var mode string

	switch sql.IsolationLevel(opts.Isolation) {
	case sql.LevelDefault:
		// Don't touch mode: use the server's default
	case sql.LevelReadUncommitted:
		mode = " ISOLATION LEVEL READ UNCOMMITTED"
	case sql.LevelReadCommitted:
		mode = " ISOLATION LEVEL READ COMMITTED"
	case sql.LevelRepeatableRead:
		mode = " ISOLATION LEVEL REPEATABLE READ"
	case sql.LevelSerializable:
		mode = " ISOLATION LEVEL SERIALIZABLE"
	default:
		return nil, fmt.Errorf("pq: isolation level not supported: %d", opts.Isolation)
	}

	if opts.ReadOnly {
		mode += " READ ONLY"
	} else {
		mode += " READ WRITE"
	}

	tx, err := cn.begin(mode)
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
				// GH #152, coordinator rules F and F2: the statement is
				// interrupted. The read in progress (or the drain in
				// rows.Close) may run to 'Z' for cancelDrainTimeout at most:
				// NPS 7.2 restarts when a client closes its socket while a
				// query runs. If the answer is not read to 'Z' by then, the
				// read fails and finish closes the connection, so the rest
				// of this answer is never read as the answer of the next
				// query. The server cancel below does not reach NPS yet:
				// the driver does not keep the cancel key (#182, #188).
				_ = cn.c.SetDeadline(time.Now().Add(cancelDrainTimeout))
				// At this point the function level context is canceled,
				// so it must not be used for the additional network
				// request to cancel the query.
				// Create a new context to pass into the dial.
				ctxCancel, cancel := context.WithTimeout(context.Background(), time.Second*10)
				defer cancel()

				_ = cn.cancel(ctxCancel)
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
					cn.respOpen = false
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

func (cn *conn) cancel(ctx context.Context) error {
	c, err := dial(ctx, cn.dialer, cn.opts)
	if err != nil {
		return err
	}
	defer c.Close()

	{
		can := conn{
			c: c,
		}
		err = can.ssl(cn.opts)
		if err != nil {
			return err
		}

		w := can.writeBuf(0)
		w.int32(80877102) // cancel request code
		w.int32(cn.processID)
		w.int32(cn.secretKey)

		if err := can.sendStartupPacket(w); err != nil {
			return err
		}
	}

	// Read until EOF to ensure that the server received the cancel.
	{
		_, err := io.Copy(ioutil.Discard, c)
		return err
	}
}
