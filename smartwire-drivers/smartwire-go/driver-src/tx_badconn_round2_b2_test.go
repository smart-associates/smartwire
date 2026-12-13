package smartwire

// Review 2 of PR #1113, NOTE 3: Transaction on a *sql.DB takes one pooled
// connection and calls BeginTx on it. database/sql retries a BeginTx of a
// *sql.DB on driver.ErrBadConn, but not a BeginTx of a *sql.Conn. So the
// block retries once itself, and only when nothing of the block was sent.

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"strings"
	"sync"
	"testing"
)

// seqConnector hands out the scripted connections in order.
type seqConnector struct {
	mu    sync.Mutex
	conns []*conn
	n     int
}

func (s *seqConnector) Connect(context.Context) (driver.Conn, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.n >= len(s.conns) {
		return nil, errors.New("seqConnector: no more connections")
	}
	cn := s.conns[s.n]
	s.n++
	return cn, nil
}
func (*seqConnector) Driver() driver.Driver { return &Driver{} }

// badConn is a connection that the driver already marked bad: begin
// returns driver.ErrBadConn and sends nothing.
func badConn() (*conn, *feedConn) {
	cn, fc := scriptedConn()
	cn.bad = true
	return cn, fc
}

func TestTransactionRetriesBeginOnBadConn_B2R2(t *testing.T) {
	bad, badFc := badConn()
	good, goodFc := scriptedConn(wireTagReady("BEGIN"), wireTagReady("INSERT 0 1"), wireTagReady("COMMIT"))
	db := sql.OpenDB(&seqConnector{conns: []*conn{bad, good}})
	defer db.Close()
	calls := 0
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		calls++
		_, err := tx.Exec("INSERT INTO t VALUES (1)")
		return err
	})
	if err != nil {
		t.Fatalf("Transaction: %v, want a retry on a fresh connection", err)
	}
	if calls != 1 {
		t.Fatalf("fn ran %d times, want 1", calls)
	}
	// Only the terminate message 'X' of Close may go out on it.
	if w := sent(badFc); strings.Contains(w, "BEGIN") || strings.Contains(w, "INSERT") {
		t.Fatalf("the bad connection sent %q", w)
	}
	if w := sent(goodFc); !strings.Contains(w, "BEGIN") || !strings.Contains(w, "INSERT") || !strings.Contains(w, "COMMIT") {
		t.Fatalf("the fresh connection sent %q", w)
	}
}

// One retry only: two bad connections give driver.ErrBadConn, and fn
// never runs.
func TestTransactionRetriesBeginOnlyOnce_B2R2(t *testing.T) {
	b1, _ := badConn()
	b2, _ := badConn()
	good, goodFc := scriptedConn(wireTagReady("BEGIN"), wireTagReady("COMMIT"))
	db := sql.OpenDB(&seqConnector{conns: []*conn{b1, b2, good}})
	defer db.Close()
	calls := 0
	err := Transaction(context.Background(), db, nil, func(*sql.Tx) error { calls++; return nil })
	if !errors.Is(err, driver.ErrBadConn) {
		t.Fatalf("Transaction: %v, want driver.ErrBadConn after one retry", err)
	}
	if calls != 0 || strings.Contains(sent(goodFc), "BEGIN") {
		t.Fatalf("fn ran %d times, third connection sent %q", calls, sent(goodFc))
	}
}

// A bad connection after fn sent statements is never retried: the work of
// fn must not run twice.
func TestTransactionNoRetryAfterFnSent_B2R2(t *testing.T) {
	good, _ := scriptedConn(wireTagReady("BEGIN"), wireTagReady("INSERT 0 1"), wireTagReady("ROLLBACK"))
	other, otherFc := scriptedConn(wireTagReady("BEGIN"), wireTagReady("INSERT 0 1"), wireTagReady("COMMIT"))
	db := sql.OpenDB(&seqConnector{conns: []*conn{good, other}})
	defer db.Close()
	calls := 0
	err := Transaction(context.Background(), db, nil, func(tx *sql.Tx) error {
		calls++
		if _, err := tx.Exec("INSERT INTO t VALUES (1)"); err != nil {
			return err
		}
		return driver.ErrBadConn
	})
	if !errors.Is(err, driver.ErrBadConn) || calls != 1 {
		t.Fatalf("Transaction: %v after %d calls, want driver.ErrBadConn after 1 call", err, calls)
	}
	if w := sent(otherFc); strings.Contains(w, "BEGIN") {
		t.Fatalf("a second connection sent %q", w)
	}
}
