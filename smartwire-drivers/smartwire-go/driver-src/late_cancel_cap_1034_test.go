package smartwire

// Offline tests of the third review of PR #1034 (late_cancel.go). A held
// cancel goes out at the latest lateCancelHardCap after the context ended,
// also when the caller takes long with each row or stops to read. A late
// cancel that reaches an idle transaction fails the transaction visibly,
// and the connection stays in step. No appliance.

import (
	"bufio"
	"context"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// shortCap1034 makes the hard cap short for one test.
func shortCap1034(t *testing.T, d time.Duration) {
	old := lateCancelHardCap
	lateCancelHardCap = d
	t.Cleanup(func() { lateCancelHardCap = old })
}

// capServer1034 is a fake NPS server on TCP. It gives each query text that
// the driver sends to serve on the queries channel, and each cancel
// request on cancelled. got returns the query texts in their order.
type capServer1034 struct {
	mu   sync.Mutex
	seen []string
}

func (s *capServer1034) got() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.seen...)
}

func capConn1034(t *testing.T, serve func(s net.Conn, queries <-chan string, cancelled <-chan struct{})) (*conn, *atomic.Int32, *capServer1034) {
	t.Helper()
	elog.Initialize("OFF", "", "")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	rec := &capServer1034{}
	cancelled := make(chan struct{}, 8)
	srvDone := make(chan struct{})
	go func() {
		s, err := ln.Accept()
		if err != nil {
			return
		}
		defer s.Close()
		s.(*net.TCPConn).SetWriteBuffer(32 << 10)
		queries := make(chan string, 16)
		go func() {
			// A query is 'P', a 4-byte command number and the text with a
			// closing zero byte.
			defer close(queries)
			br := bufio.NewReader(s)
			for {
				if _, err := br.Discard(5); err != nil {
					return
				}
				q, err := br.ReadString(0)
				if err != nil {
					return
				}
				q = strings.TrimSuffix(q, "\x00")
				rec.mu.Lock()
				rec.seen = append(rec.seen, q)
				rec.mu.Unlock()
				queries <- q
			}
		}()
		serve(s, queries, cancelled)
		<-srvDone
	}()
	t.Cleanup(func() { close(srvDone) })
	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	c.(*net.TCPConn).SetReadBuffer(32 << 10)
	cn := &conn{c: c, opts: values{}, processID: 5, secretKey: 6, haveCancelKey: true}
	cancels := new(atomic.Int32)
	cn.dialer = pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		b := make([]byte, 16)
		io.ReadFull(c, b)
		cancels.Add(1)
		select {
		case cancelled <- struct{}{}:
		default:
		}
	}}
	return cn, cancels, rec
}

// answer1034 answers the simple statements of the tests after the first
// statement.
func answer1034(s net.Conn, q string) {
	switch {
	case strings.HasPrefix(q, "SELECT 1"):
		s.Write(wireJoin(wirePortal(), wireRowDesc("ONE"), wireDataRow("1"), wireTag("SELECT 1"), wireReady()))
	case strings.HasPrefix(q, "INSERT"):
		s.Write(wireTagReady("INSERT 0 1"))
	default:
		head, _, _ := strings.Cut(q, " ")
		s.Write(wireTagReady(head))
	}
}

// streamUntilCancel1034 sends rows until a cancel request comes, then the
// 'E' and 'Z' of a cancelled query. A full socket buffer blocks the
// writes, as on a real server. After the cancel it answers each query.
func streamUntilCancel1034(stop <-chan struct{}) func(s net.Conn, queries <-chan string, cancelled <-chan struct{}) {
	return func(s net.Conn, queries <-chan string, cancelled <-chan struct{}) {
		<-queries
		s.Write(wireJoin(wirePortal(), wireRowDesc("A")))
		row := wireDataRow("1234567890")
		batch := wireJoin(row, row, row, row, row, row, row, row)
		for {
			select {
			case <-cancelled:
				s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
				for q := range queries {
					answer1034(s, q)
				}
				return
			case <-stop:
				return
			default:
			}
			if _, err := s.Write(batch); err != nil {
				return
			}
		}
	}
}

// rowsThenWait1034 sends three rows and then waits, as a server whose
// query still runs. At a cancel request it sends the 'E' and 'Z' of a
// cancelled query and then answers each query. It never fills the socket
// buffer: a test that keeps the caller idle for seconds must not depend
// on the time that TCP takes to open a closed receive window again (that
// time made a full-buffer form of the test fail about one run in 50).
func rowsThenWait1034(stop <-chan struct{}) func(s net.Conn, queries <-chan string, cancelled <-chan struct{}) {
	return func(s net.Conn, queries <-chan string, cancelled <-chan struct{}) {
		<-queries
		row := wireDataRow("1234567890")
		s.Write(wireJoin(wirePortal(), wireRowDesc("A"), row, row, row))
		select {
		case <-cancelled:
		case <-stop:
			return
		}
		s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
		for q := range queries {
			answer1034(s, q)
		}
	}
}

// selectOne1034 runs SELECT 1 on cn and checks the answer: the connection
// is in step after the cancel.
func selectOne1034(t *testing.T, cn *conn) {
	t.Helper()
	cn.queryTimeout = 0
	r, err := cn.QueryContext(context.Background(), "SELECT 1", nil)
	if err != nil {
		t.Fatalf("SELECT 1 after the cancel: %v", err)
	}
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatalf("SELECT 1 after the cancel, Next: %v", err)
	}
	if v := fmt.Sprint(dest[0]); v != "1" {
		if b, ok := dest[0].([]byte); !ok || string(b) != "1" {
			t.Fatalf("SELECT 1 gave %#v", dest[0])
		}
	}
	if err := r.Close(); err != nil {
		t.Fatalf("SELECT 1 close: %v", err)
	}
}

// MUST 1 of review 3: a caller that works 15 ms with each row. The server
// keeps the socket buffer full, so the 5 ms probe always finds bytes, and
// the 10 ms gap rule does not count the caller's time. Only the hard cap
// sends the cancel. Then the connection runs SELECT 1.
func TestLateCancelHardCapSlowCaller1034(t *testing.T) {
	wideProbe1034(t)
	shortCap1034(t, 600*time.Millisecond)
	stop := make(chan struct{})
	defer close(stop)
	cn, cancels, _ := capConn1034(t, streamUntilCancel1034(stop))
	cn.queryTimeout = 200 * time.Millisecond
	r, err := cn.QueryContext(context.Background(), "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	closed := false
	defer func() {
		cn.c.Close()
		if !closed {
			r.Close()
		}
	}()
	dest := make([]driver.Value, 1)
	start := time.Now()
	rowsRead := 0
	var nerr error
	for nerr == nil && time.Since(start) < 4*time.Second {
		if nerr = r.Next(dest); nerr == nil {
			rowsRead++
			time.Sleep(15 * time.Millisecond)
		}
	}
	took := time.Since(start)
	if nerr == nil {
		t.Fatalf("a caller with 15 ms for each row got no cancel in %v (rows=%d, cancels=%d)", took, rowsRead, cancels.Load())
	}
	if !strings.Contains(nerr.Error(), "session setting query_timeout") || !isQueryCancelled(nerr) {
		t.Fatalf("error: %v", nerr)
	}
	if n := cancels.Load(); n != 1 {
		t.Fatalf("cancel requests: %d, want 1", n)
	}
	// 6 s of margin: the fake server fills a small socket buffer, and TCP
	// on loopback can then take seconds to open the receive window again
	// (the sender waits for its next zero-window probe; measured with no
	// driver code). The drain deadline of 10 s covers that wait.
	if limit := 200*time.Millisecond + 600*time.Millisecond + 6*time.Second; took > limit {
		t.Fatalf("the error came after %v, more than %v", took, limit)
	}
	if cn.bad {
		t.Fatal("the connection is bad after the cancel")
	}
	closed = true
	if err := r.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	selectOne1034(t, cn)
}

// SHOULD 2 of review 3: a caller that stops to call Next and does not
// close the rows. Only the timer of the watcher can send the cancel. The
// caller comes back after the drain deadline: its connection is still in
// step (the drain deadline starts at its next read), and it got exactly
// one cancel (no second cancel to a caller that does not read).
func TestLateCancelHardCapIdleCaller1034(t *testing.T) {
	wideProbe1034(t)
	shortCap1034(t, 300*time.Millisecond)
	oldDrain := cancelDrainTimeout
	cancelDrainTimeout = 1500 * time.Millisecond
	t.Cleanup(func() { cancelDrainTimeout = oldDrain })
	stop := make(chan struct{})
	defer close(stop)
	cn, cancels, _ := capConn1034(t, rowsThenWait1034(stop))
	cn.queryTimeout = 100 * time.Millisecond
	r, err := cn.QueryContext(context.Background(), "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	closed := false
	defer func() {
		cn.c.Close()
		if !closed {
			r.Close()
		}
	}()
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	for cancels.Load() == 0 && time.Since(start) < 3*time.Second {
		time.Sleep(10 * time.Millisecond)
	}
	if cancels.Load() == 0 {
		t.Fatal("a caller that stopped to read got no cancel in 3 s")
	}
	// Idle for 2 times the drain deadline: no second cancel, and the
	// deadline must not run while the caller does not read.
	time.Sleep(2 * cancelDrainTimeout)
	back := time.Now()
	defer func() { t.Logf("the drain after the caller came back took %v", time.Since(back)) }()
	if n := cancels.Load(); n != 1 {
		t.Fatalf("cancel requests while the caller did not read: %d, want 1", n)
	}
	nerr := r.Next(dest)
	if nerr == nil || !strings.Contains(nerr.Error(), "session setting query_timeout") || !isQueryCancelled(nerr) {
		t.Fatalf("Next after the cancel: %v", nerr)
	}
	if cn.bad {
		t.Fatalf("the connection is bad after the caller came back: %v", nerr)
	}
	closed = true
	if err := r.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	selectOne1034(t, cn)
}

// Review 3, the late 'E'. The whole answer of a query in a transaction is
// in the socket buffer, and the caller holds row 1 past the hard cap. The
// cancel reaches an idle transaction: NPS then sends an unsolicited 'E'
// and 'Z' (measured on NPS 11.2). The next statement must read them, fail
// with SQLSTATE 57014, mark the transaction failed and not go to the
// server. COMMIT rolls back. The connection stays open and in step.
func TestLateCancelAnswerFailsTransaction1034(t *testing.T) {
	for _, next := range []string{"INSERT INTO T VALUES (1)", "COMMIT"} {
		t.Run(strings.Fields(next)[0], func(t *testing.T) {
			shortCap1034(t, 300*time.Millisecond)
			cn, cancels, rec := capConn1034(t, func(s net.Conn, queries <-chan string, cancelled <-chan struct{}) {
				if q, ok := <-queries; !ok || q != "BEGIN" {
					return
				}
				s.Write(wireTagReady("BEGIN"))
				if _, ok := <-queries; !ok {
					return
				}
				s.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1"), wireDataRow("2"),
					wireTag("SELECT 2"), wireReady()))
				<-cancelled
				// The session is idle in a transaction: the late cancel
				// aborts it.
				s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
				for q := range queries {
					answer1034(s, q)
				}
			})
			defer cn.c.Close()
			ctx := context.Background()
			if _, err := cn.ExecContext(ctx, "BEGIN", nil); err != nil {
				t.Fatal(err)
			}
			cn.queryTimeout = 100 * time.Millisecond
			r, err := cn.QueryContext(ctx, "SELECT A FROM T", nil)
			if err != nil {
				t.Fatal(err)
			}
			dest := make([]driver.Value, 1)
			if err := r.Next(dest); err != nil {
				t.Fatal(err)
			}
			start := time.Now()
			for cancels.Load() == 0 && time.Since(start) < 3*time.Second {
				time.Sleep(10 * time.Millisecond)
			}
			if cancels.Load() != 1 {
				t.Fatalf("cancel requests: %d, want 1", cancels.Load())
			}
			if nerr := r.Next(dest); !isQueryCancelled(nerr) {
				t.Fatalf("Next after the cancel: %v", nerr)
			}
			if err := r.Close(); err != nil {
				t.Fatalf("close: %v", err)
			}
			cn.queryTimeout = 0
			_, err = cn.ExecContext(ctx, next, nil)
			var pe *Error
			// COMMIT is reported as rolled back (40000, section 9.10.1 rule
			// 3); another statement fails with the cancel error (57014).
			wantCode := "57014"
			if next == "COMMIT" {
				wantCode = "40000"
			}
			if err == nil || !errors.As(err, &pe) || string(pe.Code) != wantCode || !isQueryCancelled(lateCause1034(err)) || !strings.Contains(err.Error(), "aborted the transaction") {
				t.Fatalf("%s after the late cancel: %v", next, err)
			}
			if cn.bad {
				t.Fatal("the connection is bad")
			}
			want := []string{"BEGIN", "SELECT A FROM T"}
			if next == "COMMIT" {
				if !errors.Is(err, ErrInFailedTransaction) {
					t.Fatalf("COMMIT error is not a failed transaction: %v", err)
				}
				if cn.txnStatus != txnStatusIdle {
					t.Fatalf("transaction state after COMMIT: %c", cn.txnStatus)
				}
				want = append(want, "ROLLBACK")
			} else {
				if cn.txnStatus != txnStatusInFailedTransaction {
					t.Fatalf("transaction state: %c, want failed", cn.txnStatus)
				}
				if _, err := cn.ExecContext(ctx, "ROLLBACK", nil); err != nil {
					t.Fatalf("ROLLBACK: %v", err)
				}
				want = append(want, "ROLLBACK")
			}
			selectOne1034(t, cn)
			want = append(want, "SELECT 1")
			if got := rec.got(); strings.Join(got, "|") != strings.Join(want, "|") {
				t.Fatalf("the server got %q, want %q", got, want)
			}
		})
	}
}

// Outside a transaction NPS sends nothing for a late cancel, so the next
// statement does not wait for an answer.
func TestLateCancelNoWaitOutsideTransaction1034(t *testing.T) {
	cn := &conn{}
	cn.noteLateAnswers(1, nil)
	if cn.lateAnswers != 0 {
		t.Fatalf("late answers outside a transaction: %d", cn.lateAnswers)
	}
	cn.txnStatus = txnStatusIdleInTransaction
	cn.noteLateAnswers(2, &Error{Code: "57014"})
	if cn.lateAnswers != 1 {
		t.Fatalf("late answers: %d, want 1 (one cancel was used by the answer)", cn.lateAnswers)
	}
}

// lateCause1034 returns the error of the late cancel in the chain of err:
// the error whose text names the late cancel request.
func lateCause1034(err error) error {
	for _, e := range flatten1034(err) {
		if strings.HasPrefix(e.Error(), "pq: a cancel request of an earlier statement") {
			return e
		}
	}
	return nil
}

func flatten1034(err error) []error {
	if err == nil {
		return nil
	}
	out := []error{err}
	if m, ok := err.(interface{ Unwrap() []error }); ok {
		for _, e := range m.Unwrap() {
			out = append(out, flatten1034(e)...)
		}
	} else if e := errors.Unwrap(err); e != nil {
		out = append(out, flatten1034(e)...)
	}
	return out
}
