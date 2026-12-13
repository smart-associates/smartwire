package smartwire

// Review 2 of PR #1113, finding B1: the COMMIT and ROLLBACK check of
// Transaction (port rule 10) applies only to the statements of the caller.
// The driver's own COMMIT and ROLLBACK must go out while fn runs: a ctx
// that ends inside fn makes database/sql roll back at once (Tx.awaitDone),
// and fn may call tx.Commit or tx.Rollback through the Go API.

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

// signalConn is a feedConn that closes rolled when the driver writes a
// ROLLBACK. The lock keeps the race detector quiet: the ROLLBACK of
// Tx.awaitDone runs on another goroutine.
type signalConn struct {
	*feedConn
	mu     sync.Mutex
	rolled chan struct{}
	once   sync.Once
}

func (s *signalConn) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	n, err := s.feedConn.Write(p)
	if bytes.Contains(p, []byte("ROLLBACK")) {
		s.once.Do(func() { close(s.rolled) })
	}
	return n, err
}

// SetDeadline is a no-op: the ctx watcher sets and clears the socket
// deadline after the cancel.
func (s *signalConn) SetDeadline(time.Time) error { return nil }

func (s *signalConn) text() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.feedConn.written.String()
}

func signalDB(t *testing.T, parts ...[]byte) (*sql.DB, *conn, *signalConn) {
	t.Helper()
	cn, fc := scriptedConn(parts...)
	sc := &signalConn{feedConn: fc, rolled: make(chan struct{})}
	cn.c = sc
	db := sql.OpenDB(scriptedConnector{cn})
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { db.Close() })
	return db, cn, sc
}

// connState reads the state of the driver connection under the lock of
// database/sql.
func connState(t *testing.T, c *sql.Conn) (bad, inTx, block bool) {
	t.Helper()
	if err := c.Raw(func(dc any) error {
		cn := dc.(*conn)
		bad, inTx, block = cn.bad, cn.isInTransaction(), cn.txBlock
		return nil
	}); err != nil {
		t.Fatalf("Raw: %v", err)
	}
	return
}

func cancelInsideFn(t *testing.T, db TxBeginner, sc *signalConn) error {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	return Transaction(ctx, db, nil, func(tx *sql.Tx) error {
		cancel()
		// database/sql rolls back on its own goroutine when ctx ends.
		select {
		case <-sc.rolled:
		case <-time.After(3 * time.Second):
			t.Error("no ROLLBACK went out within 3 s after the ctx ended")
		}
		return ctx.Err()
	})
}

// A *sql.Conn: the ROLLBACK goes out, the connection stays good, and the
// same *sql.Conn runs the next query.
func TestTransactionCtxCancelInsideFnRollsBackOnConn_B2R2(t *testing.T) {
	db, _, sc := signalDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"), wireSelect("A", "1"), wireReady())
	c, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := cancelInsideFn(t, c, sc); !errors.Is(err, context.Canceled) {
		t.Fatalf("Transaction: %v, want context.Canceled", err)
	}
	if bad, inTx, block := connState(t, c); bad || inTx || block {
		t.Fatalf("after the block: bad=%v inTx=%v block=%v, want all false", bad, inTx, block)
	}
	var v int
	if err := c.QueryRowContext(context.Background(), "SELECT 1").Scan(&v); err != nil || v != 1 {
		t.Fatalf("query on the same conn: %v %d", err, v)
	}
	if w := sc.text(); strings.Count(w, "ROLLBACK") != 1 || strings.Contains(w, "COMMIT") {
		t.Fatalf("sent %q: want one ROLLBACK and no COMMIT", w)
	}
}

// A *sql.DB: the pooled connection stays in the pool and runs the next
// query.
func TestTransactionCtxCancelInsideFnRollsBackOnDB_B2R2(t *testing.T) {
	db, cn, sc := signalDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"), wireSelect("A", "1"), wireReady())
	if err := cancelInsideFn(t, db, sc); !errors.Is(err, context.Canceled) {
		t.Fatalf("Transaction: %v, want context.Canceled", err)
	}
	var v int
	if err := db.QueryRow("SELECT 1").Scan(&v); err != nil || v != 1 {
		t.Fatalf("query after the block: %v %d", err, v)
	}
	if cn.bad || cn.txBlock {
		t.Fatalf("bad=%v block=%v, want false", cn.bad, cn.txBlock)
	}
	if st := db.Stats(); st.OpenConnections != 1 {
		t.Fatalf("open connections %d: the block closed the connection", st.OpenConnections)
	}
}

// fn calls tx.Rollback: the ROLLBACK goes out. The end of the block then
// finds the transaction done and says so (sql.ErrTxDone), never a success.
func TestTransactionFnCallsTxRollback_B2R2(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
	var rerr error
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		rerr = tx.Rollback()
		return nil
	})
	if rerr != nil {
		t.Fatalf("tx.Rollback inside fn: %v", rerr)
	}
	if !errors.Is(err, sql.ErrTxDone) {
		t.Fatalf("Transaction: %v, want sql.ErrTxDone", err)
	}
	if w := sent(fc); strings.Count(w, "ROLLBACK") != 1 || strings.Contains(w, "COMMIT") {
		t.Fatalf("sent %q", w)
	}
}

// fn calls tx.Commit: the COMMIT goes out, and the block sends no second
// COMMIT.
func TestTransactionFnCallsTxCommit_B2R2(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("COMMIT"))
	var cerr error
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		cerr = tx.Commit()
		return nil
	})
	if cerr != nil {
		t.Fatalf("tx.Commit inside fn: %v", cerr)
	}
	if !errors.Is(err, sql.ErrTxDone) {
		t.Fatalf("Transaction: %v, want sql.ErrTxDone", err)
	}
	if w := sent(fc); strings.Count(w, "COMMIT") != 1 || strings.Contains(w, "ROLLBACK") {
		t.Fatalf("sent %q", w)
	}
}

// The caller's COMMIT as SQL text stays refused on every entry point:
// Exec, Query, Prepare, a statement with arguments, and the *sql.Conn of
// the block.
func TestTransactionRefusesCallerCommitOnEveryEntry_B2R2(t *testing.T) {
	cases := map[string]func(c *sql.Conn, tx *sql.Tx) error{
		"tx.Exec": func(_ *sql.Conn, tx *sql.Tx) error { _, err := tx.Exec("COMMIT"); return err },
		"tx.Exec args": func(_ *sql.Conn, tx *sql.Tx) error {
			_, err := tx.Exec("INSERT INTO t VALUES (?); COMMIT", 1)
			return err
		},
		"tx.Query": func(_ *sql.Conn, tx *sql.Tx) error {
			r, err := tx.Query("ROLLBACK")
			if err == nil {
				r.Close()
			}
			return err
		},
		"tx.Query args": func(_ *sql.Conn, tx *sql.Tx) error {
			r, err := tx.Query("SELECT ?; END", 1)
			if err == nil {
				r.Close()
			}
			return err
		},
		"tx.Prepare": func(_ *sql.Conn, tx *sql.Tx) error {
			// A text that starts with SELECT gets the ANALYZE describe at
			// Prepare, so the check must run before it.
			s, err := tx.Prepare("SELECT 1; ABORT")
			if err == nil {
				_, err = s.Exec()
			}
			return err
		},
		"conn.Exec": func(c *sql.Conn, _ *sql.Tx) error {
			_, err := c.ExecContext(context.Background(), "COMMIT")
			return err
		},
	}
	for name, run := range cases {
		db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
		c, err := db.Conn(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		err = Transaction(context.Background(), c, nil, func(tx *sql.Tx) error { return run(c, tx) })
		c.Close()
		if !errors.Is(err, ErrTransactionControl) {
			t.Errorf("%s: %v, want ErrTransactionControl", name, err)
			continue
		}
		if w := sent(fc); strings.Count(w, "ROLLBACK") != 1 || strings.Contains(w, "COMMIT") || strings.Contains(w, "INSERT") || strings.Contains(w, "ABORT") || strings.Contains(w, "END") {
			t.Errorf("%s: sent %q, want only BEGIN and the block's ROLLBACK", name, w)
		}
	}
}

// A statement prepared before the block and run inside it is checked
// too: the check runs on the text that goes out.
func TestTransactionRefusesStatementPreparedBefore_B2R2(t *testing.T) {
	db, fc := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
	c, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	// Prepare with no ANALYZE describe (no answer is scripted for it).
	var st *stmt
	if err := c.Raw(func(dc any) error {
		st = &stmt{cn: dc.(*conn), query: "COMMIT"}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	err = Transaction(context.Background(), c, nil, func(*sql.Tx) error {
		return c.Raw(func(any) error { _, err := st.Exec(nil); return err })
	})
	if !errors.Is(err, ErrTransactionControl) {
		t.Fatalf("stmt.Exec: %v, want ErrTransactionControl", err)
	}
	db2, fc2 := scriptedDB(t, wireTagReady("BEGIN"), wireTagReady("ROLLBACK"))
	c2, err := db2.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer c2.Close()
	err = Transaction(context.Background(), c2, nil, func(*sql.Tx) error {
		return c2.Raw(func(dc any) error {
			_, err := (&stmt{cn: dc.(*conn), query: "ROLLBACK"}).Query(nil)
			return err
		})
	})
	if !errors.Is(err, ErrTransactionControl) {
		t.Fatalf("stmt.Query: %v, want ErrTransactionControl", err)
	}
	if w := sent(fc) + sent(fc2); strings.Contains(w, "COMMIT") || strings.Count(w, "ROLLBACK") != 2 {
		t.Fatalf("sent %q", w)
	}
}
