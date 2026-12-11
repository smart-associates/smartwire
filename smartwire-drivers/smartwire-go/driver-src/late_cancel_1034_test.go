package smartwire

// Offline tests for M1 of the PR #1034 review: a context that ends while
// the caller reads rows must not send a cancel request when the whole
// answer, 'Z' included, already came. On NPS such a late cancel aborts an
// idle transaction and puts an 'E' after the 'Z' (Python issue #1025). The
// cancel must still go out when the statement runs on the server and the
// driver must wait for it. No appliance.

import (
	"context"
	"database/sql/driver"
	"errors"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// lateCancelConn connects a conn over real TCP (so that the answer waits in
// the kernel socket buffer, as on a real network) to a fake server. serve
// gets the server end after the query was read, and a channel that gets
// each cancel request. The returned counter counts the cancel requests.
func lateCancelConn(t *testing.T, serve func(s net.Conn, cancelled <-chan []byte)) (*conn, *atomic.Int32) {
	t.Helper()
	elog.Initialize("OFF", "", "")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	cancelled := make(chan []byte, 4)
	go func() {
		s, err := ln.Accept()
		if err != nil {
			return
		}
		defer s.Close()
		buf := make([]byte, 4096)
		if _, err := s.Read(buf); err != nil {
			return
		}
		serve(s, cancelled)
		// Keep the socket open: a close would end the reads with EOF.
		time.Sleep(3 * time.Second)
	}()
	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	cn := &conn{c: c, opts: values{}, processID: 5, secretKey: 6, haveCancelKey: true}
	cancels := new(atomic.Int32)
	cn.dialer = pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		b := make([]byte, 16)
		io.ReadFull(c, b)
		cancels.Add(1)
		cancelled <- b
	}}
	return cn, cancels
}

func TestNoCancelAfterTheCompleteAnswer1034(t *testing.T) {
	for _, tc := range []struct {
		name string
		// setup sets the deadline of the statement and returns the
		// context of the call.
		setup func(cn *conn) (context.Context, context.CancelFunc)
	}{
		{"query_timeout", func(cn *conn) (context.Context, context.CancelFunc) {
			cn.queryTimeout = 200 * time.Millisecond
			return context.Background(), func() {}
		}},
		{"caller deadline", func(cn *conn) (context.Context, context.CancelFunc) {
			return context.WithTimeout(context.Background(), 200*time.Millisecond)
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cn, cancels := lateCancelConn(t, func(s net.Conn, _ <-chan []byte) {
				s.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1"), wireDataRow("2"), wireTag("SELECT"), wireReady()))
			})
			cn.txnStatus = txnStatusIdleInTransaction
			ctx, stop := tc.setup(cn)
			defer stop()
			r, err := cn.QueryContext(ctx, "SELECT A FROM T", nil)
			if err != nil {
				t.Fatal(err)
			}
			dest := make([]driver.Value, 1)
			if err := r.Next(dest); err != nil {
				t.Fatal(err)
			}
			// The whole answer, 'Z' included, is in the socket buffer: the
			// server statement has ended. The caller works on row 1 for
			// twice the deadline.
			time.Sleep(400 * time.Millisecond)
			var nextErr error
			rowsRead := 1
			for nextErr == nil {
				if nextErr = r.Next(dest); nextErr == nil {
					rowsRead++
				}
			}
			closeErr := r.Close()
			time.Sleep(100 * time.Millisecond)
			if n := cancels.Load(); n != 0 {
				t.Fatalf("%d cancel requests went out although the answer was complete (the session is idle in a transaction); next=%v close=%v", n, nextErr, closeErr)
			}
			if nextErr != io.EOF || closeErr != nil || rowsRead != 2 {
				t.Fatalf("the rows did not end cleanly: rows=%d next=%v close=%v", rowsRead, nextErr, closeErr)
			}
			if cn.bad || cn.respOpen {
				t.Fatalf("the connection is out of step: bad=%v respOpen=%v", cn.bad, cn.respOpen)
			}
			cn.cancelMu.Lock()
			stale := cn.cancelWake != nil
			cn.cancelMu.Unlock()
			if stale {
				t.Fatal("a cancel still waits for the next statement")
			}
		})
	}
}

// The other side of the rule: the caller holds row 1 past the deadline
// while the statement still runs on the server. The next read must wait for
// the server, so the cancel goes out then, and the error names the timeout.
func TestCancelWhenTheReaderMustWait1034(t *testing.T) {
	cn, cancels := lateCancelConn(t, func(s net.Conn, cancelled <-chan []byte) {
		s.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1")))
		select {
		case <-cancelled:
			s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
		case <-time.After(10 * time.Second):
		}
	})
	cn.queryTimeout = 200 * time.Millisecond
	r, err := cn.QueryContext(context.Background(), "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	if cancels.Load() != 0 {
		t.Fatal("the cancel went out while the reader did not wait for the server")
	}
	done := make(chan error, 1)
	go func() { done <- r.Next(dest) }()
	var nextErr error
	select {
	case nextErr = <-done:
	case <-time.After(8 * time.Second):
		t.Fatal("no cancel went out when the reader had to wait for the server")
	}
	if nextErr == nil || !strings.Contains(nextErr.Error(), "session setting query_timeout") || !errors.Is(nextErr, context.DeadlineExceeded) {
		t.Fatalf("error: %v", nextErr)
	}
	if err := r.Close(); err != nil && !strings.Contains(err.Error(), "cancelled") {
		t.Fatalf("close: %v", err)
	}
	if cn.bad || cancels.Load() != 1 {
		t.Fatalf("bad=%v cancels=%d: want one cancel and a connection in step", cn.bad, cancels.Load())
	}
}
