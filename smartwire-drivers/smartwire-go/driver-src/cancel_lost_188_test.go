package smartwire

// Offline tests for F2 addendum 4 of #188: a lost cancel, the cancel peer
// address, and Close during a query. No appliance.

import (
	"context"
	"database/sql/driver"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"testing"
	"time"
)

// A cancel can be lost. The server ignores the first cancel request and
// obeys the second: the driver sends the cancel again at half the drain
// deadline, the call ends with the cancel error, and the connection stays
// open.
func TestLostCancelIsSentAgain188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	saved := cancelDrainTimeout
	cancelDrainTimeout = 600 * time.Millisecond
	defer func() { cancelDrainTimeout = saved }()

	var mu sync.Mutex
	cancels := 0
	obeyed := make(chan struct{})
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		io.ReadFull(c, make([]byte, 16))
		mu.Lock()
		cancels++
		n := cancels
		mu.Unlock()
		if n == 2 {
			close(obeyed) // the first cancel was lost; obey the second
		}
	}}
	cli, srv := net.Pipe()
	serverErr := make(chan error, 1)
	go func() {
		buf := make([]byte, 4096)
		srv.Read(buf)
		srv.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1")))
		select {
		case <-obeyed:
		case <-time.After(3 * time.Second):
			serverErr <- errors.New("no second cancel request")
			return
		}
		if _, err := srv.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady())); err != nil {
			serverErr <- errors.New("the client closed mid-query: " + err.Error())
			return
		}
		srv.Read(buf)
		_, err := srv.Write(wireJoin(wireSelect("A", "2"), wireReady()))
		serverErr <- err
	}()
	cn := &conn{c: cli, dialer: d, opts: values{}, processID: 7, secretKey: 8, haveCancelKey: true}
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
	if !strings.Contains(fmtErr(nextErr), "Query was cancelled") {
		t.Fatalf("Next after the cancel: %v", nextErr)
	}
	if cn.bad {
		t.Fatal("the connection was closed although the second cancel stopped the query")
	}
	if got := queryOne(t, cn, "SELECT 2"); len(got) != 1 || got[0] != "2" {
		t.Fatalf("next query read %v", got)
	}
	if err := <-serverErr; err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if cancels != 2 {
		t.Fatalf("%d cancel requests, want 2", cancels)
	}
}

func fmtErr(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}

// The cancel dials the connected peer address, not a new lookup of the host.
type addrConn struct {
	net.Conn
	remote net.Addr
}

func (a addrConn) RemoteAddr() net.Addr { return a.remote }

type recordDialer struct {
	mu    sync.Mutex
	addrs []string
}

func (r *recordDialer) Dial(nw, a string) (net.Conn, error) {
	r.mu.Lock()
	r.addrs = append(r.addrs, nw+" "+a)
	r.mu.Unlock()
	cli, srv := net.Pipe()
	go func() { io.Copy(io.Discard, srv); srv.Close() }()
	go func() { time.Sleep(20 * time.Millisecond); srv.Close() }()
	return cli, nil
}
func (r *recordDialer) DialTimeout(nw, a string, _ time.Duration) (net.Conn, error) {
	return r.Dial(nw, a)
}

// With the default dialer, the cancel dials the connected peer address: the
// host name does not resolve, so only the peer address can reach the
// listener.
func TestCancelDialsThePeerAddress188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	got := make(chan []byte, 1)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		b := make([]byte, 16)
		io.ReadFull(c, b)
		c.Close()
		got <- b
	}()
	main := addrConn{remote: ln.Addr()}
	cn := &conn{c: main, dialer: defaultDialer{}, opts: values{"host": "nps.example.invalid", "port": "5480"},
		haveCancelKey: true, processID: 5}
	if err := cn.cancel(); err != nil {
		t.Fatalf("the cancel did not reach the peer address: %v", err)
	}
	select {
	case b := <-got:
		if len(b) != 16 || b[11] != 5 {
			t.Fatalf("the peer got % x", b)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no cancel request at the peer address")
	}
}

// Review of #210: with a custom Dialer (a SOCKS or proxy dialer), RemoteAddr
// of the main socket is the proxy. The cancel must go through that dialer to
// the configured host:port, or it is lost.
func TestCancelThroughACustomDialerReachesTheTarget188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	rd := &recordDialer{}
	proxied := addrConn{remote: &net.TCPAddr{IP: net.IPv4(192, 0, 2, 9), Port: 1080}} // the proxy
	cn := &conn{c: proxied, dialer: rd, opts: values{"host": "nps.example.invalid", "port": "5480"},
		haveCancelKey: true}
	if err := cn.cancel(); err != nil {
		t.Fatal(err)
	}
	if len(rd.addrs) != 1 || rd.addrs[0] != "tcp nps.example.invalid:5480" {
		t.Fatalf("the cancel dialed %v, want [tcp nps.example.invalid:5480]", rd.addrs)
	}
}

// Close while a query runs on another goroutine must cancel and drain first:
// the server must still be able to send its answer to 'Z', and only then see
// the Terminate message and EOF.
func TestCloseDuringAQueryCancelsAndDrains188(t *testing.T) {
	elog.Initialize("OFF", "", "")
	cancelled := make(chan struct{})
	d := pipeDialer{serve: func(c net.Conn) {
		defer c.Close()
		io.ReadFull(c, make([]byte, 16))
		close(cancelled)
	}}
	cli, srv := net.Pipe()
	serverErr := make(chan error, 1)
	go func() {
		buf := make([]byte, 4096)
		srv.Read(buf)
		srv.Write(wireJoin(wirePortal(), wireRowDesc("A"), wireDataRow("1")))
		select {
		case <-cancelled:
		case <-time.After(3 * time.Second):
			serverErr <- errors.New("Close sent no cancel request")
			return
		}
		if _, err := srv.Write(wireJoin(wireError("ERROR:  Query was cancelled.\n"), wireReady())); err != nil {
			serverErr <- errors.New("Close closed the socket mid-query: " + err.Error())
			return
		}
		rest, _ := io.ReadAll(srv)
		if len(rest) == 0 || rest[0] != 'X' {
			serverErr <- errors.New("no Terminate message after the drain")
			return
		}
		serverErr <- nil
	}()
	cn := &conn{c: cli, dialer: d, opts: values{}, processID: 7, secretKey: 8, haveCancelKey: true}
	r, err := cn.QueryContext(context.Background(), "CALL long_proc()", nil)
	if err != nil {
		t.Fatal(err)
	}
	dest := make([]driver.Value, 1)
	if err := r.Next(dest); err != nil {
		t.Fatal(err)
	}
	queryDone := make(chan error, 1)
	go func() { queryDone <- r.Next(dest) }() // blocks: the query runs on
	time.Sleep(50 * time.Millisecond)
	closeDone := make(chan error, 1)
	go func() { closeDone <- cn.Close() }()
	select {
	case <-closeDone:
	case <-time.After(5 * time.Second):
		t.Fatal("Close blocked")
	}
	if err := <-serverErr; err != nil {
		t.Fatal(err)
	}
	if qerr := <-queryDone; !strings.Contains(fmtErr(qerr), "Query was cancelled") {
		t.Fatalf("the running query ended with %v", qerr)
	}
}
