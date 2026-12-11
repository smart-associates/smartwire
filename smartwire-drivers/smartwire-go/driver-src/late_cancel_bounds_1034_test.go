package smartwire

// Offline tests R1 to R5 of the second review of PR #1034: the wait of a
// late cancel must be bounded (late_cancel.go). A server that keeps
// sending, a connection without deadlines and an external-table load must
// not keep the cancel back, and a probe read must not clear a deadline in
// force. No appliance.

import (
	"context"
	"database/sql/driver"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func boundConn1034(t *testing.T, wrap func(net.Conn) net.Conn, serve func(s net.Conn, cancelled <-chan []byte)) (*conn, *atomic.Int32) {
	t.Helper()
	elog.Initialize("OFF", "", "")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	cancelled := make(chan []byte, 8)
	srvDone := make(chan struct{})
	go func() {
		s, err := ln.Accept()
		if err != nil {
			return
		}
		defer s.Close()
		// Small socket buffers: the rows that wait in them before the
		// 'E' of a cancel stay few, also under the race detector.
		s.(*net.TCPConn).SetWriteBuffer(32 << 10)
		buf := make([]byte, 4096)
		if _, err := s.Read(buf); err != nil {
			return
		}
		serve(s, cancelled)
		<-srvDone
	}()
	t.Cleanup(func() { close(srvDone) })
	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	c.(*net.TCPConn).SetReadBuffer(32 << 10)
	var nc net.Conn = c
	if wrap != nil {
		nc = wrap(c)
	}
	cn := &conn{c: nc, opts: values{}, processID: 5, secretKey: 6, haveCancelKey: true}
	cancels := new(atomic.Int32)
	cn.dialer = pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		b := make([]byte, 16)
		io.ReadFull(c, b)
		cancels.Add(1)
		select {
		case cancelled <- b:
		default:
		}
	}}
	return cn, cancels
}

// wideProbe1034 makes the probe window 500 ms, so that a gap in the
// server's stream (the scheduler of a loaded host) does not release the
// cancel by luck: only the bounds of late_cancel.go may release it.
func wideProbe1034(t *testing.T) {
	old := cancelProbeWait
	cancelProbeWait = 500 * time.Millisecond
	t.Cleanup(func() { cancelProbeWait = old })
}

// R1: a server that streams rows faster than the client reads. The
// query_timeout fires while the caller holds row 1. Rows keep coming; the
// cancel must go out within a bounded time.
func TestLateCancelBoundStream1034(t *testing.T) {
	wideProbe1034(t)
	stop := make(chan struct{})
	defer close(stop)
	cn, cancels := boundConn1034(t, nil, func(s net.Conn, cancelled <-chan []byte) {
		s.Write(wireJoin(wirePortal(), wireRowDesc("A")))
		row := wireDataRow("1234567890")
		batch := wireJoin(row, row, row, row, row, row, row, row, row, row, row, row, row, row, row, row)
		for {
			select {
			case <-cancelled:
				s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
				return
			case <-stop:
				return
			default:
			}
			s.Write(batch)
		}
	})
	cn.queryTimeout = 200 * time.Millisecond
	r, err := cn.QueryContext(context.Background(), "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	// Close ends the watcher goroutine of the statement. The socket closes
	// first, so that a failed test never drains an endless stream.
	defer func() { cn.c.Close(); r.Close() }()
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond) // the timer fires while the caller holds row 1
	rowsRead := 0
	end := time.Now().Add(3 * time.Second)
	var nerr error
	for time.Now().Before(end) {
		if nerr = r.Next(dest); nerr != nil {
			break
		}
		rowsRead++
	}
	t.Logf("after 3 s past the timeout: rows=%d cancels=%d nextErr=%v", rowsRead, cancels.Load(), nerr)
	if cancels.Load() != 1 {
		t.Fatalf("query_timeout expired 3.4 s ago, %d more rows read, cancels=%d, error %v", rowsRead, cancels.Load(), nerr)
	}
	// The rows that the socket buffers hold before the 'E' still come;
	// the drain deadline (10 s) bounds them. Then the timeout error comes.
	for nerr == nil {
		nerr = r.Next(dest)
	}
	if !strings.Contains(nerr.Error(), "session setting query_timeout") {
		t.Fatalf("error: %v", nerr)
	}
}

// R1b: database/sql calls rows.Close when the caller context ends. With a
// streaming server, Close drains with no cancel and no deadline.
func TestLateCancelBoundCloseDrain1034(t *testing.T) {
	wideProbe1034(t)
	cn, cancels := boundConn1034(t, nil, func(s net.Conn, cancelled <-chan []byte) {
		s.Write(wireJoin(wirePortal(), wireRowDesc("A")))
		row := wireDataRow("1234567890")
		batch := wireJoin(row, row, row, row, row, row, row, row)
		end := time.Now().Add(4 * time.Second) // the "query" ends by itself after 4 s
		for time.Now().Before(end) {
			select {
			case <-cancelled:
				s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
				return
			default:
			}
			s.Write(batch)
		}
		s.Write(wireJoin(wireTag("SELECT"), wireReady()))
	})
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	r, err := cn.QueryContext(ctx, "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	dest := make([]driver.Value, 1)
	r.Next(dest)
	<-ctx.Done()
	time.Sleep(20 * time.Millisecond)
	t0 := time.Now()
	cerr := r.Close() // what database/sql's awaitDone does
	el := time.Since(t0)
	t.Logf("Close after ctx end: took %v, err=%v, cancels=%d", el, cerr, cancels.Load())
	// The cancel must end the statement: without it Close reads the whole
	// 4 s stream and returns no error. The rows that the socket buffers
	// hold before the 'E' still come, within the drain deadline.
	if cancels.Load() != 1 || cerr == nil || !strings.Contains(cerr.Error(), "Query was cancelled") {
		t.Errorf("Close drained the stream for %v with %d cancels; err=%v", el, cancels.Load(), cerr)
	}
}

// R2: a server that trickles a NOTICE every 2 ms (an NZPLSQL loop with RAISE
// NOTICE). The timer fires while the caller holds row 1. Next never returns.
func TestLateCancelBoundNoticeTrickle1034(t *testing.T) {
	wideProbe1034(t)
	stop := make(chan struct{})
	defer close(stop)
	cn, cancels := boundConn1034(t, nil, func(s net.Conn, cancelled <-chan []byte) {
		s.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1")))
		tk := time.NewTicker(500 * time.Microsecond)
		defer tk.Stop()
		for {
			select {
			case <-cancelled:
				s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
				return
			case <-stop:
				return
			case <-tk.C:
				s.Write(wireNotice("NOTICE:  step"))
			}
		}
	})
	cn.queryTimeout = 200 * time.Millisecond
	r, err := cn.QueryContext(context.Background(), "CALL P()", nil)
	if err != nil {
		t.Fatal(err)
	}
	// Close ends the watcher goroutine of the statement. The socket closes
	// first, so that a failed test never drains an endless stream.
	defer func() { cn.c.Close(); r.Close() }()
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	done := make(chan error, 1)
	go func() { done <- r.Next(dest) }()
	select {
	case e := <-done:
		t.Logf("Next returned %v; cancels=%d", e, cancels.Load())
		if cancels.Load() != 1 || e == nil || !strings.Contains(e.Error(), "session setting query_timeout") {
			t.Errorf("want one cancel and the timeout error: cancels=%d err=%v", cancels.Load(), e)
		}
	case <-time.After(3 * time.Second):
		t.Errorf("Next still blocked 3.4 s after query_timeout; cancels=%d", cancels.Load())
		cn.c.Close()
		<-done
	}
}

// R3: a net.Conn without deadline support (x/crypto/ssh chanConn returns
// "ssh: tcpChan: deadline not supported"). The probe read then blocks with
// no deadline and the cancel never goes out.
type noDeadlineConn1034 struct{ net.Conn }

func (noDeadlineConn1034) SetDeadline(time.Time) error {
	return errors.New("ssh: tcpChan: deadline not supported")
}
func (noDeadlineConn1034) SetReadDeadline(time.Time) error {
	return errors.New("ssh: tcpChan: deadline not supported")
}
func (noDeadlineConn1034) SetWriteDeadline(time.Time) error {
	return errors.New("ssh: tcpChan: deadline not supported")
}

func TestLateCancelNoDeadlineConn1034(t *testing.T) {
	cn, cancels := boundConn1034(t, func(c net.Conn) net.Conn { return noDeadlineConn1034{c} }, func(s net.Conn, cancelled <-chan []byte) {
		s.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1")))
		select {
		case <-cancelled:
			s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
		case <-time.After(6 * time.Second):
		}
	})
	cn.queryTimeout = 200 * time.Millisecond
	r, err := cn.QueryContext(context.Background(), "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	// Close ends the watcher goroutine of the statement. The socket closes
	// first, so that a failed test never drains an endless stream.
	defer func() { cn.c.Close(); r.Close() }()
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	done := make(chan error, 1)
	go func() { done <- r.Next(dest) }()
	select {
	case e := <-done:
		t.Logf("Next returned %v; cancels=%d", e, cancels.Load())
		if cancels.Load() != 1 || e == nil || !strings.Contains(e.Error(), "session setting query_timeout") {
			t.Errorf("want one cancel and the timeout error: cancels=%d err=%v", cancels.Load(), e)
		}
	case <-time.After(3 * time.Second):
		t.Errorf("Next blocked 3 s with no cancel on a conn without deadlines; cancels=%d", cancels.Load())
		cn.c.Close()
		<-done
	}
}

// R4: an external-table load. The client only writes during the load, so
// no socket read happens and the cancel waits until the whole file is sent.
func TestLateCancelDuringLoad1034(t *testing.T) {
	path := filepath.Join(t.TempDir(), "big.dat")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	f.Truncate(1 << 30) // 1 GB sparse
	f.Close()
	stop := make(chan struct{})
	defer close(stop)
	cn, cancels := boundConn1034(t, nil, func(s net.Conn, cancelled <-chan []byte) {
		go func() { s.Write(wirePortal()); s.Write(loadRequest(path)) }()
		io.ReadFull(s, make([]byte, 4))
		buf := make([]byte, 65536)
		for {
			select {
			case <-cancelled:
				return
			case <-stop:
				return
			default:
			}
			s.Read(buf)
			time.Sleep(20 * time.Millisecond) // a slow server: ~3 MB/s
		}
	})
	cn.queryTimeout = 200 * time.Millisecond
	done := make(chan error, 1)
	go func() {
		_, err := cn.ExecContext(context.Background(), "INSERT INTO T SELECT * FROM EXTERNAL 'x'", nil)
		done <- err
	}()
	time.Sleep(2 * time.Second)
	n := cancels.Load()
	t.Logf("2 s into a load with query_timeout=200ms: cancels=%d", n)
	if n == 0 {
		t.Errorf("query_timeout expired 1.8 s ago during an external-table load; no cancel sent")
	}
	cn.c.Close()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
	}
}

// R5: two watchers; the pending probe of the second clears the drain
// deadline of the first (9.10.2).
func TestLateCancelProbeKeepsDrainDeadline1034(t *testing.T) {
	saved := cancelDrainTimeout
	cancelDrainTimeout = 600 * time.Millisecond
	defer func() { cancelDrainTimeout = saved }()
	stop := make(chan struct{})
	defer close(stop)
	cn, cancels := boundConn1034(t, nil, func(s net.Conn, _ <-chan []byte) {
		s.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1")))
		time.Sleep(300 * time.Millisecond)
		row := wireDataRow("1234567890")
		batch := wireJoin(row, row, row, row, row, row, row, row)
		end := time.Now().Add(4 * time.Second)
		for time.Now().Before(end) {
			select {
			case <-stop:
				return
			default:
			}
			s.Write(batch)
		}
		s.Write(wireJoin(wireTag("SELECT"), wireReady()))
	})
	t0 := time.Now()
	ctxTx, c1 := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer c1()
	cn.txnFinish = cn.watchCancel(ctxTx)
	ctxQ, c2 := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer c2()
	r, err := cn.QueryContext(ctxQ, "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	// Close ends the watcher goroutine of the statement. The socket closes
	// first, so that a failed test never drains an endless stream.
	defer func() { cn.c.Close(); r.Close() }()
	dest := make([]driver.Value, 1)
	r.Next(dest)
	r.Next(dest)
	time.Sleep(150 * time.Millisecond)
	var nerr error
	for time.Since(t0) < 3*time.Second {
		if nerr = r.Next(dest); nerr != nil {
			break
		}
	}
	t.Logf("t=%v cancels=%d err=%v", time.Since(t0), cancels.Load(), nerr)
	if nerr == nil || !strings.Contains(nerr.Error(), "read deadline") || cancels.Load() == 0 {
		t.Errorf("the drain deadline did not end the read: cancels=%d err=%v", cancels.Load(), nerr)
	}
	cn.c.Close()
}

// Review 2 N5: a read deadline that expires is not a closed connection.
func TestReadDeadlineErrorText1034(t *testing.T) {
	e := &protocolError{msg: "read of 1 byte failed", cause: os.ErrDeadlineExceeded}
	if !strings.Contains(e.Error(), "did not answer before the read deadline") || strings.Contains(e.Error(), "closed") {
		t.Fatalf("text: %s", e.Error())
	}
	if !errors.Is(e, os.ErrDeadlineExceeded) {
		t.Fatal("the cause is lost")
	}
	e = &protocolError{msg: "read of 1 byte failed", cause: io.EOF}
	if !strings.Contains(e.Error(), "the server closed the connection") {
		t.Fatalf("EOF text: %s", e.Error())
	}
}

// Review 2 S1: a probe read puts back the deadline in force (here the
// deadline of rollbackWithin), so a read after it still ends at that
// deadline.
func TestProbeKeepsDeadlineInForce1034(t *testing.T) {
	cli, srv := net.Pipe()
	defer cli.Close()
	defer srv.Close()
	cn := &conn{c: cli}
	cn.setSockDeadline(time.Now().Add(300 * time.Millisecond))
	cn.stmtRunning.Store(true)
	cn.cancelWake = make(chan struct{}) // a cancel waits
	go srv.Write([]byte{'x'})
	b := make([]byte, 1)
	if n, err := cn.readSock(b); n != 1 || err != nil {
		t.Fatalf("probe read: %d %v", n, err)
	}
	// A watchdog ends the read if the deadline was lost, so that the
	// test fails and does not hang.
	watchdog := time.AfterFunc(3*time.Second, func() { cli.Close() })
	defer watchdog.Stop()
	start := time.Now()
	_, err := cn.c.Read(b) // no byte comes: the deadline must end it
	if !isTimeout(err) || time.Since(start) > 2*time.Second {
		t.Fatalf("the deadline in force was lost: err=%v after %v", err, time.Since(start))
	}
}

// Review 2 S1: one cancel per statement. After a watcher sent it, another
// watcher of the same statement neither waits (no probe reads) nor sends a
// second cancel.
func TestOneCancelPerStatement1034(t *testing.T) {
	cn := &conn{}
	cn.stmtRunning.Store(true)
	if run, wake := cn.cancelNowOrWait(); !run || wake == nil {
		t.Fatalf("first watcher: run=%v wake=%v", run, wake)
	}
	if _, ok := cn.claimCancel(); !ok {
		t.Fatal("the first watcher may not send the cancel")
	}
	if cn.cancelWake != nil {
		t.Fatal("the cancel was sent, but a wake still waits (probe reads would go on)")
	}
	if run, wake := cn.cancelNowOrWait(); !run || wake != nil {
		t.Fatalf("second watcher: run=%v wake=%v, want no wait", run, wake)
	}
	if _, ok := cn.claimCancel(); ok {
		t.Fatal("a second cancel for the same statement")
	}
	cn.setRespOpen(false)
	cn.setRespOpen(true)
	if _, ok := cn.claimCancel(); !ok {
		t.Fatal("the next statement may not send its cancel")
	}
}

// The byte bound alone: with no time bound, a stream of more than
// lateCancelMaxBytes after the deadline releases the cancel.
func TestLateCancelByteBound1034(t *testing.T) {
	wideProbe1034(t)
	oldB, oldR := lateCancelMaxBytes, lateCancelMaxRead
	lateCancelMaxBytes, lateCancelMaxRead = 64<<10, time.Hour
	defer func() { lateCancelMaxBytes, lateCancelMaxRead = oldB, oldR }()
	stop := make(chan struct{})
	defer close(stop)
	cn, cancels := boundConn1034(t, nil, func(s net.Conn, cancelled <-chan []byte) {
		s.Write(wireJoin(wirePortal(), wireRowDesc("A")))
		row := wireDataRow("1234567890")
		batch := wireJoin(row, row, row, row, row, row, row, row, row, row, row, row, row, row, row, row)
		for {
			select {
			case <-cancelled:
				s.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
				return
			case <-stop:
				return
			default:
			}
			s.Write(batch)
		}
	})
	cn.queryTimeout = 200 * time.Millisecond
	r, err := cn.QueryContext(context.Background(), "SELECT A FROM T", nil)
	if err != nil {
		t.Fatal(err)
	}
	// Close ends the watcher goroutine of the statement. The socket closes
	// first, so that a failed test never drains an endless stream.
	defer func() { cn.c.Close(); r.Close() }()
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	// Review 3: after the cancel went out, Next reads the rest to 'Z' and
	// ends the rows with the error.
	var nerr error
	end := time.Now().Add(3 * time.Second)
	for time.Now().Before(end) && nerr == nil {
		nerr = r.Next(dest)
	}
	if nerr == nil {
		t.Fatalf("no cancel after 3 s of a stream past the 64 KiB bound")
	}
	if !strings.Contains(nerr.Error(), "session setting query_timeout") {
		t.Fatalf("error: %v", nerr)
	}
	if n := cancels.Load(); n != 1 {
		t.Fatalf("cancel requests: %d, want 1", n)
	}
}
