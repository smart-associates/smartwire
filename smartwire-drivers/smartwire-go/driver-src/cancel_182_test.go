package smartwire

// Offline tests for #182 (the cancel key and the cancel request) and #188
// (cancel, then drain to 'Z', then close only if that fails). No appliance.

import (
	"bytes"
	"context"
	"database/sql/driver"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// pipeDialer gives each Dial one end of a new net.Pipe and hands the other
// end to serve.
type pipeDialer struct{ serve func(net.Conn) }

func (d pipeDialer) Dial(string, string) (net.Conn, error) {
	cli, srv := net.Pipe()
	go d.serve(srv)
	return cli, nil
}
func (d pipeDialer) DialTimeout(n, a string, _ time.Duration) (net.Conn, error) { return d.Dial(n, a) }

// #182: the 'K' message of the login gives the pid and the key.
func TestAuthStoresTheCancelKey182(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var s bytes.Buffer
	s.WriteByte('K')
	s.Write(make([]byte, 8))
	s.Write(be32(4711))
	s.Write(be32(-559038737))
	s.WriteByte('Z')
	s.Write(make([]byte, 8))
	cn := &conn{c: newFeedConn(s.Bytes())}
	if ok, err := cn.Conn_processAuthResponse(); !ok || err != nil {
		t.Fatalf("auth: %v %v", ok, err)
	}
	if !cn.haveCancelKey || cn.processID != 4711 || cn.secretKey != -559038737 {
		t.Fatalf("key not stored: have=%v pid=%d key=%d", cn.haveCancelKey, cn.processID, cn.secretKey)
	}
}

// #182: the cancel request is 16 plaintext bytes with this connection's key.
func TestCancelRequestBytesAndKey182(t *testing.T) {
	elog.Initialize("OFF", "", "")
	got := make(chan []byte, 1)
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		b := make([]byte, 16)
		_, err := io.ReadFull(c, b)
		if err != nil {
			b = nil
		}
		got <- b
	}}
	cn := &conn{dialer: d, opts: values{}, processID: 4711, secretKey: -559038737, haveCancelKey: true, c: &recordConn{}}
	if err := cn.cancel(); err != nil {
		t.Fatal(err)
	}
	b := <-got
	want := make([]byte, 16)
	binary.BigEndian.PutUint32(want[0:], 16)
	binary.BigEndian.PutUint32(want[4:], 80877102)
	binary.BigEndian.PutUint32(want[8:], 4711)
	binary.BigEndian.PutUint32(want[12:], 0xDEADBEEF)
	if !bytes.Equal(b, want) {
		t.Fatalf("cancel request % x, want % x", b, want)
	}
}

// Re-review item: a server that never closes (or never reads) the cancel
// socket must not block the caller.
func TestCancelSocketThatNeverClosesDoesNotBlock182(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDialTimeout
	cancelDialTimeout = 200 * time.Millisecond
	defer func() { cancelDialTimeout = saved }()
	for _, tc := range []struct {
		name    string
		serve   func(net.Conn)
		wantErr bool
	}{
		// F2 addendum 2: cancel waits for the close; a server that never
		// closes gives a deadline error, not a block.
		{"reads and never closes", func(c net.Conn) { io.ReadFull(c, make([]byte, 16)); select {} }, true},
		{"never reads", func(c net.Conn) { select {} }, true},
	} {
		cn := &conn{dialer: pipeDialer{serve: tc.serve}, opts: values{}, haveCancelKey: true, c: &recordConn{}}
		done := make(chan error, 1)
		go func() { done <- cn.cancel() }()
		select {
		case err := <-done:
			if (err != nil) != tc.wantErr {
				t.Fatalf("%s: err = %v", tc.name, err)
			}
		case <-time.After(3 * time.Second):
			t.Fatalf("%s: cancel blocked", tc.name)
		}
	}
}

// #182: without a key there is nothing to send.
func TestCancelWithoutKeyIsAnError182(t *testing.T) {
	elog.Initialize("OFF", "", "")
	dialed := false
	cn := &conn{dialer: pipeDialer{serve: func(c net.Conn) { dialed = true; c.Close() }}, opts: values{}, c: &recordConn{}}
	if err := cn.cancel(); err == nil || dialed {
		t.Fatalf("cancel without a key: err=%v dialed=%v", err, dialed)
	}
}

// #188: a context cancel sends the cancel request, the server ends the
// statement with 'E' and 'Z', the driver reads to 'Z', and the connection
// stays open: the next query gets its own answer.
func TestCancelThenDrainKeepsTheConnection188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cancelled := make(chan []byte, 1)
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		b := make([]byte, 16)
		io.ReadFull(c, b)
		cancelled <- b
	}}
	cli, srv := net.Pipe()
	serverDone := make(chan error, 1)
	go func() {
		buf := make([]byte, 4096)
		srv.Read(buf) // the long query
		if _, err := srv.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1"))); err != nil {
			serverDone <- err
			return
		}
		b := <-cancelled
		if binary.BigEndian.Uint32(b[8:]) != 77 || binary.BigEndian.Uint32(b[12:]) != 99 {
			serverDone <- errors.New("cancel request with the wrong key")
			return
		}
		// The server stops the statement; the client must still be there.
		if _, err := srv.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady())); err != nil {
			serverDone <- errors.New("the client closed before 'Z': " + err.Error())
			return
		}
		srv.Read(buf) // the next query
		_, err := srv.Write(wireJoin(wireSelect("A", "2"), wireReady()))
		serverDone <- err
	}()
	cn := &conn{c: cli, dialer: d, opts: values{}, processID: 77, secretKey: 99, haveCancelKey: true}
	ctx, cancel := context.WithCancel(context.Background())
	r, err := cn.QueryContext(ctx, "CALL long_proc()", nil)
	if err != nil {
		t.Fatal(err)
	}
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	cancel()
	nextErr := r.Next(dest)
	r.Close()
	if !errors.Is(nextErr, context.Canceled) || !strings.Contains(nextErr.Error(), "Query was cancelled") {
		t.Fatalf("Next after cancel: %v", nextErr)
	}
	if cn.bad {
		t.Fatal("the connection was closed although the answer reached 'Z'")
	}
	if got := queryOne(t, cn, "SELECT 2"); len(got) != 1 || got[0] != "2" {
		t.Fatalf("next query read %v, want [2]", got)
	}
	if err := <-serverDone; err != nil {
		t.Fatal(err)
	}
}

// The stmtRunning guard: a context that ends when no statement of this
// connection runs must send NO cancel request. A cancel sent then could stop
// a later statement on the server.
func TestNoCancelWhenNoStatementRuns182(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var dials atomic.Int32
	d := pipeDialer{serve: func(c net.Conn) { dials.Add(1); io.Copy(io.Discard, c); c.Close() }}

	t.Run("idle connection", func(t *testing.T) {
		dials.Store(0)
		cli, srv := net.Pipe()
		defer srv.Close()
		cn := &conn{c: cli, dialer: d, opts: values{}, processID: 1, secretKey: 2, haveCancelKey: true}
		ctx, cancel := context.WithCancel(context.Background())
		finish := cn.watchCancel(ctx)
		cancel()
		time.Sleep(100 * time.Millisecond)
		finish()
		if n := dials.Load(); n != 0 || cn.bad {
			t.Fatalf("idle cancel: %d cancel connections, bad=%v", n, cn.bad)
		}
	})

	t.Run("answer already read to Z", func(t *testing.T) {
		dials.Store(0)
		cli, srv := net.Pipe()
		go func() {
			buf := make([]byte, 4096)
			srv.Read(buf)
			srv.Write(wireJoin(wireSelect("A", "1"), wireReady()))
			srv.Read(buf)
			srv.Write(wireJoin(wireSelect("A", "2"), wireReady()))
		}()
		cn := &conn{c: cli, dialer: d, opts: values{}, processID: 1, secretKey: 2, haveCancelKey: true}
		ctx, cancel := context.WithCancel(context.Background())
		r, err := cn.QueryContext(ctx, "SELECT 1", nil)
		if err != nil {
			t.Fatal(err)
		}
		dest := make([]driver.Value, 1)
		for r.Next(dest) == nil {
		}
		cancel() // between statements: the answer reached 'Z'
		time.Sleep(100 * time.Millisecond)
		r.Close()
		if n := dials.Load(); n != 0 || cn.bad {
			t.Fatalf("cancel after 'Z': %d cancel connections, bad=%v", n, cn.bad)
		}
		if got := queryOne(t, cn, "SELECT 2"); len(got) != 1 || got[0] != "2" {
			t.Fatalf("next query read %v", got)
		}
	})
}

// F2 addendum 2: the context ends just as the statement ends by itself, and
// the server applies the cancel late. The driver must wait until the server
// closes the cancel socket, so the late cancel cannot stop the NEXT
// statement: the next query returns its own answer.
func TestLateCancelDoesNotHitTheNextStatement188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	var mu sync.Mutex
	applied := false
	appliedCh := make(chan struct{})
	accepted := make(chan struct{})
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		io.ReadFull(c, make([]byte, 16))
		close(accepted)
		time.Sleep(200 * time.Millisecond) // the server applies the cancel late
		mu.Lock()
		applied = true
		mu.Unlock()
		close(appliedCh)
	}}
	cli, srv := net.Pipe()
	go func() {
		buf := make([]byte, 4096)
		srv.Read(buf)
		<-accepted // the statement ends by itself as the cancel arrives
		srv.Write(wireJoin(wireSelect("A", "1"), wireReady()))
		srv.Read(buf) // the next query
		mu.Lock()
		early := !applied
		mu.Unlock()
		if early {
			// The cancel is applied while the next query runs.
			<-appliedCh
			srv.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
			return
		}
		srv.Write(wireJoin(wireSelect("A", "2"), wireReady()))
	}()
	cn := &conn{c: cli, dialer: d, opts: values{}, processID: 1, secretKey: 2, haveCancelKey: true}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { time.Sleep(50 * time.Millisecond); cancel() }()
	r, err := cn.QueryContext(ctx, "SELECT 1", nil)
	if err == nil {
		dest := make([]driver.Value, 1)
		for r.Next(dest) == nil {
		}
		r.Close()
	}
	if got := queryOne(t, cn, "SELECT 2"); len(got) != 1 || got[0] != "2" {
		t.Fatalf("the next query read %v; the late cancel hit it", got)
	}
}

// F2 addendum 2: a cancel that lands during COMMIT leaves the transaction
// open after 'Z'. The driver rolls it back and keeps the connection.
func TestCancelDuringCommitRollsBack188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	accepted := make(chan struct{})
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		io.ReadFull(c, make([]byte, 16))
		close(accepted)
	}}
	cli, srv := net.Pipe()
	go func() {
		buf := make([]byte, 4096)
		read := func() string { n, _ := srv.Read(buf); return string(buf[:n]) }
		read() // BEGIN
		srv.Write(wireTagReady("BEGIN"))
		read() // COMMIT
		<-accepted
		srv.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady()))
		if !strings.Contains(read(), "ROLLBACK") {
			srv.Close()
			return
		}
		srv.Write(wireTagReady("ROLLBACK"))
		read() // the next query
		srv.Write(wireJoin(wireSelect("A", "2"), wireReady()))
	}()
	cn := &conn{c: cli, dialer: d, opts: values{}, processID: 1, secretKey: 2, haveCancelKey: true}
	ctx, cancel := context.WithCancel(context.Background())
	if _, err := cn.BeginTx(ctx, driver.TxOptions{}); err != nil {
		t.Fatal(err)
	}
	go func() { time.Sleep(50 * time.Millisecond); cancel() }()
	if err := cn.Commit(); err == nil {
		t.Fatal("COMMIT succeeded although the server cancelled it")
	}
	if cn.bad || cn.isInTransaction() {
		t.Fatalf("after the cancelled COMMIT: bad=%v txnStatus=%v", cn.bad, cn.txnStatus)
	}
	if got := queryOne(t, cn, "SELECT 2"); len(got) != 1 || got[0] != "2" {
		t.Fatalf("next query read %v", got)
	}
}

// F2 addendum 3: ONE deadline covers the cancel dial and the EOF read, so a
// slow dial plus a server that never closes cannot use up the 10 s drain.
func TestCancelHasOneDeadline188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDialTimeout
	cancelDialTimeout = 300 * time.Millisecond
	defer func() { cancelDialTimeout = saved }()
	d := slowDialer{delay: 200 * time.Millisecond, d: pipeDialer{serve: func(c net.Conn) {
		io.ReadFull(c, make([]byte, 16))
		select {} // never closes
	}}}
	cn := &conn{dialer: d, opts: values{}, haveCancelKey: true, c: &recordConn{}}
	t0 := time.Now()
	err := cn.cancel()
	took := time.Since(t0)
	if err == nil {
		t.Fatal("a cancel socket that never closes gave no error")
	}
	// One deadline: about 300 ms. Two deadlines: about 500 ms.
	if took > 420*time.Millisecond {
		t.Fatalf("the cancel took %v; the dial and the read have separate deadlines", took)
	}
}

type slowDialer struct {
	delay time.Duration
	d     pipeDialer
}

func (s slowDialer) Dial(n, a string) (net.Conn, error) { time.Sleep(s.delay); return s.d.Dial(n, a) }
func (s slowDialer) DialTimeout(n, a string, _ time.Duration) (net.Conn, error) {
	return s.Dial(n, a)
}
