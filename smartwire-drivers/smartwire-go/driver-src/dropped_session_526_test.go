package smartwire

import (
	"context"
	"database/sql/driver"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

// tcpPair returns the client and server ends of a real localhost TCP
// connection. The liveness check needs a real socket.
func tcpPair(t *testing.T) (net.Conn, net.Conn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no localhost listener: %v", err)
	}
	defer ln.Close()
	ch := make(chan net.Conn, 1)
	go func() { s, _ := ln.Accept(); ch <- s }()
	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	s := <-ch
	t.Cleanup(func() { c.Close(); s.Close() })
	return c, s
}

// #526: database/sql calls ResetSession before it reuses a pooled
// connection. A session that the server ended while idle must give
// driver.ErrBadConn there, so that database/sql takes a new connection and
// the statement runs. Before, the statement failed with "malformed server
// message".
func TestResetSessionFindsDroppedIdleSession526(t *testing.T) {
	elog.Initialize("OFF", "", "")
	c, s := tcpPair(t)
	var cn driver.Conn = &conn{c: c}
	sr, ok := cn.(driver.SessionResetter)
	if !ok {
		t.Fatal("conn does not implement driver.SessionResetter")
	}
	if err := sr.ResetSession(context.Background()); err != nil {
		t.Fatalf("live idle connection: %v", err)
	}
	s.Close()
	time.Sleep(50 * time.Millisecond)
	if err := sr.ResetSession(context.Background()); !errors.Is(err, driver.ErrBadConn) {
		t.Fatalf("dropped idle connection: err = %v, want driver.ErrBadConn", err)
	}
}

// NPS ends a dropped session with a FATAL 'E' message and then closes the
// socket. Data on an idle session means the session is gone; the check
// does not consume it.
func TestResetSessionIdleDataIsBadConn526(t *testing.T) {
	elog.Initialize("OFF", "", "")
	c, s := tcpPair(t)
	cn := &conn{c: c}
	s.Write([]byte("E\x00\x00\x00\x01\x00\x00\x00CFATAL 1:  This connection has been terminated"))
	time.Sleep(50 * time.Millisecond)
	if err := cn.ResetSession(context.Background()); !errors.Is(err, driver.ErrBadConn) {
		t.Fatalf("idle data: err = %v, want driver.ErrBadConn", err)
	}
	b := make([]byte, 1)
	if _, err := io.ReadFull(c, b); err != nil || b[0] != 'E' {
		t.Fatalf("the check consumed the pending byte: %v %q", err, b)
	}
}

// The error of a statement on a closed socket names the closed connection
// and keeps io.EOF; before, it said "malformed server message" and lost
// the cause.
func TestClosedSocketErrorKeepsCause526(t *testing.T) {
	cn, _ := scriptedConn() // no data: the server closed the connection
	err := guarded(t, "exec", cn, func() error { _, err := cn.Exec("select 1", nil); return err })
	if err == nil {
		t.Fatal("no error")
	}
	if strings.Contains(err.Error(), "malformed") || !errors.Is(err, io.EOF) {
		t.Fatalf("err = %v, want the closed-connection error with io.EOF", err)
	}
	if !cn.bad {
		t.Fatal("connection not marked bad")
	}
}
